"""The merge rule of a translation pull (TRANSLATION_SYNC.md §6.2): what one Service translation does to one text in
one locale of the Catalog. Pure: no I/O, nothing persists here.

Every localization is in Catalog form: {"stringUnit": …}, {"variations": {"plural": …}} or
{"stringUnit": …, "substitutions": …}. The Catalog's English is never written.
"""
import collections
import copy
import itertools
import json

import apple_lists
import baseline_lists
import placeholders
import zero_loss_check

ADDED, REPLACED, SAME, KEPT, REFUSED = "added", "replaced", "same", "kept", "refused"
OUTCOMES = (ADDED, REPLACED, SAME, KEPT, REFUSED)

ENGLISH_CHANGED, DIRECTION_CONTROL, PLACEHOLDER_MISMATCH, PLURAL_FORM_MISSING, FORMAT_IN_ENGLISH, PLACEHOLDER_TOUCHES_WORD, \
    WHITESPACE_AT_EDGE = \
    "english-changed", "direction-control", "placeholder-mismatch", "plural-form-missing", "format-in-english", \
    "placeholder-touches-word", "whitespace-at-edge"
REASONS = (ENGLISH_CHANGED, DIRECTION_CONTROL, PLACEHOLDER_MISMATCH, PLURAL_FORM_MISSING, FORMAT_IN_ENGLISH,
           PLACEHOLDER_TOUCHES_WORD, WHITESPACE_AT_EDGE)

# Languages whose CLDR plural rules define a `zero` category. A taken value keeps the service's `zero`
# form in these languages in addition to the needed categories (apple_lists.needed_categories), which
# hold `zero` only where it is selected for a count other than 0.
ZERO_LANGUAGES = {"ar", "ars", "blo", "cy", "ksh", "kw", "lag", "lv", "prg"}

Decision = collections.namedtuple("Decision", "outcome value reason detail")


def _shape(localization):
    if "substitutions" in localization:
        return "substitutions"
    if "variations" in localization:
        return "variations"
    return "plain"


def texts(localization):
    """{path: text} of a localization, the workflow field `state` left out."""
    shape = _shape(localization)
    if shape == "plain":
        return {(): localization["stringUnit"]["value"]}
    if shape == "variations":
        return {(c,): v for c, v in apple_lists.plural_texts(localization["variations"]).items()}
    out = {(): localization["stringUnit"]["value"]}
    for name, sub in localization["substitutions"].items():
        out.update({(name, c): v for c, v in apple_lists.plural_texts(sub["variations"]).items()})
    return out


def _taken_texts(localization, kept):
    """texts() of a translation without the plural forms outside `kept`, which the pull drops (_take)."""
    return {path: text for path, text in texts(localization).items() if not path or path[-1] in kept}


def _reference(english_texts, path):
    """The English text a translation's text at `path` is checked against: for a plural form, the
    English `other` form of the same variable."""
    return english_texts[path] if not path else english_texts.get(path[:-1] + ("other",))


def _arg_num(catalog_en, path):
    """The argument of the substitution whose form is at `path`, None for a text that is no substitution's form."""
    return catalog_en["substitutions"][path[0]]["argNum"] if len(path) == 2 else None


def _normal(localization, exact=False):
    """`localization` with the count of every substitution form spelled `%arg`, as apple_lists.read_locale reads it;
    `exact`: only a count spelled as its substitution's `formatSpecifier`, so another spelling is still shown."""
    if localization is None or _shape(localization) != "substitutions":
        return localization
    out = copy.deepcopy(localization)
    for sub in out["substitutions"].values():
        if "argNum" not in sub:  # the Catalog tool takes it; which argument it counts is not known
            continue
        for form in sub["variations"]["plural"].values():
            form["stringUnit"]["value"] = placeholders.to_arg(
                form["stringUnit"]["value"], sub["argNum"], sub.get("formatSpecifier") if exact else None)
    return out


