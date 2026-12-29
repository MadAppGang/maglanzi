"""Splits every meeting track by voice on this Mac, as a second opinion for the golden set.

Runs NVIDIA's Nemotron 3 Diarization (up to 8 voices, no speaker embeddings) through FluidAudio's
command line. Writes private/splits/<meeting>-<track>.local.json for each ElevenLabs split.
Run with: python3 -I local.py <path to fluidaudiocli>
"""
import concurrent.futures, json, pathlib, subprocess, sys, tempfile

HERE = pathlib.Path(__file__).resolve().parent
SPLITS = HERE / "private/splits"
STORE = pathlib.Path.home() / "Library/Application Support/Molanzi"
tool = pathlib.Path(sys.argv[1]).resolve()
meetings = {m["id"][:8]: m for m in json.loads((STORE / "meetings.json").read_text())}


def split(file):
    meeting, track = file.name.split(".")[0].split("-")
    out = file.with_name(file.name.replace(".elevenlabs.", ".local."))
    if out.exists():
        return
    source = next(STORE / "meeting-audio" / a["fileName"] for a in meetings[meeting]["audio"] if a["speaker"] == track)
    with tempfile.TemporaryDirectory() as folder:
        wav, rttm = pathlib.Path(folder) / "track.wav", pathlib.Path(folder) / "track.rttm"
        subprocess.run(["ffmpeg", "-v", "error", "-i", source, "-ac", "1", "-ar", "16000", wav], check=True)
        done = subprocess.run([tool, "nemotron3-diarize", wav, "--variant", "offline", "--output", rttm], capture_output=True, text=True)
        if not rttm.exists():
            sys.exit(done.stderr[-1500:])
        rows = [line.split() for line in rttm.read_text().splitlines() if line.startswith("SPEAKER")]
    segments = [{"start": float(r[3]), "end": float(r[3]) + float(r[4]), "speaker": r[7]} for r in rows]
    out.write_text(json.dumps(segments), encoding="utf-8")
    seconds = {}
    for s in segments:
        seconds[s["speaker"]] = seconds.get(s["speaker"], 0) + s["end"] - s["start"]
    print(out.name, {k: round(v) for k, v in seconds.items()}, flush=True)


files = sorted(SPLITS.glob("*.elevenlabs.json"))
split(files[0])  # the first run downloads the model
with concurrent.futures.ThreadPoolExecutor(3) as pool:
    list(pool.map(split, files[1:]))
