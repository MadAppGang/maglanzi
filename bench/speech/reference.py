"""Makes private/reference.json from a madbench report of the reference models.

Per recording, the reference is the transcript closest to the others. It is trusted when another
trusted model's transcript differs from it in at most MAX_DISAGREEMENT of the words; otherwise the
recording is not scored: no model can be judged where the best ones do not agree. Run with:
    python3 -I reference.py private/reports/reference.json
"""
import json
import pathlib
import sys

HERE = pathlib.Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
sys.dont_write_bytecode = True
from words import reference  # noqa: E402

MAX_DISAGREEMENT = 0.10
# The models trusted for the reference, most trusted first. A model of the reference run that is not
# listed here is left out of it: gpt-4o-transcribe, for one, sometimes takes English for another language.
TRUSTED = ["scribe_v3", "gpt-transcribe", "gemini-3.5-transcribe"]
report = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
found = {}
for row in report["results"]:
    for check in row.get("checks") or []:
        evidence = check["result"].get("evidence") or {}
        if evidence.get("output") and not evidence.get("error"):
            model = row["bench"].rsplit(" · ", 1)[-1]
            if model in TRUSTED:
                found.setdefault(evidence["case"], {})[model] = evidence["output"]
result = {}
for case, by_model in sorted(found.items()):
    by_model = {m: by_model[m] for m in TRUSTED if m in by_model}
    text, disagreement = reference(list(by_model.values()))
    reliable = len(by_model) >= 2 and disagreement is not None and disagreement <= MAX_DISAGREEMENT
    result[case] = {"text": text, "disagreement": disagreement, "reliable": reliable,
                    "from": [m for m, t in by_model.items() if t == text], "transcripts": by_model}
(HERE / "private/reference.json").write_text(json.dumps(result, ensure_ascii=False, indent=1), encoding="utf-8")
usable = [c for c in result.values() if c["reliable"]]
print("%d recordings, %d with a reliable reference, mean disagreement %.3f" % (
    len(result), len(usable), sum(c["disagreement"] or 0 for c in result.values()) / max(1, len(result))))
