"""The translation service adapter: drives the Transifex client `tx` against a configuration written
into a fresh throwaway folder for each run (ADR-0079). The repository's
.tx/config is neither read nor changed, and no credential is written: `tx` reads the Developer's own
~/.transifexrc.

Only English source files are ever pushed; nothing here passes --translation. tx's own output is
never carried into an exception, since it may hold a service error body.
"""
import os
import re
import shutil
import subprocess
import tempfile

PROJECT = "dash-mobile-wallets"
STRINGS_RESOURCE = "app-localizable-strings"
DICT_RESOURCE = "app-localizable-strings-dict"
RESOURCES = (STRINGS_RESOURCE, DICT_RESOURCE)
# The export mode that brings an untranslated text or plural form empty: a .stringsdict export in
# `onlytranslated` mode brings the English text in its place.
PULL_MODES = {STRINGS_RESOURCE: "onlytranslated", DICT_RESOURCE: "translator"}
FILES = {STRINGS_RESOURCE: ("Localizable.strings", "STRINGS"),
         DICT_RESOURCE: ("Localizable.stringsdict", "STRINGSDICT")}
SOURCE_LANG = "en"
HOST = "https://www.transifex.com"  # the host of the repository's .tx/config: tx finds the token by this exact name

# What tx prints when the service refuses the credentials, the project or a resource.
_REFUSED = ("401", "403", "404", "unauthorized", "forbidden", "permission", "not found", "authenticat",
            "api token")
_NO_TOKEN = "api token not found"  # tx has no credential for HOST and asks for one
_NO_RESOURCE = re.compile(r"resource \S+ does not exist")  # a 404 of a resource: tx pull exits 0 with it

# The first tx that knows --keep-translations and the keep_translations key of its configuration: an older
# one ignores the key, and the service then drops every translation of a key whose English changes.
MIN_TX_VERSION = (1, 6, 8)
_TX_VERSION = re.compile(r"version=(\d+)\.(\d+)\.(\d+)")

# Seconds one tx call may take; a call that takes longer is stopped. A download stopped so counts as
# failed; an upload stopped so may or may not have reached the service.
TX_TIMEOUT = 900


class ServiceError(Exception):
    pass


class ToolMissing(ServiceError):
    def __init__(self, tool):
        ServiceError.__init__(self, "%s not found on PATH" % tool)
        self.tool = tool


class AccessRefused(ServiceError):
    def __init__(self):
        ServiceError.__init__(self, "the service refused access")


class NoToken(AccessRefused):
    """tx has no token for HOST; the service was not asked."""


class Incomplete(ServiceError):
    def __init__(self, missing):
        ServiceError.__init__(self, "did not arrive: " + ", ".join(missing))
        self.missing = missing


class TimedOut(ServiceError):
    def __init__(self):
        ServiceError.__init__(self, "tx timed out")


class PushPartial(ServiceError):
    """`refused`: the resource whose upload the service refused access to, else None. `uncertain`: the
    resource whose upload failed without a refusal, timed out or was interrupted (`cause`: "tx failed",
    "tx timed out" or "interrupted"), which may or may not have reached the service (in neither list).
    `missing`: the resources never handed to tx, and a refused one."""

    def __init__(self, reached, missing, refused=None, uncertain=None, cause=None):
        ServiceError.__init__(self, "reached: %s; did not reach: %s" % (", ".join(reached), ", ".join(missing)))
        self.reached, self.missing, self.refused, self.uncertain = reached, missing, refused, uncertain
        self.cause = cause


class OldTx(ServiceError):
    """tx is older than MIN_TX_VERSION, or its version cannot be read (`version` None)."""

    def __init__(self, version):
        ServiceError.__init__(self, "tx %s is older than %s" % (version, ".".join(map(str, MIN_TX_VERSION))))
        self.version = version


class NonEnglishUpload(ServiceError):
    def __init__(self, locale):
        ServiceError.__init__(self, "the upload set carries locale %s" % locale)
        self.locale = locale


