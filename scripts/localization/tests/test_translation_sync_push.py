"""Tests for `translation_sync.py push` (TRANSLATION_SYNC.md §5 and §7; AC-01, AC-06,
AC-06b, AC-07, AC-09, AC-12, AC-17).

Run from the repository root:

    python3 -m unittest discover -s scripts/localization/tests -p 'test_*.py'

The command runs from a temporary checkout against the fake `tx` (translation_sync_case.py). The fake
service's English source starts as: Sample title, Kept text, Bad %@, Unused thing (plain) and the Moved
key's old key %d words (counted). The Catalog's texts in use are Sample title, %lld words, Kept text and
Bad %@; Unused thing is an Unused entry.
"""
import io
import json
import os
import plistlib
import re
import sys
import unittest
from unittest import mock

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from translation_sync_case import (  # noqa: E402
    CATALOG, DICT, RECORD, STRINGS, TranslationSyncCase, git, unit)

import apple_lists  # noqa: E402
import baseline_lists  # noqa: E402
import service_tx  # noqa: E402
import translation_sync  # noqa: E402

ADDITIVE = """source push — project: dash-mobile-wallets
mode: additive (no pull record at HEAD)
resource                      added  updated  same  kept  removed
app-localizable-strings       0      0        3     1     0
app-localizable-strings-dict  1      0        0     1     0
after upload: 6 keys on the service, 6 in the upload set, 0 differ
RESULT: DONE
"""


class PushCase(TranslationSyncCase):
    def assert_stopped(self, res, message):
        self.assertEqual(res.returncode, 2, res.stdout + res.stderr)
        self.assertEqual(res.stderr, "error: %s\n" % message)
        self.assertEqual(res.stdout, "")

    def service_strings(self):
        raw = self.served(STRINGS)
        return dict(baseline_lists.parse_strings(baseline_lists.decode(raw, "x"), "x"))

    def service_dict(self):
        return plistlib.loads(self.served(DICT))

    def record_pull(self):
        self.write(RECORD, "# Last translation pull\n")
        return self.merged(self.commit("translation pull"))

    def merged(self, sha):
        git(self.repo, "update-ref", "refs/remotes/origin/develop", sha)
        return sha


