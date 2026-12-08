"""Tests for the zero-loss check, release mode (contract: scripts/localization/ZERO_LOSS_CHECK.md).

Same temporary repository as test_zero_loss_check.py. setUp additionally runs a passing pre-merge run
with --write-key-map, so the key map the release run reads is the one the pre-merge mode wrote.
Release mode is run with no derived data at all.

After a translation pull (docs/features/translation-sync, AC-13): once a commit at HEAD holds
scripts/localization/LAST_TRANSLATION_PULL.md, the reference is the Catalog at that commit, key by key,
and the header reads `baseline: <12-hex> (last translation pull)`; a shallow clone that cut that
commit off cannot run (exit 2).
"""
import json
import os
import shutil
import subprocess
import sys
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from test_zero_loss_check import (  # noqa: E402
    CATALOG, KEY_MAP, ZeroLossCase, finding_fields, fixture)

RECORD = "scripts/localization/LAST_TRANSLATION_PULL.md"


class ReleaseCase(ZeroLossCase):
    def setUp(self):
        super().setUp()
        res = self.run_cli("--write-key-map")
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.map_path = os.path.join(self.repo, KEY_MAP)
        shutil.rmtree(self.derived)  # release mode never needs .stringsdata

    def read_map(self):
        with open(self.map_path, encoding="utf-8") as f:
            return json.load(f)

    def write_map(self, data):
        with open(self.map_path, "w", encoding="utf-8") as f:
            json.dump(data, f, indent=2, sort_keys=True, ensure_ascii=False)

    def release(self, *args):
        return self.run_cli("--release", *args)


class ReleasePassTests(ReleaseCase):
    def test_pass_report_is_byte_for_byte_the_golden(self):
        res = self.release()
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        golden = fixture("golden", "release_pass_report.txt").replace("{BASELINE12}", self.baseline[:12])
        self.assertEqual(res.stdout, golden)
        self.assertEqual(res.stderr, "")

    def test_pass_with_the_golden_key_map(self):
        self.write_map(json.loads(fixture("golden", "key_map.json").replace("{BASELINE40}", self.baseline)))
        res = self.release()
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertIn("mode: release", res.stdout)

    def test_release_does_not_write_the_key_map(self):
        with open(self.map_path, "rb") as f:
            before = f.read()
        self.release()
        with open(self.map_path, "rb") as f:
            self.assertEqual(f.read(), before)

    def test_new_lookup_after_the_move_does_not_matter(self):
        # a key the Baseline never had, added to the Catalog after the map was written
        self.cat["strings"]["Brand new"] = {"localizations": {"en": {"stringUnit": {"state": "translated", "value": "New"}}}}
        self.install_catalog()
        res = self.release()
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)


class ReleaseFindingTests(ReleaseCase):
    def test_translation_changed_after_the_map_is_a_key_finding(self):
        self.cat["strings"]["Hello"]["localizations"]["de"]["stringUnit"]["value"] = "Hallo!"
        self.install_catalog()
        res = self.release()
        self.assert_fails_with(res, 1)
        kind, where, f = finding_fields(self.findings(res)[0])
        self.assertEqual((kind, where), ("key", None))
        self.assertEqual((f["baseline_key"], f["current_key"], f["locale"]), ("Hello", "Hello", "de"))
        self.assertEqual((f["expected"], f["actual"]), ("Hallo", "Hallo!"))
        self.assertEqual(self.row(res, "de"), (5, 4))
        self.assertIn("locale       keys     same", res.stdout)

    def test_moved_key_changed_after_the_map_names_both_keys(self):
        self.cat["strings"]["Sample %lld items"]["localizations"]["de"]["stringUnit"]["value"] = "Muster %lld Elemente"
        self.install_catalog()
        res = self.release()
        self.assert_fails_with(res, 1)
        kind, _, f = finding_fields(self.findings(res)[0])
        self.assertEqual(kind, "key")
        self.assertEqual((f["baseline_key"], f["current_key"]), ("Sample %d items", "Sample %lld items"))
        self.assertEqual(f["expected"], self.fmt("de", "Sample %d items"))

    def test_baseline_key_mapped_to_two_current_keys_checks_each(self):
        entry = json.loads(json.dumps(self.cat["strings"]["Hello"]))
        self.cat["strings"]["Hello again"] = entry
        self.install_catalog()
        data = self.read_map()
        data["keys"]["Hello"] = ["Hello", "Hello again"]
        self.write_map(data)
        res = self.release()
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        entry["localizations"]["de"]["stringUnit"]["value"] = "Hallo zwei"
        self.install_catalog()
        res = self.release()
        self.assert_fails_with(res, 1)
        _, _, f = finding_fields(self.findings(res)[0])
        self.assertEqual((f["baseline_key"], f["current_key"], f["locale"]), ("Hello", "Hello again", "de"))
        self.assertEqual((f["expected"], f["actual"]), ("Hallo", "Hallo zwei"))

    def test_unused_entry_loss_is_found_in_release_mode(self):
        del self.cat["strings"]["Unused thing"]["localizations"]["de"]
        self.install_catalog()
        res = self.release()
        self.assert_fails_with(res, 1)
        self.assertEqual(self.findings(res)[0], 'FAIL unused key="Unused thing" locale=de')

    def unmapped_loses_de(self, state):
        # PP4: a Baseline key kept as is but outside the key map, no longer `stale`
        entry = self.cat["strings"]["Unused thing"]
        if state:
            entry["extractionState"] = state
        else:
            entry.pop("extractionState", None)
        del entry["localizations"]["de"]
        self.install_catalog()
        return self.release()

    def test_a_manual_entry_outside_the_key_map_that_lost_a_translation_is_found(self):
        res = self.unmapped_loses_de("manual")
        self.assert_fails_with(res, 1)
        self.assertEqual(self.findings(res), ['FAIL unmapped key="Unused thing" locale=de'])
        self.assertIn("unmapped entries: 1 checked, 1 with lost translations", res.stdout)

    def test_a_reactivated_entry_outside_the_key_map_that_lost_a_translation_is_found(self):
        res = self.unmapped_loses_de(None)
        self.assert_fails_with(res, 1)
        self.assertEqual(self.findings(res), ['FAIL unmapped key="Unused thing" locale=de'])

    def test_watch_file_change_is_found_in_release_mode(self):
        self.write("WatchApp/de.lproj/Interface.strings", '"title" = "Uhr 2";\n')
        self.commit("later change")  # a check that reads HEAD instead of the Baseline finds nothing
        res = self.release()
        self.assert_fails_with(res, 1)
        self.assertEqual(self.findings(res)[0], "FAIL watch WatchApp/de.lproj/Interface.strings")

    def test_missing_key_is_found_in_release_mode(self):
        del self.cat["strings"]["Send"]
        self.install_catalog()
        res = self.release()
        self.assertEqual(res.returncode, 1, res.stdout + res.stderr)
        self.assertIn('FAIL missing-key baseline_key="Send"', res.stdout)


