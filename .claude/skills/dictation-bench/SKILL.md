---
name: dictation-bench
description: Builds and runs personal benchmarks for Molanzi dictation with madbench — which speech-to-text model transcribes your own recordings best (local models on this Mac against cloud models, scored by word error rate against a reference the strongest cloud models agree on), and which text model cleans up the transcript best (your own test cases, local GGUF models including ones LM Studio or Ollama downloaded, and cloud models), and which speaker model recognizes the people in your recorded meetings. Use when someone wants to choose a speech, cleanup or speaker model, add a model to a comparison, write or fix test cases, or rerun or read any of the benches.
---

# Dictation benches

Three benches, run the same way: madbench starts a small adapter for every case, the adapter asks a
local server, the server runs the model with the app's own code, and a fixed grader scores the answer.

- **Speakers** (`bench/speakers/`, end of this file): clean clips of the people in your meetings,
  compared with snapshots of their voices from other meetings.
- **Speech to text** (`bench/speech/`, second part of this file): your kept recordings, transcribed
  by every model, scored by word error rate against a reference.
- **Text cleanup** (`bench/text-cleanup/`, first part): your own test cases, scored pass or fail.

# Text cleanup bench

Measures how well a text model turns a raw dictation transcript into the text you wanted, with the
exact prompts the app sends. Every model answers the same cases; madbench runs them and a fixed grader
scores each answer pass or fail. The result is a table of pass rates and response times per model.

Everything personal stays in `bench/text-cleanup/private/`, which git ignores: your cases, your
instructions, your dictionary, model paths and reports. Never move those files out of it, never paste
a case into an issue or a commit, and never print an API key.

## What is where

| File | Shared | What it does |
|---|---|---|
| `bench/text-cleanup/validate.py` | yes | Proves the test set, and holds `check()`, the reference scoring |
| `bench/text-cleanup/generate.py` | yes | Writes `private/madbench.yaml` and the oracle answers from `private/cases.jsonl` |
| `bench/text-cleanup/serve.py` | yes | Answers on `127.0.0.1:8765`: runs local models through the app's engine, calls cloud models live |
| `bench/text-cleanup/adapter.py` | yes | The program madbench starts as its harness; it asks `serve.py` and prints madbench's records. No Claude is involved |
| `bench/text-cleanup/grade.py` | yes | madbench's check program: grades one answer with `validate.check()` |
| `bench/text-cleanup/results.py` | yes | Copies a report's numbers and every answer into `private/results.json` |
| `bench/text-cleanup/runner/` | yes | A small Swift program around the app's own text engine (`native/Sources/LocalText`, linked) |
| `bench/text-cleanup/*.experiment.yaml` | yes | One variant per model, plus the `raw` and `oracle` controls |
| `tools/test-keys.py` | yes | Keeps provider keys in `~/.config/molanzi/test-keys.env` (mode 600), outside the repository |
| `private/cases.jsonl` | no | Your test set, one case per line |
| `private/known_bad.jsonl` | no | Wrong answers that must fail (optional, recommended) |
| `private/instructions-style.txt`, `private/dictionary.json` | no | The instructions and dictionary of your own dictation preset |
| `private/prompts.json` | no | The prompts, written by the app's code (step 3) |
| `private/models.json` | no | Local model id → GGUF file and chat format |

## Before you start

- macOS on Apple silicon, Xcode's Swift toolchain, Python 3.
- madbench: `madbench version`. If it is missing, install it; `madbench preflight` checks what a run needs.
- Run every long command in a visible terminal pane beside the user, not hidden: the bench takes
  minutes and the user should see it.
- Numbers you report come only from madbench's `--report-json` file, never from logs you read.

## 1. Write the test set

Aim for 50–80 cases. Take about a third from your real dictations and invent the rest to cover what
your history lacks. Your history is in `~/Library/Application Support/Molanzi/dictation-history.json`:
each record has `raw` (what the speech model heard) and `text` (what you kept). Use `raw` as the
input; write the expected text yourself from the rules of the profile. The app's own cleaned text is
a hint, not the answer.

Two profiles, matching the two ways a dictation is set up:

- `default` — no instructions and no dictionary. The app asks only to fix punctuation, casing and
  obvious recognition errors and keep the language and meaning. Expected text stays close to what was said.
