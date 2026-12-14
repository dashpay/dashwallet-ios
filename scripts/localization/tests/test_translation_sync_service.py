"""Tests for the translation service adapter: downloads over the `tx` client, the source upload over the REST API
(docs/features/translation-sync; AC-06, AC-06b, AC-07). Every test runs the fake `tx` in
fixtures/translation_sync/fake_tx/ on PATH and the fake REST API of fixtures/translation_sync/fake_rest.py, which
~/.transifexrc in a temporary HOME names; no test reaches the network.

Run from the repository root:

    python3 -m unittest discover -s scripts/localization/tests -p 'test_*.py'

API under test (scripts/localization/service_tx.py):

  Workspace()                     context manager: a fresh folder outside the repository with a
                                  .tx/config (no token) for the project's two resources, deleted on
                                  exit, also on an error. ws.root, ws.upload_dir.
  download_translations(ws)       {resource: {lang: bytes}} of every locale, only translated texts;
                                  a locale one resource lacks -> Incomplete(["<resource>/<lang>", ...]).
  download_source(ws)             {resource: bytes} of the English source; a missing one -> Incomplete.
  write_upload(ws, strings_text, stringsdict_bytes)
                                  puts the upload set into ws.upload_dir.
  upload_source(ws)               refuses with NonEnglishUpload(<locale>) before any upload when the
                                  upload folder holds anything but the two en.lproj files, and with NoToken
                                  without a token; uploads each resource's source, keeping translations, the
                                  whole file on every attempt; one reached and one not -> PushPartial(reached,
                                  missing, refused, uncertain, cause, rejected).
  ToolMissing("tx"), AccessRefused — the service refused; neither tx's output nor a service answer is carried.
"""
import json
import os
import plistlib
import shutil
import subprocess
import sys
import tempfile
import time
import unittest
import urllib.request
from unittest import mock

HERE = os.path.dirname(os.path.abspath(__file__))
LOCALIZATION_DIR = os.path.dirname(HERE)
REPO_ROOT = os.path.dirname(os.path.dirname(LOCALIZATION_DIR))
FAKE_TX_DIR = os.path.join(LOCALIZATION_DIR, "fixtures", "translation_sync", "fake_tx")
sys.path.insert(0, LOCALIZATION_DIR)
sys.path.insert(0, os.path.dirname(FAKE_TX_DIR))

import fake_rest  # noqa: E402
import service_tx  # noqa: E402

STRINGS = "app-localizable-strings"
DICT = "app-localizable-strings-dict"
PLIST = b'<?xml version="1.0" encoding="UTF-8"?>\n<plist version="1.0"><dict/></plist>\n'


class FakeService(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="service-tx-test-")
        self.serve = os.path.join(self.tmp, "serve")
        self.log = os.path.join(self.tmp, "calls.jsonl")
        for lang in ("en", "de", "uk"):
            self.serve_file(STRINGS, lang, "Localizable.strings", ('"A" = "%s";\n' % lang).encode("utf-16"))
            self.serve_file(DICT, lang, "Localizable.stringsdict", PLIST)
        self.env = dict(os.environ)
        for k in [k for k in os.environ if k.startswith(("FAKE_TX_", "FAKE_REST_")) or k == "TX_TOKEN"]:
            del os.environ[k]
        os.environ["PATH"] = FAKE_TX_DIR + os.pathsep + os.environ["PATH"]
        os.environ["FAKE_TX_LOG"] = self.log
        os.environ["FAKE_TX_SERVE"] = self.serve
        self.rest = fake_rest.FakeRest(os.environ)
        self.addCleanup(self.rest.stop)
        os.environ["HOME"] = os.path.join(self.tmp, "home")
        os.makedirs(os.environ["HOME"])
        with open(os.path.join(os.environ["HOME"], ".transifexrc"), "w", encoding="utf-8") as f:
            f.write("[https://www.transifex.com]\nrest_hostname = %s\ntoken = %s\n" % (self.rest.url, fake_rest.TOKEN))

    def tearDown(self):
        os.environ.clear()
        os.environ.update(self.env)
        shutil.rmtree(self.tmp)

    def serve_file(self, resource, lang, name, data):
        folder = os.path.join(self.serve, resource, lang + ".lproj")
        os.makedirs(folder, exist_ok=True)
        with open(os.path.join(folder, name), "wb") as f:
            f.write(data)

    def calls(self):
        if not os.path.exists(self.log):
            return []
        with open(self.log, encoding="utf-8") as f:
            return [json.loads(line) for line in f]