def _same_english(catalog_en, service_en):
    catalog_en = _normal(catalog_en)
    if service_en is None or _shape(service_en) != _shape(catalog_en):
        return False
    if any("argNum" not in sub for sub in catalog_en.get("substitutions", {}).values()):
        return False
    want, have = texts(catalog_en), texts(service_en)
    if set(want) != set(have):
        return False
    if any(placeholders.takes_second_argument(text) for text in have.values()):  # respell() would hide it
        return have == want
    whole_plural = _shape(catalog_en) == "variations"
    return all(placeholders.mismatch(want[p], have[p], None, _arg_num(catalog_en, p)) is None
               and _same_numbers(want[p], placeholders.respell(want[p], have[p], _arg_num(catalog_en, p)),
                                 whole_plural) for p in want)


def _same_numbers(want, have, whole_plural):
    """True when `have` is `want`, or, for a whole plural's form, `want` with its codes numbered by the arguments
    they read already: the push numbers only those forms, for a count that is not argument 1
    (apple_lists.stringsdict_entry). Any other text, and any text naming a variable, must be `want`."""
    if have == want:
        return True
    if not whole_plural or placeholders.variables(have) or placeholders.variables(want):
        return False
    return placeholders.numbered(have, placeholders.body) == placeholders.numbered(want, placeholders.body)


def _placeholder_mismatch(catalog_en, service_value):
    english_texts, translation_texts = texts(catalog_en), texts(service_value)
    for path in sorted(translation_texts):
        reference = _reference(english_texts, path)
        if reference is None:
            continue
        text, arg_num = translation_texts[path], _arg_num(catalog_en, path)
        found = placeholders.mismatch(reference, text, path[-1] if path else None, arg_num)
        if found:
            return found
        if path or _shape(service_value) == "plain":  # a format's variables: _variable_mismatch
            extra = sorted(placeholders.variables(text) - placeholders.variables(reference))
            if extra:
                return "extra variable " + extra[0]
        unread = placeholders.unread(reference, text)
        if unread:
            return 'a percent that is no format code: "%s"' % unread
    return None


def _variable_mismatch(catalog_en, service_value):
    """For a counted phrase with substitutions: the first variable the service's value lacks, in its
    format or its substitutions, or carries beyond the English's; None when the sets agree."""
    if _shape(service_value) != "substitutions":
        return None
    want = set(catalog_en["substitutions"])
    have = set(service_value["substitutions"])
    named = placeholders.variables(service_value["stringUnit"]["value"])
    for name in sorted(want):
        if name not in have or name not in named:
            return "missing variable " + name
    for name in sorted((have | named) - want):
        return "extra variable " + name
    return None


def _argument_mismatch(catalog_en, service_value):
    """For a counted phrase with substitutions: the first variable the service reads from another
    argument than the English does, in its substitution or its format; None when every one agrees."""
    if _shape(service_value) != "substitutions":
        return None
    positions = placeholders.variable_positions(service_value["stringUnit"]["value"])
    for name in sorted(catalog_en["substitutions"]):
        want = catalog_en["substitutions"][name]["argNum"]
        sub = service_value["substitutions"].get(name)  # a variable the service lacks: _variable_mismatch
        have = ({sub["argNum"]} if sub else set()) | positions.get(name, set())
        for arg in sorted(have - {want}):
            return "variable %s takes argument %d, English has %d" % (name, arg, want)
    return None


def _missing_forms(service_value, needed):
    shape = _shape(service_value)
    if shape == "plain":
        return set()
    variables = ([service_value["variations"]] if shape == "variations"
                 else [sub["variations"] for sub in service_value["substitutions"].values()])
    missing = set()
    for variations in variables:
        missing |= set(needed) - set(apple_lists.plural_texts(variations))
    return missing


def _format_in_english(catalog_en, service_value):
    """True when the words around the variables of a counted phrase with substitutions are the English
    ones: the service filled them in, or nobody translated them. A format without words is no sentence."""
    if _shape(service_value) != "substitutions":
        return False
    words = placeholders.words(catalog_en["stringUnit"]["value"])
    return bool(words) and placeholders.words(service_value["stringUnit"]["value"]) == words


