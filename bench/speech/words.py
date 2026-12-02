"""Word error rate, and the reference made from several transcripts.

words() is what both sides of a comparison go through: lower case, no punctuation, no filler
sounds, hyphens and slashes as spaces, contractions spelled out, "ok" as "okay". Numbers are
compared as written: "30" and "thirty" differ.
"""
import re
import unicodedata

FILLERS = {"um", "uh", "erm", "er", "hmm", "mm", "ah", "eh", "uhm", "mhm"}
# Two spellings of the same spoken words.
SAME = {"ok": "okay", "won't": "will not", "can't": "can not", "cannot": "can not", "i'm": "i am", "let's": "let us"}
ENDINGS = [("n't", " not"), ("'re", " are"), ("'ll", " will"), ("'ve", " have")]


def spelled(word):
    if word in SAME:
        return SAME[word]
    for ending, full in ENDINGS:
        if word.endswith(ending):
            return word[: -len(ending)] + full
    return word


def words(text):
    text = unicodedata.normalize("NFKC", text).lower().replace("’", "'")
    text = re.sub(r"[-/_]", " ", text)
    text = re.sub(r"[^\w\s']", " ", text)
    found = [w.strip("'") for w in text.split() if w.strip("'") and w.strip("'") not in FILLERS]
    return " ".join(spelled(w) for w in found).split()


def errors(reference, hypothesis):
    """Substitutions, deletions and insertions that turn the reference into the hypothesis."""
    ref, hyp = words(reference), words(hypothesis)
    row = list(range(len(hyp) + 1))
    for i, r in enumerate(ref, 1):
        previous, row[0] = row[0], i
        for j, h in enumerate(hyp, 1):
            previous, row[j] = row[j], min(row[j] + 1, row[j - 1] + 1, previous + (r != h))
    return row[-1], len(ref)


def wer(reference, hypothesis):
    count, length = errors(reference, hypothesis)
    return count / length if length else (0.0 if not words(hypothesis) else 1.0)


def agreement(a, b):
    return (wer(a, b) + wer(b, a)) / 2


def reference(transcripts):
    """The transcript closest to all the others, and how far the nearest other one is from it."""
    if not transcripts:
        return None, None
    if len(transcripts) == 1:
        return transcripts[0], None
    # On a tie the earlier transcript wins, so list the most trusted model first.
    best = min(transcripts, key=lambda t: sum(wer(other, t) for other in transcripts))
    others = [t for t in transcripts if t is not best]
    return best, min(agreement(best, t) for t in others)
