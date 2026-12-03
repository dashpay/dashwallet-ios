"""Convert between the String Catalog and the Apple list formats the translation service holds
(`Localizable.strings` for plain texts, `Localizable.stringsdict` for counted phrases), ADR-0076.

english_lists() writes the Catalog's English for a source push; it reads no other locale.
Parsing the service's lists reuses baseline_lists.
"""
import os
import plistlib
import tempfile

import baseline_lists
import placeholders
from baseline_lists import (CONTROL, DIRECTION_CONTROL, FORMAT_KEY, NONCHARACTER, PLURAL_RULE, SPEC_TYPE_KEY,
                            VALUE_TYPE_KEY, shown)

STALE = "stale"
COUNT_VARIABLE = "count"

_STRINGS_ESCAPES = {"\\": "\\\\", '"': '\\"', "\n": "\\n", "\t": "\\t", "\r": "\\r"}


class ListsError(Exception):
    pass


def english_of(key, entry):
    """The entry's English localization; the key itself where it has none."""
    return entry.get("localizations", {}).get("en") or baseline_lists.unit(key)


def plural_texts(variations):
    """{category: text} of a localization's plural variations."""
    return {c: u["stringUnit"]["value"] for c, u in variations["plural"].items()}


def english_lists(catalog):
    """(strings_text, stringsdict_bytes) of the Catalog's English, Unused entries left out. Keys sorted,
    UTF-8, `\\n`."""
    english = {}
    for key, entry in catalog["strings"].items():
        if entry.get("extractionState") == STALE:
            continue
        english[key] = english_of(key, entry)
        _check_entry(key, english[key])

    plain, counted = {}, {}
    for key, localization in english.items():
        if "variations" in localization or "substitutions" in localization:
            _check_counted(key, localization)
            counted[key] = stringsdict_entry(key, localization)
        elif "stringUnit" in localization:
            plain[key] = localization["stringUnit"]["value"]
        else:
            raise ListsError('key "%s": unknown English localization shape' % shown(key))
    return strings_text(plain), plistlib.dumps(counted, sort_keys=True)


NUL_NAME, SURROGATE_NAME = "a NUL character", "half of a surrogate pair"
NONCHARACTER_NAME = "a noncharacter (U+FFFE or U+FFFF)"
DIRECTION_NAME = "a direction control (U+202A to U+202E, U+2066 to U+2069)"


def check_texts(catalog):
    """Raise ListsError naming the first Catalog key that holds a key or text a list cannot carry (text_problem, and
    a carriage return in a counted phrase), in any entry and locale, or a comment the Catalog cannot be written with."""
    for key, entry in catalog["strings"].items():
        _check_entry(key, entry.get("localizations", {}))
        for localization in entry.get("localizations", {}).values():
            if "variations" in localization or "substitutions" in localization:
                _check_counted(key, localization)
        problem = text_problem(entry.get("comment") or "")
        if problem in (NUL_NAME, SURROGATE_NAME):  # the Catalog cannot be written with it; a list gets a space for any other
            raise ListsError('key "%s": the comment holds %s' % (shown(key), problem))


def _check_counted(key, localization):
    """XML end-of-line handling would turn a carriage return into a newline."""
    if "\r" in key:
        raise ListsError('key "%s": a counted key holds a carriage return' % shown(key))
    if any("\r" in text for text in _texts(localization)):
        raise ListsError('key "%s": a counted text holds a carriage return' % shown(key))
    if "variations" in localization and any(placeholders.variables(text)
                                            for text in plural_texts(localization["variations"]).values()):
        raise ListsError('key "%s": a plural form names a variable (%%#@name@); make it a substitution' % shown(key))


def _check_entry(key, value):
    problem = text_problem(key)
    if problem:
        raise ListsError('key "%s": the key holds %s' % (shown(key), problem))
    problem = next(filter(None, map(text_problem, _texts(value))), None)
    if problem:
        raise ListsError('key "%s": a text holds %s' % (shown(key), problem))


def text_problem(text):
    """What in `text` a list cannot carry, or None: a NUL character (the Catalog compile refuses it), another
    control character than tab, newline and carriage return, or U+FFFE or U+FFFF (an XML list cannot hold them), or
    half of a surrogate pair (UTF-8 cannot encode it). A carriage return is refused only in a counted key or text
    (english_lists) and in a .stringsdict (stringsdict_problem): XML reads it back as a newline."""
    if "\0" in text:
        return NUL_NAME
    if any("\ud800" <= ch <= "\udfff" for ch in text):  # before the rest: nothing can write it, a comment included
        return SURROGATE_NAME
    if CONTROL.search(text):
        return "a control character"
    if NONCHARACTER.search(text):
        return NONCHARACTER_NAME
    return None