def _touching(locale, catalog_en, service_value, kept):
    """The first code of a text the pull takes (a form in `kept`) written against a word ("%@tarifa") on a side
    where the same argument of its English reference is not; None otherwise."""
    english, language = texts(catalog_en), locale.replace("_", "-").split("-")[0]
    for path, text in sorted(_taken_texts(service_value, kept).items()):
        reference = _reference(english, path)
        if reference is None:
            continue
        found = placeholders.touching(reference, text, language, _arg_num(catalog_en, path) or 1)
        if found:
            return found
    return None


def _edges(text):
    return text[:1].isspace(), text[-1:].isspace()


def _whitespace_at_edge(catalog_en, service_value, kept):
    """The first edge ("start" or "end") of a text the pull takes (a form in `kept`) that holds whitespace where its English
    reference holds none, or none where the English holds some; None otherwise. The code joins such a text to
    what comes before or after it ("Used at: " + an address), so a lost space runs the two together and an added
    one indents the line."""
    english = texts(catalog_en)
    for path, text in sorted(_taken_texts(service_value, kept).items()):
        reference = _reference(english, path)
        if reference is None or not text:
            continue
        for edge, have, want in zip(("start", "end"), _edges(text), _edges(reference)):
            if have != want:
                return ("whitespace at its %s, English has none" if have else
                        "no whitespace at its %s, English has some") % edge
    return None


def _kept_categories(locale, needed):
    """The plural categories a taken value keeps: the needed ones, and `zero` where CLDR defines it."""
    language = locale.replace("_", "-").split("-")[0]
    return set(needed) | ({"zero"} if language in ZERO_LANGUAGES else set())


def _take(catalog_en, service_value, kept):
    english = texts(catalog_en)
    shape = _shape(service_value)

    def respelled(path, text):
        return placeholders.respell(_reference(english, path), text, _arg_num(catalog_en, path))

    def plural(forms, prefix):
        return {"plural": {c: baseline_lists.unit(respelled(prefix + (c,), forms[c]))
                           for c in apple_lists.CATEGORIES if c in kept and c in forms}}

    if shape == "plain":
        return baseline_lists.unit(respelled((), service_value["stringUnit"]["value"]))
    if shape == "variations":
        return {"variations": plural(apple_lists.plural_texts(service_value["variations"]), ())}
    substitutions = {}
    for name, sub in service_value["substitutions"].items():
        known = catalog_en["substitutions"].get(name, {})
        substitutions[name] = {"argNum": sub["argNum"],
                               "formatSpecifier": known.get("formatSpecifier", sub["formatSpecifier"]),
                               "variations": plural(apple_lists.plural_texts(sub["variations"]), (name,))}
    return {"stringUnit": {"state": "translated", "value": respelled((), service_value["stringUnit"]["value"])},
            "substitutions": substitutions}


def _variables(localization):
    """[(argument, {category: text})] of the values a plural category is chosen for, in their order; none
    for a plain value. A form's `%arg` is spelled out."""
    shape = _shape(localization)
    if shape == "plain":
        return []
    if shape == "variations":
        forms = apple_lists.plural_texts(localization["variations"])
        return [(placeholders.count_position(forms.get("other", "")), forms)]
    return [(sub["argNum"], {c: placeholders.from_arg(text, sub["argNum"], sub["formatSpecifier"])
                             for c, text in apple_lists.plural_texts(sub["variations"]).items()})
            for sub in localization["substitutions"].values()]


def _shown(localization, chosen, spelling, at_zero="other"):
    """The sentence `localization` shows, its codes numbered, where the form of argument `a` is `chosen[a]`, or its
    `at_zero` form when that is a `zero` form it does not offer."""
    forms = [forms[at_zero if chosen[arg] == "zero" and "zero" not in forms else chosen[arg]]
             for arg, forms in _variables(localization)]
    if _shape(localization) == "variations":
        return placeholders.numbered(forms[0], spelling)
    return placeholders.numbered(localization["stringUnit"]["value"], spelling,
                                 dict(zip(localization.get("substitutions", {}), forms)))


