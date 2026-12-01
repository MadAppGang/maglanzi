"""The Check program: grades one answer with validate.check().

Reads madbench's JSON on stdin and prints one check Result.
    grade.py cleanup      pass or fail by the rules of the case
    grade.py similarity   the character similarity to the nearest accepted answer
"""
import difflib
import json
import pathlib
import sys

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
sys.dont_write_bytecode = True
from validate import check, load, normalize  # noqa: E402


def answer_of(session):
    for event in session.get("events") or []:
        raw = event.get("raw")
        if isinstance(raw, str):
            raw = json.loads(raw)
        if isinstance(raw, dict) and "local_text" in raw:
            return raw["local_text"]
    return None


def grade(mode, envelope):
    case = {c["id"]: c for c in load("cases.jsonl")}[envelope["vars"]["case"]]
    accepted = [case["expected"]] + case["alternatives"]
    evidence = {"case": case["id"], "profile": case["profile"], "critical": case["critical"],
                "non_english": case["language"] != "en",
                "categories": [c.replace("-", "_") for c in case["categories"]]}
    answer = answer_of(envelope["session"])
    if answer is None:
        return {"pass": False, "score": 0, "reason": "the adapter gave no answer", "evidence": evidence}
    if (answer["case"], answer["profile"], answer["prompt"]) != (case["id"], case["profile"], case["input"]):
        raise SystemExit("the adapter answered another case, profile or prompt than this one")

    output, error = answer["text"], answer.get("error")
    if mode == "similarity":
        out = normalize(output)
        best = 0.0 if error else max(
            difflib.SequenceMatcher(None, out, normalize(a), autojunk=False).ratio() for a in accepted)
        return {"pass": best == 1.0, "score": best, "reason": "similarity %.3f" % best, "evidence": evidence}

    failed = ["error: " + error] if error else check(case, output)
    needs_edit = normalize(case["input"]) not in {normalize(a) for a in accepted}
    evidence.update(failed=failed, output=output, needs_edit=needs_edit,
                    unchanged=output == case["input"], error=error or "")
    for name in ("first", "total", "input", "output"):
        if answer.get(name) is not None and not error:
            evidence["tokens_" + name if name in ("input", "output") else name] = answer[name]
    return {"pass": not failed, "score": 0 if failed else 1,
            "reason": "; ".join(failed) or "every check of the case passed", "evidence": evidence}


print(json.dumps(grade(sys.argv[1], json.load(sys.stdin))))
