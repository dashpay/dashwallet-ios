"""Tests for the merge rule of a translation pull (TRANSLATION_SYNC.md §6.2; AC-02, AC-03, AC-04, AC-05, AC-08, AC-15, AC-16).

Run from the repository root:

    python3 -m unittest discover -s scripts/localization/tests -p 'test_*.py'

API under test (scripts/localization/pull_merge.py):

  decide(locale, catalog_en, catalog_value, service_en, service_value, needed)
      -> Decision(outcome, value, reason, detail)
      Every argument is a localization in Catalog form or None; `needed` is the set of plural
      categories the locale needs. Checks in order: no translation -> kept; the service's English
      (text or shape) differs -> refused english-changed; a direction embedding, override or isolate
      (U+202A-U+202E, U+2066-U+2069) in a text -> refused direction-control; placeholders -> refused placeholder-mismatch;
      a needed plural form missing -> refused plural-form-missing; the words around a substitution still
      the English ones -> refused format-in-english; a format code or plural variable touching a word on a side
      where the same argument of its English does not -> refused placeholder-touches-word; whitespace at the start or
      end of a text where its English has none, or none where it has some -> refused whitespace-at-edge. Otherwise the translation is taken,
      respelled as the English spells it, with exactly the needed categories and state "translated":
      added over an English copy or an empty value, replaced over a different translation, same when
      it, as it would be taken (a `zero` form the pull drops left out), shows what the Catalog value shows for every count (a side without `zero` shows its form for 0). `value` is the new localization for added / replaced, else None.

  merge(catalog, service_en, service_locales, key_map, needed) -> (merged_catalog, summary)
      Pure, inputs not mutated. `service_en` = {key: English localization on the service};
      `service_locales` = {locale: {key: localization}}; `key_map` = the zero-loss key map;
      `needed` = {locale: plural categories}. Locales pair one to one by code, `en` aside.
      A Moved key takes the translation under its current key, else under its old key
      (`service_key` set). Unused entries are neither changed nor counted.
      summary.rows: one Row(locale, key, outcome, service_key, old, new, reason, detail) per text in
      use x shared locale; summary.english_differences: [(key, catalog_en, service_en, service_key)], service_key
      set when the English compared is a Moved key's old key's;
      summary.service_only / summary.catalog_only: sorted locale codes.
  lost_local_translations(before, after, rows) -> [(key, locale)] whose localization changed without
      an added / replaced row.

  merge(..., last=(seen, pending)) guards AC-15 when the service may keep a translation across an
      English change. `seen` = {key: English JSON} the last recorded pull saw, `pending`
      = {(locale, key): translation JSON} held back since. A key whose English moved since the last
      pull refuses its Service translation (english-changed) and holds it as pending; a pending one is
      refused while the service still holds that same translation, and taken once it changed.
      A service-only locale gets no row, but its translation of other English, or of a key whose English
      moved, is held as pending the same way.
      summary.seen: {key: English JSON} of every text in use; summary.pending: sorted
      [(locale, key, translation JSON)].
  value_json(localization) -> one JSON token of a localization's texts (pull record form).
"""
import copy
import json
import os
import plistlib
import sys
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
LOCALIZATION_DIR = os.path.dirname(HERE)
sys.path.insert(0, LOCALIZATION_DIR)

import apple_lists  # noqa: E402
import pull_merge  # noqa: E402
import pull_record  # noqa: E402


def unit(value, state="translated"):
    return {"stringUnit": {"state": state, "value": value}}


def plural(**forms):
    return {"variations": {"plural": {c: unit(v) for c, v in forms.items()}}}


def subst(fmt, name, arg, spec, **forms):
    return {"stringUnit": {"state": "translated", "value": fmt},
            "substitutions": {name: {"argNum": arg, "formatSpecifier": spec,
                                     "variations": {"plural": {c: unit(v) for c, v in forms.items()}}}}}


DE = {"one", "other"}
UK = {"one", "few", "many", "other"}
PL = {"one", "few", "many", "other"}

EN_TITLE = unit("Sample title")
EN_WORDS = plural(one="%lld word", other="%lld words")
EN_NOTES = subst("%2$#@count@", "count", 2, "llu", one="%1$@ note", other="%1$@ notes")


def decide(catalog_en, catalog_value, service_en, service_value, needed=DE, locale="de", **kwargs):
    return pull_merge.decide(locale, catalog_en, catalog_value, service_en, service_value, needed, **kwargs)


class KeptTests(unittest.TestCase):
    def test_no_service_translation_keeps_a_local_translation(self):  # AC-03
        d = decide(EN_TITLE, unit("Alter Titel"), EN_TITLE, None)
        self.assertEqual((d.outcome, d.value, d.reason), ("kept", None, None))

    def test_no_service_translation_over_an_empty_value(self):
        self.assertEqual(decide(EN_TITLE, unit(""), EN_TITLE, None).outcome, "kept")

    def test_no_service_translation_and_no_catalog_value(self):
        self.assertEqual(decide(EN_TITLE, None, EN_TITLE, None).outcome, "kept")


class TakeTests(unittest.TestCase):
    def test_replaces_a_different_local_translation(self):  # AC-02
        d = decide(EN_TITLE, unit("Alter Titel", "needs_review"), EN_TITLE, unit("Beispieltitel"))
        self.assertEqual((d.outcome, d.value), ("replaced", unit("Beispieltitel")))

    def test_adds_over_an_english_copy(self):  # AC-02
        d = decide(EN_TITLE, unit("Sample title"), EN_TITLE, unit("Beispieltitel"))
        self.assertEqual((d.outcome, d.value), ("added", unit("Beispieltitel")))

    def test_adds_over_an_empty_value(self):
        self.assertEqual(decide(EN_TITLE, unit(""), EN_TITLE, unit("Beispieltitel")).outcome, "added")

    def test_adds_where_the_catalog_has_no_value(self):
        self.assertEqual(decide(EN_TITLE, None, EN_TITLE, unit("Beispieltitel")).outcome, "added")

    def test_translation_equal_to_the_english_over_an_empty_value(self):  # AC-03 «OK»
        d = decide(unit("OK"), unit(""), unit("OK"), unit("OK"))
        self.assertEqual((d.outcome, d.value), ("added", unit("OK")))

    def test_same_after_respelling_leaves_the_catalog_unchanged(self):  # AC-11
        en = unit("%lld items")
        d = decide(en, unit("%lld Artikel", "needs_review"), en, unit("%d Artikel"))
        self.assertEqual((d.outcome, d.value), ("same", None))

    def test_taken_text_is_respelled_and_translated(self):  # AC-05
        en = unit("%1$@ sent %2$lld")
        d = decide(en, unit("alt"), unit("%1$@ sent %2$lld"), unit("%2$d von %1$@", "needs_review"))
        self.assertEqual(d.value, unit("%2$lld von %1$@"))

    def test_never_returns_an_english_localization(self):  # AC-08
        en = copy.deepcopy(EN_WORDS)
        d = decide(en, None, EN_WORDS, plural(one="%d Wort", other="%d Wörter"))
        self.assertEqual(en, EN_WORDS)
        self.assertNotIn("en", d.value or {})
        self.assertNotEqual(d.value, EN_WORDS)


class DirectionControlTests(unittest.TestCase):  # AC-05
    RECEIVED = unit("Received %@ (%@)")

    def test_an_embedding_override_or_isolate_is_refused(self):
        for ch in "‪‫‬‭‮⁦⁧⁨⁩":
            with self.subTest("U+%04X" % ord(ch)):
                d = decide(self.RECEIVED, None, self.RECEIVED, unit("Erhalten %@ (" + ch + "%@)"))
                self.assertEqual((d.outcome, d.value, d.reason, d.detail),
                                 ("refused", None, "direction-control", "U+%04X" % ord(ch)))

    def test_one_in_a_plural_form_is_refused(self):
        d = decide(EN_WORDS, None, EN_WORDS, plural(one="%d Wort", other="‮%d Wörter"))
        self.assertEqual((d.outcome, d.reason, d.detail), ("refused", "direction-control", "U+202E"))

    def test_one_in_a_substitution_format_is_refused(self):
        service = copy.deepcopy(EN_NOTES)
        service["stringUnit"]["value"] = "⁧%2$#@count@"
        self.assertEqual(decide(EN_NOTES, None, EN_NOTES, service).reason, "direction-control")

    def test_a_direction_mark_is_taken(self):  # the Catalog holds RLMs
        for ch in "‎‏؜":
            with self.subTest("U+%04X" % ord(ch)):
                d = decide(self.RECEIVED, None, self.RECEIVED, unit(ch + "Erhalten %@ (%@)"))
                self.assertEqual((d.outcome, d.value), ("added", unit(ch + "Erhalten %@ (%@)")))


class EnglishChangedTests(unittest.TestCase):  # AC-08, AC-15
    def test_service_english_differs(self):
        d = decide(EN_TITLE, unit("Alter Titel"), unit("Old sample title"), unit("Alter Beispieltitel"))
        self.assertEqual((d.outcome, d.value, d.reason, d.detail), ("refused", None, "english-changed", None))

    def test_service_has_no_english_for_the_key(self):
        self.assertEqual(decide(EN_TITLE, None, None, unit("Titel")).reason, "english-changed")

    def test_placeholder_spelling_alone_is_not_an_english_change(self):
        d = decide(EN_WORDS, None, plural(one="%d word", other="%d words"), plural(one="%d Wort", other="%d Wörter"))
        self.assertEqual(d.outcome, "added")

    def test_english_change_comes_before_a_placeholder_mismatch(self):
        d = decide(unit("%lld items"), None, unit("%lld old items"), unit("%@ Artikel"))
        self.assertEqual(d.reason, "english-changed")

    def test_catalog_plural_but_service_plain(self):
        d = decide(EN_WORDS, None, unit("%lld words"), unit("%lld Wörter"))
        self.assertEqual(d.reason, "english-changed")

    def test_catalog_plain_but_service_plural(self):
        d = decide(unit("%lld words"), None, EN_WORDS, plural(one="%lld Wort", other="%lld Wörter"))
        self.assertEqual(d.reason, "english-changed")

    def test_translation_shape_differs_from_the_english(self):
        # the English is the same, so the reason is not english-changed.
        d = decide(EN_WORDS, None, EN_WORDS, unit("%lld Wörter"))
        self.assertEqual((d.outcome, d.reason, d.detail), ("refused", "plural-form-missing", "missing one, other"))
        d = decide(EN_NOTES, None, EN_NOTES, unit("%1$@ Notizen"))
        self.assertEqual((d.reason, d.detail), ("plural-form-missing", "missing one, other"))
        d = decide(EN_TITLE, None, EN_TITLE, plural(other="Titel"))
        self.assertEqual((d.reason, d.detail), ("placeholder-mismatch", "plural forms, English has none"))
        d = decide(EN_WORDS, None, EN_WORDS, subst("Insgesamt: %#@count@!", "count", 1, "lld", one="%arg", other="%arg"))
        self.assertEqual((d.reason, d.detail), ("placeholder-mismatch", "its plural format differs from the English"))


class PlaceholderTests(unittest.TestCase):  # AC-05
    def test_other_kind(self):
        d = decide(unit("%lld items"), unit("%lld Artikel"), unit("%lld items"), unit("%@ Artikel"))
        self.assertEqual((d.outcome, d.value, d.reason, d.detail),
                         ("refused", None, "placeholder-mismatch",
                          "argument 1 is text/object, English has whole number"))

    def test_missing_argument(self):
        d = decide(unit("Hello %@"), None, unit("Hello %@"), unit("Hallo"))
        self.assertEqual(d.detail, "argument 1 missing")

    def test_extra_argument(self):
        d = decide(unit("%lld items"), None, unit("%lld items"), unit("%lld Artikel %@"))
        self.assertEqual(d.detail, "argument 2 extra")

    def test_one_form_may_omit_the_count(self):
        d = decide(EN_WORDS, None, EN_WORDS, plural(one="ein Wort", other="%d Wörter"))
        self.assertEqual(d.value, plural(one="ein Wort", other="%lld Wörter"))

    def test_other_form_may_not_omit_the_count(self):
        d = decide(EN_WORDS, None, EN_WORDS, plural(one="%d Wort", other="Wörter"))
        self.assertEqual((d.reason, d.detail), ("placeholder-mismatch", "argument 1 missing"))

    def test_placeholder_mismatch_comes_before_a_missing_form(self):
        d = decide(EN_WORDS, None, EN_WORDS, plural(other="%@ слова"), needed=UK, locale="uk")
        self.assertEqual(d.reason, "placeholder-mismatch")


