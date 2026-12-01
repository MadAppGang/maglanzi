#!/usr/bin/env -S python3 -I
"""Puts a local text model behind madbench's `claude-code` harness.

NO CLAUDE IS INVOLVED. madbench starts the program named in `harness.binary`
with the flags of `claude --print`; this program accepts those flags, sends the
prompt to the local model server on 127.0.0.1:8765 and prints the few
stream-json records madbench parses. It calls no other service, uses no
account and reads no credential.

--model   a model id of the server, or a control:
          raw     returns the prompt unchanged
          oracle  returns the expected text of the case, from oracle.json in the
                  working directory. No other model opens that file.
--case, --profile   which case this is, and which of the two system prompts to use.
"""
import json
import pathlib
import sys
import time
import urllib.request

SERVER = "http://127.0.0.1:8765/"
NAME = "local-text-adapter 1.0 (no Claude involved)"
# The only flags this program reads. Every other flag, with or without a value, is skipped.
READ = {"--model", "--case", "--profile", "--session-id"}


def options(argv):
    found = {}
    for i, arg in enumerate(argv):
        key, equals, value = arg.partition("=")
        if key in READ:
            found[key[2:]] = value if equals else argv[i + 1]
    return found


def ask_server(model, profile, text):
    body = json.dumps({"model": model, "profile": profile, "input": text}).encode()
    direct = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    with direct.open(urllib.request.Request(SERVER, data=body), timeout=1500) as reply:
        return json.loads(reply.read())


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
    model, case, profile = given["model"], given["case"], given["profile"]
    text = sys.stdin.buffer.read().decode()
    started = time.monotonic()
    if model == "raw":
        answer = {"text": text}
    elif model == "oracle":
        answer = {"text": json.loads(pathlib.Path("oracle.json").read_text(encoding="utf-8"))[case]}
    else:
        # A server that cannot be reached raises: the run is an error, not a wrong answer.
        answer = ask_server(model, profile, text)
    duration = int((time.monotonic() - started) * 1000)

    session = given.get("session-id", "")
    shown = answer["text"] if answer["text"] and not answer.get("error") else \
        "[no usable answer: %s]" % (answer.get("error") or "empty")
    usage = {"input_tokens": answer.get("input", 0), "output_tokens": answer.get("output", 0)}
    emit({"type": "system", "subtype": "init", "session_id": session, "model": model, "tools": [],
          "mcp_servers": [], "claude_code_version": NAME, "apiKeySource": "none"})
    # `local_text` is this program's own key. madbench keeps the record whole in Event.raw,
    # and grade.py reads the answer and the server's timings from there.
    emit({"type": "assistant", "session_id": session,
          "message": {"id": "local-" + session, "type": "message", "role": "assistant", "model": model,
                      "content": [{"type": "text", "text": shown}], "usage": usage},
          "local_text": {"model": model, "case": case, "profile": profile, "prompt": text, **answer}})
    emit({"type": "result", "subtype": "success", "is_error": False, "session_id": session,
          "result": shown, "duration_ms": duration, "num_turns": 1, "total_cost_usd": 0, "usage": usage})
    return 0


if __name__ == "__main__":
    sys.exit(main())
