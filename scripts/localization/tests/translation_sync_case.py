"""Shared setup of the translation sync command tests (test_translation_sync_pull.py and
test_translation_sync_push.py): a temporary git checkout with a small Catalog, a key map and a project
file, and a fake translation service: the fake `tx` (fixtures/translation_sync/fake_tx/) serves downloads, the fake
REST API (fixtures/translation_sync/fake_rest.py) takes uploads, both from one folder; HOME is a folder whose
~/.transifexrc points the upload at the fake REST API.
The command runs as a subprocess from the checkout, exactly as a Developer runs it.
"""
import json
import os
import re
import plistlib
import shutil
import subprocess
import sys
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
LOCALIZATION_DIR = os.path.dirname(HERE)
SCRIPT = os.path.join(LOCALIZATION_DIR, "translation_sync.py")
FAKE_TX_DIR = os.path.join(LOCALIZATION_DIR, "fixtures", "translation_sync", "fake_tx")
sys.path.insert(0, LOCALIZATION_DIR)
sys.path.insert(0, os.path.dirname(FAKE_TX_DIR))

import catalog_io  # noqa: E402
import fake_rest  # noqa: E402

CATALOG = "DashWallet/Localizable.xcstrings"
RECORD = "scripts/localization/LAST_TRANSLATION_PULL.md"
FIXTURE = "DashWalletTests/Localization/BaselinePluralForms.json"
KEY_MAP = "scripts/localization/zero_loss_key_map.json"
STRINGS = "app-localizable-strings"
DICT = "app-localizable-strings-dict"


def unit(value):
    return {"stringUnit": {"state": "translated", "value": value}}


def plural(**forms):
    return {"variations": {"plural": {c: unit(v) for c, v in forms.items()}}}


def catalog_fixture():
    return {"sourceLanguage": "en", "version": "1.0", "strings": {
        "Sample title": {"localizations": {"en": unit("Sample title"), "de": unit("Alter Titel"),
                                           "uk": unit("Sample title"), "zh-Hans": unit("旧标题")}},
        "%lld words": {"localizations": {"en": plural(one="%lld word", other="%lld words"),
                                         "de": plural(one="%lld word", other="%lld words")}},
        "Kept text": {"localizations": {"en": unit("Kept text"), "de": unit("Behalten")}},
        "Bad %@": {"localizations": {"en": unit("Bad %@"), "de": unit("Schlecht %@")}},
        "Unused thing": {"extractionState": "stale",
                         "localizations": {"en": unit("Unused thing"), "de": unit("Unbenutzt")}},
    }}


def strings_escape(text):
    """`text` as a quoted string of a .strings list holds it, escaped as the upload set escapes it."""
    return text.replace("\\", "\\\\").replace('"', '\\"').replace("\n", "\\n").replace("\t", "\\t").replace("\r", "\\r")


def strings_bytes(entries):
    return "".join('"%s" = "%s";\n' % (strings_escape(k), strings_escape(v)) for k, v in entries.items()).encode("utf-16")


def stringsdict_bytes(entries):
    """{key: (format, {category: text})} -> a .stringsdict with one variable `count`."""
    plist = {}
    for key, (fmt, forms) in entries.items():
        body = {"NSStringFormatSpecTypeKey": "NSStringPluralRuleType", "NSStringFormatValueTypeKey": "d"}
        body.update(forms)
        plist[key] = {"NSStringLocalizedFormatKey": fmt, "count": body}
    return plistlib.dumps(plist)


SERVICE = {
    "en": ({"Sample title": "Sample title", "Kept text": "Kept text", "Bad %@": "Bad %@",
            "Unused thing": "Unused thing"},
           {"%d words": ("%#@count@", {"one": "%d word", "other": "%d words"})}),
    "de": ({"Sample title": "Beispieltitel", "Bad %@": "Schlecht", "Unused thing": "Neu"},
           {"%d words": ("%#@count@", {"one": "%d Wort", "other": "%d Wörter"})}),
    "uk": ({"Sample title": "Зразок заголовка"},
           {"%d words": ("%#@count@", {"one": "%d слово", "few": "%d слова", "many": "%d слів",
                                       "other": "%d слова"})}),
    "xx_XX": ({"Sample title": "Xx"}, {}),
}

PROJECT_FILE = """// fixture project
\t\t\t\tXCSTRINGS_LANGUAGES_TO_COMPILE = (
\t\t\t\t\tde,
\t\t\t\t\ten,
\t\t\t\t\tuk,
\t\t\t\t);
"""


def git(repo, *args):
    return subprocess.run(["git", "-C", repo] + list(args), check=True, capture_output=True,
                          text=True).stdout.strip()


