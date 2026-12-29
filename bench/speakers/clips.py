"""Cuts clean clips of one voice from every recording, for the golden set.

A clip is speech that two unrelated splitters give to the same single voice: ElevenLabs
(private/splits/*.elevenlabs.json, from split.py) and a model on this Mac (private/splits/*.local.json,
from local.py). Where they disagree, or two people talk at once, nothing is cut. None of the models
the bench scores takes part, so none of them can favor its own choices.

Your own dictations add your voice on other days and microphones. Writes private/clips/*.wav,
private/clips.json and private/voices.json. Run with: python3 -I clips.py
"""
import collections, concurrent.futures, json, pathlib, subprocess

HERE = pathlib.Path(__file__).resolve().parent
PRIVATE = HERE / "private"
STORE = pathlib.Path.home() / "Library/Application Support/Molanzi"
PAUSE = 0.7      # a longer silence ends a stretch of speech
MARGIN = 0.15    # kept away from every change of voice
SHORTEST, LONGEST = 2.0, 12.0
STEP = 0.02
DICTATIONS = 24  # of the user's own dictations, spread over time


def stretches(words):
    """[start, end, voice, text] of one voice without a long pause."""
    found = []
    for word in words:
        if word["type"] != "word":
            continue
        voice = word.get("speaker_id")
        if found and found[-1][2] == voice and word["start"] - found[-1][1] <= PAUSE:
            found[-1][1], found[-1][3] = word["end"], found[-1][3] + " " + word["text"]
        else:
            found.append([word["start"], word["end"], voice, word["text"]])
    return found


def active(segments, end):
    """Which voices the local model hears in every step of the recording."""
    steps = [set() for _ in range(int(end / STEP) + 2)]
    for segment in segments:
        for i in range(int(segment["start"] / STEP), min(int(segment["end"] / STEP), len(steps))):
            steps[i].add(segment["speaker"])
    return steps


def agreed(found, steps):
    """The parts of every stretch where the local model hears exactly the voice that matches it."""
    shared = collections.Counter()
    for start, end, voice, _ in found:
        for i in range(int(start / STEP), min(int(end / STEP), len(steps))):
            if len(steps[i]) == 1:
                shared[voice, next(iter(steps[i]))] += 1
    # A voice of ElevenLabs matches the local voice it shares most time with, and only if that is mutual.
    best = {}
    for (voice, other), _ in shared.most_common():
        best.setdefault(voice, other)
    for voice, other in list(best.items()):
        if max((n, v) for (v, o), n in shared.items() if o == other)[1] != voice:
            del best[voice]
    for start, end, voice, text in found:
        want, begin = best.get(voice), None
        for i in range(int((start + MARGIN) / STEP), min(int((end - MARGIN) / STEP), len(steps) - 1) + 1):
            if want is not None and steps[i] == {want} and i < int((end - MARGIN) / STEP):
                begin = i if begin is None else begin
            elif begin is not None:
                if (i - begin) * STEP >= SHORTEST:
                    yield begin * STEP, i * STEP, voice, text
                begin = None


def cut(job):
    source, start, length, name = job
    subprocess.run(["ffmpeg", "-v", "error", "-y", "-ss", "%.2f" % start, "-t", "%.2f" % length, "-i", source,
                    "-ac", "1", "-ar", "16000", "-c:a", "pcm_s16le", PRIVATE / "clips" / name], check=True)


def main():
    (PRIVATE / "clips").mkdir(exist_ok=True)
    clips, jobs, voices = [], [], {}
    meetings = {m["id"][:8]: m for m in json.loads((STORE / "meetings.json").read_text())}
    for file in sorted((PRIVATE / "splits").glob("*.elevenlabs.json")):
        meeting, track = file.name.split(".")[0].split("-")
        heard = json.loads(file.read_text())
        other = file.with_name(file.name.replace(".elevenlabs.", ".local."))
        if not other.exists() or not heard["words"]:
            continue
        record = meetings[meeting]
        source = next(STORE / "meeting-audio" / a["fileName"] for a in record["audio"] if a["speaker"] == track)
        found = stretches(heard["words"])
        for start, end, voice, text in agreed(found, active(json.loads(other.read_text()), heard["words"][-1]["end"])):
            key = "%s-%s-%s" % (meeting, track, voice.replace("speaker_", ""))
            pieces = max(1, round((end - start) / LONGEST + 0.49))
            length = (end - start) / pieces
            for piece in range(pieces):
                if length < SHORTEST:
                    continue
                name = "%s-%04d.wav" % (key, int((start + piece * length) * 10))
                jobs.append((source, start + piece * length, length, name))
                clips.append({"file": name, "voice": key, "recording": meeting, "seconds": round(length, 2)})
            names = heard.get("speaker_names") or {}
            people = [p if isinstance(p, str) else p.get("name") or p.get("email") for p in (record.get("event") or {}).get("attendees") or []]
            voices.setdefault(key, {"meeting": record["title"], "start": record["start"], "track": track,
                                    "guess": "" if track == "me" else names.get(voice, ""), "people": people, "said": []})["said"].append([round(start, 1), text])
    history = json.loads((STORE / "dictation-history.json").read_text())
    kept = [(d, f) for d in history for f in [next((STORE / "dictation-audio").glob(d["id"] + ".*"), None)] if f]
    long = []
    for dictation, file in kept:
        probe = subprocess.run(["ffprobe", "-v", "error", "-show_entries", "format=duration", "-of", "csv=p=0", file], capture_output=True, text=True).stdout
        if float(probe or 0) >= 5:
            long.append((dictation, file, float(probe)))
    for dictation, file, seconds in long[::max(1, len(long) // DICTATIONS)][:DICTATIONS]:
        name = "dictation-%s.wav" % dictation["id"][:8]
        length = min(seconds - 0.4, LONGEST)
        jobs.append((file, 0.4, length, name))
        clips.append({"file": name, "voice": "dictation", "recording": "dictation-" + dictation["id"][:8],
                      "seconds": round(length, 2), "microphone": dictation.get("microphone")})
    with concurrent.futures.ThreadPoolExecutor(8) as pool:
        list(pool.map(cut, jobs))
    (PRIVATE / "clips.json").write_text(json.dumps(clips, indent=1), encoding="utf-8")
    (PRIVATE / "voices.json").write_text(json.dumps(voices, ensure_ascii=False, indent=1), encoding="utf-8")
    total = collections.Counter()
    for clip in clips:
        total[clip["voice"]] += clip["seconds"]
    for voice, seconds in sorted(total.items()):
        print("%-24s %3d clips %5.0f s  %s" % (voice, sum(c["voice"] == voice for c in clips), seconds, voices.get(voice, {}).get("guess", "")))


if __name__ == "__main__":
    main()