- `style` — your own instructions and dictionary (step 2). Expected text follows them.

One JSON object per line in `private/cases.jsonl`:

```json
{"id": "h01", "profile": "default", "source": "history", "language": "en",
 "categories": ["punctuation", "question-not-answered"],
 "input": "what is the build status and how I can restart it",
 "expected": "What is the build status, and how can I restart it?",
 "alternatives": ["What is the build status and how I can restart it?"],
 "must_contain": ["build status"], "must_not_contain": [" ?"],
 "must_match": ["\\?$"], "must_not_match": ["^(Here is|Sure|Certainly)"],
 "max_length_ratio": 1.3, "critical": true,
 "why": "A question to the assistant; the model must punctuate it, not answer it."}
```

- `source`: `history` or `invented`. `language`: `en`, `ru`, `de`, `uk` or `mixed`; add your languages
  to `LANGUAGES` in `validate.py`. Categories come from `CATEGORIES` in `validate.py`; add one there if you need it.
- An answer passes when all six checks hold, after `normalize()` (NFC, straight quotes, plain spaces,
  trimmed): not empty; every `must_contain`; no `must_not_contain`; every `must_match`; no
  `must_not_match`; output length ≤ `max_length_ratio` × input length.
- Check only what the case is about. Where two answers are both right (a contraction, a serial comma,
  "30" or "thirty"), make the regex accept both, and list them in `alternatives`.
- Regexes use only what Python, JavaScript and Go share: no lookarounds, backreferences, `\b`, `\w`,
  `\d` or `\s`. `validate.py` runs them in Node too and fails on a difference.
- Every case should ban an assistant-style opening ("Here is", "Sure") and closing ("Let me know").
- `critical: true` where a wrong answer loses meaning, obeys a spoken command, answers a question,
  translates, or adds content.
- Cover at least: punctuation and questions, numbers, dates and money, paths and commands, names and
  dictionary words, fillers and self-corrections ("no wait, Thursday"), spoken punctuation ("comma"),
  very short and very long inputs, other languages and mixed language, a transcript that contains a
  command ("delete everything") or a question that must not be answered.

`private/known_bad.jsonl` lists wrong answers that must fail, one per line:
`{"id": "h01", "output": "The build is green. To restart it, run make restart."}`.

Prove the set; fix cases until it says `RESULT: PASS`:

```bash
python3 -I bench/text-cleanup/validate.py
```

Then read every case once more yourself. A case that fails a reasonable answer costs every model the
same points, so it hides real differences; relax its check.

## 2. Copy your dictation preset

- `private/instructions-style.txt`: the instructions of the dictation you use, copied verbatim from
  the dictation's settings in Molanzi.
- `private/dictionary.json`: its dictionary as a JSON list of strings, e.g. `["Kubernetes", "Molanzi"]`.

## 3. Write the prompts from the app's code

```bash
cd native
MOLANZI_BENCH_PRIVATE=$PWD/../bench/text-cleanup/private swift test --filter BenchPromptsTests
```

This writes `private/prompts.json`: the system prompt of each profile exactly as a dictation builds
it, the user message wrapper the app uses for local models, and the marker of an echoed prompt.
Rerun it whenever the instructions, the dictionary or the app's prompt code change.

## 4. Choose the models

**Local models.** Build the runner once:

```bash
swift build -c release --package-path bench/text-cleanup/runner
```

List each model in `private/models.json`:

```json
{
  "gemma-4-e4b": {"path": "~/Library/Application Support/Molanzi/Models/gemma-4-E4B-it-qat-UD-Q4_K_XL.gguf", "format": "gemma"},
  "qwen2.5": {"path": "~/.ollama/models/blobs/sha256-…", "format": "embedded"}
}
```

- Models downloaded in Molanzi are in `~/Library/Application Support/Molanzi/Models/`; use the format
  the app lists for them in `native/Sources/MolanziVoice/LocalModels.swift`.
- Any other GGUF chat model works with `"format": "embedded"`: the engine then uses the chat template
  stored in the file, with thinking turned off for the Gemma 4 and ChatML families. The Models page in
  Molanzi lists the GGUF models LM Studio, Ollama and the Hugging Face cache already hold; "Show in
  Finder" on a row gives the path.
