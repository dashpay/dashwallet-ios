#!/usr/bin/env python3
"""The translation sync of the main app's texts (contract: scripts/localization/TRANSLATION_SYNC.md).

    python3 scripts/localization/translation_sync.py pull
    python3 scripts/localization/translation_sync.py push

`pull` takes the Service translations into the Catalog by the merge rule and publishes those of the
Catalog, the pull record and the plural fixture whose bytes change, all or none. `push` sends the Catalog's English source texts, never a
translation. Run `pull` before a release and, once its pull request is merged and a second pull changes nothing, `push`
(TRANSLATION_SYNC.md §2).
"""
import json
import os
import plistlib
import shutil
import signal
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)

import apple_lists  # noqa: E402
import baseline_lists  # noqa: E402
import baseline_plural_forms  # noqa: E402
import catalog_io  # noqa: E402
import pull_merge  # noqa: E402
import pull_record  # noqa: E402
import report_output  # noqa: E402
import service_tx  # noqa: E402

CATALOG = "DashWallet/Localizable.xcstrings"
KEY_MAP = "scripts/localization/zero_loss_key_map.json"
USAGE = "usage: python3 scripts/localization/translation_sync.py {pull,push}"


class Stop(Exception):
    """Exit 2 with this one-line message, then any `details` lines."""

    def __init__(self, message, details=()):
        Exception.__init__(self, message)
        self.details = list(details)


# --- preconditions --------------------------------------------------------------------------

def checkout_root():
    res = subprocess.run(["git", "rev-parse", "--show-toplevel"], capture_output=True, text=True)
    root = os.path.realpath(res.stdout.strip()) if res.returncode == 0 else None
    if root is None or read_published(os.path.join(root, CATALOG)) is None:  # names a moved-aside file beside it
        raise Stop("not inside a dashwallet-ios checkout")
    return root


def check_tools():
    if shutil.which("tx") is None:
        raise Stop("tx not found on PATH")
    if shutil.which("xcrun") is None or subprocess.run(["xcrun", "--find", "xcstringstool"],
                                                       capture_output=True).returncode != 0:
        raise Stop("xcrun xcstringstool not found on PATH")
    if shutil.which("swift") is None:
        raise Stop("swift not found on PATH")
    try:  # before any service call: tx would read the override and the upload would not (ADR-0090)
        service_tx.check_host()
    except service_tx.HostOverride:
        raise Stop("TX_HOSTNAME is set; this routine reaches the service named in ~/.transifexrc only: unset it; "
                   "nothing changed")


def read_published(path):
    try:
        return catalog_io.read_published(path)
    except catalog_io.CatalogIOError as e:
        raise Stop(str(e))


def check_at_head(root, held, command, outcome):
    """Stop when a file of {path: bytes} `held` is not the one at HEAD (compared byte for byte; absent in both is equal)."""
    differ = [rel for rel, data in ((os.path.relpath(path, root), held[path]) for path in held)
              if pull_record.at_head(root, rel) != data]
    if differ:
        raise Stop("not as at HEAD: %s (see git status and git diff HEAD); set your own edits aside or merge them into "
                   "develop first, discard only what an earlier pull wrote, then run %s again; %s"
                   % (", ".join(differ), command, outcome))


def shipped_locales(root):
    """The locales of XCSTRINGS_LANGUAGES_TO_COMPILE in the project file at HEAD, so an edit of another setting
    in the working tree does not stop the pull."""
    project = pull_record.at_head(root, baseline_plural_forms.PROJECT)
    if project is None:
        raise Stop("%s is missing at HEAD" % baseline_plural_forms.PROJECT)
    return baseline_plural_forms.project_locales(project)


def check_shipped_locales(root, locales):
    """Stop when the shipped locales at HEAD are no longer `locales`, the list the fixture was built with."""
    if shipped_locales(root) != locales:
        raise Stop("the shipped locales in %s changed at HEAD during the run; nothing was written, run pull again"
                   % baseline_plural_forms.PROJECT)