def char_problem(key, *texts):
    """'key "<key>" holds a NUL character' when the key or one of `texts` holds one, else 'key "<key>" holds a
    control character' when one holds a control character other than tab, newline and carriage return, else
    'key "<key>" holds a noncharacter (U+FFFE or U+FFFF)' when one holds one, else None."""
    if any("\0" in text for text in (key,) + texts):
        return 'key "%s" holds a NUL character' % shown(key)
    if any(CONTROL.search(text) for text in (key,) + texts):
        return 'key "%s" holds a control character' % shown(key)
    if any(NONCHARACTER.search(text) for text in (key,) + texts):
        return 'key "%s" holds %s' % (shown(key), NONCHARACTER_NAME)
    return None


def strings_problem(pairs):
    """Why parsed .strings pairs cannot be read as a list, or None: a key that appears twice, whatever its values,
    or char_problem."""
    seen = set()
    for key, value in pairs:
        if key in seen:
            return 'duplicate key "%s"' % shown(key)
        seen.add(key)
        problem = char_problem(key, value)
        if problem:
            return problem
    return None


def direction_control(texts):
    """'U+<code>' of the first direction control (DIRECTION_CONTROL) in `texts`, else None."""
    found = next(filter(None, map(DIRECTION_CONTROL.search, texts)), None)
    return "U+%04X" % ord(found.group()) if found else None


def english_direction_control(catalog):
    """'key "<key>" holds U+<code>, …' of the first entry in use whose key holds a direction control, or 'the English of
    key "<key>" holds U+<code>, …' of one whose English does, else None. The push sends both, and its read-back refuses
    them."""
    for key, entry in sorted(catalog["strings"].items()):
        if entry.get("extractionState") != STALE:
            found = direction_control([key])
            where = 'key "%s"' if found else 'the English of key "%s"'
            found = found or direction_control(_texts(english_of(key, entry)))
            if found:
                return (where + " holds %s, %s") % (shown(key), found, DIRECTION_NAME)
    return None


def direction_problem(entries):
    """'key "<key>" holds a direction control (…)' for the first of {key: text or parsed .stringsdict spec} whose key
    or a text in it holds one, else None."""
    key = next((k for k, v in entries.items() if direction_control(_texts({k: v}))), None)
    return None if key is None else 'key "%s" holds %s' % (shown(key), DIRECTION_NAME)


def _texts(value):
    """Every text in a Catalog localization: its values and its dictionary keys (substitution names)."""
    if isinstance(value, str):
        yield value
    elif isinstance(value, dict):
        for k, v in value.items():
            yield k
            yield from _texts(v)
    elif isinstance(value, list):
        for v in value:
            yield from _texts(v)


def strings_text(texts, comments=None):
    """A .strings list of {key: text}, each pair after its comment in {key: comment} when that holds one."""
    return "".join('%s"%s" = "%s";\n' % (_comment((comments or {}).get(k, "")), _escape(k), _escape(v))
                   for k, v in sorted(texts.items()))


def _comment(text):
    """`text` as a comment line of a .strings list, "" when it is blank. What a list cannot carry in it becomes a space,
    and `*/` loses its meaning: a comment is context for a Translator, so it never stops a run."""
    text = "".join(" " if text_problem(ch) else ch for ch in text).replace("*/", "* /").strip()
    return "/* %s */\n" % text if text else ""


def _escape(text):
    return "".join(_STRINGS_ESCAPES.get(ch, ch) for ch in text)


def _plural_forms(variations, key):
    if set(variations) != {"plural"}:
        raise ListsError('key "%s": variations other than plural: %s' % (shown(key), sorted(variations)))
    return plural_texts(variations)


def _variable(value_type, forms):
    body = {SPEC_TYPE_KEY: PLURAL_RULE, VALUE_TYPE_KEY: value_type}
    body.update(forms)
    return body


