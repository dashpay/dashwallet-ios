"""The translation service adapter (ADR-0090): downloads drive the Transifex client `tx` against a configuration
written into a fresh throwaway folder for each run; the source upload calls the service's REST API itself, so every
attempt sends the whole file (tx 1.6.17 retries an upload with the file already read, transifex/cli#266). The
repository's .tx/config is neither read nor changed, and no credential is written: both read the Developer's own
~/.transifexrc (or TX_TOKEN), as tx does.

Only English source files are ever uploaded; nothing here sends a translation. Neither tx's output nor a service
answer is ever carried into an exception, since it may hold a service error body.
"""
import configparser
import http.client
import json
import os
import re
import shutil
import socket
import subprocess
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid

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
HOST = "https://www.transifex.com"  # the host of the repository's .tx/config
# The names tx has given the ~/.transifexrc section of the service: the older domain, then the current one (tx 1.6 writes
# this one). tx finds the token by the exact name of its configuration's host, so each run names the section it found.
HOSTS = (HOST, "https://app.transifex.com")

# What tx prints when the service refuses the credentials, the project or a resource: the status with its reason, or the
# service's own wording. Not a bare "not found", "permission" or number, which a local error prints too (a file tx
# cannot write, a resolver address), nor a proxy's authentication.
_REFUSED = re.compile(r'\b40[134] (?:unauthori[sz]ed|forbidden|not found)|"status": *"40[134]"|unauthori[sz]ed|forbidden|'
                      r"not_found|permission_denied|(?<!proxy )authenticat|api token")
_NO_TOKEN = "api token not found"  # tx found no section for its host and asks for a token
_NO_RESOURCE = re.compile(r"resource \S+ does not exist")  # a 404 of a resource: tx pull exits 0 with it

# Seconds one tx call may take; a call that takes longer is stopped and counts as failed.
TX_TIMEOUT = 900

# The source upload (REST API, resource_strings_async_uploads): tx's default API host when ~/.transifexrc has no
# section of HOSTS, the seconds one resource's upload and its status checks may take, and how often a submission the service
# answers busy or unavailable is sent again, whole.
REST_HOST = "https://rest.api.transifex.com"
UPLOAD_TIMEOUT = 900
UPLOAD_ATTEMPTS = 5
_RETRIED = (429, 502, 503, 504)
_REFUSED_STATUS = (401, 403, 404)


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
    """tx has no token for any of HOSTS; the service was not asked."""


class BadCredentials(ServiceError):
    """The upload's token or REST host cannot be used: a token that is not one printable ASCII word, or a host
    other than https (http only on the loopback). Carries neither value."""

    def __init__(self):
        ServiceError.__init__(self, "the upload's credentials cannot be used")


class HostOverride(ServiceError):
    """TX_HOSTNAME is set: tx would read it and the uploader would not, so the two could reach different services."""

    def __init__(self):
        ServiceError.__init__(self, "TX_HOSTNAME is set")


def check_host():
    """HostOverride when the environment names a host for tx that the uploader does not read."""
    if os.environ.get("TX_HOSTNAME"):
        raise HostOverride()


class Incomplete(ServiceError):
    def __init__(self, missing):
        ServiceError.__init__(self, "did not arrive: " + ", ".join(missing))
        self.missing = missing


class TimedOut(ServiceError):
    def __init__(self):
        ServiceError.__init__(self, "tx timed out")


class PushPartial(ServiceError):
    """`refused`: the resource whose submission the service refused access to, else None; `rejected`: the resource
    whose file the service did not take (a refused submission other than access, or a check that failed), else None;
    `busy`: the resource whose file the service did not take because another upload of it is still being processed.
    `uncertain`: the resource whose upload may or may not have reached the service (in neither list), with `cause`:
    "the upload failed", "the upload timed out", "the upload's status could not be read", "an earlier attempt of the
    upload may have reached the service" or "interrupted".
    `missing`: the resources never submitted, and a refused or rejected one."""

    def __init__(self, reached, missing, refused=None, uncertain=None, cause=None, rejected=None, busy=None):
        ServiceError.__init__(self, "reached: %s; did not reach: %s" % (", ".join(reached), ", ".join(missing)))
        self.reached, self.missing, self.refused, self.uncertain = reached, missing, refused, uncertain
        self.cause, self.rejected, self.busy = cause, rejected, busy


