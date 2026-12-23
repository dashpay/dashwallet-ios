#!/usr/bin/env python3
"""Fail when a text in the String Catalog reaches Translators without a comment that explains it.

A Translator sees a text without its screen. The comment is all they have: where the text appears, what it is (a
button, a title, a status), what an ambiguous word means there, and what fills each placeholder. The comment is
written in code (`String(localized:comment:)`, `NSLocalizedString(key, comment)`), the build copies it into
DashWallet/Localizable.xcstrings, and the push sends it to the translation service. The convention:
scripts/localization/TRANSLATION_SYNC.md §11.

Every text in use (not stale, not marked do-not-translate) is checked. Xcode joins the comments of a key used in
several places with a line break; each line is checked as its own comment. A place that gives no comment adds no
line, so a new place of a key that already has a comment is not seen here: the review of its pull request is.

  missing      the key has no comment
  too-short    a comment line has fewer than MIN_WORDS words: an area name ("Voting") says nothing about the text
  placeholder  a comment line does not name a placeholder of the key (`%@`, `%lld`, `%1$@` …) as the key writes it,
               a placeholder the key repeats without a position (`%@ … %@`) as many times as the key has it

`--check` (CI) fails on a finding the baseline does not hold, a finding being its key, rule and comment line: the
texts written before this check are accepted until their comments are rewritten, and a new comment line of such a
key is checked. A pull request is checked against the baseline of its base branch (`--baseline`), so it cannot
accept its own findings by recording them. A baseline entry that no longer fails is reported, not failed;
`--write-baseline` records today's findings in scripts/ci/translator_comments_baseline.json.
"""
import argparse
import json
import os
import re
import sys

CATALOG = os.path.join("DashWallet", "Localizable.xcstrings")
BASELINE = os.path.join("scripts", "ci", "translator_comments_baseline.json")
MIN_WORDS = 5
# A printf placeholder as Apple's formatters read one; `%%` is a literal percent sign.
PLACEHOLDER = re.compile(r"%(?:\d+\$)?[-+ #0']*\d*(?:\.\d+)?(?:hh|h|ll|l|q|z|t|j|L)?[@dDiuUxXoOfFeEgGcCsSpaA]")


def placeholders(key):
    """{placeholder: how many times a comment must name it}, in order of first appearance: a positional one (`%1$@`)
    is one argument however often it appears, each unpositioned one (`%@`) is an argument of its own."""
    found = {}
    for m in PLACEHOLDER.finditer(key.replace("%%", "")):
        token = m.group()
        found[token] = 1 if "$" in token else found.get(token, 0) + 1
    return found


def findings(catalog):
    """[(key, rule, comment line, detail)] for every text in use, sorted by key."""
    out = []
    for key in sorted(catalog.get("strings", {})):
        entry = catalog["strings"][key]
        if entry.get("extractionState") == "stale" or entry.get("shouldTranslate") is False:
            continue
        lines = [line.strip() for line in (entry.get("comment") or "").split("\n") if line.strip()]
        if not lines:
            out.append((key, "missing", "", ""))
            continue
        for line in lines:
            if len(line.split()) < MIN_WORDS:
                out.append((key, "too-short", line, line))
            missed = [p for p, n in placeholders(key).items() if line.count(p) < n]
            if missed:
                out.append((key, "placeholder", line, "%s not in: %s" % (" ".join(missed), line)))
    return out


def identity(finding):
    """(key, rule, comment line) of a finding; the line is "" for a missing comment."""
    key, rule, line, _ = finding
    return key, rule, line


def load_baseline(path):
    try:
        with open(path, encoding="utf-8") as f:
            return {tuple(item) for item in json.load(f)}
    except FileNotFoundError:
        return set()


def write_baseline(path, found):
    entries = sorted({identity(f) for f in found})
    with open(path, "w", encoding="utf-8") as f:  # one finding per line: a fixed comment is a one-line deletion
        f.write("[\n" + ",\n".join(json.dumps([k, r, c], ensure_ascii=False) for k, r, c in entries) + "\n]\n")
    return len(entries)


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--root", default=os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__)))))
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--check", action="store_true", help="fail only on findings the baseline does not hold")
    mode.add_argument("--write-baseline", action="store_true", help="record today's findings as the baseline")
    parser.add_argument("--baseline", help="the baseline --check accepts (a pull request's: its base branch's)")
    args = parser.parse_args(argv)

    with open(os.path.join(args.root, CATALOG), encoding="utf-8") as f:
        found = findings(json.load(f))
    baseline_path = os.path.join(args.root, BASELINE)

    if args.write_baseline:
        print("baseline: %d findings recorded in %s" % (write_baseline(baseline_path, found), BASELINE))
        return 0

    if not args.check:
        for key, rule, _, detail in found:
            print("%s key=%s%s" % (rule, json.dumps(key, ensure_ascii=False), " " + detail if detail else ""))
        print("%d findings" % len(found))
        return 1 if found else 0

    accepted = load_baseline(args.baseline or baseline_path)
    new = [f for f in found if identity(f) not in accepted]
    gone = accepted - {identity(f) for f in found}
    for key, rule, _, detail in new:
        print("%s key=%s%s" % (rule, json.dumps(key, ensure_ascii=False), " " + detail if detail else ""))
    if gone:
        print("%d baseline entries no longer fail; run `python3 scripts/ci/check_translator_comments.py "
              "--write-baseline` to drop them" % len(gone))
    if new:
        print("%d texts lack a comment a Translator can work from: write the comment in code "
              "(scripts/localization/TRANSLATION_SYNC.md §11), build Debug, and commit the Catalog" % len(new))
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
