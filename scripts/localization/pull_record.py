"""The pull record, scripts/localization/LAST_TRANSLATION_PULL.md: the one fact the source push, the
zero-loss check's release mode and the plural-form fixture generator share.

A pull is recorded when a commit at HEAD holds the record; a record written but not committed does
not count. The newest commit that changed it is the wording checks' reference (ADR-0077), and that
commit being in a freshly fetched origin/develop whose Catalog is the one pushed makes the source push
exact (ADR-0078).
"""
import hashlib
import json
import os
import re

import pull_merge
from baseline_lists import git

RECORD = "scripts/localization/LAST_TRANSLATION_PULL.md"
CATALOG = "DashWallet/Localizable.xcstrings"
DEVELOP = "refs/remotes/origin/develop"
SHALLOW_MESSAGE = "shallow clone, the last translation pull's commit cannot be found; fetch the full history"


class ShallowClone(Exception):
    def __init__(self):
        Exception.__init__(self, SHALLOW_MESSAGE)


def _top(repo):
    return git(repo, "rev-parse", "--show-toplevel").stdout.decode("utf-8").strip()


def record_commit(repo):
    """The newest commit at HEAD that changed RECORD while RECORD exists at HEAD, else None.
    In a shallow clone, a record at HEAD whose commit is at the cut (or missing) cannot be dated:
    ShallowClone. No record at HEAD is None in any clone."""
    top = _top(repo)
    if git(top, "cat-file", "-e", "HEAD:" + RECORD, check=False).returncode != 0:
        return None
    sha = git(top, "log", "-1", "--format=%H", "HEAD", "--", RECORD).stdout.decode("utf-8").strip()
    if git(top, "rev-parse", "--is-shallow-repository").stdout.decode("utf-8").strip() == "true":
        cut = git(top, "rev-parse", "--git-path", "shallow").stdout.decode("utf-8").strip()
        with open(os.path.join(top, cut), encoding="utf-8") as f:
            boundary = set(f.read().split())
        if not sha or sha in boundary:
            raise ShallowClone()
    return sha or None


def fetch_develop(repo):
    """Fetch develop from the remote `origin` into DEVELOP; False when the fetch fails."""
    return git(_top(repo), "fetch", "-q", "origin", "+refs/heads/develop:" + DEVELOP, check=False).returncode == 0


def in_develop(repo, sha):
    """True when the commit `sha` is in DEVELOP as this clone holds it (push fetches it first); an unknown DEVELOP is False."""
    return git(_top(repo), "merge-base", "--is-ancestor", sha, DEVELOP, check=False).returncode == 0


def at_develop(repo, path):
    """(DEVELOP's commit, the bytes of `path` there or None)."""
    top = _top(repo)
    res = git(top, "show", "%s:%s" % (DEVELOP, path), check=False)
    return (git(top, "rev-parse", DEVELOP).stdout.decode("utf-8").strip(),
            res.stdout if res.returncode == 0 else None)


def at_head(repo, path):
    """The bytes of `path` (relative to the checkout) at HEAD, or None."""
    res = git(_top(repo), "show", "HEAD:" + path, check=False)
    return res.stdout if res.returncode == 0 else None


def reference_catalog(repo):
    """(sha, Catalog at the record's commit), or None while no pull is recorded."""
    sha = record_commit(repo)
    if sha is None:
        return None
    raw = git(_top(repo), "show", "%s:%s" % (sha, CATALOG)).stdout
    return sha, json.loads(raw.decode("utf-8"))


# --- the record's text ------------------------------------------------------------------------

_HEADER = """# Last translation pull

Written by `python3 scripts/localization/translation_sync.py pull`; see TRANSLATION_SYNC.md.
Commit it together with DashWallet/Localizable.xcstrings and DashWalletTests/Localization/BaselinePluralForms.json.
"""


def _section(heading, lines):
    return "\n## %s\n\n```\n%s```\n" % (heading, "".join(line + "\n" for line in lines))


