"""Format-code arguments of a text: matching a translation's arguments to the English source by
number and kind, and respelling them as the English spells them (translation pull, AC-05).

CODE is the format-code pattern of the translation sync, apple_lists.py and zero_loss_check.py. Like
format.swift's argument inference (zero_loss_check._SWIFT_CODE), it takes no space flag: "50% since" is
prose, not `% s`; a number is ASCII digits only, as Foundation reads it. Foundation formats more than CODE describes (`% d`, `%.f`, `%*d`), so a translation of a
text that takes an argument is refused when it holds a percent CODE does not account for (unread).
"""
import re
import unicodedata

# A width never starts with 0, which is the flag: with no character that both the flags and the width can take,
# a failed match gives each character back once, so a scan is linear in the text (a long `%000…` included).
CODE = re.compile(r"%(?:([0-9]+)\$)?(?:#@(\w+)@|[-+0#']*(?:[1-9][0-9]*|\*)?(?:\.[0-9]+)?(?:hh|h|ll|l|q|z|t|j|L)?([@dDiuUfFeEgGaAxXoOcCsSp]))")

# `%%` first, so an escaped percent is never read as the start of a code; `%arg`, the count of a substitution form,
# before `%a`.
_TOKEN = re.compile(r"%%|%arg|" + CODE.pattern)

WHOLE = "whole number"
DECIMAL = "decimal number"
OBJECT = "text/object"

ARG = "%arg"  # the count in a form of a substitution
_COUNT = re.compile(r"%%|(%arg)")  # whatever follows it: `%lldd` of a service form becomes `%argd`
_ANY_DIGIT = re.compile("%%|" + CODE.pattern.replace("[1-9][0-9]*", r"(?!0)\d+").replace("[0-9]", r"\d"))  # a code that may be numbered with digits Foundation does not read
_PERCENT = re.compile(r"%%|%arg|" + CODE.pattern + r"|(?P<unread>%\S?[^%]{0,2})")


def kind(conversion):
    return OBJECT if conversion in "@sS" else DECIMAL if conversion in "fFeEgGaA" else WHOLE


def positions(text, first=1):
    """(match, argument position) per code and `%#@name@` variable of `text`, in text order. Unnumbered ones have
    their own counter from `first`, as in Foundation: `%1$@ %@` reads argument 1 twice. In a form of a substitution
    `first` is the substitution's argument; the Catalog compile numbers a form of plural variations from 1."""
    unnumbered = first - 1
    for m in _TOKEN.finditer(text):
        if m.group(0) in ("%%", ARG):
            continue
        if m.group(1):
            yield m, int(m.group(1))
        else:
            unnumbered += 1
            yield m, unnumbered


def codes(text, first=1):
    """(match, position) per argument code of `text`, in text order. `%#@name@` takes a position
    but is not an argument."""
    return ((m, position) for m, position in positions(text, first) if not m.group(2))


def variables(text):
    """The names of the `%#@name@` variables `text` refers to."""
    return {m.group(2) for m in _TOKEN.finditer(text) if m.group(0) != "%%" and m.group(2)}


def words(text):
    """The words of `text` outside its codes and variables, case folded."""
    return re.findall(r"[^\W\d_]+", _TOKEN.sub(" ", text).casefold())


def variable_positions(text):
    """{name: {argument position}} of the `%#@name@` variables `text` refers to."""
    found = {}
    for m, position in positions(text):
        if m.group(2):
            found.setdefault(m.group(2), set()).add(position)
    return found


def arguments(text, first=1):
    return {position: kind(m.group(3)) for m, position in codes(text, first)}


def count_position(text):
    """The position of the first whole-number argument of `text` (the count of plural variations), or None."""
    return next((position for m, position in codes(text) if kind(m.group(3)) == WHOLE), None)


def holds_count(text):
    return any(m.group(1) for m in _COUNT.finditer(text))


def unread(english, translation):
    """The first percent of `translation` that is no escape, no code CODE describes and no count, when the English
    takes an argument (the app formats the text), else None. `*` reads a second argument, so it is not described.
    A code spelled with a digit other than 0-9 is found whatever the English takes."""
    for m in _ANY_DIGIT.finditer(translation):
        if not m.group(0).startswith("%%") and not CODE.fullmatch(m.group(0)):
            return m.group(0)
    if not (arguments(english) or variables(english) or holds_count(english)):
        return None
    for m in _PERCENT.finditer(translation):
        if m.group("unread") or "*" in m.group(0):
            return m.group(0).strip()
    return None


# Scripts that write no space between words: a code may touch their letters (ja "%@を", ko "%@로").
_UNSPACED_SCRIPTS = ("CJK", "HIRAGANA", "KATAKANA", "HANGUL", "THAI", "LAO", "KHMER", "MYANMAR", "TIBETAN")
# Languages that write no space between words: a code may touch any letter in them (zh "收到%@Dash").
UNSPACED_LANGUAGES = {"ja", "zh", "th", "lo", "km", "my", "bo"}


def _word_character(character):
    if not (character.isalpha() or character.isdigit()):
        return False
    return not unicodedata.name(character, "").startswith(_UNSPACED_SCRIPTS)


