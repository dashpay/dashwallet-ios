"""Tests for the Catalog <-> Apple list converter of the translation sync (docs/features/translation-sync):
writing the English lists for a source push (AC-01, AC-17).

Run from the repository root:

    python3 -m unittest discover -s scripts/localization/tests -p 'test_*.py'

API under test (scripts/localization/apple_lists.py):

  english_lists(catalog)  -> (strings_text, stringsdict_bytes): the en.lproj
      Localizable.strings and Localizable.stringsdict of every entry other than Unused (stale) ones.
      An entry whose English has plural variations or substitutions goes to the .stringsdict, every
      other one to the .strings; an entry with no `en` localization is written as its own key.
      Reads no localization other than `en`.
  read_locale(strings_text, stringsdict_bytes, where, english) -> {key: localization}: one
      locale's service lists in Catalog form. A missing or empty value is no translation (absent);
      a value equal to the English is a Service translation. A counted phrase takes the shape of its
      English localization in `english` (plural variations or substitutions), its forms read by
      category name, never by position; an unknown category is kept out.
  needed_categories(locales) -> {locale: set of categories}: the plural categories Foundation
      selects for the locale at zero_loss_check.COUNTS, plus `other`.

Fixture: fixtures/translation_sync/lists/catalog.xcstrings.
"""
import json
import os
import plistlib
import sys
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
LOCALIZATION_DIR = os.path.dirname(HERE)
FIXTURES = os.path.join(LOCALIZATION_DIR, "fixtures", "translation_sync", "lists")
sys.path.insert(0, LOCALIZATION_DIR)

import apple_lists  # noqa: E402
import baseline_lists  # noqa: E402
import pull_merge  # noqa: E402


def load_catalog():
    with open(os.path.join(FIXTURES, "catalog.xcstrings"), encoding="utf-8") as f:
        return json.load(f)


def parsed(catalog):
    strings_text, stringsdict_bytes = apple_lists.english_lists(catalog)
    strings = dict(baseline_lists.parse_strings(strings_text, "en.lproj/Localizable.strings"))
    stringsdict = plistlib.loads(stringsdict_bytes)
    return strings, stringsdict


class EnglishOnly(dict):
    """A localizations dict that fails the test when anything other than `en` is read."""

    def _only_en(self, key):
        if key != "en":
            raise AssertionError("read the %s localization" % key)

    def __getitem__(self, key):
        self._only_en(key)
        return dict.__getitem__(self, key)

    def get(self, key, default=None):
        self._only_en(key)
        return dict.get(self, key, default)

    def __iter__(self):
        raise AssertionError("iterated over the locales")

    def items(self):
        raise AssertionError("iterated over the locales")

    def values(self):
        raise AssertionError("iterated over the locales")

    def keys(self):
        raise AssertionError("iterated over the locales")


