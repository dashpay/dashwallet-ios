"""The backup before a pull or push (backup_service.py, TRANSLATION_SYNC.md §2 step 2), run as a subprocess from the
checkout against the fake `tx` and the fake REST API, with HOME a test folder."""
import os
import subprocess
import sys

from translation_sync_case import DICT, LOCALIZATION_DIR, STRINGS, TranslationSyncCase

import backup_service  # noqa: E402  (translation_sync_case puts it on the path)

SCRIPT = os.path.join(LOCALIZATION_DIR, "backup_service.py")
LANGUAGES = "en,de,uk,xx_XX"  # the fake service's project: what it serves


class BackupServiceTest(TranslationSyncCase):
    def setUp(self):
        TranslationSyncCase.setUp(self)
        self.root = os.path.join(self.env["HOME"], "dash-translation-backups")

    def run_backup(self, **env):
        full = dict(self.env, FAKE_REST_LANGUAGES=LANGUAGES)
        full.update(env)
        self.rest.env = full
        return subprocess.run([sys.executable, SCRIPT], cwd=self.repo, capture_output=True, text=True,
                              encoding="utf-8", env=full)

    def earlier_backup(self, name, locales, complete=True, root=None):
        folder = os.path.join(root or self.root, name)
        for locale in locales:
            os.makedirs(os.path.join(folder, locale + ".lproj"))
            for f in ("Localizable.strings", "Localizable.stringsdict"):
                with open(os.path.join(folder, locale + ".lproj", f), "w") as out:
                    out.write("x")
        if complete:
            open(os.path.join(folder, "BACKUP_COMPLETE"), "w").close()

    def write_retired(self, *codes):
        os.makedirs(self.root, exist_ok=True)
        with open(os.path.join(self.root, "RETIRED_LOCALES"), "w") as f:
            f.write("".join(c + "\n" for c in codes))

    def new_backups(self):
        return sorted(n for n in os.listdir(self.root) if n.startswith("20") and not n.startswith("2000"))

    def assert_complete(self, res):
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        [name] = self.new_backups()
        folder = os.path.join(self.root, name)
        self.assertIn("BACKUP COMPLETE: %s, 3 locales\n" % folder, res.stdout)
        self.assertTrue(os.path.isfile(os.path.join(folder, "BACKUP_COMPLETE")))
        return folder

    def assert_incomplete(self, res, *missing):
        self.assertEqual(res.returncode, 2, res.stdout + res.stderr)
        self.assertIn("BACKUP INCOMPLETE: %s\n" % " ".join(missing), res.stdout)
        for name in self.new_backups():
            self.assertFalse(os.path.exists(os.path.join(self.root, name, "BACKUP_COMPLETE")))

    def test_a_complete_backup(self):
        folder = self.assert_complete(self.run_backup())
        self.assertEqual(backup_service.last_complete(self.root), folder)  # the folder it makes is the one it finds
        for locale in ("en", "de", "uk", "xx_XX"):
            for f in ("Localizable.strings", "Localizable.stringsdict"):
                self.assertGreater(os.path.getsize(os.path.join(folder, locale + ".lproj", f)), 0)
        calls = [c for c in self.calls() if c["argv"][0] == "pull"]
        self.assertEqual([c["argv"] for c in calls], [
            ["pull", "--silent", "--source", "--force", "dash-mobile-wallets." + STRINGS, "dash-mobile-wallets." + DICT],
            ["pull", "--silent", "--all", "--mode", "onlytranslated", "--force", "dash-mobile-wallets." + STRINGS],
            ["pull", "--silent", "--all", "--mode", "translator", "--force", "dash-mobile-wallets." + DICT]])
        self.assertTrue(all(c["cwd"] == folder and c["stdin_closed"] for c in calls))
        with open(os.path.join(folder, ".tx", "config"), encoding="utf-8") as f:
            self.assertNotIn("token", f.read())

    def test_a_language_the_service_lists_and_the_download_lacks(self):
        self.assert_incomplete(self.run_backup(FAKE_REST_LANGUAGES=LANGUAGES + ",fr"),
                               "fr.lproj/Localizable.strings", "fr.lproj/Localizable.stringsdict")

    def test_a_list_the_download_left_out(self):  # tx exits 0 without writing a file
        self.assert_incomplete(self.run_backup(FAKE_TX_DROP="%s/uk" % DICT), "uk.lproj/Localizable.stringsdict")

    def test_a_failed_download(self):
        res = self.run_backup(FAKE_TX_FAIL_PULL_AFTER="xx_XX")
        self.assertEqual(res.returncode, 2, res.stdout + res.stderr)
        self.assertIn("BACKUP INCOMPLETE:", res.stdout)
        self.assertFalse(os.path.exists(os.path.join(self.root, self.new_backups()[0], "BACKUP_COMPLETE")))

    def test_a_locale_of_the_last_complete_backup_the_service_dropped(self):
        self.earlier_backup("2000-01-01-000000", ["en", "de", "pt"])
        self.assert_incomplete(self.run_backup(), "pt.lproj/Localizable.strings", "pt.lproj/Localizable.stringsdict")

    def test_only_the_last_complete_backup_counts(self):  # a failed attempt never sets the list
        self.earlier_backup("2000-01-01-000000", ["en", "de", "pt"])
        self.earlier_backup("2000-01-02-000000", ["en", "de", "fr"], complete=False)
        self.assert_incomplete(self.run_backup(), "pt.lproj/Localizable.strings", "pt.lproj/Localizable.stringsdict")

    def test_a_retired_locale_is_left_out(self):
        self.earlier_backup("2000-01-01-000000", ["en", "de", "pt", "uk"])
        self.write_retired("pt")
        self.assert_complete(self.run_backup())

    def test_a_retired_locale_back_on_the_service_is_checked_again(self):
        self.earlier_backup("2000-01-01-000000", ["en", "de", "pt"])
        self.write_retired("uk", "pt")
        self.assert_complete(self.run_backup())
        with open(os.path.join(self.root, "RETIRED_LOCALES")) as f:
            self.assertEqual(f.read(), "pt\n")

    def test_an_incomplete_backup_keeps_the_retired_list(self):
        self.write_retired("uk", "pt")
        self.run_backup(FAKE_REST_LANGUAGES=LANGUAGES + ",fr")
        with open(os.path.join(self.root, "RETIRED_LOCALES")) as f:
            self.assertEqual(f.read(), "uk\npt\n")

    def test_a_backup_folder_reached_through_a_link(self):  # the root may live on another volume
        elsewhere = os.path.join(self.tmp, "elsewhere")
        os.makedirs(elsewhere)
        self.earlier_backup("2000-01-01-000000", ["en", "de", "pt"], root=elsewhere)
        os.makedirs(self.env["HOME"], exist_ok=True)
        os.symlink(elsewhere, self.root)
        self.assert_incomplete(self.run_backup(), "pt.lproj/Localizable.strings", "pt.lproj/Localizable.stringsdict")

    def test_a_folder_that_cannot_be_listed_stops(self):
        os.makedirs(self.root)
        os.chmod(self.root, 0o300)  # writable, not listable
        self.addCleanup(os.chmod, self.root, 0o700)
        res = self.run_backup()
        self.assertEqual(res.returncode, 2, res.stdout + res.stderr)
        self.assertIn("error: PermissionError", res.stderr)
        self.assertEqual([c for c in self.calls() if c["argv"][0] == "pull"], [])

    def assert_lookup_stops(self, res):
        self.assertEqual(res.returncode, 2, res.stdout + res.stderr)
        self.assertIn("error: PermissionError", res.stderr)
        self.assertNotIn("BACKUP COMPLETE", res.stdout)
        for name in self.new_backups():
            self.assertFalse(os.path.exists(os.path.join(self.root, name, "BACKUP_COMPLETE")))

    def test_a_backup_folder_that_cannot_be_searched_stops(self):  # R186: a failed lookup is not an absent marker
        self.earlier_backup("2000-01-01-000000", ["en", "de", "pt"])
        self.earlier_backup("1999-01-01-000000", ["en", "de"])
        newest = os.path.join(self.root, "2000-01-01-000000")
        os.chmod(newest, 0o600)  # listed in the root, its files cannot be looked up
        self.addCleanup(os.chmod, newest, 0o700)
        self.assert_lookup_stops(self.run_backup())
        self.assertEqual([c for c in self.calls() if c["argv"][0] == "pull"], [])

    def test_another_folder_in_the_root_is_left_alone(self):  # the root of a volume holds folders nobody may search
        self.earlier_backup("2000-01-01-000000", ["en", "de", "pt"])
        for name in (".Trashes", "notes", "2000-01-02-000000-old", "\u0662\u0660\u0662\u0666-12-07-143000"):
            os.makedirs(os.path.join(self.root, name))
            os.chmod(os.path.join(self.root, name), 0o000)
            self.addCleanup(os.chmod, os.path.join(self.root, name), 0o700)
        self.assert_incomplete(self.run_backup(), "pt.lproj/Localizable.strings", "pt.lproj/Localizable.stringsdict")

    def test_a_first_backup_beside_other_folders_completes(self):
        os.makedirs(os.path.join(self.root, ".Trashes"))
        os.chmod(os.path.join(self.root, ".Trashes"), 0o000)
        self.addCleanup(os.chmod, os.path.join(self.root, ".Trashes"), 0o700)
        self.assert_complete(self.run_backup())

    def test_a_locale_folder_that_cannot_be_looked_up_stops(self):  # R186: a failed lookup is not an absent locale
        self.earlier_backup("2000-01-01-000000", ["en", "de"])
        locked = os.path.join(self.tmp, "locked")
        os.makedirs(os.path.join(locked, "pt.lproj"))
        os.symlink(os.path.join(locked, "pt.lproj"), os.path.join(self.root, "2000-01-01-000000", "pt.lproj"))
        os.chmod(locked, 0o000)
        self.addCleanup(os.chmod, locked, 0o700)
        self.assert_lookup_stops(self.run_backup())

    def test_the_retired_list_is_written_through_no_prepared_name(self):  # R187: a link at the old staging name
        outside = os.path.join(self.tmp, "outside")
        with open(outside, "w") as f:
            f.write("keep\n")
        self.write_retired("uk", "pt")
        os.symlink(outside, os.path.join(self.root, "RETIRED_LOCALES.new"))
        self.assert_complete(self.run_backup())
        with open(outside) as f:
            self.assertEqual(f.read(), "keep\n")
        with open(os.path.join(self.root, "RETIRED_LOCALES")) as f:
            self.assertEqual(f.read(), "pt\n")
        self.assertEqual(sorted(n for n in os.listdir(self.root) if n.startswith("RETIRED_LOCALES")),
                         ["RETIRED_LOCALES", "RETIRED_LOCALES.new"])  # no staged file left behind

    def test_a_shipped_locale_the_service_does_not_list_is_local_only(self):
        res = self.run_backup(FAKE_REST_LANGUAGES="en,de,xx_XX")
        self.assertIn("LOCAL ONLY: uk\n", res.stdout)
        self.assert_complete(res)

    def test_a_service_listing_every_shipped_locale_prints_no_local_only(self):
        self.assertNotIn("LOCAL ONLY", self.run_backup().stdout)

    def test_a_credential_file_replaced_during_the_backup_stops_it(self):  # the inventory and downloads: one service
        res = self.run_backup(FAKE_TX_WRITE_RC_AT="3", FAKE_TX_WRITE_RC="[https://app.transifex.com]\nrest_hostname = https://other.invalid\ntoken = other\n")
        self.assertEqual((res.returncode, res.stderr), (2, "error: ~/.transifexrc changed during the run; run "
                                                            "again\n"))
        for name in self.new_backups():
            self.assertFalse(os.path.exists(os.path.join(self.root, name, "BACKUP_COMPLETE")))

    def test_tx_hostname_stops_before_the_service(self):
        res = self.run_backup(TX_HOSTNAME="https://elsewhere.invalid")
        self.assertEqual((res.returncode, res.stderr), (2, "error: TX_HOSTNAME is set: unset it\n"))
        self.assertEqual(self.calls(), [])

    def test_a_refused_token_stops_before_any_download(self):
        res = self.run_backup(FAKE_TX_REFUSE="1")
        self.assertEqual((res.returncode, res.stderr), (2, "error: the service's languages could not be read\n"))
        self.assertNotIn("secret", res.stdout + res.stderr)
        self.assertEqual([c for c in self.calls() if c["argv"][0] == "pull"], [])

    def test_a_resource_the_service_does_not_find_stops(self):
        res = self.run_backup(FAKE_TX_NO_RESOURCE="1")
        self.assertEqual((res.returncode, res.stderr), (2, "error: the service refused access; nothing changed\n"))
        self.assertFalse(os.path.exists(os.path.join(self.root, self.new_backups()[0], "BACKUP_COMPLETE")))

    def test_unreadable_languages_stop_before_any_download(self):
        res = self.run_backup(FAKE_REST_LANGUAGES="500")
        self.assertEqual((res.returncode, res.stderr), (2, "error: the service's languages could not be read\n"))
        self.assertEqual([c for c in self.calls() if c["argv"][0] == "pull"], [])
        self.assertEqual(self.new_backups(), [])