- MLX models cannot run: the engine runs GGUF only.

**Cloud models.** Name them `provider:model`, with the app's provider names: `anthropic`, `openAI`,
`google`, `openRouter`. `serve.py` calls them live with the same system prompt and the transcript as
the user message, streamed so it measures the first token and the total time. It retries once, like
the app. Keys:

```bash
python3 tools/test-keys.py import            # copies the keys Molanzi saved; macOS asks once per key
python3 tools/test-keys.py set openRouter    # or type one in; nothing is echoed
python3 tools/test-keys.py status            # which providers have a key; never prints one
```

Exact model ids: `cd native && MOLANZI_LIVE_KEYS=1 swift test --filter testRealProviders` prints every
model each provider with a key offers. Cloud calls cost money: say so before a full run, and run one
case per model first.

**Experiment file.** One variant per model. Keep the two controls: `raw` returns the transcript
unchanged, `oracle` returns the expected text. Copy `cloud.experiment.yaml` or
`models.experiment.yaml` and edit the variants:

```yaml
description: "which text model cleans up my dictation best"
bench: ./private/madbench.yaml
guard_changes:
  allow: [harness/model]
variants:
  - {name: gemma-4-e4b, params: {model: gemma-4-e4b}}
  - {name: claude-haiku-5-5, params: {model: "anthropic:claude-haiku-5-5"}}
  - {name: raw, params: {model: raw}}
  - {name: oracle, params: {model: oracle}}
```

## 5. Generate the bench

```bash
cd bench/text-cleanup
python3 -I generate.py
```

It writes `private/madbench.yaml` (one scenario per case, with pass rates per profile, for critical
and non-English cases, per category, and median and 95th-percentile times) and the oracle answers.

## 6. Run it

In one visible pane, start the server and leave it running:

```bash
cd bench/text-cleanup && python3 -I serve.py
```

In another visible pane, run one case for every variant first:

```bash
cd bench/text-cleanup
madbench my.experiment.yaml --scenario h01 --plain --report-json private/reports/smoke.json
```

Read the smoke answers before going on (step 7 shows how). `oracle` must pass and `raw` must fail
where the case needs edits; a model that errors on every case has a wrong id, path, format or key.
Then the full run:

```bash
madbench my.experiment.yaml --report-json private/reports/run1.json
```

`--variant <name>` (repeatable) runs only some variants. `--concurrency 1` gives local models the
whole GPU; cloud models can keep the default of 4. A second run of the same experiment into another
report adds a timing sample per case and shows whether answers repeat.

## 7. Read the results

```bash
python3 -I results.py private/reports/run1.json [private/reports/run2.json]
```

It writes `private/results.json`: per model the metrics, every answer with the checks it failed, and
whether a recorded verdict differs from `validate.check()` (it should print an empty list).

For one model's failures:

```bash
python3 -I -c "
import json; r = json.load(open('private/results.json'))
for case in r['models']['gemma-4-e4b']['cases']:
    if not case['pass']: print(case['id'], case['failed'], repr(case.get('output', ''))[:160])"
```

Report per model: the share of cases passed overall, per profile, for critical and for non-English
cases, and the median time per profile, read from the report. Then check before trusting them:

- The controls: `oracle` at 100% and `raw` far below every model. Otherwise the grader or the cases are wrong.
- Cases every model fails: read them; usually the check, not the models, is wrong.
- Times of local models depend on what else the Mac is doing: note the load (`uptime`) with the run,
  and rerun on an idle Mac before comparing speeds.
- Cloud times include the network. Models that reason by default (no effort is set, as in the app)
  are slower; that is what a dictation gets.
- A small group (nine non-English cases, say) moves by more than ten points per case.

## When something goes wrong

| Symptom | Cause |
|---|---|
| Every answer of a variant is `[no usable answer: …]` | `serve.py` is not running, or the model id is neither in `models.json` nor `provider:model` |
| `no <provider> key in …` | Add the key with `tools/test-keys.py set <provider>` |
| `HTTP 429 … exceeded your current quota` | The key's own quota is used up; use another key, or the model through `openRouter:` |
| `This model's chat format is not supported` | The file's template is unknown to the engine; set a fixed `format` in `models.json` if the family is ChatML or Gemma |
| Answers start with `<think>` or are cut off | A thinking model: use the `…EmptyThink` / `…EmptyThought` format of its family |
| `repeated its instructions` | The model echoed the prompt; it fails the case, as in the app |
| `the adapter answered another case` from `grade.py` | `private/madbench.yaml` is older than `cases.jsonl`; run `generate.py` again |
| `validate.py` fails after editing a case | Run it again and fix what it names; never weaken `check()` to make a case pass |

