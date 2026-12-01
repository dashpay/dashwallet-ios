"""Tests for the translation service adapter over the `tx` client (docs/features/translation-sync; AC-06,
AC-06b, AC-07). Every test runs the fake `tx` in fixtures/translation_sync/fake_tx/ on PATH; no test
reaches the network.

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
  upload_source(ws)               refuses with NonEnglishUpload(<locale>) before any tx call when the
                                  upload folder holds anything but the two en.lproj files; pushes each
                                  resource's source; one reached and one not -> PushPartial(reached, missing).
  ToolMissing("tx"), AccessRefused — the service refused; tx's output is never carried.
"""
import json
import os
import shutil
import sys
import tempfile
import unittest
from unittest import mock

HERE = os.path.dirname(os.path.abspath(__file__))
LOCALIZATION_DIR = os.path.dirname(HERE)
REPO_ROOT = os.path.dirname(os.path.dirname(LOCALIZATION_DIR))
FAKE_TX_DIR = os.path.join(LOCALIZATION_DIR, "fixtures", "translation_sync", "fake_tx")
sys.path.insert(0, LOCALIZATION_DIR)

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
        self.env = {k: os.environ.get(k) for k in ("PATH", "FAKE_TX_LOG", "FAKE_TX_SERVE", "FAKE_TX_REFUSE",
                                                   "FAKE_TX_DROP", "FAKE_TX_FAIL_PUSH",
                                                   "FAKE_TX_PROMPT", "FAKE_TX_SLEEP", "FAKE_TX_SLEEP_ONLY")}
        os.environ["PATH"] = FAKE_TX_DIR + os.pathsep + os.environ["PATH"]
        os.environ["FAKE_TX_LOG"] = self.log
        os.environ["FAKE_TX_SERVE"] = self.serve
        for k in ("FAKE_TX_REFUSE", "FAKE_TX_DROP", "FAKE_TX_FAIL_PUSH", "FAKE_TX_PROMPT", "FAKE_TX_SLEEP",
                  "FAKE_TX_SLEEP_ONLY"):
            os.environ.pop(k, None)

    def tearDown(self):
        for k, v in self.env.items():
            if v is None:
                os.environ.pop(k, None)
            else:
                os.environ[k] = v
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
                self.assertEqual(text.count("keep_translations = true\n"), 2)  # one per resource
                self.assertIn("host = %s\n" % service_tx.HOST, text)
                self.assertNotIn("token", text.lower())
                self.assertNotIn("password", text.lower())
        self.assertFalse(os.path.exists(root))

    def test_the_configuration_is_exactly_this(self):  # AC-02, AC-14: tx skips no locale however little of it is translated
        section = ("\n[o:dash:p:dash-mobile-wallets:r:%s]\nfile_filter  = <lang>.lproj/%s\nsource_file  = en.lproj/%s\n"
                   "source_lang  = en\ntype         = %s\nminimum_perc = 0\nkeep_translations = true\n")
        self.assertEqual(service_tx._config(), "[main]\nhost = %s\n" % service_tx.HOST
                         + section % (STRINGS, "Localizable.strings", "Localizable.strings", "STRINGS")
                         + section % (DICT, "Localizable.stringsdict", "Localizable.stringsdict", "STRINGSDICT"))

    def test_the_host_is_the_one_the_repository_configures(self):  # tx finds the token by it
        with open(os.path.join(REPO_ROOT, ".tx", "config"), encoding="utf-8") as f:
            self.assertIn("host = %s\n" % service_tx.HOST, f.read())

    def test_folder_deleted_on_an_error(self):
        with self.assertRaises(RuntimeError):
            with service_tx.Workspace() as ws:
                root = ws.root
                raise RuntimeError("boom")
        self.assertFalse(os.path.exists(root))


