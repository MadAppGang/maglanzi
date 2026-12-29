"""The Check program: was each stretch closest to the right saved voice?

Reads madbench's JSON on stdin and prints one check Result. A voice nobody saved has no right answer;
its scores are kept, and results.py turns them into the share of wrong names.
"""
import json
import pathlib
import sys

HERE = pathlib.Path(__file__).resolve().parent
PASS_RIGHT = 0.9
PASS_LENGTH = 5


def answer_of(session):
    for event in session.get("events") or []:
        raw = event.get("raw")
        if isinstance(raw, str):
            raw = json.loads(raw)
        if isinstance(raw, dict) and "speaker" in raw:
            return raw["speaker"]
    return None


def grade(envelope):
    name = envelope["vars"]["case"]
    answer = answer_of(envelope["session"])
    if answer is None:
        return {"pass": False, "score": 0, "reason": "the adapter gave no answer", "evidence": {"case": name, "error": "no answer"}}
    if answer["case"] != name:
        raise SystemExit("the adapter answered another case than this one")
    case = next(c for c in json.loads((HERE / "private/cases.json").read_text(encoding="utf-8")) if c["id"] == name)
    tests = answer["tests"]
    evidence = {"case": name, "kind": case["kind"], "truth": case["truth"], "person": case["person"], "tests": tests,
                "error": answer.get("error") or "", "ms": answer.get("ms")}
    if answer.get("error") or not tests:
        return {"pass": False, "score": 0, "reason": "error: " + (answer.get("error") or "no comparisons"), "evidence": evidence}
    if case["kind"] == "stranger":
        return {"pass": True, "score": 1, "reason": "nobody saved this voice; scored over the whole run", "evidence": evidence}
    for length in (1, 2, 3, 5):
        own = [t for t in tests if t["seconds"] == length]
        if own:
            evidence["tests_%d" % length] = len(own)
            evidence["right_%d" % length] = sum(max(t["scores"], key=t["scores"].get) == case["truth"] for t in own)
    length = max(l for l in (2, 3, 5) if evidence.get("tests_%d" % l))
    share = evidence["right_%d" % length] / evidence["tests_%d" % length]
    return {"pass": share >= PASS_RIGHT, "score": share, "reason": "%d of %d stretches of %d s named right"
            % (evidence["right_%d" % length], evidence["tests_%d" % length], length), "evidence": evidence}


print(json.dumps(grade(json.load(sys.stdin))))
