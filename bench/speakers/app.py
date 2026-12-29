"""Writes the named voices as cases for the app's own recognition test.

    python3 bench/speakers/app.py
    MOLANZI_VOICES=$PWD/bench/speakers/private/app-check swift test --package-path native --filter testRecognizesPeopleInRealMeetings
"""
import json, pathlib

PRIVATE = pathlib.Path(__file__).resolve().parent / "private"
STORE = pathlib.Path.home() / "Library/Application Support/Molanzi"


def main():
    people, voices = (json.loads((PRIVATE / name).read_text()) for name in ("people.json", "voices.json"))
    meetings = {m["id"][:8]: m for m in json.loads((STORE / "meetings.json").read_text())}
    cases = []
    for file in sorted((PRIVATE / "splits").glob("*-them.elevenlabs.json")):
        meeting = file.name.split("-")[0]
        audio = next(STORE / "meeting-audio" / a["fileName"] for a in meetings[meeting]["audio"] if a["speaker"] == "them")
        turns = []
        for word in json.loads(file.read_text())["words"]:
            if word["type"] != "word":
                continue
            if turns and turns[-1][0] == word["speaker_id"] and word["start"] - turns[-1][2] < 1:
                turns[-1][2] = word["end"]
            else:
                turns.append([word["speaker_id"], word["start"], word["end"]])
        for speaker in sorted({t[0] for t in turns}):
            key = "%s-them-%s" % (meeting, speaker.replace("speaker_", ""))
            person = people.get(key, {})
            if person.get("skip") or not person.get("name"):
                continue
            # Recordings of one call on one day count as one session.
            session = "%s %d" % (voices[key]["meeting"], voices[key]["start"] // 86400)
            cases.append({"audio": str(audio), "person": person["name"].strip(), "session": session,
                          "spans": [[a, b] for s, a, b in turns if s == speaker and b > a]})
    (PRIVATE / "app-check").mkdir(exist_ok=True)
    (PRIVATE / "app-check/cases.json").write_text(json.dumps(cases))
    print(len(cases), "voices of", len({c["person"] for c in cases}), "people")


if __name__ == "__main__":
    main()
