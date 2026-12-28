"""Tests for `translation_sync.py pull` (TRANSLATION_SYNC.md §4–§6; AC-02, AC-06,
AC-06b, AC-10, AC-11).

Run from the repository root:

    python3 -m unittest discover -s scripts/localization/tests -p 'test_*.py'

The command runs from a temporary checkout against the fake `tx` (translation_sync_case.py). A pull
publishes the Catalog, the pull record and the plural fixture together, or none of them.
"""
import contextlib
import json
import os
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import io
import unittest
from unittest import mock

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from translation_sync_case import (  # noqa: E402
    CATALOG, DICT, FIXTURE, KEY_MAP, PROJECT_FILE, RECORD, SERVICE, STRINGS, TranslationSyncCase, catalog_io, git, plural,
    unit)

import fake_rest  # noqa: E402
import translation_sync  # noqa: E402

PROJECT = "DashWallet.xcodeproj/project.pbxproj"
RELEASE_CHECK = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "zero_loss_check.py")

REPORT = """translation pull — project: dash-mobile-wallets
locale       added  replaced  same  kept  refused
de           1      1         0     1     1
uk           2      0         0     2     0
english differences: 0
locales not shared: service only 1, catalog only 1
record: scripts/localization/LAST_TRANSLATION_PULL.md
RESULT: DONE (4 taken, 1 refused)
"""


