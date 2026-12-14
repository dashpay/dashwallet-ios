"""Tests for the plural-form fixture generator's reference after a translation pull (docs/features/
translation-sync; AC-13).

Run from the repository root:

    python3 -m unittest discover -s scripts/localization/tests -p 'test_*.py'

API under test (scripts/localization/baseline_plural_forms.py):

  build_fixture(source, locales)       the fixture dict from a source:
      BaselineSource(repo)             the Baseline lists at the key map's commit, through the key map
                                       (today's fixture);
      CatalogSource(catalog, key_map)    a Catalog, key by key (identity): `baseline_key` = `key`,
                                       `baseline` = the pull record's path; a key the String Catalog
                                       move turned into an interpolation (a key map target) stays
                                       `interpolated`.
  fixture_text(fixture)                the file's text.
  fixture_text_from_catalog(catalog, key_map, locales)
                                       the fixture text of a pull's Catalog.
  main()                               no pull record at HEAD: the Baseline, as today; a record: the
                                       Catalog at its commit; a shallow clone: exit 2 with
                                       "error: shallow clone, …".
"""
import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
LOCALIZATION_DIR = os.path.dirname(HERE)
REPO_ROOT = os.path.dirname(os.path.dirname(LOCALIZATION_DIR))
sys.path.insert(0, LOCALIZATION_DIR)

import baseline_plural_forms as bpf  # noqa: E402
import pull_record  # noqa: E402


def unit(value):
    return {"stringUnit": {"state": "translated", "value": value}}


def plural(**forms):
    return {"variations": {"plural": {c: unit(v) for c, v in forms.items()}}}


CATALOG = {"sourceLanguage": "en", "version": "1.0", "strings": {
    "%lld words": {"localizations": {
        "en": plural(one="%lld word", other="%lld words"),
        "de": plural(one="%lld Wort", other="%lld Wörter"),
        "uk": plural(one="%lld слово", few="%lld слова", many="%lld слів", other="%lld слова")}},
    "%d ATM(s) in %@": {"localizations": {
        "en": plural(one="%1$d ATM in %2$@", other="%1$d ATMs in %2$@"),
        "de": unit("%1$d Geldautomaten in %2$@")}},
    "Sample title": {"localizations": {"en": unit("Sample title"), "de": unit("Beispieltitel")}},
}}


class CatalogSourceTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.fixture = bpf.build_fixture(bpf.CatalogSource(CATALOG, bpf.zl.load_key_map(REPO_ROOT)[1]), ["de", "uk"])
        cls.phrases = {p["key"]: p for p in cls.fixture["phrases"]}

    def test_baseline_names_the_pull_record(self):
        self.assertEqual(self.fixture["baseline"], pull_record.RECORD)

    def test_identity_keys(self):
        self.assertEqual(set(self.phrases), {"%lld words", "%d ATM(s) in %@"})
        for key, phrase in self.phrases.items():
            self.assertEqual(phrase["baseline_key"], key)

    def test_interpolated_follows_the_key_map(self):
        self.assertTrue(self.phrases["%lld words"]["interpolated"])
        self.assertEqual(self.phrases["%lld words"]["types"], ["int"])
        self.assertFalse(self.phrases["%d ATM(s) in %@"]["interpolated"])
        self.assertEqual(self.phrases["%d ATM(s) in %@"]["types"], ["int", "string"])

    def test_forms_come_from_the_catalog(self):
        forms = self.phrases["%lld words"]["forms"]
        self.assertEqual(forms["de"][:3], ["0 Wörter", "1 Wort", "2 Wörter"])
        self.assertEqual(forms["uk"][:5], ["0 слів", "1 слово", "2 слова", "4 слова", "5 слів"])
        self.assertEqual(self.phrases["%d ATM(s) in %@"]["forms"]["de"][1], "1 Geldautomaten in ‹a2›")

    def test_variant_keys_from_the_catalog(self):
        self.assertEqual(self.fixture["variant_keys"]["de"], ["%lld words"])
        self.assertEqual(self.fixture["variant_keys"]["uk"], ["%lld words"])

    def test_fields_and_counts(self):
        self.assertEqual(sorted(self.fixture), ["baseline", "counts", "defects", "locales", "phrases", "variant_keys"])
        self.assertEqual(self.fixture["counts"], [0, 1, 2, 4, 5, 21, 101, 1000000])
        self.assertEqual(self.fixture["locales"], ["de", "uk"])


class BaselineSourceTests(unittest.TestCase):
    def test_no_record_gives_todays_fixture_byte_for_byte(self):
        try:
            if pull_record.record_commit(REPO_ROOT) is not None:
                self.skipTest("a pull is recorded on this branch")
        except pull_record.ShallowClone:
            self.skipTest("the checkout is too shallow to find the pull record's commit")
        with open(os.path.join(REPO_ROOT, "scripts", "localization", "zero_loss_key_map.json"), encoding="utf-8") as f:
            rev = json.load(f)["baseline"]
        if subprocess.run(["git", "-C", REPO_ROOT, "cat-file", "-e", rev + "^{commit}"]).returncode != 0:
            self.skipTest("the Baseline commit is not in this checkout (a shallow clone)")
        locales, _ = bpf.compiled_locales(REPO_ROOT)
        text = bpf.fixture_text(bpf.build_fixture(bpf.BaselineSource(REPO_ROOT), locales))
        with open(os.path.join(REPO_ROOT, bpf.OUT), encoding="utf-8") as f:
            self.assertEqual(text, f.read())