def service_call(what, *args):
    """Run an adapter call, turning its refusals into the contract's messages."""
    try:
        return what(*args)
    except service_tx.ToolMissing as e:
        raise Stop("%s not found on PATH" % e.tool)
    except service_tx.NoToken:
        raise Stop("tx has no token for %s in ~/.transifexrc; nothing changed" % " or ".join(service_tx.HOSTS))
    except service_tx.CredentialsChanged:
        raise Stop("~/.transifexrc changed during the run; run again")
    except service_tx.BadCredentials:
        raise Stop("the token or rest_hostname for %s in ~/.transifexrc (or TX_TOKEN) cannot be used: the token must "
                   "be one word of printable ASCII and rest_hostname an https address; nothing changed"
                   % " or ".join(service_tx.HOSTS))
    except service_tx.AccessRefused:
        raise Stop("the service refused access; nothing changed")


# --- publishing ----------------------------------------------------------------------------

def catalog_text(catalog):
    """The Catalog in the Xcode app's byte layout (catalog_io's writer)."""
    with tempfile.TemporaryDirectory(prefix="translation-sync-catalog-") as tmp:
        path = os.path.join(tmp, "Localizable.xcstrings")
        catalog_io.write_catalog(path, catalog)
        with open(path, "rb") as f:
            return f.read()


class Terminated(BaseException):
    """A SIGTERM or SIGHUP during a publication: it starts the rollback, as a Ctrl-C does."""


def _terminations_roll_back():
    """Until the returned function restores them, SIGTERM and SIGHUP raise Terminated once instead of ending the run
    between two files; a second one while the first is handled does nothing."""
    raised = []

    def handler(signum, frame):
        if not raised:
            raised.append(signum)
            raise Terminated("stopped by %s" % signal.Signals(signum).name)
    previous = {s: signal.signal(s, handler) for s in (signal.SIGTERM, signal.SIGHUP)}

    def restore():  # held while the handlers change back: one sent meanwhile acts afterwards, as it was set to
        with catalog_io._interrupts_held():
            raised.append(None)
            for s, h in previous.items():
                if h is not None:  # None: a handler not set from Python, which signal() cannot restore
                    signal.signal(s, h)
    return restore


def publish_all(files, expect, catalog_path):
    """Put every {path: new bytes} of `files` in place over the bytes in `expect`, all or none, under the
    folder lock of every file of `expect`, each still as read. A file whose bytes do not change is not touched."""
    changing = {p: data for p, data in files.items() if data != expect[p]}
    for path in expect:
        os.makedirs(os.path.dirname(path), exist_ok=True)  # folder_lock locks each file's folder
    with catalog_io.folder_lock(*expect):
        for path, held in sorted(expect.items()):
            now = catalog_io.read_bytes(path)
            if now != held:
                if now is None:
                    try:
                        catalog_io.refuse_leftover(path)
                    except catalog_io.CatalogIOError as e:
                        raise Stop(str(e))
                if path == catalog_path:
                    raise Stop("the Catalog changed during the run; nothing was written, run pull again")
                raise Stop("%s changed during the run; nothing was written, run pull again" % path)
        if not changing:
            return
        saved = _save(changing, expect)
        staged, done = {}, []
        restore = _terminations_roll_back()
        try:
            _publish(changing, expect, saved, staged, done)
        finally:
            restore()
        shutil.rmtree(saved, ignore_errors=True)


def _publish(changing, expect, saved, staged, done):
    """Stage every changing file, then publish each; on any stop, a signal included, roll back and raise Stop."""
    try:
        for path, data in sorted(changing.items()):  # every file staged before the first is published
            staged[path] = _stage(path, data)
        for path in sorted(changing):
            done.append(path)  # before the call, so no interrupt after it hides a published file; a put-back reads it
            catalog_io.publish_file(path, staged.pop(path), expect[path],
                                    {p: expect[p] for p in expect if p not in done})
    except BaseException as e:
        # Ignored, no Ctrl-C, SIGTERM or SIGHUP can end the run on any instruction until the rollback has its
        # message; one sent before this call (the entry of this handler) still can, which Python cannot prevent,
        # unless it follows the SIGTERM or SIGHUP that started the rollback.
        previous = {s: signal.signal(s, signal.SIG_IGN) for s in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP)}
        try:
            with catalog_io._interrupts_held():
                unremoved = []
                for path, name in staged.items():  # the rollback runs whatever a removal does, and names what it left
                    try:
                        catalog_io.remove_left(name, "staged for", path)
                    except catalog_io.CatalogIOError as left:
                        unremoved.append(left)
                message = _rollback(e, done, changing, expect, unremoved, saved)
        finally:
            for s, h in previous.items():
                if h is not None:  # None: a handler not set from Python, which signal() cannot restore
                    signal.signal(s, h)
        raise Stop(message)