class WorkspaceTests(FakeService):
    def test_folder_outside_the_repository_with_a_tokenless_config(self):
        with service_tx.Workspace() as ws:
            root = ws.root
            self.assertFalse(os.path.realpath(root).startswith(os.path.realpath(REPO_ROOT)))
            configs = [os.path.join(d, ".tx", "config") for d in (ws.download_dir, ws.upload_dir)]
            for path in configs:
                with open(path, encoding="utf-8") as f:
                    text = f.read()
                self.assertIn("[o:dash:p:dash-mobile-wallets:r:app-localizable-strings]", text)
                self.assertIn("[o:dash:p:dash-mobile-wallets:r:app-localizable-strings-dict]", text)
                self.assertIn("host = %s\n" % service_tx.HOST, text)
                self.assertNotIn("token", text.lower())
                self.assertNotIn("password", text.lower())
        self.assertFalse(os.path.exists(root))

    def test_the_configuration_is_exactly_this(self):  # AC-02, AC-14: tx skips no locale however little of it is translated
        section = ("\n[o:dash:p:dash-mobile-wallets:r:%s]\nfile_filter  = <lang>.lproj/%s\nsource_file  = en.lproj/%s\n"
                   "source_lang  = en\ntype         = %s\nminimum_perc = 0\n")
        self.assertEqual(service_tx._config(service_tx.HOST), "[main]\nhost = %s\n" % service_tx.HOST
                         + section % (STRINGS, "Localizable.strings", "Localizable.strings", "STRINGS")
                         + section % (DICT, "Localizable.stringsdict", "Localizable.stringsdict", "STRINGSDICT"))

    def test_the_host_is_the_one_the_repository_configures(self):  # tx finds the token by it
        with open(os.path.join(REPO_ROOT, ".tx", "config"), encoding="utf-8") as f:
            self.assertIn("host = %s\n" % service_tx.HOST, f.read())

    def test_folder_deleted_when_writing_a_config_fails(self):
        made = []
        real_mkdtemp = tempfile.mkdtemp

        def mkdtemp(**kw):
            made.append(real_mkdtemp(**kw))
            return made[-1]

        with mock.patch.object(service_tx.tempfile, "mkdtemp", mkdtemp), \
                mock.patch.object(service_tx, "_config", side_effect=["[main]\n", OSError("disk full")]):
            with self.assertRaises(OSError):
                with service_tx.Workspace():
                    self.fail("entered a workspace whose second config failed")
        self.assertEqual(len(made), 1)
        self.assertFalse(os.path.exists(made[0]))

    def test_folder_deleted_on_an_error(self):
        with self.assertRaises(RuntimeError):
            with service_tx.Workspace() as ws:
                root = ws.root
                raise RuntimeError("boom")
        self.assertFalse(os.path.exists(root))


