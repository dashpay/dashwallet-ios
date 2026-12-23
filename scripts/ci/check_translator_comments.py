#!/usr/bin/env python3
"""Fail when a text in the String Catalog reaches Translators without a comment that explains it.

A Translator sees a text without its screen. The comment is all they have: where the text appears, what it is (a
button, a title, a status), what an ambiguous word means there, and what fills each placeholder. The comment is
written in code (`String(localized:comment:)`, `NSLocalizedString(key, comment)`), the build copies it into
DashWallet/Localizable.xcstrings, and the push sends it to the translation service. The convention:
scripts/localization/TRANSLATION_SYNC.md §11.

Every text in use (not stale, not marked do-not-translate) is checked. Xcode joins the comments of a key used in
several places with a line break; each line is checked as its own comment.

  missing      the key has no comment
  too-short    a comment line has fewer than MIN_WORDS words: an area name ("Voting") says nothing about the text
  placeholder  a comment line does not name a placeholder of the key (`%@`, `%lld`, `%1$@` …) as the key writes it

`--check` (CI) fails only on a finding scripts/ci/translator_comments_baseline.json does not hold: the texts written
before this check are accepted until their comments are rewritten. A baseline entry that no longer fails is
reported, not failed; `--write-baseline` records today's findings.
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
    """The placeholders of `key` in order of first appearance, each once."""
    found = []
    for m in PLACEHOLDER.finditer(re.sub(r"%%", "", key)):
        if m.group() not in found:
            found.append(m.group())
    return found


def findings(catalog):
    """[(key, rule, detail)] for every text in use, sorted by key."""
    out = []
    for key in sorted(catalog.get("strings", {})):
        entry = catalog["strings"][key]
        if entry.get("extractionState") == "stale" or entry.get("shouldTranslate") is False:
            continue
        lines = [line.strip() for line in (entry.get("comment") or "").split("\n") if line.strip()]
        if not lines:
            out.append((key, "missing", ""))
            continue
        for line in lines:
            if len(line.split()) < MIN_WORDS:
                out.append((key, "too-short", line))
            missed = [p for p in placeholders(key) if p not in line]
            if missed:
                out.append((key, "placeholder", "%s not in: %s" % (" ".join(missed), line)))
    return out


def load_baseline(path):
    try:
        with open(path, encoding="utf-8") as f:
            return {(item["key"], item["rule"]) for item in json.load(f)}
    except FileNotFoundError:
        return set()


def write_baseline(path, found):
    entries = sorted({(key, rule) for key, rule, _ in found})
    with open(path, "w", encoding="utf-8") as f:
        json.dump([{"key": k, "rule": r} for k, r in entries], f, ensure_ascii=False, indent=1)
        f.write("\n")
    return len(entries)


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--root", default=os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__)))))
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--check", action="store_true", help="fail only on findings the baseline does not hold")
    mode.add_argument("--write-baseline", action="store_true", help="record today's findings as the baseline")
    args = parser.parse_args(argv)

    with open(os.path.join(args.root, CATALOG), encoding="utf-8") as f:
        found = findings(json.load(f))
    baseline_path = os.path.join(args.root, BASELINE)

    if args.write_baseline:
        print("baseline: %d findings recorded in %s" % (write_baseline(baseline_path, found), BASELINE))
        return 0

    if not args.check:
        for key, rule, detail in found:
            print("%s key=%s%s" % (rule, json.dumps(key, ensure_ascii=False), " " + detail if detail else ""))
        print("%d findings" % len(found))
        return 1 if found else 0

    accepted = load_baseline(baseline_path)
    new = [f for f in found if (f[0], f[1]) not in accepted]
    gone = sorted(accepted - {(k, r) for k, r, _ in found})
    for key, rule, detail in new:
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
