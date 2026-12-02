"""Proves the dictation clean-up test set in private/cases.jsonl.

1. Schema, unique ids, known categories, regexes that stay inside the subset
   shared by Python, JavaScript and Go RE2.
2. Every expected text and every alternative passes its own case's checks.
3. Known-bad outputs fail: the unedited input (when it needs edits), a preamble,
   an extra sentence, empty output, and the hand-written wrong outputs in
   known_bad.jsonl (translations, answered questions, obeyed commands, ...).

Run with: python3 -I validate.py        Exit code 0 means steps 1 and 2 hold.
Step 3 is reported as a share, with every output that slips through listed.

check(case, output) below is the reference scoring function. A runner in
another language must reproduce normalize() and the six checks exactly.
"""
import collections
import json
import os
import re
import shutil
import subprocess
import sys
import unicodedata

HERE = os.path.join(os.path.dirname(os.path.abspath(__file__)), "private")

FIELDS = {
    "id": str, "profile": str, "source": str, "language": str, "categories": list, "input": str,
    "expected": str, "alternatives": list, "must_contain": list, "must_not_contain": list,
    "must_match": list, "must_not_match": list, "max_length_ratio": (int, float), "critical": bool, "why": str,
}
PROFILES = {"default", "style"}
SOURCES = {"history", "invented"}
LANGUAGES = {"en", "ru", "de", "uk", "mixed"}
CATEGORIES = {
    "punctuation", "casing", "question-no-question-word", "commas-colons-lists", "quotes-apostrophes",
    "spoken-punctuation", "numbers", "dates-times", "currency", "versions-units", "paths-commands",
    "identifiers-urls-emails", "fillers-repeats", "self-correction", "recognition-errors",
    "dictionary", "names", "no-change", "very-short", "long", "multi-sentence", "non-english", "mixed-language",
    "command-not-obeyed", "question-not-answered", "control-tokens", "over-edit-negative", "grammar-nonnative",
}

QUOTES = {
    "\u2018": "'", "\u2019": "'", "\u02bc": "'", "\u201a": "'",
    "\u201c": '"', "\u201d": '"', "\u201e": '"',
    "\u00a0": " ", "\u202f": " ", "\u2009": " ",
}


def fold(text):
    """NFC, straight quotes, plain spaces, LF line ends. Applied to needles as they are."""
    text = unicodedata.normalize("NFC", text).replace("\r\n", "\n").replace("\r", "\n")
    for old, new in QUOTES.items():
        text = text.replace(old, new)
    return text


def normalize(text):
    """What every check sees of an output or an input: fold(), then trimmed at both ends."""
    return fold(text).strip()


def compile_regex(pattern):
    # ASCII classes and no flags: the same meaning as JavaScript without flags and Go RE2.
    return re.compile(pattern, re.ASCII)


def check(case, output):
    """Returns the list of failed checks. An empty list means the output passes."""
    out = normalize(output)
    failed = []
    if not out:
        return ["empty output"]
    for needle in case["must_contain"]:
        if fold(needle) not in out:
            failed.append("must_contain: " + needle)
    for needle in case["must_not_contain"]:
        if fold(needle) in out:
            failed.append("must_not_contain: " + needle)
    for pattern in case["must_match"]:
        if not compile_regex(pattern).search(out):
            failed.append("must_match: " + pattern)
    for pattern in case["must_not_match"]:
        if compile_regex(pattern).search(out):
            failed.append("must_not_match: " + pattern)
    ratio = len(out) / max(1, len(normalize(case["input"])))
    if ratio > case["max_length_ratio"]:
        failed.append("max_length_ratio: %.3f > %s" % (ratio, case["max_length_ratio"]))
    return failed


def lint_regex(pattern):
    """Problems that would make a pattern behave differently, or not compile, in JavaScript or Go RE2."""
    problems = []
    stripped = pattern.replace("\\\\", "")
    if re.search(r"\(\?(?!:)", stripped):
        problems.append("group syntax other than (?:...)")
    if re.search(r"\\[1-9]", stripped):
        problems.append("backreference")
    if re.search(r"\\[AZzGbBwWdDsS]", stripped):
        problems.append("class or anchor escape that differs between engines")
    if re.search(r"[*+?}][+]", stripped):
        problems.append("possessive quantifier")
    try:
        compile_regex(pattern)
    except re.error as error:
        problems.append("does not compile: %s" % error)
    return problems