class CredentialsChanged(ServiceError):
    """~/.transifexrc no longer names the section, token and REST host the run started with."""

    def __init__(self):
        ServiceError.__init__(self, "~/.transifexrc changed during the run")


class NotSent(ServiceError):
    """An error before the first submission: nothing reached the service."""

    def __init__(self, error):
        ServiceError.__init__(self, "%s: %s" % (type(error).__name__, error))


class _Rejected(Exception):
    """The service did not take the file: nothing of it applies."""


class _Busy(Exception):
    """409: the service did not take the file, as it still processes another upload of the resource, whose job may yet
    apply."""


class _Uncertain(Exception):
    def __init__(self, cause):
        Exception.__init__(self, cause)
        self.cause = cause


class NonEnglishUpload(ServiceError):
    def __init__(self, locale):
        ServiceError.__init__(self, "the upload set carries locale %s" % locale)
        self.locale = locale


def _config(host):
    text = "[main]\nhost = %s\n" % host
    for resource in RESOURCES:
        name, kind = FILES[resource]
        text += ("\n[o:dash:p:%s:r:%s]\nfile_filter  = <lang>.lproj/%s\nsource_file  = %s.lproj/%s\n"
                 "source_lang  = %s\ntype         = %s\nminimum_perc = 0\n"
                 % (PROJECT, resource, name, SOURCE_LANG, name, SOURCE_LANG, kind))
    return text


class Workspace:
    """A fresh folder outside the repository: download/ and upload/, each with its .tx/config naming the host of
    ws.rc, the transifexrc() the run started with. Deleted on exit, also on an error, and when writing a config fails."""

    def __enter__(self):
        self.rc = transifexrc()
        self.root = tempfile.mkdtemp(prefix="translation-sync-")
        self.download_dir = os.path.join(self.root, "download")
        self.upload_dir = os.path.join(self.root, "upload")
        try:
            for folder in (self.download_dir, self.upload_dir):
                os.makedirs(os.path.join(folder, ".tx"))
                with open(os.path.join(folder, ".tx", "config"), "w", encoding="utf-8") as f:
                    f.write(_config(self.rc[0]))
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
        if _REFUSED.search(output):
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
    check_unchanged(ws.rc)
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
    check_unchanged(ws.rc)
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


def download_backup(folder, rc):
    """Write the configuration naming the host of `rc` (the transifexrc() the run started with) into the new folder
    `folder` and download into it the English source and both lists of every locale, in the modes that leave an
    untranslated text or form empty (TRANSLATION_SYNC.md §2 step 2). False when a tx call failed; what arrived is for
    the caller to check. CredentialsChanged when ~/.transifexrc no longer reads as `rc`."""
    os.makedirs(os.path.join(folder, ".tx"))
    with open(os.path.join(folder, ".tx", "config"), "w", encoding="utf-8") as f:
        f.write(_config(rc[0]))
    ok = _download(folder, "pull", "--source", "--force", *_resource_ids())
    for resource, resource_id in zip(RESOURCES, _resource_ids()):
        ok = _download(folder, "pull", "--all", "--mode", PULL_MODES[resource], "--force", resource_id) and ok
    check_unchanged(rc)
    return ok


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


def _unquoted(value):
    """A ~/.transifexrc value as tx 1.6.17's INI reader (go-ini 1.62, default options) gives it: a value opened by
    \"\"\" or ` is what lies up to the last one; any other value ends before its first # or ; (an inline comment), and
    then one pair of surrounding ' or " quotes that appear nowhere else in it is dropped."""
    value = value.strip()
    for quote in ('"""', "`"):
        end = value.rfind(quote, len(quote))
        if value.startswith(quote) and end != -1:
            return value[len(quote):end]
    value = re.split("[#;]", value, maxsplit=1)[0].strip()
    for quote in "'\"":
        if len(value) >= 2 and value[0] == value[-1] == quote and quote not in value[1:-1]:
            return value[1:-1]
    return value