def _save(changing, expect):
    """A fresh folder outside the checkout with the bytes the pull read of every file it changes, written before
    anything is published, so no step of the rollback can lose them. It is the system's temporary folder, which the
    system may clean after the run."""
    saved = None
    try:
        saved = tempfile.mkdtemp(prefix="translation-sync-before-pull-")
        for path in changing:
            if expect[path] is not None:
                with open(_saved_copy(saved, path), "wb") as f:
                    f.write(expect[path])
    except BaseException as e:
        if saved:
            shutil.rmtree(saved, ignore_errors=True)
        raise Stop("could not save the files as they were before the pull (%s); nothing was written, run pull again"
                   % catalog_io.reason(e))
    return saved


def _saved_copy(saved, path):
    return os.path.join(saved, os.path.basename(path))


def _rollback(e, done, changing, expect, unremoved, saved):
    """Put every path in `done`, the files a publish was started for, back after `e` stopped the publication, and
    remove `saved` when every file holds its old bytes. The message names each file that does not, with the copy of its old bytes in `saved`, and every
    file the publication left beside it."""
    states = [e.state if isinstance(e, catalog_io.CatalogIOError) else str(e) or type(e).__name__]
    todo = [e.todo] if getattr(e, "todo", None) else []
    named, why = set(_files(e)), {}
    written = [p for p in done if _read_or_error(p) != expect[p]]
    for left in unremoved:  # staged files of the paths it did not reach
        states.append(left.state)
        todo.append(left.todo)
    for path in reversed(written):
        try:
            _put_back(path, changing[path], expect[path])
        except BaseException as error:
            why[path] = _why(error)
            for name in _files(error):  # the publish's own words for it would call this pull's result the old bytes
                if name not in named:
                    states.append("%s was left beside %s" % (name, path))
                    todo.append("check %s, keep what is needed, delete it" % name)
    off, compare = [p for p in sorted(changing) if _read_or_error(p) != expect[p]], []
    for path in off:
        now = _read_or_error(path)
        what = "it is missing" if now is None else \
            "it could not be read: %s" % catalog_io.reason(now) if isinstance(now, OSError) else \
            "it holds this pull's result" if now == changing[path] else "another program changed it"
        states.append("%s is not as it was before the pull (%s%s)"
                      % (path, what, ": " + why[path] if why.get(path) and now == changing[path] else ""))
        compare.append("keep or delete %s" % path if expect[path] is None else
                       "compare %s with %s, keep what is needed" % (path, _saved_copy(saved, path)))
    if not any(expect[p] is not None for p in off):
        shutil.rmtree(saved, ignore_errors=True)
    if len(states) == 1 and not todo:
        return "%s; nothing was written, run pull again" % states[0]
    put_back = [p for p in sorted(written) if p not in off]
    if put_back:
        one = len(put_back) == 1
        states.append("%s %s put back to how %s before the pull"
                      % (", ".join(put_back), "was" if one else "were", "it was" if one else "they were"))
    return "%s: %s, then run pull again" % ("; ".join(states), ", ".join(todo + compare))


def _files(error):
    """The files `error` names that a publish left beside its path, other than one that is known to be gone."""
    names = [getattr(error, a, None) for a in ("conflict", "aside", "left", "staged")]
    return [n for n in dict.fromkeys(names) if n and not catalog_io.is_gone(n)]


def _why(error):
    """Why `error` stopped a put-back, without file names, or None when only its files or the path's bytes tell."""
    if not isinstance(error, catalog_io.CatalogIOError):
        return catalog_io.reason(error)
    if error.why or error.stopped:
        return error.why or _why(error.stopped)
    return None if error.changed or error.todo else error.state


def _read_or_error(path):
    """The bytes of `path`, None when it does not exist, or the OSError that kept it from being read."""
    try:
        return catalog_io.read_bytes(path)
    except OSError as e:
        return e


def _stage(path, data):
    """A hidden file next to `path` holding `data`; on any failure it is removed before the error goes on, or
    named with that error (catalog_io.remove_left)."""
    directory = os.path.dirname(path)
    os.makedirs(directory, exist_ok=True)
    f = tempfile.NamedTemporaryFile(dir=directory, prefix="." + os.path.basename(path) + ".", delete=False)
    try:
        with f:
            f.write(data)
    except BaseException as e:
        catalog_io.remove_left(f.name, "staged for", path, e)
        raise
    return f.name