def stringsdict_entry(key, localization):
    """A counted phrase as one .stringsdict entry: plural variations become `%#@count@` with the whole
    sentence in each form, every code numbered when the count is not argument 1; substitutions keep their
    format, each `%arg` numbered by its argNum."""
    if "substitutions" in localization:
        entry = {FORMAT_KEY: localization["stringUnit"]["value"]}
        for name, sub in localization["substitutions"].items():
            if placeholders.variable_positions(entry[FORMAT_KEY]).get(name, {sub["argNum"]}) != {sub["argNum"]}:
                raise ListsError('key "%s": variable %s reads argument %d but stands where its format reads another; '
                                 'number it in the Catalog (%%%d$#@%s@)' % (shown(key), name, sub["argNum"],
                                                                           sub["argNum"], name))
            spelled = "%%%d$%s" % (sub["argNum"], sub["formatSpecifier"])
            forms = {c: v.replace("%arg", spelled) for c, v in _plural_forms(sub["variations"], key).items()}
            entry[name] = _variable(sub["formatSpecifier"], forms)
        return entry

    forms = _plural_forms(localization["variations"], key)
    count = next(((m, position) for m, position in placeholders.codes(forms["other"])
                  if placeholders.kind(m.group(3)) == placeholders.WHOLE), None)
    if count is None:
        raise ListsError('key "%s": the other form has no whole-number argument to count' % shown(key))
    m, position = count
    value_type = _length(m.group(0)) + m.group(3)
    if m.group(1) or position != 1:
        # An unnumbered `%#@count@` selects by argument 1, and Foundation does not format a numbered one with
        # unnumbered forms: both get their numbers, also when only some forms number their codes.
        fmt = "%%%d$#@%s@" % (position, COUNT_VARIABLE)
        forms = {c: placeholders.numbered(v, placeholders.body) for c, v in forms.items()}
    else:
        fmt = "%%#@%s@" % COUNT_VARIABLE
    return {FORMAT_KEY: fmt, COUNT_VARIABLE: _variable(value_type, forms)}


def _length(code):
    """The length modifier just before the conversion of a format code (`ll` in `%lld`)."""
    body = code[:-1]
    for modifier in ("hh", "ll", "h", "l", "q", "z", "t", "j", "L"):
        if body.endswith(modifier):
            return modifier
    return ""


def same_english_entry(ours, service):
    """True when `service` carries the English of `ours`, the entry of plural variations: both are one whole plural
    variable, the same but for its name and for how the format numbers it. The pull reads neither, so it takes the
    two as the same English; of a substitution it reads both."""
    return _whole_variable(ours) is not None and _whole_variable(ours) == _whole_variable(service)


def with_service_variable(ours, service):
    """`ours`, an entry of plural variations, under the name of the whole plural variable `service` holds for the same
    key, with the service's format when it reads the same argument: the service keys a .stringsdict text by its key and
    that name, so a rename would detach its translations. `ours` as it is when either is not one whole plural variable."""
    mine, theirs = _whole_variable(ours), _whole_variable(service)
    if mine is None or theirs is None:
        return ours
    name = baseline_lists.WHOLE_VARIABLE.fullmatch(service[FORMAT_KEY]).group(1)
    fmt = service[FORMAT_KEY] if mine[0] == theirs[0] else \
        "%%%d$#@%s@" % (mine[0], name) if "$" in ours[FORMAT_KEY] else "%%#@%s@" % name
    return {FORMAT_KEY: fmt, name: mine[1]}


def _whole_variable(entry):
    """(argument position, body) of an entry that is one whole plural variable and nothing else, else None."""
    fmt = entry.get(FORMAT_KEY)
    match = baseline_lists.WHOLE_VARIABLE.fullmatch(fmt) if isinstance(fmt, str) else None
    if match is None or set(entry) != {FORMAT_KEY, match.group(1)}:
        return None
    return next(position for _, position in placeholders.positions(fmt)), entry[match.group(1)]


# --- service lists -> Catalog form ---------------------------------------------------------

CATEGORIES = ("zero", "one", "two", "few", "many", "other")


def read_locale(strings_text, stringsdict_bytes, where, english, resource_of=None):
    """{key: localization} of one locale's service lists, in Catalog form. A missing or empty value is
    no translation. A counted phrase takes the shape of its English localization in `english`
    (substitutions, else plural variations; a key with no English: plural variations when one variable
    is the whole format); its forms are read by category name. A key in both lists is read from the list
    `resource_of` names for it (resources_of), else from the .stringsdict."""
    plain, counted = read_lists(strings_text, stringsdict_bytes, where, english)
    return merge_lists(plain, counted, resource_of or {})


