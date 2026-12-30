"""Tests for placeholder matching and respelling in a translation pull (AC-05).

Run from the repository root:

    python3 -m unittest discover -s scripts/localization/tests -p 'test_*.py'

API under test (scripts/localization/placeholders.py):

  arguments(text)                         {position: kind}; kind is "whole number", "decimal number"
                                          or "text/object"; `%%` and `%#@name@` are not arguments.
  mismatch(english, translation, plural_category=None)
                                          None, or the first mismatch in plain words:
                                          "argument <n> missing" / "argument <n> extra" /
                                          "argument <n> is <kind>, English has <kind>".
                                          A plural form other than `other` may leave out the count only;
                                          `arg_num` is the count's argument in a substitution's form.
  respell(english, translation)           the translation with every argument spelled as the English
                                          spells it, keeping the translation's order and numbering.
"""
import os
import plistlib
import sys
import tempfile
import time
import unittest

LOCALIZATION_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, LOCALIZATION_DIR)

import foundation_format  # noqa: E402
import apple_lists  # noqa: E402
import baseline_lists  # noqa: E402
import baseline_plural_forms  # noqa: E402
import placeholders  # noqa: E402
import zero_loss_check  # noqa: E402


class ArgumentsTests(unittest.TestCase):
    def test_a_literal_percent_in_prose_is_no_argument(self):  # AC-05
        english = "Prices have fluctuated more than 50% since the last update."
        self.assertEqual(placeholders.arguments(english), {})
        for translation in ("Die Preise haben seit dem letzten Update um mehr als 50% geschwankt.",
                            "Los precios han variado más del 50% desde la última actualización.",
                            "Les prix ont varié de plus de 50 % depuis la dernière mise à jour.",
                            "Ціни змінилися більш ніж на 50% з останнього оновлення."):
            self.assertIsNone(placeholders.mismatch(english, translation), translation)
            self.assertEqual(placeholders.respell(english, translation), translation)

    def test_kinds_by_position(self):
        self.assertEqual(placeholders.arguments("%@ sent %lld items for %.2f DASH"),
                         {1: "text/object", 2: "whole number", 3: "decimal number"})

    def test_the_kind_of_every_conversion(self):  # AC-05
        for letters, want in (("@sS", "text/object"), ("fFeEgGaA", "decimal number"), ("dDiuUxXoOcCp", "whole number")):
            for letter in letters:
                self.assertEqual(placeholders.arguments("%" + letter), {1: want}, letter)
                for other, kind in (("%@", "text/object"), ("%f", "decimal number"), ("%lld", "whole number")):
                    self.assertEqual(placeholders.mismatch(other + " a", "%" + letter + " b") is None, kind == want, letter)

    def test_an_escaped_percent_before_a_conversion_letter_is_no_code(self):  # AC-05
        self.assertEqual(placeholders.arguments("%lld%%d %%@"), {1: "whole number"})
        self.assertEqual(placeholders.mismatch("Up to %lld%% off by %lld", "Bis zu %lld%%d"), "argument 2 missing")
        self.assertIsNone(placeholders.mismatch("%lld%% off", "%lld%%-os kedvezmény"))
        self.assertIsNone(placeholders.unread("%lld a", "%lld%%*d b"))
        self.assertFalse(placeholders.holds_count("%%arg"))
        self.assertEqual(placeholders.respell("%lld %%d", "%d %%d"), "%lld %%d")

    def test_every_flag_and_length_is_part_of_the_code(self):  # AC-05
        for body in ("hhd", "hd", "ld", "lld", "qd", "zd", "td", "jd", "Lf", "-5d", "+d", "05d", "#x", "'d", "5d", ".2f"):
            self.assertEqual(placeholders.arguments("%" + body), {1: "decimal number" if body[-1] == "f" else "whole number"}, body)
            self.assertEqual(placeholders.respell("%" + body, "a %1$lld" if body[-1] != "f" else "a %1$f"), "a %1$" + body)

    def test_any_code_of_a_text_may_take_a_second_argument(self):
        for text, want in (("%1$lld of %2$lld", False), ("%1$*lld of %2$lld", True), ("%1$lld of %2$*lld", True),
                           ("%1$lld of %2$*lld in %3$lld", True), ("%*d", True), ("%-*lu", True), ("%*.2f", True), ("%*@", True), ("%.*f", False), ("* %d *", False)):
            self.assertEqual(placeholders.takes_second_argument(text), want, text)

    def test_numbered_and_unnumbered_are_the_same_argument(self):
        self.assertEqual(placeholders.arguments("%@"), placeholders.arguments("%1$@"))

    def test_literal_percent_is_not_an_argument(self):
        self.assertEqual(placeholders.arguments("100%% of %d"), {1: "whole number"})
        self.assertEqual(placeholders.arguments("100%%"), {})

    def test_plural_variable_is_not_an_argument(self):
        self.assertEqual(placeholders.arguments("%#@count@"), {})