class TouchingWordTests(unittest.TestCase):  # AC-05
    def test_a_code_against_a_word_is_refused_and_the_catalog_keeps_its_value(self):
        d = decide(unit("%@ fee"), unit("Tarifa de %@"), unit("%@ fee"), unit("%@tarifa"), locale="es")
        self.assertEqual((d.outcome, d.value, d.reason, d.detail),
                         ("refused", None, "placeholder-touches-word", 'a format code touches a word: "%@tarifa"'))

    def test_a_stray_digit_before_a_code_is_refused(self):
        d = decide(unit('No matches for "%@"'), None, unit('No matches for "%@"'), unit('Sin coincidencias para "1%@"'),
                   locale="es")
        self.assertEqual(d.detail, 'a format code touches a word: "1%@"')

    def test_every_plural_form_is_checked(self):
        d = decide(EN_WORDS, None, EN_WORDS, plural(one="%lld слово", few="%lldслова", many="%lld слів", other="%lld слова"),
                   needed=UK, locale="uk")
        self.assertEqual((d.reason, d.detail), ("placeholder-touches-word", 'a format code touches a word: "%lldслова"'))

    def test_a_code_set_apart_is_taken(self):
        d = decide(unit("%@ fee"), None, unit("%@ fee"), unit("Tarifa de %@"), locale="es")
        self.assertEqual((d.outcome, d.value), ("added", unit("Tarifa de %@")))

    def test_a_language_without_spaces_is_taken(self):
        d = decide(unit("You will receive %@ Dash"), None, unit("You will receive %@ Dash"), unit("收到%@Dash"),
                   locale="zh_TW")
        self.assertEqual(d.outcome, "added")

    def test_a_code_the_english_also_writes_against_a_word_is_taken(self):
        d = decide(unit("%@x faster"), None, unit("%@x faster"), unit("%@x schneller"))
        self.assertEqual(d.outcome, "added")

    def test_another_argument_glued_beside_one_the_english_glues_is_refused(self):
        en = unit("%@x faster, %@ items")
        d = decide(en, None, en, unit("%@x schneller, %@Artikel"))
        self.assertEqual((d.reason, d.detail), ("placeholder-touches-word", 'a format code touches a word: "%@Artikel"'))

    def test_a_short_word_after_a_count_is_refused(self):
        d = decide(EN_WORDS, None, EN_WORDS, plural(one="%lld palabra", other="%lldde palabras"), locale="es")
        self.assertEqual((d.reason, d.detail), ("placeholder-touches-word", 'a format code touches a word: "%lldde"'))

    def test_a_substitution_form_is_checked_against_its_english_form(self):
        d = decide(EN_TWO, None, EN_TWO, subst2("%1$#@contacts@ / %2$#@updates@", DE_CONTACTS,
                                                ("updates", 2, {"one": "%arg Änderung", "other": "%argÄnderungen"})))
        self.assertEqual(d.detail, 'a format code touches a word: "%argÄnderungen"')

    def test_a_form_the_pull_drops_is_not_checked(self):
        d = decide(EN_WORDS, None, EN_WORDS, plural(one="%lld Wort", other="%lld Wörter", zero="%lld%%Nullen"),
                   locale="de")
        self.assertEqual(d.outcome, "added")

    def test_a_percent_sign_written_against_the_count_is_part_of_it(self):
        en = unit("may differ by up to %lld%% due to price slippage.")
        d = decide(en, None, en, unit("puede diferir hasta en un %lld%%debido a la fluctuación."), locale="es")
        self.assertEqual(d.detail, 'a format code touches a word: "%lld%%debido"')


class WhitespaceAtEdgeTests(unittest.TestCase):  # AC-05: the code joins a text to what comes before or after it
    def test_a_lost_trailing_space_is_refused_and_the_catalog_keeps_its_value(self):
        d = decide(unit("Used at: "), unit("Verwendet am: "), unit("Used at: "), unit("Verwendet am:"), locale="de")
        self.assertEqual((d.outcome, d.value, d.reason, d.detail),
                         ("refused", None, "whitespace-at-edge", "no whitespace at its end, English has some"))

    def test_an_added_leading_space_is_refused(self):
        d = decide(unit("Approve connection to %@?"), None, unit("Approve connection to %@?"),
                   unit(" Zezwolić na połączenie z %@?"), locale="pl")
        self.assertEqual((d.reason, d.detail), ("whitespace-at-edge", "whitespace at its start, English has none"))

    def test_an_added_trailing_newline_or_no_break_space_is_refused(self):
        for text in ("%lld resterende pogingen\n", "%lld resterende pogingen\u00a0"):
            d = decide(EN_WORDS, None, EN_WORDS, plural(one="%lld resterende poging", other=text), locale="nl")
            self.assertEqual((d.reason, d.detail), ("whitespace-at-edge", "whitespace at its end, English has none"), text)

    def test_the_same_edges_are_taken_whatever_the_whitespace(self):
        for text in ("Utilisé à : ", "Utilisé à :\u00a0"):
            d = decide(unit("Used at: "), None, unit("Used at: "), unit(text), locale="fr")
            self.assertEqual(d.outcome, "added", text)

    def test_a_substitution_form_is_checked_against_its_english_form(self):
        d = decide(EN_TWO, None, EN_TWO, subst2("%1$#@contacts@ / %2$#@updates@", DE_CONTACTS,
                                                ("updates", 2, {"one": "%arg Änderung", "other": "%arg Änderungen "})))
        self.assertEqual(d.reason, "whitespace-at-edge")

    def test_a_form_the_pull_drops_is_not_checked_and_one_it_keeps_is(self):
        d = decide(EN_WORDS, None, EN_WORDS, plural(one="%lld Wort", other="%lld Wörter", zero="%lld Nullen "),
                   locale="de")
        self.assertEqual((d.outcome, d.value), ("added", plural(one="%lld Wort", other="%lld Wörter")))
        d = decide(EN_WORDS, None, EN_WORDS, plural(zero="%lld كلمات ", one="%lld كلمة", other="%lld كلمات"),
                   needed={"one", "other"}, locale="ar")
        self.assertEqual(d.reason, "whitespace-at-edge")  # ar keeps its `zero`

    def test_a_word_touching_a_code_is_named_first(self):
        d = decide(unit("%@ fee"), None, unit("%@ fee"), unit("%@tarifa "), locale="es")
        self.assertEqual(d.reason, "placeholder-touches-word")


class PluralTests(unittest.TestCase):  # AC-04, AC-16
    def test_forms_by_category_respelled_and_only_the_needed_ones(self):
        service = plural(other="%d слова", many="%d слів", few="%d слова", one="%d слово", zero="%d нуль")
        d = decide(EN_WORDS, None, EN_WORDS, service, needed=UK, locale="uk")
        self.assertEqual((d.outcome, d.value), ("added", plural(
            one="%lld слово", few="%lld слова", many="%lld слів", other="%lld слова")))

    def test_a_zero_form_is_kept_where_the_locale_has_a_zero_category(self):  # AC-04
        ar = {"one", "two", "few", "many", "other"}  # what Foundation selects for counts other than 0
        service = plural(zero="%d ملاحظات صفر", one="%d ملاحظة", two="%d ملاحظتان", few="%d ملاحظات",
                         many="%d ملاحظة كثيرة", other="%d ملاحظة أخرى")
        d = decide(EN_WORDS, None, EN_WORDS, service, needed=ar, locale="ar")
        self.assertEqual(d.outcome, "added")
        self.assertEqual(d.value["variations"]["plural"]["zero"], unit("%lld ملاحظات صفر"))
        same = decide(EN_WORDS, d.value, EN_WORDS, service, needed=ar, locale="ar")
        self.assertEqual(same.outcome, "same")

    def test_missing_needed_form_refuses_every_form(self):
        old = plural(one="%lld słowo", few="%lld słowa", many="%lld słów", other="%lld słowa")
        d = decide(EN_WORDS, old, EN_WORDS, plural(one="%d słowo", many="%d słów", other="%d słowa"),
                   needed=PL, locale="pl")
        self.assertEqual((d.outcome, d.value, d.reason, d.detail),
                         ("refused", None, "plural-form-missing", "missing few"))

    def test_several_missing_forms_in_category_order(self):
        d = decide(EN_WORDS, None, EN_WORDS, plural(other="%d słowa"), needed=PL, locale="pl")
        self.assertEqual(d.detail, "missing one, few, many")

    def test_english_copy_of_a_counted_phrase(self):
        d = decide(EN_WORDS, plural(one="%lld word", other="%lld words"), EN_WORDS,
                   plural(one="%d Wort", other="%d Wörter"))
        self.assertEqual(d.outcome, "added")

    def test_english_copy_in_a_many_form_locale(self):
        copy_ = plural(one="%lld word", few="%lld words", many="%lld words", other="%lld words")
        d = decide(EN_WORDS, copy_, EN_WORDS, plural(one="%d слово", few="%d слова", many="%d слів", other="%d слова"),
                   needed=UK, locale="uk")
        self.assertEqual(d.outcome, "added")

    def test_english_copy_in_another_shape(self):  # AC-11
        d = decide(EN_WORDS, unit("%lld words"), EN_WORDS, plural(one="%d Wort", other="%d Wörter"))
        self.assertEqual(d.outcome, "added")

    def test_english_copy_with_forms_in_other_categories(self):  # AC-11
        d = decide(EN_WORDS, plural(one="%lld word", other="%lld word"), EN_WORDS,
                   plural(one="%d Wort", other="%d Wörter"))
        self.assertEqual(d.outcome, "added")

    def test_english_copy_mixed_with_empty_forms(self):  # AC-11
        copy_ = plural(one="", few="%lld words", many="", other="%lld words")
        d = decide(EN_WORDS, copy_, EN_WORDS, plural(one="%d слово", few="%d слова", many="%d слів", other="%d слова"),
                   needed=UK, locale="uk")
        self.assertEqual(d.outcome, "added")

    def test_a_copy_of_the_key_is_an_english_copy(self):  # AC-11
        d = pull_merge.decide("de", unit("Continue"), unit("Sample button"), unit("Continue"), unit("Weiter"), DE,
                              key="Sample button")
        self.assertEqual(d.outcome, "added")

    def test_replaced_counted_phrase(self):
        d = decide(EN_WORDS, plural(one="%lld Wortt", other="%lld Wörtter"), EN_WORDS,
                   plural(one="%d Wort", other="%d Wörter"))
        self.assertEqual(d.outcome, "replaced")

    def test_same_counted_phrase(self):
        d = decide(EN_WORDS, plural(one="%lld Wort", other="%lld Wörter"), EN_WORDS,
                   plural(other="%d Wörter", one="%d Wort"))
        self.assertEqual(d.outcome, "same")

    def test_one_form_locale(self):
        d = decide(EN_WORDS, None, EN_WORDS, plural(other="%d 語"), needed={"other"}, locale="ja")
        self.assertEqual(d.value, plural(other="%lld 語"))


