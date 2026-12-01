#!/usr/bin/env -S python3 -I
"""Puts a speech model behind madbench's `claude-code` harness.

NO CLAUDE IS INVOLVED. madbench starts the program named in `harness.binary` with the flags of
`claude --print`; this program accepts those flags, asks the server on 127.0.0.1:8766 to transcribe
the case's recording, and prints the few stream-json records madbench parses.

--model   provider:model as the app names them (local:parakeet-tdt-0.6b-v3, elevenLabs:scribe_v3), or a control:
          reference  returns the reference transcript, from reference.json in the working directory
          nothing    returns an empty transcript
--case    which recording
"""
import json
import pathlib
import sys
import time
import urllib.request

SERVER = "http://127.0.0.1:8766/"
NAME = "speech-adapter 1.0 (no Claude involved)"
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
    if model == "reference":
        answer = {"text": json.loads(pathlib.Path("reference.json").read_text(encoding="utf-8")).get(case, "")}
    elif model == "nothing":
        answer = {"text": ""}
    else:
        body = json.dumps({"model": model, "case": case}).encode()
        direct = urllib.request.build_opener(urllib.request.ProxyHandler({}))
        with direct.open(urllib.request.Request(SERVER, data=body), timeout=1500) as reply:
            answer = json.loads(reply.read())
    duration = int((time.monotonic() - started) * 1000)
    session = given.get("session-id", "")
    shown = answer.get("text") or "[no transcript%s]" % (": " + answer["error"] if answer.get("error") else "")
    emit({"type": "system", "subtype": "init", "session_id": session, "model": model, "tools": [],
          "mcp_servers": [], "claude_code_version": NAME, "apiKeySource": "none"})
    # `speech` is this program's own key; grade.py reads the transcript and the timings from it.
    emit({"type": "assistant", "session_id": session,
          "message": {"id": "speech-" + session, "type": "message", "role": "assistant", "model": model,
                      "content": [{"type": "text", "text": shown}], "usage": {"input_tokens": 0, "output_tokens": 0}},
          "speech": {"model": model, "case": case, **answer}})
    emit({"type": "result", "subtype": "success", "is_error": False, "session_id": session, "result": shown,
          "duration_ms": duration, "num_turns": 1, "total_cost_usd": 0, "usage": {"input_tokens": 0, "output_tokens": 0}})
    return 0


if __name__ == "__main__":
    sys.exit(main())