def _put_back(path, written, old):
    """Return `path` from the bytes this run `written` to `old` (None: absent); an error when the path no
    longer holds what this run wrote or the bytes cannot be put back. _rollback reads the path's state."""
    now = catalog_io.read_bytes(path)
    if now == old:
        return
    if old is None:
        if now == written:
            os.remove(path)
        return
    catalog_io.publish_file(path, _stage(path, old), written)


# --- pull -------------------------------------------------------------------------------------

def english_shapes(catalog, key_map):
    """{key: English localization} of every Catalog key, and of every Moved key's old key (the shape of
    its current key), for reading the service's counted phrases."""
    english = {k: apple_lists.english_of(k, e) for k, e in catalog["strings"].items()}
    for old, current in key_map["keys"].items():
        for key in current:
            if key != old and key in english:
                english.setdefault(old, english[key])
    return english


def read_service(translations, source, english):
    """(service English, {locale: localizations}): a key the service holds in both lists is read, in English and in
    every locale, from the list of the Catalog's shape (apple_lists.resources_of), so a translation is compared with
    the English it was made for."""
    def lists(strings_raw, dict_raw, where):
        try:
            text = baseline_lists.decode(strings_raw, where + "/Localizable.strings") \
                if strings_raw is not None else ""
            return apple_lists.read_lists(text, dict_raw, where, english)
        except (apple_lists.ListsError, baseline_lists.GenerateError) as e:
            raise Stop("the service sent a list that cannot be read: %s; the Catalog is unchanged" % e)

    en_plain, en_counted = lists(source[service_tx.STRINGS_RESOURCE], source[service_tx.DICT_RESOURCE], "en.lproj")
    resource_of = apple_lists.resources_of(en_plain, en_counted, english)
    service_en = apple_lists.merge_lists(en_plain, en_counted, resource_of)
    locales = {lang: apple_lists.merge_lists(*lists(translations[service_tx.STRINGS_RESOURCE].get(lang),
                                                    translations[service_tx.DICT_RESOURCE].get(lang), lang + ".lproj"),
                                             resource_of)
               for lang in translations[service_tx.STRINGS_RESOURCE]}
    return service_en, locales


def pull_report(summary, record):
    counts = pull_merge.counts_per_locale(summary.rows)
    widths = (13, 7, 10, 6, 6)
    lines = ["translation pull — project: %s" % service_tx.PROJECT, _row(("locale",) + pull_merge.OUTCOMES, widths)]
    lines += [_row((locale,) + tuple(str(counts[locale][c]) for c in pull_merge.OUTCOMES), widths) for locale in sorted(counts)]
    taken = sum(counts[l]["added"] + counts[l]["replaced"] for l in counts)
    refused = sum(counts[l]["refused"] for l in counts)
    lines += ["english differences: %d" % len(summary.english_differences),
              "locales not shared: service only %d, catalog only %d" % (len(summary.service_only),
                                                                       len(summary.catalog_only)),
              "record: %s" % record,
              "RESULT: DONE (%d taken, %d refused)" % (taken, refused)]
    return "\n".join(lines) + "\n"


def _row(cells, widths):
    """Cells padded to `widths`; the last cell unpadded."""
    return "".join(c.ljust(w) for c, w in zip(cells, widths)) + cells[-1]