class ReleaseBaselineDefectTests(ReleaseCase):
    OVERLAY = "overlay_crash"

    def test_wrong_type_baseline_translation_is_left_out_not_a_key_finding(self):
        res = self.release()
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertEqual(self.findings(res), [])
        self.assertEqual(self.row(res, "de"), (4, 4))
        self.assertIn("baseline defects: 1 left out", res.stdout.splitlines())
        self.assertIn('DEFECT baseline_key="Sample %d items" locale=de translation="%@ in %d Läden"',
                      res.stdout.splitlines())


class ReleaseCannotRunTests(ReleaseCase):
    def test_missing_key_map(self):
        os.remove(self.map_path)
        self.assert_cannot_run(self.release(), "key map")

    def test_a_missing_key_map_with_a_moved_aside_file_names_it(self):
        aside = self.moved_aside(KEY_MAP)
        self.assert_cannot_run(self.release(), aside)

    def test_a_catalog_another_process_is_publishing_is_waited_for(self):
        with self.publication_in_progress(CATALOG):
            res = self.release()
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)

    def test_a_key_map_another_process_is_publishing_is_waited_for(self):
        with self.publication_in_progress(KEY_MAP):
            res = self.release()
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)

    def test_a_missing_catalog_with_a_moved_aside_file_names_it(self):
        aside = self.moved_aside(CATALOG)
        self.assert_cannot_run(self.release(), aside)

    def test_unreadable_key_map(self):
        with open(self.map_path, "w") as f:
            f.write("{not json")
        self.assert_cannot_run(self.release(), "key map")

    def test_baseline_commit_not_in_the_repository(self):
        data = self.read_map()
        data["baseline"] = "0" * 40
        self.write_map(data)
        self.assert_cannot_run(self.release(), "baseline")

    def test_refused_flags(self):
        for flags in (["--baseline", self.baseline], ["--derived-data", self.derived], ["--write-key-map"]):
            with self.subTest(flags=flags):
                self.assert_cannot_run(self.release(*flags), "release")


