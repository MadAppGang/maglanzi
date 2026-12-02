"""Writes private/cases.jsonl from the recordings Molanzi kept in its dictation history.

One case per recording that has audio, did not fail and lasts at least a second. The recordings stay
where Molanzi keeps them; the cases only name them. Run with: python3 -I cases.py [--limit N]
"""
import json
import pathlib
import sys
import wave

HERE = pathlib.Path(__file__).resolve().parent
FOLDER = pathlib.Path.home() / "Library/Application Support/Molanzi"
history = json.loads((FOLDER / "dictation-history.json").read_text(encoding="utf-8"))
limit = int(sys.argv[sys.argv.index("--limit") + 1]) if "--limit" in sys.argv else None

cases = []
for record in sorted(history, key=lambda r: r["date"]):
    audio = FOLDER / "dictation-audio" / (record["id"] + ".wav")
    if record.get("failure") or not audio.exists():
        continue
    with wave.open(str(audio)) as file:
        seconds = file.getnframes() / file.getframerate()
    if seconds < 1:
        continue
    cases.append({"id": "r%02d" % (len(cases) + 1), "record": record["id"], "audio": str(audio), "seconds": round(seconds, 2),
                  "heard": record.get("raw", ""), "heard_by": record.get("speechModel", "")})
cases = cases[:limit] if limit else cases
(HERE / "private").mkdir(exist_ok=True)
(HERE / "private/cases.jsonl").write_text("".join(json.dumps(c, ensure_ascii=False) + "\n" for c in cases), encoding="utf-8")
print("%d cases, %.0f s of speech" % (len(cases), sum(c["seconds"] for c in cases)))