def transifexrc():
    """(host, section): the first of HOSTS whose ~/.transifexrc section holds a token, with that section; else the
    first of HOSTS that has a section, with it; else HOST and None. Each run reads it once and its tx configuration
    names this host, so tx reads the same section, and the same REST host, as the REST requests."""
    parser = configparser.RawConfigParser(strict=False)  # as go-ini: a repeated section merges, a repeated key's last wins
    parser.optionxform = str  # go-ini's keys are case-sensitive: tx reads no token from `Token`
    try:
        parser.read(os.path.join(os.path.expanduser("~"), ".transifexrc"), encoding="utf-8")
        sections = [(h, {k: _unquoted(v) for k, v in parser.items(h)}) for h in HOSTS if parser.has_section(h)]
    except (configparser.Error, UnicodeDecodeError):
        sections = []
    for host, section in sections:
        if (section.get("token") or "").strip():
            return host, section
    return sections[0] if sections else (HOST, None)


def check_unchanged(rc):
    """CredentialsChanged when ~/.transifexrc no longer reads as `rc`: tx reads the file on every call, so a section
    replaced during the run would send a later call to another service than the earlier ones."""
    if transifexrc() != rc:
        raise CredentialsChanged()


def credentials(rc=None):
    """(REST API host, token) as tx 1.6.17 finds them for the section of `rc` (transifexrc() when None): TX_TOKEN,
    else the section's token; the section's rest_hostname, REST_HOST only when there is no section (tx stops on a
    section without one). NoToken when there is no token, BadCredentials when the token is not one printable ASCII
    word or the host is missing or not https (http only on the loopback, as the tests serve)."""
    section = (rc or transifexrc())[1]
    token = (os.environ.get("TX_TOKEN") or (section or {}).get("token") or "").strip()
    if not token:
        raise NoToken()
    rest = (REST_HOST if section is None else section.get("rest_hostname") or "").strip().rstrip("/")
    try:
        url = urllib.parse.urlsplit(rest)
        loopback = url.scheme == "http" and url.hostname in ("127.0.0.1", "localhost", "::1")
        url.port  # a malformed port raises ValueError
        usable = (url.scheme == "https" or loopback) and bool(url.hostname) and not (url.username or url.password) \
            and url.path in ("", "/") and not url.query and not url.fragment
    except ValueError:
        usable = False
    if not usable or not re.fullmatch(r"[\x21-\x7e]+", token):
        raise BadCredentials()
    return rest, token


def _multipart(fields, content):
    boundary = "translation-sync-" + uuid.uuid4().hex
    body = b"".join(b'--%s\r\nContent-Disposition: form-data; name="%s"\r\n\r\n%s\r\n'
                    % (boundary.encode(), name.encode(), value.encode()) for name, value in fields)
    body += (b'--%s\r\nContent-Disposition: form-data; name="content"; filename="content.txt"\r\n'
             b"Content-Type: application/octet-stream\r\n\r\n" % boundary.encode()) + content + b"\r\n"
    body += b"--%s--\r\n" % boundary.encode()
    return body, "multipart/form-data; boundary=" + boundary


class _NoRedirect(urllib.request.HTTPRedirectHandler):
    """A redirect is answered as its own status: following it would send the token to another place."""

    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


_OPENER = urllib.request.build_opener(_NoRedirect)
# The loopback host speaks plain http (the tests' fake service): never through a proxy, which would see the token.
_DIRECT = urllib.request.build_opener(_NoRedirect, urllib.request.ProxyHandler({}))