class AsciiDigitTests(unittest.TestCase):  # AC-05: Foundation reads 0-9 only
    def test_a_code_with_another_digit_is_no_code(self):
        for digit in "\u0661\u06f1\uff11\u0e51\u0967":
            for text in ("%%%s$@", "%%%s$lld", "%%%slld", "%%.%sf", "%%%s$#@n@"):
                self.assertEqual(list(placeholders.positions(text % digit)), [], text % digit)
                self.assertEqual(zero_loss_check.sample_args(text % digit), [], text % digit)
                self.assertIsNotNone(placeholders.unread("%@", text % digit), text % digit)

    def test_the_readers_of_the_lists_take_no_other_digit(self):
        for digit in "\u0662\u06f2\uff12\u0e52\u0968":
            self.assertIsNone(baseline_lists.WHOLE_VARIABLE.fullmatch("%%%s$#@n@" % digit))
            self.assertIsNone(baseline_lists.NUMERIC_SPEC.search("%%%s$d" % digit))
            self.assertEqual(baseline_plural_forms.arg_types("%%2$d %%%s$d" % chr(ord(digit) - 1), "k %lld", [1]),
                             baseline_plural_forms.arg_types("%d", "k %lld", [1]))
            fmt = "It %%%s$#@n@" % digit
            body = {"NSStringFormatSpecTypeKey": "NSStringPluralRuleType", "NSStringFormatValueTypeKey": "lld",
                    "one": "%lld a", "other": "%lld as"}
            data = plistlib.dumps({"k": {"NSStringLocalizedFormatKey": fmt, "n": body}})
            known = {"stringUnit": {"state": "translated", "value": "It %7$#@n@"}, "substitutions": {"n": {
                "argNum": 7, "formatSpecifier": "lld", "variations": {"plural": {"other": baseline_lists.unit("%arg")}}}}}
            read = apple_lists.read_locale("", data, "de.lproj", {"k": known})["k"]
            baseline = baseline_lists.plural_localization("k", plistlib.loads(data)["k"], "de.lproj")
            self.assertEqual(baseline["substitutions"]["n"]["argNum"], 1)
            self.assertEqual(read["substitutions"]["n"]["argNum"], 7)  # the English's, not the digit's

    def test_format_swift_reads_no_other_digit(self):
        with tempfile.TemporaryDirectory() as root:
            os.makedirs(os.path.join(root, "en.lproj"))
            with open(os.path.join(root, "en.lproj", "Localizable.strings"), "wb") as f:
                f.write('"k" = "a %\uff11$@ b";\n'.encode("utf-16"))
            self.assertEqual(foundation_format.format_texts(root, [("en", "k", None)])[0]["args"], [])


class MismatchTests(unittest.TestCase):
    def test_d_and_lld_are_the_same_kind(self):
        self.assertIsNone(placeholders.mismatch("%lld words", "%d Wörter"))

    def test_reordered_numbered_arguments_match(self):
        self.assertIsNone(placeholders.mismatch("%1$@ sent %2$lld", "%2$d von %1$@"))

    def test_unnumbered_english_against_numbered_translation(self):
        self.assertIsNone(placeholders.mismatch("%@ sent %lld", "%2$d von %1$@"))

    def test_non_other_form_may_omit_the_count(self):
        self.assertIsNone(placeholders.mismatch("%lld words", "ein Wort", plural_category="one"))

    def test_other_form_must_keep_the_count(self):
        self.assertEqual(placeholders.mismatch("%lld words", "Wörter", plural_category="other"),
                         "argument 1 missing")

    def test_plain_text_must_keep_every_argument(self):
        self.assertEqual(placeholders.mismatch("Hello %@", "Hallo"), "argument 1 missing")

    def test_non_other_form_may_not_omit_a_text_argument(self):
        self.assertEqual(placeholders.mismatch("%1$@ has %2$lld", "eins", plural_category="one"),
                         "argument 1 missing")

    def test_other_kind(self):
        self.assertEqual(placeholders.mismatch("%lld items", "%@ Artikel"),
                         "argument 1 is text/object, English has whole number")
        self.assertEqual(placeholders.mismatch("%.2f DASH", "%d DASH"),
                         "argument 1 is whole number, English has decimal number")

    def test_extra_argument(self):
        self.assertEqual(placeholders.mismatch("%lld items", "%lld Artikel %@"), "argument 2 extra")

    def test_literal_percent_on_either_side(self):
        self.assertIsNone(placeholders.mismatch("100%% of %lld", "%lld zu 100%%"))
        self.assertIsNone(placeholders.mismatch("Done", "Fertig 100%%"))

    def test_first_mismatch_by_position(self):
        self.assertEqual(placeholders.mismatch("%1$@ %2$lld", "%1$d"),
                         "argument 1 is whole number, English has text/object")