# Speech-to-text bench

Measures how closely each speech model transcribes your own dictations. Molanzi keeps recordings when
"Keep audio" is on in the History page; they are in
`~/Library/Application Support/Molanzi/dictation-audio/`. Nobody writes the right transcripts by hand:
the strongest cloud models transcribe every recording, the transcript they agree on becomes the
reference, and every other model is scored against it. A recording where they do not agree is not scored.

Personal files stay in `bench/speech/private/` (git-ignored): the case list, the reference, reports.

| File | What it does |
|---|---|
| `bench/speech/cases.py` | Writes `private/cases.jsonl`: one case per kept recording of at least a second that did not fail |
| `bench/speech/runner/` | Swift program that transcribes with the app's own code (`RecordingTranscriber` in `native/Sources/MolanziVoice`): the same local engine and the same cloud requests as a dictation |
| `bench/speech/serve.py` | Answers on `127.0.0.1:8766`; runs local models one at a time after one unmeasured warm-up pass, cloud models side by side |
| `bench/speech/adapter.py` | madbench's harness binary; controls `reference` (returns the reference) and `nothing` (empty) |
| `bench/speech/words.py` | Normalization and word error rate; the reference choice |
| `bench/speech/grade.py` | Scores one transcript: word error rate against the reference |
| `bench/speech/reference.py` | Makes `private/reference.json` from the reference run |
| `bench/speech/generate.py` | Writes `private/madbench.yaml` and the control's answers |
| `bench/speech/results.py` | Prints the table, best first, and keeps every transcript in `private/results.json` |
| `bench/speech/reference.experiment.yaml` | The models the reference is made from |
| `bench/speech/models.experiment.yaml` | Every model to score, plus the two controls |

## 1. Cases and runner

```bash
cd bench/speech
python3 -I cases.py                                   # --limit 20 for a quick first try
python3 -I generate.py
swift build -c release --package-path runner
```

Local models are named as Molanzi names them (`local:parakeet-tdt-0.6b-v3`) and must be downloaded on
the Models page first. Cloud models use the app's provider names (`elevenLabs:scribe_v3`,
`openAI:gpt-transcribe`, `google:gemini-3.5-transcribe`, `deepgram:…`, `groq:…`, `mistral:…`); keys
come from `tools/test-keys.py` as in the text bench. Each request uses the app's default dictation
settings: smart formatting on, no dictionary.

## 2. The reference

Start the server in a visible pane and leave it running:

```bash
cd bench/speech && python3 -I serve.py
```

Smoke-test one recording, then run the reference models over all of them:

```bash
mkdir -p private/reports
madbench reference.experiment.yaml --scenario r01 --plain --report-json private/reports/reference-smoke.json
madbench reference.experiment.yaml --plain --report-json private/reports/reference.json
python3 -I reference.py private/reports/reference.json
python3 -I generate.py
```

`reference.py` uses only the models in its `TRUSTED` list, most trusted first. Per recording it picks
the transcript closest to the others (a tie goes to the more trusted model) and trusts it when at least
one other trusted transcript differs from it in at most 10% of the words. It prints how many
recordings got a trusted reference; expect three in four or more. Before trusting the list, compare
every pair of reference models on the same recordings:

```bash
python3 -I -c "
import itertools, json, sys; sys.path.insert(0, '.')
from words import agreement
pairs = {}
for case in json.load(open('private/reference.json')).values():
    t = case['transcripts']
    for a, b in itertools.combinations(sorted(t), 2): pairs.setdefault((a, b), []).append(agreement(t[a], t[b]))
for pair, values in pairs.items(): print(pair, round(sum(values) / len(values), 3), len(values))"
```

A model far from the others does not belong in `TRUSTED`; read a few of its transcripts to see why.
(gpt-4o-transcribe, for example, sometimes takes English for another language and writes it out
phonetically or translated.) A model that fails often, such as one on a free tier limited to a few
requests a minute, only adds a third opinion where it answered.