def pull():
    root = checkout_root()
    check_tools()
    catalog_path = os.path.join(root, CATALOG)
    record_path = os.path.join(root, pull_record.RECORD)
    fixture_path = os.path.join(root, baseline_plural_forms.OUT)
    key_map_path = os.path.join(root, KEY_MAP)
    expect = {catalog_path: read_published(catalog_path), record_path: read_published(record_path),
              fixture_path: read_published(fixture_path), key_map_path: read_published(key_map_path)}
    if expect[key_map_path] is None:
        raise Stop("%s is missing" % KEY_MAP)
    # An uncommitted result of an earlier pull would pass for local texts, its list lost with the next record.
    check_at_head(root, expect, "pull", "nothing was written")
    catalog = json.loads(expect[catalog_path].decode("utf-8"))
    apple_lists.check_texts(catalog)
    key_map = {"keys": baseline_plural_forms.zl.parse_key_map(expect[key_map_path])[1]}
    locales = shipped_locales(root)

    # The last pull's guard state (AC-15): the record on disk is the newest pull this branch holds.
    last = pull_record.parse_last(expect[record_path].decode("utf-8")) if expect[record_path] else None

    with service_tx.Workspace() as ws:
        service_call(service_tx.credentials, ws.rc)  # tx stops on them too, with a message that names neither
        # The English is read before and after the translations: a translation is checked against the English it
        # was exported with, so a source changed in between stops the pull.
        try:
            earlier = service_call(service_tx.download_source, ws)
            translations = service_call(service_tx.download_translations, ws)
            source = service_call(service_tx.download_source, ws)
        except service_tx.Incomplete as e:
            raise Stop("these did not arrive: %s; the Catalog is unchanged" % ", ".join(e.missing))
        if not same_source(earlier, source):
            raise Stop("the service's English source changed while the translations were read; the Catalog is "
                       "unchanged; run pull again")

    service_en, service_locales = read_service(translations, source, english_shapes(catalog, key_map))
    catalog_locales = {l for e in catalog["strings"].values() for l in e.get("localizations", {})}
    shared = sorted((catalog_locales & set(service_locales)) - {"en"})
    needed = apple_lists.needed_categories(shared) if shared else {}
    merged, summary = pull_merge.merge(catalog, service_en, service_locales, key_map, needed, last,
                                       apple_lists.zero_categories(shared))
    lost = pull_merge.lost_local_translations(catalog, merged, summary.rows)
    if lost:
        raise Stop("the merge would lose Local translations (%s); nothing was written"
                   % ", ".join("%s/%s" % (l, apple_lists.shown(k)) for k, l in lost[:5]))

    taken = [r for r in summary.rows if r.outcome in (pull_merge.ADDED, pull_merge.REPLACED)]
    fixture_text = baseline_plural_forms.fixture_text_from_catalog(merged, key_map["keys"], locales)
    record_text = pull_record.render(summary, fixture_text)
    if not taken and expect[record_path] is not None and expect[fixture_path] == fixture_text.encode("utf-8") and \
            pull_record.findings(expect[record_path].decode("utf-8")) == pull_record.findings(record_text):
        # Nothing taken and nothing new found: the Catalog, the record and the fixture stay
        # byte-identical, so the wording checks' reference does not move. The push may follow this report, so
        # every input must still be as read, the shipped locales at HEAD among them.
        check_shipped_locales(root, locales)
        publish_all({}, expect, catalog_path)
        report_output.write(sys.stdout, pull_report(summary, pull_record.RECORD))
        return 0
    files = {catalog_path: catalog_text(merged),
             record_path: record_text.encode("utf-8"),
             fixture_path: fixture_text.encode("utf-8")}
    check_shipped_locales(root, locales)  # the fixture was built with them
    publish_all(files, expect, catalog_path)
    report_output.write(sys.stdout, pull_report(summary, pull_record.RECORD))
    return 0


# --- push -------------------------------------------------------------------------------------

def service_lists(source):
    """{resource: {key: English}} of the service's source: a text for .strings, a spec for .stringsdict."""
    strings_raw, dict_raw = source[service_tx.STRINGS_RESOURCE], source[service_tx.DICT_RESOURCE]
    strings_list, dict_list = "en.lproj/Localizable.strings", "en.lproj/Localizable.stringsdict"
    try:
        pairs = list(baseline_lists.parse_strings(baseline_lists.decode(strings_raw, strings_list), strings_list))
    except Exception as e:
        raise Stop("could not read the service's English source (%s); nothing was sent" % e)
    problem = apple_lists.strings_problem(pairs) or apple_lists.direction_problem(dict(pairs))
    if problem:
        raise Stop("could not read the service's English source (%s: %s); nothing was sent" % (strings_list, problem))
    try:
        counted = plistlib.loads(dict_raw) if dict_raw.strip() else {}
    except Exception as e:  # plistlib raises more than its documented errors on a malformed value
        raise Stop("could not read the service's English source (%s: %s); nothing was sent" % (dict_list, e))
    problem = apple_lists.stringsdict_problem(counted) or \
        (apple_lists.stringsdict_duplicate(dict_raw) if dict_raw.strip() else None) or apple_lists.direction_problem(counted)
    if problem:
        raise Stop("could not read the service's English source (%s: %s); nothing was sent" % (dict_list, problem))
    plain = dict(pairs)
    return {service_tx.STRINGS_RESOURCE: plain, service_tx.DICT_RESOURCE: counted}


def same_source(a, b):
    """True when two reads of the service's English source hold the same texts."""
    if a == b:
        return True
    try:
        return service_lists(a) == service_lists(b)
    except Stop:
        return False