class SubstitutionTests(unittest.TestCase):
    def test_substitution_taken_with_english_spelling(self):
        service = subst("%2$#@count@", "count", 2, "lu", one="%1$@ Notiz", other="%1$@ Notizen")
        d = decide(EN_NOTES, None, EN_NOTES, service)
        self.assertEqual(d.value, subst("%2$#@count@", "count", 2, "llu", one="%1$@ Notiz", other="%1$@ Notizen"))

    def test_substitution_missing_form(self):
        service = subst("%2$#@count@", "count", 2, "llu", other="%1$@ нотаток")
        d = decide(EN_NOTES, None, EN_NOTES, service, needed=UK, locale="uk")
        self.assertEqual((d.reason, d.detail), ("plural-form-missing", "missing one, few, many"))

    def test_substitution_placeholder_mismatch(self):
        service = subst("%2$#@count@", "count", 2, "llu", one="%1$d Notiz", other="%1$@ Notizen")
        d = decide(EN_NOTES, None, EN_NOTES, service)
        self.assertEqual((d.reason, d.detail),
                         ("placeholder-mismatch", "argument 1 is whole number, English has text/object"))


class UnreadPercentTests(unittest.TestCase):  # AC-05
    def refused(self, en, value):
        d = decide(en, None, en, value)
        return d.outcome, d.reason, d.detail

    def test_a_code_with_a_digit_other_than_0_to_9_is_refused(self):
        sent, count = unit("Sent %1$@ to %2$@"), unit("%lld a")
        words = plural(one="%lld word", other="%lld words")
        sub = subst("It is %1$#@n@", "n", 1, "lld", one="%arg a", other="%arg as")
        for d1, d2 in ("\u0661\u0662", "\u06f1\u06f2", "\uff11\uff12", "\u0e51\u0e52"):
            for en, value in ((sent, unit("a %%%s$@ b %%%s$@" % (d1, d2))),
                              (sent, unit("a %%1$@ b %%%s$@" % d2)),
                              (sent, unit("a %%1$@ b %%2$@ %%%s$@" % d1)),
                              (count, unit("%%%s$lld b" % d1)), (count, unit("%%%slld b" % d1)),
                              (words, plural(one="%%%s$lld Wort" % d1, other="%lld Wörter")),
                              (words, plural(one="%lld Wort", other="%%%s$lld Wörter" % d1)),
                              (sub, subst("Es %%%s$#@n@" % d1, "n", 1, "lld", one="%arg q", other="%arg qs")),
                              (sub, subst("Es %1$#@n@", "n", 1, "lld", one="%arg q", other="%%%s$lld qs" % d1))):
                for local in (None, en):
                    d = decide(en, local, en, value)
                    self.assertEqual((d.outcome, d.value), ("refused", None), value)

    def test_such_a_code_is_refused_when_the_english_takes_no_argument_too(self):
        plain, words = unit("Hello"), plural(one="one word", other="words")
        sub = subst("It is %1$#@n@", "n", 1, "lld", one="one", other="many")
        for digit in "\u0661\u06f1\uff11\u0e51":
            for en, value in ((plain, unit("Hallo %%%s$@" % digit)), (plain, unit("Hallo %%%s$#@n@" % digit)),
                              (plain, unit("Hallo %%.%sf" % digit)), (plain, unit("Hallo %%1%s$@" % digit)),
                              (plain, unit("100%%%% %%%s$@" % digit)),
                              (words, plural(one="ein Wort", other="%%%s$lld Wörter" % digit)),
                              (sub, subst("Es %1$#@n@", "n", 1, "lld", one="%%%s$lld" % digit, other="viele"))):
                d = decide(en, None, en, value)
                self.assertEqual((d.outcome, d.reason), ("refused", "placeholder-mismatch"), value)
            for text in ("Hallo %%" + digit + "$@", "50% " + digit, digit + "% d"):
                self.assertEqual(decide(plain, None, plain, unit(text)).outcome, "added", text)

    def test_a_percent_no_code_accounts_for_is_refused(self):
        en = unit("%1$@ for %2$@ (%3$@%% discount)")
        for tail, code in (("(%3$@% de descuento)", "% d"), ("(%3$@%% %.f)", "%.f"), ("(%3$@%% %*2$d)", "%*2"), ("(%3$@ %)", "%)"),
                           ("(%3$@%% %.*f)", "%.*"), ("(%3$@ %", "%")):
            outcome, reason, detail = self.refused(en, unit("%1$@ %2$@ " + tail))
            self.assertEqual((outcome, reason), ("refused", "placeholder-mismatch"), tail)
            self.assertIn('"%s' % code, detail, tail)
        self.assertEqual(self.refused(unit("%lld left"), unit("%*d übrig"))[2],
                         'a percent that is no format code: "%*d"')

    def test_a_hex_float_is_an_argument(self):
        for tail in ("(%3$@%% %a)", "(%3$@%% %A)"):
            self.assertEqual(self.refused(unit("%1$@ for %2$@ (%3$@%% discount)"), unit("%1$@ %2$@ " + tail))[:2],
                             ("refused", "placeholder-mismatch"), tail)
        self.assertEqual(self.refused(unit("Value: %a"), unit("Wert:")), ("refused", "placeholder-mismatch", "argument 1 missing"))
        self.assertEqual(self.refused(unit("%a of %@"), unit("von %@"))[:2], ("refused", "placeholder-mismatch"))
        self.assertEqual(decide(unit("%a of %@"), None, unit("%a of %@"), unit("%f von %@")).value, unit("%a von %@"))

    def test_a_width_argument_the_translation_lacks_is_refused(self):
        self.assertEqual(self.refused(unit("%*lld left"), unit("%lld übrig"))[:2], ("refused", "placeholder-mismatch"))
        self.assertEqual(decide(unit("%lld left"), None, unit("%lld left"), unit("%d übrig")).value, unit("%lld übrig"))

    def test_it_is_refused_in_every_plural_form(self):
        one = plural(one="%lld word%%", other="%lld words%%")
        for forms in ({"one": "%lld% debido", "other": "%lld W%%"}, {"one": "%lld W", "other": "%lld% debido"}):
            self.assertEqual(self.refused(one, plural(**forms))[1], "placeholder-mismatch", forms)
        for form in ("%arg% debido", "%arg %.f"):
            self.assertEqual(self.refused(EN_TWO, subst2("%1$#@contacts@ / %2$#@updates@", DE_CONTACTS,
                             ("updates", 2, {"one": form, "other": form})))[1], "placeholder-mismatch", form)
        self.assertEqual(self.refused(EN_TWO, subst2("%1$#@contacts@ % de %2$#@updates@", DE_CONTACTS,
                                                     DE_UPDATES))[1], "placeholder-mismatch")

    def test_a_code_that_takes_a_second_argument_is_refused_in_every_text_of_a_read_list(self):
        def read(english, key, fmt, **forms):
            body = {"NSStringFormatSpecTypeKey": "NSStringPluralRuleType", "NSStringFormatValueTypeKey": "lld"}
            data = plistlib.dumps({key: {"NSStringLocalizedFormatKey": fmt, "n": dict(body, **forms)}})
            return apple_lists.read_locale("", data, "de.lproj", {key: english})[key]
        en = subst("%1$lld and %2$#@n@", "n", 2, "lld", one="%arg word", other="%arg words")
        for code in ("%*d", "%2$*d", "%*lld", "%2$.*f"):
            for forms in ({"one": "eins", "other": code + " Wörter"}, {"one": code + " Wort", "other": "%2$lld Wörter"},
                          {"one": "eins", "other": "%2$lld und " + code}):
                got = read(en, "k", "%1$lld und %2$#@n@", **forms)
                self.assertEqual(self.refused(en, got)[:2], ("refused", "placeholder-mismatch"), (code, forms))
            got = read(en, "k", code + " und %2$#@n@", one="%2$lld Wort", other="%2$lld Wörter")
            self.assertEqual(self.refused(en, got)[1], "placeholder-mismatch", code)
            got = read(EN_WORDS, "w", "%#@n@", one="eins", other=code + " Wörter")
            self.assertEqual(self.refused(EN_WORDS, got)[1], "placeholder-mismatch", code)

    def test_a_service_english_with_such_a_code_is_another_english(self):  # AC-15
        self.assertEqual(decide(unit("%lld a"), None, unit("%*lld a"), unit("%lld b")).reason, "english-changed")
        en = subst("%1$#@n@", "n", 1, "lld", one="%arg a", other="%arg as")
        service = subst("%1$#@n@", "n", 1, "lld", one="%arg a", other="%*lld as")
        self.assertEqual(decide(en, None, service, en).reason, "english-changed")
        self.assertEqual(decide(unit("%*lld a"), None, unit("%*lld a"), unit("b")).reason, "placeholder-mismatch")
        self.assertEqual(decide(unit("%1$lld a"), None, unit("%1$*lld a"), unit("%1$lld b")).reason, "english-changed")
        en = plural(one="%lld a", other="%lld as")
        service = plural(one="%lld a", other="%*lld as")
        self.assertEqual(decide(en, None, service, en).reason, "english-changed")

    def test_a_service_english_without_the_catalog_s_width_argument_is_another_english(self):  # AC-15
        self.assertEqual(decide(unit("%*lld a"), None, unit("%lld a"), unit("%lld b")).reason, "english-changed")
        self.assertEqual(decide(unit("%1$@ %2$*lld"), None, unit("%1$@ %2$lld"), unit("%1$@ %2$lld b")).reason,
                         "english-changed")

    def test_a_service_english_with_such_a_code_beside_another_is_another_english(self):  # AC-15
        for service in ("%1$*lld of %2$lld", "%1$lld of %2$*lld"):
            self.assertEqual(decide(unit("%1$lld of %2$lld"), None, unit(service), unit("%1$lld von %2$lld")).reason,
                             "english-changed", service)

    def test_a_star_that_is_no_part_of_a_code_is_text(self):  # AC-02
        en, service = unit("%lld a *"), unit("%d a *")
        self.assertEqual(decide(en, None, service, unit("%d b *")).value, unit("%lld b *"))

    def test_a_held_back_code_is_not_its_correction(self):  # AC-15: the correction is taken
        en = subst("%1$#@n@", "n", 1, "lld", one="%arg a", other="%arg as")
        entry_of = lambda other: {"k": apple_lists.read_locale("", plistlib.dumps({"k": {
            "NSStringLocalizedFormatKey": "%1$#@n@", "n": {
                "NSStringFormatSpecTypeKey": "NSStringPluralRuleType", "NSStringFormatValueTypeKey": "lld",
                "one": "%1$lld b", "other": other}}}), "de", {"k": en})["k"]}
        bad, good = entry_of("%1$*lld bs"), entry_of("%1$lld bs")
        last = ({"k": pull_merge.value_json(en)}, {("de", "k"): pull_merge.value_json(bad["k"])})
        catalog = {"strings": {"k": entry(en=en, de=unit("%lld alt"))}}
        _, summary = pull_merge.merge(catalog, {"k": en}, {"de": good}, {"keys": {}}, {"de": DE}, last)
        self.assertEqual([r.outcome for r in summary.rows], ["replaced"])

    def test_prose_and_escaped_percents_are_taken(self):
        for en, value in ((unit("50% off"), unit("50% de descuento")), (unit("%lld%% off"), unit("%lld%% de")),
                          (unit("~%.0f%%"), unit("≈%.0f%%"))):
            self.assertEqual(self.refused(en, value)[0], "added", value)

    def test_a_form_naming_a_variable_its_english_form_lacks_is_refused(self):
        self.assertEqual(self.refused(EN_WORDS, plural(one="%lld W", other="%lld %#@count@ W")),
                         ("refused", "placeholder-mismatch", "extra variable count"))
        form = "%arg %1$#@contacts@"
        self.assertEqual(self.refused(EN_TWO, subst2("%1$#@contacts@ / %2$#@updates@", DE_CONTACTS,
                                                     ("updates", 2, {"one": form, "other": form})))[2],
                         "extra variable contacts")
        self.assertEqual(self.refused(unit("Title"), unit("%#@count@"))[2], "extra variable count")