def _readable(localization):
    """False for a value whose sentences cannot be put together: a substitution without its argument, or a
    text naming a variable the value does not hold."""
    subs = localization.get("substitutions", {})
    return all("argNum" in sub and "formatSpecifier" in sub for sub in subs.values()) and \
        all(placeholders.variables(text) <= (set() if path else set(subs)) for path, text in texts(localization).items())


def _choices(categories):
    """Every {argument: category} of {argument: categories}."""
    return [dict(zip(categories, combination)) for combination in itertools.product(*categories.values())]


def _same_wording(catalog_value, value, needed, at_zero):
    """True when both show the same sentence for every form the locale needs, and for 0 where one of them
    (`value` as it would be taken: a `zero` form the pull drops is already left out) offers a `zero` form; one without it shows its `at_zero` form for 0. A plain value stands for every form;
    a needed form the Catalog lacks is a difference."""
    if not (_readable(catalog_value) and _readable(value)):
        return False
    variables = _variables(catalog_value) + _variables(value)
    if not all(set(needed) <= set(forms) for _, forms in variables):
        return False
    categories = {arg: set(needed) for arg, _ in variables}
    for arg, forms in variables:
        categories[arg] |= {"zero"} & set(forms)
    return all(_shown(catalog_value, c, placeholders.body, at_zero) == _shown(value, c, placeholders.body, at_zero)
               for c in _choices(categories))


def _wordings(localization, at_zero="other"):
    """Every sentence `localization` can show, each code as its argument's number and kind: one form per argument,
    shared by its variables, and 0 where one of them offers a `zero` form; one without it shows its `at_zero` form."""
    variables = _variables(localization)
    categories = {}
    for arg, forms in variables:
        categories[arg] = categories.get(arg, set(forms) - {"zero"}) & set(forms)
    for arg, forms in variables:
        if "zero" in forms and all("zero" in f or at_zero in f for a, f in variables if a == arg):
            categories[arg].add("zero")
    return {_shown(localization, c, placeholders.body_kind, at_zero) for c in _choices(categories)}


def _is_english_copy_or_empty(catalog_en, catalog_value, key, at_zero="other"):
    """True when every text of the local value, or every sentence it shows (0 as `_wordings` shows it), is empty, an
    English one of any form, or the key, however its codes are spelled: an English copy in any shape is no Local
    translation."""
    if catalog_value is None:
        return True

    def wording(text):
        return placeholders.numbered(text, placeholders.body_kind, collections.defaultdict(str))

    english = set(texts(catalog_en).values()) | ({key} if key is not None else set())
    if all(text == "" or text in english for text in texts(catalog_value).values()):
        return True
    if not (_readable(catalog_en) and _readable(catalog_value)):
        return False
    english = {wording(t) for t in texts(catalog_en).values()} | _wordings(catalog_en) | \
        ({wording(key)} if key is not None else set())
    return all(text == "" or text in english for text in _wordings(catalog_value, at_zero))


def _missing_detail(missing):
    return "missing " + ", ".join(c for c in apple_lists.CATEGORIES if c in missing)


def _other_shape(catalog_en, service_value, needed):
    """The refusal of a translation whose shape differs from that of its unchanged English."""
    if _shape(service_value) == "plain":
        return Decision(REFUSED, None, PLURAL_FORM_MISSING, _missing_detail(needed))
    return Decision(REFUSED, None, PLACEHOLDER_MISMATCH,
                    "plural forms, English has none" if _shape(catalog_en) == "plain" else
                    "its plural format differs from the English")