def _place(kind, row):
    service_key = "" if row.service_key is None else " service_key=" + pull_merge.to_json(row.service_key)
    return "%s locale=%s key=%s%s" % (kind, row.locale, pull_merge.to_json(row.key), service_key)


def _taken(kind, row):
    return "%s old=%s new=%s" % (_place(kind, row), pull_merge.value_json(row.old), pull_merge.value_json(row.new))


def render(summary, fixture):
    """The record text of a pull_merge.Summary and the plural fixture's text (TRANSLATION_SYNC.md §6.3): no date,
    deterministic."""
    by_place = sorted(summary.rows, key=lambda r: (r.locale, r.key))
    counts = pull_merge.counts_per_locale(summary.rows)
    table = "\n## Counts per locale\n\n| locale | %s |\n|%s\n" % (" | ".join(pull_merge.OUTCOMES), "---|" * (len(pull_merge.OUTCOMES) + 1))
    table += "".join("| %s | %s |\n" % (locale, " | ".join(str(counts[locale][o]) for o in pull_merge.OUTCOMES))
                     for locale in sorted(counts))
    refused = ["%s reason=%s%s" % (_place("REFUSED", r), r.reason,
                                   "" if r.detail is None else " detail=" + pull_merge.to_json(r.detail))
               for r in by_place if r.outcome == "refused"]
    english = ["ENGLISH key=%s%s catalog=%s service=%s" % (
                   pull_merge.to_json(k), "" if sk is None else " service_key=" + pull_merge.to_json(sk), pull_merge.value_json(c),
                   pull_merge.value_json(s))
               for k, c, s, sk in sorted(summary.english_differences, key=lambda d: (d[0], d[3] is not None, d[3] or ""))]
    unshared = ["SERVICE-ONLY " + l for l in sorted(summary.service_only)] + \
               ["CATALOG-ONLY " + l for l in sorted(summary.catalog_only)]
    return (_HEADER + table
            + _section("Refused", refused)
            + _section("Replaced", [_taken("REPLACED", r) for r in by_place if r.outcome == "replaced"])
            + _section("Added", [_taken("ADDED", r) for r in by_place if r.outcome == "added"])
            + _section("English differences", english)
            + _section("Locales not shared", unshared)
            + _section("Pending re-translation", ["PENDING locale=%s key=%s translation=%s" % (l, pull_merge.to_json(k), t)
                                                  for l, k, t in sorted(summary.pending)])
            + _section("English seen", ["SEEN key=%s english=%s" % (pull_merge.to_json(k), e)
                                        for k, e in sorted(summary.seen.items())])
            + _section("Plural fixture", ["FIXTURE sha256=" + hashlib.sha256(fixture.encode("utf-8")).hexdigest()]))


FINDINGS = ("Refused", "English differences", "Locales not shared", "Pending re-translation", "English seen",
            "Plural fixture")


def findings(text):
    """{heading: section text} of the record's sections that say what a pull found rather than what it
    took; a pull that takes nothing over a record rewrites it only when one of them changes."""
    out = {}
    for heading in FINDINGS:
        start = text.find("\n## %s\n" % heading)
        end = text.find("\n## ", start + 1)
        out[heading] = None if start < 0 else text[start:end if end >= 0 else len(text)]
    return out


_SEEN = re.compile(r'^SEEN key=("(?:[^"\\]|\\.)*") english=(.*)$')
_PENDING = re.compile(r'^PENDING locale=(\S+) key=("(?:[^"\\]|\\.)*") translation=(.*)$')


def parse_last(text):
    """(seen {key: English JSON}, pending {(locale, key): translation JSON}) of a record's text; a record
    written before these sections existed gives ({}, {})."""
    seen, pending = {}, {}
    for line in text.split("\n"):  # not splitlines(): JSON leaves U+2028, U+2029 and U+0085 unescaped
        m = _SEEN.match(line)
        if m:
            seen[json.loads(m.group(1))] = m.group(2)
            continue
        m = _PENDING.match(line)
        if m:
            pending[(m.group(1), json.loads(m.group(2)))] = m.group(3)
    return seen, pending