class CountTests(unittest.TestCase):  # AC-05
    def updates(self, form):
        d = decide(EN_TWO, None, EN_TWO, subst2("%1$#@contacts@ / %2$#@updates@", DE_CONTACTS,
                                                ("updates", 2, {"one": form, "other": form})))
        return d.outcome, d.detail

    def test_text_may_follow_the_count_directly(self):
        for form in ("%arg개", "%arg件", "%arg%%"):
            self.assertEqual(self.updates(form), ("added", None), form)
        # `%lldd` of a service form is the count and a letter, not another code; the letter touches it
        self.assertEqual(self.updates("%argd"), ("refused", 'a format code touches a word: "%argd"'))

    def test_an_escaped_percent_is_not_the_count(self):
        self.assertEqual(self.updates("%%arg"), ("refused", "argument 2 missing"))


class EnglishCountSpellingTests(unittest.TestCase):  # AC-02, AC-15
    def test_a_substitution_without_argnum_is_left_as_it_is(self):
        value = {"stringUnit": {"state": "translated", "value": "%#@n@"}, "substitutions": {"n": {
            "formatSpecifier": "lld", "variations": {"plural": {"other": {"stringUnit": {
                "state": "translated", "value": "%lld x"}}}}}}}
        self.assertEqual(pull_merge._normal(value), value)
        english = {"variations": {"plural": {"other": {"stringUnit": {"state": "translated", "value": "%lld x"}}}}}
        service = {"variations": {"plural": {"other": {"stringUnit": {"state": "translated", "value": "%lld y"}}}}}
        self.assertEqual(pull_merge.decide("de", english, value, english, service, {"other"}).outcome, "replaced")
        self.assertEqual(pull_merge.decide("de", value, None, None, None, {"other"}).outcome, "kept")
        self.assertEqual(pull_merge.decide("de", value, None, value, value, {"other"}).outcome, "refused")

    def test_only_the_count_of_its_own_argument_becomes_the_argument(self):  # AC-05
        self.assertEqual(pull_merge.placeholders.to_arg("%1$lld x", 2), "%1$lld x")

    def test_the_count_of_an_english_form_is_the_count_however_it_is_spelled(self):
        for arg, fmt in ((1, "%1$#@n@"), (2, "%1$@ %2$#@n@")):
            for spelled in ("%lld", "%%%d$lld" % arg, "%arg"):
                english = subst(fmt, "n", arg, "lld", one=spelled + " card", other=spelled + " cards")
                entry = apple_lists.stringsdict_entry("k", english)
                read = apple_lists.read_locale("", plistlib.dumps({"k": entry}), "en.lproj", {"k": english})["k"]
                de = subst(fmt, "n", arg, "lld", one="%arg Karte", other="%arg Karten")
                d = decide(english, None, read, de)
                self.assertEqual((d.outcome, d.reason), ("added", None), (arg, spelled))
                self.assertEqual(d.value, de)
                self.assertEqual(decide(english, d.value, read, de).outcome, "same")
                local = subst(fmt, "n", arg, "lld", one=spelled + " Karte", other=spelled + " Karten")
                self.assertEqual(decide(english, local, read, de).outcome, "same")
                _, summary = pull_merge.merge({"strings": {"k": {"localizations": {"en": english}}}}, {"k": read}, {},
                                              {"keys": {}}, {})
                self.assertEqual(summary.english_differences, [])
                self.assertEqual(decide(english, copy.deepcopy(english), read, de).outcome, "added")


def subst2(fmt, *variables):
    """A substitutions value of several variables: (name, argNum, {category: text}) each."""
    return {"stringUnit": {"state": "translated", "value": fmt},
            "substitutions": {name: {"argNum": arg, "formatSpecifier": "lu",
                                     "variations": {"plural": {c: unit(v) for c, v in forms.items()}}}
                              for name, arg, forms in variables}}


EN_TWO = subst2("%1$#@contacts@ / %2$#@updates@",
                ("contacts", 1, {"one": "%arg contact", "other": "%arg contacts"}),
                ("updates", 2, {"one": "%arg update", "other": "%arg updates"}))
DE_CONTACTS = ("contacts", 1, {"one": "%arg Kontakt", "other": "%arg Kontakte"})
DE_UPDATES = ("updates", 2, {"one": "%arg Änderung", "other": "%arg Änderungen"})


class SubstitutionVariablesTests(unittest.TestCase):  # AC-16, AC-04
    def test_every_english_variable_is_taken(self):
        d = decide(EN_TWO, None, EN_TWO, subst2("%1$#@contacts@ / %2$#@updates@", DE_CONTACTS, DE_UPDATES))
        self.assertEqual((d.outcome, sorted(d.value["substitutions"])), ("added", ["contacts", "updates"]))

    def test_a_missing_variable_is_refused(self):
        d = decide(EN_TWO, None, EN_TWO, subst2("%1$#@contacts@ / %2$#@updates@", DE_CONTACTS))
        self.assertEqual((d.outcome, d.reason, d.detail), ("refused", "plural-form-missing", "missing variable updates"))

    def test_an_extra_variable_is_refused(self):
        extra = ("extra", 3, {"one": "%arg x", "other": "%arg xs"})
        d = decide(EN_TWO, None, EN_TWO, subst2("%1$#@contacts@ / %2$#@updates@ %3$#@extra@",
                                                DE_CONTACTS, DE_UPDATES, extra))
        self.assertEqual((d.outcome, d.reason, d.detail), ("refused", "plural-form-missing", "extra variable extra"))

    def test_a_variable_only_the_format_or_only_the_substitutions_hold_is_refused(self):
        extra = ("extra", 3, {"one": "%arg x", "other": "%arg xs"})
        for value in (subst2("%1$#@contacts@ / %2$#@updates@", DE_CONTACTS, DE_UPDATES, extra),
                      subst2("%1$#@contacts@ / %2$#@updates@ %3$#@extra@", DE_CONTACTS, DE_UPDATES)):
            d = decide(EN_TWO, None, EN_TWO, value)
            self.assertEqual((d.outcome, d.reason, d.detail), ("refused", "plural-form-missing", "extra variable extra"))

    def test_an_english_with_other_forms_is_another_english(self):  # AC-15
        value = plural(one="%lld Wort", other="%lld Wörter")
        for service_en in (plural(other="%lld words"), plural(one="%lld word", few="%lld words", other="%lld words")):
            self.assertEqual(decide(EN_WORDS, None, service_en, value).reason, "english-changed")

    def test_a_variable_the_format_leaves_out_is_refused(self):
        d = decide(EN_TWO, None, EN_TWO, subst2("%1$#@contacts@", DE_CONTACTS, DE_UPDATES))
        self.assertEqual((d.outcome, d.reason, d.detail), ("refused", "plural-form-missing", "missing variable updates"))

    def test_a_variable_bound_to_another_argument_is_refused(self):
        swapped = subst2("%2$#@contacts@ / %1$#@updates@", ("contacts", 2, DE_CONTACTS[2]), ("updates", 1, DE_UPDATES[2]))
        d = decide(EN_TWO, None, EN_TWO, swapped)
        self.assertEqual((d.outcome, d.reason, d.detail),
                         ("refused", "placeholder-mismatch", "variable contacts takes argument 2, English has 1"))

    def test_a_format_naming_a_variable_at_another_argument_is_refused(self):
        # The substitutions keep the English binding, the format reads contacts from argument 2.
        d = decide(EN_TWO, None, EN_TWO, subst2("%2$#@contacts@ / %2$#@updates@", DE_CONTACTS, DE_UPDATES))
        self.assertEqual((d.outcome, d.reason, d.detail),
                         ("refused", "placeholder-mismatch", "variable contacts takes argument 2, English has 1"))

    def test_an_argument_mismatch_is_named_before_a_missing_variable(self):  # the order of TRANSLATION_SYNC.md §6.2
        d = decide(EN_TWO, None, EN_TWO, subst2("%2$#@contacts@", ("contacts", 2, DE_CONTACTS[2])))
        self.assertEqual((d.reason, d.detail), ("placeholder-mismatch", "variable contacts takes argument 2, English has 1"))

    def test_an_unnumbered_code_of_a_form_counts_from_the_variables_argument(self):  # AC-05, as Foundation
        for form in ("%@ Notizen", "%@ %arg"):  # `%@` reads argument 2, the count: the app would crash
            d = decide(EN_NOTES, None, EN_NOTES, subst("%2$#@count@", "count", 2, "llu", one=form, other=form))
            self.assertEqual((d.outcome, d.reason), ("refused", "placeholder-mismatch"), form)

    def test_an_other_form_without_the_count_is_refused(self):  # AC-05
        d = decide(EN_TWO, None, EN_TWO, subst2("%1$#@contacts@ / %2$#@updates@", DE_CONTACTS,
                                                ("updates", 2, {"one": "Änderung", "other": "Änderungen"})))
        self.assertEqual((d.outcome, d.reason, d.detail), ("refused", "placeholder-mismatch", "argument 2 missing"))

    def test_reordered_variables_keeping_their_arguments_are_taken(self):
        d = decide(EN_TWO, None, EN_TWO, subst2("%2$#@updates@ / %1$#@contacts@", DE_CONTACTS, DE_UPDATES))
        self.assertEqual(d.outcome, "added")


EN_POOL = subst("The pool is growing (%1$lld of %2$#@deposits@). Try again.", "deposits", 2, "lld",
                one="%arg deposit", other="%arg deposits")
DE_DEPOSITS = {"one": "%arg Einzahlung", "other": "%arg Einzahlungen"}
DE_POOL = "Der Pool wächst (%1$lld von %2$#@deposits@). Erneut versuchen."


class FormatLeftInEnglishTests(unittest.TestCase):  # AC-02, AC-03
    LOCAL = unit("Der Pool wächst noch (%1$lld von %2$lld Einzahlungen).")

    def pool(self, fmt, **forms):
        return decide(EN_POOL, self.LOCAL, EN_POOL, subst(fmt, "deposits", 2, "lld", **(forms or DE_DEPOSITS)))

    def test_translated_forms_in_the_english_format_are_refused(self):
        d = self.pool(EN_POOL["stringUnit"]["value"])
        self.assertEqual((d.outcome, d.value, d.reason, d.detail),
                         ("refused", None, "format-in-english", "the text around the plural variable is English"))

    def test_the_spelling_of_codes_spaces_and_punctuation_does_not_make_it_a_translation(self):
        for fmt in ("The pool is growing (%lld of %2$#@deposits@). Try again.",
                    "The pool is growing (%1$ld of %2$#@deposits@).  Try again",
                    "the pool is growing (%2$#@deposits@ of %1$lld)! Try again."):
            self.assertEqual(self.pool(fmt).reason, "format-in-english", fmt)

    def test_the_whole_phrase_in_english_is_refused(self):  # a filled-in English source is no translation
        self.assertEqual(self.pool(EN_POOL["stringUnit"]["value"], one="%arg deposit", other="%arg deposits").reason,
                         "format-in-english")

    def test_a_translated_format_is_taken(self):
        self.assertEqual(self.pool(DE_POOL).outcome, "replaced")

    def test_a_format_that_shares_some_words_with_the_english_is_taken(self):
        en = subst("The pool holds %1$#@n@ now", "n", 1, "lld", one="%arg coin", other="%arg coins")
        for fmt in ("The Pool heißt jetzt %1$#@n@", "Der pool holds %1$#@n@ now", "The pool holds %1$#@n@ jetzt"):
            service = subst(fmt, "n", 1, "lld", one="%arg Münze", other="%arg Münzen")
            self.assertEqual(decide(en, None, en, service).outcome, "added", fmt)

    def test_a_format_of_codes_and_variables_alone_is_taken(self):
        self.assertEqual(decide(EN_TWO, None, EN_TWO, subst2("%1$#@contacts@ / %2$#@updates@", DE_CONTACTS,
                                                             DE_UPDATES)).outcome, "added")

    def test_a_missing_form_is_named_first(self):  # the order of TRANSLATION_SYNC.md §6.2
        self.assertEqual(self.pool(EN_POOL["stringUnit"]["value"], other="%arg Einzahlungen").reason,
                         "plural-form-missing")

    def test_current_and_moved_key_on_every_pull(self):  # AC-09, AC-15
        half = subst(EN_POOL["stringUnit"]["value"], "deposits", 2, "lld", **DE_DEPOSITS)
        catalog = {"strings": {"pool %lld": entry(en=EN_POOL, de=self.LOCAL)}}
        key_map = {"keys": {"pool %d": ["pool %lld"]}}
        seen = {"pool %lld": pull_merge.value_json(EN_POOL)}
        pending = {("de", "pool %lld"): pull_merge.value_json(subst(DE_POOL, "deposits", 2, "lld", **DE_DEPOSITS))}
        for key in ("pool %lld", "pool %d"):
            for last in (None, (seen, {}), (seen, pending)):
                with self.subTest(key=key, last=last):
                    merged, summary = pull_merge.merge(catalog, {key: EN_POOL}, {"de": {key: half}}, key_map,
                                                       {"de": DE}, last)
                    self.assertEqual([(r.outcome, r.reason) for r in summary.rows], [("refused", "format-in-english")])
                    self.assertEqual(merged, catalog)
                    self.assertEqual(summary.pending, [])  # re-translating the format alone must be enough


