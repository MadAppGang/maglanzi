#!/usr/bin/env -S python3 -I
"""Puts a speaker model behind madbench's `claude-code` harness.

NO CLAUDE IS INVOLVED. madbench starts the program named in `harness.binary` with the flags of
`claude --print`; this program accepts those flags, asks the server on 127.0.0.1:8768 to compare the
voices of the case, and prints the few stream-json records madbench parses.

--model   a model file of private/models without its extension, or a control:
          oracle  knows every voice, from cases.json in the working directory
          chance  gives every saved voice a score that has nothing to do with the sound
--case    which voice of which recording
"""
import hashlib
import json
import pathlib
import sys
import time
import urllib.request

SERVER = "http://127.0.0.1:8768/"
NAME = "speaker-adapter 1.0 (no Claude involved)"
READ = {"--model", "--case", "--session-id"}


def options(argv):
    found = {}
    for i, arg in enumerate(argv):
        key, equals, value = arg.partition("=")
        if key in READ:
            found[key[2:]] = value if equals else argv[i + 1]
    return found


def emit(record):
    print(json.dumps(record), flush=True)


def control(model, name):
    case = next(c for c in json.loads(pathlib.Path("cases.json").read_text(encoding="utf-8")) if c["id"] == name)
    noise = lambda *parts: int(hashlib.sha256(repr(parts).encode()).hexdigest()[:8], 16) / 0xFFFFFFFF
    score = lambda *parts: float(parts[-1] == case["truth"]) if model == "oracle" else noise(name, *parts)
    return {"tests": [{"seconds": s, "first": t["files"][0], **{kind: {p: score(kind, t["files"][0], s, p) for p in case["snapshots"]} for kind in ("scores", "thin")}}
                      for t in case["tests"] for s in (1, 2, 3, 5) if t["seconds"] >= s]}


def main():
    argv = sys.argv[1:]
    if "--version" in argv or "-v" in argv:
        print(NAME)
        return 0
    if argv[:1] == ["plugin"]:
        print("[]")
        return 0
    if "--help" in argv or "--print" not in argv:
        print(__doc__)
        return 0
    given = options(argv)
    model, case = given["model"], given["case"]
    sys.stdin.buffer.read()
    started = time.monotonic()
    if model in ("oracle", "chance"):
        answer = control(model, case)
    else:
        direct = urllib.request.build_opener(urllib.request.ProxyHandler({}))
        with direct.open(urllib.request.Request(SERVER, data=json.dumps({"model": model, "case": case}).encode()), timeout=550) as reply:
            answer = json.loads(reply.read())
    duration = int((time.monotonic() - started) * 1000)
    session = given.get("session-id", "")
    shown = answer.get("error") or "%d comparisons" % len(answer["tests"])
    emit({"type": "system", "subtype": "init", "session_id": session, "model": model, "tools": [],
          "mcp_servers": [], "claude_code_version": NAME, "apiKeySource": "none"})
    # `speaker` is this program's own key; grade.py reads the scores from it.
    emit({"type": "assistant", "session_id": session,
          "message": {"id": "speaker-" + session, "type": "message", "role": "assistant", "model": model,
                      "content": [{"type": "text", "text": shown}], "usage": {"input_tokens": 0, "output_tokens": 0}},
          "speaker": {"model": model, "case": case, **answer}})
    emit({"type": "result", "subtype": "success", "is_error": False, "session_id": session, "result": shown,
          "duration_ms": duration, "num_turns": 1, "total_cost_usd": 0, "usage": {"input_tokens": 0, "output_tokens": 0}})
    return 0


if __name__ == "__main__":
    sys.exit(main())
