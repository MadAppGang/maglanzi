"""Keeps one local model loaded and answers cleanup requests on 127.0.0.1:8765.

POST / {"model": id, "profile": "default"|"style", "input": text}
returns {"text", "error", "input", "output", "first", "total"}; times are seconds.
The first request of a model loads it and warms it up once, outside the measured time.
Prompts come from private/prompts.json, which the app's own code writes.

A model named provider:model (anthropic, openAI, google, openRouter) is called live, with the
same instructions the app sends and the transcript as the user message, streamed so that the
first and total times are measured. Keys come from tools/test-keys.py's file; none is printed.
"""
import http.server, json, os, pathlib, subprocess, sys, threading, time, urllib.error, urllib.request

HERE = pathlib.Path(__file__).resolve().parent
MODELS = json.loads((HERE / "private/models.json").read_text())
PROMPTS = json.loads((HERE / "private/prompts.json").read_text())
lock = threading.Lock()
runner = subprocess.Popen([HERE / "runner/.build/release/runner"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
warm = None


def ask(model, profile, text):
    request = {"path": os.path.expanduser(model["path"]), "format": model["format"],
               "system": PROMPTS["systems"][profile], "user": PROMPTS["user"].replace("{{text}}", text)}
    runner.stdin.write(json.dumps(request) + "\n")
    runner.stdin.flush()
    return json.loads(runner.stdout.readline())


def clean(answer):
    """What the app does with the answer: an echoed request is an error."""
    if PROMPTS["echo"] in answer["text"]:
        answer["error"] = "repeated its instructions"
    answer["text"] = answer["text"].replace("<transcript>", "").replace("</transcript>", "").strip()
    return answer


import importlib.util
_spec = importlib.util.spec_from_file_location("test_keys", HERE.parent.parent / "tools/test-keys.py")
test_keys = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(test_keys)
KEYS = test_keys.load()
DIRECT = urllib.request.build_opener(urllib.request.ProxyHandler({}))


def events(url, headers, body):
    """The JSON data lines of a server-sent event stream."""
    request = urllib.request.Request(url, data=json.dumps(body).encode(), headers={"Content-Type": "application/json", **headers})
    with DIRECT.open(request, timeout=300) as reply:
        for line in reply:
            line = line.decode().strip()
            if line.startswith("data:") and line[5:].strip() not in ("", "[DONE]"):
                yield json.loads(line[5:])


def stream(provider, model, system, text):
    """Yields (piece of text, input tokens, output tokens); a piece may be empty."""
    if provider == "anthropic":
        body = {"model": model, "max_tokens": 8192, "system": system, "stream": True,
                "messages": [{"role": "user", "content": text}]}
        for e in events("https://api.anthropic.com/v1/messages",
                        {"x-api-key": KEYS["anthropic"], "anthropic-version": "2023-06-01"}, body):
            if e["type"] == "content_block_delta" and e["delta"].get("type") == "text_delta":
                yield e["delta"]["text"], None, None
            elif e["type"] == "message_start":
                yield "", e["message"]["usage"].get("input_tokens"), None
            elif e["type"] == "message_delta":
                yield "", None, e.get("usage", {}).get("output_tokens")
    elif provider == "openAI":
        body = {"model": model, "instructions": system, "input": text, "stream": True}
        for e in events("https://api.openai.com/v1/responses", {"Authorization": "Bearer " + KEYS["openAI"]}, body):
            if e["type"] == "response.output_text.delta":
                yield e["delta"], None, None
            elif e["type"] == "response.completed":
                usage = e["response"].get("usage") or {}
                yield "", usage.get("input_tokens"), usage.get("output_tokens")
            elif e["type"] in ("response.failed", "error"):
                raise RuntimeError(json.dumps(e)[:300])
    elif provider == "google":
        body = {"systemInstruction": {"parts": [{"text": system}]}, "contents": [{"role": "user", "parts": [{"text": text}]}]}
        url = "https://generativelanguage.googleapis.com/v1beta/models/%s:streamGenerateContent?alt=sse" % model
        for e in events(url, {"x-goog-api-key": KEYS["google"]}, body):
            parts = ((e.get("candidates") or [{}])[0].get("content") or {}).get("parts") or []
            usage = e.get("usageMetadata") or {}
            yield "".join(p.get("text", "") for p in parts if not p.get("thought")), usage.get("promptTokenCount"), \
                usage.get("candidatesTokenCount")
    elif provider == "openRouter":
        body = {"model": model, "stream": True, "stream_options": {"include_usage": True},
                "messages": [{"role": "system", "content": system}, {"role": "user", "content": text}]}
        for e in events("https://openrouter.ai/api/v1/chat/completions", {"Authorization": "Bearer " + KEYS["openRouter"]}, body):
            choice = (e.get("choices") or [{}])[0]
            usage = e.get("usage") or {}
            yield (choice.get("delta") or {}).get("content") or "", usage.get("prompt_tokens"), usage.get("completion_tokens")
    else:
        raise RuntimeError("unknown provider " + provider)


def ask_cloud(name, profile, text):
    provider, model = name.split(":", 1)
    if provider not in KEYS:
        return {"text": "", "error": "no %s key in %s" % (provider, test_keys.path()), "first": 0, "total": 0}
    system = PROMPTS["systems"][profile]
    # Like the app: one retry.
    for attempt in range(2):
        answer = {"text": "", "error": None, "input": 0, "output": 0}
        start, first = time.monotonic(), None
        try:
            for piece, used_in, used_out in stream(provider, model, system, text):
                if piece and first is None:
                    first = time.monotonic() - start
                answer["text"] += piece
                answer["input"] = used_in or answer["input"]
                answer["output"] = used_out or answer["output"]
        except urllib.error.HTTPError as error:
            answer["error"] = "HTTP %d: %s" % (error.code, error.read().decode(errors="replace")[:300])
        except Exception as error:
            answer["error"] = str(error)[:300]
        answer["total"] = time.monotonic() - start
        answer["first"] = first if first is not None else answer["total"]
        if not answer["error"]:
            break
        time.sleep(2)
    return answer


class Handler(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        global warm
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        if ":" in body["model"]:
            return self.reply(clean(ask_cloud(body["model"], body["profile"], body["input"])))
        with lock:
            model = MODELS[body["model"]]
            if warm != body["model"]:
                ask(model, "default", "hello")
                warm = body["model"]
            answer = clean(ask(model, body["profile"], body["input"]))
        self.reply(answer)

    def reply(self, answer):
        data = json.dumps(answer).encode()
        self.send_response(200)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def log_message(self, *_):
        pass


http.server.ThreadingHTTPServer(("127.0.0.1", 8765), Handler).serve_forever()