def upload_set(catalog, service):
    """(strings text, stringsdict bytes, {resource: {key: English}} of the upload set, {resource: kept keys}).
    The Catalog's English other than Unused entries, plus, per resource, every service key that resource's upload
    lacks, with the service's English unchanged: a push never removes a key (ADR-0078); the report lists the kept
    ones, which a person removes in the service's editor when they are obsolete (TRANSLATION_SYNC.md §7.3). A phrase with plural variations
    whose English the service already holds is sent as the service holds it, and one whose English changed keeps the
    service's plural variable name, so its translations stay attached (AC-12). A substitution is sent as the Catalog spells it: the pull reads its name and its format; an upload that would drop a variable the service holds for a key stops (Stop), since its translations would detach. Each plain text in use
    the Catalog has a comment for is sent with it; a kept key and a .stringsdict list carry none."""
    strings_text, dict_bytes = apple_lists.english_lists(catalog)
    sent = {service_tx.STRINGS_RESOURCE: dict(baseline_lists.parse_strings(strings_text, "upload")),
            service_tx.DICT_RESOURCE: plistlib.loads(dict_bytes)}
    comments = {key: catalog["strings"][key].get("comment") or "" for key in sent[service_tx.STRINGS_RESOURCE]}
    for key, entry in sent[service_tx.DICT_RESOURCE].items():  # the service knows a plural text by key and variable
        had = service[service_tx.DICT_RESOURCE].get(key)
        if "variations" in catalog["strings"][key]["localizations"]["en"] and isinstance(had, dict):
            sent[service_tx.DICT_RESOURCE][key] = had if apple_lists.same_english_entry(entry, had) else \
                apple_lists.with_service_variable(entry, had)
    for key, entry in sorted(sent[service_tx.DICT_RESOURCE].items()):
        had = service[service_tx.DICT_RESOURCE].get(key)
        dropped = sorted(_variables(had) - _variables(entry))
        if dropped:
            raise Stop("key %s: the upload drops the plural variable %s the service holds for it, and the service "
                       "keys a plural's translations by its key and variable: keep the name in the Catalog, or "
                       "remove the key in the service's editor first (TRANSLATION_SYNC.md §7.3); nothing was sent"
                       % (pull_merge.to_json(key), ", ".join(dropped)))
    kept = {}
    for resource in service_tx.RESOURCES:
        kept[resource] = {k: v for k, v in service[resource].items() if k not in sent[resource]}
        sent[resource].update(kept[resource])
    strings_text = apple_lists.strings_text(sent[service_tx.STRINGS_RESOURCE], comments)
    dict_bytes = plistlib.dumps(sent[service_tx.DICT_RESOURCE], sort_keys=True)
    return strings_text, dict_bytes, sent, kept


def _variables(entry):
    """The names of the plural variables of a .stringsdict entry."""
    if not isinstance(entry, dict):
        return set()
    return {name for name, body in entry.items() if name != apple_lists.FORMAT_KEY and isinstance(body, dict)}


def push_counts(sent, kept, before):
    """{resource: (added, updated, same, kept)} against the service's source before the upload."""
    counts = {}
    for resource in service_tx.RESOURCES:
        ours = {k: v for k, v in sent[resource].items() if k not in kept[resource]}
        had = before[resource]
        counts[resource] = (sum(1 for k in ours if k not in had),
                            sum(1 for k in ours if k in had and had[k] != ours[k]),
                            sum(1 for k in ours if k in had and had[k] == ours[k]),
                            len(kept[resource]))
    return counts


def differences(sent, after):
    lines = []
    for resource in service_tx.RESOURCES:
        for key in sorted(set(sent[resource]) | set(after[resource])):
            up, svc = sent[resource].get(key), after[resource].get(key)
            if up != svc:
                lines.append("DIFFER resource=%s key=%s upload=%s service=%s" % (
                    resource, pull_merge.to_json(key), "absent" if up is None else pull_merge.to_json(up),
                    "absent" if svc is None else pull_merge.to_json(svc)))
    return lines


def emptied(sent, service):
    """The resources whose English source on the service holds fewer than half of the keys of the upload set.
    An upload leaves the service holding the upload set, and a difference of single keys (a text edited on the
    service, a text parsed otherwise) touches a few; an empty file, as tx 1.6.17 sends when it retries an upload
    (transifex/cli#266, a push by hand or by an earlier version of this routine), leaves none."""
    return [r for r in service_tx.RESOURCES if len(service[r]) * 2 < len(sent[r])]