class SameWordingTests(unittest.TestCase):  # AC-11: a row is added or replaced only when a shown form differs
    WORDS_CS = dict(one="%lld slovo", few="%lld slova", other="%lld slov")
    CS = {"one", "few", "other"}

    def words(self, local, service, needed=DE, locale="de"):
        return decide(EN_WORDS, local, EN_WORDS, service, needed, locale).outcome

    def test_a_plain_value_stands_for_every_form(self):
        self.assertEqual(self.words(unit("%lld 票"), plural(other="%lld 票"), {"other"}, "ko"), "same")
        self.assertEqual(self.words(unit("%lld Wort"), plural(one="%lld Wort", other="%lld Wort")), "same")
        self.assertEqual(self.words(unit("%lld Wörter"), plural(one="%lld Wort", other="%lld Wörter")), "replaced")

    def test_a_form_no_count_selects_does_not_count(self):
        self.assertEqual(self.words(plural(many="%lld slova", **self.WORDS_CS), plural(**self.WORDS_CS), self.CS, "cs"),
                         "same")

    def test_a_different_needed_form_is_a_change(self):
        for category in self.WORDS_CS:
            local = dict(self.WORDS_CS, **{category: "%lld jinak"})
            self.assertEqual(self.words(plural(**local), plural(**self.WORDS_CS), self.CS, "cs"), "replaced", category)

    def test_a_missing_needed_form_is_written(self):  # AC-04
        self.assertEqual(self.words(plural(other="%lld Wort"), plural(one="%lld Wort", other="%lld Wort")), "replaced")

    def test_a_zero_form_is_shown_wherever_it_is_offered(self):
        forms, zero = dict(one="%lld Wort", other="%lld Wörter"), {"zero": "keine Wörter"}
        self.assertEqual(self.words(plural(**forms, **zero), plural(**forms)), "replaced")
        ar = dict(one="%lld a", two="%lld b", few="%lld c", many="%lld d", other="%lld e")
        self.assertEqual(self.words(plural(**ar), plural(zero="لا", **ar), set(ar), "ar"), "replaced")
        self.assertEqual(self.words(plural(zero="لا", **ar), plural(zero="لا", **ar), set(ar), "ar"), "same")
        self.assertEqual(self.words(unit("%lld x"), plural(zero="leer", **{c: "%lld x" for c in ar}), set(ar), "ar"),
                         "replaced")

    AR = dict(one="%lld a", two="%lld b", few="%lld c", many="%lld d", other="%lld e")

    def test_a_zero_form_that_reads_as_the_form_shown_for_0_is_no_change(self):
        for local, service in ((dict(self.AR, zero="%lld e"), self.AR), (self.AR, dict(self.AR, zero="%lld e"))):
            self.assertEqual(self.words(plural(**local), plural(**service), set(self.AR), "ar"), "same")
        self.assertEqual(self.words(unit("%lld x"), plural(zero="%lld x", **{c: "%lld x" for c in self.AR}),
                                    set(self.AR), "ar"), "same")

    def test_without_a_zero_form_0_shows_the_form_its_locale_selects(self):
        uk = dict(one="%lld a", few="%lld b", many="%lld c", other="%lld d")
        for zero, outcome in (("%lld c", "same"), ("%lld d", "replaced")):
            self.assertEqual(decide(EN_WORDS, plural(zero=zero, **uk), EN_WORDS, plural(**uk), UK, "uk",
                                    at_zero="many").outcome, outcome)

    def test_a_dropped_zero_form_that_is_shown_is_a_change(self):  # not a CLDR zero language: the form is not taken
        forms = dict(zero="keine", one="%lld Wort", other="%lld Wörter")
        self.assertEqual(self.words(plural(**forms), plural(**forms)), "replaced")

    def test_a_needed_zero_form_the_catalog_lacks_is_written(self):  # AC-04
        lv = dict(one="%lld a", other="%lld b")
        self.assertEqual(decide(EN_WORDS, plural(**lv), EN_WORDS, plural(zero="%lld b", **lv), {"zero", "one", "other"},
                                "lv", at_zero="other").outcome, "replaced")

    def test_the_merge_uses_the_form_each_locale_selects_for_0(self):
        uk = dict(one="%lld a", few="%lld b", many="%lld c", other="%lld d")
        catalog = {"strings": {"%lld words": entry(en=EN_WORDS, uk=plural(zero="%lld c", **uk))}}
        for at_zero, outcome in ({"uk": "many"}, "same"), ({"uk": "other"}, "replaced"):
            _, summary = pull_merge.merge(catalog, {"%lld words": EN_WORDS}, {"uk": {"%lld words": plural(**uk)}},
                                          {"keys": {}}, {"uk": UK}, None, at_zero)
            self.assertEqual([r.outcome for r in summary.rows], [outcome])

    def test_equal_texts_that_show_another_argument_or_spelling_are_a_change(self):  # AC-02
        service = subst(DE_POOL, "deposits", 2, "lld", **DE_DEPOSITS)
        for field, value in (("argNum", 1), ("formatSpecifier", "x")):
            local = copy.deepcopy(service)
            local["substitutions"]["deposits"][field] = value
            self.assertEqual(decide(EN_POOL, local, EN_POOL, service).outcome, "replaced", field)
        self.assertEqual(decide(EN_POOL, copy.deepcopy(service), EN_POOL, service).outcome, "same")

    def test_an_equal_value_is_same_whatever_its_texts_name(self):  # AC-11
        en = subst2("%1$#@a@ and %2$#@b@", ("a", 1, {"one": "%arg x of %2$#@b@", "other": "%arg xs of %2$#@b@"}),
                    ("b", 2, {"one": "%arg y", "other": "%arg ys"}))
        de = subst2("%1$#@a@ und %2$#@b@", ("a", 1, {"one": "%arg x von %2$#@b@", "other": "%arg xs von %2$#@b@"}),
                    ("b", 2, {"one": "%arg z", "other": "%arg zs"}))
        for english, value in ((en, de), (unit("%#@x@ hi"), unit("%#@x@ hallo"))):
            taken = decide(english, None, english, value)
            self.assertEqual(taken.outcome, "added")
            self.assertEqual(decide(english, taken.value, english, value).outcome, "same")
            local = copy.deepcopy(taken.value)
            (local.get("stringUnit") or local["substitutions"]["a"]["variations"]["plural"]["one"]["stringUnit"])["state"] = "new"
            self.assertEqual(decide(english, local, english, value).outcome, "same")
        self.assertEqual(decide(unit("%#@x@ hi"), unit("hallo"), unit("%#@x@ hi"), unit("%#@x@ hallo")).outcome, "replaced")
        for field, changed in (("argNum", 2), ("formatSpecifier", "x")):
            other = copy.deepcopy(decide(en, None, en, de).value)
            other["substitutions"]["a"][field] = changed
            self.assertEqual(decide(en, other, en, de).outcome, "replaced", field)

    def test_a_plural_variable_named_like_a_workflow_field_is_compared(self):  # AC-02, AC-11
        for name in ("state", "stringUnit", "value", "variations", "substitutions"):
            en = subst("It is %%1$#@%s@ now" % name, name, 1, "lld", one="%arg old", other="%arg olds")
            fmt = "Es %%1$#@%s@ jetzt" % name
            local = subst(fmt, name, 1, "lld", one="%arg Alt", other="%arg Alte")
            service = subst(fmt, name, 1, "lld", one="%arg Neu", other="%arg Neue")
            taken = decide(en, local, en, service)
            self.assertEqual(taken.outcome, "replaced", name)
            unit_state = copy.deepcopy(taken.value)
            unit_state["stringUnit"]["state"] = "new"
            unit_state["substitutions"][name]["variations"]["plural"]["one"]["stringUnit"]["state"] = "needs_review"
            self.assertEqual(decide(en, unit_state, en, service).outcome, "same", name)

    def test_the_numbering_of_the_arguments_is_no_change(self):
        self.assertEqual(decide(unit("%@ of %@"), unit("%1$@ von %2$@"), unit("%@ of %@"), unit("%@ von %@")).outcome,
                         "same")
        self.assertEqual(decide(unit("%@ of %@"), unit("%2$@ von %1$@"), unit("%@ of %@"), unit("%@ von %@")).outcome,
                         "replaced")

    def test_a_plain_value_and_a_phrase_with_substitutions(self):
        needed, service = {"other"}, subst("池 (%1$lld / %2$#@deposits@)", "deposits", 2, "lld", other="%arg 件")
        self.assertEqual(decide(EN_POOL, unit("池 (%1$lld / %2$lld 件)"), EN_POOL, service, needed, "ja").outcome, "same")
        self.assertEqual(decide(EN_POOL, unit("池 (%2$lld / %1$lld 件)"), EN_POOL, service, needed, "ja").outcome,
                         "replaced")
        self.assertEqual(decide(EN_POOL, unit("池 (%lld / %lld 件)"), EN_POOL, service, needed, "ja").outcome, "same")

    def test_every_variable_of_a_phrase_is_compared(self):
        service = subst2("%1$#@contacts@ / %2$#@updates@", DE_CONTACTS, DE_UPDATES)
        unselected = dict(DE_UPDATES[2], many="%arg xx")
        local = subst2("%1$#@contacts@ / %2$#@updates@", DE_CONTACTS, ("updates", 2, unselected))
        self.assertEqual(decide(EN_TWO, local, EN_TWO, service).outcome, "same")
        for other in (("updates", 2, dict(DE_UPDATES[2], one="%arg anders")),
                      ("updates", 2, dict(DE_UPDATES[2], zero="nichts"))):
            local = subst2("%1$#@contacts@ / %2$#@updates@", DE_CONTACTS, other)
            self.assertEqual(decide(EN_TWO, local, EN_TWO, service).outcome, "replaced")

    def test_a_phrase_with_substitutions_equals_the_forms_it_shows(self):
        local = subst("%1$#@n@", "n", 1, "lld", one="%arg Wort", other="%arg Wörter")
        self.assertEqual(self.words(local, plural(one="%lld Wort", other="%lld Wörter")), "same")
        local["substitutions"]["n"]["variations"]["plural"]["one"] = unit("%arg Wörtchen")
        self.assertEqual(self.words(local, plural(one="%lld Wort", other="%lld Wörter")), "replaced")

    def test_a_broken_local_value_is_replaced(self):
        good = plural(one="%lld Wort", other="%lld Wörter")
        for local in (plural(one="d% Wort", other="%Id Wörter"), unit("%3$lld"), plural(one="Wort", other="Wörter"),
                      unit("%#@n@"), plural(one="%#@n@", other="%lld Wörter"), plural(one="%lld Wort"),
                      subst("%1$#@n@", "n", 1, "lld", one="%#@m@", other="%arg Wörter"),
                      subst("%1$#@n@", "n", 1, "lld", one="%#@n@", other="%arg Wörter"),
                      subst("%1$#@n@ %2$#@gone@", "n", 1, "lld", one="%arg Wort", other="%arg Wörter")):
            self.assertEqual(self.words(local, good), "replaced", local)
        no_arg = subst("%1$#@n@", "n", 1, "lld", one="%arg Wort", other="%arg Wörter")
        del no_arg["substitutions"]["n"]["argNum"]
        self.assertEqual(self.words(no_arg, good), "replaced")
        no_specifier = subst("%1$#@n@", "n", 1, "lld", one="%arg Wort", other="%arg Wörter")
        del no_specifier["substitutions"]["n"]["formatSpecifier"]
        self.assertEqual(self.words(no_specifier, good), "replaced")

    def test_the_forms_of_a_local_value_where_the_english_has_none(self):
        local = plural(one="%lld Titel", many="%lld anders", other="%lld Titel")
        self.assertEqual(decide(unit("%lld title"), local, unit("%lld title"), unit("%lld Titel")).outcome, "same")

    def test_the_count_of_a_local_form_is_the_count_however_it_is_spelled(self):
        service = subst(DE_POOL, "deposits", 2, "lld", **DE_DEPOSITS)
        local = subst(DE_POOL, "deposits", 2, "lld", many="x", one="%lld Einzahlung", other="%lld Einzahlungen")
        self.assertEqual(decide(EN_POOL, local, EN_POOL, service).outcome, "same")

    def test_a_local_count_spelled_otherwise_is_a_change(self):  # AC-11
        service = subst(DE_POOL, "deposits", 2, "lld", **DE_DEPOSITS)
        for code, outcome in (("%05lld", "replaced"), ("%x", "replaced"), ("%d", "replaced"), ("%2$05lld", "replaced"),
                              ("%lld", "same"), ("%2$lld", "same"), ("%arg", "same")):
            local = subst(DE_POOL, "deposits", 2, "lld", one="%arg Einzahlung", other=code + " Einzahlungen")
            self.assertEqual(decide(EN_POOL, local, EN_POOL, service).outcome, outcome, code)

    def test_the_count_is_spelled_as_its_own_substitution_spells_it(self):  # AC-11
        for spec, code, outcome in (("x", "%x", "same"), ("x", "%lld", "replaced"), ("llu", "%llu", "same"),
                                    ("llu", "%lld", "replaced"), ("d", "%d", "same"), ("d", "%lld", "replaced")):
            en = subst("%1$#@n@", "n", 1, spec, one="%arg a", other="%arg as")
            service = subst("%1$#@n@", "n", 1, spec, one="%arg q", other="%arg qs")
            local = subst("%1$#@n@", "n", 1, spec, one="%arg q", other=code + " qs")
            self.assertEqual(decide(en, local, en, service).outcome, outcome, (spec, code))

    def test_the_count_of_an_english_form_is_the_count_whatever_its_specifier(self):  # AC-02
        en = subst("%1$#@n@", "n", 1, "lld", one="%d a", other="%d as")
        service_en = subst("%1$#@n@", "n", 1, "lld", one="%arg a", other="%arg as")
        de = subst("%1$#@n@", "n", 1, "lld", one="%arg q", other="%arg qs")
        self.assertEqual(decide(en, None, service_en, de).outcome, "added")
        self.assertEqual(decide(en, copy.deepcopy(en), service_en, de).outcome, "added")  # an English copy
        _, summary = pull_merge.merge({"strings": {"k": {"localizations": {"en": en}}}}, {"k": service_en}, {},
                                      {"keys": {}}, {})
        self.assertEqual(summary.english_differences, [])

    def test_an_escaped_percent_before_arg_is_no_count(self):
        service = subst("%1$#@n@", "n", 1, "lld", one="%arg %%arg", other="%arg %%arg")
        en = subst("%1$#@n@", "n", 1, "lld", one="%arg x", other="%arg xs")
        self.assertEqual(decide(en, unit("%lld %%arg"), en, service).outcome, "same")
        self.assertEqual(decide(en, unit("%lld %%1$lld"), en, service).outcome, "replaced")

    def test_same_leaves_the_catalog_as_it_is_and_is_no_lost_translation(self):
        catalog = {"strings": {"%lld words": entry(en=EN_WORDS, ko=unit("%lld 단어"))}}
        merged, summary = pull_merge.merge(catalog, {"%lld words": EN_WORDS}, {"ko": {"%lld words": plural(other="%lld 단어")}},
                                           {"keys": {}}, {"ko": {"other"}})
        self.assertEqual(([r.outcome for r in summary.rows], merged), (["same"], catalog))
        self.assertEqual(pull_merge.lost_local_translations(catalog, merged, summary.rows), [])


    def test_two_variables_are_compared_in_every_combination(self):
        en = subst2("%1$#@n@ / %2$#@m@", ("n", 1, {"one": "%arg a", "other": "%arg as"}),
                    ("m", 2, {"one": "%arg b", "other": "%arg bs"}))
        service = subst2("%1$#@n@ / %2$#@m@", ("n", 1, {"one": "%arg A", "other": "%arg As"}),
                         ("m", 2, {"one": "%arg B", "other": "%arg Bs"}))
        local = plural(one="%1$lu A / %2$lu B", other="%1$lu As / %2$lu Bs")
        self.assertEqual(decide(en, local, en, service).outcome, "replaced")

    def test_the_spelling_of_a_code_is_shown(self):
        en = plural(one="%lld w %.2f", other="%lld ws %.2f")
        self.assertEqual(decide(en, unit("%lld W %.8f"), en, plural(one="%lld W %.2f", other="%lld W %.2f")).outcome,
                         "replaced")

    def test_every_needed_form_is_compared(self):
        forms = dict(one="%lld а", few="%lld б", many="%lld в", other="%lld г")
        for category in forms:
            local = dict(forms, **{category: "%lld інше"})
            self.assertEqual(self.words(plural(**local), plural(**forms), UK, "uk"), "replaced", category)

    def test_the_count_of_plural_variations_is_their_whole_number(self):
        en = plural(one="%@ : %lld w", other="%@ : %lld ws")
        local = subst("%1$@ : %2$#@n@", "n", 2, "lld", one="%arg W", other="%arg Ws")
        self.assertEqual(decide(en, local, en, plural(one="%@ : %lld W", other="%@ : %lld Ws")).outcome, "same")

    def test_a_count_is_spelled_as_its_substitution_says(self):
        en = subst("%1$#@n@", "n", 1, "lu", one="%arg w", other="%arg ws")
        service = subst("%1$#@n@", "n", 1, "lu", one="%arg W", other="%arg W")
        self.assertEqual(decide(en, unit("%lu W"), en, service).outcome, "same")

    def test_the_taken_spelling_is_compared_not_the_services(self):
        self.assertEqual(decide(EN_WORDS, unit("%lld W"), EN_WORDS, plural(one="%d W", other="%d W")).outcome, "same")

    def test_a_category_the_locale_only_may_have_is_not_needed(self):
        ar = {c: "%lld x" for c in self.AR}
        self.assertEqual(self.words(unit("%lld x"), plural(**ar), set(ar), "ar"), "same")