class DownloadTests(FakeService):
    def test_every_locale_of_both_resources(self):
        served = {lang: plistlib.dumps({"A": lang}) for lang in ("de", "uk")}
        for lang, data in served.items():
            self.serve_file(DICT, lang, "Localizable.stringsdict", data)
        with service_tx.Workspace() as ws:
            got = service_tx.download_translations(ws)
        self.assertEqual(got, {STRINGS: {lang: ('"A" = "%s";\n' % lang).encode("utf-16") for lang in ("de", "uk")},
                               DICT: served})
        argv = [c["argv"] for c in self.calls()]
        self.assertEqual(argv, [["pull", "--silent", "--all", "--mode", "onlytranslated", "--force",
                                 "dash-mobile-wallets.app-localizable-strings"],
                                ["pull", "--silent", "--all", "--mode", "translator", "--force",
                                 "dash-mobile-wallets.app-localizable-strings-dict"]])

    def test_an_untranslated_counted_form_arrives_empty_not_english(self):  # AC-02, AC-03
        def counted(forms):
            return plistlib.dumps({"%d words": {"NSStringLocalizedFormatKey": "%#@count@", "count": dict(
                {"NSStringFormatSpecTypeKey": "NSStringPluralRuleType", "NSStringFormatValueTypeKey": "d"}, **forms)}})
        self.serve_file(DICT, "en", "Localizable.stringsdict", counted({"one": "%d word", "other": "%d words"}))
        self.serve_file(DICT, "de", "Localizable.stringsdict", counted({"one": "", "other": ""}))
        with service_tx.Workspace() as ws:
            got = service_tx.download_translations(ws)
        self.assertEqual(plistlib.loads(got[DICT]["de"])["%d words"]["count"]["other"], "")

    def test_source(self):
        with service_tx.Workspace() as ws:
            got = service_tx.download_source(ws)
        self.assertEqual(got, {STRINGS: '"A" = "en";\n'.encode("utf-16"), DICT: PLIST})

    def test_a_second_source_download_overwrites_the_first(self):  # AC-06b
        with service_tx.Workspace() as ws:
            self.assertEqual(service_tx.download_source(ws), {STRINGS: '"A" = "en";\n'.encode("utf-16"), DICT: PLIST})
            later = {STRINGS: '"B" = "later";\n'.encode("utf-16"), DICT: plistlib.dumps({"B": "later"})}
            self.serve_file(STRINGS, "en", "Localizable.strings", later[STRINGS])
            self.serve_file(DICT, "en", "Localizable.stringsdict", later[DICT])
            self.assertEqual(service_tx.download_source(ws), later)
        self.assertEqual([c["argv"] for c in self.calls()],
                         [["pull", "--silent", "--source", "--force", "dash-mobile-wallets.app-localizable-strings",
                           "dash-mobile-wallets.app-localizable-strings-dict"]] * 2)

    def test_a_locale_missing_after_tx_returned(self):  # AC-06b
        os.environ["FAKE_TX_DROP"] = "app-localizable-strings/de"
        with service_tx.Workspace() as ws:
            root = ws.root
            with self.assertRaises(service_tx.Incomplete) as caught:
                service_tx.download_translations(ws)
        self.assertEqual(caught.exception.missing, ["app-localizable-strings/de"])
        self.assertFalse(os.path.exists(root))

    def test_a_download_that_brings_nothing_is_incomplete(self):  # AC-06b
        for resource in (STRINGS, DICT):
            for lang in ("de", "uk"):
                shutil.rmtree(os.path.join(self.serve, resource, lang + ".lproj"))
        with service_tx.Workspace() as ws:
            with self.assertRaises(service_tx.Incomplete) as caught:
                service_tx.download_translations(ws)
        self.assertEqual(caught.exception.missing, [STRINGS + "/*", DICT + "/*"])

    def test_source_missing(self):
        os.environ["FAKE_TX_DROP"] = "app-localizable-strings-dict/en"
        with service_tx.Workspace() as ws:
            with self.assertRaises(service_tx.Incomplete) as caught:
                service_tx.download_source(ws)
        self.assertEqual(caught.exception.missing, ["app-localizable-strings-dict/en"])

    def test_access_refused_carries_nothing_of_txs_output(self):  # AC-06
        os.environ["FAKE_TX_REFUSE"] = "1"
        with service_tx.Workspace() as ws:
            with self.assertRaises(service_tx.AccessRefused) as caught:
                service_tx.download_translations(ws)
        self.assertNotIn("secret", str(caught.exception))
        self.assertNotIn("secret", repr(caught.exception.args))

    def terminal_stdin(self, typed):
        """fd 0 becomes a pipe holding `typed`, as a Developer's terminal would hand tx what they type."""
        read_end, write_end = os.pipe()
        os.write(write_end, typed.encode("utf-8"))
        os.close(write_end)
        saved = os.dup(0)
        os.dup2(read_end, 0)
        os.close(read_end)

        def restore():
            os.dup2(saved, 0)
            os.close(saved)
        self.addCleanup(restore)

    def test_every_call_runs_with_stdin_closed(self):  # AC-06
        self.terminal_stdin("")
        with service_tx.Workspace() as ws:
            service_tx.download_translations(ws)
            service_tx.download_source(ws)
        self.assertTrue(self.calls())
        self.assertTrue(all(c["stdin_closed"] for c in self.calls()), self.calls())

    def test_a_resource_reported_missing_with_exit_0_is_access_refused(self):  # AC-06
        os.environ["FAKE_TX_NO_RESOURCE"] = "1"
        self.addCleanup(os.environ.pop, "FAKE_TX_NO_RESOURCE", None)
        for call in (service_tx.download_source, service_tx.download_translations):
            with service_tx.Workspace() as ws, self.assertRaises(service_tx.AccessRefused):
                call(ws)

    def test_a_credential_prompt_is_a_missing_token(self):  # AC-06
        os.environ["FAKE_TX_PROMPT"] = "1"
        self.terminal_stdin("pasted-by-mistake\n")
        with service_tx.Workspace() as ws:
            with self.assertRaises(service_tx.NoToken):
                service_tx.download_source(ws)
        self.assertFalse(os.path.exists(self.log + ".credential"))

    def test_a_stalled_call_times_out_as_a_failed_call(self):  # AC-06b
        os.environ["FAKE_TX_SLEEP"] = "30"
        with mock.patch.object(service_tx, "TX_TIMEOUT", 1), service_tx.Workspace() as ws:
            with self.assertRaises(service_tx.Incomplete):
                service_tx.download_source(ws)

    def test_a_call_that_times_out_after_its_files_arrived_is_a_failed_call(self):  # AC-06b
        os.environ["FAKE_TX_SLEEP_AFTER"] = "30"
        self.addCleanup(os.environ.pop, "FAKE_TX_SLEEP_AFTER", None)
        for download in (service_tx.download_translations, service_tx.download_source):
            with mock.patch.object(service_tx, "TX_TIMEOUT", 2), service_tx.Workspace() as ws:
                with self.assertRaises(service_tx.Incomplete):
                    download(ws)
                self.assertTrue([n for n in os.listdir(ws.download_dir) if n.endswith(".lproj")])

    def test_a_second_source_download_reads_only_what_it_wrote(self):  # AC-06b
        with service_tx.Workspace() as ws:
            self.assertEqual(set(service_tx.download_source(ws)), {STRINGS, DICT})
            with mock.patch.dict(os.environ, FAKE_TX_DROP=STRINGS + "/en"):
                with self.assertRaises(service_tx.Incomplete) as caught:
                    service_tx.download_source(ws)
            self.assertEqual(caught.exception.missing, [STRINGS + "/en"])
            self.assertEqual(set(service_tx.download_source(ws)), {STRINGS, DICT})

    def test_a_relative_path_entry_launches(self):  # tx runs in the workspace, not where PATH was read
        python_dir = os.path.join(self.tmp, "bin")  # the fake's python3; no other tx on PATH to fall back to
        os.makedirs(python_dir)
        os.symlink(sys.executable, os.path.join(python_dir, "python3"))
        os.environ["PATH"] = os.path.relpath(FAKE_TX_DIR, LOCALIZATION_DIR) + os.pathsep + python_dir
        self.addCleanup(os.chdir, os.getcwd())
        os.chdir(LOCALIZATION_DIR)
        with service_tx.Workspace() as ws:
            self.assertEqual(set(service_tx.download_source(ws)), {STRINGS, DICT})
        self.assertEqual([c["argv"][0] for c in self.calls()], ["pull"])

    def test_tx_missing(self):
        os.environ["PATH"] = self.tmp
        with service_tx.Workspace() as ws:
            with self.assertRaises(service_tx.ToolMissing) as caught:
                service_tx.download_source(ws)
        self.assertEqual(caught.exception.tool, "tx")


