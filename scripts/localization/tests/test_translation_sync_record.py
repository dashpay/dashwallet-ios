"""Tests for the pull record lookups (docs/features/translation-sync; AC-01, AC-13).

Run from the repository root:

    python3 -m unittest discover -s scripts/localization/tests -p 'test_*.py'

API under test (scripts/localization/pull_record.py):

  RECORD                    "scripts/localization/LAST_TRANSLATION_PULL.md"
  record_commit(repo)       the newest commit at HEAD that changed RECORD while RECORD exists at HEAD,
                            else None. A record written but not committed does not count. Raises
                            ShallowClone in a shallow clone when RECORD is at HEAD but its commit is
                            cut off; no record at HEAD is None in any clone (CI checks out depth 1).
  reference_catalog(repo)   (sha, Catalog dict at that commit), or None with no record.
  render(summary, fixture)  the record text (TRANSLATION_SYNC.md §6.3) of a pull_merge.Summary and the fixture's text.
  parse_last(text)          (seen {key: English JSON}, pending {(locale, key): translation JSON}) of a
                            record's «English seen» and «Pending re-translation» sections (AC-15).

Each test builds a temporary git repository.
"""
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
LOCALIZATION_DIR = os.path.dirname(HERE)
sys.path.insert(0, LOCALIZATION_DIR)

import pull_merge  # noqa: E402
import pull_record  # noqa: E402

CATALOG = "DashWallet/Localizable.xcstrings"
GOLDEN = os.path.join(LOCALIZATION_DIR, "fixtures", "translation_sync", "record", "LAST_TRANSLATION_PULL.md")


def git(repo, *args):
    return subprocess.run(["git", "-C", repo] + list(args), check=True, capture_output=True,
                          text=True).stdout.strip()


class RecordRepo(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="pull-record-test-")
        self.repo = os.path.join(self.tmp, "repo")
        os.makedirs(os.path.join(self.repo, "DashWallet"))
        git(self.repo, "init", "-q", "-b", "develop")
        git(self.repo, "config", "user.email", "test@example.com")
        git(self.repo, "config", "user.name", "Test")
        self.write(CATALOG, json.dumps({"strings": {"A": {}}, "version": "1.0"}))
        self.commit("start")

    def tearDown(self):
        shutil.rmtree(self.tmp)

    def write(self, path, text):
        full = os.path.join(self.repo, path)
        os.makedirs(os.path.dirname(full), exist_ok=True)
        with open(full, "w", encoding="utf-8") as f:
            f.write(text)

    def commit(self, message):
        git(self.repo, "add", "-A")
        git(self.repo, "commit", "-q", "-m", message)
        return git(self.repo, "rev-parse", "HEAD")


class RecordCommitTests(RecordRepo):
    def test_no_record(self):
        self.assertIsNone(pull_record.record_commit(self.repo))
        self.assertIsNone(pull_record.reference_catalog(self.repo))

    def test_record_written_but_not_committed_does_not_count(self):
        self.write(pull_record.RECORD, "# Last translation pull\n")
        self.assertIsNone(pull_record.record_commit(self.repo))

    def test_committed_record(self):
        self.write(CATALOG, json.dumps({"strings": {"B": {}}, "version": "1.0"}))
        self.write(pull_record.RECORD, "# Last translation pull\n")
        sha = self.commit("pull")
        self.write(CATALOG, json.dumps({"strings": {"C": {}}, "version": "1.0"}))
        self.commit("later change")
        self.assertEqual(pull_record.record_commit(self.repo), sha)
        self.assertEqual(pull_record.reference_catalog(self.repo), (sha, {"strings": {"B": {}}, "version": "1.0"}))

    def test_newest_of_two_records(self):
        self.write(pull_record.RECORD, "one\n")
        self.commit("pull one")
        self.write(pull_record.RECORD, "two\n")
        sha = self.commit("pull two")
        self.assertEqual(pull_record.record_commit(self.repo), sha)

    def test_a_newer_record_on_another_branch_does_not_count(self):  # AC-01, AC-13
        self.write(pull_record.RECORD, "one\n")
        sha = self.commit("pull one")
        git(self.repo, "checkout", "-q", "-b", "abandoned")
        self.write(pull_record.RECORD, "two\n")
        git(self.repo, "add", "-A")
        subprocess.run(["git", "-C", self.repo, "commit", "-q", "-m", "pull two"], check=True,
                       env=dict(os.environ, GIT_COMMITTER_DATE="2099-01-01T00:00:00Z"))
        git(self.repo, "checkout", "-q", "develop")
        self.assertEqual(pull_record.record_commit(self.repo), sha)

    def test_record_deleted_later(self):
        self.write(pull_record.RECORD, "one\n")
        self.commit("pull")
        os.remove(os.path.join(self.repo, pull_record.RECORD))
        self.commit("remove the record")
        self.assertIsNone(pull_record.record_commit(self.repo))

    def test_works_from_a_subfolder(self):
        self.write(pull_record.RECORD, "one\n")
        sha = self.commit("pull")
        self.assertEqual(pull_record.record_commit(os.path.join(self.repo, "DashWallet")), sha)

    def shallow_clone(self):
        clone = os.path.join(self.tmp, "clone")
        subprocess.run(["git", "clone", "-q", "--depth", "1", "file://" + self.repo, clone],
                       check=True, capture_output=True)
        return clone

    def test_shallow_clone_with_the_records_commit_cut_off(self):
        self.write(pull_record.RECORD, "one\n")
        self.commit("pull")
        self.write("other.txt", "x\n")
        self.commit("later")
        with self.assertRaises(pull_record.ShallowClone):
            pull_record.record_commit(self.shallow_clone())

    def test_shallow_clone_without_a_record(self):
        self.assertIsNone(pull_record.record_commit(self.shallow_clone()))

    def test_shallow_clone_that_holds_the_records_commit(self):
        self.write(pull_record.RECORD, "one\n")
        self.commit("pull")
        self.write("other.txt", "x\n")
        sha = self.commit("later")
        clone = os.path.join(self.tmp, "clone")
        subprocess.run(["git", "clone", "-q", "--depth", "3", "file://" + self.repo, clone],
                       check=True, capture_output=True)
        self.assertEqual(git(clone, "rev-parse", "HEAD"), sha)
        self.assertEqual(pull_record.record_commit(clone), git(clone, "rev-parse", "HEAD~1"))