class EnglishCopySpellingTests(unittest.TestCase):  # AC-11: an English copy in any spelling is no Local translation
    def pool(self, local):
        return decide(EN_POOL, local, EN_POOL, subst(DE_POOL, "deposits", 2, "lld", **DE_DEPOSITS)).outcome

    def test_the_expanded_sentence_of_a_phrase_with_substitutions(self):
        plain = "The pool is growing (%1$lld of %2$lld {}). Try again."
        for local in (unit(plain.format("deposits")), unit(plain.format("deposit")),
                      unit("The pool is growing (%ld of %ld deposits). Try again."),
                      plural(one=plain.format("deposit"), other=plain.format("deposits")),
                      plural(one="", other=plain.format("deposits")),
                      subst("The pool is growing (%lld of %2$#@n@). Try again.", "n", 2, "ld", one="%arg deposit",
                            other="%arg deposits")):
            self.assertEqual(self.pool(local), "added", local)

    def test_two_variables_of_one_argument_choose_the_same_form(self):
        en = subst2("%1$#@a@ %1$#@b@", ("a", 1, {"one": "%arg is", "other": "%arg are"}),
                    ("b", 1, {"one": "it", "many": "these", "other": "them"}))
        service = subst2("%1$#@a@ %1$#@b@", ("a", 1, {"one": "%arg ist", "other": "%arg sind"}),
                         ("b", 1, {"one": "es", "other": "sie"}))
        self.assertEqual(decide(en, unit("%lu are them"), en, service).outcome, "added")
        self.assertEqual(decide(en, unit("%lu are it"), en, service).outcome, "replaced")

    def test_a_zero_form_one_variable_of_an_argument_offers_is_shown(self):  # AC-11
        en = subst2("%1$#@a@ %1$#@b@", ("a", 1, {"one": "%arg item", "other": "%arg items"}),
                    ("b", 1, {"one": "left", "other": "remain"}))
        ar = {"one": "%arg a", "two": "%arg b", "few": "%arg c", "many": "%arg d", "other": "%arg e"}
        service = subst2("%1$#@a@ %1$#@b@", ("a", 1, ar), ("b", 1, {c: "x" for c in ar}))

        def outcome(zero):
            local = subst2("%1$#@a@ %1$#@b@", ("a", 1, {"zero": zero, "one": "%arg item", "other": "%arg items"}),
                           ("b", 1, {"one": "left", "other": "remain"}))
            return decide(en, local, en, service, set(ar), "ar", at_zero="other").outcome

        self.assertEqual(outcome("لا شيء"), "replaced")  # b shows its `other` form for 0
        self.assertEqual(outcome("%lu items"), "added")  # the English sentence, its code spelled another way

    def test_a_different_sentence_is_a_local_translation(self):
        for local in ("The pool is growing (%2$lld of %1$lld deposits). Try again.", "The pool grows.",
                      "The pool is growing (%1$@ of %2$lld deposits). Try again."):
            self.assertEqual(self.pool(unit(local)), "replaced", local)

    def test_one_translated_form_makes_a_local_translation(self):
        local = plural(one="%lu word", other="%lu Wörter")
        self.assertEqual(decide(EN_WORDS, local, EN_WORDS, plural(one="%lld Wort", other="%lld W")).outcome, "replaced")

    def test_a_code_of_the_same_kind_is_the_same_code(self):
        self.assertEqual(decide(EN_WORDS, unit("%lu words"), EN_WORDS, plural(one="%lld W", other="%lld Ws")).outcome,
                         "added")

    def test_the_spelling_of_the_codes(self):
        forms = plural(one="%lld Wort", other="%lld Wörter")
        self.assertEqual(decide(EN_WORDS, unit("%1$ld words"), EN_WORDS, forms).outcome, "added")
        self.assertEqual(pull_merge.decide("de", EN_WORDS, unit("%1$d words (key)"), EN_WORDS, forms, DE,
                                           key="%lld words (key)").outcome, "added")


class OutcomesTests(unittest.TestCase):
    def test_outcomes_and_reasons_are_named(self):
        self.assertEqual(pull_merge.OUTCOMES, ("added", "replaced", "same", "kept", "refused"))
        self.assertEqual(pull_merge.REASONS, ("english-changed", "direction-control", "placeholder-mismatch",
                                              "plural-form-missing", "format-in-english",
                                              "placeholder-touches-word", "whitespace-at-edge"))


def entry(stale=False, **localizations):
    e = {"localizations": localizations}
    if stale:
        e["extractionState"] = "stale"
    return e