class FakeTxTests(FakeService):
    """The fake cuts a line about a resource as tx 1.6.17 does when its output is not a terminal."""

    def run_fake(self, *argv):
        cwd = os.path.join(self.tmp, "ws")
        os.makedirs(os.path.join(cwd, ".tx"), exist_ok=True)
        with open(os.path.join(cwd, ".tx", "config"), "w", encoding="utf-8") as f:
            f.write(service_tx._config(service_tx.HOST))
        return subprocess.run([os.path.join(FAKE_TX_DIR, "tx")] + list(argv), cwd=cwd, capture_output=True, text=True,
                              env=dict(os.environ, FAKE_TX_NO_RESOURCE="1"), check=True).stdout

    def test_a_missing_resource_line_is_cut_without_silent(self):
        line = "dash-mobile-wallets.%s - Resource dash-mobile-wallets.%s does not exist" % (STRINGS, STRINGS)
        self.assertEqual(self.run_fake("pull", "--source", "dash-mobile-wallets." + STRINGS), line[:78] + "..\n")
        self.assertEqual(self.run_fake("pull", "--silent", "--source", "dash-mobile-wallets." + STRINGS), line + "\n")


class UploadTests(FakeService):
    def upload(self, strings='"B" = "B";\n', counted=PLIST):
        with service_tx.Workspace() as ws:
            service_tx.write_upload(ws, strings, counted)
            service_tx.upload_source(ws)

    def partial(self, **env):
        with mock.patch.dict(os.environ, env), self.assertRaises(service_tx.PushPartial) as caught:
            self.upload()
        e = caught.exception
        self.assertNotIn("secret", str(e))
        return e.reached, e.missing, e.refused, e.rejected, e.uncertain, e.cause

    def uploads(self):
        return [c for c in self.calls() if c["argv"][0] == "upload"]

    def read_served(self, resource):
        name = "Localizable.strings" if resource == STRINGS else "Localizable.stringsdict"
        with open(os.path.join(self.serve, resource, "en.lproj", name), "rb") as f:
            return f.read()

    def test_uploads_both_resources_english_only(self):  # AC-07
        self.upload()
        self.assertEqual(self.read_served(STRINGS), b'"B" = "B";\n')
        self.assertEqual(self.read_served(DICT), PLIST)
        self.assertEqual([(c["argv"][1], c["fields"]) for c in self.uploads()], [
            (r, {"resource": "o:dash:p:dash-mobile-wallets:r:" + r, "keep_translations": "true",
                 "replace_edited_strings": "false"}) for r in (STRINGS, DICT)])
        self.assertEqual([c["argv"][0] for c in self.calls()], ["upload", "status", "upload", "status"])  # no tx

    def test_every_attempt_sends_the_whole_file(self):  # R148, FP1: transifex/cli#266
        for status in ("429", "502", "503", "504"):
            with self.subTest(status=status):
                self.rest.retried.clear()
                before = len(self.uploads())
                with mock.patch.dict(os.environ, FAKE_REST_RETRY="%s:%s:%d" % (STRINGS, status,
                                                                              service_tx.UPLOAD_ATTEMPTS - 1)):
                    if status == "429":
                        self.upload(strings='"C" = "%s";\n' % status)
                    else:  # applied, but the job of an earlier attempt may still apply (R166)
                        with self.assertRaises(service_tx.PushPartial):
                            self.upload(strings='"C" = "%s";\n' % status)
                sent = [c["content"] for c in self.uploads()[before:] if c["argv"][1] == STRINGS]
                self.assertEqual(sent, ['"C" = "%s";\n' % status] * service_tx.UPLOAD_ATTEMPTS)
                self.assertEqual(self.read_served(STRINGS), ('"C" = "%s";\n' % status).encode())

    def test_attempts_are_bounded(self):  # R148
        self.assertEqual(self.partial(FAKE_REST_RETRY="%s:429:99" % STRINGS), ([], [STRINGS, DICT], None, STRINGS,
                                                                              None, None))
        self.assertEqual(len(self.uploads()), service_tx.UPLOAD_ATTEMPTS)
        self.rest.retried.clear()
        self.assertEqual(self.partial(FAKE_REST_RETRY="%s:502:99" % DICT),
                         ([STRINGS], [], None, None, DICT, "the upload failed"))

    def test_no_token_sends_nothing(self):  # AC-06
        for rc in ("", "[https://www.transifex.com]\nrest_hostname = %s\n" % self.rest.url, "[broken\n",
                   "[https://app.transifex.com]\nrest_hostname = %s\n" % self.rest.url,
                   "[https://transifex.example]\ntoken = %s\n" % fake_rest.TOKEN):
            with self.subTest(rc=rc):
                with open(os.path.join(os.environ["HOME"], ".transifexrc"), "w", encoding="utf-8") as f:
                    f.write(rc)
                with self.assertRaises(service_tx.NoToken):
                    self.upload()
        self.assertEqual(self.calls(), [])

    def test_the_token_and_the_host_are_the_ones_tx_reads(self):  # AC-06
        with open(os.path.join(os.environ["HOME"], ".transifexrc"), "w", encoding="utf-8") as f:
            f.write("[https://www.transifex.com]\nrest_hostname = %s/\ntoken = other\n" % self.rest.url)
        self.assertEqual(service_tx.credentials(), (self.rest.url, "other"))
        with mock.patch.dict(os.environ, TX_TOKEN=fake_rest.TOKEN):
            self.assertEqual(service_tx.credentials(), (self.rest.url, fake_rest.TOKEN))
            self.upload()
        with open(os.path.join(os.environ["HOME"], ".transifexrc"), "w", encoding="utf-8") as f:
            f.write("[https://transifex.example]\nrest_hostname = %s\n" % self.rest.url)
        with mock.patch.dict(os.environ, TX_TOKEN="t"):  # no section of HOSTS: tx's default host
            self.assertEqual(service_tx.credentials(), (service_tx.REST_HOST, "t"))

    def test_a_section_without_a_rest_host_cannot_be_used(self):  # tx 1.6.17 stops on it, defaults only without a section
        for rc in ("[https://www.transifex.com]\ntoken = t\n", "[https://app.transifex.com]\ntoken = t\n",
                   "[https://app.transifex.com]\nrest_hostname =\n"):
            with self.subTest(rc=rc):
                with open(os.path.join(os.environ["HOME"], ".transifexrc"), "w", encoding="utf-8") as f:
                    f.write(rc)
                with mock.patch.dict(os.environ, TX_TOKEN="t"), self.assertRaises(service_tx.BadCredentials):
                    service_tx.credentials()
                with mock.patch.dict(os.environ, TX_TOKEN=fake_rest.TOKEN), \
                        self.assertRaises(service_tx.BadCredentials):
                    self.upload()
        self.assertEqual(self.calls(), [])

    def test_quoted_values_read_as_tx_reads_them(self):  # go-ini drops one pair of surrounding quotes
        for rest, token in (('"%s"', "'%s'"), ("'%s'", '"%s"'), (' "%s" ', "%s"), ('"%s" # a comment', "%s ; a comment"),
                            ('"""%s"""', "`%s`")):
            with self.subTest(rest=rest, token=token):
                with open(os.path.join(os.environ["HOME"], ".transifexrc"), "w", encoding="utf-8") as f:
                    f.write("[https://app.transifex.com]\nrest_hostname = %s\ntoken = %s\n"
                            % (rest % self.rest.url, token % fake_rest.TOKEN))
                self.assertEqual(service_tx.credentials(), (self.rest.url, fake_rest.TOKEN))
        self.assertEqual(service_tx._unquoted('"a"b"'), '"a"b"')  # a quote inside: kept, as tx keeps it
        self.assertEqual(service_tx._unquoted('a#b'), 'a')  # a comment needs no space before it
        self.assertEqual(service_tx._unquoted('`a#b`'), 'a#b')  # not inside ` or """
        with open(os.path.join(os.environ["HOME"], ".transifexrc"), "w", encoding="utf-8") as f:
            f.write("[https://app.transifex.com]\nrest_hostname = %s\nToken = %s\n" % (self.rest.url, fake_rest.TOKEN))
        with self.assertRaises(service_tx.NoToken):  # keys keep their case, as tx reads them
            service_tx.credentials()

    def test_repeated_sections_and_keys_read_as_tx_reads_them(self):  # go-ini merges them; the last value wins
        with open(os.path.join(os.environ["HOME"], ".transifexrc"), "w", encoding="utf-8") as f:
            f.write("[https://www.transifex.com]\nrest_hostname = https://other.invalid\nrest_hostname = %s\n"
                    "[https://www.transifex.com]\ntoken = %s\n" % (self.rest.url, fake_rest.TOKEN))
        self.assertEqual(service_tx.transifexrc(), (service_tx.HOST, {"rest_hostname": self.rest.url,
                                                                       "token": fake_rest.TOKEN}))
        self.assertEqual(service_tx.credentials(), (self.rest.url, fake_rest.TOKEN))

    def test_the_host_and_the_rest_host_come_from_one_section(self):  # a section without a token, TX_TOKEN set
        with open(os.path.join(os.environ["HOME"], ".transifexrc"), "w", encoding="utf-8") as f:
            f.write("[https://app.transifex.com]\nrest_hostname = %s\n" % self.rest.url)
        self.assertEqual(service_tx.transifexrc(), ("https://app.transifex.com", {"rest_hostname": self.rest.url}))
        with mock.patch.dict(os.environ, TX_TOKEN=fake_rest.TOKEN):
            self.assertEqual(service_tx.credentials(), (self.rest.url, fake_rest.TOKEN))
            with service_tx.Workspace() as ws:
                with open(os.path.join(ws.download_dir, ".tx", "config"), encoding="utf-8") as f:
                    self.assertIn("[main]\nhost = https://app.transifex.com\n", f.read())

    def test_a_credential_file_replaced_during_the_run_stops_every_call_after_it(self):  # the run's section is pinned
        other = "[https://app.transifex.com]\nrest_hostname = %s\ntoken = %s\n" % (self.rest.url, fake_rest.TOKEN)
        with service_tx.Workspace() as ws:
            service_tx.write_upload(ws, '"B" = "B";\n', PLIST)
            with open(os.path.join(os.environ["HOME"], ".transifexrc"), "w", encoding="utf-8") as f:
                f.write(other)
            with self.assertRaises(service_tx.CredentialsChanged):
                service_tx.upload_source(ws)
            self.assertEqual([c for c in self.calls() if c["argv"][0] == "upload"], [])
            for download in (service_tx.download_source, service_tx.download_translations):
                with self.subTest(download=download.__name__), self.assertRaises(service_tx.CredentialsChanged):
                    download(ws)
        folder = os.path.join(self.tmp, "backup")
        with self.assertRaises(service_tx.CredentialsChanged):
            service_tx.download_backup(folder, ("https://www.transifex.com", {"token": "t"}))

    def test_either_name_of_the_service_holds_the_token(self):  # AC-06: tx 1.6 writes the section as app.transifex.com
        for rc, host in (("[https://app.transifex.com]\nrest_hostname = %s\ntoken = %s\n", "https://app.transifex.com"),
                         ("[https://www.transifex.com]\nrest_hostname = %s\n\n[https://app.transifex.com]\n"
                          "rest_hostname = %s\ntoken = %s\n", "https://app.transifex.com"),
                         ("[https://www.transifex.com]\nrest_hostname = %s\ntoken = %s\n\n[https://app.transifex.com]\n"
                          "rest_hostname = http://127.0.0.1:9/\ntoken = other\n", "https://www.transifex.com")):
            with self.subTest(host=host, rc=rc):
                fill = (self.rest.url, self.rest.url, fake_rest.TOKEN)[3 - rc.count("%s"):]
                with open(os.path.join(os.environ["HOME"], ".transifexrc"), "w", encoding="utf-8") as f:
                    f.write(rc % fill)
                self.assertEqual(service_tx.credentials(), (self.rest.url, fake_rest.TOKEN))
                self.assertEqual(service_tx.transifexrc()[0], host)
                with service_tx.Workspace() as ws:
                    with open(os.path.join(ws.download_dir, ".tx", "config"), encoding="utf-8") as f:
                        self.assertIn("[main]\nhost = %s\n" % host, f.read())  # tx reads the same section

    def test_non_english_file_refused_before_any_upload(self):  # AC-07
        with service_tx.Workspace() as ws:
            service_tx.write_upload(ws, '"B" = "B";\n', PLIST)
            os.makedirs(os.path.join(ws.upload_dir, "de.lproj"))
            with open(os.path.join(ws.upload_dir, "de.lproj", "Localizable.strings"), "w") as f:
                f.write('"B" = "Be";\n')
            with self.assertRaises(service_tx.NonEnglishUpload) as caught:
                service_tx.upload_source(ws)
        self.assertEqual(caught.exception.locale, "de")
        self.assertEqual(self.calls(), [])

    def test_other_file_in_the_english_folder_refused(self):
        with service_tx.Workspace() as ws:
            service_tx.write_upload(ws, '"B" = "B";\n', PLIST)
            with open(os.path.join(ws.upload_dir, "en.lproj", "InfoPlist.strings"), "w") as f:
                f.write("")
            with self.assertRaises(service_tx.NonEnglishUpload):
                service_tx.upload_source(ws)
        self.assertEqual(self.calls(), [])

    # A failure once a submission may have been accepted leaves the outcome unknown (AC-06b, R148).
    def test_a_failed_second_upload_may_or_may_not_have_reached(self):  # AC-06b
        self.assertEqual(self.partial(FAKE_TX_FAIL_PUSH=DICT), ([STRINGS], [], None, None, DICT, "the upload failed"))

    def test_a_failed_first_upload_may_or_may_not_have_reached(self):  # AC-06b
        self.assertEqual(self.partial(FAKE_TX_FAIL_PUSH=STRINGS), ([], [DICT], None, None, STRINGS, "the upload failed"))

    def test_a_refusal_after_the_submission_is_uncertain(self):  # R148, FP8: a 403 while the upload is checked
        for status in ("401", "403", "404", "500"):
            with self.subTest(status=status):
                self.assertEqual(self.partial(FAKE_REST_POLL="%s:%s" % (STRINGS, status)),
                                 ([], [DICT], None, None, STRINGS, "the upload's status could not be read"))

    def test_a_file_the_service_did_not_take_is_missing(self):  # R148
        self.assertEqual(self.partial(FAKE_REST_FAILED=DICT), ([STRINGS], [DICT], None, DICT, None, None))
        self.assertEqual(self.read_served(DICT), PLIST)

    def test_upload_refused(self):  # AC-06
        with mock.patch.dict(os.environ, FAKE_TX_REFUSE="1"), self.assertRaises(service_tx.AccessRefused) as caught:
            self.upload()
        self.assertNotIn("secret", str(caught.exception))

    def test_refused_after_one_resource_reached_is_partial(self):  # AC-06b
        self.assertEqual(self.partial(FAKE_TX_REFUSE="push:" + DICT), ([STRINGS], [DICT], DICT, None, None, None))

    def timed_out(self, resource):
        with mock.patch.object(service_tx, "UPLOAD_TIMEOUT", 1):
            return self.partial(FAKE_TX_SLEEP="30", FAKE_TX_SLEEP_ONLY="push:" + resource)

    def test_a_timed_out_first_upload_may_or_may_not_have_reached(self):  # AC-06b
        self.assertEqual(self.timed_out(STRINGS), ([], [DICT], None, None, STRINGS, "the upload timed out"))

    def test_a_timed_out_second_upload_may_or_may_not_have_reached(self):  # AC-06b
        self.assertEqual(self.timed_out(DICT), ([STRINGS], [], None, None, DICT, "the upload timed out"))

    def test_an_interrupted_upload_may_or_may_not_have_reached(self):  # AC-06b
        real = service_tx._upload_one

        def upload_one(rest, token, resource, *args):
            if resource == DICT:
                raise KeyboardInterrupt()
            return real(rest, token, resource, *args)
        with mock.patch.object(service_tx, "_upload_one", upload_one):
            self.assertEqual(self.partial(), ([STRINGS], [], None, None, DICT, "interrupted"))


    def test_any_other_error_in_an_upload_may_or_may_not_have_reached(self):  # R177: no generic stop after a submission
        cause = "the upload stopped on an unexpected error (ValueError)"
        real = service_tx._upload_one
        for failing, expected in ((STRINGS, ([], [DICT], None, None, STRINGS, cause)),
                                  (DICT, ([STRINGS], [], None, None, DICT, cause))):
            with self.subTest(resource=failing):
                def upload_one(rest, token, resource, *args):
                    if resource == failing:
                        raise ValueError("sleep length must be non-negative")
                    return real(rest, token, resource, *args)
                with mock.patch.object(service_tx, "_upload_one", upload_one):
                    self.assertEqual(self.partial(), expected)

    def test_a_submission_the_service_answers_busy_is_not_taken(self):  # R181: 409, another upload still processed
        for failing, reached in ((STRINGS, []), (DICT, [STRINGS])):
            with self.subTest(resource=failing):
                with mock.patch.dict(os.environ, FAKE_REST_RETRY="%s:409:1" % failing), \
                        self.assertRaises(service_tx.PushPartial) as caught:
                    self.upload()
                e = caught.exception
                self.assertEqual((e.reached, e.missing, e.busy, e.uncertain, e.rejected),
                                 (reached, [r for r in (STRINGS, DICT) if r not in reached], failing, None, None))

    def test_only_a_refusal_tx_prints_counts_as_one(self):  # R182: a local error that says "not found" is no refusal
        for output, refused in (("Error: 403 Forbidden", True), ("Error: 401 Unauthorized", True),
                                ('{"status": "404", "code": "not_found"}', True),
                                ("Error: open en.lproj/Localizable.strings: permission denied", False),
                                ("Error: lookup rest.api.transifex.com: no such host (not found)", False),
                                ("Error: lookup rest.api.transifex.com on [fd00::404]:53: no such host", False),
                                ("Error: 407 Proxy Authentication Required", False)):
            with self.subTest(output=output):
                done = subprocess.CompletedProcess([], 1, "", output)
                with mock.patch.object(service_tx, "_launch", return_value=done):
                    if refused:
                        self.assertRaises(service_tx.AccessRefused, service_tx._tx, self.tmp, "pull")
                    else:
                        self.assertFalse(service_tx._tx(self.tmp, "pull"))

    def test_an_error_before_or_between_the_uploads_says_what_was_sent(self):  # R180: no hold when nothing was sent
        real = service_tx._read
        cause = "the upload stopped on an unexpected error (OSError)"
        for failing in (STRINGS, DICT):
            with self.subTest(resource=failing):
                def read(path):
                    if path.endswith(service_tx.FILES[failing][0]):
                        raise OSError("disk")
                    return real(path)
                with mock.patch.object(service_tx, "_read", read):
                    if failing == STRINGS:
                        with self.assertRaises(service_tx.NotSent) as caught:
                            self.upload()
                        self.assertEqual(str(caught.exception), "OSError: disk")
                    else:
                        self.assertEqual(self.partial(), ([STRINGS], [DICT], None, None, None, cause))

    def test_an_interruption_between_or_after_the_uploads_is_reported(self):  # R168: no window outside the handler
        real = service_tx._read

        def read(path):
            if path.endswith(".stringsdict"):  # the second turn begins: nothing of it was sent yet
                raise KeyboardInterrupt()
            return real(path)
        with mock.patch.object(service_tx, "_read", read):
            self.assertEqual(self.partial(), ([STRINGS], [DICT], None, None, None, "interrupted"))
        real_one = service_tx._upload_one

        def upload_one(rest, token, resource, *args):
            real_one(rest, token, resource, *args)
            if resource == DICT:
                raise KeyboardInterrupt()
        with mock.patch.object(service_tx, "_upload_one", upload_one):
            self.assertEqual(self.partial(), ([STRINGS], [], None, None, DICT, "interrupted"))

    def test_the_loopback_host_is_reached_without_a_proxy(self):  # R173: a proxy would see the token over http
        with mock.patch.dict(os.environ, http_proxy="http://127.0.0.1:9", HTTP_PROXY="http://127.0.0.1:9"):
            direct = urllib.request.build_opener(service_tx._NoRedirect, urllib.request.ProxyHandler({}))
        self.assertFalse([h for h in direct.handlers if isinstance(h, urllib.request.ProxyHandler)])
        used = []

        class Opener:
            def __init__(self, name):
                self.name = name

            def open(self, *args, **kwargs):
                used.append(self.name)
                raise OSError("stop")
        with mock.patch.object(service_tx, "_DIRECT", Opener("direct")), \
                mock.patch.object(service_tx, "_OPENER", Opener("default")):
            for url in ("http://127.0.0.1:1/x", "https://rest.api.transifex.com/x"):
                with self.assertRaises(OSError):
                    service_tx._request("GET", url, "t", time.monotonic() + 5)
        self.assertEqual(used, ["direct", "default"])

