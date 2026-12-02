"""Prints one line per model from a madbench report of models.experiment.yaml, best first, and
writes every transcript with its error rate to private/results.json.

Run with: python3 -I results.py private/reports/models-run1.json
"""
import json
import pathlib
import sys

HERE = pathlib.Path(__file__).resolve().parent
report = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
rows, transcripts = [], {}
for run in report["runs"]:
    name = run["bench"].rsplit(" · ", 1)[-1]
    rows.append((name, {k: v.get("value") for k, v in run["metrics"].items()}))
for row in report["results"]:
    for check in row.get("checks") or []:
        evidence = check["result"].get("evidence") or {}
        transcripts.setdefault(row["bench"].rsplit(" · ", 1)[-1], {})[evidence.get("case")] = {
            k: evidence.get(k) for k in ("output", "wer", "error", "total", "seconds", "reliable")}
rows.sort(key=lambda r: (r[1].get("corpus_wer") is None, r[1].get("corpus_wer") or 0))
print("%-32s %9s %9s %10s %9s %10s %7s" % ("model", "WER", "mean WER", "WER<=10%", "p50 s", "s per s", "errors"))
fmt = lambda v, pattern: pattern % v if v is not None else "-"
for name, m in rows:
    print("%-32s %9s %9s %10s %9s %10s %7s" % (name, fmt(m.get("corpus_wer"), "%.3f"), fmt(m.get("wer_mean"), "%.3f"),
          fmt(m.get("close_share"), "%.2f"), fmt(m.get("total_p50"), "%.2f"), fmt(m.get("speed_p50"), "%.3f"), fmt(m.get("model_errors"), "%d")))
(HERE / "private/results.json").write_text(json.dumps({"report": sys.argv[1], "models": dict(rows), "transcripts": transcripts},
                                                      ensure_ascii=False, indent=1), encoding="utf-8")