def decide(locale, catalog_en, catalog_value, service_en, service_value, needed, key=None, at_zero="other"):
    """Decision(outcome, value, reason, detail) for one text in one locale. `at_zero` is the plural category the
    locale selects for 0 where no `zero` form is offered (apple_lists.zero_categories)."""
    english = catalog_en
    catalog_en = _normal(catalog_en)
    if service_value is None:
        return Decision(KEPT, None, None, None)
    if not _same_english(catalog_en, service_en):
        return Decision(REFUSED, None, ENGLISH_CHANGED, None)
    control = apple_lists.direction_control(texts(service_value).values())
    if control:
        return Decision(REFUSED, None, DIRECTION_CONTROL, control)
    if _shape(service_value) != _shape(catalog_en):
        return _other_shape(catalog_en, service_value, needed)
    found = _placeholder_mismatch(catalog_en, service_value) or _argument_mismatch(catalog_en, service_value)
    if found:
        return Decision(REFUSED, None, PLACEHOLDER_MISMATCH, found)
    variable = _variable_mismatch(catalog_en, service_value)
    if variable:
        return Decision(REFUSED, None, PLURAL_FORM_MISSING, variable)
    missing = _missing_forms(service_value, needed)
    if missing:
        return Decision(REFUSED, None, PLURAL_FORM_MISSING, _missing_detail(missing))
    if _format_in_english(catalog_en, service_value):
        return Decision(REFUSED, None, FORMAT_IN_ENGLISH, "the text around the plural variable is English")
    kept = _kept_categories(locale, needed)
    touched = _touching(locale, catalog_en, service_value, kept)
    if touched:
        return Decision(REFUSED, None, PLACEHOLDER_TOUCHES_WORD, 'a format code touches a word: "%s"' % touched)
    edge = _whitespace_at_edge(catalog_en, service_value, kept)
    if edge:
        return Decision(REFUSED, None, WHITESPACE_AT_EDGE, edge)
    value = _take(catalog_en, service_value, kept)
    structure = zero_loss_check.translation_structure
    if catalog_value is not None and (structure(catalog_value) == structure(value)
                                      or _same_wording(_normal(catalog_value, True), value, needed, at_zero)):
        return Decision(SAME, None, None, None)
    if _is_english_copy_or_empty(catalog_en, _normal(catalog_value), key, at_zero):
        return Decision(ADDED, value, None, None)
    return Decision(REPLACED, value, None, None)


# --- the whole Catalog --------------------------------------------------------------------------

Row = collections.namedtuple("Row", "locale key outcome service_key old new reason detail")
Summary = collections.namedtuple("Summary", "rows english_differences service_only catalog_only seen pending",
                                 defaults=({}, []))

STALE = "stale"
SOURCE_LOCALE = "en"


def _old_keys(key_map):
    """{current key: old key} of the Moved keys."""
    old = {}
    for baseline_key, current_keys in key_map["keys"].items():
        for current in current_keys:
            if current != baseline_key:
                old[current] = baseline_key
    return old


def counts_per_locale(rows):
    """{locale: {outcome: number of rows}}"""
    counts = {}
    for r in rows:
        counts.setdefault(r.locale, dict.fromkeys(OUTCOMES, 0))[r.outcome] += 1
    return counts


def to_json(value):
    """`value` as one line of JSON, a direction control (U+202A to U+202E, U+2066 to U+2069) as its \\u escape so that
    the line keeps its order."""
    return baseline_lists.DIRECTION_CONTROL.sub(lambda m: "\\u%04x" % ord(m.group()), json.dumps(
        value, ensure_ascii=False, sort_keys=True, separators=(",", ":")))


def value_json(localization):
    """A localization as one JSON token: a text as a string, a counted phrase as an object of
    category -> text (substitutions: the format and each variable's forms); none as ""."""
    if localization is None:
        return to_json("")
    shape = _shape(localization)
    if shape == "substitutions":
        return to_json({"format": localization["stringUnit"]["value"],
                      "substitutions": {n: apple_lists.plural_texts(s["variations"]) for n, s in localization["substitutions"].items()}})
    if shape == "variations":
        return to_json(apple_lists.plural_texts(localization["variations"]))
    return to_json(localization["stringUnit"]["value"])


def _held_back(english, seen, pending, locale, key, translation):
    """The translation JSON when the guard refuses `translation` (AC-15), else None: the key's English
    moved since the last recorded pull, or the translation is the one held back since it moved. Before
    the first recorded pull only decide() compares the English."""
    if translation is None or seen is None:
        return None
    held = value_json(translation)
    if key in seen and seen[key] != value_json(english):
        return held
    return held if pending.get((locale, key)) == held else None