class ServiceLocalesTests(FakeService):  # R167: the backup's inventory, read from the service itself
    def test_reads_the_projects_languages_without_the_source(self):
        with mock.patch.dict(os.environ, FAKE_REST_LANGUAGES="en,uk,de,pt_BR"):
            self.assertEqual(service_tx.service_locales(), ["de", "pt_BR", "uk"])
        self.assertEqual([c["path"] for c in self.calls()],
                         ["/projects/o%3Adash%3Ap%3Adash-mobile-wallets/languages"])

    def test_an_unreadable_answer_stops(self):
        for languages in ("500", "403", "", "de,../x"):
            with self.subTest(languages=languages), mock.patch.dict(os.environ, FAKE_REST_LANGUAGES=languages):
                with self.assertRaisesRegex(service_tx.ServiceError, "languages could not be read"):
                    service_tx.service_locales()


class NoTranslationSentTests(FakeService):
    def test_no_call_ever_carries_translation(self):  # AC-07
        with service_tx.Workspace() as ws:
            service_tx.download_translations(ws)
            service_tx.download_source(ws)
            service_tx.write_upload(ws, '"B" = "B";\n', PLIST)
            service_tx.upload_source(ws)
        calls = self.calls()
        self.assertTrue(calls)
        for call in calls:
            for arg in call["argv"]:
                self.assertNotIn(arg, ("--translation", "-t", "--translations", "push"))
                self.assertNotIn("translation", arg.replace("translated", ""))
        # the upload goes to the source endpoint only, never to resource_translations_async_uploads
        self.assertEqual({(c["path"], c["fields"]["resource"].rsplit(":", 1)[1]) for c in calls
                          if c["argv"][0] == "upload"},
                         {("/resource_strings_async_uploads", STRINGS), ("/resource_strings_async_uploads", DICT)})


if __name__ == "__main__":
    unittest.main()
