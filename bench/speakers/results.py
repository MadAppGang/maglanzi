"""Prints one line per model from madbench reports of models.experiment.yaml, best first.

Colleagues are compared with snapshots from other meetings. Your own voice is left out, since your
microphone gives it away.
right        share of stretches whose closest snapshot is the right person; every person counts the same
equal error  over every pair of a stretch and a snapshot: the error rate at the threshold where wrong
             matches and missed matches are equally common
named        share of stretches that get the right name when the threshold lets at most 1 in 100
             comparisons with somebody else pass
thin         the snapshot is 3 s of one clip instead of the four longest clips
Run with: python3 -I results.py [--without <voice>] private/reports/models*.json
"""
import collections, json, pathlib, sys

HERE = pathlib.Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import generate  # noqa: E402

OWNER = generate.owner(generate.read("people.json", {}))
paths = sys.argv[1:]
without = [paths.pop(i + 1) for i in range(len(paths) - 1, -1, -1) if paths[i] == "--without"]
paths = [p for p in paths if p != "--without"]
answers = collections.defaultdict(list)
for row in (row for path in paths for row in json.loads(pathlib.Path(path).read_text(encoding="utf-8"))["results"]):
    if row["scenario_id"].rsplit("-", 1)[0] in without:
        continue
    for check in row.get("checks") or []:
        answers[row["bench"].rsplit(" · ", 1)[-1]].append(check["result"].get("evidence") or {})


def right(cases, kind, length, scores="scores"):
    people = collections.defaultdict(list)
    for case in cases:
        if case.get("kind") == kind and not (kind == "meetings" and case["person"] == OWNER):
            for t in case["tests"]:
                if t["seconds"] == length:
                    people[case["truth"]].append(max(t[scores], key=t[scores].get) == case["truth"])
    return sum(sum(v) / len(v) for v in people.values()) / len(people) if people else None


def thresholds(cases, length, scores="scores"):
    same, other, named = [], [], []
    for case in cases:
        if case.get("kind") not in ("meetings", "stranger") or case["person"] == OWNER:
            continue
        for t in case["tests"]:
            if t["seconds"] == length:
                same += [s for p, s in t[scores].items() if p == case["truth"]]
                other += [s for p, s in t[scores].items() if p != case["truth"]]
                if case["truth"]:
                    named.append((max(t[scores], key=t[scores].get) == case["truth"], max(t[scores].values())))
    if not same or not other:
        return None, None, None
    missed, passed = lambda x: sum(s < x for s in same) / len(same), lambda x: sum(s >= x for s in other) / len(other)
    error = min((abs(missed(x) - passed(x)), (missed(x) + passed(x)) / 2) for x in set(same + other))[1]
    limit = sorted(other, reverse=True)[len(other) // 100]
    return error, sum(ok and score > limit for ok, score in named) / len(named), limit


rows = []
for name, cases in answers.items():
    row = {"model": name, "ms": next((c.get("ms") for c in cases if c.get("ms")), None), "errors": sum(bool(c.get("error")) for c in cases),
           "stretches": sum(t["seconds"] == 3 for c in cases if c.get("kind") == "meetings" and c["person"] != OWNER for t in c["tests"])}
    for key, scores in (("", "scores"), ("thin_", "thin")):
        for n in (1, 2, 3, 5):
            row["%sright_%d" % (key, n)] = right(cases, "meetings", n, scores)
            row["%serror_%d" % (key, n)], row["%snamed_%d" % (key, n)], row["%slimit_%d" % (key, n)] = thresholds(cases, n, scores)
    row["call_1"], row["call_3"] = right(cases, "call", 1), right(cases, "call", 3)
    rows.append(row)
average = lambda r: sum(r[k + "error_%d" % n] or 0 for k in ("", "thin_") for n in (1, 2, 3)) if r["error_3"] is not None else 9
rows.sort(key=average)
show = lambda v, pattern="%.0f%%", times=100: "-" if v is None else pattern % (v * times)
print("%-20s| right         | equal error                | named         | thin snapshot        | same call | ms per" % "")
print("%-20s|  1 s    3 s   |  1 s    2 s    3 s    5 s  |  1 s    3 s   | error 1 s  3 s named | right 1 s | 5 s clip" % "model")
for r in rows:
    print("%-20s| %4s   %4s   | %5s  %5s  %5s  %5s | %4s   %4s   | %5s  %5s   %4s  | %4s      | %s%s" % (
        r["model"], show(r["right_1"]), show(r["right_3"]), *(show(r["error_%d" % n], "%.1f%%") for n in (1, 2, 3, 5)), show(r["named_1"]), show(r["named_3"]),
        show(r["thin_error_1"], "%.1f%%"), show(r["thin_error_3"], "%.1f%%"), show(r["thin_named_3"]), show(r["call_1"]), r["ms"] or "-",
        "  %d errors" % r["errors"] if r["errors"] else ""))
print("%d stretches of colleagues" % (rows[0]["stretches"] if rows else 0))
(HERE / "private/results.json").write_text(json.dumps({"reports": paths, "without": without, "models": rows}, indent=1), encoding="utf-8")