class PositionTests(unittest.TestCase):  # positions as Foundation reads them
    def test_unnumbered_codes_have_their_own_counter(self):
        for text, expected in (("%1$@ %@", [1, 1]), ("%1$lld %@", [1, 1]), ("%@ %2$@", [1, 2]),
                               ("%2$@ %@", [2, 1]), ("%2$@ %@ %@", [2, 1, 2]), ("%1$#@n@ %@", [1])):
            self.assertEqual([position for _, position in placeholders.codes(text)], expected, text)

    def test_unnumbered_variables_share_the_counter_of_unnumbered_codes(self):
        self.assertEqual(placeholders.variable_positions("%2$@ %#@n@ %@"), {"n": {1}})
        self.assertEqual([p for _, p in placeholders.codes("%2$@ %#@n@ %@")], [2, 2])

    def test_a_partly_numbered_translation_that_reads_an_argument_twice_is_a_mismatch(self):  # AC-05
        self.assertEqual(placeholders.mismatch("Confirm (%lld%@)", "%1$lld von %@"),
                         "argument 1 is text/object, English has whole number")
        self.assertEqual(placeholders.mismatch("%@ of %@", "%1$@ von %@"), "argument 2 missing")
        self.assertIsNone(placeholders.mismatch("%@ of %@", "%2$@ von %@"))

    def test_every_code_of_an_argument_has_the_kind_the_english_gives_it(self):  # AC-05
        for text in ("%1$lld %1$@", "%1$@ %1$lld", "%@ %1$lld", "%1$lld %@"):
            self.assertEqual(placeholders.mismatch("%lld", text),
                             "argument 1 is text/object, English has whole number", text)

    def test_only_the_count_may_be_absent_from_a_form(self):  # AC-05
        self.assertEqual(placeholders.mismatch("%1$lld of %2$lld", "%1$lld", "one"), "argument 2 missing")
        self.assertIsNone(placeholders.mismatch("%1$lld of %2$lld", "of %2$lld", "one"))
        self.assertEqual(placeholders.mismatch("%arg of %2$lld", "%arg", "one", arg_num=1), "argument 2 missing")

    def test_a_substitution_form_keeps_its_count(self):  # AC-05
        self.assertEqual(placeholders.mismatch("%arg words", "words", "other", arg_num=1), "argument 1 missing")
        self.assertIsNone(placeholders.mismatch("%arg words", "a word", "one", arg_num=1))
        self.assertEqual(placeholders.mismatch("words", "%arg words", "one", arg_num=3), "argument 3 extra")

    def test_a_literal_arg_outside_a_substitution_is_a_code(self):  # Foundation reads `%a`
        self.assertEqual(placeholders.mismatch("words", "%arg words"), "%arg extra")
        self.assertEqual(placeholders.mismatch("%lld words", "%lld %arg", "other"), "%arg extra")


