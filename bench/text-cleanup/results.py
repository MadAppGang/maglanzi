"""Copies the numbers of one report into private/results.json.

Run with: python3 -I results.py private/reports/run1.json [more reports of the same Experiment]
The first report gives the metrics and the answers; a later one adds a timing sample
per case and shows whether the answers repeat. Verdicts come from the report. Each one is
compared with validate.check() on the recorded output.
"""
import json
import pathlib
import sys

HERE = pathlib.Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
sys.dont_write_bytecode = True
from validate import check, load  # noqa: E402

cases = {c["id"]: c for c in load("cases.jsonl")}


def model_of(row):
    return row["bench"].rsplit(" · ", 1)[-1]


def rows_of(report):
    found = {}
    for row in report["results"]:
        graded = {c["metric"] if "metric" in c else c["spec"]["metric"]: c["result"] for c in row.get("checks") or []}
        found.setdefault(model_of(row), {})[row["scenario_id"]] = (row, graded)
    return found


reports = [json.loads(pathlib.Path(p).read_text(encoding="utf-8")) for p in sys.argv[1:]]
main = reports[0]
repeats = [rows_of(r) for r in reports[1:]]
result = {"reports": sys.argv[1:], "summary": main["summary"], "models": {}}
disagree = []
for run in main["runs"]:
    model = model_of(run)
    entry = {"metrics": {k: v.get("value") for k, v in run["metrics"].items()},
             "metric_error": run.get("metric_error"), "errors": run["errors"], "cases": []}
    changed = []
    for case_id, (row, graded) in rows_of(main)[model].items():
        if "cleanup" not in graded:
            entry["cases"].append({"id": case_id, "pass": False, "failed": ["run error"], "error": row.get("error")})
            continue
        evidence = graded["cleanup"]["evidence"]
        if not evidence["error"] and check(cases[case_id], evidence["output"]) != evidence["failed"]:
            disagree.append((model, case_id))
        item = {"id": case_id, "pass": graded["cleanup"]["pass"], "failed": evidence["failed"],
                "output": evidence["output"], "total": evidence.get("total"), "first": evidence.get("first"),
                "tokens_in": evidence.get("tokens_input"), "tokens_out": evidence.get("tokens_output"),
                "similarity": graded["similarity"]["score"]}
        for other in repeats:
            if case_id in other.get(model, {}):
                again = other[model][case_id][1]["cleanup"]["evidence"]
                item.setdefault("total_again", []).append(again.get("total"))
                item.setdefault("first_again", []).append(again.get("first"))
                if again["output"] != item["output"]:
                    changed.append(case_id)
        entry["cases"].append(item)
    entry["answers_that_changed_between_reports"] = changed
    result["models"][model] = entry
for number, other in enumerate(reports[1:], 2):
    for run in other["runs"]:
        result["models"][model_of(run)]["metrics_report_%d" % number] = {
            k: v.get("value") for k, v in run["metrics"].items() if k.startswith(("pass", "total", "first"))}
path = HERE / "private/results.json"
if path.exists():
    old = json.loads(path.read_text(encoding="utf-8"))
    if "fairness_audit" in old:
        result["fairness_audit"] = old["fairness_audit"]
path.write_text(json.dumps(result, ensure_ascii=False, indent=1), encoding="utf-8")
print("recorded verdicts that differ from validate.check():", disagree)