def _touches(text, first=1):
    """(argument, side, word) per side of a code or variable of `text` written against a letter or digit, in text
    order: `argument` is its position (as positions() reads it from `first`) or ARG for the count of a form, `side`
    "before" or "after", `word` the code with the word it touches ("%@tarifa", "1%@"). A neighbour that belongs to
    another code (`%1$lld%2$@`) is none, nor a letter of a script that writes no space between words. A literal
    percent written against the code is part of it: in "%lld%%debido" the argument runs into "debido"."""
    tokens = list(_TOKEN.finditer(text))
    taken = {i for m in tokens for i in range(m.start(), m.end())}
    at = {m.start(): position for m, position in positions(text, first)}

    def word_at(i):
        return 0 <= i < len(text) and i not in taken and _word_character(text[i])

    for m in tokens:
        if m.group(0) == "%%":
            continue
        argument = ARG if m.group(0) == ARG else at[m.start()]
        first_unit, last_unit = m.start(), m.end()
        while text.startswith("%%", last_unit):
            last_unit += 2
        while first_unit >= 2 and text.startswith("%%", first_unit - 2):
            first_unit -= 2
        start, end = first_unit, last_unit
        while word_at(start - 1):
            start -= 1
        while word_at(end):
            end += 1
        for side, touches in (("before", start < first_unit), ("after", end > last_unit)):
            if touches:
                yield argument, side, text[start:end]


def touching(english, translation, language=None, first=1):
    """The first code or variable of `translation` written against a word ("%@tarifa", "1%@") on a side where the
    same argument of `english` is not, else None: on screen the argument runs into that word. In a language that
    writes no space between words any letter may touch it. `first` as in positions()."""
    if language in UNSPACED_LANGUAGES:
        return None
    allowed = {(argument, side) for argument, side, _ in _touches(english, first)}
    return next((word for argument, side, word in _touches(translation, first) if (argument, side) not in allowed),
                None)


def takes_second_argument(text):
    """True when a code of `text` reads its width from another argument (`%*d`)."""
    return any("*" in m.group(0) for m, _ in codes(text))


def to_arg(text, position, specifier=None):
    """Every whole-number code of argument `position` in a substitution form becomes `%arg`, and every other
    unnumbered code gets its number: without the count's code it would count as another argument. A code with
    `*` reads a second argument: it stays, so unread() finds it. With `specifier`, a whole-number code spelled
    otherwise is not the count's: it keeps its spelling."""
    for m, at in reversed(list(codes(text, position))):
        if "*" in m.group(0):
            continue
        if at == position and kind(m.group(3)) == WHOLE and specifier in (None, body(m)):
            code = ARG
        elif m.group(1):
            continue
        else:
            code = "%%%d$%s" % (at, m.group(0)[1:])
        text = text[:m.start()] + code + text[m.end():]
    return text


def from_arg(text, position, specifier):
    """A form of a substitution with its `%arg` spelled as the code of argument `position`, the reverse of to_arg."""
    return _COUNT.sub(lambda m: "%%%d$%s" % (position, specifier) if m.group(1) else m.group(0), text)


def numbered(text, spelling, forms=None):
    """`text` with every code as its argument's number and `spelling(match)`, and every variable as its text in `forms`."""
    out, last = [], 0
    for m, position in positions(text):
        out.append(text[last:m.start()])
        out.append(numbered(forms[m.group(2)], spelling) if m.group(2) else "%%%d$%s" % (position, spelling(m)))
        last = m.end()
    return "".join(out) + text[last:]


def body(m):
    """The code `m` without its `%` and number."""
    return m.group(0)[1:].partition("$")[2] if m.group(1) else m.group(0)[1:]


def body_kind(m):
    return kind(m.group(3))


def mismatch(english, translation, plural_category=None, arg_num=None):
    """None when `translation` takes the same arguments as `english`, else the first difference by
    position. A plural form other than `other` may leave out the count: for a counted phrase, `english` is
    its `other` form and the count its first whole-number argument; for a substitution's form, the count is
    `%arg`, argument `arg_num`. An English code with `*` reads its width from another argument: a translation
    without one would leave that argument out."""
    first = arg_num or 1
    star = next((position for m, position in codes(english, first) if "*" in m.group(0)), None)
    if star is not None and not takes_second_argument(translation):
        return "argument %d takes a width argument (*) in English" % star
    want, have = arguments(english, first), {}
    for m, position in codes(translation, first):
        have.setdefault(position, set()).add(kind(m.group(3)))
    optional = plural_category not in (None, "other")
    if arg_num is not None:
        in_english, in_translation = holds_count(english), holds_count(translation)
        if in_english and not in_translation and not optional:
            return "argument %d missing" % arg_num
        if in_translation and not in_english:
            return "argument %d extra" % arg_num
    elif holds_count(translation) and not holds_count(english):  # outside a substitution Foundation reads it as `%a`
        return "%s extra" % ARG
    count = count_position(english) if optional and arg_num is None else None
    for position in sorted(set(want) | set(have)):
        if position not in have:
            if position == count:
                continue
            return "argument %d missing" % position
        if position not in want:
            return "argument %d extra" % position
        for other in sorted(have[position] - {want[position]}):
            return "argument %d is %s, English has %s" % (position, other, want[position])
    return None


def respell(english, translation, arg_num=None):
    """`translation` with each argument spelled as `english` spells it (flags, width, precision,
    length, conversion), keeping the translation's numbering. Call only when mismatch() is None."""
    spelling = {position: body(m) for m, position in codes(english, arg_num or 1)}
    out, last = [], 0
    for m, position in codes(translation, arg_num or 1):
        out.append(translation[last:m.start()])
        out.append("%" + (m.group(1) + "$" if m.group(1) else "") + spelling[position])
        last = m.end()
    out.append(translation[last:])
    return "".join(out)