class TouchingTests(unittest.TestCase):  # AC-05: an argument that runs into a word on screen
    def test_a_code_against_a_letter_or_digit_gives_the_word(self):
        for english, text, want in (("%@ fee", "%@tarifa", "%@tarifa"),
                                    ("%lld attempts", "Na voljo imate še%lld poskusov", "še%lld"),
                                    ("%lld attempts", "%lldالمحاولات المتبقية", "%lldالمحاولات"),
                                    ('for "%@"', 'para "1%@"', "1%@"),
                                    ("a %@ card for %@ (%@%%)", "een %1$@ cadeaukaart voor%2$@ (%3$@%% korting)",
                                     "voor%2$@"),
                                    ("%#@count@ left", "%#@count@сек", "%#@count@сек"),
                                    ("%lld accounts", "%lldde cuentas", "%lldde"), ("%lld hours", "%lldh", "%lldh"),
                                    ("%lld minutes", "%lldMinuten", "%lldMinuten"), ("%@ day", "%@d", "%@d")):
            self.assertEqual(placeholders.touching(english, text), want, text)

    def test_a_code_set_apart_is_no_word(self):
        for english, text in (("%@ fee", "%@ tarifa"), ("%@ fee", "Tarifa de %@"), ("%@ address", "%@-Adresse"),
                              ("to %@", "%@'ye"), ('"%@"', "«%@»"), ("(%@%% off)", "(%1$@%% korting)"),
                              ("%@.", "%@."), ("%lld%%", "%lld%%"), ("Confirm (%1$lld%2$@)", "OK (%1$lld%2$@)"),
                              ("50% since", "50% seit"), ("%arg items", "в %arg")):
            self.assertIsNone(placeholders.touching(english, text), text)

    def test_a_percent_sign_written_against_a_code_is_part_of_it(self):
        for english, text, want in (("up to %lld%% due to", "hasta en un %lld%%debido a", "%lld%%debido"),
                                    ("(%@%% off)", "(%@%%korting)", "%@%%korting"),
                                    ("%lld%% left", "noch%lld%% übrig", "noch%lld%%")):
            self.assertEqual(placeholders.touching(english, text), want, text)
        self.assertIsNone(placeholders.touching("up to %lld%% due to", "hasta en un %lld%% debido a"))
        self.assertIsNone(placeholders.touching("%lld%%off", "%lld%%Rabatt"))  # the English writes it against one too

    def test_a_side_the_english_also_writes_against_a_word_may_touch_one(self):
        self.assertIsNone(placeholders.touching("%lldh left", "%lldч übrig"))
        self.assertIsNone(placeholders.touching("%@x faster", "%@x schneller"))
        self.assertEqual(placeholders.touching("%lldh left", "noch%lldч"), "noch%lldч")  # the other side

    def test_the_same_argument_is_matched_by_its_number(self):
        self.assertIsNone(placeholders.touching("%1$@x, %2$@ items", "%2$@ Artikel, %1$@x"))
        self.assertEqual(placeholders.touching("%@x faster, %@ items", "%@x schneller, %@Artikel"), "%@Artikel")

    def test_the_count_of_a_form_is_matched_as_the_count(self):
        self.assertEqual(placeholders.touching("%arg updates", "%argÄnderungen", first=2), "%argÄnderungen")
        self.assertIsNone(placeholders.touching("%argh", "%argч", first=2))

    def test_letters_of_a_script_without_spaces_are_no_word(self):
        for text in ("%@로 보내기", "%@を受け取ります", "收到%@。", "ส่ง%@แล้ว"):
            self.assertIsNone(placeholders.touching("%@ send", text, "ko"), text)

    def test_a_language_without_spaces_may_touch_any_letter(self):
        for language in ("ja", "zh", "th"):
            self.assertIsNone(placeholders.touching("%@ Dash", "%@Dashを受け取ります", language), language)
        self.assertEqual(placeholders.touching("%@ Dash", "%@Dash 받기", "ko"), "%@Dash")


class RespellTests(unittest.TestCase):
    def test_d_becomes_lld(self):
        self.assertEqual(placeholders.respell("%lld words", "%d Wörter"), "%lld Wörter")

    def test_reorder_keeps_translation_order_and_numbering(self):
        self.assertEqual(placeholders.respell("%1$@ sent %2$lld", "%2$d von %1$@"), "%2$lld von %1$@")

    def test_unnumbered_english_spelling_gets_the_translation_numbering(self):
        self.assertEqual(placeholders.respell("%@ sent %lld", "%2$d von %1$@"), "%2$lld von %1$@")

    def test_numbered_english_spelling_into_unnumbered_translation(self):
        self.assertEqual(placeholders.respell("%1$@ sent %2$lld", "%@: %d"), "%@: %lld")

    def test_precision_comes_from_the_english(self):
        self.assertEqual(placeholders.respell("%.2f DASH", "%f DASH"), "%.2f DASH")

    def test_literal_percent_kept(self):
        self.assertEqual(placeholders.respell("%lld of 100%%", "%d von 100%%"), "%lld von 100%%")

    def test_same_spelling_is_unchanged(self):
        self.assertEqual(placeholders.respell("%@ address", "%@ Adresse"), "%@ Adresse")