class EnglishListsTests(unittest.TestCase):
    def setUp(self):
        self.catalog = load_catalog()
        self.strings, self.stringsdict = parsed(self.catalog)

    def test_plain_texts_go_to_strings_with_their_english(self):
        self.assertEqual(self.strings["Sample title"], "Sample title")
        self.assertEqual(self.strings["settings.title"], "Settings")
        self.assertEqual(self.strings["Manual text"], "Manual text")

    def test_unused_entries_are_not_written(self):
        self.assertNotIn("Unused thing", self.strings)
        self.assertNotIn("Unused thing", self.stringsdict)

    def test_escapes_round_trip(self):
        self.assertEqual(self.strings["Escapes"], "Line one\nSay \"hi\" to C:\\path\tnow")

    def test_entry_without_english_is_its_own_key(self):
        self.assertEqual(self.strings["No English entry"], "No English entry")

    def test_english_decides_the_list(self):
        self.assertEqual(self.strings["Plain in English"], "Plain in English")
        self.assertNotIn("Plain in English", self.stringsdict)

    def test_every_text_lands_in_exactly_one_list(self):
        in_use = {k for k, e in self.catalog["strings"].items() if e.get("extractionState") != "stale"}
        self.assertEqual(set(self.strings) | set(self.stringsdict), in_use)
        self.assertEqual(set(self.strings) & set(self.stringsdict), set())

    def test_counted_phrase_whole_sentence_per_form(self):
        self.assertEqual(self.stringsdict["%lld words"], {
            "NSStringLocalizedFormatKey": "%#@count@",
            "count": {"NSStringFormatSpecTypeKey": "NSStringPluralRuleType",
                      "NSStringFormatValueTypeKey": "lld",
                      "one": "%lld word", "other": "%lld words"}})

    def test_counted_phrase_with_numbered_arguments_names_the_count_position(self):
        self.assertEqual(self.stringsdict["%d ATM(s) in %@"], {
            "NSStringLocalizedFormatKey": "%1$#@count@",
            "count": {"NSStringFormatSpecTypeKey": "NSStringPluralRuleType",
                      "NSStringFormatValueTypeKey": "d",
                      "one": "%1$d ATM in %2$@", "other": "%1$d ATMs in %2$@"}})

    def test_an_unnumbered_count_after_another_argument_is_selected_by_its_position(self):  # R156, FQ2
        # The count is argument 2: an unnumbered `%#@count@` would select the forms by argument 1, the text.
        catalog = {"sourceLanguage": "en", "strings": {"%@ : %lld words": {"localizations": {"en": {
            "variations": {"plural": {"one": {"stringUnit": {"state": "translated", "value": "%@ : %lld word"}},
                                      "other": {"stringUnit": {"state": "translated", "value": "%@ : %lld words"}}}}}}}}}
        entry = plistlib.loads(apple_lists.english_lists(catalog)[1])["%@ : %lld words"]
        self.assertEqual(entry["NSStringLocalizedFormatKey"], "%2$#@count@")
        self.assertEqual((entry["count"]["one"], entry["count"]["other"]), ("%1$@ : %2$lld word", "%1$@ : %2$lld words"))
        # The pull takes the numbered forms for the Catalog's English, so the push does not change it back and forth.
        service_en = {"variations": {"plural": {c: baseline_lists.unit(entry["count"][c]) for c in ("one", "other")}}}
        self.assertTrue(pull_merge._same_english(catalog["strings"]["%@ : %lld words"]["localizations"]["en"], service_en))

    def test_a_numbered_count_numbers_every_form(self):  # R169: a numbered selector over an unnumbered form
        catalog = {"sourceLanguage": "en", "strings": {"%1$d ATMs in %2$@": {"localizations": {"en": {
            "variations": {"plural": {"one": {"stringUnit": {"state": "translated", "value": "%d ATM in %@"}},
                                      "other": {"stringUnit": {"state": "translated", "value": "%1$d ATMs in %2$@"}}}}}}}}}
        entry = plistlib.loads(apple_lists.english_lists(catalog)[1])["%1$d ATMs in %2$@"]
        self.assertEqual(entry["NSStringLocalizedFormatKey"], "%1$#@count@")
        self.assertEqual((entry["count"]["one"], entry["count"]["other"]), ("%1$d ATM in %2$@", "%1$d ATMs in %2$@"))

    def test_an_edited_format_around_a_variable_is_other_english_not_an_error(self):  # R165
        # Only whole-plural forms are numbered by the push; a format that names a variable is compared as it is.
        sub = {"argNum": 2, "formatSpecifier": "lld", "variations": {"plural": {
            "one": {"stringUnit": {"state": "translated", "value": "%arg deposit"}},
            "other": {"stringUnit": {"state": "translated", "value": "%arg deposits"}}}}}

        def english(value):
            return {"stringUnit": {"state": "translated", "value": value}, "substitutions": {"deposits": sub}}

        catalog_en = english("Pool %1$lld: %2$#@deposits@.")
        self.assertFalse(pull_merge._same_english(catalog_en, english("Pool %1$lld, %2$#@deposits@")))
        self.assertTrue(pull_merge._same_english(catalog_en, english("Pool %1$lld: %2$#@deposits@.")))
        self.assertFalse(pull_merge._same_english({"stringUnit": {"state": "translated", "value": "%@: %d"}},
                                                  {"stringUnit": {"state": "translated", "value": "%1$@: %2$d"}}))

        def plural(other):
            return {"variations": {"plural": {"other": {"stringUnit": {"state": "translated", "value": other}}}}}

        # A whole plural's form naming a variable is compared as it is, on either side.
        self.assertFalse(pull_merge._same_english(plural("%d items"), plural("%d items %#@x@")))
        self.assertFalse(pull_merge._same_english(plural("%d items %#@x@"), plural("%1$d items %#@x@")))
        # ... and the push refuses to export it rather than fail on it.
        with self.assertRaisesRegex(apple_lists.ListsError, "a plural form names a variable"):
            apple_lists.english_lists({"sourceLanguage": "en", "strings": {"%@ has %d items": {"localizations": {
                "en": plural("%@ has %d items %#@x@")}}}})

    def test_a_substitution_whose_unnumbered_variable_stands_at_another_argument_is_refused(self):  # R156
        sub = {"argNum": 2, "formatSpecifier": "lld", "variations": {"plural": {
            "other": {"stringUnit": {"state": "translated", "value": "%arg items"}}}}}
        catalog = {"sourceLanguage": "en", "strings": {"%#@items@ in %@": {"localizations": {"en": {
            "stringUnit": {"state": "translated", "value": "%#@items@ in %@"}, "substitutions": {"items": sub}}}}}}
        with self.assertRaisesRegex(apple_lists.ListsError, "items reads argument 2"):
            apple_lists.english_lists(catalog)

    def test_substitutions_keep_their_format_and_number_their_argument(self):
        self.assertEqual(self.stringsdict["Continue with %1$d vote(s) across %2$d username(s)?"], {
            "NSStringLocalizedFormatKey": "Continue with %1$#@votes@ across %2$#@names@?",
            "votes": {"NSStringFormatSpecTypeKey": "NSStringPluralRuleType",
                      "NSStringFormatValueTypeKey": "d", "one": "%1$d vote", "other": "%1$d votes"},
            "names": {"NSStringFormatSpecTypeKey": "NSStringPluralRuleType",
                      "NSStringFormatValueTypeKey": "d", "one": "%2$d username", "other": "%2$d usernames"}})

    def test_substitution_form_without_the_count(self):
        self.assertEqual(self.stringsdict["%@ notes"], {
            "NSStringLocalizedFormatKey": "%2$#@count@",
            "count": {"NSStringFormatSpecTypeKey": "NSStringPluralRuleType",
                      "NSStringFormatValueTypeKey": "llu", "one": "%1$@ note", "other": "%1$@ notes"}})

    def test_stringsdict_reads_back_through_the_baseline_reader(self):
        for key, spec in self.stringsdict.items():
            baseline_lists.plural_localization(key, spec, "en.lproj/Localizable.stringsdict")

    def test_deterministic(self):
        first = apple_lists.english_lists(load_catalog())
        second = apple_lists.english_lists(load_catalog())
        self.assertEqual(first, second)
        strings_text, _ = first
        self.assertNotIn("\r", strings_text)
        keys = [k for k, _ in baseline_lists.parse_strings(strings_text, "x")]
        self.assertEqual(keys, sorted(keys))

    def test_never_reads_a_non_english_localization(self):
        catalog = load_catalog()
        for entry in catalog["strings"].values():
            entry["localizations"] = EnglishOnly(entry["localizations"])
        apple_lists.english_lists(catalog)