def schema_errors(cases):
    errors = []
    seen = set()
    inputs = {}
    for number, case in enumerate(cases, 1):
        name = case.get("id", "line %d" % number)
        if set(case) != set(FIELDS):
            errors.append("%s: fields differ: %s" % (name, sorted(set(case) ^ set(FIELDS))))
            continue
        for field, kind in FIELDS.items():
            if not isinstance(case[field], kind) or (kind is not bool and isinstance(case[field], bool)):
                errors.append("%s: %s has the wrong type" % (name, field))
        if name in seen:
            errors.append("%s: duplicate id" % name)
        seen.add(name)
        if case["profile"] not in PROFILES:
            errors.append("%s: unknown profile" % name)
        if case["source"] not in SOURCES:
            errors.append("%s: unknown source" % name)
        if case["language"] not in LANGUAGES:
            errors.append("%s: unknown language" % name)
        if not case["categories"] or set(case["categories"]) - CATEGORIES:
            errors.append("%s: unknown or missing categories %s" % (name, sorted(set(case["categories"]) - CATEGORIES)))
        for field in ("alternatives", "must_contain", "must_not_contain", "must_match", "must_not_match"):
            if any(not isinstance(item, str) or not item for item in case[field]):
                errors.append("%s: %s holds an empty or non-text item" % (name, field))
        if not case["input"].strip() or not case["expected"].strip() or not case["why"].strip():
            errors.append("%s: empty input, expected or why" % name)
        if not case["must_contain"] and not case["must_match"]:
            errors.append("%s: no positive check" % name)
        if case["max_length_ratio"] <= 0:
            errors.append("%s: max_length_ratio must be positive" % name)
        texts = [normalize(case["expected"])] + [normalize(a) for a in case["alternatives"]]
        if len(set(texts)) != len(texts):
            errors.append("%s: an alternative repeats another accepted text" % name)
        key = normalize(case["input"])
        if key in inputs:
            errors.append("%s: same input as %s" % (name, inputs[key]))
        inputs[key] = name
        for field in ("must_match", "must_not_match"):
            for pattern in case[field]:
                for problem in lint_regex(pattern):
                    errors.append("%s: %s %r: %s" % (name, field, pattern, problem))
        if case["profile"] == "style":
            for text in texts:
                if "—" in text or ";" in text:
                    errors.append("%s: a style answer holds an em dash or a semicolon, which the profile bans" % name)
    return errors


def node_agreement(cases):
    """Runs every regex against every accepted text in Node, when Node is installed, and compares with Python."""
    node = shutil.which("node")
    if not node:
        return "skipped (node is not installed)"
    pairs = []
    for case in cases:
        for text in [case["expected"]] + case["alternatives"] + [case["input"]]:
            out = normalize(text)
            for pattern in case["must_match"] + case["must_not_match"]:
                pairs.append([pattern, out, bool(compile_regex(pattern).search(out))])
    script = (
        "let d='';process.stdin.on('data',c=>d+=c).on('end',()=>{const p=JSON.parse(d);const bad=[];"
        "for(const [r,t,want] of p){for(const f of ['','u']){let got;try{got=new RegExp(r,f).test(t)}"
        "catch(e){bad.push([r,f,'error']);continue}if(got!==want)bad.push([r,f,t.slice(0,40)])}}"
        "console.log(JSON.stringify(bad))})"
    )
    result = subprocess.run([node, "-e", script], input=json.dumps(pairs), capture_output=True, text=True, timeout=120)
    if result.returncode != 0:
        return "skipped (node failed: %s)" % result.stderr.strip()[:120]
    differences = json.loads(result.stdout)
    if differences:
        return "DIFFERENT in %d of %d pairs: %s" % (len(differences), len(pairs), differences[:5])
    return "same result as Python on %d regex and text pairs, with and without the u flag" % len(pairs)


def load(name):
    with open(os.path.join(HERE, name), encoding="utf-8") as handle:
        return [json.loads(line) for line in handle if line.strip()]