def _config():
    text = "[main]\nhost = %s\n" % HOST
    for resource in RESOURCES:
        name, kind = FILES[resource]
        text += ("\n[o:dash:p:%s:r:%s]\nfile_filter  = <lang>.lproj/%s\nsource_file  = %s.lproj/%s\n"
                 "source_lang  = %s\ntype         = %s\nminimum_perc = 0\n"
                 # else tx asks the service to drop every translation of a key whose English changes
                 "keep_translations = true\n"
                 % (PROJECT, resource, name, SOURCE_LANG, name, SOURCE_LANG, kind))
    return text


class Workspace:
    """A fresh folder outside the repository: download/ and upload/, each with its .tx/config.
    Deleted on exit, also on an error, and when writing a config fails."""

    def __enter__(self):
        self.root = tempfile.mkdtemp(prefix="translation-sync-")
        self.download_dir = os.path.join(self.root, "download")
        self.upload_dir = os.path.join(self.root, "upload")
        try:
            for folder in (self.download_dir, self.upload_dir):
                os.makedirs(os.path.join(folder, ".tx"))
                with open(os.path.join(folder, ".tx", "config"), "w", encoding="utf-8") as f:
                    f.write(_config())
        except BaseException:
            shutil.rmtree(self.root, ignore_errors=True)
            raise
        return self

    def __exit__(self, *exc):
        shutil.rmtree(self.root, ignore_errors=True)
        return False


def _launch(args, cwd=None):
    """Every tx call: the absolute path of the tx found on PATH, so a relative PATH entry still names it
    from cwd."""
    found = shutil.which("tx")
    if found is None:
        raise ToolMissing("tx")
    try:
        # stdin closed: tx without a credential asks for one and must not wait for, or save, an answer.
        return subprocess.run([os.path.abspath(found)] + list(args), cwd=cwd, stdin=subprocess.DEVNULL,
                              capture_output=True, text=True, encoding="utf-8", errors="replace", timeout=TX_TIMEOUT)
    except subprocess.TimeoutExpired:
        raise TimedOut()


def _tx(cwd, command, *args):
    # --silent: tx writing to a pipe cuts every line about a resource to 78 characters and "..", the
    # missing-resource line among them; with --silent it leaves out its progress lines and prints the rest whole.
    res = _launch([command, "--silent"] + list(args), cwd)
    output = (res.stdout + res.stderr).lower()
    if _NO_RESOURCE.search(output):
        raise AccessRefused()
    if res.returncode != 0:
        if _NO_TOKEN in output:
            raise NoToken()
        if any(marker in output for marker in _REFUSED):
            raise AccessRefused()
    return res.returncode == 0


def _download(cwd, *args):
    """A tx download; one stopped by the time limit counts as failed."""
    try:
        return _tx(cwd, *args)
    except TimedOut:
        return False


def _resource_ids():
    return ["%s.%s" % (PROJECT, r) for r in RESOURCES]


def _read(path):
    with open(path, "rb") as f:
        return f.read()


def download_translations(ws):
    """{resource: {lang: bytes}} of every locale of both resources, an untranslated text or form empty or
    missing. A failed tx call, or a locale that one resource lacks, raises Incomplete."""
    ok = all([_download(ws.download_dir, "pull", "--all", "--mode", PULL_MODES[r], "--force", i)
              for r, i in zip(RESOURCES, _resource_ids())])
    got = {r: {} for r in RESOURCES}
    for entry in sorted(os.listdir(ws.download_dir)):
        lang = entry[:-len(".lproj")] if entry.endswith(".lproj") else None
        if lang is None or lang == SOURCE_LANG:
            continue
        for resource in RESOURCES:
            path = os.path.join(ws.download_dir, entry, FILES[resource][0])
            if os.path.exists(path):
                got[resource][lang] = _read(path)
    langs = set(got[STRINGS_RESOURCE]) | set(got[DICT_RESOURCE])
    missing = ["%s/%s" % (r, l) for r in RESOURCES for l in sorted(langs) if l not in got[r]]
    if not langs:
        missing = ["%s/*" % r for r in RESOURCES]
    if not ok and not missing:
        missing = ["%s/*" % r for r in RESOURCES]
    if missing:
        raise Incomplete(missing)
    return got


