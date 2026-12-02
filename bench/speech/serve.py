"""Answers transcription requests on 127.0.0.1:8766 with the app's own code.

POST / {"model": "provider:model", "case": id} returns {"text", "error", "first", "total", "seconds"}.
Local models (local:<id>, as Molanzi names them) run one at a time, as on the Mac; cloud models run
side by side. The runner in runner/ calls the app's transcription code; keys come from the file
tools/test-keys.py writes and are never printed. Build it first: swift build -c release --package-path runner
"""
import http.server, json, pathlib, subprocess, threading, uuid

HERE = pathlib.Path(__file__).resolve().parent
CASES = {c["id"]: c for c in (json.loads(l) for l in (HERE / "private/cases.jsonl").read_text().splitlines() if l.strip())}
runner = subprocess.Popen([HERE / "runner/.build/release/runner"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
waiting, answers, write, local, warm = {}, {}, threading.Lock(), threading.Lock(), set()


def read():
    for line in runner.stdout:
        answer = json.loads(line)
        answers[answer["id"]] = answer
        waiting.pop(answer["id"]).set()


threading.Thread(target=read, daemon=True).start()


def ask(name, case):
    provider, model = name.split(":", 1)
    key, done = uuid.uuid4().hex, threading.Event()
    waiting[key] = done
    with write:
        runner.stdin.write(json.dumps({"id": key, "provider": provider, "model": model, "audio": CASES[case]["audio"]}) + "\n")
        runner.stdin.flush()
    done.wait()
    return answers.pop(key)


class Handler(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        if body["model"].startswith("local:"):
            with local:
                # Loading the model is not part of a transcription: one pass first, not measured.
                if body["model"] not in warm:
                    ask(body["model"], min(CASES.values(), key=lambda c: c["seconds"])["id"])
                    warm.add(body["model"])
                answer = ask(body["model"], body["case"])
        else:
            answer = ask(body["model"], body["case"])
        data = json.dumps(answer).encode()
        self.send_response(200)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def log_message(self, *_):
        pass


http.server.ThreadingHTTPServer(("127.0.0.1", 8766), Handler).serve_forever()