# Every stop once an upload may have reached the service ends with this.
CHECK_BACKUP = ("check the service's translations against the backup of TRANSLATION_SYNC.md §2 step 6 "
                "(~/dash-translation-backups/) before you run push again")
# An upload that may or may not have reached the service may also have left a job queued that applies later and
# replaces the resource whole: it would undo any change of the English source made before it settled, a push from
# this same commit included, which reads the service again and keeps the keys only the service holds (ADR-0078).
HOLD = ("until the service confirms every job of that upload finished, change the service's English source in no "
        "way: no push, from this commit or another, no restore and no edit in its editor (TRANSLATION_SYNC.md §5)")


def push_report(counts, kept, after, sent):
    widths = (30, 7, 9, 6)
    lines = ["source push — project: %s" % service_tx.PROJECT,
             _row(("resource", "added", "updated", "same", "kept"), widths)]
    lines += [_row((r,) + tuple(str(n) for n in counts[r]), widths) for r in service_tx.RESOURCES]
    # Keys the service holds and the Catalog does not use: remove an obsolete one by hand (TRANSLATION_SYNC.md §5).
    lines += ["KEPT resource=%s key=%s" % (r, pull_merge.to_json(k)) for r in service_tx.RESOURCES for k in sorted(kept[r])]
    lines += ["after upload: %d keys on the service, %d in the upload set, 0 differ"
              % (sum(len(after[r]) for r in after), sum(len(sent[r]) for r in sent)),
              "RESULT: DONE"]
    return "\n".join(lines) + "\n"


def push():
    """Every stop ends with one `error:` line, and the line ends with the hold whenever a job of an upload may still
    apply (TRANSLATION_SYNC.md §5): an error the push did not expect while its upload was under way, a Ctrl-C
    included, holds; one before it says nothing was sent; one after both uploads were applied says they reached the
    service."""
    phase = []  # "sending" once the upload began, then "settled" once upload_source returned: both jobs applied
    try:
        return _push(phase)
    except Stop:
        raise
    except BaseException as e:
        if not isinstance(e, (Exception, KeyboardInterrupt)):
            raise
        what = "interrupted" if isinstance(e, KeyboardInterrupt) else "%s: %s" % (type(e).__name__, e)
        if not phase:
            raise Stop("%s; nothing was sent" % what)
        if phase[-1] == "settled":
            raise Stop("the upload reached the service, but the push stopped (%s); %s" % (what, CHECK_BACKUP))
        raise Stop("%s; the upload may or may not have reached the service; %s; %s" % (what, CHECK_BACKUP, HOLD))