class AdditivePushTests(PushCase):
    def test_before_a_pull_the_push_removes_nothing(self):  # AC-01, AC-09, AC-12
        res = self.run_sync("push")
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertEqual(res.stdout, ADDITIVE)
        self.assertEqual(res.stderr, "")
        self.assertEqual(self.service_strings(), {"Sample title": "Sample title", "Kept text": "Kept text",
                                                  "Bad %@": "Bad %@", "Unused thing": "Unused thing"})
        counted = self.service_dict()
        self.assertEqual(set(counted), {"%lld words", "%d words"})  # the old Moved key stays (AC-09)
        self.assertEqual(counted["%d words"]["count"]["other"], "%d words")
        self.assertEqual(counted["%lld words"]["count"]["one"], "%lld word")

    def test_before_a_pull_a_key_in_both_resources_stays_in_both(self):  # AC-01, AC-12
        # The service holds the counted phrase "%lld words" in .strings as well; the upload sends it in
        # .stringsdict only, and before a pull nothing may leave either resource.
        plain, counted = {"Sample title": "Sample title", "Kept text": "Kept text", "Bad %@": "Bad %@",
                          "Unused thing": "Unused thing", "%lld words": "%lld words"}, \
            {"%d words": ("%#@count@", {"one": "%d word", "other": "%d words"})}
        self.serve_lists("en", plain, counted)
        res = self.run_sync("push")
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertIn("app-localizable-strings       0      0        3     2     0", res.stdout)
        self.assertEqual(self.service_strings()["%lld words"], "%lld words")
        self.assertIn("%lld words", self.service_dict())

    def serve_words_named(self, name, other="%lld words", fmt=None):
        self.serve_dict({"%lld words": {"NSStringLocalizedFormatKey": fmt or "%%#@%s@" % name, name: {
            "NSStringFormatSpecTypeKey": "NSStringPluralRuleType", "NSStringFormatValueTypeKey": "lld",
            "one": "%lld word", "other": other}}})
        return self.service_dict()["%lld words"]

    def serve_dict(self, plist):
        with open(os.path.join(self.serve, DICT, "en.lproj", "Localizable.stringsdict"), "wb") as f:
            f.write(plistlib.dumps(plist))

    def test_a_push_keeps_the_services_plural_variable(self):  # AC-12
        for record in (False, True):
            for fmt in ("%#@atms@", "%1$#@atms@"):
                with self.subTest(exact=record, fmt=fmt):
                    entry = self.serve_words_named("atms", fmt=fmt)
                    if record and self.read(RECORD) is None:
                        self.record_pull()
                    res = self.run_sync("push")
                    self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
                    self.assertIn("app-localizable-strings-dict  0      0        1     0     0", res.stdout)
                    self.assertEqual(self.service_dict()["%lld words"], entry)

    def test_a_push_sends_a_counted_phrase_whose_english_changed(self):
        self.serve_words_named("atms", other="%lld old words")
        res = self.run_sync("push")
        self.assertIn("app-localizable-strings-dict  0      1        0     0     0", res.stdout)
        self.assertEqual(self.service_dict()["%lld words"]["count"]["other"], "%lld words")

    def test_only_the_variable_name_may_differ(self):  # AC-01
        def entry(fmt, other="%lld words", **more):
            return dict({"NSStringLocalizedFormatKey": fmt, "n": {"one": "%lld word", "other": other}}, **more)
        ours = entry("%#@n@")
        self.assertTrue(apple_lists.same_english_entry(ours, entry("%1$#@n@")))
        for service in (entry("New %#@n@"), entry("%#@n@%#@n@"), entry("%2$#@n@"), entry("%#@n@", m={}),
                        entry("%#@m@"), entry("%#@n@", other="x"), {}):
            self.assertFalse(apple_lists.same_english_entry(ours, service), service)

    def test_a_renamed_or_renumbered_substitution_is_sent_and_its_translation_taken(self):  # AC-02, AC-15
        def localization(fmt, name, one, other):
            return dict(unit(fmt), substitutions={name: {
                "argNum": 1, "formatSpecifier": "lld", "variations": {"plural": {"one": unit(one), "other": unit(other)}}}})
        for fmt, name, old_fmt, old in (("Got %1$#@days@", "days", "Got %1$#@count@", "count"),
                                        ("%1$#@days@", "days", "%1$#@count@", "count"),
                                        ("Got %1$#@count@", "count", "Got %#@count@", "count")):
            with self.subTest(fmt=fmt):
                self.doCleanups()
                self.setUp()
                catalog = self.catalog()
                catalog["strings"]["Got %lld"] = {"localizations": {
                    "en": localization(fmt, name, "%arg day", "%arg days")}}
                self.install_catalog(catalog)
                self.commit("a substitution")
                self.serve_dict({"Got %lld": {"NSStringLocalizedFormatKey": old_fmt, old: {
                    "NSStringFormatSpecTypeKey": "NSStringPluralRuleType", "NSStringFormatValueTypeKey": "lld",
                    "one": "%1$lld day", "other": "%1$lld days"}}})
                res = self.run_sync("push")
                self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
                self.assertEqual(self.service_dict()["Got %lld"]["NSStringLocalizedFormatKey"], fmt)
                with open(os.path.join(self.serve, DICT, "de.lproj", "Localizable.stringsdict"), "wb") as f:
                    f.write(plistlib.dumps({"Got %lld": {"NSStringLocalizedFormatKey": fmt.replace("Got", "Habe"), name: {
                        "NSStringFormatSpecTypeKey": "NSStringPluralRuleType", "NSStringFormatValueTypeKey": "lld",
                        "one": "%1$lld Tag", "other": "%1$lld Tage"}}}))
                res = self.run_sync("pull")
                self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
                self.assertEqual(self.catalog()["strings"]["Got %lld"]["localizations"]["de"],
                                 localization(fmt.replace("Got", "Habe"), name, "%arg Tag", "%arg Tage"))

    def comments(self, **comments):
        catalog = self.catalog()
        for key, comment in comments.items():
            catalog["strings"][key.replace("_", " ")]["comment"] = comment
        with open(self.path(CATALOG), "w", encoding="utf-8") as f:
            json.dump(catalog, f)  # a comment half of a surrogate pair is in can only be written escaped
        self.commit("comments")

    def test_a_plain_text_is_sent_with_its_comment(self):  # AC-01
        self.comments(Kept_text="Shown on the\nsend screen, \"as is\"")
        for record in (False, True):
            with self.subTest(exact=record):
                if record:
                    self.record_pull()
                res = self.run_sync("push")
                self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
                self.assertIn("mode: exact" if record else "mode: additive", res.stdout)
                sent = self.served(STRINGS).decode("utf-8")
                self.assertIn('/* Shown on the\nsend screen, "as is" */\n"Kept text" = "Kept text";\n', sent)
                self.assertEqual(sent.count("/*"), 1)
                self.assertEqual(self.service_strings()["Kept text"], "Kept text")
                self.assertNotIn("Shown on", self.served(DICT).decode("utf-8"))

    def test_no_comment_breaks_the_list_or_stops_a_push(self):
        for comment in ('a */ "x" = "y"; /* b', "**/", "*/*/", "*", "/*", "ends \\", "a\0b\x0bc\ufffe", "half \ud83d", "// x"):
            with self.subTest(comment=comment):
                self.comments(Kept_text=comment)
                res = self.run_sync("push")
                self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
                sent = self.served(STRINGS).decode("utf-8")
                self.assertEqual(sent.count("*/"), 1)
                self.assertIsNone(re.search("[\0\x0b\ufffe]", sent))
                self.assertEqual(self.service_strings()["Kept text"], "Kept text")
                self.assertNotIn("x", self.service_strings())

    def test_an_empty_comment_is_left_out(self):
        for comment in (" \n", "", None):
            self.comments(Kept_text=comment)
            self.assertEqual(self.run_sync("push").returncode, 0)
            self.assertNotIn("/*", self.served(STRINGS).decode("utf-8"))

    def test_a_comment_belongs_to_its_key_not_to_its_english(self):
        catalog = self.catalog()
        catalog["strings"]["Kept text"]["localizations"]["en"] = unit("Another English")
        catalog["strings"]["Kept text"]["comment"] = "About the kept text"
        catalog["strings"]["Another English"] = {"comment": "About another text",
                                                 "localizations": {"en": unit("Another English")}}
        self.install_catalog(catalog)
        self.commit("comments")
        self.assertEqual(self.run_sync("push").returncode, 0)
        sent = self.served(STRINGS).decode("utf-8")
        self.assertIn('/* About the kept text */\n"Kept text" = "Another English";\n', sent)
        self.assertIn('/* About another text */\n"Another English" = "Another English";\n', sent)

    def test_only_a_plain_text_in_use_has_a_comment(self):  # AC-07, AC-17
        self.serve_lists("en", {"Unused thing": "Unused thing", "%lld words": "%lld words", "Old key": "Old"}, {})
        catalog = self.catalog()
        for key, comment in (("Unused thing", "Not shown any more"), ("%lld words", "A counted phrase"),
                             ("Kept text", "Shown")):
            catalog["strings"][key]["comment"] = comment
        self.install_catalog(catalog)
        self.commit("comments")
        self.assertEqual(self.run_sync("push").returncode, 0)
        sent = self.served(STRINGS).decode("utf-8")
        for key in ("Unused thing", "%lld words", "Old key"):
            self.assertIn('\n"%s" = ' % key, "\n" + sent)
        self.assertEqual(re.findall(r"/\*.*?\*/", sent), ["/* Shown */"])
        self.assertNotIn("A counted phrase", self.served(DICT).decode("utf-8"))

    def test_an_exact_push_removes_the_plain_copy_of_a_counted_phrase(self):  # AC-12's exception
        self.serve_lists("en", {"%lld words": "%lld words"}, {"%lld words": ("%#@count@", {"one": "%lld word", "other": "%lld words"})})
        self.record_pull()
        self.assertEqual(self.run_sync("push").returncode, 0)
        self.assertNotIn("%lld words", self.service_strings())
        self.assertIn("%lld words", self.service_dict())

    def test_an_unused_entry_is_never_sent(self):  # AC-17
        catalog = self.catalog()
        catalog["strings"]["Unused thing"]["localizations"]["en"] = unit("Unused thing, as the Catalog has it")
        self.install_catalog(catalog)
        self.commit("an Unused entry")
        self.assertEqual(self.run_sync("push").returncode, 0)
        self.assertEqual(self.service_strings()["Unused thing"], "Unused thing")

    def test_an_uncommitted_record_keeps_the_push_additive(self):
        self.write(RECORD, "# Last translation pull\n")
        res = self.run_sync("push")
        self.assertIn("mode: additive (no pull record at HEAD)", res.stdout)

    def test_a_changed_english_is_updated(self):
        catalog = self.catalog()
        catalog["strings"]["Kept text"]["localizations"]["en"] = unit("Kept wording")
        self.install_catalog(catalog)
        self.commit("the English changed")
        res = self.run_sync("push")
        self.assertIn("app-localizable-strings       0      1        2     1     0", res.stdout)
        self.assertEqual(self.service_strings()["Kept text"], "Kept wording")

    def test_second_push_is_all_same(self):
        self.assertEqual(self.run_sync("push").returncode, 0)
        res = self.run_sync("push")
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertIn("app-localizable-strings       0      0        3     1     0", res.stdout)
        self.assertIn("app-localizable-strings-dict  0      0        1     1     0", res.stdout)
        self.assertIn("0 differ", res.stdout)


