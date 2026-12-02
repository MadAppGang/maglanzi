"""The Check program: scores one transcript against the reference of its recording.

Reads madbench's JSON on stdin and prints one check Result. Without private/reference.json (the
run that makes the reference) every answer passes and is only recorded. A recording whose reference
transcripts disagree too much is reported but left out of the error rate.
"""
import json
import pathlib
import sys

HERE = pathlib.Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
sys.dont_write_bytecode = True
from words import errors, words  # noqa: E402

PASS_WER = 0.10


def answer_of(session):
    for event in session.get("events") or []:
        raw = event.get("raw")
        if isinstance(raw, str):
            raw = json.loads(raw)
        if isinstance(raw, dict) and "speech" in raw:
            return raw["speech"]
    return None


def grade(envelope):
    case = envelope["vars"]["case"]
    answer = answer_of(envelope["session"])
    if answer is None:
        return {"pass": False, "score": 0, "reason": "the adapter gave no answer", "evidence": {"case": case, "error": "no answer"}}
    if answer["case"] != case:
        raise SystemExit("the adapter answered another case than this one")
    text, error = answer.get("text") or "", answer.get("error")
    seconds = answer.get("seconds") or 0
    evidence = {"case": case, "output": text, "error": error or "", "seconds": seconds}
    if not error and answer.get("total") is not None:
        evidence["total"] = answer["total"]
        if seconds:
            evidence["speed"] = answer["total"] / seconds
    file = HERE / "private/reference.json"
    if not file.exists():
        return {"pass": True, "score": 1, "reason": "recorded for the reference", "evidence": evidence}
    reference = json.loads(file.read_text(encoding="utf-8")).get(case)
    if not reference or not reference.get("reliable"):
        evidence["reliable"] = False
        return {"pass": True, "score": 1, "reason": "the reference models disagree here; not scored", "evidence": evidence}
    count, length = errors(reference["text"], "" if error else text)
    rate = count / length if length else float(bool(words(text)))
    evidence.update(reliable=True, wer=rate, word_errors=count, words=length)
    return {"pass": rate <= PASS_WER and not error, "score": max(0.0, 1 - rate),
            "reason": ("error: " + error) if error else "word error rate %.3f" % rate, "evidence": evidence}


print(json.dumps(grade(json.load(sys.stdin))))