def merge_fixture():
    catalog = {"sourceLanguage": "en", "version": "1.0", "strings": {
        "Sample title": entry(en=unit("Sample title"), de=unit("Alter Titel"), uk=unit("Sample title"),
                              **{"zh-Hans": unit("旧标题")}),
        "%lld words": entry(en=EN_WORDS, de=plural(one="%lld word", other="%lld words")),
        "%lld coins": entry(en=plural(one="%lld coin", other="%lld coins")),
        "Both keys": entry(en=unit("Both keys")),
        "Unused thing": entry(stale=True, en=unit("Unused thing"), de=unit("Unbenutzt")),
        "Kept text": entry(en=unit("Kept text"), de=unit("Behalten")),
        "Bad text": entry(en=unit("Bad %@"), de=unit("Schlecht %@")),
    }}
    service_en = {
        "Sample title": unit("Sample title"),
        "%d words": plural(one="%d word", other="%d words"),
        "%d coins": plural(one="%d coin", other="%d coins"),
        "Both keys": unit("Both keys"),
        "Old both keys": unit("Both keys"),
        "Unused thing": unit("Unused thing"),
        "Kept text": unit("Kept text"),
        "Bad text": unit("Bad %@"),
        "Changed text": unit("Old wording"),
    }
    service_locales = {
        "de": {"Sample title": unit("Beispieltitel"),
               "%d words": plural(one="%d Wort", other="%d Wörter"),
               "Both keys": unit("Neu"), "Old both keys": unit("Alt"),
               "Unused thing": unit("Neu unbenutzt"),
               "Bad text": unit("Schlecht")},
        "uk": {"Sample title": unit("Зразок заголовка"), "%d coins": plural(one="%d монета")},
        "zh": {"Sample title": unit("示例标题")},
        "xx_XX": {"Sample title": unit("Xx")},
    }
    key_map = {"baseline": "0" * 40, "keys": {
        "Sample title": ["Sample title"], "%d words": ["%lld words"], "%d coins": ["%lld coins"],
        "Old both keys": ["Both keys"], "Kept text": ["Kept text"], "Bad text": ["Bad text"],
        "Unused thing": ["Unused thing"]}}
    needed = {"de": DE, "uk": UK, "zh": {"other"}, "xx_XX": {"other"}, "zh-Hans": {"other"}}
    return catalog, service_en, service_locales, key_map, needed


class MergeTests(unittest.TestCase):
    def setUp(self):
        self.inputs = merge_fixture()
        self.before = copy.deepcopy(self.inputs)
        self.merged, self.summary = pull_merge.merge(*self.inputs)
        self.rows = {(r.locale, r.key): r for r in self.summary.rows}

    def loc(self, key, locale):
        return self.merged["strings"][key]["localizations"].get(locale)

    def test_inputs_not_mutated(self):
        self.assertEqual(self.inputs, self.before)

    def test_locales_pair_one_to_one(self):  # AC-14
        self.assertEqual({r.locale for r in self.summary.rows}, {"de", "uk"})
        self.assertEqual(self.summary.service_only, ["xx_XX", "zh"])
        self.assertEqual(self.summary.catalog_only, ["zh-Hans"])
        self.assertEqual(self.loc("Sample title", "zh-Hans"), unit("旧标题"))
        self.assertIsNone(self.loc("Sample title", "xx_XX"))
        self.assertIsNone(self.loc("Sample title", "zh"))

    def test_replaced_and_added(self):  # AC-02
        self.assertEqual(self.rows[("de", "Sample title")].outcome, "replaced")
        self.assertEqual(self.rows[("de", "Sample title")].old, unit("Alter Titel"))
        self.assertEqual(self.rows[("de", "Sample title")].new, unit("Beispieltitel"))
        self.assertEqual(self.loc("Sample title", "de"), unit("Beispieltitel"))
        self.assertEqual(self.rows[("uk", "Sample title")].outcome, "added")

    def test_moved_key_takes_the_old_keys_translation(self):  # AC-09
        row = self.rows[("de", "%lld words")]
        self.assertEqual((row.outcome, row.service_key), ("added", "%d words"))
        self.assertEqual(self.loc("%lld words", "de"), plural(one="%lld Wort", other="%lld Wörter"))

    def test_moved_key_current_key_wins(self):
        row = self.rows[("de", "Both keys")]
        self.assertEqual((row.service_key, row.new), (None, unit("Neu")))

    def test_one_old_key_for_two_current_keys(self):
        inputs = merge_fixture()
        catalog, service_en, service_locales, key_map, needed = inputs
        catalog["strings"]["%lld words (copy)"] = entry(en=EN_WORDS)
        key_map["keys"]["%d words"] = ["%lld words", "%lld words (copy)"]
        merged, summary = pull_merge.merge(*inputs)
        for key in ("%lld words", "%lld words (copy)"):
            self.assertEqual(merged["strings"][key]["localizations"]["de"],
                             plural(one="%lld Wort", other="%lld Wörter"))

    def test_kept_and_refused_leave_the_catalog(self):  # AC-03, AC-05, AC-16
        self.assertEqual(self.rows[("de", "Kept text")].outcome, "kept")
        self.assertEqual(self.loc("Kept text", "de"), unit("Behalten"))
        bad = self.rows[("de", "Bad text")]
        self.assertEqual((bad.outcome, bad.reason, bad.detail), ("refused", "placeholder-mismatch", "argument 1 missing"))
        self.assertEqual(self.loc("Bad text", "de"), unit("Schlecht %@"))
        coins = self.rows[("uk", "%lld coins")]
        self.assertEqual((coins.reason, coins.service_key), ("plural-form-missing", "%d coins"))
        self.assertIsNone(self.loc("%lld coins", "uk"))

    def test_unused_entries_untouched_and_not_counted(self):  # AC-17
        self.assertEqual(self.loc("Unused thing", "de"), unit("Unbenutzt"))
        self.assertNotIn(("de", "Unused thing"), self.rows)

    def test_every_text_in_use_counted_once_per_shared_locale(self):  # AC-11
        in_use = [k for k, e in self.merge_catalog()["strings"].items() if e.get("extractionState") != "stale"]
        for locale in ("de", "uk"):
            self.assertEqual(sorted(r.key for r in self.summary.rows if r.locale == locale), sorted(in_use))

    def merge_catalog(self):
        return self.inputs[0]

    def test_english_is_never_written(self):  # AC-08
        for key, e in self.inputs[0]["strings"].items():
            self.assertEqual(self.merged["strings"][key]["localizations"]["en"], e["localizations"]["en"])

    def test_english_differences(self):  # AC-08
        inputs = merge_fixture()
        inputs[1]["Kept text"] = unit("Kept wording")
        _, summary = pull_merge.merge(*inputs)
        self.assertEqual(summary.english_differences, [("Kept text", unit("Kept text"), unit("Kept wording"), None)])

    def test_a_moved_keys_old_english_is_an_english_difference(self):  # AC-08, AC-09
        inputs = merge_fixture()
        inputs[1]["%d words"] = plural(one="%d word", other="%d words in all")
        _, summary = pull_merge.merge(*inputs)
        row = {(r.locale, r.key): r for r in summary.rows}[("de", "%lld words")]
        self.assertEqual((row.outcome, row.reason, row.service_key), ("refused", "english-changed", "%d words"))
        self.assertIn(("%lld words", EN_WORDS, inputs[1]["%d words"], "%d words"), summary.english_differences)

    def test_no_local_translation_lost(self):  # AC-03
        self.assertEqual(pull_merge.lost_local_translations(self.inputs[0], self.merged, self.summary.rows), [])

    def test_lost_local_translation_is_reported(self):
        broken = copy.deepcopy(self.merged)
        broken["strings"]["Kept text"]["localizations"]["de"] = unit("Weg")
        self.assertEqual(pull_merge.lost_local_translations(self.inputs[0], broken, self.summary.rows),
                         [("Kept text", "de")])

    def test_second_merge_changes_nothing(self):  # AC-11
        inputs = list(merge_fixture())
        inputs[0] = self.merged
        again, summary = pull_merge.merge(*inputs)
        self.assertEqual(again, self.merged)
        self.assertEqual([r for r in summary.rows if r.outcome in ("added", "replaced")], [])


