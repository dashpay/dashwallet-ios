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
import fake_rest  # noqa: E402
import baseline_lists  # noqa: E402
import service_tx  # noqa: E402
import translation_sync  # noqa: E402

BACKUP = ("check the service's translations against the backup of TRANSLATION_SYNC.md §2 step 6 "
          "(~/dash-translation-backups/) before you run push again")
HOLD = ("until the service confirms every job of that upload finished, change the service's English source in no "
        "way: no push, from this commit or another, no restore and no edit in its editor (TRANSLATION_SYNC.md §5)")
BACKUP_HOLD = BACKUP + "; " + HOLD

ADDITIVE = """source push — project: dash-mobile-wallets
resource                      added  updated  same  kept
app-localizable-strings       0      0        3     1
app-localizable-strings-dict  1      0        0     1
KEPT resource=app-localizable-strings key="Unused thing"
KEPT resource=app-localizable-strings-dict key="%d words"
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
        return self.commit("translation pull")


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
        self.assertIn("app-localizable-strings       0      0        3     2", res.stdout)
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
                with self.subTest(recorded=record, fmt=fmt):
                    entry = self.serve_words_named("atms", fmt=fmt)
                    if record and self.read(RECORD) is None:
                        self.record_pull()
                    res = self.run_sync("push")
                    self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
                    self.assertIn("app-localizable-strings-dict  0      0        1     0", res.stdout)
                    self.assertEqual(self.service_dict()["%lld words"], entry)

    def test_a_push_sends_a_counted_phrase_whose_english_changed_under_the_services_variable(self):  # AC-12
        # The service keys a .stringsdict text by its key and its variable name: a rename would detach the translations.
        for fmt, sent_fmt in (("%#@atms@", "%#@atms@"), ("%1$#@atms@", "%1$#@atms@"), ("%2$#@atms@", "%#@atms@")):
            with self.subTest(fmt=fmt):
                self.serve_words_named("atms", other="%lld old words", fmt=fmt)
                res = self.run_sync("push")
                self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
                self.assertIn("app-localizable-strings-dict  0      1        0     0", res.stdout)
                entry = self.service_dict()["%lld words"]
                self.assertEqual(entry["NSStringLocalizedFormatKey"], sent_fmt)
                self.assertNotIn("count", entry)
                self.assertEqual(entry["atms"]["other"], "%lld words")
                self.assertEqual(entry["atms"]["one"], "%lld word")

    def test_only_a_whole_plural_takes_the_services_variable(self):  # a substitution's names are read by the pull
        body = {"NSStringFormatSpecTypeKey": "NSStringPluralRuleType", "NSStringFormatValueTypeKey": "lld",
                "one": "%lld word", "other": "%lld words"}
        whole = {"NSStringLocalizedFormatKey": "%#@count@", "count": body}
        substitution = {"NSStringLocalizedFormatKey": "%1$#@n@ of %2$#@m@", "n": body, "m": body}
        service = {"NSStringLocalizedFormatKey": "%#@atms@", "atms": dict(body, other="%lld old words")}
        self.assertEqual(apple_lists.with_service_variable(substitution, service), substitution)
        self.assertEqual(apple_lists.with_service_variable(whole, substitution), whole)
        self.assertEqual(apple_lists.with_service_variable(whole, service),
                         {"NSStringLocalizedFormatKey": "%#@atms@", "atms": body})

    def test_only_the_variable_name_may_differ(self):  # AC-01
        def entry(fmt, other="%lld words", **more):
            return dict({"NSStringLocalizedFormatKey": fmt, "n": {"one": "%lld word", "other": other}}, **more)
        ours = entry("%#@n@")
        self.assertTrue(apple_lists.same_english_entry(ours, entry("%1$#@n@")))
        for service in (entry("New %#@n@"), entry("%#@n@%#@n@"), entry("%2$#@n@"), entry("%#@n@", m={}),
                        entry("%#@m@"), entry("%#@n@", other="x"), {}):
            self.assertFalse(apple_lists.same_english_entry(ours, service), service)

    def test_a_renumbered_substitution_is_sent_and_its_translation_taken(self):  # AC-02, AC-15
        def localization(fmt, name, one, other):
            return dict(unit(fmt), substitutions={name: {
                "argNum": 1, "formatSpecifier": "lld", "variations": {"plural": {"one": unit(one), "other": unit(other)}}}})
        for fmt, name, old_fmt, old in (("Got %1$#@count@", "count", "Got %#@count@", "count"),):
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

    def test_a_renamed_plural_variable_stops_before_the_upload(self):  # R163, FQ9: its translations would detach
        sub = {"argNum": 1, "formatSpecifier": "lld",
               "variations": {"plural": {"one": unit("%arg day"), "other": unit("%arg days")}}}
        body = {"NSStringFormatSpecTypeKey": "NSStringPluralRuleType", "NSStringFormatValueTypeKey": "lld",
                "one": "%1$lld day", "other": "%1$lld days"}
        for fmt, old_fmt in (("Got %1$#@days@", "Got %1$#@count@"), ("%1$#@days@", "%1$#@count@")):
            with self.subTest(fmt=fmt):
                catalog = self.catalog()
                catalog["strings"]["Got %lld"] = {"localizations": {"en": dict(unit(fmt), substitutions={"days": sub})}}
                self.install_catalog(catalog)
                self.commit("a renamed substitution")
                self.serve_dict({"Got %lld": {"NSStringLocalizedFormatKey": old_fmt, "count": body}})
                before = self.served(DICT)
                res = self.run_sync("push")
                self.assert_stopped(res, 'key "Got %lld": the upload drops the plural variable count the service holds '
                                         "for it, and the service keys a plural's translations by its key and "
                                         "variable: keep the name in the Catalog, or remove the key in the service's "
                                         "editor first (TRANSLATION_SYNC.md §7.3); nothing was sent")
                self.assertEqual([c for c in self.calls() if c["argv"][0] == "upload"], [])
                self.assertEqual(self.served(DICT), before)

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
            with self.subTest(recorded=record):
                if record:
                    self.record_pull()
                res = self.run_sync("push")
                self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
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
        self.serve_lists("en", {"Unused thing": "Unused thing", "%lld words": "%lld words", "Old key": "Old"},
                         {"%d words": ("%#@count@", {"one": "%d word", "other": "%d words"})})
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

    def test_a_push_keeps_and_lists_the_plain_copy_of_a_counted_phrase(self):  # AC-01, AC-12: removed by hand
        self.serve_lists("en", {"Sample title": "Sample title", "Kept text": "Kept text", "%lld words": "%lld words"},
                         {"%lld words": ("%#@count@", {"one": "%lld word", "other": "%lld words"})})
        self.record_pull()
        res = self.run_sync("push")
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertIn('KEPT resource=app-localizable-strings key="%lld words"\n', res.stdout)
        self.assertEqual(self.service_strings()["%lld words"], "%lld words")
        self.assertIn("%lld words", self.service_dict())

    def test_an_unused_entry_is_never_sent(self):  # AC-17
        catalog = self.catalog()
        catalog["strings"]["Unused thing"]["localizations"]["en"] = unit("Unused thing, as the Catalog has it")
        self.install_catalog(catalog)
        self.commit("an Unused entry")
        self.assertEqual(self.run_sync("push").returncode, 0)
        self.assertEqual(self.service_strings()["Unused thing"], "Unused thing")

    def test_a_changed_english_is_updated(self):
        catalog = self.catalog()
        catalog["strings"]["Kept text"]["localizations"]["en"] = unit("Kept wording")
        self.install_catalog(catalog)
        self.commit("the English changed")
        res = self.run_sync("push")
        self.assertIn("app-localizable-strings       0      1        2     1", res.stdout)
        self.assertEqual(self.service_strings()["Kept text"], "Kept wording")

    def test_second_push_is_all_same(self):
        self.assertEqual(self.run_sync("push").returncode, 0)
        res = self.run_sync("push")
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertIn("app-localizable-strings       0      0        3     1", res.stdout)
        self.assertIn("app-localizable-strings-dict  0      0        1     1", res.stdout)
        self.assertIn("0 differ", res.stdout)


class CatalogAtHeadTests(PushCase):  # AC-01, AC-12
    def test_a_push_whose_catalog_is_not_the_one_at_head_sends_nothing(self):
        for recorded in (False, True):
            with self.subTest(recorded=recorded):
                if recorded:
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


class NoRemovalTests(PushCase):  # AC-01, AC-12, ADR-0078: a push never removes a key; a person does, by hand
    def test_after_a_recorded_pull_the_push_keeps_and_lists_what_the_catalog_lacks(self):
        self.record_pull()
        res = self.run_sync("push")
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertEqual(res.stdout, ADDITIVE)
        self.assertIn("Unused thing", self.service_strings())
        self.assertIn("%d words", self.service_dict())

    def test_no_push_reads_the_remote(self):
        self.record_pull()
        git(self.repo, "remote", "add", "origin", os.path.join(self.tmp, "missing.git"))
        res = self.run_sync("push")
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertEqual(res.stdout, ADDITIVE)

    def test_a_kept_key_is_listed_escaped(self):
        self.serve_lists("en", {"Sample title": "Sample title", "Kept text": "Kept text", "Old \"x\"\nline": "Old"},
                         {"%lld words": ("%#@count@", {"one": "%lld word", "other": "%lld words"})})
        res = self.run_sync("push")
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertIn('KEPT resource=app-localizable-strings key="Old \\"x\\"\\nline"\n', res.stdout)


class ConcurrentPushTests(PushCase):  # R155, FQ1, ADR-0078: a key another push added meanwhile is not removed
    def test_a_source_changed_after_the_first_read_stops_before_the_upload(self):
        res = self.run_sync("push", FAKE_TX_ADD_AFTER_SOURCE="Added meanwhile")
        self.assert_stopped(res, "the service's English source changed while this push prepared its upload (another "
                                 "push?); nothing was sent; run push again")
        self.assertEqual([c for c in self.calls() if c["argv"][0] == "upload"], [])
        self.assertIn("Added meanwhile", self.service_strings())
        again = self.run_sync("push")  # the next run keeps it
        self.assertEqual(again.returncode, 0, again.stdout + again.stderr)
        self.assertIn('KEPT resource=app-localizable-strings key="Added meanwhile"\n', again.stdout)
        self.assertIn("Added meanwhile", self.service_strings())

    def test_the_source_is_read_again_right_before_the_upload(self):
        self.run_sync("push")
        kinds = [c["argv"][0] + ("-source" if "--source" in c["argv"] else "") for c in self.calls()]
        self.assertEqual(kinds[:kinds.index("upload") + 1], ["pull-source", "pull-source", "upload"])


class CredentialTests(PushCase):  # R157-R159, FQ3-FQ5: one service, the token only in its header
    UNUSABLE = ("error: the token or rest_hostname for https://www.transifex.com or https://app.transifex.com in "
                "~/.transifexrc (or TX_TOKEN) cannot be used: the token must be one word of printable ASCII and rest_hostname an https address; "
                "nothing changed\n")

    def test_a_host_override_stops_before_the_service_is_asked(self):
        for command in ("push", "pull"):
            with self.subTest(command=command):
                earlier = len(self.calls())
                res = self.run_sync(command, TX_HOSTNAME="https://rest.example.org")
                self.assertEqual(res.returncode, 2, res.stdout + res.stderr)
                self.assertEqual(res.stderr, "error: TX_HOSTNAME is set; this routine reaches the service named in "
                                             "~/.transifexrc only: unset it; nothing changed\n")
                self.assertEqual(self.calls()[earlier:], [])

    def test_an_unusable_token_stops_before_the_service_is_asked_and_is_not_shown(self):
        for token in ("secret token", "secret\x01token", "secr\u00e9t"):
            with self.subTest(token=token):
                earlier = len(self.calls())
                res = self.run_sync("push", TX_TOKEN=token)
                self.assertEqual((res.returncode, res.stderr), (2, self.UNUSABLE))
                self.assertEqual(self.calls()[earlier:], [])

    def test_a_rest_host_other_than_https_stops_before_the_service_is_asked(self):
        for host in ("http://rest.example.org", "ftp://rest.example.org", "https://user:pw@rest.example.org",
                     "https://rest.example.org/path", "https://rest.example.org:99999"):
            with self.subTest(host=host):
                self.write_transifexrc("[https://www.transifex.com]\nrest_hostname = %s\ntoken = %s\n"
                                       % (host, fake_rest.TOKEN))
                earlier = len(self.calls())
                res = self.run_sync("push")
                self.assertEqual((res.returncode, res.stderr), (2, self.UNUSABLE))
                self.assertEqual(self.calls()[earlier:], [])


class EnglishOnlyTests(PushCase):
    def test_only_the_two_english_files_reach_the_service(self):  # AC-07, AC-12
        for recorded in (False, True):
            with self.subTest(recorded=recorded):
                if recorded:
                    self.record_pull()
                earlier = len(self.calls())
                res = self.run_sync("push")
                self.assertEqual(res.returncode, 0, res.stderr)
                uploads = [c for c in self.calls()[earlier:] if c["argv"][0] == "upload"]
                self.assertEqual([c["argv"][1] for c in uploads], [STRINGS, DICT])
                for call, resource in zip(uploads, (STRINGS, DICT)):  # the source of each resource, nothing else
                    self.assertEqual(call["fields"]["resource"], "o:dash:p:dash-mobile-wallets:r:" + resource)
                    self.assertEqual(call["content"].encode("utf-8"), self.served(resource))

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
            self.take_env()
            with mock.patch.object(service_tx, "write_upload", write_with_a_translation), \
                    mock.patch("sys.stderr", err), mock.patch("sys.stdout", io.StringIO()):
                code = translation_sync.main(["push"])
        finally:
            os.chdir(cwd)
            os.environ.clear()
            os.environ.update(env)
        self.assertEqual(code, 2)
        self.assertEqual(err.getvalue(), "error: the upload set carries locale de; nothing was sent\n")
        self.assertEqual([c for c in self.calls() if c["argv"][0] == "upload"], [])


EN_DICT = "en.lproj/Localizable.stringsdict"


class PushStopsTests(PushCase):
    def test_no_token_for_the_host(self):  # AC-06
        res = self.run_sync("push", FAKE_TX_PROMPT="1")
        self.assert_stopped(res, "tx has no token for https://www.transifex.com or https://app.transifex.com in "
                                 "~/.transifexrc; nothing changed")

    def test_no_token_for_the_upload_sends_nothing(self):  # AC-06: the uploader reads the token tx reads
        before = (self.served(STRINGS), self.served(DICT))
        for rc in ("", "[https://www.transifex.com]\nrest_hostname = %s\n" % self.rest.url, "not an ini [\n"):
            with self.subTest(rc=rc):
                self.write_transifexrc(rc)
                earlier = len(self.calls())
                res = self.run_sync("push")
                self.assert_stopped(res, "tx has no token for https://www.transifex.com or https://app.transifex.com in ~/.transifexrc; "
                                         "nothing changed")
                self.assertEqual([c for c in self.calls()[earlier:] if c["argv"][0] == "upload"], [])
        self.assertEqual((self.served(STRINGS), self.served(DICT)), before)

    def test_a_credential_file_replaced_during_the_push_sends_nothing(self):  # the upload asks the service read
        before = (self.served(STRINGS), self.served(DICT))
        res = self.run_sync("push", FAKE_TX_WRITE_RC_AT="2", FAKE_TX_WRITE_RC="[https://app.transifex.com]\nrest_hostname = https://other.invalid\ntoken = other\n")
        self.assert_stopped(res, "~/.transifexrc changed during the run; run again")
        self.assertEqual([c for c in self.calls() if c["argv"][0] == "upload"], [])
        self.assertEqual((self.served(STRINGS), self.served(DICT)), before)

    def test_a_credential_file_replaced_during_the_read_back_says_the_upload_reached(self):
        res = self.run_sync("push", FAKE_TX_WRITE_RC_AT="after-push",
                            FAKE_TX_WRITE_RC="[https://app.transifex.com]\nrest_hostname = https://other.invalid\ntoken = o\n")
        self.assertEqual(res.returncode, 2, res.stdout + res.stderr)
        self.assertIn("error: the upload reached the service, but its English source could not be read back; ",
                      res.stderr)
        self.assertNotIn("run again", res.stderr)

    def test_tx_token_is_used_as_tx_uses_it(self):  # AC-06
        self.write_transifexrc("[https://www.transifex.com]\nrest_hostname = %s\ntoken = wrong\n" % self.rest.url)
        res = self.run_sync("push", TX_TOKEN=fake_rest.TOKEN)
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)

    def test_a_token_the_service_refuses_changes_nothing(self):  # AC-06
        self.write_transifexrc("[https://www.transifex.com]\nrest_hostname = %s\ntoken = wrong\n" % self.rest.url)
        before = self.served(STRINGS)
        self.assert_stopped(self.run_sync("push"), "the service refused access; nothing changed")
        self.assertEqual(self.served(STRINGS), before)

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
        self.assertEqual(res.stderr, 'error: ListsError: key "Kept text": a text holds half of a surrogate pair; nothing was sent\n')
        self.assertEqual([c for c in self.calls() if c["argv"][0] == "upload"], [])

    def test_a_catalog_key_or_text_the_lists_cannot_carry_sends_nothing(self):
        with open(self.path(CATALOG), "rb") as f:
            good = f.read()
        cases = ((b'"Kept text" : {', b'"Kept \\ud83d" : {',
                  'error: ListsError: key "Kept \\ud83d": the key holds half of a surrogate pair; nothing was sent\n'),
                 (b'"value" : "Kept text"', b'"value" : "Kept \\u0000"',
                  'error: ListsError: key "Kept text": a text holds a NUL character; nothing was sent\n'),
                 (b'"Kept text" : {', b'"Kept \\u0000" : {',
                  'error: ListsError: key "Kept \\0": the key holds a NUL character; nothing was sent\n'),
                 (b'"value" : "Kept text"', b'"value" : "Kept \\u0001"',
                  'error: ListsError: key "Kept text": a text holds a control character; nothing was sent\n'),
                 (b'"Kept text" : {', b'"Kept \\u001f" : {',
                  'error: ListsError: key "Kept \\u001f": the key holds a control character; nothing was sent\n'))
        for old, new, message in cases:
            with self.subTest(new=new):
                self.assertEqual(good.count(old), 1)
                with open(self.path(CATALOG), "wb") as f:
                    f.write(good.replace(old, new))
                self.commit(message)
                res = self.run_sync("push")
                self.assertEqual((res.returncode, res.stderr), (2, message))
                self.assertEqual([c for c in self.calls() if c["argv"][0] == "upload"], [])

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
                self.assertEqual((res.returncode, res.stderr), (2, "error: ListsError: %s; nothing was sent\n" % why))
                self.assertEqual([c for c in self.calls() if c["argv"][0] == "upload"], [])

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
                code, err = self.push_patched("download_source", lambda c: len(c) <= 2, served)
                self.assertEqual((code, err), (2, "error: could not read the service's English source (%s); nothing "
                                                  "was sent\n" % why))
                self.assertEqual([c for c in self.calls() if c["argv"][0] == "upload"], [])

    def test_a_source_with_a_direction_override_or_a_repeated_key_sends_nothing(self):
        direction = "a direction control (U+202A to U+202E, U+2066 to U+2069)"
        dup = (b'<?xml version="1.0" encoding="UTF-8"?>\n<plist version="1.0"><dict>'
               b'<key>%d extra</key><dict><key>a</key><string>x</string>%s</dict>%s</dict></plist>')
        cases = ((STRINGS, '"Extra" = "Received ‮12";\n'.encode("utf-8"),
                  'en.lproj/Localizable.strings: key "Extra" holds %s' % direction),
                 (DICT, plistlib.dumps({"%d extra": {"n": "x⁦"}}, fmt=plistlib.FMT_BINARY),
                  'en.lproj/Localizable.stringsdict: key "%%d extra" holds %s' % direction),
                 (STRINGS, b'"Extra" = "";\n"Extra" = "e";\n', 'en.lproj/Localizable.strings: duplicate key "Extra"'),
                 (STRINGS, b'"Extra" = "e";\n"Extra" = "f";\n', 'en.lproj/Localizable.strings: duplicate key "Extra"'),
                 (DICT, dup.replace(b"%s", b"<key>a</key><string>y</string>", 1).replace(b"%s", b"", 1),
                  'en.lproj/Localizable.stringsdict: duplicate key "a"'),
                 (DICT, dup.replace(b"%s", b"", 1).replace(b"%s", b"<key>%d extra</key><string>y</string>", 1),
                  'en.lproj/Localizable.stringsdict: duplicate key "%d extra"'))
        for resource, data, why in cases:
            with self.subTest(why=why):
                def served(real, *args):
                    got = real(*args)
                    got[resource] = data
                    return got
                code, err = self.push_patched("download_source", lambda c: len(c) <= 2, served)
                self.assertEqual((code, err), (2, "error: could not read the service's English source (%s); nothing "
                                                  "was sent\n" % why))
                self.assertEqual([c for c in self.calls() if c["argv"][0] == "upload"], [])

    def test_a_catalog_english_with_a_direction_override_sends_nothing(self):
        with open(self.path(CATALOG), "rb") as f:
            good = f.read()
        for ch in ("‮", "⁦"):
            with self.subTest("U+%04X" % ord(ch)):
                earlier = len(self.calls())
                with open(self.path(CATALOG), "wb") as f:
                    f.write(good.replace(b'"value" : "Kept text"', b'"value" : "Kept \\u%04x"' % ord(ch)))
                self.commit("an override")
                res = self.run_sync("push")
                self.assertEqual((res.returncode, res.stderr),
                                 (2, 'error: the English of key "Kept text" holds U+%04X, a direction control (U+202A '
                                     'to U+202E, U+2066 to U+2069); nothing was sent\n' % ord(ch)))
                self.assertEqual([c["argv"][0] for c in self.calls()[earlier:] if c["argv"][0] in ("pull", "push")], [])

    def test_a_catalog_key_with_a_direction_override_sends_nothing(self):  # its English is plain
        good = self.catalog()
        for ch in ("\u202e", "\u2066"):
            with self.subTest("U+%04X" % ord(ch)):
                earlier = len(self.calls())
                catalog = json.loads(json.dumps(good))
                catalog["strings"]["Pay " + ch + "to"] = {"localizations": {"en": unit("Pay to")}}
                self.install_catalog(catalog)
                self.commit("an override in a key")
                res = self.run_sync("push")
                self.assertEqual((res.returncode, res.stderr),
                                 (2, 'error: key "Pay \\u%04xto" holds U+%04X, a direction control (U+202A to U+202E, '
                                     'U+2066 to U+2069); nothing was sent\n' % (ord(ch), ord(ch))))
                self.assertEqual([c["argv"][0] for c in self.calls()[earlier:] if c["argv"][0] in ("pull", "push")], [])

    def test_a_catalog_english_with_a_direction_mark_is_sent(self):  # LRM, RLM and ALM are no override
        with open(self.path(CATALOG), "rb") as f:
            data = f.read()
        with open(self.path(CATALOG), "wb") as f:
            f.write(data.replace(b'"value" : "Kept text"', b'"value" : "Kept \\u200e\\u200f\\u061c"'))
        self.commit("direction marks")
        res = self.run_sync("push")
        self.assertEqual(res.returncode, 0, res.stderr)

    def test_a_source_with_a_direction_mark_is_sent(self):  # LRM, RLM and ALM are no override
        def served(real, *args):
            got = real(*args)
            got[STRINGS] = (baseline_lists.decode(got[STRINGS], "x") + '"Extra" = "‎‏؜e";\n').encode("utf-8")
            return got
        code, err = self.push_patched("download_source", lambda c: len(c) <= 2, served)
        self.assertEqual((code, err), (0, ""))

    def test_a_source_strings_with_a_nul_character_sends_nothing(self):
        def nul(real, *args):
            got = real(*args)
            got[STRINGS] = b'"Extra" = "e\\U0000x";\n'
            return got
        code, err = self.push_patched("download_source", lambda c: len(c) <= 2, nul)
        self.assertEqual((code, err), (2, "error: could not read the service's English source (en.lproj/"
                                          "Localizable.strings: key \"Extra\" holds a NUL character); nothing was "
                                          "sent\n"))
        self.assertEqual([c for c in self.calls() if c["argv"][0] == "upload"], [])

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
                code, err = self.push_patched("download_source", lambda c: len(c) <= 2, served)
                self.assertEqual((code, err), (2, "error: could not read the service's English source (%s); nothing "
                                                  "was sent\n" % why))
                self.assertEqual([c for c in self.calls() if c["argv"][0] == "upload"], [])

    def test_a_source_strings_that_cannot_be_parsed_names_its_list(self):
        def broken(real, *args):
            got = real(*args)
            got[STRINGS] = b'"Extra" = "e\\ud83d";\n'
            return got
        code, err = self.push_patched("download_source", lambda c: len(c) <= 2, broken)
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
        self.assertEqual([c for c in self.calls() if c["argv"][0] == "upload"], [])

    def test_a_failed_second_upload_may_or_may_not_have_reached_the_service(self):  # AC-06b
        res = self.run_sync("push", FAKE_TX_FAIL_PUSH=DICT)
        self.assert_stopped(res, "the upload failed, so app-localizable-strings-dict may or may not have reached the service; "
                                 "reached the service: app-localizable-strings; " + BACKUP_HOLD)
        self.assertNotIn("secret", res.stderr)
        again = self.run_sync("push")
        self.assertEqual(again.returncode, 0, again.stdout + again.stderr)
        self.assertIn("%lld words", self.service_dict())

    def test_a_failed_first_upload_may_or_may_not_have_reached_the_service(self):  # AC-06b
        res = self.run_sync("push", FAKE_TX_FAIL_PUSH=STRINGS)
        self.assert_stopped(res, "the upload failed, so app-localizable-strings may or may not have reached the service; "
                                 "reached the service: none; did not reach it: app-localizable-strings-dict; "
                                 + BACKUP_HOLD)
        self.assertNotIn("secret", res.stderr)

    def test_every_upload_keeps_translations_and_edited_texts(self):  # AC-01, AC-12
        res = self.run_sync("push")
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        uploads = [c for c in self.calls() if c["argv"][0] == "upload"]
        self.assertEqual(len(uploads), 2)
        for call in uploads:
            self.assertEqual((call["fields"]["keep_translations"], call["fields"]["replace_edited_strings"]),
                             ("true", "false"))

    def test_a_submission_sent_again_is_the_whole_file(self):  # R148, FP1: transifex/cli#266
        for status in ("429", "502", "503", "504"):
            for resource in (STRINGS, DICT):
                with self.subTest(status=status, resource=resource):
                    self.rest.retried.clear()
                    earlier = len(self.calls())
                    res = self.run_sync("push", FAKE_REST_RETRY="%s:%s:2" % (resource, status))
                    # applied after a 5xx: the earlier job may still apply, so uncertain (R166)
                    self.assertEqual(res.returncode, 0 if status == "429" else 2, res.stdout + res.stderr)
                    sent = [c["content"] for c in self.calls()[earlier:] if c["argv"] == ["upload", resource]]
                    self.assertEqual(len(sent), 3)
                    self.assertEqual(set(sent), {self.served(resource).decode("utf-8")})
                    self.assertTrue(sent[0])

    def test_a_submission_the_service_keeps_refusing_as_busy_is_not_taken(self):  # R148, FP8
        res = self.run_sync("push", FAKE_REST_RETRY="%s:429:99" % STRINGS)
        self.assert_stopped(res, "the service did not take the file of app-localizable-strings; nothing changed")
        res = self.run_sync("push", FAKE_REST_RETRY="%s:429:99" % DICT)
        self.assert_stopped(res, "the service did not take the file of app-localizable-strings-dict; reached the "
                                 "service: app-localizable-strings; did not reach it: app-localizable-strings-dict; "
                                 + BACKUP)

    def test_a_submission_the_service_keeps_failing_may_have_reached_it(self):  # R148, FP8: a 5xx may come after
        res = self.run_sync("push", FAKE_REST_RETRY="%s:503:99" % STRINGS)
        self.assert_stopped(res, "the upload failed, so app-localizable-strings may or may not have reached the "
                                 "service; reached the service: none; did not reach it: app-localizable-strings-dict; "
                                 + BACKUP_HOLD)

    def test_a_refusal_after_the_service_took_the_file_is_uncertain(self):  # R148, FP8
        for status in ("401", "403", "404", "500"):
            with self.subTest(status=status):
                res = self.run_sync("push", FAKE_REST_POLL="%s:%s" % (STRINGS, status))
                self.assert_stopped(res, "the upload's status could not be read, so app-localizable-strings may or "
                                         "may not have reached the service; reached the service: none; did not reach "
                                         "it: app-localizable-strings-dict; " + BACKUP_HOLD)
                res = self.run_sync("push", FAKE_REST_POLL="%s:%s" % (DICT, status))
                self.assert_stopped(res, "the upload's status could not be read, so app-localizable-strings-dict may "
                                         "or may not have reached the service; reached the service: "
                                         "app-localizable-strings; " + BACKUP_HOLD)
                self.assertNotIn("secret", res.stderr)

    def test_a_refusal_after_a_busy_attempt_is_uncertain(self):  # R162, FQ8: the earlier attempt may have queued a job
        earlier = "an earlier attempt of the upload may have reached the service"
        for then in ("400", "403", "429"):
            with self.subTest(then=then):
                self.rest.retried.clear()
                res = self.run_sync("push", FAKE_REST_RETRY="%s:503:1" % STRINGS, FAKE_REST_THEN=then)
                self.assert_stopped(res, "%s, so app-localizable-strings may or may not have reached the service; "
                                         "reached the service: none; did not reach it: app-localizable-strings-dict; "
                                         "%s" % (earlier, BACKUP_HOLD))
                self.rest.retried.clear()
                res = self.run_sync("push", FAKE_REST_RETRY="%s:503:1" % DICT, FAKE_REST_THEN=then)
                self.assert_stopped(res, "%s, so app-localizable-strings-dict may or may not have reached the service; "
                                         "reached the service: app-localizable-strings; %s" % (earlier, BACKUP_HOLD))
                self.assertNotIn("secret", res.stderr)
        self.rest.retried.clear()
        res = self.run_sync("push", FAKE_REST_RETRY="%s:502:1" % STRINGS, FAKE_REST_FAILED=STRINGS)
        self.assert_stopped(res, "%s, so app-localizable-strings may or may not have reached the service; reached the "
                                 "service: none; did not reach it: app-localizable-strings-dict; %s" % (earlier, BACKUP_HOLD))

    def test_an_applied_retry_after_a_busy_attempt_is_uncertain(self):  # R166: the earlier job may still apply
        earlier = "an earlier attempt of the upload may have reached the service"
        for status in ("502", "503", "504"):
            with self.subTest(status=status):
                self.rest.retried.clear()
                res = self.run_sync("push", FAKE_REST_RETRY="%s:%s:1" % (STRINGS, status))
                self.assert_stopped(res, "%s, so app-localizable-strings may or may not have reached the service; "
                                         "reached the service: none; did not reach it: app-localizable-strings-dict; "
                                         "%s" % (earlier, BACKUP_HOLD))
        self.rest.retried.clear()
        res = self.run_sync("push", FAKE_REST_RETRY="%s:429:1" % STRINGS)  # a 429 takes nothing: applied is applied
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)

    def test_a_negative_retry_after_is_no_wait(self):  # R177: the answer's delay cannot stop the push
        res = self.run_sync("push", FAKE_REST_RETRY="%s:429:1" % STRINGS, FAKE_REST_RETRY_AFTER="-1")
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)

    def test_a_refusal_after_a_busy_429_is_still_not_taken(self):  # R162: a 429 takes nothing
        res = self.run_sync("push", FAKE_REST_RETRY="%s:429:1" % STRINGS, FAKE_REST_THEN="400")
        self.assert_stopped(res, "the service did not take the file of app-localizable-strings; nothing changed")

    def test_a_redirect_is_not_followed(self):  # R158, FQ4: the token stays with the configured host
        res = self.run_sync("push", FAKE_REST_REDIRECT="1")
        self.assertEqual(res.returncode, 2, res.stdout + res.stderr)
        self.assertIn("may or may not have reached the service", res.stderr)
        self.assertEqual([c["path"] for c in self.calls() if c.get("path", "").startswith("/re")],
                         ["/resource_strings_async_uploads"])

    def test_a_file_the_service_did_not_take_is_named(self):  # R148, FP8
        before = self.served(STRINGS)
        self.assert_stopped(self.run_sync("push", FAKE_REST_FAILED=STRINGS),
                            "the service did not take the file of app-localizable-strings; nothing changed")
        self.assertEqual(self.served(STRINGS), before)
        self.assert_stopped(self.run_sync("push", FAKE_REST_FAILED=DICT), (
            "the service did not take the file of app-localizable-strings-dict; reached the service: "
            "app-localizable-strings; did not reach it: app-localizable-strings-dict; " + BACKUP))

    def test_an_upload_still_processing_is_checked_again(self):  # R148
        res = self.run_sync("push", FAKE_REST_PENDING="1")
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertEqual([c["argv"] for c in self.calls() if c["argv"][0] == "status"],
                         [["status", STRINGS]] * 2 + [["status", DICT]] * 2)

    def read_back_writing_nothing_of(self, resource):
        res = self.run_sync("push", FAKE_TX_DROP_AFTER_PUSH=resource + "/en")
        self.assert_stopped(res, "the upload reached the service, but its English source could not be read "
                                 "back; " + BACKUP)
        self.assertNotIn("RESULT: DONE", res.stdout)
        res = self.run_sync("push")  # a fresh read-back that matches
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertIn("RESULT: DONE", res.stdout)

    def test_a_strings_read_back_that_writes_nothing_is_not_read_from_the_first_download(self):  # AC-06b
        self.read_back_writing_nothing_of(STRINGS)

    def test_a_stringsdict_read_back_that_writes_nothing_is_not_read_from_the_first_download(self):  # AC-06b
        self.read_back_writing_nothing_of(DICT)

    def emptied(self, resource):
        res = self.run_sync("push", FAKE_TX_EMPTY_PUSH=resource)
        self.assertEqual((res.returncode, res.stdout), (2, ""))
        first, *rest = res.stderr.splitlines()
        self.assertEqual(first, (
            "error: the upload reached the service, but the service now holds fewer than half of the upload "
            "set's keys in %s, which drops translations; "
            "check the service's translations against the backup of TRANSLATION_SYNC.md §2 step 6 "
            "(~/dash-translation-backups/) before you run push again" % resource))
        self.assertTrue(rest and all(line.startswith("DIFFER resource=%s " % resource) for line in rest), rest)

    def test_an_emptied_strings_resource_names_the_backup(self):  # AC-06b: transifex/cli#266
        self.emptied(STRINGS)

    def test_an_emptied_stringsdict_resource_names_the_backup(self):  # AC-06b: transifex/cli#266
        self.emptied(DICT)

    EMPTIED_BEFORE = ("the service's English source holds fewer than half of the upload set's keys in %s: an earlier "
                      "upload may have sent an empty file (transifex/cli#266), which drops translations; restore the "
                      "source and its translations in the service from the backup of TRANSLATION_SYNC.md §2 step 6 "
                      "taken before that upload (~/dash-translation-backups/) before you run push again; if the "
                      "service holds the keys of that backup, the source grew to more than twice the service's keys, "
                      "which this check stops too (TRANSLATION_SYNC.md §5); nothing was sent")

    def rerun_stops_before_the_upload(self, resource):
        served = (self.served(STRINGS), self.served(DICT))
        earlier = len(self.calls())
        self.assert_stopped(self.run_sync("push"), self.EMPTIED_BEFORE % resource)
        self.assertEqual([c for c in self.calls()[earlier:] if c["argv"][0] == "upload"], [])
        self.assertEqual((self.served(STRINGS), self.served(DICT)), served)

    def test_an_emptied_upload_and_a_failed_second_upload_name_the_backup(self):  # AC-06b: R139
        res = self.run_sync("push", FAKE_TX_EMPTY_PUSH=STRINGS, FAKE_TX_FAIL_PUSH=DICT)
        self.assert_stopped(res, "the upload failed, so app-localizable-strings-dict may or may not have reached the service; "
                                 "reached the service: app-localizable-strings; " + BACKUP_HOLD)
        self.rerun_stops_before_the_upload(STRINGS)

    def test_an_emptied_upload_and_a_failed_read_back_name_the_backup(self):  # AC-06b: R139
        res = self.run_sync("push", FAKE_TX_EMPTY_PUSH=DICT, FAKE_TX_FAIL_SOURCE_AFTER_PUSH="1")
        self.assert_stopped(res, "the upload reached the service, but its English source could not be read back; "
                            + BACKUP)
        self.rerun_stops_before_the_upload(DICT)

    def serve_empty(self, resource):
        name, data = ("Localizable.strings", b"") if resource == STRINGS else ("Localizable.stringsdict", plistlib.dumps({}))
        with open(os.path.join(self.serve, resource, "en.lproj", name), "wb") as f:
            f.write(data)

    def test_a_push_on_an_emptied_service_stops_before_the_upload(self):  # AC-06b: R139
        for recorded in (False, True):
            for resource in (STRINGS, DICT):
                with self.subTest(recorded=recorded, resource=resource):
                    if recorded and self.read(RECORD) is None:
                        self.record_pull()
                    self.serve_lists("en", {"Sample title": "Sample title", "Kept text": "Kept text"},
                                     {"%lld words": ("%#@count@", {"one": "%lld word", "other": "%lld words"})})
                    self.serve_empty(resource)
                    self.rerun_stops_before_the_upload(resource)

    def test_a_service_emptied_in_both_resources_with_a_pull_record_stops_before_the_upload(self):  # AC-06b: R144
        self.record_pull()
        self.serve_lists("en", {"Sample title": "Sample title", "Kept text": "Kept text"},
                         {"%lld words": ("%#@count@", {"one": "%lld word", "other": "%lld words"})})
        self.serve_empty(STRINGS)
        self.serve_empty(DICT)
        self.rerun_stops_before_the_upload(STRINGS + ", " + DICT)

    def test_a_source_that_grew_to_more_than_twice_names_both_causes(self):  # AC-01, AC-12: R144
        catalog = self.catalog()
        for i in range(10):
            catalog["strings"]["New %d" % i] = {"localizations": {"en": unit("New %d" % i)}}
        self.install_catalog(catalog)
        self.commit("grow")
        self.rerun_stops_before_the_upload(STRINGS)

    def test_the_first_push_to_a_service_without_any_source_goes_through(self):  # R139, R144: never pushed
        self.serve_lists("en", {}, {})
        res = self.run_sync("push")
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertIn("app-localizable-strings       3      0        0     0", res.stdout)
        self.assertIn("app-localizable-strings-dict  1      0        0     0", res.stdout)
        self.assertIn("RESULT: DONE", res.stdout)

    def test_a_second_upload_whose_connection_breaks_names_the_backup(self):  # AC-06b: R139, R148
        def fail(real, *args):
            raise OSError(54, "Connection reset by peer")
        posting_dict = lambda calls: calls[-1][0] == "POST" and len([c for c in calls if c[0] == "POST"]) == 2
        self.assertEqual(self.push_patched("_request", posting_dict, fail), (2, (
            "error: the upload failed, so app-localizable-strings-dict may or may not have reached the service; "
            "reached the service: app-localizable-strings; " + BACKUP_HOLD + "\n")))

    def test_a_service_that_lost_a_few_keys_is_only_a_difference(self):  # the threshold: fewer than half
        res = self.run_sync("push", FAKE_TX_EDIT=STRINGS + "/Kept text", FAKE_TX_EDIT_LOSES="1")
        self.assert_stopped_with_details(res, "the upload reached the service, but the service differs from the "
                                              "upload set in 1 keys; " + BACKUP)

    def assert_stopped_with_details(self, res, message):
        self.assertEqual((res.returncode, res.stdout), (2, ""))
        self.assertEqual(res.stderr.splitlines()[0], "error: " + message)

    def test_refused_on_the_second_resource_names_what_reached_the_service(self):  # AC-06, AC-06b
        res = self.run_sync("push", FAKE_TX_REFUSE="push:" + DICT)
        self.assert_stopped(res, "the service refused access to app-localizable-strings-dict; reached the service: "
                                 "app-localizable-strings; did not reach it: app-localizable-strings-dict; "
                                 + BACKUP)
        self.assertNotIn("secret", res.stderr)

    def push_timing_out_on(self, resource):
        err, cwd, env = io.StringIO(), os.getcwd(), dict(os.environ)
        try:
            os.chdir(self.repo)
            self.take_env()
            os.environ.update(FAKE_TX_SLEEP="30", FAKE_TX_SLEEP_ONLY="push:" + resource)
            with mock.patch.object(service_tx, "UPLOAD_TIMEOUT", 1), \
                    mock.patch("sys.stderr", err), mock.patch("sys.stdout", io.StringIO()):
                code = translation_sync.main(["push"])
        finally:
            os.chdir(cwd)
            os.environ.clear()
            os.environ.update(env)
        return code, err.getvalue()

    def test_a_timed_out_first_upload_may_or_may_not_have_reached_the_service(self):  # AC-06b
        self.assertEqual(self.push_timing_out_on(STRINGS), (2, (
            "error: the upload timed out, so app-localizable-strings may or may not have reached the service; reached "
            "the service: none; did not reach it: app-localizable-strings-dict; " + BACKUP_HOLD + "\n")))

    def test_a_timed_out_second_upload_may_or_may_not_have_reached_the_service(self):  # AC-06b
        self.assertEqual(self.push_timing_out_on(DICT), (2, (
            "error: the upload timed out, so app-localizable-strings-dict may or may not have reached the service; "
            "reached the service: app-localizable-strings; " + BACKUP_HOLD + "\n")))

    def push_patched(self, target, nth, act):
        """main(["push"]) with the `nth` call of service_tx.`target` replaced by act(real, *args)."""
        earlier = len(self.calls())
        real, calls, err, cwd, env = getattr(service_tx, target), [], io.StringIO(), os.getcwd(), dict(os.environ)

        def call(*args):
            calls.append(args)
            return act(real, *args) if nth(calls) else real(*args)
        try:
            os.chdir(self.repo)
            self.take_env()
            with mock.patch.object(service_tx, target, call), \
                    mock.patch("sys.stderr", err), mock.patch("sys.stdout", io.StringIO()):
                code = translation_sync.main(["push"])
        finally:
            os.chdir(cwd)
            os.environ.clear()
            os.environ.update(env)
        self.assert_uploaded(earlier, code, err.getvalue())
        return code, err.getvalue()

    def test_a_busy_first_resource_sends_nothing_and_holds(self):  # R181: another upload's job may yet apply
        res = self.run_sync("push", FAKE_REST_RETRY="%s:409:1" % STRINGS)
        self.assert_stopped(res, "the service is still processing another upload of app-localizable-strings and did "
                                 "not take this one; nothing was sent; " + HOLD)

    def test_a_busy_second_resource_names_what_reached_and_holds(self):  # R181
        res = self.run_sync("push", FAKE_REST_RETRY="%s:409:1" % DICT)
        self.assert_stopped(res, "the service is still processing another upload of app-localizable-strings-dict and "
                                 "did not take this one; reached the service: app-localizable-strings; did not reach "
                                 "it: app-localizable-strings-dict; " + BACKUP_HOLD)

    def test_an_error_before_the_upload_says_nothing_was_sent(self):  # R180: such a stop needs no hold
        def full_disk(real, *args):
            raise OSError(28, "No space left on device")
        code, err = self.push_patched("write_upload", lambda c: True, full_disk)
        self.assertEqual((code, err), (2, "error: OSError: [Errno 28] No space left on device; nothing was sent\n"))
        self.assertEqual([c for c in self.calls() if c["argv"][0] == "upload"], [])

    def test_a_ctrl_c_before_the_upload_says_nothing_was_sent(self):  # R180
        code, err = self.push_patched("write_upload", lambda c: True, self.interrupt)
        self.assertEqual((code, err), (2, "error: interrupted; nothing was sent\n"))
        self.assertEqual([c for c in self.calls() if c["argv"][0] == "upload"], [])

    ERRORS = ((ValueError("unexpected"), "ValueError: unexpected"), (KeyboardInterrupt(), "interrupted"))

    def test_an_error_while_the_upload_is_under_way_holds(self):  # R180: an unexpected stop before it settled
        for error, what in self.ERRORS:
            with self.subTest(what=what):
                code, err = self.push_patched("upload_source", lambda c: True, mock.Mock(side_effect=error))
                self.assertEqual((code, err), (2, "error: %s; the upload may or may not have reached the service; "
                                                  "%s\n" % (what, BACKUP_HOLD)))

    def test_an_error_once_both_uploads_applied_does_not_hold(self):  # R188: settled jobs leave nothing to wait for
        for target in ("differences", "push_counts", "push_report"):  # each runs only after the upload
            for error, what in self.ERRORS:
                with self.subTest(target=target, what=what):
                    earlier = len(self.calls())
                    err, cwd, env = io.StringIO(), os.getcwd(), dict(os.environ)
                    try:
                        os.chdir(self.repo)
                        self.take_env()
                        with mock.patch.object(translation_sync, target, mock.Mock(side_effect=error)), \
                                mock.patch("sys.stderr", err), mock.patch("sys.stdout", io.StringIO()):
                            code = translation_sync.main(["push"])
                    finally:
                        os.chdir(cwd)
                        os.environ.clear()
                        os.environ.update(env)
                    self.assert_uploaded(earlier, code, err.getvalue())
                    self.assertEqual(code, 2)
                    self.assertTrue(err.getvalue().startswith("error: the upload reached the service, but "),
                                    err.getvalue())
                    self.assertTrue(err.getvalue().endswith(BACKUP + "\n"), err.getvalue())
                    self.assertNotIn("until the service confirms", err.getvalue())

    def test_an_error_reading_the_upload_set_says_nothing_was_sent(self):  # R180: inside upload_source, before a submission
        def unreadable(real, *args):
            with mock.patch.object(service_tx, "_read", mock.Mock(side_effect=OSError("disk"))):
                return real(*args)
        code, err = self.push_patched("upload_source", lambda c: True, unreadable)
        self.assertEqual((code, err), (2, "error: OSError: disk; nothing was sent\n"))

    @staticmethod
    def interrupt(real, *args):
        raise KeyboardInterrupt()

    @staticmethod
    def broken_dict(real, *args):
        got = real(*args)
        got[DICT] = b"<plist><dict><key>a</key>"
        return got

    def uploading(self, resource):
        return lambda calls: calls[-1][2] == resource

    def test_an_interrupted_first_upload_may_or_may_not_have_reached_the_service(self):  # AC-06b
        self.assertEqual(self.push_patched("_upload_one", self.uploading(STRINGS), self.interrupt), (2, (
            "error: interrupted, so app-localizable-strings may or may not have reached the service; reached "
            "the service: none; did not reach it: app-localizable-strings-dict; " + BACKUP_HOLD + "\n")))

    def test_an_interrupted_second_upload_may_or_may_not_have_reached_the_service(self):  # AC-06b
        self.assertEqual(self.push_patched("_upload_one", self.uploading(DICT), self.interrupt), (2, (
            "error: interrupted, so app-localizable-strings-dict may or may not have reached the service; "
            "reached the service: app-localizable-strings; " + BACKUP_HOLD + "\n")))

    def test_an_interruption_between_the_uploads_names_what_reached_the_service(self):  # R168
        def read(real, path):
            if path.endswith(os.path.join("upload", "en.lproj", "Localizable.stringsdict")):  # the second turn
                raise KeyboardInterrupt()
            return real(path)
        self.assertEqual(self.push_patched("_read", lambda c: True, read), (2, (
            "error: interrupted; reached the service: app-localizable-strings; did not reach it: "
            "app-localizable-strings-dict; " + BACKUP + "\n")))

    def test_an_interrupted_read_back_says_the_upload_reached_the_service(self):  # AC-06b
        self.assertEqual(self.push_patched("download_source", lambda c: len(c) == 3, self.interrupt), (2, (
            "error: the upload reached the service, but the run was interrupted before the service was checked "
            "against the upload set; " + BACKUP + "\n")))

    def test_an_interrupted_comparison_says_the_upload_reached_the_service(self):  # AC-06b
        with mock.patch.object(translation_sync, "differences", lambda *a: self.interrupt(None)):
            code, err = self.push_patched("download_source", lambda c: False, None)
        self.assertEqual((code, err), (2, "error: the upload reached the service, but the run was interrupted before "
                                          "the service was checked against the upload set; " + BACKUP + "\n"))

    def test_a_read_back_that_fails_on_disk_says_the_upload_reached_the_service(self):  # AC-06b
        def fail(real, *args):
            raise OSError(5, "I/O error")
        self.assertEqual(self.push_patched("download_source", lambda c: len(c) == 3, fail), (2, (
            "error: the upload reached the service, but its English source could not be read back; "
            + BACKUP + "\n")))

    def test_a_malformed_read_back_says_the_upload_reached_the_service(self):  # AC-06b
        self.assertEqual(self.push_patched("download_source", lambda c: len(c) == 3, self.broken_dict), (2, (
            "error: the upload reached the service, but its English source could not be read back; "
            + BACKUP + "\n")))

    def test_a_malformed_source_before_the_upload_sends_nothing(self):  # AC-06b
        code, err = self.push_patched("download_source", lambda c: len(c) <= 2, self.broken_dict)
        self.assertEqual(code, 2)
        self.assertTrue(err.startswith("error: could not read the service's English source ("), err)
        self.assertTrue(err.endswith("); nothing was sent\n"), err)
        self.assertEqual([c for c in self.calls() if c["argv"][0] == "upload"], [])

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
                self.assertEqual(self.push_patched("download_source", lambda c: len(c) == 3, self.dict_root(root)),
                                 (2, "error: the upload reached the service, but its English source could not be "
                                     "read back; " + BACKUP + "\n"))

    NOT_TEXT = (b"<plist><dict><key>a</key><data>AAE=</data></dict></plist>",
                b"<plist><dict><key>a</key><date>2026-11-27T00:00:00Z</date></dict></plist>",
                b"<plist><dict><key>a</key><dict><key>b</key><data>AAE=</data></dict></dict></plist>",
                b"<plist><dict><key>a</key><array><string>b</string></array></dict></plist>")
    UNPARSABLE = b"<plist><dict><key>a</key><date>not a date</date></dict></plist>"

    def test_an_unparsable_value_before_the_upload_sends_nothing(self):
        code, err = self.push_patched("download_source", lambda c: len(c) <= 2, self.dict_root(self.UNPARSABLE))
        self.assertEqual(code, 2)
        self.assertTrue(err.startswith("error: could not read the service's English source ("), err)
        self.assertTrue(err.endswith("); nothing was sent\n"), err)

    def test_an_unparsable_value_in_the_read_back_says_the_upload_reached_the_service(self):
        self.assertEqual(self.push_patched("download_source", lambda c: len(c) == 3, self.dict_root(self.UNPARSABLE)),
                         (2, "error: the upload reached the service, but its English source could not be read back; "
                             + BACKUP + "\n"))

    def test_a_read_back_with_a_value_that_is_not_text_says_the_upload_reached_the_service(self):
        for root in self.NOT_TEXT:
            with self.subTest(root=root):
                self.assertEqual(self.push_patched("download_source", lambda c: len(c) == 3, self.dict_root(root)),
                                 (2, "error: the upload reached the service, but its English source could not be "
                                     "read back; " + BACKUP + "\n"))

    def test_a_source_with_a_value_that_is_not_text_before_the_upload_sends_nothing(self):
        for root in self.NOT_TEXT:
            with self.subTest(root=root):
                code, err = self.push_patched("download_source", lambda c: len(c) <= 2, self.dict_root(root))
                self.assertEqual((code, err), (2, "error: could not read the service's English source (%s: key "
                                                  "\"a\" holds a value that is not text); nothing was sent\n" % EN_DICT))
                self.assertEqual([c for c in self.calls() if c["argv"][0] == "upload"], [])

    DEEP = (b"<plist><dict><key>a</key>" + b"<dict><key>b</key>" * 2000 + b"<string>x</string>" + b"</dict>" * 2001
            + b"</plist>")

    def test_a_source_with_a_key_that_is_not_text_sends_nothing_and_its_read_back_says_it_reached(self):
        import plistlib
        data = plistlib.dumps({"\x01": "x"}, fmt=plistlib.FMT_BINARY).replace(b"\x51\x01", b"\x10\x01")
        code, err = self.push_patched("download_source", lambda c: len(c) <= 2, self.dict_root(data))
        self.assertEqual((code, err), (2, "error: could not read the service's English source (%s: a key is not "
                                          "text); nothing was sent\n" % EN_DICT))
        self.assertEqual(self.push_patched("download_source", lambda c: len(c) == 3, self.dict_root(data)),
                         (2, "error: the upload reached the service, but its English source could not be read back; "
                             + BACKUP + "\n"))

    def test_a_source_nested_too_deep_before_the_upload_sends_nothing(self):
        code, err = self.push_patched("download_source", lambda c: len(c) <= 2, self.dict_root(self.DEEP))
        self.assertEqual((code, err), (2, "error: could not read the service's English source (%s: key \"a\" nests "
                                          "dictionaries deeper than 8 levels); nothing was sent\n" % EN_DICT))
        self.assertEqual([c for c in self.calls() if c["argv"][0] == "upload"], [])

    def test_a_read_back_nested_too_deep_says_the_upload_reached_the_service(self):
        self.assertEqual(self.push_patched("download_source", lambda c: len(c) == 3, self.dict_root(self.DEEP)),
                         (2, "error: the upload reached the service, but its English source could not be read back; "
                             + BACKUP + "\n"))

    def test_a_source_without_a_dictionary_before_the_upload_sends_nothing(self):  # AC-06b
        for root in self.NOT_A_DICTIONARY:
            with self.subTest(root=root):
                code, err = self.push_patched("download_source", lambda c: len(c) <= 2, self.dict_root(root))
                self.assertEqual(code, 2)
                self.assertTrue(err.startswith("error: could not read the service's English source ("), err)
                self.assertTrue(err.endswith("); nothing was sent\n"), err)
                self.assertEqual([c for c in self.calls() if c["argv"][0] == "upload"], [])

    def test_refused_on_the_read_back_says_the_upload_reached_the_service(self):  # AC-06, AC-06b
        res = self.run_sync("push", FAKE_TX_REFUSE="after-push")
        self.assert_stopped(res, "the upload reached the service, but the service refused access when its "
                                 "English source was read back; " + BACKUP)
        self.assertNotIn("secret", res.stderr)

    def test_an_unreadable_read_back_says_the_upload_reached_the_service(self):  # AC-06b
        res = self.run_sync("push", FAKE_TX_EXTRA_KEY="Broken \u202e line")
        self.assert_stopped(res, "the upload reached the service, but its English source could not be read "
                                 "back; " + BACKUP)

    def test_a_read_back_that_fails_is_not_judged_on_the_source_read_before_the_upload(self):  # AC-06b
        self.assertEqual(self.run_sync("push").returncode, 0)  # from here on before and after are the same
        os.remove(self.log)
        res = self.run_sync("push", FAKE_TX_FAIL_SOURCE_AFTER_PUSH="1")
        self.assert_stopped(res, "the upload reached the service, but its English source could not be read back; "
                                 + BACKUP)

    def test_service_differs_after_the_upload(self):
        res = self.run_sync("push", FAKE_TX_EXTRA_KEY='Extra "quoted" \\ key')
        self.assertEqual(res.returncode, 2, res.stdout + res.stderr)
        self.assertEqual(res.stdout, "")
        self.assertEqual(res.stderr, 'error: the upload reached the service, but the service differs from the upload '
                                     'set in 1 keys; ' + BACKUP + '\n'
                                     'DIFFER resource=app-localizable-strings key="Extra \\"quoted\\" \\\\ key" '
                                     'upload=absent service="Extra \\"quoted\\" \\\\ key"\n')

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
                                        "upload set in 1 keys; " + BACKUP)
                self.assertTrue(differ.startswith('DIFFER resource=%s key="%s" %s' % (resource, key, line)), differ)
                upload, service = differ.split(" upload=")[1].split(" service=")
                self.assertNotEqual(upload, service)
                self.assertIn("Edited", service)

    def test_a_kept_text_is_compared_too(self):  # AC-01, AC-06b, additive mode
        kept = {"Old key": "Old", "Old keyboard": "Older", 'Say "hi" \\ there': "Hi"}  # one key begins another
        for resource, key, env, service in (
                (STRINGS, "Old key", {}, '"Edited"'),
                (STRINGS, "Old key", {"FAKE_TX_EDIT_LOSES": "1"}, "absent"),
                (STRINGS, 'Say "hi" \\ there', {}, '"Edited"'),
                (STRINGS, 'Say "hi" \\ there', {"FAKE_TX_EDIT_LOSES": "1"}, "absent"),
                (DICT, "%d old", {}, "Edited"),
                (DICT, "%d old", {"FAKE_TX_EDIT_LOSES": "1"}, "absent")):
            with self.subTest(resource=resource, key=key, env=env):
                self.serve_lists("en", kept, {"%d old": ("%#@count@", {"one": "%d old", "other": "%d olds"})})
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