class TranslationSyncCase(unittest.TestCase):
    def setUp(self):
        self.tmp = os.path.realpath(tempfile.mkdtemp(prefix="translation-sync-test-"))
        self.addCleanup(shutil.rmtree, self.tmp, ignore_errors=True)
        self.repo = os.path.join(self.tmp, "repo")
        os.makedirs(self.repo)
        git(self.repo, "init", "-q", "-b", "develop")
        git(self.repo, "config", "user.email", "test@example.invalid")
        git(self.repo, "config", "user.name", "Test")
        git(self.repo, "config", "commit.gpgsign", "false")
        self.install_catalog(catalog_fixture())
        self.write(KEY_MAP, json.dumps({"baseline": "0" * 40, "keys": {
            "%d words": ["%lld words"], "Sample title": ["Sample title"], "Kept text": ["Kept text"],
            "Bad %@": ["Bad %@"], "Unused thing": ["Unused thing"]}}, indent=2, sort_keys=True) + "\n")
        self.write("DashWallet.xcodeproj/project.pbxproj", PROJECT_FILE)
        self.commit("start")
        self.serve = os.path.join(self.tmp, "serve")
        for lang, (plain, counted) in SERVICE.items():
            self.serve_lists(lang, plain, counted)
        self.log = os.path.join(self.tmp, "tx-calls.jsonl")
        self.env = {k: v for k, v in os.environ.items() if not k.startswith(("FAKE_TX_", "FAKE_REST_"))
                    and k != "TX_TOKEN"}
        self.env["PATH"] = FAKE_TX_DIR + os.pathsep + self.env["PATH"]
        self.env["FAKE_TX_LOG"] = self.log
        self.env["FAKE_TX_SERVE"] = self.serve
        self.rest = fake_rest.FakeRest(self.env)
        self.addCleanup(self.rest.stop)
        self.env["HOME"] = os.path.join(self.tmp, "home")
        self.write_transifexrc("[https://www.transifex.com]\nrest_hostname = %s\ntoken = %s\n"
                               % (self.rest.url, fake_rest.TOKEN))

    def write_transifexrc(self, text):
        os.makedirs(self.env["HOME"], exist_ok=True)
        with open(os.path.join(self.env["HOME"], ".transifexrc"), "w", encoding="utf-8") as f:
            f.write(text)

    def take_env(self):
        """os.environ becomes self.env, so an in-process run sees no FAKE_TX_* the test did not set; the caller
        restores it."""
        os.environ.clear()
        os.environ.update(self.env)
        self.rest.env = os.environ

    def path(self, rel):
        return os.path.join(self.repo, rel)

    def write(self, rel, text):
        os.makedirs(os.path.dirname(self.path(rel)), exist_ok=True)
        with open(self.path(rel), "w", encoding="utf-8") as f:
            f.write(text)

    def read(self, rel):
        return catalog_io.read_bytes(self.path(rel))

    def install_catalog(self, catalog):
        os.makedirs(os.path.dirname(self.path(CATALOG)), exist_ok=True)
        catalog_io.write_catalog(self.path(CATALOG), catalog)

    def catalog(self):
        with open(self.path(CATALOG), encoding="utf-8") as f:
            return json.load(f)

    def commit(self, message):
        git(self.repo, "add", "-A")
        git(self.repo, "commit", "-q", "-m", message)
        return git(self.repo, "rev-parse", "HEAD")

    def serve_lists(self, lang, plain, counted):
        for resource, name, data in ((STRINGS, "Localizable.strings", strings_bytes(plain)),
                                     (DICT, "Localizable.stringsdict", stringsdict_bytes(counted))):
            folder = os.path.join(self.serve, resource, lang + ".lproj")
            os.makedirs(folder, exist_ok=True)
            with open(os.path.join(folder, name), "wb") as f:
                f.write(data)

    def served(self, resource, lang="en"):
        name = "Localizable.strings" if resource == STRINGS else "Localizable.stringsdict"
        with open(os.path.join(self.serve, resource, lang + ".lproj", name), "rb") as f:
            return f.read()

    def run_sync(self, *args, **env):
        full = dict(self.env)
        full.update(env)
        earlier = len(self.calls())
        self.rest.env = full
        res = subprocess.run([sys.executable, SCRIPT] + list(args), cwd=self.repo, capture_output=True,
                             text=True, encoding="utf-8", env=full)
        if args == ("push",):
            self.assert_uploaded(earlier, res.returncode, res.stderr)
        return res

    def assert_uploaded(self, earlier, code, err):
        """Every resource a push run says it uploaded was submitted since the call `earlier`: both for a
        finished push, else those its message names."""
        pushed = list(dict.fromkeys(c["argv"][1] for c in self.calls()[earlier:] if c["argv"][0] == "upload"))
        if code == 0 or "the upload reached the service" in err:
            self.assertEqual(pushed, [STRINGS, DICT])
        named = re.search(r"reached the service: ([^;]*)", err)
        for resource in named.group(1).split(", ") if named else []:
            self.assertIn(resource, pushed + ["none"])

    def calls(self):
        if not os.path.exists(self.log):
            return []
        with open(self.log, encoding="utf-8") as f:
            return [json.loads(line) for line in f]

    def snapshot(self):
        return {rel: self.read(rel) for rel in (CATALOG, RECORD, FIXTURE)}
