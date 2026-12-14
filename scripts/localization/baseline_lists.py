"""Read the Baseline per-locale lists into a Catalog structure.

Reads DashWallet/<lang>.lproj/Localizable.strings and .stringsdict of every locale
folder with `git show <rev>:<path>` (never the working tree) and returns the Catalog
dictionary: `build_catalog(repo, rev)`. Raises GenerateError naming file and key on
any failure.
"""
import plistlib
import re
import subprocess

import placeholders

LISTS_DIR = "DashWallet"
FORMAT_KEY = "NSStringLocalizedFormatKey"
SPEC_TYPE_KEY = "NSStringFormatSpecTypeKey"
VALUE_TYPE_KEY = "NSStringFormatValueTypeKey"
PLURAL_RULE = "NSStringPluralRuleType"

CONTROL = re.compile("[\x01-\x08\x0b\x0c\x0e-\x1f]")  # the control characters an XML list refuses besides NUL
NONCHARACTER = re.compile("[\ufffe\uffff]")  # XML cannot hold them either
# Embeddings, overrides and isolates reorder what follows them, the digits of an amount included. The marks LRM, RLM
# and ALM change no order of their own and stay valid.
DIRECTION_CONTROL = re.compile("[\u202a-\u202e\u2066-\u2069]")

WHOLE_VARIABLE = re.compile(r"%(?:[0-9]+\$)?#@(\w+)@")
NUMERIC_SPEC = re.compile(r"%(?:[0-9]+\$)?l{0,2}[du]")
_NUMERIC_TOKEN = re.compile(r"%%|" + NUMERIC_SPEC.pattern)  # `%%` first: `%%d` holds no code


def shown(text):
    """`text` as a message can print it: a NUL as \\0, another control character, a carriage return, U+FFFE, U+FFFF,
    a direction control or half of a surrogate pair as its \\u escape."""
    return "".join("\\0" if ch == "\0" else "\\u%04x" % ord(ch) if "\ud800" <= ch <= "\udfff" or ch == "\r" or
                   CONTROL.match(ch) or NONCHARACTER.match(ch) or DIRECTION_CONTROL.match(ch) else ch for ch in text)


def numeric_spec(text):
    """The first NUMERIC_SPEC code of `text` outside an escaped percent, else None."""
    return next((m for m in _NUMERIC_TOKEN.finditer(text) if m.group(0) != "%%"), None)


def numbered_variable(fmt, name):
    """The number `fmt` gives the plural variable `name` (`%2$#@name@`), else None."""
    return next((int(m.group(1)) for m, _ in placeholders.positions(fmt) if m.group(2) == name and m.group(1)), None)


class GenerateError(Exception):
    pass


# --- .strings parser ---------------------------------------------------------

SIMPLE_ESCAPES = {"n": "\n", "t": "\t", "r": "\r", "a": "\a", "b": "\b", "f": "\f", "v": "\v",
                  '"': '"', "\\": "\\", "'": "'"}
HEX = "0123456789abcdefABCDEF"


def parse_strings(text, where):
    """Return [(key, value)] of a .strings list; GenerateError names `where` and the line."""
    pos, length = 0, len(text)

    def fail(message):
        raise GenerateError("%s:%d: %s" % (where, text.count("\n", 0, pos) + 1, message))

    def skip_space():
        nonlocal pos
        while pos < length:
            if text[pos].isspace():
                pos += 1
            elif text.startswith("/*", pos):
                end = text.find("*/", pos + 2)
                if end < 0:
                    fail("unterminated comment")
                pos = end + 2
            elif text.startswith("//", pos):
                end = text.find("\n", pos)
                pos = length if end < 0 else end + 1
            else:
                break

    def hex_escape(esc):
        """The code of the \\u / \\U escape whose letter is at pos; pos moves past its four digits."""
        nonlocal pos
        digits = text[pos + 1:pos + 5]
        if len(digits) != 4 or any(c not in HEX for c in digits):
            fail("bad \\%s escape" % esc)
        pos += 5
        return int(digits, 16)

    def read_string():
        nonlocal pos
        if pos >= length or text[pos] != '"':
            fail("expected a quoted string")
        pos += 1
        out = []
        while True:
            if pos >= length:
                fail("unterminated string")
            ch = text[pos]
            if ch == '"':
                pos += 1
                return "".join(out)
            if "\ud800" <= ch <= "\udfff":  # a list read as text holds none; a Catalog value can
                fail("a character is half of a surrogate pair")
            if ch != "\\":
                out.append(ch)
                pos += 1
                continue
            pos += 1
            if pos >= length:
                fail("unterminated string")
            esc = text[pos]
            if esc in "uU":
                code = hex_escape(esc)
                if 0xD800 <= code <= 0xDBFF and text[pos:pos + 2] in ("\\u", "\\U"):  # a pair: two escapes
                    pos += 1
                    low = hex_escape(text[pos])
                    if not 0xDC00 <= low <= 0xDFFF:
                        fail("a \\%s escape is half of a surrogate pair" % esc)
                    code = 0x10000 + (code - 0xD800) * 0x400 + (low - 0xDC00)
                if 0xD800 <= code <= 0xDFFF:
                    fail("a \\%s escape is half of a surrogate pair" % esc)
                out.append(chr(code))
            elif esc in SIMPLE_ESCAPES:
                out.append(SIMPLE_ESCAPES[esc])
                pos += 1
            elif esc in "01234567":
                end = pos
                while end < length and end < pos + 3 and text[end] in "01234567":
                    end += 1
                out.append(chr(int(text[pos:end], 8)))
                pos = end
            else:
                fail("unknown escape \\%s" % shown(esc))

    entries = []
    while True:
        skip_space()
        if pos >= length:
            return entries
        key = read_string()
        skip_space()
        if pos >= length or text[pos] != "=":
            fail('expected "=" after key "%s"' % shown(key))
        pos += 1
        skip_space()
        value = read_string()
        skip_space()
        if pos >= length or text[pos] != ";":
            fail('expected ";" after key "%s"' % shown(key))
        pos += 1
        entries.append((key, value))