class DownloadTests(FakeService):
    def test_every_locale_of_both_resources(self):
        with service_tx.Workspace() as ws:
            got = service_tx.download_translations(ws)
        self.assertEqual(set(got), {STRINGS, DICT})
        self.assertEqual(set(got[STRINGS]), {"de", "uk"})
        self.assertEqual(got[STRINGS]["de"], '"A" = "de";\n'.encode("utf-16"))
        self.assertEqual(set(got[DICT]), {"de", "uk"})
        argv = [c["argv"] for c in self.calls()]
        self.assertEqual(argv, [["pull", "--all", "--mode", "onlytranslated", "--force",
                                 "dash-mobile-wallets.app-localizable-strings",
                                 "dash-mobile-wallets.app-localizable-strings-dict"]])

    def test_source(self):
        with service_tx.Workspace() as ws:
            got = service_tx.download_source(ws)
        self.assertEqual(got, {STRINGS: '"A" = "en";\n'.encode("utf-16"), DICT: PLIST})

    def test_a_second_source_download_overwrites_the_first(self):  # AC-06b
        with service_tx.Workspace() as ws:
            service_tx.download_source(ws)
            service_tx.download_source(ws)
        self.assertEqual([c["argv"] for c in self.calls()],
                         [["pull", "--source", "--force", "dash-mobile-wallets.app-localizable-strings",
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
            service_tx.write_upload(ws, '"B" = "B";\n', PLIST)
            service_tx.upload_source(ws)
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

    def test_tx_missing(self):
        os.environ["PATH"] = self.tmp
        with service_tx.Workspace() as ws:
            with self.assertRaises(service_tx.ToolMissing) as caught:
                service_tx.download_source(ws)
        self.assertEqual(caught.exception.tool, "tx")


class UploadTests(FakeService):
    def test_uploads_both_resources_english_only(self):  # AC-07
        with service_tx.Workspace() as ws:
            service_tx.write_upload(ws, '"B" = "B";\n', PLIST)
            service_tx.upload_source(ws)
        with open(os.path.join(self.serve, STRINGS, "en.lproj", "Localizable.strings"), encoding="utf-8") as f:
            self.assertEqual(f.read(), '"B" = "B";\n')
        argv = [c["argv"] for c in self.calls()]
        self.assertEqual(argv, [["push", "--source", "dash-mobile-wallets.app-localizable-strings"],
                                ["push", "--source", "dash-mobile-wallets.app-localizable-strings-dict"]])

    def test_non_english_file_refused_before_any_tx_call(self):  # AC-07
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

    def test_partial_push(self):  # AC-06b
        os.environ["FAKE_TX_FAIL_PUSH"] = DICT
        with service_tx.Workspace() as ws:
            service_tx.write_upload(ws, '"B" = "B";\n', PLIST)
            with self.assertRaises(service_tx.PushPartial) as caught:
                service_tx.upload_source(ws)
        self.assertEqual((caught.exception.reached, caught.exception.missing, caught.exception.refused),
                         ([STRINGS], [DICT], None))
        self.assertNotIn("secret", str(caught.exception))

    def test_output_of_tx_that_is_not_utf8_stops_nothing(self):  # AC-06b
        with mock.patch.dict(os.environ, FAKE_TX_GARBLE="1"), service_tx.Workspace() as ws:
            self.assertEqual(set(service_tx.download_source(ws)), {STRINGS, DICT})
            service_tx.write_upload(ws, '"B" = "B";\n', PLIST)
            service_tx.upload_source(ws)

    def test_upload_refused(self):  # AC-06
        os.environ["FAKE_TX_REFUSE"] = "1"
        with service_tx.Workspace() as ws:
            service_tx.write_upload(ws, '"B" = "B";\n', PLIST)
            with self.assertRaises(service_tx.AccessRefused):
                service_tx.upload_source(ws)

    def test_refused_after_one_resource_reached_is_partial(self):  # AC-06b
        os.environ["FAKE_TX_REFUSE"] = "push:" + DICT
        with service_tx.Workspace() as ws:
            service_tx.write_upload(ws, '"B" = "B";\n', PLIST)
            with self.assertRaises(service_tx.PushPartial) as caught:
                service_tx.upload_source(ws)
        self.assertEqual((caught.exception.reached, caught.exception.missing, caught.exception.refused),
                         ([STRINGS], [DICT], DICT))
        self.assertNotIn("secret", str(caught.exception))

    def timed_out_push(self, resource):
        os.environ["FAKE_TX_SLEEP"], os.environ["FAKE_TX_SLEEP_ONLY"] = "30", "push:" + resource
        with mock.patch.object(service_tx, "TX_TIMEOUT", 1), service_tx.Workspace() as ws:
            service_tx.write_upload(ws, '"B" = "B";\n', PLIST)
            with self.assertRaises(service_tx.PushPartial) as caught:
                service_tx.upload_source(ws)
        e = caught.exception
        return e.reached, e.missing, e.uncertain

    def test_a_timed_out_first_upload_may_or_may_not_have_reached(self):  # AC-06b
        self.assertEqual(self.timed_out_push(STRINGS), ([], [DICT], STRINGS))

    def test_a_timed_out_second_upload_may_or_may_not_have_reached(self):  # AC-06b
        self.assertEqual(self.timed_out_push(DICT), ([STRINGS], [], DICT))


    def test_an_interrupted_upload_may_or_may_not_have_reached(self):  # AC-06b
        real = service_tx._tx

        def tx(cwd, *args):
            if args[0] == "push" and args[-1].endswith("." + DICT):
                raise KeyboardInterrupt()
            return real(cwd, *args)
        with mock.patch.object(service_tx, "_tx", tx), service_tx.Workspace() as ws:
            service_tx.write_upload(ws, '"B" = "B";\n', PLIST)
            with self.assertRaises(service_tx.PushPartial) as caught:
                service_tx.upload_source(ws)
        e = caught.exception
        self.assertEqual((e.reached, e.missing, e.uncertain, e.interrupted), ([STRINGS], [], DICT, True))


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
                self.assertNotIn(arg, ("--translation", "-t", "--translations"))
                self.assertNotIn("translation", arg.replace("translated", ""))


if __name__ == "__main__":
    unittest.main()