def _push(phase):
    root = checkout_root()
    check_tools()
    catalog_path = os.path.join(root, CATALOG)
    catalog_bytes = read_published(catalog_path)
    check_at_head(root, {catalog_path: catalog_bytes}, "push", "nothing was sent")  # only committed texts reach the service
    catalog = json.loads(catalog_bytes.decode("utf-8"))
    control = apple_lists.english_direction_control(catalog)
    if control:
        raise Stop("%s; nothing was sent" % control)
    try:
        recorded = pull_record.record_commit(root)
    except pull_record.ShallowClone as e:
        raise Stop(str(e))
    with service_tx.Workspace() as ws:
        service_call(service_tx.credentials, ws.rc)  # an unusable token or host stops before the service is asked
        try:
            before = service_lists(service_call(service_tx.download_source, ws))
        except service_tx.Incomplete:
            raise Stop("could not read the service's English source; nothing was sent")
        strings_text, dict_bytes, sent, kept = upload_set(catalog, before)
        lost = emptied(sent, before)
        # A service without any key was never pushed to, unless a pull record is at HEAD: a pull read its source.
        if lost and (recorded is not None or any(before[r] for r in service_tx.RESOURCES)):
            raise Stop("the service's English source holds fewer than half of the upload set's keys in %s: an earlier "
                       "upload may have sent an empty file (transifex/cli#266), which drops translations; restore the "
                       "source and its translations in the service from the backup of TRANSLATION_SYNC.md §2 step 6 "
                       "taken before that upload (~/dash-translation-backups/) before you run push again; if the "
                       "service holds the keys of that backup, the source grew to more than twice the service's "
                       "keys, which this check stops too (TRANSLATION_SYNC.md §5); nothing was sent" % ", ".join(lost))
        # The upload replaces each resource whole: a key another push added since `before` would be lost. Read the
        # source again right before the upload and stop when it changed (ADR-0078); a push in the seconds between
        # this read and the upload is not seen, which the runbook's one push at a time rules out (TRANSLATION_SYNC.md §5).
        try:
            if service_lists(service_call(service_tx.download_source, ws)) != before:
                raise Stop("the service's English source changed while this push prepared its upload (another "
                           "push?); nothing was sent; run push again")
        except service_tx.Incomplete:
            raise Stop("could not read the service's English source; nothing was sent")
        service_tx.write_upload(ws, strings_text, dict_bytes)
        phase.append("sending")
        try:
            service_call(service_tx.upload_source, ws)
        except service_tx.NonEnglishUpload as e:
            raise Stop("the upload set carries locale %s; nothing was sent" % e.locale)
        except service_tx.NotSent as e:
            raise Stop("%s; nothing was sent" % e)
        except service_tx.PushPartial as e:
            if e.rejected and not e.reached:
                raise Stop("the service did not take the file of %s; nothing changed" % e.rejected)
            busy = "the service is still processing another upload of %s and did not take this one" % e.busy
            if e.busy and not e.reached:  # that other upload's job may yet apply: the hold covers it
                raise Stop("%s; nothing was sent; %s" % (busy, HOLD))
            parts = ["the service refused access to %s" % e.refused] if e.refused else []
            if e.busy:
                parts.append(busy)
            if e.rejected:
                parts.append("the service did not take the file of %s" % e.rejected)
            if e.uncertain:
                parts.append("%s, so %s may or may not have reached the service" % (e.cause, e.uncertain))
            elif e.cause:  # interrupted between two uploads or after the last one
                parts.append(e.cause)
            parts.append("reached the service: %s" % (", ".join(e.reached) or "none"))
            if e.missing:
                parts.append("did not reach it: %s" % ", ".join(e.missing))
            raise Stop("; ".join(parts + [CHECK_BACKUP] + ([HOLD] if e.uncertain or e.busy else [])))
        phase.append("settled")  # a normal return: both resources' jobs reported applied, no earlier attempt pending
        # Past the upload, every stop says that it reached the service, never "nothing changed" or "nothing was sent".
        try:
            after = service_lists(service_tx.download_source(ws))
            differ = differences(sent, after)
        except service_tx.AccessRefused:
            raise Stop("the upload reached the service, but the service refused access when its English source "
                       "was read back; " + CHECK_BACKUP)
        except (service_tx.ServiceError, Stop, OSError):
            raise Stop("the upload reached the service, but its English source could not be read back; " + CHECK_BACKUP)
        except KeyboardInterrupt:
            raise Stop("the upload reached the service, but the run was interrupted before the service was "
                       "checked against the upload set; " + CHECK_BACKUP)

    lost = emptied(sent, after)
    if lost:
        raise Stop("the upload reached the service, but the service now holds fewer than half of the upload set's "
                   "keys in %s, which drops translations; %s"
                   % (", ".join(lost), CHECK_BACKUP), differ)
    if differ:
        raise Stop("the upload reached the service, but the service differs from the upload set in %d keys; %s"
                   % (len(differ), CHECK_BACKUP), differ)
    report_output.write(sys.stdout, push_report(push_counts(sent, kept, before), kept, after, sent))
    return 0


# --- entry --------------------------------------------------------------------------------------

def main(argv):
    if argv in (["-h"], ["--help"]):
        report_output.write(sys.stdout, USAGE + "\n\n" + __doc__.split("\n\n", 2)[2])
        return 0
    try:
        if argv == ["pull"]:
            return pull()
        if argv == ["push"]:
            return push()
        raise Stop(USAGE)
    except Stop as e:
        message = str(e)
        details = e.details
    except Exception as e:  # every other error is a local one; the contract has no exit 1 and no traceback
        message, details = "%s: %s" % (type(e).__name__, e), []
    except SystemExit as e:  # a check the fixture builder shares with its own command exits with its message
        if not isinstance(e.code, str):
            raise
        message, details = e.code[len("error: "):] if e.code.startswith("error: ") else e.code, []
    report_output.write(sys.stderr, "error: %s\n" % " ".join(message.split()))
    report_output.write(sys.stderr, "".join(line + "\n" for line in details))
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