# --- Baseline access ------------------------------------------------------------

def git(repo, *args, check=True):
    res = subprocess.run(["git", "-C", repo] + list(args), capture_output=True)
    if check and res.returncode != 0:
        raise GenerateError("git %s failed: %s" % (" ".join(args), res.stderr.decode("utf-8", "replace").strip()))
    return res


def locale_files(repo, rev):
    """{locale: set of file names} for every DashWallet/<locale>.lproj at `rev`."""
    out = git(repo, "ls-tree", "-r", "--name-only", rev, "--", LISTS_DIR + "/").stdout.decode("utf-8")
    found = {}
    for path in out.splitlines():
        parts = path.split("/")
        if len(parts) == 3 and parts[1].endswith(".lproj") and parts[2] in ("Localizable.strings", "Localizable.stringsdict"):
            found.setdefault(parts[1][:-len(".lproj")], set()).add(parts[2])
    return found


def show(repo, rev, path):
    return git(repo, "show", "%s:%s" % (rev, path)).stdout


def decode(raw, where):
    if raw.startswith(b"\xef\xbb\xbf"):
        raw = raw[3:]
    try:
        if raw.startswith((b"\xff\xfe", b"\xfe\xff")):
            return raw.decode("utf-16")
        return raw.decode("utf-8")
    except UnicodeDecodeError as exc:
        raise GenerateError("%s: not valid text: %s" % (where, exc))


# --- .stringsdict -> localization ---------------------------------------------------

def unit(value):
    return {"stringUnit": {"state": "translated", "value": value}}


def plural_localization(key, spec, where):
    def bad(why):
        raise GenerateError('%s: key "%s": %s' % (where, shown(key), why))

    if not isinstance(spec, dict) or not isinstance(spec.get(FORMAT_KEY), str):
        bad("unknown .stringsdict shape (no %s)" % FORMAT_KEY)
    fmt = spec[FORMAT_KEY]
    variables = {}
    for name, body in spec.items():
        if name == FORMAT_KEY:
            continue
        if not isinstance(body, dict) or body.get(SPEC_TYPE_KEY) != PLURAL_RULE \
                or not isinstance(body.get(VALUE_TYPE_KEY), str):
            bad('unknown .stringsdict shape (variable "%s" is not a plural rule)' % shown(name))
        forms = {c: v for c, v in body.items() if c not in (SPEC_TYPE_KEY, VALUE_TYPE_KEY)}
        if not forms or not all(isinstance(v, str) for v in forms.values()):
            bad('unknown .stringsdict shape (variable "%s" has no string forms)' % shown(name))
        variables[name] = (body[VALUE_TYPE_KEY], forms)
    if not variables:
        bad("unknown .stringsdict shape (no plural variable)")

    whole = WHOLE_VARIABLE.fullmatch(fmt)
    if whole and len(variables) == 1:
        _, forms = next(iter(variables.values()))
        if list(forms) == ["other"]:
            return unit(forms["other"])
        if all(numeric_spec(v) for v in forms.values()):
            return {"variations": {"plural": {c: unit(v) for c, v in forms.items()}}}

    substitutions = {}
    for ordinal, (name, (specifier, forms)) in enumerate(variables.items(), start=1):
        found = numbered_variable(fmt, name)
        substitutions[name] = {
            "argNum": found if found is not None else ordinal,
            "formatSpecifier": specifier,
            "variations": {"plural": {c: unit(_count_to_arg(v)) for c, v in forms.items()}}}
    return {"stringUnit": {"state": "translated", "value": fmt}, "substitutions": substitutions}


def _count_to_arg(text):
    m = numeric_spec(text)
    return text if m is None else text[:m.start()] + placeholders.ARG + text[m.end():]


# --- generation ------------------------------------------------------------------------

def build_catalog(repo, rev):
    strings = {}
    for locale, files in sorted(locale_files(repo, rev).items()):
        base = "%s/%s.lproj/" % (LISTS_DIR, locale)
        localized = {}
        if "Localizable.strings" in files:
            where = base + "Localizable.strings"
            for key, value in parse_strings(decode(show(repo, rev, where), where), where):
                if key in localized:
                    raise GenerateError('%s: duplicate key "%s"' % (where, shown(key)))
                localized[key] = unit(value)
        if "Localizable.stringsdict" in files:
            where = base + "Localizable.stringsdict"
            try:
                plist = plistlib.loads(show(repo, rev, where))
            except Exception as exc:
                raise GenerateError("%s: cannot parse: %s" % (where, exc))
            if not isinstance(plist, dict):
                raise GenerateError("%s: root is not a dictionary" % where)
            for key, spec in plist.items():
                localized[key] = plural_localization(key, spec, where)  # .stringsdict wins over .strings
        for key, localization in localized.items():
            strings.setdefault(key, {"localizations": {}})["localizations"][locale] = localization
    return {"sourceLanguage": "en", "strings": strings, "version": "1.0"}
