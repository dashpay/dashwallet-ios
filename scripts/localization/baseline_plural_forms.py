#!/usr/bin/env python3
"""Write the Baseline forms fixture of the plural-fidelity test (DashWalletTests/Localization/PluralFidelityTests.swift).

For every counted phrase of the Baseline (the keys of en.lproj/Localizable.stringsdict), every locale
the app compiles (XCSTRINGS_LANGUAGES_TO_COMPILE) and the counts of zero_loss_check.COUNTS (0, 1, 2, 4, 5, 21, 101, 1000000), it formats the
Baseline lists with the zero-loss check's formatter and records the text, the key the code looks the
phrase up by now (from the key map) and the arguments it used. A Baseline translation that takes an
argument as the wrong type formats undefined text; like the zero-loss check, the fixture leaves it out
(its forms are null and `defects` names it). Per locale it also records the keys
whose Baseline entry has plural variants there. The other 21 locales of the Catalog are covered by
the zero-loss check, which formats the same counts.

Once a translation pull is recorded (scripts/localization/LAST_TRANSLATION_PULL.md committed at HEAD),
the reference is the Catalog at the record's newest commit instead, key by key, and the fixture's
`baseline` names the record; the pull builds the fixture of its merged Catalog through
fixture_text_from_catalog() and publishes it with the Catalog and the record (translation_sync.py).

Until then the Baseline is the key map's, so run this after the zero-loss check rewrote the key map
(after every rebase, AC-18):
    python3 scripts/localization/baseline_plural_forms.py
"""
import json
import os
import plistlib
import re
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)

import catalog_io  # noqa: E402
import foundation_format  # noqa: E402
import baseline_lists  # noqa: E402
import placeholders  # noqa: E402
import pull_record  # noqa: E402
import report_output  # noqa: E402
import zero_loss_check as zl  # noqa: E402

OUT = "DashWalletTests/Localization/BaselinePluralForms.json"
PROJECT = "DashWallet.xcodeproj/project.pbxproj"
# The code interpolates these types; the compiler writes their codes into the key.
INTERPOLATION_TYPES = {"lld": "int", "llu": "uint", "@": "string", "lf": "double", "f": "double"}
DERIVED_CODE = re.compile(r"%(lld|llu|@|lf|f)")


def compiled_locales(repo):
    """project_locales of the project file on disk, and the bytes it was read from."""
    raw = zl.read_published(os.path.join(repo, PROJECT))
    if raw is None:
        sys.exit("error: %s is missing" % PROJECT)
    return project_locales(raw), raw


def project_locales(raw):
    """The locales of XCSTRINGS_LANGUAGES_TO_COMPILE in the project file's bytes; every build configuration must
    list the same."""
    blocks = re.findall(r"XCSTRINGS_LANGUAGES_TO_COMPILE = \(([^)]*)\);", raw.decode("utf-8"))
    sets = {tuple(sorted(x.strip().strip('"') for x in b.split(",") if x.strip())) for b in blocks}
    if len(sets) != 1:
        sys.exit("error: XCSTRINGS_LANGUAGES_TO_COMPILE differs between build configurations")
    return list(sets.pop())


def stringsdict(repo, rev, locale):
    res = zl.git(repo, "show", "%s:%s/%s.lproj/Localizable.stringsdict" % (rev, baseline_lists.LISTS_DIR, locale))
    return plistlib.loads(res.stdout) if res.returncode == 0 else {}


def sample_types(args):
    return ["double" if isinstance(a, float) else "int" if isinstance(a, int) else "string" for a in args]


def interpolated_types(key, args):
    """The types an interpolated key's codes take, in order."""
    types = [INTERPOLATION_TYPES[c] for c in DERIVED_CODE.findall(key.replace("%%", ""))]
    if len(types) != len(args):
        sys.exit("error: %r has %d interpolations but %d sample arguments" % (key, len(types), len(args)))
    return types


def arg_types(baseline_key, key, args):
    """Types the test passes: for an interpolated key (moved) the codes of its key, in order; for a key
    the code still formats itself, the kind of each sample argument."""
    if key == baseline_key:
        return sample_types(args)
    positions = [int(m.group(1)) for m, _ in placeholders.positions(baseline_key) if m.group(1)]
    if positions != sorted(positions):
        sys.exit("error: %r reorders its arguments; the interpolated key %r cannot be checked" % (baseline_key, key))
    return interpolated_types(key, args)


class BaselineSource:
    """The Baseline lists at the key map's commit, each counted phrase under the keys the key map gives."""

    def __init__(self, repo):
        self.repo = repo
        self.label, self.key_map, self.key_map_bytes = zl.load_key_map(repo)
        self.strings = baseline_lists.build_catalog(repo, self.label)["strings"]

    def lproj_root(self, tmp):
        tar = zl.git(self.repo, "archive", self.label, baseline_lists.LISTS_DIR).stdout
        subprocess.run(["tar", "-x", "-C", tmp], input=tar, check=True)
        return os.path.join(tmp, baseline_lists.LISTS_DIR)

    def counted(self, root, locale):
        return stringsdict(self.repo, self.label, locale)

    def specs(self, root, locales):
        return zl.counted_specs(self.repo, self.label, locales)

    def phrase_keys(self, baseline_key, args):
        return [(key, key != baseline_key, arg_types(baseline_key, key, args))
                for key in self.key_map.get(baseline_key, [baseline_key])]

    def variant_keys(self, root, locale):
        keys = set()
        for b in self.counted(root, locale):
            keys.add(b)
            keys.update(self.key_map.get(b, []))
        return sorted(keys)