class PullTests(TranslationSyncCase):
    def test_pull_publishes_the_catalog_the_record_and_the_fixture(self):  # AC-02, AC-11
        res = self.run_sync("pull")
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertEqual(res.stdout, REPORT)
        self.assertEqual(res.stderr, "")
        strings = self.catalog()["strings"]
        self.assertEqual(strings["Sample title"]["localizations"]["de"], unit("Beispieltitel"))
        self.assertEqual(strings["Sample title"]["localizations"]["uk"], unit("Зразок заголовка"))
        self.assertEqual(strings["%lld words"]["localizations"]["de"], plural(one="%lld Wort", other="%lld Wörter"))
        self.assertEqual(strings["%lld words"]["localizations"]["uk"],
                         plural(one="%lld слово", few="%lld слова", many="%lld слів", other="%lld слова"))
        self.assertEqual(strings["Bad %@"]["localizations"]["de"], unit("Schlecht %@"))
        self.assertEqual(strings["Kept text"]["localizations"]["de"], unit("Behalten"))
        self.assertEqual(strings["Unused thing"]["localizations"]["de"], unit("Unbenutzt"))
        self.assertNotIn("xx_XX", strings["Sample title"]["localizations"])
        record = self.read(RECORD).decode("utf-8")
        self.assertIn('ADDED locale=de key="%lld words" service_key="%d words"', record)
        self.assertIn('REFUSED locale=de key="Bad %@" reason=placeholder-mismatch detail="argument 1 missing"', record)
        self.assertIn("SERVICE-ONLY xx_XX\nCATALOG-ONLY zh-Hans\n", record)
        fixture = json.loads(self.read(FIXTURE).decode("utf-8"))
        self.assertEqual(fixture["baseline"], RECORD)
        self.assertEqual(fixture["locales"], ["de", "en", "uk"])
        words = next(p for p in fixture["phrases"] if p["key"] == "%lld words")
        self.assertEqual(words["forms"]["de"][:2], ["0 Wörter", "1 Wort"])

    def test_a_key_in_both_lists_is_read_from_the_list_of_the_catalogs_shape(self):  # R152, FP5, AC-03, AC-04
        # The service still holds an obsolete plural copy of the plain text "Sample title"; de translated only the
        # current plain copy. Its translation is compared with the plain English it was made for, and taken.
        old_plural = ("%#@count@", {"one": "%d title", "other": "%d titles"})
        en_plain, en_counted = SERVICE["en"]
        self.serve_lists("en", en_plain, dict(en_counted, **{"Sample title": old_plural}))
        de_plain, de_counted = SERVICE["de"]
        self.serve_lists("de", de_plain, dict(de_counted, **{"Sample title": ("%#@count@", {"one": "%d Titel alt",
                                                                                         "other": "%d Titel alt"})}))
        res = self.run_sync("pull")
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertEqual(self.catalog()["strings"]["Sample title"]["localizations"]["de"], unit("Beispieltitel"))
        record = self.read(RECORD).decode("utf-8")
        self.assertNotIn('key="Sample title"', "\n".join(l for l in record.splitlines() if "locale=de" in l
                                                         and l.startswith(("PENDING", "REFUSED"))))

    def test_a_counted_phrase_in_both_lists_is_read_from_the_stringsdict(self):  # R152
        en_plain, en_counted = SERVICE["en"]
        self.serve_lists("en", dict(en_plain, **{"%lld words": "%lld words"}),
                         dict(en_counted, **{"%lld words": ("%#@count@", {"one": "%lld word", "other": "%lld words"})}))
        de_plain, de_counted = SERVICE["de"]
        self.serve_lists("de", dict(de_plain, **{"%lld words": "%lld Wörter (alt)"}),
                         dict(de_counted, **{"%lld words": ("%#@count@", {"one": "%lld Wort", "other": "%lld Wörter"})}))
        self.assertEqual(self.run_sync("pull").returncode, 0)
        self.assertEqual(self.catalog()["strings"]["%lld words"]["localizations"]["de"],
                         plural(one="%lld Wort", other="%lld Wörter"))

    def test_catalog_keeps_the_xcode_byte_layout(self):
        self.assertEqual(self.run_sync("pull").returncode, 0)
        before = self.read(CATALOG)
        catalog_io.write_catalog(self.path(CATALOG), self.catalog())
        self.assertEqual(self.read(CATALOG), before)

    def test_the_form_shown_for_0_comes_from_the_locale(self):  # AC-11
        forms = dict(one="%lld слово", few="%lld слова", many="%lld слів", other="%lld слова")
        catalog = self.catalog()
        catalog["strings"]["%lld words"]["localizations"]["uk"] = plural(zero="%lld слів", **forms)
        self.install_catalog(catalog)
        self.commit("a zero form that reads as `many`")
        self.assertEqual(self.run_sync("pull").returncode, 0)
        self.assertNotIn('locale=uk key="%lld words"', self.read(RECORD).decode("utf-8"))

    def test_second_pull_is_byte_identical(self):
        self.assertEqual(self.run_sync("pull").returncode, 0)
        self.commit("first pull")
        first = self.snapshot()
        res = self.run_sync("pull")
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertEqual(self.snapshot(), first)
        self.assertIn("RESULT: DONE (0 taken, 1 refused)", res.stdout)

    def test_a_translation_with_quotes_and_a_backslash_is_pulled_as_served(self):  # AC-02
        title = 'Der "Titel" \\ hier'
        self.serve_lists("de", dict(SERVICE["de"][0], **{"Sample title": title}), SERVICE["de"][1])
        res = self.run_sync("pull")
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertEqual(self.catalog()["strings"]["Sample title"]["localizations"]["de"], unit(title))

    def test_a_translation_with_another_line_end_is_pulled_and_passes_the_release_check(self):  # AC-02, AC-13
        for i, ch in enumerate("\u2028\u2029\u0085"):
            with self.subTest(repr(ch)):
                title, word = "Titel%szwei %d" % (ch, i), "Wörter%s%d" % (ch, i)
                self.serve_lists("de", {"Sample title": title},
                                 {"%d words": ("%#@count@", {"one": "%d Wort", "other": "%d " + word})})
                res = self.run_sync("pull")
                self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
                strings = self.catalog()["strings"]
                self.assertEqual(strings["Sample title"]["localizations"]["de"], unit(title))
                self.assertEqual(strings["%lld words"]["localizations"]["de"],
                                 plural(one="%lld Wort", other="%lld " + word))
                fixture = json.loads(self.read(FIXTURE).decode("utf-8"))
                words = next(p for p in fixture["phrases"] if p["key"] == "%lld words")
                self.assertEqual(words["forms"]["de"][0], "0 " + word)
                self.commit("pull %d" % i)
                res = subprocess.run([sys.executable, RELEASE_CHECK, "--release"], cwd=self.repo, capture_output=True,
                                     text=True, encoding="utf-8", env=self.env)
                self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
                self.assertIn("RESULT: PASS", res.stdout)

    def test_a_later_pull_that_takes_only_a_plain_translation_publishes_it(self):  # AC-02
        self.serve_lists("de", dict(SERVICE["de"][0], **{"Bad %@": "Schlecht %@"}), SERVICE["de"][1])
        for message in ("first pull", "second pull"):  # the second lists what the third finds
            self.assertEqual(self.run_sync("pull").returncode, 0)
            if git(self.repo, "status", "--porcelain"):
                self.commit(message)
        fixture = self.read(FIXTURE)
        self.serve_lists("de", dict(SERVICE["de"][0], **{"Bad %@": "Schlecht %@", "Sample title": "Neuer Titel"}),
                         SERVICE["de"][1])
        res = self.run_sync("pull")
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertIn("RESULT: DONE (1 taken, 0 refused)", res.stdout)
        self.assertEqual(self.catalog()["strings"]["Sample title"]["localizations"]["de"], unit("Neuer Titel"))
        self.assertIn('REPLACED locale=de key="Sample title" old="Beispieltitel" new="Neuer Titel"',
                      self.read(RECORD).decode("utf-8"))
        self.assertEqual(self.read(FIXTURE), fixture)

    def test_a_pull_that_takes_nothing_still_records_a_new_refusal(self):  # AC-05, AC-11
        self.assertEqual(self.run_sync("pull").returncode, 0)
        self.commit("first pull")
        catalog_before = self.read(CATALOG)
        self.serve_lists("de", {"Sample title": "Beispieltitel", "Bad %@": "Schlecht", "Unused thing": "Neu",
                                "Kept text": "Behalten %@"},
                         {"%d words": ("%#@count@", {"one": "%d Wort", "other": "%d Wörter"})})
        res = self.run_sync("pull")
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertIn("RESULT: DONE (0 taken, 2 refused)", res.stdout)
        self.assertEqual(self.read(CATALOG), catalog_before)
        self.assertIn('REFUSED locale=de key="Kept text" reason=placeholder-mismatch',
                      self.read(RECORD).decode("utf-8"))

    def test_a_pull_that_takes_nothing_but_finds_something_new_writes_the_record_and_the_fixture(self):  # AC-13
        self.assertEqual(self.run_sync("pull").returncode, 0)
        self.commit("first pull")
        catalog = self.catalog()
        catalog["strings"]["%lld apples"] = {"localizations": {"en": plural(one="%lld apple", other="%lld apples"),
                                                               "de": plural(one="%lld Apfel", other="%lld Äpfel")}}
        self.install_catalog(catalog)
        self.commit("a counted phrase added since the last pull")
        before = self.snapshot()
        self.serve_lists("de", {"Sample title": "Beispieltitel", "Bad %@": "Schlecht", "Unused thing": "Neu",
                                "Kept text": "Behalten %@"},
                         {"%d words": ("%#@count@", {"one": "%d Wort", "other": "%d Wörter"})})
        res = self.run_sync("pull")
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertIn("RESULT: DONE (0 taken, ", res.stdout)
        after = self.snapshot()
        self.assertEqual({rel for rel in after if after[rel] != before[rel]}, {RECORD, FIXTURE})
        self.assertIn('"%lld apples"', after[FIXTURE].decode("utf-8"))

    def test_a_local_plural_change_moves_the_record_and_the_fixture_each_time(self):  # AC-13
        self.assertEqual(self.run_sync("pull").returncode, 0)
        self.serve_lists("de", {"Sample title": "Beispieltitel"}, {})  # the service has no German form of its own
        self.commit("first pull")
        for word in ("Vokabel", "Begriff"):  # the second time the record on disk already took nothing
            catalog = self.catalog()
            catalog["strings"]["%lld words"]["localizations"]["de"] = plural(one="%lld " + word, other="%lld Wörter")
            self.install_catalog(catalog)
            self.commit("a deliberate wording change")
            before = self.snapshot()
            res = self.run_sync("pull")
            self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
            self.assertIn("RESULT: DONE (0 taken, ", res.stdout)
            after = self.snapshot()
            self.assertEqual({rel for rel in after if after[rel] != before[rel]}, {RECORD, FIXTURE})
            self.assertIn(word, after[FIXTURE].decode("utf-8"))
            self.commit("pull " + word)
            self.assertEqual(self.run_sync("pull").returncode, 0)
            self.assertEqual(self.snapshot(), after)

    def test_a_counted_phrase_untranslated_on_the_service_keeps_its_local_translation(self):  # AC-02, AC-03
        catalog = self.catalog()
        catalog["strings"]["%lld words"]["localizations"]["de"] = plural(one="%lld Wort", other="%lld Wörter")
        self.install_catalog(catalog)
        self.commit("a local German counted phrase")
        self.serve_lists("de", SERVICE["de"][0], {"%d words": ("%#@count@", {"one": "", "other": ""})})
        res = self.run_sync("pull")
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertEqual(self.catalog()["strings"]["%lld words"]["localizations"]["de"],
                         plural(one="%lld Wort", other="%lld Wörter"))

    def test_the_record_and_the_fixture_follow_the_catalog_each_on_its_own(self):  # AC-13
        self.assertEqual(self.run_sync("pull").returncode, 0)
        self.serve_lists("de", {"Sample title": "Beispieltitel"}, {})
        self.commit("first pull")
        self.assertEqual(self.run_sync("pull").returncode, 0)  # the record of the service as it is from here on
        self.commit("second pull")
        fixture, record = self.read(FIXTURE), self.read(RECORD)
        self.write(FIXTURE, "{}\n")  # edited by hand
        self.commit("fixture edited")
        self.assertEqual(self.run_sync("pull").returncode, 0)
        self.assertEqual(self.read(FIXTURE), fixture)
        self.commit("pull")
        catalog = self.catalog()
        catalog["strings"]["%lld words"]["localizations"]["de"] = plural(one="%lld Vokabel", other="%lld Wörter")
        self.install_catalog(catalog)
        self.commit("a deliberate wording change")
        bpf = translation_sync.baseline_plural_forms
        self.write(FIXTURE, bpf.fixture_text_from_catalog(self.catalog(), bpf.zl.load_key_map(self.repo)[1],
                                                          bpf.compiled_locales(self.repo)[0]))
        self.commit("the fixture already follows it")
        before = self.read(RECORD)
        self.assertEqual(self.run_sync("pull").returncode, 0)
        self.assertNotEqual(self.read(RECORD), before)
        self.assertNotEqual(self.read(RECORD), record)

    def test_a_catalog_substitution_without_argnum_stops_nothing(self):  # AC-02
        catalog = self.catalog()
        catalog["strings"]["%lld words"]["localizations"]["uk"] = {
            "stringUnit": {"state": "translated", "value": "%#@count@"}, "substitutions": {"count": {
                "formatSpecifier": "lld", "variations": {"plural": {"other": unit("%arg x")}}}}}
        self.install_catalog(catalog)
        self.commit("without argNum")
        res = self.run_sync("pull")
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertEqual(self.catalog()["strings"]["Sample title"]["localizations"]["de"], unit("Beispieltitel"))

    def test_english_changed_since_the_last_pull_is_held_until_re_translated(self):  # AC-15
        self.assertEqual(self.run_sync("pull").returncode, 0)
        self.commit("first pull")
        catalog = self.catalog()
        catalog["strings"]["Sample title"]["localizations"]["en"] = unit("Sample heading")
        self.install_catalog(catalog)
        self.commit("English changed")
        self.serve_lists("en", {"Sample title": "Sample heading", "Kept text": "Kept text", "Bad %@": "Bad %@",
                                "Unused thing": "Unused thing"},
                         {"%d words": ("%#@count@", {"one": "%d word", "other": "%d words"})})
        res = self.run_sync("pull")
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        record = self.read(RECORD).decode("utf-8")
        self.assertIn('REFUSED locale=de key="Sample title" reason=english-changed', record)
        self.assertIn('PENDING locale=de key="Sample title" translation="Beispieltitel"', record)
        self.assertIn('SEEN key="Sample title" english="Sample heading"', record)
        self.commit("second pull")
        self.serve_lists("de", {"Sample title": "Beispielüberschrift", "Bad %@": "Schlecht", "Unused thing": "Neu"},
                         {"%d words": ("%#@count@", {"one": "%d Wort", "other": "%d Wörter"})})
        res = self.run_sync("pull")
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertEqual(self.catalog()["strings"]["Sample title"]["localizations"]["de"], unit("Beispielüberschrift"))
        record = self.read(RECORD).decode("utf-8")
        self.assertNotIn('PENDING locale=de key="Sample title"', record)
        self.assertIn('PENDING locale=uk key="Sample title"', record)

    def test_a_service_only_locale_holds_the_translation_of_the_old_english_after_the_push(self):  # AC-14, AC-15
        self.serve_lists("fr", {"Sample title": "Titre ancien"}, {})
        self.assertEqual(self.run_sync("pull").returncode, 0)
        self.commit("first pull")
        catalog = self.catalog()
        catalog["strings"]["Sample title"]["localizations"]["en"] = unit("Sample heading")
        self.install_catalog(catalog)
        self.commit("English changed")
        res = self.run_sync("pull")  # the pull before the push: the service still has the old English
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        record = self.read(RECORD).decode("utf-8")
        self.assertIn("SERVICE-ONLY fr", record)
        self.assertNotIn("locale=fr key=\"Sample title\" reason", record)
        self.assertIn('PENDING locale=fr key="Sample title" translation="Titre ancien"', record)
        self.commit("pull before the push")
        self.serve_lists("en", {"Sample title": "Sample heading", "Kept text": "Kept text", "Bad %@": "Bad %@",
                                "Unused thing": "Unused thing"},
                         {"%d words": ("%#@count@", {"one": "%d word", "other": "%d words"})})  # the push
        catalog = self.catalog()
        catalog["strings"]["Kept text"]["localizations"]["fr"] = unit("Gardé")
        self.install_catalog(catalog)
        self.commit("fr added to the Catalog")
        res = self.run_sync("pull")
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertNotIn("fr", self.catalog()["strings"]["Sample title"]["localizations"])
        record = self.read(RECORD).decode("utf-8")
        self.assertIn('REFUSED locale=fr key="Sample title" reason=english-changed', record)
        self.assertIn('PENDING locale=fr key="Sample title" translation="Titre ancien"', record)
        self.commit("pull after the push")
        self.serve_lists("fr", {"Sample title": "Titre"}, {})
        res = self.run_sync("pull")
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertEqual(self.catalog()["strings"]["Sample title"]["localizations"]["fr"], unit("Titre"))
        self.assertNotIn('PENDING locale=fr', self.read(RECORD).decode("utf-8"))

    def test_a_partly_numbered_counted_phrase_is_refused_and_the_pull_goes_on(self):  # AC-05
        catalog = self.catalog()
        english = plural(one="%1$d ATM in %2$@", other="%1$d ATMs in %2$@")
        catalog["strings"]["%d ATM(s) in %@"] = {"localizations": {"en": english, "de": english}}
        self.install_catalog(catalog)
        self.commit("a phrase with a count and a place")
        self.serve_lists("en", {"Sample title": "Sample title"},
                         {"%d ATM(s) in %@": ("%1$#@count@", {"one": "%1$d ATM in %2$@", "other": "%1$d ATMs in %2$@"})})
        self.serve_lists("de", {"Sample title": "Beispieltitel"},
                         {"%d ATM(s) in %@": ("%1$#@count@", {"one": "%1$d Automat in %@", "other": "%1$d Automaten in %@"})})
        res = self.run_sync("pull")
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertIn('REFUSED locale=de key="%d ATM(s) in %@" reason=placeholder-mismatch',
                      self.read(RECORD).decode("utf-8"))
        self.assertEqual(self.catalog()["strings"]["Sample title"]["localizations"]["de"], unit("Beispieltitel"))

    def test_debug_sync_leaves_a_pulled_catalog_unchanged(self):  # AC-10
        if shutil.which("xcrun") is None:
            self.skipTest("xcrun is not available")
        self.assertEqual(self.run_sync("pull").returncode, 0)
        pulled = self.read(CATALOG)
        tmp = tempfile.mkdtemp(prefix="pulled-sync-")
        self.addCleanup(shutil.rmtree, tmp)
        copy = os.path.join(tmp, "Localizable.xcstrings")
        shutil.copyfile(self.path(CATALOG), copy)
        stringsdata = os.path.join(tmp, "Uses.stringsdata")
        with open(stringsdata, "w", encoding="utf-8") as f:
            json.dump({"source": os.path.join(tmp, "Uses.swift"), "tables": {"Localizable": [
                {"key": k, "location": {"startingColumn": 1, "startingLine": n + 1}}
                for n, k in enumerate(["Sample title", "%lld words", "Kept text", "Bad %@"])]}, "version": 1}, f)
        subprocess.run(["xcrun", "xcstringstool", "sync", copy, "--stringsdata", stringsdata], check=True,
                       capture_output=True)
        catalog_io.write_catalog(copy, catalog_io.read_catalog(copy))
        with open(copy, "rb") as f:
            self.assertEqual(f.read(), pulled)