def read_lists(strings_text, stringsdict_bytes, where, english):
    """({key: localization} of the .strings list, {key: localization} of the .stringsdict list) of one locale,
    as read_locale reads them."""
    pairs = list(baseline_lists.parse_strings(strings_text, where + "/Localizable.strings"))
    problem = strings_problem(pairs)
    if problem:
        raise ListsError("%s/Localizable.strings: %s" % (where, problem))
    plain = {key: baseline_lists.unit(value) for key, value in pairs if value}
    counted = {}
    if stringsdict_bytes:
        try:
            plist = plistlib.loads(stringsdict_bytes)
        except Exception as exc:
            raise ListsError("%s/Localizable.stringsdict: cannot parse: %s" % (where, exc))
        problem = stringsdict_problem(plist) or stringsdict_duplicate(stringsdict_bytes)
        if problem:
            raise ListsError("%s/Localizable.stringsdict: cannot parse: %s" % (where, problem))
        for key, spec in plist.items():
            localization = _counted(key, spec, english.get(key), where + "/Localizable.stringsdict")
            if localization is not None:
                counted[key] = localization
    return plain, counted


STRINGS_LIST, DICT_LIST = "Localizable.strings", "Localizable.stringsdict"


def resources_of(english_plain, english_counted, english):
    """{key: STRINGS_LIST or DICT_LIST}: the list of the service's English (read_lists of the source) that a key's
    translations and its English are both read from. A key in both lists: the one of the Catalog's shape (a counted
    phrase, substitutions included, or a plain text), the .stringsdict for a key the Catalog lacks."""
    def counted_shape(key):
        loc = english.get(key)
        return loc is None or "variations" in loc or "substitutions" in loc
    return {key: DICT_LIST if key in english_counted and (key not in english_plain or counted_shape(key)) else STRINGS_LIST
            for key in set(english_plain) | set(english_counted)}


def merge_lists(plain, counted, resource_of):
    """{key: localization} of one locale: a key `resource_of` names is read from that list alone, so its translation
    is compared with the English of the same list; any other key from the .stringsdict, else the .strings."""
    out = {}
    for key in list(plain) + [k for k in counted if k not in plain]:  # in the order of the lists
        source = resource_of.get(key)
        if source == STRINGS_LIST or (source is None and key not in counted):
            if key in plain:
                out[key] = plain[key]
        elif key in counted:
            out[key] = counted[key]
    return out


MAX_NESTING = 8  # a plural rule inside a device or width rule nests 4 dictionaries under a key


def stringsdict_problem(plist):
    """Why a parsed .stringsdict cannot be read as one, or None: its root is a dictionary and every value
    is text without a NUL character (the Catalog compile refuses it), another control character than tab and
    newline, U+FFFE or U+FFFF (an XML list cannot hold them, and reads a carriage return back as a newline), or a
    dictionary of the same with such text keys, at most MAX_NESTING dictionaries deep. The walk
    keeps its own stack, so no depth raises RecursionError here or in a later reader."""
    if not isinstance(plist, dict):
        return "the root is not a dictionary"
    if not all(isinstance(k, str) for k in plist):  # a binary list can hold an integer key
        return "a key is not text"
    for key, value in plist.items():
        if _dict_char_problem(key):
            return _dict_char_problem(key)
        pending = [(value, 1)]
        while pending:
            value, depth = pending.pop()
            if isinstance(value, dict):
                if depth > MAX_NESTING:
                    return 'key "%s" nests dictionaries deeper than %d levels' % (shown(key), MAX_NESTING)
                if not all(isinstance(k, str) for k in value):
                    return 'key "%s" holds a key that is not text' % shown(key)
                if any("\0" in k for k in value):
                    return 'key "%s" holds a key with a NUL character' % shown(key)
                if any(CONTROL.search(k) for k in value):
                    return 'key "%s" holds a key with a control character' % shown(key)
                if any(NONCHARACTER.search(k) for k in value):
                    return 'key "%s" holds a key with %s' % (shown(key), NONCHARACTER_NAME)
                if any("\r" in k for k in value):
                    return 'key "%s" holds a key with a carriage return' % shown(key)
                pending.extend((v, depth + 1) for v in value.values())
            elif not isinstance(value, str):
                return 'key "%s" holds a value that is not text' % shown(key)
            elif _dict_char_problem(key, value):
                return _dict_char_problem(key, value)
    return None


class _Duplicate(Exception):  # not a ValueError: the binary reader turns those into InvalidFileException
    pass


class _UniqueKeys(dict):
    def __setitem__(self, key, value):
        if key in self:
            raise _Duplicate(key)
        super().__setitem__(key, value)