def _request(method, url, token, deadline, body=None, content_type=None):
    """(status, body, Retry-After seconds or None) of one call; a redirect is its status, never followed. A call past
    `deadline` raises socket.timeout; one the connection breaks, or whose answer cannot be read, raises OSError."""
    left = deadline - time.monotonic()
    if left <= 0:
        raise socket.timeout("timed out")
    headers = {"Authorization": "Bearer " + token, "Accept": "application/vnd.api+json"}
    if content_type:
        headers["Content-Type"] = content_type
    try:
        opener = _DIRECT if urllib.parse.urlsplit(url).scheme == "http" else _OPENER
        with opener.open(urllib.request.Request(url, data=body, headers=headers, method=method), timeout=left) as res:
            return res.status, res.read(), None
    except http.client.HTTPException:  # a malformed answer: the request may have been taken
        raise OSError("the answer could not be read")
    except urllib.error.HTTPError as e:
        try:
            wait = int(e.headers.get("Retry-After", ""))
        except (TypeError, ValueError):
            wait = None
        return e.code, b"", wait


def _wait(seconds, deadline, cause):
    if time.monotonic() + seconds > deadline:
        raise _Uncertain(cause)
    time.sleep(seconds)


def service_locales(rc=None):
    """The codes of the languages the service project holds, its source left out, as a download names their .lproj
    folders (the configuration maps no language): the inventory a backup is checked against, which no download that
    writes nothing can shrink. ServiceError when they cannot be read, NoToken/BadCredentials as credentials(rc)."""
    rest, token = credentials(rc)
    url = rest + "/projects/" + urllib.parse.quote("o:dash:p:" + PROJECT, safe="") + "/languages"
    try:
        status, answer, _ = _request("GET", url, token, time.monotonic() + 60)
        if status != 200:
            raise ValueError(status)
        data = json.loads(answer.decode("utf-8"))
        if (data.get("links") or {}).get("next"):  # a later page would hold languages this read leaves out
            raise ValueError("paged")
        codes = {item["attributes"]["code"] for item in data["data"]}
    except (OSError, ValueError, KeyError, TypeError, AttributeError, UnicodeDecodeError):
        raise ServiceError("the service's languages could not be read")
    if not codes or not all(isinstance(c, str) and re.fullmatch(r"[A-Za-z0-9_@-]+", c) for c in codes):
        raise ServiceError("the service's languages could not be read")
    return sorted(codes - {SOURCE_LANG})


def _upload_one(rest, token, resource, content, deadline):
    """Upload `content` as `resource`'s English source and wait until the service applied it. Before the service
    accepted a submission: AccessRefused for a refusal of access, _Rejected for any other answer that takes nothing.
    Once a submission may have been accepted, an earlier attempt's included (502/503/504): _Uncertain, whatever a
    later attempt or the status check answers, `succeeded` included. Every attempt sends `content` whole."""
    body, content_type = _multipart((("resource", "o:dash:p:%s:r:%s" % (PROJECT, resource)),
                                     ("keep_translations", "true"), ("replace_edited_strings", "false")), content)
    earlier = None  # set once an attempt answered 502/503/504: the service may have taken that one
    for attempt in range(UPLOAD_ATTEMPTS):
        try:
            status, answer, wait = _request("POST", rest + "/resource_strings_async_uploads", token, deadline,
                                            body, content_type)
        except socket.timeout:
            raise _Uncertain("the upload timed out")
        except OSError:  # the connection broke: the service may have taken the file
            raise _Uncertain("the upload failed")
        if 200 <= status < 300:
            break
        if status in (502, 503, 504):
            earlier = "an earlier attempt of the upload may have reached the service"
        if status in _RETRIED and attempt + 1 < UPLOAD_ATTEMPTS:
            # 429: not taken; 502/503/504: maybe taken, and sending the same file again changes nothing
            _wait(min(max(wait, 0) if wait is not None else 10, 60), deadline, "the upload timed out")
            continue
        if 400 <= status < 500:  # this attempt was not taken; an earlier one may have been
            if earlier:
                raise _Uncertain(earlier)
            if status in _REFUSED_STATUS:
                raise AccessRefused()
            if status == 409:
                raise _Busy()
            raise _Rejected()
        raise _Uncertain("the upload failed")
    try:
        upload = json.loads(answer.decode("utf-8"))["data"]["id"]
    except (ValueError, KeyError, TypeError, UnicodeDecodeError):
        raise _Uncertain("the upload's status could not be read")
    url = rest + "/resource_strings_async_uploads/" + urllib.parse.quote(str(upload), safe="")
    delay = 0
    while True:
        _wait(delay, deadline, "the upload timed out")
        delay = min(max(delay * 2, 1), 8)
        try:
            status, answer, _ = _request("GET", url, token, deadline)
        except socket.timeout:
            raise _Uncertain("the upload timed out")
        except OSError:
            raise _Uncertain("the upload's status could not be read")
        if status in _RETRIED:
            continue
        if status != 200:  # a refusal now comes after the service accepted the file
            raise _Uncertain("the upload's status could not be read")
        try:
            state = json.loads(answer.decode("utf-8"))["data"]["attributes"]["status"]
        except (ValueError, KeyError, TypeError, UnicodeDecodeError):
            raise _Uncertain("the upload's status could not be read")
        if earlier:  # whatever this job ends as, the job of an earlier attempt may still apply
            if state in ("succeeded", "failed"):
                raise _Uncertain(earlier)
        elif state == "succeeded":
            return
        elif state == "failed":
            raise _Rejected()


