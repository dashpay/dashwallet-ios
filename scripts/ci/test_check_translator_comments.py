#!/usr/bin/env python3
"""Tests for check_translator_comments.py."""
import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest

SCRIPT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "check_translator_comments.py")
GOOD = "DashConnect approval sheet: a button that opens the terms. A verb."


class TranslatorCommentsCheckTest(unittest.TestCase):
    def setUp(self):
        self.root = tempfile.mkdtemp(prefix="translator-comments-")
        self.addCleanup(shutil.rmtree, self.root, True)
        os.makedirs(os.path.join(self.root, "DashWallet"))
        os.makedirs(os.path.join(self.root, "scripts", "ci"))

    def catalog(self, strings):
        with open(os.path.join(self.root, "DashWallet", "Localizable.xcstrings"), "w", encoding="utf-8") as f:
            json.dump({"sourceLanguage": "en", "strings": strings, "version": "1.0"}, f)

    def run_check(self, *args):
        return subprocess.run([sys.executable, SCRIPT, "--root", self.root, *args],
                              capture_output=True, text=True, timeout=60)

    def test_a_text_that_explains_itself_passes(self):
        self.catalog({"Change": {"comment": GOOD}})
        res = self.run_check("--check")
        self.assertEqual(res.returncode, 0, res.stdout)

    def test_a_missing_comment_fails(self):
        self.catalog({"Change": {}})
        res = self.run_check("--check")
        self.assertEqual(res.returncode, 1)
        self.assertIn('missing key="Change"', res.stdout)

    def test_an_area_name_is_too_short(self):
        self.catalog({"Change": {"comment": "Voting"}})
        res = self.run_check("--check")
        self.assertEqual(res.returncode, 1)
        self.assertIn('too-short key="Change" Voting', res.stdout)

    def test_every_placeholder_is_named_as_the_key_writes_it(self):
        self.catalog({"%1$d of %2$d done in %3$@": {"comment": "Voting progress row: %1$d = votes cast, %2$d = all"},
                      "100%% of %lld": {"comment": "Sync row: the progress line, %lld = the blocks to load"}})
        res = self.run_check("--check")
        self.assertEqual(res.returncode, 1)
        self.assertIn('placeholder key="%1$d of %2$d done in %3$@" %3$@ not in:', res.stdout)
        self.assertNotIn("100%%", res.stdout)  # %% is a literal percent sign, no placeholder

    def test_each_place_of_a_shared_key_is_checked(self):  # Xcode joins the comments of every place
        self.catalog({"Disconnected": {"comment": GOOD + "\nDashConnect"}})
        res = self.run_check("--check")
        self.assertEqual(res.returncode, 1)
        self.assertIn('too-short key="Disconnected" DashConnect', res.stdout)

    def test_stale_and_untranslated_texts_are_left_out(self):
        self.catalog({"Old": {"extractionState": "stale"}, "DASH": {"shouldTranslate": False}})
        self.assertEqual(self.run_check("--check").returncode, 0)

    def test_the_baseline_accepts_old_findings_and_not_new_ones(self):
        self.catalog({"Old": {"comment": "Voting"}})
        self.assertEqual(self.run_check("--write-baseline").returncode, 0)
        self.assertEqual(self.run_check("--check").returncode, 0)
        self.catalog({"Old": {"comment": "Voting"}, "New": {}})
        res = self.run_check("--check")
        self.assertEqual(res.returncode, 1)
        self.assertIn('missing key="New"', res.stdout)
        self.assertNotIn('"Old"', res.stdout)

    def test_a_repeated_placeholder_is_named_as_often(self):  # each %@ is an argument of its own
        self.catalog({"%@ sent %@": {"comment": "History row: %@ = the sender, and the amount follows"},
                      "%1$@ to %1$@": {"comment": "History row: %1$@ = the wallet name, shown twice"}})
        res = self.run_check("--check")
        self.assertEqual(res.returncode, 1)
        self.assertIn('placeholder key="%@ sent %@" %@ not in:', res.stdout)
        self.assertNotIn("%1$@ to", res.stdout)

    def test_a_new_comment_line_of_a_baselined_key_is_checked(self):
        self.catalog({"Old": {"comment": "Voting"}})
        self.run_check("--write-baseline")
        self.catalog({"Old": {"comment": "Usernames\nVoting"}})
        res = self.run_check("--check")
        self.assertEqual(res.returncode, 1)
        self.assertIn('too-short key="Old" Usernames', res.stdout)
        self.assertNotIn("Old\" Voting", res.stdout)

    def test_a_pull_request_is_checked_against_its_base_baseline(self):  # its own recorded findings do not count
        self.catalog({"New": {}})
        self.run_check("--write-baseline")
        base = os.path.join(self.root, "base.json")
        with open(base, "w") as f:
            f.write("[]\n")
        self.assertEqual(self.run_check("--check").returncode, 0)
        res = self.run_check("--check", "--baseline", base)
        self.assertEqual(res.returncode, 1)
        self.assertIn('missing key="New"', res.stdout)

    def test_a_fixed_baseline_entry_is_reported_not_failed(self):
        self.catalog({"Old": {"comment": "Voting"}})
        self.run_check("--write-baseline")
        self.catalog({"Old": {"comment": GOOD}})
        res = self.run_check("--check")
        self.assertEqual(res.returncode, 0)
        self.assertIn("1 baseline entries no longer fail", res.stdout)


if __name__ == "__main__":
    unittest.main()