DEEP = (b"<plist><dict><key>a</key>" + b"<dict><key>b</key>" * 2000 + b"<string>x</string>"
        + b"</dict>" * 2001 + b"</plist>")  # nested deeper than a recursion can walk


def int_key(plist):
    """A binary plist of `plist` with its one-character key "\x01" turned into the integer 1 (plistlib reads
    such a key; only a hand-made file carries one)."""
    import plistlib
    data = plistlib.dumps(plist, fmt=plistlib.FMT_BINARY)
    assert data.count(b"\x51\x01") == 1
    return data.replace(b"\x51\x01", b"\x10\x01")


INT_KEY_NESTED = int_key({"a": {"NSStringLocalizedFormatKey": "%#@n@", "\x01": {
    "NSStringFormatSpecTypeKey": "NSStringPluralRuleType", "NSStringFormatValueTypeKey": "lld", "other": "x"}}})
INT_KEY_ROOT = int_key({"\x01": "x"})


class PullStopsTests(TranslationSyncCase):
    def assert_stopped(self, res, message):
        self.assertEqual(res.returncode, 2, res.stdout + res.stderr)
        self.assertEqual(res.stderr, "error: %s\n" % message)
        self.assertEqual(res.stdout, "")

    def test_no_token_for_the_host(self):  # AC-06
        res = self.run_sync("pull", FAKE_TX_PROMPT="1")
        self.assert_stopped(res, "tx has no token for https://www.transifex.com or https://app.transifex.com in "
                                 "~/.transifexrc; nothing changed")

    def test_a_token_under_the_current_name_of_the_service_pulls(self):  # AC-06: tx 1.6 writes app.transifex.com
        self.write_transifexrc("[https://app.transifex.com]\nrest_hostname = %s\ntoken = %s\n"
                               % (self.rest.url, fake_rest.TOKEN))
        res = self.run_sync("pull")
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        hosts = {c["host"] for c in self.calls()}
        self.assertEqual(hosts, {"https://app.transifex.com"})  # every tx call reads the section that holds the token

    def test_a_section_without_a_rest_host_stops_before_tx(self):  # tx would stop on it naming neither
        self.write_transifexrc("[https://app.transifex.com]\ntoken = %s\n" % fake_rest.TOKEN)
        res = self.run_sync("pull")
        self.assert_stopped(res, "the token or rest_hostname for https://www.transifex.com or https://app.transifex.com "
                                 "in ~/.transifexrc (or TX_TOKEN) cannot be used: the token must be one word of "
                                 "printable ASCII and rest_hostname an https address; nothing changed")
        self.assertEqual(self.calls(), [])

    def test_a_quoted_rest_host_pulls(self):  # tx reads it without its quotes and its inline comment
        self.write_transifexrc('[https://app.transifex.com]\nrest_hostname = "%s" # the API\ntoken = %s\n'
                               % (self.rest.url, fake_rest.TOKEN))
        res = self.run_sync("pull")
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)

    def test_a_credential_file_replaced_during_the_pull_stops_it(self):  # every call asks the service the run began with
        res = self.run_sync("pull", FAKE_TX_WRITE_RC_AT="4", FAKE_TX_WRITE_RC="[https://app.transifex.com]\nrest_hostname = https://other.invalid\ntoken = other\n")
        self.assert_stopped(res, "~/.transifexrc changed during the run; run again")

    def test_a_missing_resource_is_access_refused(self):  # AC-06
        res = self.run_sync("pull", FAKE_TX_NO_RESOURCE="1")
        self.assert_stopped(res, "the service refused access; nothing changed")

    def not_at_head(self, *paths):
        return ("not as at HEAD: %s (see git status and git diff HEAD); set your own edits aside or merge them into develop "
                "first, discard only what an earlier pull wrote, then run pull again; nothing was written" % ", ".join(paths))

    def test_a_pull_over_files_that_are_not_the_ones_at_head_stops(self):  # AC-11
        self.assertEqual(self.run_sync("pull").returncode, 0)  # written, not committed
        calls, before = len(self.calls()), self.snapshot()
        self.assert_stopped(self.run_sync("pull"), self.not_at_head(CATALOG, RECORD, FIXTURE))
        self.assertEqual((self.snapshot(), len(self.calls())), (before, calls))
        os.remove(self.path(RECORD))  # only the record put back: the pulled texts are still there, in no record
        self.assert_stopped(self.run_sync("pull"), self.not_at_head(CATALOG, FIXTURE))
        self.assertEqual(len(self.calls()), calls)
        self.write(RECORD, before[RECORD].decode("utf-8"))
        self.commit("first pull")
        for rel in (CATALOG, RECORD, FIXTURE):
            good = self.read(rel)
            for edit in ("edited", "removed", "staged"):
                if (rel, edit) == (CATALOG, "removed"):
                    continue  # a checkout without a Catalog has its own message
                with self.subTest(rel=rel, edit=edit):
                    if edit == "removed":
                        os.remove(self.path(rel))
                    else:
                        with open(self.path(rel), "ab") as f:
                            f.write(b"\n")
                    if edit == "staged":
                        git(self.repo, "add", rel)
                    self.assert_stopped(self.run_sync("pull"), self.not_at_head(rel))
                    self.assertEqual(len(self.calls()), calls)
                    git(self.repo, "reset", "-q")
                    with open(self.path(rel), "wb") as f:
                        f.write(good)

    def test_a_key_map_that_is_not_the_one_at_head_stops_before_any_download(self):  # AC-09
        self.assertEqual(self.run_sync("pull").returncode, 0)
        self.commit("first pull")
        calls, before, good = len(self.calls()), self.snapshot(), self.read(KEY_MAP)
        without = json.loads(good.decode("utf-8"))
        del without["keys"]["%d words"]  # with it gone a pull would find nothing for the Moved key
        for edit in ("edited", "staged"):
            with self.subTest(edit=edit):
                self.write(KEY_MAP, json.dumps(without))
                if edit == "staged":
                    git(self.repo, "add", KEY_MAP)
                self.assert_stopped(self.run_sync("pull"), self.not_at_head(KEY_MAP))
                git(self.repo, "reset", "-q")
        self.assertEqual((self.snapshot(), len(self.calls())), (before, calls))

    def test_a_key_map_of_the_wrong_schema_stops_before_any_download(self):  # AC-06b
        for text in ("[]", "{}", '{"baseline": "%s", "keys": {"a": "b"}}' % ("0" * 40)):
            with self.subTest(text):
                self.write(KEY_MAP, text)
                self.commit("map")
                res = self.run_sync("pull")
                self.assert_stopped(res, "CannotRun: key map %s has the wrong schema" % KEY_MAP)
                self.assertEqual(self.calls(), [])

    def test_a_key_map_changed_during_the_run_stops(self):  # AC-06b, AC-09
        res = self.run_sync("pull", FAKE_TX_TOUCH=self.path(KEY_MAP))
        self.assert_stopped(res, "%s changed during the run; nothing was written, run pull again" % self.path(KEY_MAP))
        self.assertIsNone(self.read(RECORD))

    def test_a_pull_that_finds_nothing_new_stops_when_an_input_changed(self):  # AC-01: it lets the exact push run
        self.assertEqual(self.run_sync("pull").returncode, 0)
        self.commit("first pull")
        for rel in (CATALOG, RECORD, FIXTURE, KEY_MAP):
            with self.subTest(rel):
                good = self.read(rel)
                res = self.run_sync("pull", FAKE_TX_TOUCH=self.path(rel))
                self.assert_stopped(res, "%s changed during the run; nothing was written, run pull again"
                                    % ("the Catalog" if rel == CATALOG else self.path(rel)))
                with open(self.path(rel), "wb") as f:
                    f.write(good)
        self.assertEqual(self.run_sync("pull").returncode, 0)

    def test_the_merge_and_the_fixture_use_the_key_map_read_at_the_start(self):  # AC-09, AC-13
        zl, seen = translation_sync.baseline_plural_forms.zl, []
        read = translation_sync.catalog_io.read_published

        def count(path):
            seen.append(path)
            return read(path)
        with mock.patch.object(translation_sync.catalog_io, "read_published", count):
            res = AllOrNoneTests.pull_in_process(self)
        self.assertEqual(res[0], 0, res[1])
        self.assertEqual(seen.count(os.path.join(self.repo, zl.KEY_MAP)), 1)

    def test_the_shipped_locales_are_the_ones_at_head(self):  # AC-13
        with open(self.path(PROJECT), encoding="utf-8") as f:
            good = f.read()
        for text in (good.replace("\t\t\t\t\tuk,\n", ""), "no list"):  # an uncommitted edit changes nothing
            with self.subTest(text=text[-40:]):
                self.write(PROJECT, text)
                self.assertEqual(self.run_sync("pull").returncode, 0)
                self.assertEqual(json.loads(self.read(FIXTURE).decode("utf-8"))["locales"], ["de", "en", "uk"])
                git(self.repo, "checkout", "-q", "--", CATALOG)
                os.remove(self.path(RECORD))
                os.remove(self.path(FIXTURE))
        calls = len(self.calls())
        self.commit("a project file without the list")
        res = self.run_sync("pull")
        self.assertEqual((res.returncode, len(self.calls())), (2, calls))
        self.assertIn("XCSTRINGS_LANGUAGES_TO_COMPILE", res.stderr)
        git(self.repo, "rm", "-q", PROJECT)
        self.commit("no project file")
        self.assert_stopped(self.run_sync("pull"), PROJECT + " is missing at HEAD")

    def pull_with_a_project_file_change_during_the_download(self, text, commit):
        """A pull in process that writes `text` as the project file while it downloads, committed or not."""
        download = translation_sync.service_tx.download_source

        reads = []

        def change_then_download(ws):  # at the last of the pull's two reads of the source
            reads.append(ws)
            if len(reads) == 2:
                self.write(PROJECT, text)
                if commit:
                    git(self.repo, "commit", "-q", "-m", "another shipped list", "--", PROJECT)
            return download(ws)
        with mock.patch.object(translation_sync.service_tx, "download_source", change_then_download):
            return AllOrNoneTests.pull_in_process(self)

    def test_a_commit_during_the_download_that_changes_the_shipped_locales_stops(self):  # AC-13
        good = PROJECT_FILE
        changes = {"dropped": good.replace("\t\t\t\t\tuk,\n", ""),
                   "added": good.replace("\t\t\t\t\tuk,\n", "\t\t\t\t\tuk,\n\t\t\t\t\tfr,\n")}
        message = ("error: the shipped locales in %s changed at HEAD during the run; nothing was written, "
                   "run pull again\n" % PROJECT)
        for state in ("something taken", "nothing new"):
            if state == "nothing new":
                self.assertEqual(self.run_sync("pull").returncode, 0)
                self.commit("first pull")
            for name, text in changes.items():
                with self.subTest(state=state, change=name):
                    before = self.snapshot()
                    self.assertEqual(self.pull_with_a_project_file_change_during_the_download(text, True), (2, message))
                    self.assertEqual(self.snapshot(), before)
                    self.write(PROJECT, good)
                    self.commit("the list back")

    def test_a_change_during_the_download_that_keeps_the_shipped_locales_at_head_does_not_stop(self):  # AC-13
        for text, commit in ((PROJECT_FILE.replace("\t\t\t\t\tuk,\n", ""), False),  # uncommitted: HEAD is read
                             (PROJECT_FILE + "// another setting\n", True)):
            with self.subTest(commit=commit):
                self.assertEqual(self.pull_with_a_project_file_change_during_the_download(text, commit), (0, ""))
                self.assertEqual(json.loads(self.read(FIXTURE).decode("utf-8"))["locales"], ["de", "en", "uk"])
                git(self.repo, "checkout", "-q", "--", CATALOG, PROJECT)
                os.remove(self.path(RECORD))
                os.remove(self.path(FIXTURE))

    def test_a_missing_key_map(self):
        os.remove(self.path(KEY_MAP))
        self.assert_stopped(self.run_sync("pull"), KEY_MAP + " is missing")

    def test_access_refused(self):  # AC-06
        before = self.snapshot()
        res = self.run_sync("pull", FAKE_TX_REFUSE="1")
        self.assert_stopped(res, "the service refused access; nothing changed")
        self.assertNotIn("secret", res.stderr)
        self.assertEqual(self.snapshot(), before)

    def test_a_locale_that_did_not_arrive(self):  # AC-06b
        before = self.snapshot()
        res = self.run_sync("pull", FAKE_TX_DROP="app-localizable-strings/de")
        self.assert_stopped(res, "these did not arrive: app-localizable-strings/de; the Catalog is unchanged")
        self.assertEqual(self.snapshot(), before)

    def test_a_download_that_fails_after_whole_locales_arrived(self):  # AC-06b
        before = self.snapshot()
        res = self.run_sync("pull", FAKE_TX_FAIL_PULL_AFTER="de")
        self.assert_stopped(res, "these did not arrive: app-localizable-strings/*, app-localizable-strings-dict/*; the "
                                 "Catalog is unchanged")
        self.assertEqual(self.snapshot(), before)

    def test_a_failed_download_that_lacks_one_list_names_that_list(self):  # AC-06b
        res = self.run_sync("pull", FAKE_TX_FAIL_PULL_AFTER="de", FAKE_TX_DROP="app-localizable-strings/de")
        self.assert_stopped(res, "these did not arrive: app-localizable-strings/de; the Catalog is unchanged")

    def test_an_english_source_changed_while_the_translations_were_read_stops(self):  # R160, FQ6
        before = self.snapshot()
        res = self.run_sync("pull", FAKE_TX_ADD_AFTER_SOURCE="Added meanwhile")
        self.assert_stopped(res, "the service's English source changed while the translations were read; the "
                                 "Catalog is unchanged; run pull again")
        self.assertEqual(self.snapshot(), before)
        pulls = [c["argv"] for c in self.calls() if c["argv"][0] == "pull"]
        self.assertEqual(["--source" in a for a in pulls], [True, False, False, True])

    def test_the_english_source_that_did_not_arrive(self):
        before = self.snapshot()
        res = self.run_sync("pull", FAKE_TX_DROP="app-localizable-strings-dict/en")
        self.assert_stopped(res, "these did not arrive: app-localizable-strings-dict/en; the Catalog is unchanged")
        self.assertEqual(self.snapshot(), before)

    def test_a_served_list_that_is_not_a_dictionary_of_texts_stops(self):
        cases = ((b"<plist></plist>", "the root is not a dictionary"),
                 (b"<plist><array/></plist>", "the root is not a dictionary"),
                 (b"<plist><dict><key>a</key><data>AAE=</data></dict></plist>",
                  'key "a" holds a value that is not text'),
                 (DEEP, 'key "a" nests dictionaries deeper than 8 levels'),
                 (INT_KEY_NESTED, 'key "a" holds a key that is not text'),
                 (INT_KEY_ROOT, 'a key is not text'))
        for lang in ("de", "en"):
            for data, why in cases:
                with self.subTest(lang=lang, data=data):
                    with open(os.path.join(self.serve, DICT, lang + ".lproj", "Localizable.stringsdict"),
                              "wb") as f:
                        f.write(data)
                    before = self.snapshot()
                    res = self.run_sync("pull")
                    self.assert_stopped(res, "the service sent a list that cannot be read: %s.lproj/Localizable."
                                             "stringsdict: cannot parse: %s; the Catalog is unchanged" % (lang, why))
                    self.assertEqual(self.snapshot(), before)

    def test_a_served_list_with_half_a_surrogate_pair_stops(self):
        cases = ((b'"a" = "\\UD83D";\n', "1: a \\U"),
                 (b'"a" = "x";\n"b" = "\\ude00";\n', "2: a \\u"),
                 (b'"a" = "x";\n\n"b" = "\\uD83D\\u0041";\n', "3: a \\u"))
        for data, where in cases:
            with self.subTest(data=data):
                with open(os.path.join(self.serve, STRINGS, "de.lproj", "Localizable.strings"), "wb") as f:
                    f.write(data)
                before = self.snapshot()
                res = self.run_sync("pull")
                self.assert_stopped(res, "the service sent a list that cannot be read: de.lproj/Localizable.strings:%s "
                                         "escape is half of a surrogate pair; the Catalog is unchanged" % where)
                self.assertEqual(self.snapshot(), before)

    def test_a_served_list_with_a_nul_or_control_character_stops(self):
        import plistlib
        nul = plistlib.dumps({"%d words": {"NSStringLocalizedFormatKey": "%#@n@", "n": {
            "NSStringFormatSpecTypeKey": "NSStringPluralRuleType", "NSStringFormatValueTypeKey": "d",
            "other": "%d W\x00rter"}}}, fmt=plistlib.FMT_BINARY)
        cases = ((STRINGS, "Localizable.strings", b'"Sample title" = "a\\000b";\n',
                  'Localizable.strings: key "Sample title" holds a NUL character'),
                 (DICT, "Localizable.stringsdict", nul,
                  'Localizable.stringsdict: cannot parse: key "%d words" holds a NUL character'),
                 (DICT, "Localizable.stringsdict", plistlib.dumps({"%d wo\x00rds": "x"}, fmt=plistlib.FMT_BINARY),
                  'Localizable.stringsdict: cannot parse: key "%d wo\\0rds" holds a NUL character'),
                 (DICT, "Localizable.stringsdict",
                  plistlib.dumps({"%d words": {"n\x00": "x"}}, fmt=plistlib.FMT_BINARY),
                  'Localizable.stringsdict: cannot parse: key "%d words" holds a key with a NUL character'),
                 (STRINGS, "Localizable.strings", b'"Sample title" = "a\\001b";\n',
                  'Localizable.strings: key "Sample title" holds a control character'),
                 (STRINGS, "Localizable.strings", b'"Sample\x1btitle" = "ab";\n',
                  'Localizable.strings: key "Sample\\u001btitle" holds a control character'),
                 (DICT, "Localizable.stringsdict", nul.replace(b"W\x00rter", b"W\x01rter"),
                  'Localizable.stringsdict: cannot parse: key "%d words" holds a control character'),
                 (DICT, "Localizable.stringsdict", plistlib.dumps({"%d wo\x01rds": "x"}, fmt=plistlib.FMT_BINARY),
                  'Localizable.stringsdict: cannot parse: key "%d wo\\u0001rds" holds a control character'),
                 (DICT, "Localizable.stringsdict",
                  plistlib.dumps({"%d words": {"n\x01": "x"}}, fmt=plistlib.FMT_BINARY),
                  'Localizable.stringsdict: cannot parse: key "%d words" holds a key with a control character'))
        for resource, name, data, why in cases:
            with self.subTest(why=why):
                path = os.path.join(self.serve, resource, "de.lproj", name)
                with open(path, "rb") as f:
                    good = f.read()
                with open(path, "wb") as f:
                    f.write(data)
                before = self.snapshot()
                res = self.run_sync("pull")
                self.assert_stopped(res, "the service sent a list that cannot be read: de.lproj/%s; the Catalog is "
                                         "unchanged" % why)
                self.assertEqual(self.snapshot(), before)
                with open(path, "wb") as f:
                    f.write(good)

    def test_a_served_list_with_a_character_an_xml_list_changes_or_refuses_stops(self):
        import plistlib

        def words(text):
            return plistlib.dumps({"%d words": {"NSStringLocalizedFormatKey": "%#@n@", "n": {
                "NSStringFormatSpecTypeKey": "NSStringPluralRuleType", "NSStringFormatValueTypeKey": "d",
                "other": text}}}, fmt=plistlib.FMT_BINARY)
        noncharacter = "a noncharacter (U+FFFE or U+FFFF)"
        cases = ((STRINGS, "Localizable.strings", '"Sample title" = "a\ufffeb";\n'.encode("utf-8"),
                  'Localizable.strings: key "Sample title" holds %s' % noncharacter),
                 (DICT, "Localizable.stringsdict", words("%d W\ufffert"),
                  'Localizable.stringsdict: cannot parse: key "%%d words" holds %s' % noncharacter),
                 (DICT, "Localizable.stringsdict", words("%d W\rrt"),
                  'Localizable.stringsdict: cannot parse: key "%d words" holds a carriage return'))
        before = self.snapshot()
        for resource, name, data, why in cases:
            with self.subTest(why=why):
                path = os.path.join(self.serve, resource, "de.lproj", name)
                with open(path, "rb") as f:
                    good = f.read()
                with open(path, "wb") as f:
                    f.write(data)
                res = self.run_sync("pull")
                self.assert_stopped(res, "the service sent a list that cannot be read: de.lproj/%s; the Catalog is "
                                         "unchanged" % why)
                self.assertEqual(self.snapshot(), before)
                with open(path, "wb") as f:
                    f.write(good)

    def test_a_translation_with_a_direction_override_is_refused_for_that_text_only(self):  # AC-02, AC-05
        self.serve_lists("de", {"Sample title": "Neuer Titel", "Kept text": "Behalten ‮12 01",
                                "Bad %@": "‏Schlecht %@"},
                         {"%d words": ("%#@count@", {"one": "%d Wort", "other": "%d Wörter"})})
        res = self.run_sync("pull")
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        strings = self.catalog()["strings"]
        self.assertEqual(strings["Sample title"]["localizations"]["de"], unit("Neuer Titel"))
        self.assertEqual(strings["Bad %@"]["localizations"]["de"], unit("‏Schlecht %@"))
        self.assertNotIn("‮", self.read(CATALOG).decode("utf-8"))
        self.assertIn('REFUSED locale=de key="Kept text" reason=direction-control detail="U+202E"',
                      self.read(RECORD).decode("utf-8"))
        self.assertEqual(strings["Sample title"]["localizations"]["uk"], unit("Зразок заголовка"))

    def test_a_served_list_with_a_repeated_key_stops(self):  # whatever the first value, an empty one included
        dup = (b'<?xml version="1.0" encoding="UTF-8"?>\n<plist version="1.0"><dict>'
               b'<key>%d words</key><dict><key>NSStringLocalizedFormatKey</key><string>%#@n@</string>'
               b'<key>n</key><dict><key>NSStringFormatSpecTypeKey</key><string>NSStringPluralRuleType</string>'
               b'<key>NSStringFormatValueTypeKey</key><string>d</string>'
               b'<key>other</key><string>%d W\xc3\xb6rter</string>%s</dict></dict>%s</dict></plist>')
        inner = b'<key>other</key><string>%d Worte</string>'
        outer = b'<key>%d words</key><string>x</string>'
        cases = ((STRINGS, "Localizable.strings", '"Sample title" = "";\n"Sample title" = "x";\n'.encode("utf-16"),
                  'Localizable.strings: duplicate key "Sample title"'),
                 (STRINGS, "Localizable.strings", '"Sample title" = "a";\n"Sample title" = "b";\n'.encode("utf-16"),
                  'Localizable.strings: duplicate key "Sample title"'),
                 (DICT, "Localizable.stringsdict", dup.replace(b"%s", inner, 1).replace(b"%s", b"", 1),
                  'Localizable.stringsdict: cannot parse: duplicate key "other"'),
                 (DICT, "Localizable.stringsdict", dup.replace(b"%s", b"", 1).replace(b"%s", outer, 1),
                  'Localizable.stringsdict: cannot parse: duplicate key "%d words"'))
        for resource, name, data, why in cases:
            with self.subTest(why=why, data=data[:60]):
                path = os.path.join(self.serve, resource, "de.lproj", name)
                with open(path, "rb") as f:
                    good = f.read()
                with open(path, "wb") as f:
                    f.write(data)
                before = self.snapshot()
                res = self.run_sync("pull")
                self.assert_stopped(res, "the service sent a list that cannot be read: de.lproj/%s; the Catalog is "
                                         "unchanged" % why)
                self.assertEqual(self.snapshot(), before)
                with open(path, "wb") as f:
                    f.write(good)

    def test_a_catalog_key_or_text_the_lists_cannot_carry_stops_before_any_download(self):
        with open(self.path(CATALOG), "rb") as f:
            good = f.read()

        def text(value):
            def apply(catalog):
                catalog["strings"]["Sample title"].setdefault("localizations", {})["de"] = {
                    "stringUnit": {"state": "translated", "value": value}}
            return apply

        def key(new):
            def apply(catalog):
                catalog["strings"][new] = catalog["strings"].pop("Kept text")
            return apply
        noncharacter = "a noncharacter (U+FFFE or U+FFFF)"
        cases = ((text("a\x00b"), 'key "Sample title": a text holds a NUL character'),
                 (text("a\ud83d"), 'key "Sample title": a text holds half of a surrogate pair'),
                 (text("a\x01b"), 'key "Sample title": a text holds a control character'),
                 (text("a\uffff"), 'key "Sample title": a text holds %s' % noncharacter),
                 (key("Kept\x00text"), 'key "Kept\\0text": the key holds a NUL character'),
                 (key("Kept\udc00text"), 'key "Kept\\udc00text": the key holds half of a surrogate pair'))

        def counted(locale):
            def apply(catalog):
                catalog["strings"]["%lld words"]["localizations"][locale] = {"variations": {"plural": {
                    c: {"stringUnit": {"state": "translated", "value": "%lld\rwords"}} for c in ("one", "other")}}}
            return apply

        def counted_key(catalog):
            catalog["strings"]["%lld\rwords"] = catalog["strings"].pop("%lld words")

        def comment(value):
            def apply(catalog):
                catalog["strings"]["Sample title"]["comment"] = value
            return apply
        cases += ((counted("en"), 'key "%lld words": a counted text holds a carriage return'),
                  (counted("de"), 'key "%lld words": a counted text holds a carriage return'),
                  (counted_key, 'key "%lld\\u000dwords": a counted key holds a carriage return'),
                  (comment("a\ud83d"), 'key "Sample title": the comment holds half of a surrogate pair'))
        for apply, why in cases:
            with self.subTest(why=why):
                catalog = json.loads(good)
                apply(catalog)
                with open(self.path(CATALOG), "w", encoding="utf-8") as f:
                    json.dump(catalog, f, ensure_ascii=True)
                self.commit(why)
                before = self.snapshot()
                res = self.run_sync("pull")
                self.assertEqual((res.returncode, res.stderr), (2, "error: ListsError: %s\n" % why))
                self.assertEqual(self.snapshot(), before)
                self.assertEqual(self.calls(), [])

    def test_a_comment_no_list_carries_does_not_stop_a_pull(self):
        catalog = self.catalog()
        catalog["strings"]["Sample title"]["comment"] = "a\x0bb"
        with open(self.path(CATALOG), "w", encoding="utf-8") as f:
            json.dump(catalog, f)
        self.commit("a comment")
        res = self.run_sync("pull")
        self.assertEqual(res.returncode, 0, res.stderr)

    def test_a_comment_that_cannot_be_written_stops_whatever_else_it_holds(self):
        catalog = self.catalog()
        for comment, what in (("a\0", "a NUL character"), ("\x01\ud800", "half of a surrogate pair"),
                              ("\uffff\ud800", "half of a surrogate pair")):
            catalog["strings"]["Sample title"]["comment"] = comment
            with open(self.path(CATALOG), "w", encoding="utf-8") as f:
                json.dump(catalog, f)
            self.commit("a comment")
            res = self.run_sync("pull")
            self.assertEqual(res.stderr, 'error: ListsError: key "Sample title": the comment holds %s\n' % what)
            self.assertEqual(self.calls(), [])

    def test_a_served_list_that_is_not_text_stops(self):
        with open(os.path.join(self.serve, STRINGS, "de.lproj", "Localizable.strings"), "wb") as f:
            f.write(b'"a" = "\xff";\n')
        before = self.snapshot()
        res = self.run_sync("pull")
        self.assertEqual(res.returncode, 2, res.stderr)
        self.assertTrue(res.stderr.startswith("error: the service sent a list that cannot be read: "), res.stderr)
        self.assertTrue(res.stderr.endswith("; the Catalog is unchanged\n"), res.stderr)
        self.assertEqual(self.snapshot(), before)

    def test_catalog_changed_during_the_run(self):
        res = self.run_sync("pull", FAKE_TX_TOUCH=self.path(CATALOG))
        self.assert_stopped(res, "the Catalog changed during the run; nothing was written, run pull again")
        self.assertIsNone(self.read(RECORD))
        self.assertIsNone(self.read(FIXTURE))
        self.assertTrue(self.read(CATALOG).endswith(b"\n\n"))  # the other program's save stays

    def test_no_service_call_carries_a_translation(self):
        res = self.run_sync("pull")
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        source = ["pull", "--silent", "--source", "--force", "dash-mobile-wallets." + STRINGS, "dash-mobile-wallets." + DICT]
        self.assertEqual([c["argv"] for c in self.calls()], [
            source,
            ["pull", "--silent", "--all", "--mode", "onlytranslated", "--force", "dash-mobile-wallets." + STRINGS],
            ["pull", "--silent", "--all", "--mode", "translator", "--force", "dash-mobile-wallets." + DICT],
            ["pull", "--silent", "--source", "--force", "dash-mobile-wallets." + STRINGS, "dash-mobile-wallets." + DICT]])
        for call in self.calls():
            self.assertNotIn("push", call["argv"])
            self.assertNotIn("--translation", call["argv"])

    def test_a_missing_catalog_names_the_moved_aside_file(self):  # AC-06b
        aside = self.path("DashWallet/.Localizable.xcstrings.abc.aside")
        for command in ("pull", "push"):
            os.rename(self.path(CATALOG), aside)
            res = self.run_sync(command)
            self.assertEqual((res.returncode, self.calls()), (2, []))
            self.assertIn("%s was left by an interrupted publication of" % aside, res.stderr)
            os.rename(aside, self.path(CATALOG))
        os.remove(self.path(CATALOG))
        for command in ("pull", "push"):
            self.assertEqual(self.run_sync(command).stderr, "error: not inside a dashwallet-ios checkout\n")

    def test_a_missing_key_map_names_the_moved_aside_file(self):
        aside = self.path(os.path.dirname(KEY_MAP) + "/." + os.path.basename(KEY_MAP) + ".abc.aside")
        os.rename(self.path(KEY_MAP), aside)
        res = self.run_sync("pull")
        self.assertIn("%s was left by an interrupted publication of" % aside, res.stderr)
        self.assertEqual((res.returncode, self.calls()), (2, []))

    def test_a_file_moved_aside_during_the_run_is_named(self):
        path = self.path("DashWallet/Localizable.xcstrings")
        aside = self.path("DashWallet/.Localizable.xcstrings.abc.aside")
        held = self.read(CATALOG)
        os.rename(path, aside)
        with self.assertRaises(translation_sync.Stop) as stop:
            translation_sync.publish_all({path: b"new"}, {path: held}, path)
        self.assertIn(aside, str(stop.exception))

    def test_a_record_or_fixture_that_changed_during_the_run_is_named(self):
        for rel in (RECORD, FIXTURE):
            path = self.path(rel)
            with self.subTest(rel=rel), self.assertRaises(translation_sync.Stop) as stop:
                self.write(rel, "another program's\n")
                translation_sync.publish_all({path: b"new"}, {path: b"held"}, self.path(CATALOG))
            self.assertEqual(str(stop.exception), "%s changed during the run; nothing was written, run pull again" % path)

    def test_a_moved_keys_old_key_is_read_in_the_shape_of_its_current_key(self):  # AC-09
        english = plural(one="%lld word", other="%lld words")
        catalog = {"strings": {"%lld words": {"localizations": {"en": english}},
                               "Old and current": {"localizations": {"en": unit("Its own")}},
                               "Moved": {"localizations": {"en": unit("Moved")}}}}
        shapes = translation_sync.english_shapes(catalog, {"keys": {
            "%d words": ["%lld words"], "Old and current": ["Moved"], "Gone": ["Deleted from the Catalog"]}})
        self.assertEqual(shapes, {"%lld words": english, "%d words": english, "Moved": unit("Moved"),
                                  "Old and current": unit("Its own")})

    def test_usage(self):
        res = self.run_sync("fetch")
        self.assertEqual(res.returncode, 2)
        self.assertTrue(res.stderr.startswith("error: usage: "), res.stderr)
        res = self.run_sync("pull", "--now")
        self.assertEqual(res.returncode, 2)
        help_ = self.run_sync("--help")
        self.assertEqual(help_.returncode, 0)
        self.assertIn("pull", help_.stdout)

    def test_not_a_checkout(self):
        tmp = tempfile.mkdtemp(prefix="not-a-checkout-")
        self.addCleanup(shutil.rmtree, tmp)
        res = subprocess.run([sys.executable, os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))),
                                                           "translation_sync.py"), "pull"],
                             cwd=tmp, capture_output=True, text=True, env=self.env)
        self.assertEqual((res.returncode, res.stderr), (2, "error: not inside a dashwallet-ios checkout\n"))

    def test_tx_missing(self):
        env_path = os.pathsep.join(p for p in self.env["PATH"].split(os.pathsep)
                                   if not os.path.exists(os.path.join(p, "tx")))
        res = self.run_sync("pull", PATH=env_path)
        self.assert_stopped(res, "tx not found on PATH")


