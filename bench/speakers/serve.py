"""Compares voices on 127.0.0.1:8768 with speaker models that run on this Mac.

POST / {"model": name, "case": id} returns, for every stretch of the case and every length it has,
the cosine similarity to each saved voice: `scores` with the whole snapshot, `thin` with 3 s of its first clip. A model is a file in private/models. Use the bench's own Python:

    private/venv/bin/python serve.py --fill <model> ...   voiceprints of every clip, kept in private/voiceprints
    private/venv/bin/python serve.py --time <model> ...   seconds per 5 s clip; run it with nothing else running
    private/venv/bin/python serve.py                      the server
"""
import functools, hashlib, http.server, itertools, json, pathlib, statistics, sys, threading, time

import numpy as np
import onnxruntime
import sherpa_onnx
import soundfile

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import generate  # noqa: E402

PRIVATE = pathlib.Path(__file__).resolve().parent / "private"
RATE, LENGTHS = 16000, (1, 2, 3, 5)
THIN = 3  # seconds of the one clip a thin snapshot is made from
# One thread when several models run side by side; as many as the app would use when timing one.
THREADS = 4 if "--time" in sys.argv else 1


class Model:
    def __init__(self, name):
        self.name, self.lock, self.run = name, threading.Lock(), None
        self.file = PRIVATE / "voiceprints" / (name + ".npz")
        self.cache = dict(np.load(self.file)) if self.file.exists() else {}

    def load(self):
        name, path = self.name, str(PRIVATE / "models" / (self.name + ".onnx"))
        if name.startswith("redimnet2"):
            options = onnxruntime.SessionOptions()
            options.intra_op_num_threads = THREADS
            options.add_session_config_entry("session.set_denormal_as_zero", "1")
            session = onnxruntime.InferenceSession(path, options, providers=["CPUExecutionProvider"])
            entry = session.get_inputs()[0].name
            self.run = lambda audio: session.run(None, {entry: audio[None]})[0][0]
        else:
            extractor = sherpa_onnx.SpeakerEmbeddingExtractor(sherpa_onnx.SpeakerEmbeddingExtractorConfig(model=path, num_threads=THREADS))

            def run(audio):
                stream = extractor.create_stream()
                stream.accept_waveform(RATE, audio)
                stream.input_finished()
                return np.array(extractor.compute(stream), dtype=np.float32)
            self.run = run
        self.run(np.random.default_rng(0).normal(0, 0.05, RATE * 5).astype(np.float32))

    def voice(self, files, seconds=None):
        """The voiceprint of clips joined together, cut to `seconds`."""
        key = hashlib.sha256(json.dumps([files, seconds]).encode()).hexdigest()
        with self.lock:
            if key not in self.cache:
                if self.run is None:
                    self.load()
                vector = self.run(joined(files, seconds))
                self.cache[key] = vector / np.linalg.norm(vector)
            return self.cache[key]

    def save(self):
        self.file.parent.mkdir(exist_ok=True)
        np.savez(self.file, **self.cache)


def joined(files, seconds):
    audio = np.concatenate([sound(f) for f in files])
    return audio[: int(seconds * RATE)] if seconds else audio


@functools.lru_cache(None)
def sound(file):
    return soundfile.read(PRIVATE / "clips" / file, dtype="float32")[0]


models, loading = {}, threading.Lock()
SPEED = PRIVATE / "speed.json"
TIMES = json.loads(SPEED.read_text()) if SPEED.exists() else {}
CASES = {c["id"]: c for c in json.loads((PRIVATE / "cases.json").read_text())}


def answer(name, case):
    with loading:
        if name not in models:
            models[name] = Model(name)
    model, case = models[name], CASES[case]
    saved, thin = {}, {}
    for person, files in case["snapshots"].items():
        mean = np.mean([model.voice([f]) for f in files], axis=0)
        saved[person], thin[person] = mean / np.linalg.norm(mean), model.voice(files[:1], THIN)
    tests = []
    for test in case["tests"]:
        for seconds in LENGTHS:
            if test["seconds"] >= seconds:
                vector = model.voice(test["files"], seconds)
                tests.append({"seconds": seconds, "first": test["files"][0], "scores": {p: round(float(vector @ v), 4) for p, v in saved.items()},
                              "thin": {p: round(float(vector @ v), 4) for p, v in thin.items()}})
    return {"tests": tests, "ms": TIMES.get(name)}


class Handler(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        try:
            reply = answer(body["model"], body["case"])
        except Exception as error:  # the bench counts it as a failure of the model
            reply = {"tests": [], "error": "%s: %s" % (type(error).__name__, error)}
        data = json.dumps(reply).encode()
        self.send_response(200)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def log_message(self, *_):
        pass


def fill(name):
    started = time.monotonic()
    model, voices = Model(name), {}
    for clip in json.loads((PRIVATE / "clips.json").read_text()):
        voices.setdefault(clip["voice"], []).append(clip)
        model.voice([clip["file"]])
        model.voice([clip["file"]], THIN)
    # Every voice, named or not, so naming one costs no new work.
    for clips in voices.values():
        for files, length in itertools.islice(generate.stretches([c["file"] for c in clips], {c["file"]: c["seconds"] for c in clips}), generate.STRETCHES):
            for seconds in LENGTHS:
                if round(length, 1) >= seconds:
                    model.voice(files, seconds)
    models[name] = model
    for case in CASES:
        answer(name, case)
    model.save()
    print("%-22s %d voiceprints in %.0f s" % (name, len(models[name].cache), time.monotonic() - started), flush=True)


def speed(name):
    model = Model(name)
    model.load()
    clips = [joined(t["files"], 5) for c in CASES.values() for t in c["tests"] if t["seconds"] >= 5][:25]
    times = []
    for clip in clips:
        started = time.perf_counter()
        model.run(clip)
        times.append(time.perf_counter() - started)
    TIMES[name] = round(statistics.median(times[5:]) * 1000, 1)
    SPEED.write_text(json.dumps(TIMES, indent=1))
    print("%-22s %.1f ms" % (name, TIMES[name]), flush=True)


if __name__ == "__main__":
    task = {"--fill": fill, "--time": speed}.get(sys.argv[1] if len(sys.argv) > 1 else "")
    if task:
        for name in sys.argv[2:]:
            task(name)
    else:
        http.server.ThreadingHTTPServer(("127.0.0.1", 8768), Handler).serve_forever()