def download_source(ws):
    """{resource: bytes} of the service's English source; a missing one raises Incomplete. Removes the files
    an earlier download left first, so it reads only what this call wrote."""
    for resource in RESOURCES:
        path = os.path.join(ws.download_dir, SOURCE_LANG + ".lproj", FILES[resource][0])
        if os.path.exists(path):
            os.remove(path)
    ok = _download(ws.download_dir, "pull", "--source", "--force", *_resource_ids())
    got, missing = {}, []
    for resource in RESOURCES:
        path = os.path.join(ws.download_dir, SOURCE_LANG + ".lproj", FILES[resource][0])
        if ok and os.path.exists(path):
            got[resource] = _read(path)
        else:
            missing.append("%s/%s" % (resource, SOURCE_LANG))
    if missing:
        raise Incomplete(missing)
    return got


def write_upload(ws, strings_text, stringsdict_bytes):
    folder = os.path.join(ws.upload_dir, SOURCE_LANG + ".lproj")
    os.makedirs(folder, exist_ok=True)
    with open(os.path.join(folder, FILES[STRINGS_RESOURCE][0]), "w", encoding="utf-8", newline="\n") as f:
        f.write(strings_text)
    with open(os.path.join(folder, FILES[DICT_RESOURCE][0]), "wb") as f:
        f.write(stringsdict_bytes)


def _check_english_only(upload_dir):
    allowed = {os.path.join(SOURCE_LANG + ".lproj", FILES[r][0]) for r in RESOURCES}
    for folder, dirs, files in os.walk(upload_dir):
        rel = os.path.relpath(folder, upload_dir)
        if rel == ".tx" or rel.startswith(".tx" + os.sep):
            continue
        for name in files:
            path = os.path.normpath(os.path.join(rel, name))
            if path not in allowed:
                top = path.split(os.sep)[0]
                raise NonEnglishUpload(top[:-len(".lproj")] if top.endswith(".lproj") else top)


def check_tx_version():
    """Raise OldTx unless `tx --version` prints a version of at least MIN_TX_VERSION."""
    try:
        res = _launch(["--version"])
    except TimedOut:
        raise OldTx(None)
    found = _TX_VERSION.search(res.stdout + res.stderr) if res.returncode == 0 else None
    if found is None:
        raise OldTx(None)
    if tuple(int(n) for n in found.groups()) < MIN_TX_VERSION:
        raise OldTx(".".join(found.groups()))


def upload_source(ws):
    """Push the English source of each resource with --keep-translations. Refuses before any tx push when
    the upload folder holds anything but the two en.lproj files (NonEnglishUpload) or tx is older than
    MIN_TX_VERSION (OldTx). One resource reached and the service refused access to the other, or tx could
    not be started for it: PushPartial naming it in `missing`, and in `refused` for a refusal. An upload that failed without a refusal, was stopped
    by the time limit or by Ctrl-C, the first included: PushPartial naming it in `uncertain`, since tx
    reports a failure also after the service took the file."""
    _check_english_only(ws.upload_dir)
    check_tx_version()
    reached = []
    for resource, resource_id in zip(RESOURCES, _resource_ids()):
        others = [r for r in RESOURCES if r not in reached and r != resource]
        try:
            ok = _tx(ws.upload_dir, "push", "--source", "--keep-translations", resource_id)
        except (TimedOut, KeyboardInterrupt) as e:
            raise PushPartial(reached, others, uncertain=resource,
                              cause="interrupted" if isinstance(e, KeyboardInterrupt) else "tx timed out")
        except Exception as e:  # a refusal, or tx that cannot be started
            if not reached:
                raise
            raise PushPartial(reached, [resource] + others, resource if isinstance(e, AccessRefused) else None)
        if not ok:
            raise PushPartial(reached, others, uncertain=resource, cause="tx failed")
        reached.append(resource)