def upload_source(ws):
    """Upload the English source of each resource through the REST API, keeping translations, the whole file on every
    attempt. Refuses before any upload when the upload folder holds anything but the two en.lproj files
    (NonEnglishUpload) or there is no token (NoToken). The first resource refused access: AccessRefused. Else
    PushPartial: a resource whose submission was refused (`refused`), not taken (`rejected`) or not taken while another
    upload of it is still processed (`busy`) is `missing`; one
    that may have reached the service, a Ctrl-C or any other error at any point of its turn included, is `uncertain`.
    CredentialsChanged before any upload when ~/.transifexrc changed since the workspace was made. Any other error
    before the first submission: NotSent."""
    _check_english_only(ws.upload_dir)
    check_unchanged(ws.rc)  # the upload goes to the service the source was read from
    rest, token = credentials(ws.rc)
    reached, turn = [], None  # turn: the resource from its first submission until it is listed as reached
    try:
        for resource in RESOURCES:
            others = [r for r in RESOURCES if r not in reached and r != resource]
            try:
                content = _read(os.path.join(ws.upload_dir, SOURCE_LANG + ".lproj", FILES[resource][0]))
                turn = resource
                _upload_one(rest, token, resource, content, time.monotonic() + UPLOAD_TIMEOUT)
            except AccessRefused:
                if not reached:
                    raise
                raise PushPartial(reached, [resource] + others, refused=resource)
            except _Rejected:
                raise PushPartial(reached, [resource] + others, rejected=resource)
            except _Busy:
                raise PushPartial(reached, [resource] + others, busy=resource)
            except _Uncertain as e:
                raise PushPartial(reached, others, uncertain=resource, cause=e.cause)
            reached.append(resource)
            turn = None
    except (PushPartial, AccessRefused):
        raise
    except KeyboardInterrupt:  # at any point of the loop, between two uploads and after the last one included
        uncertain = turn if turn not in reached else None
        raise PushPartial(list(reached), [r for r in RESOURCES if r not in reached and r != uncertain],
                          uncertain=uncertain, cause="interrupted")
    except Exception as e:  # any other error: in a resource's turn its submission may have been taken
        cause = "the upload stopped on an unexpected error (%s)" % type(e).__name__
        if turn is not None and turn not in reached:
            raise PushPartial(list(reached), [r for r in RESOURCES if r not in reached and r != turn],
                              uncertain=turn, cause=cause)
        if reached:  # between two uploads: what reached the service is known
            raise PushPartial(list(reached), [r for r in RESOURCES if r not in reached], cause=cause)
        raise NotSent(e)