def en_of(catalog):
    return {k: e["localizations"]["en"] for k, e in catalog["strings"].items()
            if "en" in e.get("localizations", {})}


def service_stringsdict(entries):
    """{key: (format, {variable: (value_type, {category: text})})} -> .stringsdict bytes."""
    plist = {}
    for key, (fmt, variables) in entries.items():
        spec = {"NSStringLocalizedFormatKey": fmt}
        for name, (value_type, forms) in variables.items():
            body = {"NSStringFormatSpecTypeKey": "NSStringPluralRuleType", "NSStringFormatValueTypeKey": value_type}
            body.update(forms)
            spec[name] = body
        plist[key] = spec
    return plistlib.dumps(plist)


DE_STRINGS = (
    '"Sample title" = "Beispieltitel";\n'
    '"Manual text" = "";\n'
    '"settings.title" = "Settings";\n'
    '"Escapes" = "Zeile eins\\nSag \\"hallo\\"";\n'
)


class CheckTextsTests(unittest.TestCase):
    def test_an_absent_or_null_comment_is_no_problem(self):
        for comment in ({}, {"comment": None}, {"comment": ""}):
            apple_lists.check_texts({"strings": {"k": dict(comment, localizations={})}})


class DirectionControlTests(unittest.TestCase):  # AC-01: what the push's read-back would refuse
    def test_a_key_with_an_override_and_plain_english_is_found(self):
        for ch in "\u202a\u202b\u202c\u202d\u202e\u2066\u2067\u2068\u2069":
            with self.subTest("U+%04X" % ord(ch)):
                catalog = {"strings": {"Pay " + ch + "to": {"localizations": {"en": baseline_lists.unit("Pay to")}}}}
                self.assertEqual(apple_lists.english_direction_control(catalog), 'key "Pay \\u%04xto" holds U+%04X, %s'
                                 % (ord(ch), ord(ch), apple_lists.DIRECTION_NAME))

    def test_an_english_with_an_override_is_found(self):
        catalog = {"strings": {"Pay to": {"localizations": {"en": baseline_lists.unit("Pay \u202eto")}}}}
        self.assertEqual(apple_lists.english_direction_control(catalog),
                         'the English of key "Pay to" holds U+202E, %s' % apple_lists.DIRECTION_NAME)

    def test_an_unused_key_with_an_override_is_not_sent_and_not_found(self):
        catalog = {"strings": {"Pay \u202eto": {"extractionState": "stale",
                                                "localizations": {"en": baseline_lists.unit("Pay to")}}}}
        self.assertIsNone(apple_lists.english_direction_control(catalog))

    def test_a_message_shows_a_direction_control_escaped_and_a_mark_as_is(self):
        for ch in "\u202a\u202b\u202c\u202d\u202e\u2066\u2067\u2068\u2069":
            with self.subTest("U+%04X" % ord(ch)):
                self.assertEqual(apple_lists.shown("a" + ch + "b"), "a\\u%04xb" % ord(ch))
        self.assertEqual(apple_lists.shown("a\u200e\u200f\u061cb"), "a\u200e\u200f\u061cb")

    def test_every_message_on_a_key_shows_it_escaped(self):
        self.assertEqual(apple_lists.char_problem("a\u202e\0"), 'key "a\\u202e\\0" holds a NUL character')
        self.assertEqual(apple_lists.strings_problem([("a\u2066", "x"), ("a\u2066", "y")]), 'duplicate key "a\\u2066"')
        self.assertEqual(apple_lists.direction_problem({"a\u2066": "x"}),
                         'key "a\\u2066" holds %s' % apple_lists.DIRECTION_NAME)

    def test_a_service_list_that_cannot_be_read_names_its_key_escaped(self):
        with self.assertRaises(baseline_lists.GenerateError) as cm:
            baseline_lists.parse_strings('"a\u202eb" x', "w")
        self.assertEqual(str(cm.exception), 'w:1: expected "=" after key "a\\u202eb"')
        with self.assertRaises(baseline_lists.GenerateError) as cm:
            baseline_lists.plural_localization("a\u2066b", None, "w")
        self.assertIn('w: key "a\\u2066b": ', str(cm.exception))


    def test_an_escape_or_a_variable_name_in_a_message_is_shown_escaped(self):
        with self.assertRaises(baseline_lists.GenerateError) as cm:
            baseline_lists.parse_strings('"a\\\u202eb" = "x";', "w")
        self.assertEqual(str(cm.exception), "w:1: unknown escape \\\\u202e")
        spec = {baseline_lists.FORMAT_KEY: "%#@n\u202e@",
                "n\u202e": {baseline_lists.SPEC_TYPE_KEY: "x"}}
        with self.assertRaises(baseline_lists.GenerateError) as cm:
            baseline_lists.plural_localization("k", spec, "w")
        self.assertIn('variable "n\\u202e" is not a plural rule', str(cm.exception))
        self.assertNotIn("\u202e", str(cm.exception))
        spec["n\u202e"] = {baseline_lists.SPEC_TYPE_KEY: baseline_lists.PLURAL_RULE, baseline_lists.VALUE_TYPE_KEY: "d"}
        with self.assertRaises(baseline_lists.GenerateError) as cm:
            baseline_lists.plural_localization("k", spec, "w")
        self.assertIn('variable "n\\u202e" has no string forms', str(cm.exception))