class CatalogFixtureTests(unittest.TestCase):
    def test_fixture_text_from_catalog(self):
        fixture = json.loads(bpf.fixture_text_from_catalog(CATALOG, bpf.zl.load_key_map(REPO_ROOT)[1], ["de", "uk"]))
        self.assertEqual(fixture["baseline"], pull_record.RECORD)
        self.assertEqual(fixture["locales"], ["de", "uk"])


class MainTests(unittest.TestCase):
    def test_a_recorded_pull_gives_the_fixture_of_the_catalog_at_its_commit(self):  # AC-13
        tmp = tempfile.mkdtemp(prefix="plural-fixture-main-")
        self.addCleanup(shutil.rmtree, tmp)
        repo = os.path.realpath(tmp)
        shutil.copytree(LOCALIZATION_DIR, os.path.join(repo, "scripts", "localization"),
                        ignore=shutil.ignore_patterns("tests", "fixtures", "__pycache__"))
        os.makedirs(os.path.dirname(os.path.join(repo, bpf.PROJECT)))
        shutil.copyfile(os.path.join(REPO_ROOT, bpf.PROJECT), os.path.join(repo, bpf.PROJECT))
        os.makedirs(os.path.dirname(os.path.join(repo, bpf.OUT)))
        catalog = os.path.join(repo, pull_record.CATALOG)
        os.makedirs(os.path.dirname(catalog), exist_ok=True)

        def git(*args):
            return subprocess.run(["git", "-C", repo, "-c", "user.email=t@example.com", "-c", "user.name=T"] + list(args),
                                  check=True, capture_output=True, text=True).stdout.strip()

        def write(path, text):
            with open(path, "w", encoding="utf-8") as f:
                f.write(text)
        write(catalog, json.dumps(CATALOG))
        write(os.path.join(repo, pull_record.RECORD), "# Last translation pull\n")
        git("init", "-q")
        git("add", "-A")
        git("commit", "-q", "-m", "pull")
        sha = git("rev-parse", "HEAD")
        write(catalog, json.dumps(CATALOG).replace("Wort", "Anders"))
        git("commit", "-q", "-am", "a later change of the Catalog")
        res = subprocess.run([sys.executable, os.path.join(repo, "scripts", "localization", "baseline_plural_forms.py")],
                             cwd=repo, capture_output=True, text=True)
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertIn("last translation pull %s" % sha[:12], res.stdout)
        with open(os.path.join(repo, bpf.OUT), encoding="utf-8") as f:
            self.assertEqual(f.read(), bpf.fixture_text_from_catalog(
                CATALOG, bpf.zl.load_key_map(repo)[1], bpf.compiled_locales(repo)[0]))
        closed = subprocess.run(["/bin/sh", "-c", 'exec "$@" >&-', "sh", sys.executable,
                                 os.path.join(repo, "scripts", "localization", "baseline_plural_forms.py")],
                                cwd=repo, capture_output=True)  # a lost report changes no exit code
        self.assertEqual((closed.returncode, closed.stderr), (0, b""))


class ShallowCloneTests(unittest.TestCase):
    def test_shallow_clone_exits_2(self):
        tmp = tempfile.mkdtemp(prefix="plural-fixture-shallow-")
        try:
            src = os.path.join(tmp, "src")
            os.makedirs(src)
            subprocess.run(["git", "-C", src, "init", "-q"], check=True)
            for i in range(2):
                with open(os.path.join(src, "f.txt"), "w") as f:
                    f.write(str(i))
                subprocess.run(["git", "-C", src, "add", "-A"], check=True)
                subprocess.run(["git", "-C", src, "-c", "user.email=t@example.com", "-c", "user.name=T",
                                "commit", "-q", "-m", str(i)], check=True)
            os.makedirs(os.path.join(src, "scripts", "localization"))
            with open(os.path.join(src, pull_record.RECORD), "w") as f:
                f.write("# Last translation pull\n")
            subprocess.run(["git", "-C", src, "add", "-A"], check=True)
            subprocess.run(["git", "-C", src, "-c", "user.email=t@example.com", "-c", "user.name=T",
                            "commit", "-q", "-m", "pull"], check=True)
            with open(os.path.join(src, "f.txt"), "w") as f:
                f.write("later")
            subprocess.run(["git", "-C", src, "-c", "user.email=t@example.com", "-c", "user.name=T",
                            "commit", "-q", "-am", "later"], check=True)
            clone = os.path.join(tmp, "clone")
            subprocess.run(["git", "clone", "-q", "--depth", "1", "file://" + src, clone], check=True,
                           capture_output=True)
            res = subprocess.run([sys.executable, os.path.join(LOCALIZATION_DIR, "baseline_plural_forms.py")],
                                 cwd=clone, capture_output=True, text=True)
            self.assertEqual(res.returncode, 2)
            self.assertEqual(res.stderr.strip(), "error: " + pull_record.SHALLOW_MESSAGE)
            self.assertFalse(os.path.exists(os.path.join(clone, bpf.OUT)))
        finally:
            shutil.rmtree(tmp)


if __name__ == "__main__":
    unittest.main()
