"""Asks ElevenLabs who speaks when in every meeting track, for the golden set.

Writes private/splits/<meeting>-<track>.elevenlabs.json. A track that already has its file is skipped.
Run with: python3 -I split.py            (tools/test-keys.py holds the key; it is never printed)
"""
import concurrent.futures, json, pathlib, subprocess, sys, urllib.error, urllib.request, uuid

HERE = pathlib.Path(__file__).resolve().parent
OUT = HERE / "private/splits"
STORE = pathlib.Path.home() / "Library/Application Support/Molanzi"
KEYS = pathlib.Path.home() / ".config/molanzi/test-keys.env"
MODEL = "scribe_v3"
SHORTEST = 30.0


def key():
    for line in KEYS.read_text().splitlines():
        name, _, value = line.partition("=")
        if "eleven" in name.lower():
            return value.strip().strip("'\"")
    sys.exit("no ElevenLabs key; see tools/test-keys.py")


def silent(file):
    log = subprocess.run(["ffmpeg", "-hide_banner", "-i", file, "-af", "volumedetect", "-f", "null", "-"], capture_output=True, text=True).stderr
    return float(log.split("mean_volume:")[1].split("dB")[0]) < -52


def ask(file):
    mark = uuid.uuid4().hex
    fields = {"model_id": MODEL, "diarize": "true", "infer_speaker_names": "true", "timestamps_granularity": "word"}
    body = b"".join(b'--%s\r\nContent-Disposition: form-data; name="%s"\r\n\r\n%s\r\n' % (mark.encode(), k.encode(), v.encode()) for k, v in fields.items())
    body += b'--%s\r\nContent-Disposition: form-data; name="file"; filename="audio.m4a"\r\nContent-Type: audio/mp4\r\n\r\n' % mark.encode()
    body += file.read_bytes() + b"\r\n--%s--\r\n" % mark.encode()
    request = urllib.request.Request("https://api.elevenlabs.io/v1/speech-to-text", data=body,
                                     headers={"xi-api-key": key(), "Content-Type": "multipart/form-data; boundary=" + mark})
    try:
        with urllib.request.urlopen(request, timeout=900) as reply:
            return json.loads(reply.read())
    except urllib.error.HTTPError as error:
        sys.exit("HTTP %d: %s" % (error.code, error.read().decode()[:400]))


def split(job):
    meeting, track = job
    file = STORE / "meeting-audio" / track["fileName"]
    out = OUT / ("%s-%s.elevenlabs.json" % (meeting["id"][:8], track["speaker"]))
    if out.exists() or track["duration"] < SHORTEST or silent(file):
        return
    answer = ask(file)
    out.write_text(json.dumps(answer, ensure_ascii=False), encoding="utf-8")
    voices = {}
    for word in answer["words"]:
        if word["type"] == "word":
            voices[word.get("speaker_id")] = voices.get(word.get("speaker_id"), 0) + word["end"] - word["start"]
    print(out.name, meeting["title"], {k: round(v) for k, v in voices.items()}, answer.get("speaker_names"), flush=True)


OUT.mkdir(parents=True, exist_ok=True)
jobs = [(m, t) for m in json.loads((STORE / "meetings.json").read_text()) for t in m["audio"]]
with concurrent.futures.ThreadPoolExecutor(4) as pool:
    list(pool.map(split, jobs))