class ReadLocaleTests(unittest.TestCase):
    def setUp(self):
        self.english = en_of(load_catalog())

    def read(self, strings_text="", stringsdict=None):
        return apple_lists.read_locale(strings_text, service_stringsdict(stringsdict or {}),
                                       "de.lproj", self.english)

    def test_plain_translation(self):
        self.assertEqual(self.read(DE_STRINGS)["Sample title"],
                         {"stringUnit": {"state": "translated", "value": "Beispieltitel"}})

    def test_escapes(self):
        self.assertEqual(self.read(DE_STRINGS)["Escapes"]["stringUnit"]["value"], 'Zeile eins\nSag "hallo"')

    def test_empty_value_is_no_translation(self):
        self.assertNotIn("Manual text", self.read(DE_STRINGS))

    def test_missing_key_is_no_translation(self):
        self.assertNotIn("No English entry", self.read(DE_STRINGS))

    def test_value_equal_to_the_english_is_a_translation(self):
        self.assertEqual(self.read(DE_STRINGS)["settings.title"]["stringUnit"]["value"], "Settings")

    def test_counted_phrase_by_category_in_any_order(self):
        got = self.read(stringsdict={"%lld words": ("%#@count@", {"count": ("lld", {
            "other": "%lld Wörter", "one": "%lld Wort"})})})
        self.assertEqual(got["%lld words"], {"variations": {"plural": {
            "one": {"stringUnit": {"state": "translated", "value": "%lld Wort"}},
            "other": {"stringUnit": {"state": "translated", "value": "%lld Wörter"}}}}})

    def test_one_form_locale_keeps_a_plural_shape(self):
        got = apple_lists.read_locale("", service_stringsdict({"%lld words": ("%#@count@", {"count": ("lld", {
            "other": "%lld 語"})})}), "ja.lproj", self.english)
        self.assertEqual(got["%lld words"], {"variations": {"plural": {
            "other": {"stringUnit": {"state": "translated", "value": "%lld 語"}}}}})

    def test_lacking_a_form_reads_what_is_there(self):
        got = apple_lists.read_locale("", service_stringsdict({"%lld words": ("%#@count@", {"count": ("lld", {
            "one": "%lld слово", "many": "%lld слів", "other": "%lld слова"})})}), "uk.lproj", self.english)
        self.assertEqual(set(got["%lld words"]["variations"]["plural"]), {"one", "many", "other"})

    def test_unknown_category_is_kept_out(self):
        got = self.read(stringsdict={"%lld words": ("%#@count@", {"count": ("lld", {
            "one": "%lld Wort", "other": "%lld Wörter", "plenty": "%lld viele"})})})
        self.assertEqual(set(got["%lld words"]["variations"]["plural"]), {"one", "other"})

    def test_empty_form_is_kept_out(self):
        got = self.read(stringsdict={"%lld words": ("%#@count@", {"count": ("lld", {
            "one": "", "other": "%lld Wörter"})})})
        self.assertEqual(set(got["%lld words"]["variations"]["plural"]), {"other"})

    def test_substitutions_follow_the_english_shape(self):
        got = self.read(stringsdict={"Continue with %1$d vote(s) across %2$d username(s)?": (
            "Mit %1$#@votes@ über %2$#@names@ fortfahren?", {
                "votes": ("d", {"one": "%1$d Stimme", "other": "%1$d Stimmen"}),
                "names": ("d", {"one": "%2$d Namen", "other": "%2$d Namen"})})})
        self.assertEqual(got["Continue with %1$d vote(s) across %2$d username(s)?"], {
            "stringUnit": {"state": "translated", "value": "Mit %1$#@votes@ über %2$#@names@ fortfahren?"},
            "substitutions": {
                "names": {"argNum": 2, "formatSpecifier": "d", "variations": {"plural": {
                    "one": {"stringUnit": {"state": "translated", "value": "%arg Namen"}},
                    "other": {"stringUnit": {"state": "translated", "value": "%arg Namen"}}}}},
                "votes": {"argNum": 1, "formatSpecifier": "d", "variations": {"plural": {
                    "one": {"stringUnit": {"state": "translated", "value": "%arg Stimme"}},
                    "other": {"stringUnit": {"state": "translated", "value": "%arg Stimmen"}}}}}}})

    def test_substitution_with_the_whole_variable_format(self):
        got = self.read(stringsdict={"%@ notes": ("%2$#@count@", {"count": ("llu", {
            "one": "%1$@ Notiz", "other": "%1$@ Notizen"})})})
        self.assertEqual(got["%@ notes"]["substitutions"]["count"]["argNum"], 2)
        self.assertEqual(got["%@ notes"]["substitutions"]["count"]["variations"]["plural"]["one"],
                         {"stringUnit": {"state": "translated", "value": "%1$@ Notiz"}})

    def count_spec(self, fmt, **forms):
        body = {"NSStringFormatSpecTypeKey": "NSStringPluralRuleType", "NSStringFormatValueTypeKey": "lld"}
        body.update(forms)
        return {"NSStringLocalizedFormatKey": fmt, "count": body}

    def test_every_count_code_of_a_substitution_form_becomes_the_argument(self):
        english = {"k": {"stringUnit": {"state": "translated", "value": "%1$#@count@"}, "substitutions": {
            "count": {"argNum": 1, "formatSpecifier": "lld",
                      "variations": {"plural": {"other": baseline_lists.unit("%arg of %arg")}}}}}}
        data = plistlib.dumps({"k": self.count_spec("%1$#@count@", other="%1$lld von %1$lld")})
        read = apple_lists.read_locale("", data, "de.lproj", english)["k"]
        self.assertEqual(read["substitutions"]["count"]["variations"]["plural"]["other"],
                         baseline_lists.unit("%arg von %arg"))

    def test_a_format_that_is_not_the_one_variable_is_never_read_as_it(self):
        english = {"k": {"variations": {"plural": {"other": baseline_lists.unit("%lld words")}}}}
        device = dict(self.count_spec("%#@count@", other="%lld Wörter"), device={
            "NSStringFormatSpecTypeKey": "NSStringDeviceSpecificRuleType", "iphone": "x"})
        for shapes in (english, {}):
            for spec in (self.count_spec("%#@zz@", other="%lld Wörter"), device):
                read = apple_lists.read_locale("", plistlib.dumps({"k": spec}), "de.lproj", shapes)["k"]
                self.assertNotIn("variations", read)

    def test_a_whole_format_whose_variable_is_no_plural_rule_stops_nothing(self):
        english = {"k": {"variations": {"plural": {"other": baseline_lists.unit("%lld words")}}}}
        spec = {"NSStringLocalizedFormatKey": "%#@count@", "count": {
            "NSStringFormatSpecTypeKey": "NSStringDeviceSpecificRuleType", "iphone": "x"}}
        self.assertEqual(apple_lists.read_locale("", plistlib.dumps({"k": spec}), "de.lproj", english), {})

    def test_an_unnumbered_variable_takes_its_place_in_the_format(self):
        data = plistlib.dumps({"k": self.count_spec("%@ %#@count@", other="%d Wörter")})
        read = apple_lists.read_locale("", data, "de.lproj", {})["k"]
        self.assertEqual(read["substitutions"]["count"]["argNum"], 2)

    def test_unnumbered_codes_of_a_substitution_form_count_from_its_argument(self):
        english = {"k": {"stringUnit": {"state": "translated", "value": "%1$@ %2$#@count@"}, "substitutions": {
            "count": {"argNum": 2, "formatSpecifier": "lld",
                      "variations": {"plural": {"other": baseline_lists.unit("%arg of %3$@")}}}}}}
        for form, expected in (("%d von %@", "%arg von %3$@"), ("%2$d von %3$@", "%arg von %3$@"),
                               ("%@ und %2$d", "%2$@ und %arg"), ("%3$@: %d", "%3$@: %arg")):
            data = plistlib.dumps({"k": self.count_spec("%1$@ %2$#@count@", other=form)})
            read = apple_lists.read_locale("", data, "de.lproj", english)["k"]
            self.assertEqual(read["substitutions"]["count"]["variations"]["plural"]["other"],
                             baseline_lists.unit(expected), form)

    def test_text_around_the_variable_is_never_dropped(self):  # AC-04
        english = {"k": {"variations": {"plural": {"other": baseline_lists.unit("%lld words")}}}}
        data = plistlib.dumps({"k": self.count_spec("Insgesamt: %#@count@!", other="%lld Wörter")})
        read = apple_lists.read_locale("", data, "de.lproj", english)["k"]
        self.assertEqual(read["stringUnit"]["value"], "Insgesamt: %#@count@!")
        self.assertNotIn("variations", read)

    def test_a_counted_phrase_wins_over_a_text_under_the_same_key(self):
        key = next(k for k, v in self.english.items() if "variations" in v)
        _, data = apple_lists.english_lists(load_catalog())
        got = apple_lists.read_locale('"%s" = "plain";\n' % key, data, "en.lproj", self.english)
        self.assertEqual(got[key], self.english[key])

    def test_english_lists_read_back_equal_the_catalogs_english(self):
        catalog = load_catalog()
        strings_text, stringsdict_bytes = apple_lists.english_lists(catalog)
        got = apple_lists.read_locale(strings_text, stringsdict_bytes, "en.lproj", self.english)
        want = {k: v for k, v in self.english.items() if catalog["strings"][k].get("extractionState") != "stale"}
        want["No English entry"] = {"stringUnit": {"state": "translated", "value": "No English entry"}}
        self.assertEqual(got, want)


class NeededCategoriesTests(unittest.TestCase):
    def test_categories_by_locale(self):
        got = apple_lists.needed_categories(["de", "ja", "uk", "ar", "lv"])
        self.assertEqual(got["de"], {"one", "other"})
        self.assertEqual(got["ja"], {"other"})
        self.assertEqual(got["uk"], {"one", "few", "many", "other"})
        self.assertEqual(got["ar"], {"one", "two", "few", "many", "other"})
        self.assertEqual(got["lv"], {"zero", "one", "other"})

    def test_the_form_shown_for_0_where_no_zero_form_is_offered(self):
        self.assertEqual(apple_lists.zero_categories(["de", "fr", "uk", "ar", "ro", "fil"]),
                         {"de": "other", "fr": "one", "uk": "many", "ar": "other", "ro": "few", "fil": "one"})
        self.assertEqual(apple_lists.zero_categories([]), {})


if __name__ == "__main__":
    unittest.main()