def merge(catalog, service_en, service_locales, key_map, needed, last=None, at_zero=None):
    """(merged Catalog, Summary) of a translation pull. Pure: the inputs are not changed. `last` is the
    (seen English, pending translations) of the last recorded pull, None before the first; `at_zero` is
    {locale: category}, see decide()."""
    merged = copy.deepcopy(catalog)
    catalog_locales = {l for e in catalog["strings"].values() for l in e.get("localizations", {})}
    catalog_locales.discard(SOURCE_LOCALE)
    pulled_locales = set(service_locales) - {SOURCE_LOCALE}
    shared = sorted(catalog_locales & pulled_locales)
    service_only = sorted(pulled_locales - catalog_locales)
    old_keys = _old_keys(key_map)

    seen, pending = last if last is not None else (None, {})
    rows, english_differences, seen_now, pending_now, evaluated = [], [], {}, [], set()
    for key in sorted(catalog["strings"]):
        entry = catalog["strings"][key]
        if entry.get("extractionState") == STALE:
            continue
        english = apple_lists.english_of(key, entry)
        seen_now[key] = value_json(english)
        # The English a translation is checked against: the key's own, and a Moved key's old key's.
        for compared in (key, old_keys.get(key)):
            if compared in service_en and not _same_english(english, service_en[compared]):
                english_differences.append((key, english, service_en[compared], None if compared == key else compared))
        for locale in shared:
            translations = service_locales[locale]
            service_key = key if key in translations or key not in old_keys else old_keys[key]
            current = entry.get("localizations", {}).get(locale)
            translation = translations.get(service_key)
            held = _held_back(english, seen, pending, locale, key, translation)
            if held is not None:
                d = Decision(REFUSED, None, ENGLISH_CHANGED, None)
            else:
                d = decide(locale, english, current, service_en.get(service_key), translation, needed[locale], key,
                           (at_zero or {}).get(locale, "other"))
            evaluated.add((locale, key))
            if d.reason == ENGLISH_CHANGED:
                # Held until re-translated, also on the first pull, and after a push updated the English where `last` has it.
                pending_now.append((locale, key, value_json(translation)))
            elif translation is None and (locale, key) in pending:
                pending_now.append((locale, key, pending[(locale, key)]))
            rows.append(Row(locale, key, d.outcome, None if service_key == key else service_key,
                            current, d.value, d.reason, d.detail))
            if d.outcome in (ADDED, REPLACED):
                merged["strings"][key].setdefault("localizations", {})[locale] = d.value
        # A service-only locale has no row, but a translation of other English is held as a shared one is.
        for locale in service_only:
            translations = service_locales[locale]
            service_key = key if key in translations or key not in old_keys else old_keys[key]
            translation = translations.get(service_key)
            if translation is None:
                continue
            evaluated.add((locale, key))
            if (_held_back(english, seen, pending, locale, key, translation) is not None
                    or not _same_english(english, service_en.get(service_key))):
                pending_now.append((locale, key, value_json(translation)))
    # A held translation this pull did not look at (its locale not on the service, no translation there in a
    # service-only locale, its entry Unused) stays held.
    pending_now += [(l, k, v) for (l, k), v in pending.items() if (l, k) not in evaluated and k in catalog["strings"]]
    return merged, Summary(rows, english_differences, service_only,
                           sorted(catalog_locales - pulled_locales), seen_now, sorted(pending_now))


def lost_local_translations(before, after, rows):
    """[(key, locale)] whose localization differs between `before` and `after` without an added or
    replaced row: a Local translation lost."""
    taken = {(r.key, r.locale) for r in rows if r.outcome in (ADDED, REPLACED)}
    lost = []
    for key in sorted(set(before["strings"]) | set(after["strings"])):
        was = before["strings"].get(key, {}).get("localizations", {})
        now = after["strings"].get(key, {}).get("localizations", {})
        for locale in sorted(set(was) | set(now)):
            if was.get(locale) != now.get(locale) and (key, locale) not in taken:
                lost.append((key, locale))
    return lost