class FoundationCodesTests(unittest.TestCase):  # AC-05: every reader takes the codes Foundation takes
    def test_a_hex_float_is_a_decimal_argument(self):
        self.assertEqual(placeholders.arguments("Value: %a"), {1: "decimal number"})
        self.assertEqual(placeholders.arguments("%2$A"), {2: "decimal number"})
        self.assertEqual(placeholders.mismatch("Value: %a", "Wert:"), "argument 1 missing")
        self.assertIsNotNone(placeholders.mismatch("%a of %@", "von %@"))
        self.assertIsNone(placeholders.mismatch("%A x", "%f y"))
        self.assertEqual(placeholders.respell("%a x", "%f y"), "%a y")

    def test_the_count_of_a_substitution_form_is_no_hex_float(self):
        self.assertEqual(placeholders.arguments("%arg words"), {})
        self.assertIsNone(placeholders.mismatch("%arg words", "%arg Wörter", "other", arg_num=2))

    def test_an_english_width_argument_the_translation_lacks_is_refused(self):
        self.assertIsNotNone(placeholders.mismatch("%*lld left", "%lld übrig"))
        self.assertIsNotNone(placeholders.mismatch("%1$@ %2$*lld", "%1$@ %2$lld"))
        self.assertIsNone(placeholders.mismatch("%lld left", "%d übrig"))
        self.assertEqual(placeholders.respell("%lld left", "%d übrig"), "%lld übrig")
        self.assertIsNone(placeholders.mismatch("50% off", "50% Rabatt"))
        self.assertIsNone(placeholders.unread("50% off", "50% Rabatt"))

    def test_an_escaped_percent_before_a_code_is_no_code_to_any_reader(self):
        self.assertEqual(baseline_plural_forms.arg_types("%2$@ %%1$d", "k %@", ["x"]), ["string"])
        body = {"NSStringFormatSpecTypeKey": "NSStringPluralRuleType", "NSStringFormatValueTypeKey": "d"}
        whole = baseline_lists.plural_localization("k", {"NSStringLocalizedFormatKey": "%#@n@",
                                                         "n": dict(body, one="ein 100%%d", other="%d Stück")}, "de")
        self.assertIn("substitutions", whole)
        around = baseline_lists.plural_localization("k", {"NSStringLocalizedFormatKey": "It %#@n@",
                                                          "n": dict(body, other="%%d %d")}, "de")
        self.assertEqual(around["substitutions"]["n"]["variations"]["plural"]["other"], baseline_lists.unit("%%d %arg"))
        fmt = "%%2$#@n@ %#@n@"
        spec = {"NSStringLocalizedFormatKey": fmt, "n": dict(body, one="%d a", other="%d as")}
        self.assertEqual(baseline_lists.plural_localization("k", spec, "de")["substitutions"]["n"]["argNum"], 1)
        read = apple_lists.read_locale("", plistlib.dumps({"k": spec}), "de.lproj", {})["k"]
        self.assertEqual(read["substitutions"]["n"]["argNum"], 1)


class SharedParserTests(unittest.TestCase):
    def test_zero_loss_check_uses_the_shared_format_code_pattern(self):
        self.assertIs(zero_loss_check._CODE, placeholders.CODE)

    def test_every_format_scan_is_linear_on_a_long_malformed_code(self):
        # 20 000 zeros take seconds when the flags and the width can both take a 0; linear, a few milliseconds.
        for token in ("%" + "0" * 20000 + "!", "%" + "-0" * 10000 + "!", "%1$" + "0" * 20000 + "!"):
            translation = "Wert " + token
            scans = {
                "unread": lambda: placeholders.unread("%d", translation),
                "mismatch": lambda: placeholders.mismatch("%d", translation),
                "words": lambda: placeholders.words(translation),
                "variables": lambda: placeholders.variables(translation),
                "sample_args": lambda: zero_loss_check.sample_args(translation),
            }
            for name, scan in scans.items():
                start = time.monotonic()
                scan()
                self.assertLess(time.monotonic() - start, 0.5, "%s on %s…" % (name, token[:6]))
            self.assertIsNotNone(placeholders.unread("%d", translation))  # still refused for that entry

    def test_a_code_with_a_zero_flag_and_a_width_reads_as_before(self):
        for code in ("%05d", "%-05d", "%0*d", "%010.2f", "%1$010lld", "%00012d"):
            self.assertIsNotNone(placeholders.CODE.fullmatch(code), code)
            self.assertIsNotNone(zero_loss_check._SWIFT_CODE.fullmatch(code), code)
        self.assertEqual(placeholders.arguments("%1$05d %2$@"), {1: placeholders.WHOLE, 2: placeholders.OBJECT})


if __name__ == "__main__":
    unittest.main()
