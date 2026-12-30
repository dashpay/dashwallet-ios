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
        self.git("init", "-q")
        self.catalog({})
        self.commit()

    def git(self, *args):
        subprocess.run(["git", "-C", self.root, "-c", "user.name=t", "-c", "user.email=t@t", *args],
                       check=True, capture_output=True)

    def catalog(self, strings):
        with open(os.path.join(self.root, "DashWallet", "Localizable.xcstrings"), "w", encoding="utf-8") as f:
            json.dump({"sourceLanguage": "en", "strings": strings, "version": "1.0"}, f)

    def commit(self):
        self.git("add", "-A")
        self.git("commit", "-q", "--allow-empty", "-m", "base")

    def run_check(self, base="HEAD"):
        return subprocess.run([sys.executable, SCRIPT, "--root", self.root, "--check", "--base", base],
                              capture_output=True, text=True, timeout=60)

    def test_a_text_that_explains_itself_passes(self):
        self.catalog({"Change": {"comment": GOOD}})
        self.assertEqual(self.run_check().returncode, 0)

    def test_a_missing_comment_fails(self):
        self.catalog({"Change": {}})
        res = self.run_check()
        self.assertEqual(res.returncode, 1)
        self.assertIn('missing key="Change"', res.stdout)

    def test_an_area_name_is_too_short(self):
        self.catalog({"Change": {"comment": "Voting"}})
        res = self.run_check()
        self.assertEqual(res.returncode, 1)
        self.assertIn('too-short key="Change" Voting', res.stdout)

    def test_every_format_code_is_named_as_the_key_writes_it(self):
        self.catalog({"%1$d of %2$d done in %3$@": {"comment": "Voting progress row: %1$d = votes cast, %2$d = all"},
                      "100%% of %lld": {"comment": "Sync row: the progress line, %lld = the blocks to load"}})
        res = self.run_check()
        self.assertEqual(res.returncode, 1)
        self.assertIn('placeholder key="%1$d of %2$d done in %3$@" %3$@ not in:', res.stdout)
        self.assertNotIn("100%%", res.stdout)  # %% is a literal percent sign

    def test_percent_prose_is_no_format_code(self):  # "50% since" is not `% s`
        self.catalog({"Prices moved more than 50% since the last update.":
                      {"comment": "Rates alert: warns that exchange rates changed a lot."}})
        self.assertEqual(self.run_check().returncode, 0)

    def test_a_repeated_format_code_is_named_as_often(self):  # each unnumbered %@ is an argument of its own
        self.catalog({"%@ sent %@": {"comment": "History row: %@ = the sender, and the amount follows"},
                      "%1$@ to %1$@": {"comment": "History row: %1$@ = the wallet name, shown twice"}})
        res = self.run_check()
        self.assertEqual(res.returncode, 1)
        self.assertIn('placeholder key="%@ sent %@" %@ not in:', res.stdout)
        self.assertNotIn("%1$@ to", res.stdout)

    def test_each_place_of_a_shared_key_is_checked(self):  # Xcode joins the comments of every place
        self.catalog({"Disconnected": {"comment": GOOD + "\nDashConnect"}})
        res = self.run_check()
        self.assertEqual(res.returncode, 1)
        self.assertIn('too-short key="Disconnected" DashConnect', res.stdout)

    def test_stale_and_untranslated_texts_are_left_out(self):
        self.catalog({"Old": {"extractionState": "stale"}, "DASH": {"shouldTranslate": False}})
        self.assertEqual(self.run_check().returncode, 0)

    def test_findings_of_the_base_are_accepted_and_new_ones_fail(self):
        self.catalog({"Old": {"comment": "Voting"}})
        self.commit()
        self.catalog({"Old": {"comment": "Voting"}, "New": {}})
        res = self.run_check()
        self.assertEqual(res.returncode, 1)
        self.assertIn('missing key="New"', res.stdout)
        self.assertNotIn('"Old"', res.stdout)

    def test_a_new_comment_line_of_an_accepted_key_is_checked(self):
        self.catalog({"Old": {"comment": "Voting"}})
        self.commit()
        self.catalog({"Old": {"comment": "Usernames\nVoting"}})
        res = self.run_check()
        self.assertEqual(res.returncode, 1)
        self.assertIn('too-short key="Old" Usernames', res.stdout)

    def test_a_base_that_cannot_be_read_stops_the_check(self):  # never falls back to accepting everything
        self.catalog({"New": {}})
        res = self.run_check(base="no-such-ref")
        self.assertEqual(res.returncode, 2)
        self.assertIn("the Catalog at no-such-ref cannot be read", res.stderr)


if __name__ == "__main__":
    unittest.main()