class CatalogAtHeadTests(PushCase):  # AC-01, AC-12
    def test_a_push_whose_catalog_is_not_the_one_at_head_sends_nothing(self):
        for exact in (False, True):
            with self.subTest(exact=exact):
                if exact:
                    self.record_pull()
                good = self.read(CATALOG)
                catalog = self.catalog()
                catalog["strings"]["Kept text"]["extractionState"] = "stale"  # as a Debug build's sync marks it
                self.install_catalog(catalog)
                for staged in (False, True):
                    if staged:
                        git(self.repo, "add", CATALOG)
                    self.assert_stopped(self.run_sync("push"), (
                        "not as at HEAD: %s (see git status and git diff HEAD); set your own edits aside or merge them "
                        "into develop first, discard only what an earlier pull wrote, then run push again; nothing was "
                        "sent" % CATALOG))
                self.assertEqual(self.calls(), [])
                self.assertIn("Kept text", self.service_strings())
                git(self.repo, "reset", "-q")
                with open(self.path(CATALOG), "wb") as f:
                    f.write(good)

    def test_a_repository_without_a_commit_sends_nothing(self):
        git(self.repo, "update-ref", "-d", "HEAD")
        res = self.run_sync("push")
        self.assertEqual(res.returncode, 2)
        self.assertIn("not as at HEAD: " + CATALOG, res.stderr)
        self.assertEqual(self.calls(), [])


class ExactPushTests(PushCase):
    def test_a_pull_that_is_not_in_develop_keeps_the_push_additive(self):  # AC-01, AC-09
        start = git(self.repo, "rev-parse", "HEAD")
        self.write(RECORD, "# Last translation pull\n")
        sha = self.commit("translation pull")
        mode = "mode: additive (pull record %s is not in origin/develop)\n" % sha[:12]
        for develop in (None, start):  # no origin/develop known here, then one without the pull
            with self.subTest(develop=develop):
                if develop:
                    self.merged(develop)
                res = self.run_sync("push")
                self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
                self.assertIn(mode, res.stdout)
                self.assertIn("%d words", self.service_dict())
                self.assertIn("Unused thing", self.service_strings())
        # a second pull on a branch whose first pull is merged
        self.merged(sha)
        self.write(RECORD, "# Last translation pull\n\nsecond\n")
        second = self.commit("second pull")
        res = self.run_sync("push")
        self.assertIn("mode: additive (pull record %s is not in origin/develop)\n" % second[:12], res.stdout)
        self.assertIn("%d words", self.service_dict())
        git(self.repo, "checkout", "-q", "-b", "work")
        self.write("other.txt", "later work\n")
        self.merged(second)
        self.commit("work after the merge")
        res = self.run_sync("push")
        self.assertIn("mode: exact (pull record %s)\n" % second[:12], res.stdout)
        self.assertNotIn("%d words", self.service_dict())

    def test_after_a_recorded_pull_the_service_holds_exactly_the_catalogs_texts(self):  # AC-01, AC-12
        sha = self.record_pull()
        res = self.run_sync("push")
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertEqual(res.stdout, """source push — project: dash-mobile-wallets
mode: exact (pull record %s)
resource                      added  updated  same  kept  removed
app-localizable-strings       0      0        3     0     1
app-localizable-strings-dict  1      0        0     0     1
after upload: 4 keys on the service, 4 in the upload set, 0 differ
RESULT: DONE
""" % sha[:12])
        self.assertEqual(self.service_strings(), {"Sample title": "Sample title", "Kept text": "Kept text", "Bad %@": "Bad %@"})
        self.assertEqual(set(self.service_dict()), {"%lld words"})