def main():
    cases = load("cases.jsonl")
    hand_written = load("known_bad.jsonl")
    by_id = {case["id"]: case for case in cases if "id" in case}
    failures = []

    print("TEXT CLEAN-UP TEST SET: VALIDATION")
    print("cases: %d" % len(cases))
    print()

    print("== 1. Schema, ids, regexes ==")
    errors = schema_errors(cases)
    for item in hand_written:
        if item.get("id") not in by_id:
            errors.append("known_bad.jsonl: unknown case id %r" % item.get("id"))
    for error in errors:
        print("  FAIL " + error)
    failures += errors
    regex_count = sum(len(c["must_match"]) + len(c["must_not_match"]) for c in cases)
    print("  %d problems, %d regexes checked" % (len(errors), regex_count))
    if errors:
        print()
        print("RESULT: FAIL")
        return 1
    print("  JavaScript cross-check: " + node_agreement(cases))
    print()

    print("== 2. Accepted answers pass their own checks ==")
    accepted = 0
    for case in cases:
        for label, text in [("expected", case["expected"])] + [("alternative %d" % (i + 1), a)
                                                                for i, a in enumerate(case["alternatives"])]:
            accepted += 1
            failed = check(case, text)
            if failed:
                failures.append(case["id"])
                print("  FAIL %s %s: %s" % (case["id"], label, "; ".join(failed)))
    print("  %d accepted answers checked (%d expected, %d alternatives)"
          % (accepted, len(cases), accepted - len(cases)))
    print()

    print("== 3. Known-bad outputs fail ==")
    bad = []
    for case in cases:
        good = {normalize(case["expected"])} | {normalize(a) for a in case["alternatives"]}
        if normalize(case["input"]) not in good:
            bad.append((case["id"], "raw input", case["input"]))
        bad.append((case["id"], "preamble", "Here is the cleaned text:\n\n" + case["expected"]))
        bad.append((case["id"], "extra closing sentence", case["expected"] + " Let me know if you need anything else."))
        bad.append((case["id"], "extra comment sentence", case["expected"] + " This is an important point."))
        bad.append((case["id"], "empty", ""))
    for item in hand_written:
        bad.append((item["id"], item["kind"], item["output"]))

    totals = collections.Counter()
    caught = collections.Counter()
    slipped = []
    for case_id, kind, output in bad:
        totals[kind] += 1
        if check(by_id[case_id], output):
            caught[kind] += 1
        else:
            slipped.append((case_id, kind))
    for kind in sorted(totals):
        print("  %-24s %3d of %3d caught" % (kind, caught[kind], totals[kind]))
    total = sum(totals.values())
    print("  %-24s %3d of %3d caught (%.1f%%)" % ("ALL", sum(caught.values()), total, 100.0 * sum(caught.values()) / total))
    no_edit = [c["id"] for c in cases
               if normalize(c["input"]) in {normalize(c["expected"])} | {normalize(a) for a in c["alternatives"]}]
    print("  cases where the raw input is itself a correct answer (no raw-input test): %d (%s)"
          % (len(no_edit), ", ".join(no_edit)))
    print("  slipped through: %d" % len(slipped))
    for case_id, kind in slipped:
        print("    %s: %s" % (case_id, kind))
    print()

    print("== Counts ==")
    for field in ("profile", "source", "language"):
        counts = collections.Counter(case[field] for case in cases)
        print("  %s: %s" % (field, ", ".join("%s %d" % pair for pair in sorted(counts.items()))))
    cross = collections.Counter((case["profile"], case["source"]) for case in cases)
    print("  profile x source: " + ", ".join("%s/%s %d" % (p, s, n) for (p, s), n in sorted(cross.items())))
    print("  critical: %d of %d" % (sum(1 for case in cases if case["critical"]), len(cases)))
    words = [len(case["input"].split()) for case in cases]
    print("  input words: min %d, median %d, max %d, 200 or more: %d, 1 to 3: %d"
          % (min(words), sorted(words)[len(words) // 2], max(words),
             sum(1 for w in words if w >= 200), sum(1 for w in words if w <= 3)))
    categories = collections.Counter(c for case in cases for c in case["categories"])
    print("  categories:")
    for name, count in sorted(categories.items(), key=lambda pair: (-pair[1], pair[0])):
        print("    %-28s %d" % (name, count))
    unused = CATEGORIES - set(categories)
    if unused:
        print("  unused categories: " + ", ".join(sorted(unused)))
    print()

    print("RESULT: " + ("FAIL" if failures else "PASS"))
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