def stringsdict_duplicate(data):
    """'duplicate key "<key>"' when a dictionary of the .stringsdict `data` holds a key twice, else None. plistlib
    keeps the last value of a repeated key; `data` is one plistlib already reads."""
    try:
        plistlib.loads(data, dict_type=_UniqueKeys)
    except _Duplicate as e:
        return 'duplicate key "%s"' % shown(str(e.args[0]))
    return None


def _dict_char_problem(key, *texts):
    """char_problem, or 'key "<key>" holds a carriage return' when the key or one of `texts` holds one, else None."""
    problem = char_problem(key, *texts)
    if problem is None and any("\r" in text for text in (key,) + texts):
        return 'key "%s" holds a carriage return' % shown(key)
    return problem


def _forms(body):
    return {c: baseline_lists.unit(v) for c, v in body.items() if c in CATEGORIES and isinstance(v, str) and v}


def _counted(key, spec, english, where):
    if not isinstance(spec, dict) or not isinstance(spec.get(FORMAT_KEY), str):
        raise ListsError('%s: key "%s": no %s' % (where, shown(key), FORMAT_KEY))
    fmt = spec[FORMAT_KEY]
    variables = {name: body for name, body in spec.items()
                 if name != FORMAT_KEY and isinstance(body, dict) and body.get(SPEC_TYPE_KEY) == PLURAL_RULE}
    # One variable that is the whole format, and nothing else; else whatever is around it would be dropped.
    match = baseline_lists.WHOLE_VARIABLE.fullmatch(fmt)
    whole = match is not None and set(spec) == {FORMAT_KEY, match.group(1)} and match.group(1) in variables
    as_substitutions = not whole or (english is not None and "substitutions" in english)
    if as_substitutions:
        substitutions = {}
        for name, body in variables.items():
            known = (english or {}).get("substitutions", {}).get(name, {})
            places = sorted(placeholders.variable_positions(fmt).get(name, ()))
            found = baseline_lists.numbered_variable(fmt, name)
            arg = found if found is not None else known.get("argNum") or (places[0] if places else 1)
            forms = {c: baseline_lists.unit(placeholders.to_arg(u["stringUnit"]["value"], arg))
                     for c, u in _forms(body).items()}
            if forms:
                substitutions[name] = {"argNum": arg, "formatSpecifier": body.get(VALUE_TYPE_KEY, ""),
                                       "variations": {"plural": forms}}
        return {"stringUnit": {"state": "translated", "value": fmt}, "substitutions": substitutions} \
            if substitutions else None
    forms = _forms(next(iter(variables.values())))
    return {"variations": {"plural": forms}} if forms else None


def _probe(locales, categories, counts):
    """The category Foundation selects in each locale for each count, of an entry that offers `categories`."""
    import foundation_format

    with tempfile.TemporaryDirectory(prefix="plural-categories-") as root:
        body = {SPEC_TYPE_KEY: PLURAL_RULE, VALUE_TYPE_KEY: "d"}
        body.update({c: c for c in categories})
        data = plistlib.dumps({"k": {FORMAT_KEY: "%#@n@", "n": body}})
        for locale in locales:
            folder = os.path.join(root, locale + ".lproj")
            os.makedirs(folder)
            with open(os.path.join(folder, "Localizable.strings"), "w") as f:
                f.write("")
            with open(os.path.join(folder, "Localizable.stringsdict"), "wb") as f:
                f.write(data)
        return foundation_format.format_texts(root, [(l, "k", [n]) for l in locales for n in counts])


def needed_categories(locales):
    """{locale: set of plural categories} Foundation selects for the locale at the zero-loss check's
    sample counts, plus `other`. Foundation takes a `zero` form for 0 in every locale once it is offered,
    so `zero` counts only where Foundation selects it for a count other than 0."""
    from zero_loss_check import COUNTS

    needed = {locale: {"other"} for locale in locales}
    for r in _probe(locales, CATEGORIES[1:], COUNTS):
        needed[r["locale"]].add(r["text"])
    for r in _probe(locales, CATEGORIES, COUNTS):
        if r["text"] == "zero" and r["args"][0] != 0:
            needed[r["locale"]].add("zero")
    return needed


def zero_categories(locales):
    """{locale: the plural category Foundation selects for 0 where no `zero` form is offered}."""
    return {r["locale"]: r["text"] for r in _probe(locales, CATEGORIES[1:], (0,))}