class ReleaseAfterAPullTests(ReleaseCase):
    def pull(self, value="Hallo Welt"):
        """A translation pull that changed the wording of "Hello" in de, committed with its record."""
        self.cat["strings"]["Hello"]["localizations"]["de"]["stringUnit"]["value"] = value
        self.install_catalog()
        self.write(RECORD, "# Last translation pull\n")
        return self.commit("translation pull")

    def test_the_pulled_wording_passes(self):
        sha = self.pull()
        res = self.release()
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertIn("baseline: %s (last translation pull)" % sha[:12], res.stdout)
        self.assertEqual(self.findings(res), [])

    def test_without_the_record_the_pulled_wording_is_a_finding(self):
        self.cat["strings"]["Hello"]["localizations"]["de"]["stringUnit"]["value"] = "Hallo Welt"
        self.install_catalog()
        self.write(RECORD, "# Last translation pull\n")  # written, not committed: does not count
        res = self.release()
        self.assert_fails_with(res, 1)
        self.assertIn("(key map)", res.stdout)

    def test_a_later_wording_change_no_pull_brought_is_a_key_finding(self):
        self.pull()
        self.cat["strings"]["Hello"]["localizations"]["de"]["stringUnit"]["value"] = "Servus"
        self.install_catalog()
        self.commit("later change")
        res = self.release()
        self.assert_fails_with(res, 1)
        kind, where, f = finding_fields(self.findings(res)[0])
        self.assertEqual((kind, f["baseline_key"], f["current_key"], f["locale"]), ("key", "Hello", "Hello", "de"))
        self.assertEqual((f["expected"], f["actual"]), ("Hallo Welt", "Servus"))

    def test_a_counted_phrase_changed_after_the_pull_is_a_key_finding(self):
        self.pull()
        counted = [k for k, e in self.cat["strings"].items()
                   if "variations" in e["localizations"].get("de", {})]
        self.assertTrue(counted)
        key = counted[0]
        forms = self.cat["strings"][key]["localizations"]["de"]["variations"]["plural"]
        forms["other"]["stringUnit"]["value"] += " (neu)"
        self.install_catalog()
        self.commit("later change")
        res = self.release()
        self.assertEqual(res.returncode, 1, res.stdout + res.stderr)
        keys = [finding_fields(line)[2] for line in self.findings(res)]
        self.assertIn((key, key, "de"), [(f["baseline_key"], f["current_key"], f["locale"]) for f in keys])

    def test_english_that_was_the_key_changed_after_the_pull_is_a_key_finding(self):  # R161, FQ7
        self.cat["strings"]["Cancel purchase"] = {"localizations": {}}
        self.pull()
        res = self.release()
        self.assertEqual((res.returncode, self.findings(res)), (0, []), res.stdout + res.stderr)
        self.cat["strings"]["Cancel purchase"]["localizations"]["en"] = {
            "stringUnit": {"state": "translated", "value": "Stop the purchase"}}
        self.install_catalog()
        self.commit("later change")
        res = self.release()
        self.assert_fails_with(res, 1)
        found = [finding_fields(line)[2] for line in self.findings(res)]
        self.assertIn(("Cancel purchase", "en", "Cancel purchase", "Stop the purchase"),
                      [(f["baseline_key"], f["locale"], f["expected"], f["actual"]) for f in found])

    def test_every_other_check_compares_with_the_pull(self):  # AC-13
        # The pull's commit holds what the Baseline does not, so a check that still reads the Baseline finds nothing.
        interface = os.path.join(self.repo, "WatchApp/de.lproj/Interface.strings")
        with open(interface, encoding="utf-8") as f:
            at_baseline = f.read()

        def missing(): del self.cat["strings"]["Pulled"]
        def unused(): del self.cat["strings"]["Pulled unused"]["localizations"]["de"]

        def unmapped():
            self.cat["strings"]["Pulled unused"]["extractionState"] = "manual"
            unused()

        def watch(): self.write("WatchApp/de.lproj/Interface.strings", at_baseline)

        def entry(text):
            return {"localizations": {l: {"stringUnit": {"state": "translated", "value": text}} for l in ("en", "de")}}
        self.cat["strings"]["Pulled"] = entry("Pulled")
        self.cat["strings"]["Pulled unused"] = dict(entry("Pulled unused"), extractionState="stale")
        self.write("WatchApp/de.lproj/Interface.strings", '"title" = "Uhr 2";\n')
        self.pull()
        res = self.release()
        self.assertEqual((res.returncode, self.findings(res)), (0, []), res.stdout + res.stderr)
        pulled = json.dumps(self.cat)
        for change, finding in ((missing, 'FAIL missing-key baseline_key="Pulled"'),
                                (unused, 'FAIL unused key="Pulled unused" locale=de'),
                                (unmapped, 'FAIL unmapped key="Pulled unused" locale=de'),
                                (watch, "FAIL watch WatchApp/de.lproj/Interface.strings")):
            with self.subTest(change=change.__name__):
                self.cat = json.loads(pulled)
                change()
                self.install_catalog()
                self.commit("later change")  # a check that reads HEAD instead of the pull's commit finds nothing
                res = self.release()
                self.assertEqual(res.returncode, 1, res.stdout + res.stderr)
                self.assertTrue([line for line in self.findings(res) if line.startswith(finding)], res.stdout)

    def test_a_shallow_clone_that_cut_the_pull_off_cannot_run(self):
        self.pull()
        self.write("other.txt", "x\n")
        self.commit("later")
        clone = os.path.join(self.tmp, "clone")
        subprocess.run(["git", "clone", "-q", "--depth", "1", "--branch", "work", "file://" + self.repo, clone],
                       check=True, capture_output=True)
        res = self.run_cli("--release", cwd=clone)
        self.assertEqual(res.returncode, 2, res.stdout + res.stderr)
        self.assertEqual(res.stderr, "error: shallow clone, the last translation pull's commit cannot be found; "
                                     "fetch the full history\n")
        self.assertEqual(res.stdout, "")


if __name__ == "__main__":
    unittest.main()