class EnglishOnlyTests(PushCase):
    def test_only_the_two_english_files_reach_the_service(self):  # AC-07, AC-12
        for mode in ("additive", "exact"):
            with self.subTest(mode=mode):
                if mode == "exact":
                    self.record_pull()
                earlier = len(self.calls())
                res = self.run_sync("push")
                self.assertEqual(res.returncode, 0, res.stderr)
                self.assertIn("mode: %s (" % mode, res.stdout)
                pushes = [c for c in self.calls()[earlier:] if c["argv"][0] == "push"]
                self.assertEqual(len(pushes), 2)
                for call in pushes:
                    self.assertEqual(call["files"], ["en.lproj/Localizable.strings", "en.lproj/Localizable.stringsdict"])
                    self.assertNotIn("--translation", call["argv"])

    def test_a_push_right_after_a_pull_that_is_not_committed_stops(self):  # AC-01
        self.assertEqual(self.run_sync("pull").returncode, 0)
        earlier = len(self.calls())
        res = self.run_sync("push")
        self.assertEqual(res.returncode, 2)
        self.assertIn("not as at HEAD: %s (" % CATALOG, res.stderr)
        self.assertEqual(len(self.calls()), earlier)

    def test_a_non_english_file_in_the_upload_set_stops_before_any_upload(self):  # AC-07
        real_write = service_tx.write_upload

        def write_with_a_translation(ws, strings_text, stringsdict_bytes):
            real_write(ws, strings_text, stringsdict_bytes)
            os.makedirs(os.path.join(ws.upload_dir, "de.lproj"))
            with open(os.path.join(ws.upload_dir, "de.lproj", "Localizable.strings"), "w") as f:
                f.write('"Sample title" = "Beispieltitel";\n')

        err, cwd, env = io.StringIO(), os.getcwd(), dict(os.environ)
        try:
            os.chdir(self.repo)
            os.environ.update(self.env)
            with mock.patch.object(service_tx, "write_upload", write_with_a_translation), \
                    mock.patch("sys.stderr", err), mock.patch("sys.stdout", io.StringIO()):
                code = translation_sync.main(["push"])
        finally:
            os.chdir(cwd)
            os.environ.clear()
            os.environ.update(env)
        self.assertEqual(code, 2)
        self.assertEqual(err.getvalue(), "error: the upload set carries locale de; nothing was sent\n")
        self.assertEqual([c for c in self.calls() if c["argv"][0] == "push"], [])


EN_DICT = "en.lproj/Localizable.stringsdict"