def unit(value):
    return {"stringUnit": {"state": "translated", "value": value}}


def plural(**forms):
    return {"variations": {"plural": {c: unit(v) for c, v in forms.items()}}}


def row(locale, key, outcome, service_key=None, old=None, new=None, reason=None, detail=None):
    return pull_merge.Row(locale, key, outcome, service_key, old, new, reason, detail)


def golden_summary():
    rows = [
        row("uk", "Sample title", "replaced", old=unit("Старий заголовок"), new=unit("Новий заголовок")),
        row("de", "Sample moved title", "added", "Sample old title", None, unit('Line "one"\nLine two')),
        row("de", "Sample %lld words", "added", old=plural(other="%lld words", one="%lld word"),
            new=plural(one="%lld Wort", other="%lld Wörter")),
        row("de", "Sample %d items", "refused", reason="placeholder-mismatch",
            detail="argument 1 is text/object, English has whole number"),
        row("de", "Sample title", "same"),
        row("uk", "Sample button", "refused", reason="english-changed"),
        row("uk", "Sample moved title", "refused", service_key="Sample old title", reason="plural-form-missing",
            detail="missing few"),
        row("uk", "Sample %d items", "kept"),
        row("uk", "Sample %lld words", "kept"),
    ]
    return pull_merge.Summary(rows, [("Sample moved title", unit("Moved title"), unit("Old moved title"), "Sample old title"),
                                     ("Sample button", unit("Continue"), unit("Next"), None)],
                              ["xx_XX"], ["zh-Hans", "zh-Hant-TW"])


class RenderTests(unittest.TestCase):
    def test_golden_file(self):
        with open(GOLDEN, encoding="utf-8") as f:
            self.assertEqual(pull_record.render(golden_summary(), ""), f.read())

    def test_same_rows_render_byte_identical_and_without_a_date(self):
        first, second = pull_record.render(golden_summary(), ""), pull_record.render(golden_summary(), "")
        self.assertEqual(first.encode("utf-8"), second.encode("utf-8"))
        self.assertIsNone(re.search(r"\d{4}-\d{2}-\d{2}|\d{1,2}:\d{2}", first))
        self.assertNotIn("\r", first)

    def test_empty_sections_keep_heading_and_block(self):
        text = pull_record.render(pull_merge.Summary([row("de", "Sample title", "kept")], [], [], []), "")
        for heading in ("Refused", "Replaced", "Added", "English differences", "Locales not shared"):
            self.assertIn("## %s\n\n```\n```\n" % heading, text)
        self.assertIn("| de | 0 | 0 | 0 | 1 | 0 |", text)


class FindingsTests(unittest.TestCase):
    def test_every_change_of_what_a_pull_found_changes_the_findings(self):  # AC-11
        first = pull_record.findings(pull_record.render(golden_summary(), "fixture"))
        golden = golden_summary()
        for field, value in (("english_differences", []), ("service_only", []), ("catalog_only", []),
                             ("seen", {"Sample title": '"Sample title"'}),
                             ("pending", [("de", "Sample title", '"Titel"')])):
            with self.subTest(field=field):
                changed = golden._replace(**{field: value})
                self.assertNotEqual(pull_record.findings(pull_record.render(changed, "fixture")), first)


class LastPullTests(RecordRepo):
    def summary(self):
        return pull_merge.Summary([row("de", "Sample title", "refused", reason="english-changed")], [], [], [],
                                  {"Sample title": '"Sample title"', 'Say "hi"\nnow': '{"one":"%lld","other":"x"}'},
                                  [("de", "Sample title", '"Beispieltitel"')])

    def test_sections_render(self):
        text = pull_record.render(self.summary(), "")
        self.assertIn('## Pending re-translation\n\n```\nPENDING locale=de key="Sample title" '
                      'translation="Beispieltitel"\n```\n', text)
        self.assertIn('SEEN key="Sample title" english="Sample title"\n', text)
        self.assertIn('SEEN key="Say \\"hi\\"\\nnow" english={"one":"%lld","other":"x"}\n', text)

    def test_parse_round_trip_of_any_line_separator(self):  # AC-15
        for ch in ("\u2028", "\u2029", "\u0085", "\r", "\x0b", "\x0c", "\x1c"):
            english = pull_merge.value_json(unit("Line" + ch + "two"))
            summary = pull_merge.Summary([], [], [], [], {"Key" + ch: english},
                                         [("de", "Key" + ch, pull_merge.value_json(unit("Zeile" + ch + "zwei")))])
            seen, pending = pull_record.parse_last(pull_record.render(summary, ""))
            self.assertEqual(seen, {"Key" + ch: english}, repr(ch))
            self.assertEqual(pending, {("de", "Key" + ch): pull_merge.value_json(unit("Zeile" + ch + "zwei"))}, repr(ch))

    def test_parse_round_trip(self):
        seen, pending = pull_record.parse_last(pull_record.render(self.summary(), ""))
        self.assertEqual(seen, self.summary().seen)
        self.assertEqual(pending, {("de", "Sample title"): '"Beispieltitel"'})


if __name__ == "__main__":
    unittest.main()
