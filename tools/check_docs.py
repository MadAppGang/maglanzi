#!/usr/bin/env python3
"""Documentation checker.

Checks README.md, AGENTS.md and docs/*.md:
  1. No CJK characters anywhere, code blocks and inline code included.
  2. No translated copies (*.zh.md, *.en.md) remain.
  3. Every docs/*.md has a 📚 docs-set navigation line near the top.
  4. Every relative link resolves to an existing file.

Usage:
    python3 tools/check_docs.py          # run from anywhere
    python3 tools/check_docs.py -v       # also list the files checked
"""

import argparse
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SKIP_DIRS = {".git", ".build", ".codegraph", "node_modules", ".venv", "__pycache__", "native", "bench"}

LINK_RE = re.compile(r"\[([^\]]+)\]\(([^)\s]+)(?:\s+\"[^\"]*\")?\)")
# CJK symbols and punctuation, CJK unified ideographs, full-width forms.
CJK_RE = re.compile(r"[\u3000-\u303f\u4e00-\u9fff\uff00-\uffef]")
NAV_MARK = "📚"
NAV_WINDOW = 1200  # characters from the start of the file


def collect_docs():
    docs = [ROOT / "README.md", ROOT / "AGENTS.md"]
    docs += sorted((ROOT / "docs").glob("*.md"))
    return [p for p in docs if p.exists()]


def find_translations():
    out = []
    for pattern in ("*.zh.md", "*.en.md"):
        for p in ROOT.rglob(pattern):
            if not any(part in SKIP_DIRS for part in p.relative_to(ROOT).parts):
                out.append(p)
    return sorted(out)


def cjk_lines(text):
    return [(n, line.strip()) for n, line in enumerate(text.splitlines(), 1) if CJK_RE.search(line)]


def broken_links(md, text):
    out = []
    for m in LINK_RE.finditer(text):
        target = m.group(2)
        if target.startswith(("http://", "https://", "#", "mailto:")):
            continue
        path = (md.parent / target.split("#")[0]).resolve()
        if not path.exists():
            out.append(f"[{m.group(1)}]({target})")
    return out


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("-v", "--verbose", action="store_true")
    a = ap.parse_args()

    docs = collect_docs()
    if not docs:
        print("No documents found")
        return 1

    ok = True

    for p in find_translations():
        print(f"❌ translated copy must not exist: {p.relative_to(ROOT)}")
        ok = False

    for md in docs:
        rel = md.relative_to(ROOT)
        text = md.read_text(encoding="utf-8")
        problems = []

        for n, line in cjk_lines(text):
            problems.append(f"CJK text on line {n}: {line[:88]}")

        if md.parent.name == "docs" and NAV_MARK not in text[:NAV_WINDOW]:
            problems.append(f"missing {NAV_MARK} docs-set navigation line near the top")

        for link in broken_links(md, text):
            problems.append(f"broken link {link}")

        if problems:
            ok = False
            print(f"❌ {rel}")
            for prob in problems[:20]:
                print(f"   {prob}")
            if len(problems) > 20:
                print(f"   … {len(problems) - 20} more")
        elif a.verbose:
            print(f"✅ {rel}")

    print(f"{'✅ All checks passed' if ok else '❌ Problems found, see above'} ({len(docs)} files)")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