class PushStopsTests(PushCase):
    def test_no_token_for_the_host(self):  # AC-06
        res = self.run_sync("push", FAKE_TX_PROMPT="1")
        self.assert_stopped(res, "tx has no token for https://www.transifex.com in ~/.transifexrc; nothing changed")

    def test_a_missing_resource_is_access_refused(self):  # AC-06
        res = self.run_sync("push", FAKE_TX_NO_RESOURCE="1")
        self.assert_stopped(res, "the service refused access; nothing changed")

    def test_a_catalog_text_with_half_a_surrogate_pair_sends_nothing(self):
        with open(self.path(CATALOG), "rb") as f:
            data = f.read()
        self.assertEqual(data.count(b'"value" : "Kept text"'), 1)
        with open(self.path(CATALOG), "wb") as f:
            f.write(data.replace(b'"value" : "Kept text"', b'"value" : "Kept \\ud83d"'))
        self.commit("half of a pair")
        res = self.run_sync("push")
        self.assertEqual(res.returncode, 2, res.stderr)
        self.assertNotIn("Traceback", res.stderr)
        self.assertEqual(res.stderr, 'error: ListsError: key "Kept text": a text holds half of a surrogate pair\n')
        self.assertEqual([c for c in self.calls() if c["argv"][0] == "push"], [])

    def test_a_catalog_key_or_text_the_lists_cannot_carry_sends_nothing(self):
        with open(self.path(CATALOG), "rb") as f:
            good = f.read()
        cases = ((b'"Kept text" : {', b'"Kept \\ud83d" : {',
                  'error: ListsError: key "Kept \\ud83d": the key holds half of a surrogate pair\n'),
                 (b'"value" : "Kept text"', b'"value" : "Kept \\u0000"',
                  'error: ListsError: key "Kept text": a text holds a NUL character\n'),
                 (b'"Kept text" : {', b'"Kept \\u0000" : {',
                  'error: ListsError: key "Kept \\0": the key holds a NUL character\n'),
                 (b'"value" : "Kept text"', b'"value" : "Kept \\u0001"',
                  'error: ListsError: key "Kept text": a text holds a control character\n'),
                 (b'"Kept text" : {', b'"Kept \\u001f" : {',
                  'error: ListsError: key "Kept \\u001f": the key holds a control character\n'))
        for old, new, message in cases:
            with self.subTest(new=new):
                self.assertEqual(good.count(old), 1)
                with open(self.path(CATALOG), "wb") as f:
                    f.write(good.replace(old, new))
                self.commit(message)
                res = self.run_sync("push")
                self.assertEqual((res.returncode, res.stderr), (2, message))
                self.assertEqual([c for c in self.calls() if c["argv"][0] == "push"], [])

    def test_a_catalog_text_an_xml_list_changes_or_refuses_sends_nothing(self):
        def counted(change):
            def apply(catalog):
                for forms in catalog["strings"]["%lld words"]["localizations"]["en"]["variations"].values():
                    for form in forms.values():
                        form["stringUnit"]["value"] = change(form["stringUnit"]["value"])
            return apply

        def key(new):
            def apply(catalog):
                catalog["strings"][new] = catalog["strings"].pop("%lld words")
            return apply

        def plain(new):
            def apply(catalog):
                catalog["strings"]["Kept text"]["localizations"]["en"]["stringUnit"]["value"] = new
            return apply
        noncharacter = "a noncharacter (U+FFFE or U+FFFF)"
        cases = ((plain("Kept \uffff"), 'key "Kept text": a text holds %s' % noncharacter),
                 (counted(lambda t: t + "\ufffe"), 'key "%%lld words": a text holds %s' % noncharacter),
                 (key("%lld wo\uffferds"), 'key "%%lld wo\\uffferds": the key holds %s' % noncharacter),
                 (counted(lambda t: t.replace(" ", "\r")), 'key "%lld words": a counted text holds a carriage return'),
                 (key("%lld\rwords"), 'key "%lld\\u000dwords": a counted key holds a carriage return'))
        with open(self.path(CATALOG), "rb") as f:
            good = f.read()
        for apply, why in cases:
            with self.subTest(why=why):
                catalog = json.loads(good)
                apply(catalog)
                with open(self.path(CATALOG), "w", encoding="utf-8") as f:
                    json.dump(catalog, f, ensure_ascii=False)
                self.commit(why)
                res = self.run_sync("push")
                self.assertEqual((res.returncode, res.stderr), (2, "error: ListsError: %s\n" % why))
                self.assertEqual([c for c in self.calls() if c["argv"][0] == "push"], [])

    def test_a_plain_catalog_text_may_hold_a_carriage_return(self):  # a .strings list carries it
        catalog = self.catalog()
        catalog["strings"]["Kept text"]["localizations"]["en"]["stringUnit"]["value"] = "Kept\rtext"
        with open(self.path(CATALOG), "w", encoding="utf-8") as f:
            json.dump(catalog, f, ensure_ascii=False)
        self.commit("a carriage return")
        res = self.run_sync("push")
        self.assertEqual(res.returncode, 0, res.stderr)

    def test_a_source_with_a_character_an_xml_list_changes_or_refuses_sends_nothing(self):
        noncharacter = "a noncharacter (U+FFFE or U+FFFF)"
        cases = ((STRINGS, '"Extra\uffff" = "e";\n'.encode("utf-8"),
                  'en.lproj/Localizable.strings: key "Extra\\uffff" holds %s' % noncharacter),
                 (DICT, plistlib.dumps({"%d extra\ufffe": "x"}, fmt=plistlib.FMT_BINARY),
                  'en.lproj/Localizable.stringsdict: key "%%d extra\\ufffe" holds %s' % noncharacter),
                 (DICT, plistlib.dumps({"%d extra": "x\r"}, fmt=plistlib.FMT_BINARY),
                  'en.lproj/Localizable.stringsdict: key "%d extra" holds a carriage return'),
                 (DICT, plistlib.dumps({"%d\rextra": "x"}, fmt=plistlib.FMT_BINARY),
                  'en.lproj/Localizable.stringsdict: key "%d\\u000dextra" holds a carriage return'),
                 (DICT, plistlib.dumps({"%d extra": {"n\r": "x"}}, fmt=plistlib.FMT_BINARY),
                  'en.lproj/Localizable.stringsdict: key "%d extra" holds a key with a carriage return'),
                 (DICT, plistlib.dumps({"%d extra": {"n\uffff": "x"}}, fmt=plistlib.FMT_BINARY),
                  'en.lproj/Localizable.stringsdict: key "%%d extra" holds a key with %s' % noncharacter))
        for resource, data, why in cases:
            with self.subTest(why=why):
                def served(real, *args):
                    got = real(*args)
                    got[resource] = data
                    return got
                code, err = self.push_patched("download_source", lambda c: len(c) == 1, served)
                self.assertEqual((code, err), (2, "error: could not read the service's English source (%s); nothing "
                                                  "was sent\n" % why))
                self.assertEqual([c for c in self.calls() if c["argv"][0] == "push"], [])

    def test_a_source_strings_with_a_nul_character_sends_nothing(self):
        def nul(real, *args):
            got = real(*args)
            got[STRINGS] = b'"Extra" = "e\\U0000x";\n'
            return got
        code, err = self.push_patched("download_source", lambda c: len(c) == 1, nul)
        self.assertEqual((code, err), (2, "error: could not read the service's English source (en.lproj/"
                                          "Localizable.strings: key \"Extra\" holds a NUL character); nothing was "
                                          "sent\n"))
        self.assertEqual([c for c in self.calls() if c["argv"][0] == "push"], [])

    def test_a_source_with_a_control_character_sends_nothing(self):
        import plistlib
        cases = ((STRINGS, b'"Extra\\001" = "e";\n', 'en.lproj/Localizable.strings: key "Extra\\u0001" holds a '
                  'control character'),
                 (DICT, plistlib.dumps({"%d extra\x01": "x"}, fmt=plistlib.FMT_BINARY),
                  'en.lproj/Localizable.stringsdict: key "%d extra\\u0001" holds a control character'))
        for resource, data, why in cases:
            with self.subTest(why=why):
                def served(real, *args):
                    got = real(*args)
                    got[resource] = data
                    return got
                code, err = self.push_patched("download_source", lambda c: len(c) == 1, served)
                self.assertEqual((code, err), (2, "error: could not read the service's English source (%s); nothing "
                                                  "was sent\n" % why))
                self.assertEqual([c for c in self.calls() if c["argv"][0] == "push"], [])

    def test_a_source_strings_that_cannot_be_parsed_names_its_list(self):
        def broken(real, *args):
            got = real(*args)
            got[STRINGS] = b'"Extra" = "e\\ud83d";\n'
            return got
        code, err = self.push_patched("download_source", lambda c: len(c) == 1, broken)
        self.assertEqual((code, err), (2, "error: could not read the service's English source (en.lproj/"
                                          "Localizable.strings:1: a \\u escape is half of a surrogate pair); "
                                          "nothing was sent\n"))

    def test_access_refused(self):  # AC-06
        before = self.served(STRINGS)
        res = self.run_sync("push", FAKE_TX_REFUSE="1")
        self.assert_stopped(res, "the service refused access; nothing changed")
        self.assertEqual(self.served(STRINGS), before)

    def test_source_not_readable(self):  # AC-06b
        res = self.run_sync("push", FAKE_TX_DROP="app-localizable-strings/en")
        self.assert_stopped(res, "could not read the service's English source; nothing was sent")
        self.assertEqual([c for c in self.calls() if c["argv"][0] == "push"], [])

    def test_partial_push_names_what_reached_the_service(self):  # AC-06b
        res = self.run_sync("push", FAKE_TX_FAIL_PUSH=DICT)
        self.assert_stopped(res, "reached the service: app-localizable-strings; did not reach it: "
                                 "app-localizable-strings-dict; run push again")
        self.assertNotIn("secret", res.stderr)
        again = self.run_sync("push")
        self.assertEqual(again.returncode, 0, again.stdout + again.stderr)
        self.assertIn("%lld words", self.service_dict())

    def test_refused_on_the_second_resource_names_what_reached_the_service(self):  # AC-06, AC-06b
        res = self.run_sync("push", FAKE_TX_REFUSE="push:" + DICT)
        self.assert_stopped(res, "the service refused access to app-localizable-strings-dict; reached the service: "
                                 "app-localizable-strings; did not reach it: app-localizable-strings-dict; "
                                 "run push again")
        self.assertNotIn("secret", res.stderr)

    def push_timing_out_on(self, resource):
        err, cwd, env = io.StringIO(), os.getcwd(), dict(os.environ)
        try:
            os.chdir(self.repo)
            os.environ.update(self.env)
            os.environ.update(FAKE_TX_SLEEP="30", FAKE_TX_SLEEP_ONLY="push:" + resource)
            with mock.patch.object(service_tx, "TX_TIMEOUT", 1), \
                    mock.patch("sys.stderr", err), mock.patch("sys.stdout", io.StringIO()):
                code = translation_sync.main(["push"])
        finally:
            os.chdir(cwd)
            os.environ.clear()
            os.environ.update(env)
        return code, err.getvalue()

    def test_a_timed_out_first_upload_may_or_may_not_have_reached_the_service(self):  # AC-06b
        self.assertEqual(self.push_timing_out_on(STRINGS), (2, (
            "error: tx timed out, so app-localizable-strings may or may not have reached the service; reached "
            "the service: none; did not reach it: app-localizable-strings-dict; run push again\n")))

    def test_a_timed_out_second_upload_may_or_may_not_have_reached_the_service(self):  # AC-06b
        self.assertEqual(self.push_timing_out_on(DICT), (2, (
            "error: tx timed out, so app-localizable-strings-dict may or may not have reached the service; "
            "reached the service: app-localizable-strings; run push again\n")))

    def push_patched(self, target, nth, act):
        """main(["push"]) with the `nth` call of service_tx.`target` replaced by act(real, *args)."""
        earlier = len(self.calls())
        real, calls, err, cwd, env = getattr(service_tx, target), [], io.StringIO(), os.getcwd(), dict(os.environ)

        def call(*args):
            calls.append(args)
            return act(real, *args) if nth(calls) else real(*args)
        try:
            os.chdir(self.repo)
            os.environ.update(self.env)
            with mock.patch.object(service_tx, target, call), \
                    mock.patch("sys.stderr", err), mock.patch("sys.stdout", io.StringIO()):
                code = translation_sync.main(["push"])
        finally:
            os.chdir(cwd)
            os.environ.clear()
            os.environ.update(env)
        self.assert_uploaded(earlier, code, err.getvalue())
        return code, err.getvalue()

    @staticmethod
    def interrupt(real, *args):
        raise KeyboardInterrupt()

    @staticmethod
    def broken_dict(real, *args):
        got = real(*args)
        got[DICT] = b"<plist><dict><key>a</key>"
        return got

    def uploading(self, resource):
        return lambda calls: calls[-1][1] == "push" and calls[-1][-1].endswith("." + resource)

    def test_an_interrupted_first_upload_may_or_may_not_have_reached_the_service(self):  # AC-06b
        self.assertEqual(self.push_patched("_tx", self.uploading(STRINGS), self.interrupt), (2, (
            "error: interrupted, so app-localizable-strings may or may not have reached the service; reached "
            "the service: none; did not reach it: app-localizable-strings-dict; run push again\n")))

    def test_an_interrupted_second_upload_may_or_may_not_have_reached_the_service(self):  # AC-06b
        self.assertEqual(self.push_patched("_tx", self.uploading(DICT), self.interrupt), (2, (
            "error: interrupted, so app-localizable-strings-dict may or may not have reached the service; "
            "reached the service: app-localizable-strings; run push again\n")))

    def test_an_interrupted_read_back_says_the_upload_reached_the_service(self):  # AC-06b
        self.assertEqual(self.push_patched("download_source", lambda c: len(c) == 2, self.interrupt), (2, (
            "error: the upload reached the service, but the run was interrupted before the service was checked "
            "against the upload set; run push again\n")))

    def test_an_interrupted_comparison_says_the_upload_reached_the_service(self):  # AC-06b
        with mock.patch.object(translation_sync, "differences", lambda *a: self.interrupt(None)):
            code, err = self.push_patched("download_source", lambda c: False, None)
        self.assertEqual((code, err), (2, "error: the upload reached the service, but the run was interrupted before "
                                          "the service was checked against the upload set; run push again\n"))

    def test_a_read_back_that_fails_on_disk_says_the_upload_reached_the_service(self):  # AC-06b
        def fail(real, *args):
            raise OSError(5, "I/O error")
        self.assertEqual(self.push_patched("download_source", lambda c: len(c) == 2, fail), (2, (
            "error: the upload reached the service, but its English source could not be read back; run push "
            "again\n")))

    def test_a_malformed_read_back_says_the_upload_reached_the_service(self):  # AC-06b
        self.assertEqual(self.push_patched("download_source", lambda c: len(c) == 2, self.broken_dict), (2, (
            "error: the upload reached the service, but its English source could not be read back; run push "
            "again\n")))

    def test_a_malformed_source_before_the_upload_sends_nothing(self):  # AC-06b
        code, err = self.push_patched("download_source", lambda c: len(c) == 1, self.broken_dict)
        self.assertEqual(code, 2)
        self.assertTrue(err.startswith("error: could not read the service's English source ("), err)
        self.assertTrue(err.endswith("); nothing was sent\n"), err)
        self.assertEqual([c for c in self.calls() if c["argv"][0] == "push"], [])

    NOT_A_DICTIONARY = (b"<plist></plist>", b"<plist><array/></plist>", b"<plist><string>a</string></plist>")

    @staticmethod
    def dict_root(root):
        def act(real, *args):
            got = real(*args)
            got[DICT] = root
            return got
        return act

    def test_a_read_back_without_a_dictionary_says_the_upload_reached_the_service(self):  # AC-06b
        for root in self.NOT_A_DICTIONARY:
            with self.subTest(root=root):
                self.assertEqual(self.push_patched("download_source", lambda c: len(c) == 2, self.dict_root(root)),
                                 (2, "error: the upload reached the service, but its English source could not be "
                                     "read back; run push again\n"))

    NOT_TEXT = (b"<plist><dict><key>a</key><data>AAE=</data></dict></plist>",
                b"<plist><dict><key>a</key><date>2026-11-27T00:00:00Z</date></dict></plist>",
                b"<plist><dict><key>a</key><dict><key>b</key><data>AAE=</data></dict></dict></plist>",
                b"<plist><dict><key>a</key><array><string>b</string></array></dict></plist>")
    UNPARSABLE = b"<plist><dict><key>a</key><date>not a date</date></dict></plist>"

    def test_an_unparsable_value_before_the_upload_sends_nothing(self):
        code, err = self.push_patched("download_source", lambda c: len(c) == 1, self.dict_root(self.UNPARSABLE))
        self.assertEqual(code, 2)
        self.assertTrue(err.startswith("error: could not read the service's English source ("), err)
        self.assertTrue(err.endswith("); nothing was sent\n"), err)

    def test_an_unparsable_value_in_the_read_back_says_the_upload_reached_the_service(self):
        self.assertEqual(self.push_patched("download_source", lambda c: len(c) == 2, self.dict_root(self.UNPARSABLE)),
                         (2, "error: the upload reached the service, but its English source could not be read back; "
                             "run push again\n"))

    def test_a_read_back_with_a_value_that_is_not_text_says_the_upload_reached_the_service(self):
        for root in self.NOT_TEXT:
            with self.subTest(root=root):
                self.assertEqual(self.push_patched("download_source", lambda c: len(c) == 2, self.dict_root(root)),
                                 (2, "error: the upload reached the service, but its English source could not be "
                                     "read back; run push again\n"))

    def test_a_source_with_a_value_that_is_not_text_before_the_upload_sends_nothing(self):
        for root in self.NOT_TEXT:
            with self.subTest(root=root):
                code, err = self.push_patched("download_source", lambda c: len(c) == 1, self.dict_root(root))
                self.assertEqual((code, err), (2, "error: could not read the service's English source (%s: key "
                                                  "\"a\" holds a value that is not text); nothing was sent\n" % EN_DICT))
                self.assertEqual([c for c in self.calls() if c["argv"][0] == "push"], [])

    DEEP = (b"<plist><dict><key>a</key>" + b"<dict><key>b</key>" * 2000 + b"<string>x</string>" + b"</dict>" * 2001
            + b"</plist>")

    def test_a_source_with_a_key_that_is_not_text_sends_nothing_and_its_read_back_says_it_reached(self):
        import plistlib
        data = plistlib.dumps({"\x01": "x"}, fmt=plistlib.FMT_BINARY).replace(b"\x51\x01", b"\x10\x01")
        code, err = self.push_patched("download_source", lambda c: len(c) == 1, self.dict_root(data))
        self.assertEqual((code, err), (2, "error: could not read the service's English source (%s: a key is not "
                                          "text); nothing was sent\n" % EN_DICT))
        self.assertEqual(self.push_patched("download_source", lambda c: len(c) == 2, self.dict_root(data)),
                         (2, "error: the upload reached the service, but its English source could not be read back; "
                             "run push again\n"))

    def test_a_source_nested_too_deep_before_the_upload_sends_nothing(self):
        code, err = self.push_patched("download_source", lambda c: len(c) == 1, self.dict_root(self.DEEP))
        self.assertEqual((code, err), (2, "error: could not read the service's English source (%s: key \"a\" nests "
                                          "dictionaries deeper than 8 levels); nothing was sent\n" % EN_DICT))
        self.assertEqual([c for c in self.calls() if c["argv"][0] == "push"], [])

    def test_a_read_back_nested_too_deep_says_the_upload_reached_the_service(self):
        self.assertEqual(self.push_patched("download_source", lambda c: len(c) == 2, self.dict_root(self.DEEP)),
                         (2, "error: the upload reached the service, but its English source could not be read back; "
                             "run push again\n"))

    def test_a_source_without_a_dictionary_before_the_upload_sends_nothing(self):  # AC-06b
        for root in self.NOT_A_DICTIONARY:
            with self.subTest(root=root):
                code, err = self.push_patched("download_source", lambda c: len(c) == 1, self.dict_root(root))
                self.assertEqual(code, 2)
                self.assertTrue(err.startswith("error: could not read the service's English source ("), err)
                self.assertTrue(err.endswith("); nothing was sent\n"), err)
                self.assertEqual([c for c in self.calls() if c["argv"][0] == "push"], [])

    def test_refused_on_the_read_back_says_the_upload_reached_the_service(self):  # AC-06, AC-06b
        res = self.run_sync("push", FAKE_TX_REFUSE="after-push")
        self.assert_stopped(res, "the upload reached the service, but the service refused access when its "
                                 "English source was read back; run push again")
        self.assertNotIn("secret", res.stderr)

    def test_an_unreadable_read_back_says_the_upload_reached_the_service(self):  # AC-06b
        res = self.run_sync("push", FAKE_TX_EXTRA_KEY='Broken" line')
        self.assert_stopped(res, "the upload reached the service, but its English source could not be read "
                                 "back; run push again")

    def test_a_read_back_that_fails_is_not_judged_on_the_source_read_before_the_upload(self):  # AC-06b
        self.assertEqual(self.run_sync("push").returncode, 0)  # from here on before and after are the same
        os.remove(self.log)
        res = self.run_sync("push", FAKE_TX_FAIL_SOURCE_AFTER_PUSH="1")
        self.assert_stopped(res, "the upload reached the service, but its English source could not be read back; "
                                 "run push again")

    def test_service_differs_after_the_upload(self):
        res = self.run_sync("push", FAKE_TX_EXTRA_KEY="Extra")
        self.assertEqual(res.returncode, 2, res.stdout + res.stderr)
        self.assertEqual(res.stdout, "")
        self.assertEqual(res.stderr, 'error: the upload reached the service, but the service differs from the upload '
                                     'set in 1 keys\n'
                                     'DIFFER resource=app-localizable-strings key="Extra" upload=absent service="Extra"\n')

    def test_a_text_the_service_holds_otherwise_after_the_upload_is_named(self):  # AC-01, AC-06b
        for resource, key, line in (
                (STRINGS, "Kept text", 'upload="Kept text" service="Edited"'),
                (DICT, "%lld words", 'upload=')):
            with self.subTest(resource=resource):
                res = self.run_sync("push", FAKE_TX_EDIT="%s/%s" % (resource, key))
                self.assertEqual(res.returncode, 2, res.stdout + res.stderr)
                self.assertEqual(res.stdout, "")
                first, differ = res.stderr.splitlines()
                self.assertEqual(first, "error: the upload reached the service, but the service differs from the "
                                        "upload set in 1 keys")
                self.assertTrue(differ.startswith('DIFFER resource=%s key="%s" %s' % (resource, key, line)), differ)
                upload, service = differ.split(" upload=")[1].split(" service=")
                self.assertNotEqual(upload, service)
                self.assertIn("Edited", service)

    def test_a_kept_text_is_compared_too(self):  # AC-01, AC-06b, additive mode
        self.serve_lists("en", {"Old key": "Old"}, {"%d old": ("%#@count@", {"one": "%d old", "other": "%d olds"})})
        for resource, key, env, service in (
                (STRINGS, "Old key", {}, '"Edited"'),
                (STRINGS, "Old key", {"FAKE_TX_EDIT_LOSES": "1"}, "absent"),
                (DICT, "%d old", {}, "Edited"),
                (DICT, "%d old", {"FAKE_TX_EDIT_LOSES": "1"}, "absent")):
            with self.subTest(resource=resource, env=env):
                self.serve_lists("en", {"Old key": "Old"}, {"%d old": ("%#@count@", {"one": "%d old", "other": "%d olds"})})
                res = self.run_sync("push", FAKE_TX_EDIT="%s/%s" % (resource, key), **env)
                self.assertEqual(res.returncode, 2, res.stdout + res.stderr)
                first, differ = res.stderr.splitlines()
                self.assertIn("differs from the upload set in 1 keys", first)
                self.assertTrue(differ.startswith("DIFFER resource=%s key=%s " % (resource, json.dumps(key))), differ)
                self.assertIn(service, differ.split(" service=")[1])

    def test_a_text_the_service_lost_after_the_upload_is_named(self):  # AC-01, AC-06b
        res = self.run_sync("push", FAKE_TX_EDIT=STRINGS + "/Kept text", FAKE_TX_EDIT_LOSES="1")
        self.assertEqual(res.returncode, 2, res.stdout + res.stderr)
        self.assertEqual(res.stderr.splitlines()[1:],
                         ['DIFFER resource=app-localizable-strings key="Kept text" upload="Kept text" service=absent'])

    def test_shallow_clone_that_cut_the_record_off(self):
        self.record_pull()
        self.write("other.txt", "x\n")
        self.commit("later")
        clone = os.path.join(self.tmp, "clone")
        import subprocess
        subprocess.run(["git", "clone", "-q", "--depth", "1", "file://" + self.repo, clone], check=True,
                       capture_output=True)
        res = subprocess.run([sys.executable, os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))),
                                                           "translation_sync.py"), "push"],
                             cwd=clone, capture_output=True, text=True, env=self.env)
        self.assertEqual(res.returncode, 2)
        self.assertEqual(res.stderr, "error: shallow clone, the last translation pull's commit cannot be found; "
                                     "fetch the full history\n")


if __name__ == "__main__":
    unittest.main()