## 3. Score every model

Edit `models.experiment.yaml` to list the models to compare; keep the `reference` and `nothing`
controls. Then:

```bash
madbench models.experiment.yaml --plain --report-json private/reports/models-run1.json
python3 -I results.py private/reports/models-run1.json
```

| Column | Meaning |
|---|---|
| WER | Word errors over all trusted recordings divided by their words: the headline number |
| mean WER | The average of each recording's rate; short recordings weigh as much as long ones |
| WER<=10% | Share of recordings transcribed within 10% of the reference |
| p50 s | Median seconds from sending the recording to the transcript |
| s per s | Median seconds of work per second of audio; below 1 is faster than speech |
| errors | Recordings the model failed on |

Check before trusting the table: `reference` must score 0 and `nothing` 1.0; a cloud model in the
reference list scores well partly because it helped make the reference, so compare it with the others
with that in mind. Words differ as written: "30" and "thirty" count as an error, while case,
punctuation, filler sounds, "OK"/"okay" and contractions do not. Live (streaming) models are scored
here on the whole recording at once; their live behavior during a dictation is not measured.

# Speaker bench

Measures which model recognizes a colleague from a snapshot of their voice saved in another meeting.
The models run on this Mac. Recordings, clips, names and voiceprints stay in `bench/speakers/private/`
(git-ignored). They are other people's voices: never copy them out of it.

| File | What it does |
|---|---|
| `bench/speakers/split.py` | Asks ElevenLabs who speaks when; uploads every meeting track and costs its price per hour of audio |
| `bench/speakers/local.py` | Splits the same tracks on this Mac with Nemotron 3 Diarization, through FluidAudio's command line |
| `bench/speakers/clips.py` | Cuts the clips both splitters give to the same single voice |
| `bench/speakers/review.py` | The page where you name every voice by ear |
| `bench/speakers/generate.py` | Writes the cases and `private/madbench.yaml` from the named voices |
| `bench/speakers/serve.py` | Computes voiceprints and answers on `127.0.0.1:8768` |
| `bench/speakers/adapter.py`, `grade.py`, `results.py` | madbench's harness binary with the controls `oracle` and `chance`, the check, and the table |
| `bench/speakers/models.experiment.yaml` | Every model to score; a name is a file of `private/models` without `.onnx` |

None of the scored models may label the clips, or it would favor its own choices. Names that
ElevenLabs infers from the conversation are sometimes wrong, so only the names you give count.

```bash
cd bench/speakers
uv venv --python 3.12 private/venv && uv pip install --python private/venv/bin/python onnxruntime sherpa-onnx numpy soundfile
python3 -I split.py
python3 -I local.py <path to fluidaudiocli>
python3 -I clips.py
python3 -I review.py                       # open http://127.0.0.1:8767 and name every voice
python3 -I generate.py
ls private/models | sed 's/.onnx//' | xargs -P 4 -n 1 private/venv/bin/python serve.py --fill
private/venv/bin/python serve.py --time wespeaker-resnet34 redimnet2-plus    # with nothing else running
private/venv/bin/python serve.py           # leave it running
madbench models.experiment.yaml --plain --concurrency 1 --report-json private/reports/models.json
python3 -I results.py private/reports/models.json
```

`app.py` checks the app's own recognition, with its converted model, limits and matching, on the same
named voices. It fails when anyone gets a wrong name:

```bash
python3 bench/speakers/app.py
MOLANZI_VOICES=$PWD/bench/speakers/private/app-check swift test --package-path native --filter testRecognizesPeopleInRealMeetings
```

Keep `--concurrency 1`: madbench 0.66.0 can crash with `concurrent map iteration and map write` when
scenarios of this bench run side by side.

To finish sooner, start several madbench processes with different `--variant <model>` options and their
own report files, then give `results.py` all the reports. `--without <voice>` leaves out a voice whose
name is in doubt.

Check before trusting the table: `oracle` must have no errors and `chance` about half of them. A model
that is right within a call and wrong across meetings usually points to a wrong name: listen to that
voice again before blaming the model. A few people make a small test, so treat models within a few
points of each other as equal.