class EnglishMovedSinceTheLastPullTests(unittest.TestCase):  # AC-15
    def merge(self, seen=None, pending=None, de_title="Beispieltitel"):
        inputs = merge_fixture()
        inputs[2]["de"]["Sample title"] = unit(de_title)
        last = None if seen is None else (seen, pending or {})
        merged, summary = pull_merge.merge(*inputs, last=last)
        return merged, summary, {(r.locale, r.key): r for r in summary.rows}

    def seen_now(self):
        return self.merge()[1].seen

    def test_first_pull_records_the_english_of_every_text_in_use(self):
        _, summary, _ = self.merge()
        self.assertEqual(summary.seen["Sample title"], pull_merge.value_json(unit("Sample title")))
        self.assertEqual(summary.seen["%lld words"], pull_merge.value_json(EN_WORDS))
        self.assertNotIn("Unused thing", summary.seen)
        self.assertEqual(summary.pending, [])

    def test_unchanged_english_is_taken_as_before(self):
        _, summary, rows = self.merge(seen=self.seen_now())
        self.assertEqual(rows[("de", "Sample title")].outcome, "replaced")
        self.assertEqual(summary.pending, [])

    def test_english_moved_since_the_last_pull_refuses_and_holds_the_translation(self):
        seen = dict(self.seen_now(), **{"Sample title": pull_merge.value_json(unit("Old sample title"))})
        merged, summary, rows = self.merge(seen=seen)
        row = rows[("de", "Sample title")]
        self.assertEqual((row.outcome, row.reason, row.new), ("refused", "english-changed", None))
        self.assertEqual(merged["strings"]["Sample title"]["localizations"]["de"], unit("Alter Titel"))
        self.assertIn(("de", "Sample title", '"Beispieltitel"'), summary.pending)
        self.assertIn(("uk", "Sample title", '"Зразок заголовка"'), summary.pending)

    def test_pending_translation_still_on_the_service_is_refused(self):
        _, summary, rows = self.merge(seen=self.seen_now(), pending={("de", "Sample title"): '"Beispieltitel"'})
        self.assertEqual((rows[("de", "Sample title")].outcome, rows[("de", "Sample title")].reason),
                         ("refused", "english-changed"))
        self.assertEqual(summary.pending, [("de", "Sample title", '"Beispieltitel"')])

    def test_re_translation_is_taken_and_no_longer_pending(self):
        merged, summary, rows = self.merge(seen=self.seen_now(), pending={("de", "Sample title"): '"Beispieltitel"'},
                                           de_title="Neuer Beispieltitel")
        self.assertEqual(rows[("de", "Sample title")].outcome, "replaced")
        self.assertEqual(merged["strings"]["Sample title"]["localizations"]["de"], unit("Neuer Beispieltitel"))
        self.assertEqual(summary.pending, [])

    def test_first_pull_holds_back_a_translation_of_other_english(self):  # AC-15
        inputs = merge_fixture()
        inputs[1]["Sample title"] = unit("Old sample title")
        _, summary = pull_merge.merge(*inputs, last=None)
        self.assertIn(("de", "Sample title", '"Beispieltitel"'), summary.pending)

    def test_pull_push_pull_never_takes_the_translation_of_the_old_english(self):  # AC-15
        inputs = merge_fixture()
        inputs[1]["Sample title"] = unit("Old sample title")
        _, first = pull_merge.merge(*inputs, last=None)
        inputs[1]["Sample title"] = unit("Sample title")  # the push updated the service's English
        last = (first.seen, {(l, k): v for l, k, v in first.pending})
        merged, second = pull_merge.merge(*inputs, last=last)
        row = {(r.locale, r.key): r for r in second.rows}[("de", "Sample title")]
        self.assertEqual((row.outcome, row.reason), ("refused", "english-changed"))
        self.assertEqual(merged["strings"]["Sample title"]["localizations"]["de"], unit("Alter Titel"))
        self.assertIn(("de", "Sample title", '"Beispieltitel"'), second.pending)

    def test_a_translation_of_another_shape_is_not_held_back(self):
        catalog = {"strings": {"%lld words": entry(en=EN_WORDS, de=unit("alt"))}}
        _, summary = pull_merge.merge(catalog, {"%lld words": EN_WORDS}, {"de": {"%lld words": unit("%lld Wörter")}},
                                      {"keys": {}}, {"de": DE})
        self.assertEqual([r.reason for r in summary.rows], ["plural-form-missing"])
        self.assertEqual((summary.pending, summary.english_differences), ([], []))

    def test_pending_outlives_a_pull_where_the_service_has_no_translation(self):  # AC-15
        inputs = merge_fixture()
        del inputs[2]["de"]["Sample title"]
        _, summary = pull_merge.merge(*inputs, last=(self.seen_now(), {("de", "Sample title"): '"Beispieltitel"'}))
        self.assertIn(("de", "Sample title", '"Beispieltitel"'), summary.pending)

    def test_pending_outlives_a_pull_where_the_locale_is_not_shared(self):  # AC-15
        _, summary, _ = self.merge(seen=self.seen_now(), pending={("fr", "Sample title"): '"Titre"'})
        self.assertIn(("fr", "Sample title", '"Titre"'), summary.pending)

    def unshared(self, catalog_en, service_en, fr, catalog_fr=None, last=None):
        """(merged Catalog, Summary) of one key whose `fr` translation is on the service; fr is a Catalog
        locale only with `catalog_fr`."""
        catalog = {"strings": {"Key": entry(en=unit(catalog_en), de=unit("Alt"),
                                            **({"fr": unit(catalog_fr)} if catalog_fr is not None else {}))}}
        return pull_merge.merge(catalog, {"Key": unit(service_en)}, {"de": {}, "fr": {"Key": unit(fr)}},
                                {"keys": {}}, {"de": DE, "fr": {"one", "many", "other"}}, last=last)

    @staticmethod
    def last_of(summary):
        """The `last` the next pull reads from the record this summary renders."""
        return pull_record.parse_last(pull_record.render(summary, ""))

    def test_a_service_only_locale_is_held_across_the_push_until_re_translated(self):  # AC-14, AC-15
        _, first = self.unshared("New", "Old", "Vieux")  # the pull before the push: English Old on the service
        self.assertEqual(({r.locale for r in first.rows}, first.service_only), ({"de"}, ["fr"]))
        self.assertIn(("fr", "Key", '"Vieux"'), first.pending)
        _, between = self.unshared("New", "New", "Vieux", last=self.last_of(first))  # the push sent New
        self.assertIn(("fr", "Key", '"Vieux"'), between.pending)
        merged, added = self.unshared("New", "New", "Vieux", catalog_fr="", last=self.last_of(between))
        row = {(r.locale, r.key): r for r in added.rows}[("fr", "Key")]
        self.assertEqual((row.outcome, row.reason), ("refused", "english-changed"))
        self.assertEqual(merged["strings"]["Key"]["localizations"]["fr"], unit(""))
        self.assertIn(("fr", "Key", '"Vieux"'), added.pending)
        merged, again = self.unshared("New", "New", "Nouveau", catalog_fr="", last=self.last_of(added))
        self.assertEqual(merged["strings"]["Key"]["localizations"]["fr"], unit("Nouveau"))
        self.assertEqual(again.pending, [])

    def test_a_service_only_locale_re_translated_before_it_is_shared_is_released(self):  # AC-15
        _, first = self.unshared("New", "Old", "Vieux", last=({}, {}))
        _, changed = self.unshared("New", "New", "Nouveau", last=self.last_of(first))
        self.assertEqual(changed.pending, [])
        merged, _ = self.unshared("New", "New", "Nouveau", catalog_fr="", last=self.last_of(changed))
        self.assertEqual(merged["strings"]["Key"]["localizations"]["fr"], unit("Nouveau"))

    def test_a_service_only_locale_is_held_when_the_english_moved_since_the_last_pull(self):  # AC-15
        _, summary = self.unshared("New", "New", "Vieux", last=({"Key": '"Old"'}, {}))
        self.assertEqual(summary.pending, [("fr", "Key", '"Vieux"')])

    def test_a_service_only_locale_of_the_same_english_holds_nothing(self):  # AC-14, AC-15
        for last in (None, ({}, {}), ({"Key": '"New"'}, {})):
            with self.subTest(last=last):
                _, summary = self.unshared("New", "New", "Neuf", last=last)
                self.assertEqual((summary.pending, summary.service_only, {r.locale for r in summary.rows}),
                                 ([], ["fr"], {"de"}))

    def test_value_json(self):
        self.assertEqual(pull_merge.value_json(None), '""')
        self.assertEqual(pull_merge.value_json(unit('Say "hi"')), '"Say \\"hi\\""')
        self.assertEqual(pull_merge.value_json(EN_WORDS), '{"one":"%lld word","other":"%lld words"}')

    def test_a_json_token_shows_a_direction_control_escaped(self):  # a report line keeps its order
        for ch in "\u202a\u202b\u202c\u202d\u202e\u2066\u2067\u2068\u2069":
            with self.subTest("U+%04X" % ord(ch)):
                self.assertEqual(pull_merge.to_json("a" + ch + "b"), '"a\\u%04xb"' % ord(ch))
                self.assertEqual(json.loads(pull_merge.to_json({"a" + ch: "b"})), {"a" + ch: "b"})
        self.assertEqual(pull_merge.to_json("\u200e\u00e9"), '"\u200e\u00e9"')

    def test_value_json_of_substitutions_holds_the_format_and_every_form(self):  # AC-11, AC-15
        self.assertEqual(pull_merge.value_json(EN_NOTES),
                         '{"format":"%2$#@count@","substitutions":{"count":{"one":"%1$@ note","other":"%1$@ notes"}}}')

    def one(self, english, translation, locale="de", needed=DE, last=None, current=None, key="Key", service_en=None):
        """(merged localization, Summary) of one text in one locale."""
        catalog = {"strings": {key: entry(en=english, **({locale: current} if current else {}))}}
        if current is None:  # another text makes the locale a Catalog locale
            catalog["strings"]["Other"] = entry(en=unit("Other"), **{locale: unit("Anderes")})
        merged, summary = pull_merge.merge(catalog, {key: service_en or english},
                                           {locale: {key: translation} if translation else {}}, {"keys": {}},
                                           {locale: needed}, last=last)
        return merged["strings"][key]["localizations"].get(locale), summary

    def outcome(self, summary, key="Key"):
        return [(r.outcome, r.reason) for r in summary.rows if r.key == key]

    def test_an_entry_without_english_takes_a_translation_of_its_key(self):  # AC-02
        catalog = {"strings": {"Cancel": {}, "Title": entry(de=unit("Titel alt"))}}
        merged, summary = pull_merge.merge(catalog, {"Cancel": unit("Cancel"), "Title": unit("Title")},
                                           {"de": {"Cancel": unit("Abbrechen"), "Title": unit("Titel")}}, {"keys": {}},
                                           {"de": DE})
        self.assertEqual(merged["strings"]["Cancel"], {"localizations": {"de": unit("Abbrechen")}})
        self.assertEqual(merged["strings"]["Title"]["localizations"], {"de": unit("Titel")})
        self.assertEqual(summary.seen, {"Cancel": '"Cancel"', "Title": '"Title"'})

    def test_english_that_moved_refuses_nothing_where_the_service_has_no_translation(self):  # AC-03
        value, summary = self.one(unit("New"), None, current=unit("Alt"), last=({"Key": '"Old"'}, {}))
        self.assertEqual((value, self.outcome(summary), summary.pending), (unit("Alt"), [("kept", None)], []))

    def test_other_english_and_no_translation_holds_nothing(self):  # AC-03
        _, summary = self.one(unit("New"), None, current=unit("Alt"), service_en=unit("Old"))
        self.assertEqual((self.outcome(summary), summary.pending), ([("kept", None)], []))

    def test_a_key_the_last_pull_did_not_see_is_taken(self):  # AC-02
        value, _ = self.one(unit("New"), unit("Neu"), last=({}, {}))
        self.assertEqual(value, unit("Neu"))

    def test_a_translation_held_in_one_locale_holds_no_other_locale(self):  # AC-15
        value, _ = self.one(unit("New"), unit("Neu"), last=({"Key": '"New"'}, {("uk", "Key"): '"Neu"'}))
        self.assertEqual(value, unit("Neu"))

    def test_english_that_differs_only_in_an_arguments_kind_is_other_english(self):  # AC-15
        _, summary = self.one(unit("%lld items"), unit("%@ Elemente"), service_en=unit("%@ items"))
        self.assertEqual(self.outcome(summary), [("refused", "english-changed")])

    def test_a_pending_translation_of_a_deleted_entry_is_dropped_and_of_an_unused_one_stays(self):  # AC-15, AC-17
        catalog = {"strings": {"Title": entry(en=unit("Title"), de=unit("Titel")),
                               "Unused": entry(stale=True, en=unit("Unused"))}}
        pending = {("de", "Deleted"): '"Weg"', ("de", "Unused"): '"Unbenutzt"'}
        _, summary = pull_merge.merge(catalog, {}, {"de": {}}, {"keys": {}}, {"de": DE}, last=({}, pending))
        self.assertEqual(summary.pending, [("de", "Unused", '"Unbenutzt"')])

    def test_the_services_english_is_no_locale_of_a_translation(self):  # AC-08
        catalog = {"strings": {"Title": entry(en=unit("Title"), de=unit("Titel"))}}
        merged, summary = pull_merge.merge(catalog, {"Title": unit("Title")},
                                           {"en": {"Title": unit("Titre")}, "de": {}}, {"keys": {}},
                                           {"de": DE, "en": DE})
        self.assertEqual({r.locale for r in summary.rows}, {"de"})
        self.assertEqual((merged, summary.service_only, summary.catalog_only), (catalog, [], []))

    def test_a_local_value_that_is_the_key_is_no_local_translation(self):  # AC-02
        _, summary = self.one(unit("Title"), unit("Titel"), current=unit("Key"))
        self.assertEqual(self.outcome(summary), [("added", None)])

    ARABIC = {"one", "two", "few", "many", "other"}

    def test_a_phrase_is_taken_without_the_zero_form_the_service_lacks(self):  # AC-04
        forms = plural(**{c: "%lld c" for c in self.ARABIC})
        value, _ = self.one(EN_WORDS, forms, locale="ar", needed=self.ARABIC)
        self.assertEqual(value, forms)

    def test_the_zero_form_is_kept_in_a_regional_locale(self):  # AC-04
        forms = plural(zero="nulle", one="%lld viens", other="%lld citi")
        for locale in ("lv-LV", "lv_LV"):
            value, _ = self.one(EN_WORDS, forms, locale=locale, needed=DE)
            self.assertEqual(value, forms)

    def test_a_form_the_locale_does_not_need_is_left_out_of_a_substitution(self):  # AC-04
        value, _ = self.one(EN_NOTES, subst("%2$#@count@", "count", 2, "llu", one="%1$@ Notiz", many="%1$@ N",
                                           other="%1$@ Notizen"))
        self.assertEqual(value, subst("%2$#@count@", "count", 2, "llu", one="%1$@ Notiz", other="%1$@ Notizen"))

    def test_a_form_missing_in_any_variable_refuses_the_phrase(self):  # AC-16
        full = {"one": "%arg x", "other": "%arg x"}

        def two(first, second):
            value = subst("%1$#@a@ %2$#@b@", "a", 1, "lld", **first)
            value["substitutions"].update(subst("", "b", 2, "lld", **second)["substitutions"])
            return value
        for lacking in ({"other": "%arg x"}, {"one": "%arg x"}):
            for translation in (two(lacking, full), two(full, lacking)):
                _, summary = self.one(two(full, full), translation)
                self.assertEqual(self.outcome(summary), [("refused", "plural-form-missing")])


if __name__ == "__main__":
    unittest.main()