class AllOrNoneTests(TranslationSyncCase):  # AC-06b: the three files are published together or not at all
    def pull_in_process(self, **patches):
        err, cwd, env = io.StringIO(), os.getcwd(), dict(os.environ)
        try:
            os.chdir(self.repo)
            self.take_env()
            with mock.patch("sys.stderr", err), mock.patch("sys.stdout", io.StringIO()):
                with contextlib.ExitStack() as stack:
                    for name, replacement in patches.items():
                        stack.enter_context(mock.patch.object(translation_sync, name, replacement))
                    code = translation_sync.main(["pull"])
        finally:
            os.chdir(cwd)
            os.environ.clear()
            os.environ.update(env)
        return code, err.getvalue()

    def test_an_error_in_a_tool_the_pull_runs_stops_with_exit_2_and_writes_nothing(self):
        zl = translation_sync.baseline_plural_forms.zl
        cases = ((zl.CannotRun("xcstringstool compile failed"), "error: CannotRun: xcstringstool compile failed\n"),
                 (SystemExit("error: the formatter crashed on 'a' in de"),
                  "error: the formatter crashed on 'a' in de\n"),
                 (KeyError("plural"), "error: KeyError: 'plural'\n"))
        for error, message in cases:
            with self.subTest(error=error):
                before = self.snapshot()
                with mock.patch.object(translation_sync.baseline_plural_forms, "fixture_text_from_catalog",
                                       side_effect=error):
                    code, err = self.pull_in_process()
                self.assertEqual((code, err), (2, message))
                self.assertEqual(self.snapshot(), before)

    def test_a_merge_that_would_lose_a_local_translation_writes_nothing(self):  # AC-03
        before = self.snapshot()
        with mock.patch.object(translation_sync.pull_merge, "lost_local_translations", return_value=[("Kept text", "de")]):
            code, err = self.pull_in_process()
        self.assertEqual((code, err), (2, "error: the merge would lose Local translations (de/Kept text); nothing was "
                                          "written\n"))
        self.assertEqual(self.snapshot(), before)

    def test_a_form_the_catalog_compile_refuses_stops_nothing(self):  # AC-05
        for form in ("%d %#@count@ W", "%d% de W"):
            with self.subTest(form=form):
                self.doCleanups()
                self.setUp()
                self.serve_lists("de", {"Sample title": "Beispieltitel"}, {"%d words": ("%#@count@", {
                    "one": "%d W", "other": form})})
                res = self.run_sync("pull")
                self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
                self.assertEqual(self.catalog()["strings"]["Sample title"]["localizations"]["de"], unit("Beispieltitel"))
                self.assertEqual(self.catalog()["strings"]["%lld words"]["localizations"]["de"],
                                 plural(one="%lld word", other="%lld words"))

    def test_a_catalog_that_is_not_put_back_is_named_with_its_saved_copy(self):
        catalog = self.catalog()
        catalog["strings"]["Kept text"]["localizations"]["de"] = unit("Geändert")
        self.install_catalog(catalog)
        self.commit("an edit")
        before, real = self.snapshot(), catalog_io.publish_file

        def publish_file(path, staged, want, watched=None):
            if path.endswith(os.path.basename(RECORD)) or real_calls.count(path):
                raise OSError(28, "No space left")
            real_calls.append(path)
            return real(path, staged, want, watched)
        real_calls = []
        with mock.patch.object(catalog_io, "publish_file", publish_file):
            code, err = self.pull_in_process()
        self.assertEqual(code, 2, err)
        path = os.path.realpath(self.path(CATALOG))
        saved = re.search(r"compare %s with (\S+), keep" % re.escape(path), err).group(1)
        self.addCleanup(shutil.rmtree, os.path.dirname(saved), True)
        self.assertEqual(catalog_io.read_bytes(saved), before[CATALOG])
        self.assertIn("%s is not as it was before the pull (it holds this pull's result: [Errno 28] No space left)" % path, err)
        self.assertNotIn("with git", err)
        self.assertEqual((self.read(RECORD), self.read(FIXTURE)), (None, None))