class CatalogSource:
    """A Catalog (the last translation pull's), key by key. A key the String Catalog move turned into an
    interpolation (a target of the key map) is looked up the way the code does."""

    def __init__(self, catalog, key_map):
        self.catalog = catalog
        self.label = pull_record.RECORD
        self.strings = catalog["strings"]
        self.interpolated = {c for b, cs in key_map.items() for c in cs if c != b}

    def lproj_root(self, tmp):
        path = os.path.join(tmp, "Localizable.xcstrings")
        with open(path, "w", encoding="utf-8") as f:
            json.dump(self.catalog, f, ensure_ascii=False)
        root = os.path.join(tmp, "compiled")
        zl.compile_catalog(path, root)
        return root

    def counted(self, root, locale):
        path = os.path.join(root, locale + ".lproj", "Localizable.stringsdict")
        if not os.path.exists(path):
            return {}
        with open(path, "rb") as f:
            return plistlib.load(f)

    def specs(self, root, locales):
        return self.counted(root, "en")

    def phrase_keys(self, key, args):
        interpolated = key in self.interpolated
        return [(key, interpolated, interpolated_types(key, args) if interpolated else sample_types(args))]

    def variant_keys(self, root, locale):
        return sorted(self.counted(root, locale))


def build_fixture(source, locales):
    """The fixture dict: every counted phrase of the source's English, formatted in every locale at the
    zero-loss check's counts."""
    with tempfile.TemporaryDirectory(prefix="plural-forms-") as tmp:
        root = source.lproj_root(tmp)
        english = source.counted(root, "en")
        specs = source.specs(root, locales)

        phrases, requests, defects = [], [], []
        for b in sorted(english):
            args = zl.counted_samples(specs[b])
            have = source.strings[b].get("localizations", {})
            broken = {l for l in locales if l in have and zl.defective_translation(have[l], args[0]) is not None}
            defects += [{"baseline_key": b, "locale": l} for l in sorted(broken)]
            for key, interpolated, types in source.phrase_keys(b, args[0]):
                phrases.append({"baseline_key": b, "key": key, "interpolated": interpolated,
                                "types": types, "args": args, "forms": {}})
                requests += [(locale, b, a) for locale in locales if locale not in broken for a in args]

        out = foundation_format.format_texts(root, requests)
        variants = {locale: source.variant_keys(root, locale) for locale in locales}

    texts = iter(out)
    for phrase in phrases:
        for locale in locales:
            if {"baseline_key": phrase["baseline_key"], "locale": locale} in defects:
                phrase["forms"][locale] = None
                continue
            forms = [next(texts)["text"] for _ in zl.COUNTS]
            if foundation_format.CRASH_SENTINEL in forms:
                sys.exit("error: the formatter crashed on %r in %s" % (phrase["baseline_key"], locale))
            phrase["forms"][locale] = forms

    return {"baseline": source.label, "counts": list(zl.COUNTS), "defects": defects, "locales": locales,
            "phrases": phrases, "variant_keys": variants}


def fixture_text(fixture):
    return json.dumps(fixture, ensure_ascii=False, indent=1, sort_keys=True) + "\n"


def write_fixture(repo, fixture, project_bytes, key_map_bytes, fixture_bytes):
    """Write the fixture over the bytes it held when the run started (`fixture_bytes`, None: absent), only
    while the project file and the key map it was derived from are on disk unchanged (catalog_io.publish_text)."""
    out = os.path.join(repo, OUT)
    catalog_io.publish_text(out, fixture_text(fixture), {
        out: fixture_bytes, os.path.join(repo, PROJECT): project_bytes, os.path.join(repo, zl.KEY_MAP): key_map_bytes})


def fixture_text_from_catalog(catalog, key_map, locales):
    """The fixture text of `catalog` (a translation pull's), key by key, in `locales`."""
    return fixture_text(build_fixture(CatalogSource(catalog, key_map), locales))


def main():
    repo = zl.repo_root()
    fixture_bytes = zl.read_published(os.path.join(repo, OUT))
    try:
        recorded = pull_record.reference_catalog(repo)
    except pull_record.ShallowClone as e:
        report_output.write(sys.stderr, "error: %s\n" % e)
        sys.exit(2)
    locales, project_bytes = compiled_locales(repo)
    if recorded is None:
        source = BaselineSource(repo)
        fixture = build_fixture(source, locales)
        write_fixture(repo, fixture, project_bytes, source.key_map_bytes, fixture_bytes)
        reference = "Baseline %s" % source.label[:12]
    else:
        sha, catalog = recorded
        _, key_map, key_map_bytes = zl.load_key_map(repo)
        fixture = build_fixture(CatalogSource(catalog, key_map), locales)
        write_fixture(repo, fixture, project_bytes, key_map_bytes, fixture_bytes)
        reference = "last translation pull %s" % sha[:12]
    report_output.write(sys.stdout, "%s: %d phrases x %d locales x %d counts, %s\n"
                        % (OUT, len(fixture["phrases"]), len(locales), len(zl.COUNTS), reference))


if __name__ == "__main__":
    main()
