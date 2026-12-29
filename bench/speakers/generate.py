"""Writes private/cases.json, private/madbench.yaml and the working directory from the named clips.

One Scenario per voice in one recording. Its clips are joined into stretches of up to 10 s, and each
stretch is compared with saved voices, called snapshots:
  meetings  snapshots come from other meetings: is this a person from last week?
  stranger  nobody with this voice was saved; every match is a wrong name
  call      snapshots come from the start of the same call, all its voices against each other

Names come from private/people.json (review.py); dictations get the name of the microphone's voice. A
voice that is not named yet takes part in `call` only. Run with: python3 -I generate.py
"""
import collections, json, pathlib

PRIVATE = pathlib.Path(__file__).resolve().parent / "private"
LONGEST = 10.0
STRETCHES = 30        # of one voice
SNAPSHOT_CLIPS = 4    # saved per person and meeting
CALL_SNAPSHOT = 15.0  # seconds from the start of a call
q = lambda value: json.dumps(value, ensure_ascii=False)
read = lambda name, default: json.loads((PRIVATE / name).read_text()) if (PRIVATE / name).exists() else default


def owner(people):
    """The name of the voice on the microphone track."""
    return next((a["name"] for v, a in people.items() if "-me-" in v and a["name"]), "")


def stretches(files, seconds):
    joined, length = [], 0.0
    for file in files:
        joined.append(file)
        length += seconds[file]
        if length >= LONGEST:
            yield joined, length
            joined, length = [], 0.0
    if length >= 2:
        yield joined, length


def main():
    clips, voices = read("clips.json", []), read("voices.json", {})
    people = read("people.json", {})
    seconds = {c["file"]: c["seconds"] for c in clips}
    wrong = {file for a in people.values() for file in a["wrong"]}
    by_voice = collections.defaultdict(list)
    for clip in clips:
        if clip["file"] not in wrong and not people.get(clip["voice"], {}).get("skip"):
            by_voice[clip["voice"]].append(clip["file"])
    names = {v: owner(people) if v == "dictation" else people.get(v, {}).get("name") or "" for v in by_voice}
    starts = {}
    for key, voice in voices.items():
        starts[key.split("-")[0]] = (voice["meeting"], voice["start"])
    # A call recorded in two parts is one session.
    session = lambda voice: "dictation" if voice == "dictation" else "%s %d" % (starts[voice.split("-")[0]][0], starts[voice.split("-")[0]][1] // 86400)

    # Snapshots: the longest clips of every named person, per session.
    saved = collections.defaultdict(lambda: collections.defaultdict(list))
    for voice, files in by_voice.items():
        if names[voice]:
            saved[names[voice]][session(voice)] += files
    for sessions in saved.values():
        for key, files in sessions.items():
            sessions[key] = sorted(files, key=lambda f: -seconds[f])[:SNAPSHOT_CLIPS]

    cases = []
    for voice, files in sorted(by_voice.items()):
        if names[voice]:
            here = session(voice)
            snapshots = {n: [f for s, fs in sessions.items() if s != here for f in fs] for n, sessions in saved.items()}
            snapshots = {n: fs for n, fs in snapshots.items() if fs}
            tests = [{"files": fs, "seconds": round(s, 1)} for fs, s in stretches(files, seconds)][:STRETCHES]
            known = names[voice] in snapshots
            cases.append({"id": voice + ("-meetings" if known else "-stranger"), "kind": "meetings" if known else "stranger",
                          "truth": names[voice] if known else "", "person": names[voice], "snapshots": snapshots, "tests": tests})
    calls = collections.defaultdict(dict)
    for voice, files in by_voice.items():
        if "-them-" in voice and sum(seconds[f] for f in files) >= CALL_SNAPSHOT:
            calls[voice.split("-")[0]][voice] = files
    for call in calls.values():
        if len(call) < 2:
            continue
        snapshots, rest = {}, {}
        for voice, files in call.items():
            total, first = 0.0, 0
            half = sum(seconds[f] for f in files) / 2
            while total < min(CALL_SNAPSHOT, half) and first < len(files) - 1:
                total, first = total + seconds[files[first]], first + 1
            snapshots[voice], rest[voice] = files[:first], files[first:]
        for voice, files in rest.items():
            tests = [{"files": fs, "seconds": round(s, 1)} for fs, s in stretches(files, seconds)][:STRETCHES]
            if tests:
                cases.append({"id": voice + "-call", "kind": "call", "truth": voice, "person": names[voice], "snapshots": snapshots, "tests": tests})
    (PRIVATE / "cases.json").write_text(json.dumps(cases, ensure_ascii=False, indent=1), encoding="utf-8")

    metrics = []
    for length in (1, 2, 3, 5):
        for kind in ("meetings", "call"):
            metrics.append('metrics["%s_right_%ds"] = { value: sum(%s_right_%d) / sum(%s_tests_%d), unit: "ratio", better: "higher" }' % (kind, length, kind, length, kind, length))
    metrics += ['metrics["ms_per_clip"] = { value: p50(ms), unit: "ms", better: "lower" }',
                'metrics["model_errors"] = { value: sum(model_error), unit: "cases", better: "lower" }']
    samples = ["metrics.%s_%s_%d = evidence.kind === %s ? evidence.%s_%d : undefined" % (kind, what, length, q(kind), what, length)
               for kind in ("meetings", "call") for what in ("right", "tests") for length in (1, 2, 3, 5)]
    samples += ["metrics.ms = evidence.ms", "metrics.model_error = evidence.error ? 1 : 0"]
    out = ["# Generated by ../generate.py. The harness binary is a local adapter: no Claude is involved.",
           'description: "whose voice is this"', "params: {model: wespeaker-resnet34}", "harness:", "  type: claude-code",
           "  binary: ../adapter.py", '  model: "{{model}}"', "  use_subscription: api_usage", "  probe: {enabled: false}",
           "defaults:", "  sandbox: home", "  interactive: false", "  timeout: 10m", "defaultScenario:", "  testdata: ./testdata",
           "  checks:", "    - type: custom:exec", '      command: ["python3", "-I", "../grade.py"]', '      timeout: "60s"',
           "      metric: speaker", "      metrics:"]
    out += ["        - " + q(s) for s in samples] + ["metrics:"] + ["  - " + q(m) for m in metrics] + ["scenarios:"]
    for case in cases:
        out += ["  - name: " + q(case["id"]), "    description: " + q("%d stretches against %d saved voices" % (len(case["tests"]), len(case["snapshots"]))),
                "    prompt: " + q("Whose voice is " + case["id"]), "    vars: {case: %s}" % q(case["id"]), "    harness:", "      args: [--case, %s]" % q(case["id"])]
    (PRIVATE / "madbench.yaml").write_text("\n".join(out) + "\n", encoding="utf-8")
    (PRIVATE / "testdata").mkdir(exist_ok=True)
    # The controls read the answers from their working directory; madbench keeps them out of the rest of the disk.
    (PRIVATE / "testdata/cases.json").write_text(json.dumps([{**c, "snapshots": {n: [] for n in c["snapshots"]}} for c in cases], ensure_ascii=False), encoding="utf-8")
    for kind in ("meetings", "stranger", "call"):
        own = [c for c in cases if c["kind"] == kind]
        print("%-9s %2d voices %3d stretches  %s" % (kind, len(own), sum(len(c["tests"]) for c in own), ", ".join(sorted({c["person"] or "?" for c in own}))))


if __name__ == "__main__":
    main()