class PublishAllTests(unittest.TestCase):  # AC-06b
    """publish_all over three small files, stopped by a fault at every step it takes."""

    MARK = b"another program's save"

    def setUp(self):
        self.tmp = os.path.realpath(tempfile.mkdtemp(prefix="publish-all-test-"))
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.saves, self.n = os.path.join(self.tmp, "saves"), 0

    def files(self, absent):
        self.n += 1
        shutil.rmtree(self.saves, True)
        os.makedirs(self.saves)
        folder = os.path.join(self.tmp, "run%d" % self.n)
        paths = [os.path.join(folder, n, n) for n in ("a", "b", "c")]
        expect = {}
        for path in paths:
            os.makedirs(os.path.dirname(path))
            expect[path] = None if absent and path.endswith("c") else b"old " + path[-1:].encode()
            if expect[path] is not None:
                with open(path, "wb") as f:
                    f.write(expect[path])
        return paths, expect

    def publish(self, paths, expect):
        with mock.patch.object(tempfile, "tempdir", self.saves):
            try:
                translation_sync.publish_all({p: b"new " + p[-1:].encode() for p in paths}, expect, paths[0])
            except translation_sync.Stop as e:
                return str(e)
        return None

    def check(self, paths, expect, message, where, closed=None):
        now = {p: catalog_io.read_bytes(p) for p in paths}
        if message is None:
            self.assertEqual(now, {p: b"new " + p[-1:].encode() for p in paths}, where)
            self.assertEqual(os.listdir(self.saves), [], where)
            return
        kept = os.listdir(self.saves)
        for path in paths:
            if now[path] == expect[path]:
                continue
            self.assertNotIn("nothing was written", message, where)
            what = "it is missing" if now[path] is None else "it holds this pull's result" \
                if now[path] == b"new " + path[-1:].encode() else "another program changed it"
            self.assertIn("%s is not as it was before the pull (%s" % (
                path, "it could not be read: " if path == closed else what), message, where)
            if expect[path] is None:
                self.assertIn("keep or delete %s" % path, message, where)
            else:
                copy = os.path.join(self.saves, kept[0], os.path.basename(path))
                self.assertEqual(catalog_io.read_bytes(copy), expect[path], where)
                self.assertIn("compare %s with %s" % (path, copy), message, where)
        if now == expect:
            self.assertEqual(kept, [], where)
        put_back = re.search(r"(?:^|; )(\S+(?:, \S+)*) (?:was|were) put back to how", message)
        for path in put_back.group(1).split(", ") if put_back else []:
            self.assertEqual(now[path], expect[path], where)
        for path in paths:  # no file is left that the line does not name
            for name in os.listdir(os.path.dirname(path)):
                other = os.path.join(os.path.dirname(path), name)
                if other != path:
                    self.assertIn(other, message, where)

    @contextlib.contextmanager
    def faulty(self, call, nth, last, act):
        """The `nth` to `last` calls of os.<call> on a file of this run act first; `act` may raise."""
        real, calls = getattr(os, call), []

        def wrapped(name, *args, **kw):
            if isinstance(name, str) and name.startswith(os.path.join(self.tmp, "run")):
                calls.append(name)
                if nth <= len(calls) <= last:
                    act(name, *args)
            return real(name, *args, **kw)
        with mock.patch.object(os, call, wrapped):
            yield calls

    def sweep(self, act, lasts):
        fired = 0
        for absent in (False, True):
            for call in ("link", "rename", "remove"):
                for span in lasts:
                    for nth in range(1, 60):
                        paths, expect = self.files(absent)
                        with self.faulty(call, nth, nth + span, act) as calls:
                            message = self.publish(paths, expect)
                        where = "%s %d+%d absent=%s: %s" % (call, nth, span, absent, message)
                        self.check(paths, expect, message, where)
                        if len(calls) < nth:
                            break
                        fired += 1
        self.assertGreater(fired, 20)

    def test_a_fault_at_any_step_leaves_the_old_bytes_or_names_their_copy(self):
        def refuse(name, *args):
            raise OSError(28, "No space left", name)
        self.sweep(refuse, (0, 1, 1000))

    def test_an_interrupt_at_any_step_leaves_the_old_bytes_or_names_their_copy(self):
        def interrupt(name, *args):  # a real signal, so a step that holds it is not stopped in its middle
            os.kill(os.getpid(), signal.SIGINT)
        self.sweep(interrupt, (0,))

    def test_another_programs_save_at_any_step_is_kept_and_a_fault_after_it_names_it(self):
        def save(name, *args):
            path = next(p for p in (os.path.join(os.path.dirname(name), c) for c in "abc")
                        if os.path.basename(os.path.dirname(name)) == os.path.basename(p))
            with open(path + "~", "wb") as f:
                f.write(self.MARK)
            os.replace(path + "~", path)
        for absent in (False, True):
            for call in ("link", "rename"):
                for nth in range(1, 60):
                    paths, expect = self.files(absent)
                    with self.faulty(call, nth, nth, save) as calls:
                        message = self.publish(paths, expect)
                    if len(calls) < nth:
                        break
                    if message is None:  # the save came before the last file's move: it is in place or verified
                        self.fail("%s %d: the save was not noticed" % (call, nth))
                    self.check(paths, expect, message, "%s %d absent=%s: %s" % (call, nth, absent, message))
                    folder = os.path.dirname(calls[nth - 1])
                    held = [n for n in os.listdir(folder) if catalog_io.read_bytes(os.path.join(folder, n)) == self.MARK]
                    self.assertTrue(held, "%s %d absent=%s: %s" % (call, nth, absent, message))

    def test_an_interrupt_right_after_a_publish_puts_that_file_back(self):
        for nth in (1, 2, 3):
            paths, expect = self.files(True)
            real, calls = catalog_io.publish_file, []

            def publish_file(path, *args, **kw):
                real(path, *args, **kw)
                calls.append(path)
                if len(calls) == nth:
                    raise KeyboardInterrupt()
            with mock.patch.object(catalog_io, "publish_file", publish_file):
                message = self.publish(paths, expect)
            self.check(paths, expect, message, message)
            self.assertEqual({p: catalog_io.read_bytes(p) for p in paths}, expect, message)

    def test_a_file_the_publication_never_wrote_is_not_called_put_back(self):
        paths, expect = self.files(False)
        real, calls = catalog_io.publish_file, []

        def publish_file(path, staged, *args, **kw):
            calls.append(path)
            if len(calls) == 2:
                os.remove(staged)
                raise catalog_io.CatalogIOError("stopped", "stopped", "look")
            return real(path, staged, *args, **kw)
        with mock.patch.object(catalog_io, "publish_file", publish_file):
            message = self.publish(paths, expect)
        self.assertEqual(message, "stopped; %s was put back to how it was before the pull: look, then run pull again"
                         % paths[0])

    def test_a_file_the_first_state_names_is_named_once(self):
        paths, expect = self.files(False)

        def refuse(name, *args):
            if name.endswith(".aside"):
                raise OSError(13, "Permission denied", name)
        with self.faulty("remove", 1, 1000, refuse):
            message = self.publish(paths, expect)
        self.assertNotIn("was left beside", message)
        self.assertEqual(message.count("delete "), 1)
        self.check(paths, expect, message, message)

    def test_a_folder_closed_in_the_rollback_names_the_saved_copy(self):  # a real fault: mode 000
        paths, expect = self.files(False)
        folder, real, calls = os.path.dirname(paths[1]), catalog_io.publish_file, []
        self.addCleanup(os.chmod, folder, 0o700)

        def publish_file(path, *args, **kw):
            calls.append(path)
            if len(calls) == 3:
                os.chmod(folder, 0)
                os.remove(args[0])  # as publish_file does on its way out
                raise OSError(5, "I/O error")
            return real(path, *args, **kw)
        with mock.patch.object(catalog_io, "publish_file", publish_file):
            message = self.publish(paths, expect)
        os.chmod(folder, 0o700)
        self.assertIn("%s is not as it was before the pull (it could not be read: [Errno 13] Permission denied" % paths[1], message)
        self.check(paths, expect, message, message, closed=paths[1])

    def test_a_file_left_by_a_put_back_is_named_even_in_a_closed_folder(self):  # gone is never assumed
        paths, expect = self.files(False)
        folder, real, calls = os.path.dirname(paths[1]), os.rename, []
        self.addCleanup(os.chmod, folder, 0o700)

        def rename(src, dst):
            real(src, dst)
            if src == paths[1]:
                calls.append(dst)
                if len(calls) == 2:  # its put-back
                    os.chmod(folder, 0)
            elif src == paths[2]:
                raise OSError(5, "I/O error")
        with mock.patch.object(os, "rename", rename):
            message = self.publish(paths, expect)
        os.chmod(folder, 0o700)
        self.assertIn("%s was left beside %s" % (calls[1], paths[1]), message)
        self.assertIn("check %s, keep what is needed, delete it" % calls[1], message)
        self.check(paths, expect, message, message, closed=paths[1])

    def test_a_fault_while_staging_leaves_no_staged_file(self):
        for call in ("open", "write"):
            for nth in (1, 2, 3):
                paths, expect = self.files(False)
                real, calls = tempfile.NamedTemporaryFile, []

                def named(*args, **kw):
                    calls.append(1)
                    if len(calls) == nth and call == "open":
                        raise OSError(28, "No space left")
                    f = real(*args, **kw)
                    if len(calls) == nth:
                        f.file.close()  # the write into it fails
                    return f
                with mock.patch.object(tempfile, "NamedTemporaryFile", named):
                    message = self.publish(paths, expect)
                self.assertIn("nothing was written, run pull again", message)
                self.check(paths, expect, message, "%s %d: %s" % (call, nth, message))

    def test_a_staged_file_that_cannot_be_removed_is_named_and_stops_no_put_back(self):
        paths, expect = self.files(False)
        real, calls, staged = catalog_io.publish_file, [], []

        def publish_file(path, name, *args, **kw):
            calls.append(path)
            if len(calls) == 2:
                os.remove(name)
                raise OSError(5, "I/O error")
            return real(path, name, *args, **kw)

        def refuse(name, *args):
            if os.path.dirname(name) == os.path.dirname(paths[2]):
                staged.append(name)
                raise OSError(13, "Permission denied", name)
        with mock.patch.object(catalog_io, "publish_file", publish_file), self.faulty("remove", 1, 1000, refuse):
            message = self.publish(paths, expect)
        self.assertEqual(message, "[Errno 5] I/O error; %s, staged for %s, could not be removed ([Errno 13] Permission "
                         "denied); %s was put back to how it was before the pull: delete %s, then run pull again"
                         % (staged[0], paths[2], paths[0], staged[0]))
        self.check(paths, expect, message, message)

    def test_an_interrupt_during_the_staged_cleanup_still_rolls_back(self):  # R135, FF6
        paths, expect = self.files(False)
        real, real_remove, calls = catalog_io.publish_file, os.remove, []
        mask = signal.pthread_sigmask(signal.SIG_BLOCK, [])

        def publish_file(path, staged, *args, **kw):
            calls.append(path)
            if len(calls) == 2:
                real_remove(staged)
                raise OSError(5, "I/O error")
            return real(path, staged, *args, **kw)

        def remove(name):
            if os.path.basename(name).startswith(".c.") and not name.endswith((".link", ".aside")):
                os.kill(os.getpid(), signal.SIGINT)  # a real signal, delivered unless held
            return real_remove(name)
        with mock.patch.object(catalog_io, "publish_file", publish_file), mock.patch.object(os, "remove", remove):
            try:
                message = self.publish(paths, expect)
            except KeyboardInterrupt:
                self.fail("the interrupt skipped the rollback: %r" % {p: catalog_io.read_bytes(p) for p in paths})
        self.assertEqual({p: catalog_io.read_bytes(p) for p in paths}, expect, message)
        self.assertEqual(message, "[Errno 5] I/O error; nothing was written, run pull again")
        self.assertEqual(signal.pthread_sigmask(signal.SIG_BLOCK, []), mask)  # the hold, nested in each put-back, ends
        self.check(paths, expect, message, message)

    def test_an_interrupt_during_the_rollback_names_the_saved_copies(self):  # R135, V15
        paths, expect = self.files(False)
        real, calls = translation_sync._read_or_error, []

        def read_or_error(path):
            calls.append(path)
            if len(calls) == 1:
                os.kill(os.getpid(), signal.SIGINT)
            return real(path)

        def put_back(path, *args):
            raise OSError(13, "Permission denied")
        with mock.patch.object(translation_sync, "_read_or_error", read_or_error), \
                mock.patch.object(translation_sync, "_put_back", put_back):
            try:
                message = self.publish_then_stop(paths, expect)
            except KeyboardInterrupt:
                self.fail("the interrupt left the copies of the old bytes unnamed")
        self.assertIn("%s is not as it was before the pull (it holds this pull's result" % paths[0], message)
        self.check(paths, expect, message, message)

    def test_a_failed_publish_ignores_ctrl_c_until_the_rollback_has_its_message(self):  # R147, FI1
        # Ignored, a Ctrl-C cannot become a KeyboardInterrupt on any instruction, whatever the Python version.
        before = signal.getsignal(signal.SIGINT)
        for at in ("hold", "cleanup", "rollback"):
            with self.subTest(at=at):
                paths, expect = self.files(False)
                real_publish, real_mask = catalog_io.publish_file, signal.pthread_sigmask
                real_remove, real_rollback = catalog_io.remove_left, translation_sync._rollback
                failed, seen = [], []

                def publish_file(path, staged, *args, **kw):
                    if not failed and path == paths[2]:
                        os.remove(staged)  # as publish_file does when it fails
                        failed.append(path)
                        raise OSError(5, "I/O error")
                    return real_publish(path, staged, *args, **kw)

                def ctrl_c(where):
                    if failed and at == where and not seen:
                        seen.append(signal.getsignal(signal.SIGINT))
                        os.kill(os.getpid(), signal.SIGINT)  # a real signal, twice: the user presses again
                        os.kill(os.getpid(), signal.SIGINT)

                def pthread_sigmask(how, signals):
                    if how == signal.SIG_BLOCK and not signals:
                        ctrl_c("hold")
                    return real_mask(how, signals)

                def remove_left(*args):
                    ctrl_c("cleanup")
                    return real_remove(*args)

                def rollback(*args):
                    ctrl_c("rollback")
                    return real_rollback(*args)
                with mock.patch.object(catalog_io, "publish_file", publish_file), \
                        mock.patch.object(catalog_io.signal, "pthread_sigmask", pthread_sigmask), \
                        mock.patch.object(catalog_io, "remove_left", remove_left), \
                        mock.patch.object(translation_sync, "_rollback", rollback):
                    try:
                        message = self.publish(paths, expect)
                    except KeyboardInterrupt:
                        self.fail("the interrupt skipped the rollback: %r" % {p: catalog_io.read_bytes(p) for p in paths})
                self.assertEqual(seen, [signal.SIG_IGN])
                self.assertEqual(signal.getsignal(signal.SIGINT), before)
                self.assertEqual({p: catalog_io.read_bytes(p) for p in paths}, expect, message)
                self.check(paths, expect, message, message)

    def test_a_sigterm_or_sighup_between_two_publishes_rolls_back(self):  # R153, FP6, spec §8 V14
        for sig in (signal.SIGTERM, signal.SIGHUP):
            for nth in (1, 2):
                with self.subTest(signal=sig.name, after=nth):
                    before = {s: signal.getsignal(s) for s in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP)}
                    paths, expect = self.files(False)
                    real, calls = catalog_io.publish_file, []

                    def publish_file(path, *args, **kw):
                        real(path, *args, **kw)
                        calls.append(path)
                        if len(calls) == nth:
                            os.kill(os.getpid(), sig)  # a real signal, twice: the second is sent during the rollback
                            os.kill(os.getpid(), sig)
                    with mock.patch.object(catalog_io, "publish_file", publish_file):
                        message = self.publish(paths, expect)
                    self.assertIsNotNone(message, "the signal did not stop the publication")
                    self.assertTrue(message.startswith("stopped by %s" % sig.name), message)
                    self.assertEqual({p: catalog_io.read_bytes(p) for p in paths}, expect, message)
                    self.check(paths, expect, message, message)
                    self.assertEqual({s: signal.getsignal(s) for s in before}, before)

    def test_a_publication_leaves_the_termination_handlers_as_they_were(self):  # R153
        before = {s: signal.getsignal(s) for s in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP)}
        paths, expect = self.files(False)
        self.assertIsNone(self.publish(paths, expect))
        self.assertEqual({s: signal.getsignal(s) for s in before}, before)

    def test_a_sigterm_sent_as_the_publication_ends_acts_after_it_as_it_was_set_to(self):  # R153
        seen = []
        previous = signal.signal(signal.SIGTERM, lambda signum, frame: seen.append(
            {p: catalog_io.read_bytes(p) for p in paths}))
        self.addCleanup(signal.signal, signal.SIGTERM, previous)
        paths, expect = self.files(False)
        real_held = catalog_io._interrupts_held
        held = []

        @contextlib.contextmanager
        def interrupts_held():
            with real_held():
                if sys._getframe(2).f_code.co_name == "restore":  # the hold of the handlers' restore
                    held.append(1)
                    os.kill(os.getpid(), signal.SIGTERM)
                yield
        with mock.patch.object(catalog_io, "_interrupts_held", interrupts_held):
            message = self.publish(paths, expect)
        self.assertIsNone(message)
        self.assertEqual(held, [1])
        self.assertEqual(seen, [{p: b"new " + p[-1:].encode() for p in paths}])

    def test_a_put_back_stopped_by_an_interrupt_stops_no_other_put_back(self):
        paths, expect = self.files(False)
        real, calls = translation_sync._put_back, []

        def put_back(path, *args):
            calls.append(path)
            if len(calls) == 1:
                raise KeyboardInterrupt()
            return real(path, *args)
        with mock.patch.object(translation_sync, "_put_back", put_back):
            message = self.publish_then_stop(paths, expect)
        self.assertEqual(calls, [paths[1], paths[0]])
        self.assertIn("%s was put back" % paths[0], message)
        self.check(paths, expect, message, message)

    def test_a_put_back_names_what_it_left_and_why_it_stopped(self):
        for attribute in ("conflict", "aside", "left", "staged"):
            for there in (True, False):
                for kind in ("why", "stopped", "state", "todo"):
                    paths, expect = self.files(False)
                    name = os.path.join(os.path.dirname(paths[1]), "other")
                    why = {"why": dict(why="the reason"), "stopped": dict(stopped=ValueError("the reason")),
                           "state": {}, "todo": dict(todo="act")}[kind]
                    error = catalog_io.CatalogIOError("m", "the reason" if kind == "state" else "a state", **dict(why, **{attribute: name}))

                    def put_back(path, *args):
                        if path == paths[1]:
                            if there:
                                with open(name, "wb") as f:
                                    f.write(self.MARK)
                            raise error
                        return real(path, *args)
                    real = translation_sync._put_back
                    with mock.patch.object(translation_sync, "_put_back", put_back):
                        message = self.publish_then_stop(paths, expect)
                    self.assertEqual("%s was left beside %s" % (name, paths[1]) in message, there, message)
                    self.assertEqual("the reason" in message, kind != "todo", message)
                    self.assertNotIn("a state", message)
                    self.check(paths, expect, message, message)

    def test_a_file_removed_in_the_rollback_is_called_missing(self):
        paths, expect = self.files(False)

        def put_back(path, *args):
            os.remove(path)
        with mock.patch.object(translation_sync, "_put_back", put_back):
            message = self.publish_then_stop(paths, expect)
        self.assertIn("%s is not as it was before the pull (it is missing)" % paths[0], message)
        self.check(paths, expect, message, message)

    def publish_then_stop(self, paths, expect):
        """publish_all stopped by an error at the third file, after two were published."""
        real, calls = catalog_io.publish_file, []

        def publish_file(path, staged, *args, **kw):
            calls.append(path)
            if len(calls) == 3:
                os.remove(staged)
                raise OSError(5, "I/O error")
            return real(path, staged, *args, **kw)
        with mock.patch.object(catalog_io, "publish_file", publish_file):
            return self.publish(paths, expect)

    def test_bytes_that_cannot_be_saved_stop_the_pull_before_it_writes(self):
        paths, expect = self.files(False)
        shutil.rmtree(self.saves)
        message = self.publish(paths, expect)
        os.makedirs(self.saves)
        self.assertIn("could not save the files as they were before the pull ([Errno 2] No such file or directory); "
                      "nothing was written, run pull again", message)
        self.check(paths, expect, message, message)

    def test_a_file_changed_after_the_check_stops_before_the_next_file_is_published(self):
        for changed in (1, 2):
            paths, expect = self.files(False)
            real, calls = catalog_io.publish_file, []

            def publish_file(path, staged, *args, **kw):
                if not calls:
                    with open(paths[changed], "wb") as f:
                        f.write(self.MARK)
                calls.append(path)
                return real(path, staged, *args, **kw)
            with mock.patch.object(catalog_io, "publish_file", publish_file):
                self.assertIsNotNone(self.publish(paths, expect))
            self.assertEqual(calls[:1], paths[:1])
            self.assertEqual(catalog_io.read_bytes(paths[0]), expect[paths[0]])
            self.assertEqual(catalog_io.read_bytes(paths[changed]), self.MARK)
            self.assertEqual(len(calls), 1, "no second file may be published")

    def test_a_stopped_publication_that_was_undone_says_nothing_was_written(self):
        paths, expect = self.files(False)
        real, calls = catalog_io.publish_file, []

        def publish_file(path, staged, *args, **kw):
            calls.append(path)
            if len(calls) == 3:
                os.remove(staged)  # as publish_file does on its way out
                raise OSError(5, "I/O error")
            return real(path, staged, *args, **kw)
        with mock.patch.object(catalog_io, "publish_file", publish_file):
            self.assertEqual(self.publish(paths, expect), "[Errno 5] I/O error; nothing was written, run pull again")
        self.check(paths, expect, "nothing was written", "")


if __name__ == "__main__":
    unittest.main()
