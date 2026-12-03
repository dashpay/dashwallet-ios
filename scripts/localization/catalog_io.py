"""Read and write a String Catalog deterministically, in the format the Xcode app writes.

The byte layout (key order by localizedStandardCompare, spacing, escaping, no trailing
newline) is produced by catalog_writer.swift, compiled once for the macOS host
into a cache directory outside the repository (override with CATALOG_WRITER_CACHE).
"""
import contextlib
import fcntl
import json
import os
import signal
import shutil
import subprocess
import tempfile
import time

import swift_helper

HERE = os.path.dirname(os.path.abspath(__file__))
WRITER_SOURCE = os.path.join(HERE, "catalog_writer.swift")


class CatalogIOError(Exception):
    """`state`: what the message says about the files, without its next step. `todo`: what the next step asks
    the Developer to do besides running again (None: nothing). `conflict`: the conflict file that keeps a
    write made while the file was published, or, with `left` and `why`, a second name of the moved-aside file `left`. `aside`: the moved-aside file left in place of a path that could
    not be linked back. `left`: a file left next to a path that holds other bytes (a moved-aside file with a write
    kept in it that could not be renamed, an interrupted publication's moved-aside file, or a staged file that
    could not be removed). `why`: why the moved-aside file could not be linked back or renamed,
    without file names (None for every other error). `staged`: the staged file that a
    publication could not remove (a second name of the published file once the result was linked). `stopped`: the error that stopped the
    publish, or the failed removal's own error when nothing else did (for `staged`: None then). `changed`: True when another program's change of a file stopped the publish. A moved-aside file that could not be read is also `left`
    (without `why`)."""

    def __init__(self, message, state=None, todo=None, conflict=None, aside=None, left=None, why=None,
                 staged=None, stopped=None, changed=False):
        Exception.__init__(self, message)
        self.state, self.todo, self.conflict, self.aside = state or message, todo, conflict, aside
        self.left, self.why = left, why
        self.staged, self.stopped = staged, stopped
        self.changed = changed


def reason(error):
    """Why `error` stopped a step, without the file names an OS error carries (the message names them)."""
    if isinstance(error, OSError) and error.strerror:
        return "[Errno %d] %s" % (error.errno, error.strerror) if error.errno else error.strerror
    return str(error) or type(error).__name__


def _writer_binary():
    try:
        return swift_helper.host_binary(WRITER_SOURCE, "CATALOG_WRITER_CACHE",
                                        "dashwallet-catalog-writer", "catalog_writer-")
    except swift_helper.SwiftHelperError as e:
        raise CatalogIOError(str(e))


def read_catalog(path):
    with open(path, "r", encoding="utf-8") as f:
        return json.load(f)


def read_bytes(path):
    """The file's bytes, or None when it does not exist."""
    try:
        with open(path, "rb") as f:
            return f.read()
    except FileNotFoundError:
        return None


@contextlib.contextmanager
def folder_lock(*paths):
    """Hold the publishers' lock (flock on the folder, so it adds no file) of each folder of `paths`, in
    a fixed order. A publication holds it from its first comparison to its end, and a missing file is
    judged only under it: while another process publishes, the path is missing for a moment and its old
    bytes are in a moved-aside file. Not re-entrant: a process that holds a folder's lock never takes
    it again."""
    with contextlib.ExitStack() as stack:
        for folder in sorted({os.path.dirname(os.path.abspath(p)) for p in paths}):
            fd = os.open(folder, os.O_RDONLY)
            stack.callback(os.close, fd)
            fcntl.flock(fd, fcntl.LOCK_EX)
        yield


def read_published(path):
    """The bytes of a file the tools publish, or None when it does not exist, read under folder_lock so
    a publication in progress is waited for. When it is missing and a moved-aside file of an
    interrupted publication is next to it, raise CatalogIOError naming that file (refuse_leftover)."""
    if not os.path.isdir(os.path.dirname(os.path.abspath(path))):
        return None
    with folder_lock(path):
        data = read_bytes(path)
        if data is None:
            refuse_leftover(path)
        return data


def publish_text(path, text, expect):
    """Write `text` to `path` through publish_file, over the bytes expect[path] (the caller must have read
    the target too), only while every other file in `expect` ({path: the bytes the caller read, or None
    for a file that did not exist}) still holds them; otherwise raise CatalogIOError. Holds folder_lock
    of every file in `expect` throughout."""
    want = expect[path]
    directory = os.path.dirname(os.path.abspath(path))
    os.makedirs(directory, exist_ok=True)
    f = tempfile.NamedTemporaryFile("w", encoding="utf-8", dir=directory,
                                    prefix="." + os.path.basename(path) + ".", delete=False)
    try:
        with f:
            f.write(text)
        with folder_lock(*expect):
            publish_file(path, f.name, want, {p: b for p, b in expect.items() if p != path})
    except BaseException as e:
        if f.name != getattr(e, "staged", None):  # a named file stays for its action
            try:
                os.remove(f.name)
            except OSError:  # publish_file removed it unless it stopped before, or the removal fails: the staged file holds only the text; the error that stopped the publish goes on
                pass
        raise


def _changed(path, what):
    state = "%s %s; it was left as it is and the result was not written" % (path, what)
    return CatalogIOError(state + ", run again", state, changed=True)


def publish_file(path, staged, want, watched=None):
    """The caller holds folder_lock(path, *watched) (publish_text takes it; the sync phase holds it for its run).
    Put the finished file `staged` (in the folder of `path`; removed at the end; a failed removal raises
    CatalogIOError naming it, after the state and actions of any error that stopped the publish, and a file
    already gone counts as removed)
    at `path`, only over the bytes `want` (None: `path` must not exist) and only while every file in
    `watched` ({path: bytes}) still holds the bytes the caller read; otherwise raise CatalogIOError.

    It never replaces bytes it did not verify. The live file is compared first (a mismatch never moves
    it), then moved aside and verified there, and the result is put in place with link(), which fails
    when another program (an editor's atomic save) created the path again in the meantime: that save
    stays. SIGINT, SIGTERM and SIGHUP are held from the move to the end and delivered after it (in a
    process with one thread, as every caller is). Every
    error leaves `path` holding the old bytes, a newer save or the result, with any other bytes in a
    conflict file the error names; when even the old file cannot be put back or kept, the error names the
    moved-aside file that holds it. Bytes written into the moved-aside file through a handle opened
    earlier are kept in a conflict file when they land before the final comparison; a write through such
    a handle after it goes to the unlinked old file. While the moved-aside file is verified the path does
    not exist. A process killed (SIGKILL, a crash) while the file is moved aside leaves it only in the
    moved-aside file; the next publication, and a reader that finds the path missing (refuse_leftover),
    refuses and names it. A filesystem without hard links is
    refused before anything moves."""
    directory = os.path.dirname(os.path.abspath(path))
    prefix = "." + os.path.basename(path) + "."
    stopped = None
    try:
        for other, held in (watched or {}).items():
            now = read_bytes(other)
            if now != held:
                if now is None:
                    refuse_leftover(other)
                raise _changed(other, "changed on disk since it was read, so %s was not written" % path)
        refuse_leftover(path)
        if want is None:
            try:
                os.link(staged, path)
            except FileExistsError:
                raise _changed(path, "was created since it was read as absent")
            return
        if read_bytes(path) != want:
            raise _changed(path, "changed on disk since it was read" if os.path.exists(path) else
                           "was removed since it was read")
        try:
            shutil.copymode(path, staged)
        except FileNotFoundError:
            raise _changed(path, "was removed since it was read")
        with _interrupts_held():
            aside = _move_aside_and_link(path, staged, want, prefix, directory)
            _settle_aside(path, aside, want)
    except BaseException as e:
        stopped = e
        raise
    finally:
        with _interrupts_held():
            _remove_staged(path, staged, stopped)


def _remove_staged(path, staged, stopped=None):
    """Remove the staged file of a publication of `path`: once its result was linked, a second name of the file it
    put there. A failed removal raises CatalogIOError with `staged`; when `stopped` is the error that stopped the
    publish, it keeps that error's state, actions and files and adds the staged file's."""
    try:
        remove_left(staged, "staged for", path)
    except CatalogIOError as e:
        if stopped is None:
            e.staged, e.stopped = staged, None
            raise
        cause = stopped if isinstance(stopped, CatalogIOError) else CatalogIOError(reason(stopped))
        state = "%s; %s" % (cause.state, e.state)
        todo = ", ".join(t for t in (cause.todo, e.todo) if t)
        error = CatalogIOError("%s: %s, then run again" % (state, todo), state, todo, conflict=cause.conflict,
                               aside=cause.aside, left=cause.left, why=cause.why, staged=staged, stopped=stopped,
                               changed=cause.changed)
        raise error


def remove_left(name, what, path, cause=None):
    """Remove `name`, a file a step on `path` made beside it and no longer needs (`what`: how it relates to `path`).
    A failed removal raises CatalogIOError naming it with the action `delete <name>`, after the state of `cause`,
    the error that stopped the publish, when there is one; a file already gone counts as removed."""
    try:
        os.remove(name)
    except FileNotFoundError:
        pass
    except OSError as e:
        state = "%s, %s %s, could not be removed (%s)" % (name, what, path, reason(e))
        if cause is not None:
            state = "%s; %s" % (getattr(cause, "state", None) or reason(cause) or type(cause).__name__, state)
        raise CatalogIOError("%s; delete it, then run again" % state, state, "delete %s" % name, left=name,
                             stopped=cause or e)


def refuse_leftover(path):
    """Raise CatalogIOError naming a moved-aside file that an interrupted publication of `path` left next
    to it; it may hold the only copy of the file. publish_file calls it first, and so does a reader that
    finds `path` missing (read_published); both hold folder_lock, so another process's publication in
    progress is never taken for an interrupted one."""
    directory = os.path.dirname(os.path.abspath(path))
    prefix = "." + os.path.basename(path) + "."
    for name in sorted(n for n in os.listdir(directory) if n.startswith(prefix) and n.endswith(".aside")):
        leftover = os.path.join(directory, name)
        state = "%s was left by an interrupted publication of %s and may hold its only copy" % (leftover, path)
        raise CatalogIOError("%s; compare it with %s, keep what is needed, delete it, then run again" % (state, path),
                             state, "compare %s with %s, keep what is needed, delete %s" % (leftover, path, leftover),
                             left=leftover)


@contextlib.contextmanager
def _interrupts_held():
    """Hold SIGINT, SIGTERM and SIGHUP for the block; a signal sent meanwhile is delivered when it ends.
    The mask is the calling thread's: the hold assumes a process with one thread, as every caller is."""
    held = {signal.SIGINT, signal.SIGTERM, signal.SIGHUP}
    before = signal.pthread_sigmask(signal.SIG_BLOCK, [])  # reads the mask, blocks nothing
    try:
        signal.pthread_sigmask(signal.SIG_BLOCK, held)  # inside the try: an interrupt here still restores
        yield
    finally:
        signal.pthread_sigmask(signal.SIG_SETMASK, before)


def _move_aside_and_link(path, staged, want, prefix, directory):
    """Move `path` aside, verify it holds `want` and link `staged` in its place; return the moved-aside file. Every
    error before the link puts the old file back (_put_back)."""
    probe = staged + ".link"
    try:
        os.link(staged, probe)
    except OSError as e:
        if _same_file(probe, staged):
            _remove_quietly(probe)  # a second name of the staged file; the hard-link error goes on
        state = ("the folder of %s cannot hold a hard link (%s), which publishing needs to keep a save made "
                 "meanwhile" % (path, reason(e)))
        raise CatalogIOError(state + "; nothing was written", state)
    remove_left(probe, "staged for", path)  # before anything moves: a failed removal stops the publish
    fd, aside = tempfile.mkstemp(prefix=prefix, suffix=".aside", dir=directory)
    os.close(fd)
    empty = os.stat(aside).st_ino
    linked = False
    try:
        try:
            os.rename(path, aside)
        except FileNotFoundError:
            raise _changed(path, "was removed since it was read")
        if read_bytes(aside) != want:
            raise _changed(path, "changed on disk since it was read")
        try:
            os.link(staged, path)
        except FileExistsError:
            raise _changed(path, "was saved while it was published")
        linked = True
    except BaseException as stopped:
        if not linked:
            if _was_moved(path, aside, empty, want, stopped):
                _put_back(path, aside, want, stopped)
            else:
                _remove_quietly(aside)
        raise
    return aside


def _was_moved(path, aside, empty, want, stopped):
    """True when `path` was moved to `aside`, which was made as an empty file with the inode `empty`. When the inode
    cannot be read, a file that holds bytes was moved there; when the file is empty or cannot be read, raise
    CatalogIOError that asks to compare the two, after the state of `stopped`; when the file is gone, the one of
    _gone, unless `path` still holds `want`."""
    try:
        return os.stat(aside).st_ino != empty
    except OSError as e:
        unknown = "is empty and could not be identified (%s)" % reason(e)  # the file it made, or the old one emptied
    try:
        data = read_bytes(aside)
    except OSError as e:
        data, unknown = b"", "could not be read (%s)" % reason(e)
    if data is None:
        try:
            if read_bytes(path) == want:
                return False
        except OSError:  # unknown: stated as such
            pass
        raise _gone(path, aside, stopped)
    if data:
        return True
    state = "%s; %s may hold the only copy of %s and %s" % (
        getattr(stopped, "state", None) or reason(stopped), aside, path, unknown)
    todo = "compare %s with %s, keep what is needed, delete %s" % (aside, path, aside)
    raise CatalogIOError("%s: %s, then run again" % (state, todo), state, todo, left=aside, stopped=stopped)


def _gone(path, aside, stopped):
    """The error of a publish whose moved-aside file is gone, so the old file cannot be put back. It claims nothing
    about bytes that were not read."""
    if is_gone(path):
        now, todo = "%s is missing", "restore %s" % path
    elif os.path.lexists(path):
        now, todo = "%s holds another program's save", "check %s" % path
    else:
        now, todo = "%s could not be read", "check %s" % path
    state = _after(stopped, "%s, and %s, the file it was moved to while it was published, is gone" % (now % path, aside))
    return CatalogIOError("%s: %s, then run again" % (state, todo), state, todo, stopped=stopped)


def _settle_aside(path, aside, want):
    """After the link: keep a write made into the moved-aside file `aside` in a conflict file, else remove it. One
    that another program removed holds nothing to keep."""
    data = read_bytes(aside)
    if data is None:
        return
    if data != want:
        conflict = _keep_as_conflict(path, aside)
        state = "%s was written while it was published; that write is kept in %s" % (path, conflict)
        raise CatalogIOError("%s and %s holds the tool's result: merge the two, then run again" % (state, path),
                             state, "merge %s into %s" % (conflict, path), conflict=conflict)
    remove_left(aside, "moved aside from", path)


def _put_back(path, aside, want, stopped):
    """Return the moved-aside file to `path` after `stopped`, the error that stopped the publish, goes on. When a
    newer file is there, it stays, and the moved-aside file is dropped only if it still holds the verified bytes
    `want`; otherwise it is kept as a conflict file. A moved-aside file it cannot drop replaces `stopped` with an
    error that states both."""
    try:
        os.link(aside, path)
    except FileExistsError:
        data = read_bytes(aside)
        if data is None:  # nothing is left to keep; the newer file stays
            return
        if data == want:
            remove_left(aside, "moved aside from", path, stopped)
            return
        conflict = _keep_as_conflict(path, aside, stopped)
        state = _after(stopped, "%s holds a newer file (a save made while it was published, or the result) and a "
                                "write into the old file is kept in %s" % (path, conflict))
        raise CatalogIOError(state + ": merge the two, then run again", state, "merge %s into %s" % (conflict, path),
                             conflict=conflict, stopped=stopped)
    except OSError as e:
        if is_gone(aside):
            raise _gone(path, aside, stopped)
        try:
            held = "its old bytes are in %s" % aside if read_bytes(aside) == want else \
                "it is in %s, changed since it was read" % aside
        except OSError as unreadable:
            held = "it is in %s, which could not be read (%s)" % (aside, reason(unreadable))
        state = _after(stopped, "%s could not be put back (%s); %s" % (path, reason(e), held))
        raise CatalogIOError("%s: move that file back to %s" % (state, path), state,
                             "move %s back to %s" % (aside, path), aside=aside, why=reason(e), stopped=stopped)
    remove_left(aside, "moved aside from", path, stopped)


def _after(stopped, state):
    """`state` after why `stopped` stopped the publish; a change of the file is left to `state` to tell."""
    if stopped is None or isinstance(stopped, CatalogIOError) and stopped.changed:
        return state
    return "%s; %s" % (getattr(stopped, "state", None) or reason(stopped), state)


def _same_file(name, other):
    """True only when `name` is known to be a second name of `other`."""
    try:
        return os.path.samestat(os.lstat(name), os.stat(other))
    except OSError:
        return False


def _remove_quietly(name):
    """Remove `name` while another error is on its way; a failed removal leaves it, never replaces that error.
    A moved-aside file left this way is named by the next publication or reader (refuse_leftover)."""
    try:
        os.remove(name)
    except OSError:
        pass


def is_gone(name):
    """True only when `name` is known not to exist; a name that cannot be looked at may exist."""
    try:
        os.lstat(name)
    except FileNotFoundError:
        return True
    except OSError:
        pass
    return False


def _keep_as_conflict(path, aside, stopped=None):
    """Give the moved-aside file `aside` a conflict file's name no file has (the time to the second, then -2, -3, …):
    a link, which never replaces a file, then the removal of `aside`. When either fails, the error names every name
    the write has, after why `stopped` stopped the publish."""
    base = "%s.conflict-%s" % (path, time.strftime("%Y%m%d-%H%M%S"))
    conflict, n, second = base, 1, None
    try:
        while True:
            try:
                os.link(aside, conflict)
                break
            except FileExistsError:
                n += 1
                conflict = "%s-%d" % (base, n)
        try:
            os.remove(aside)
        except FileNotFoundError:
            pass
        except OSError:
            second = conflict  # never removed: `aside` may be gone by then, leaving it the write's only name
            raise
    except OSError as e:
        gone = is_gone(aside)
        if gone and second:  # another program removed `aside`: `second` holds the write, as after the removal
            return second
        if gone:
            state = _after(stopped, "a write into %s made while it was published was in %s, which is gone" % (path, aside))
            raise CatalogIOError("%s: check %s, then run again" % (state, path), state, "check %s" % path,
                                 stopped=stopped or e)
        state = _after(stopped, "a write into %s made while it was published is in %s and could not be renamed (%s)"
                       % (path, aside, reason(e)))
        todo = "merge %s into %s, delete %s" % (aside, path, aside)
        if second:
            state += "; %s is a second name of %s" % (second, aside)
            todo += ", delete %s" % second
        raise CatalogIOError("%s: %s, then run again" % (state, todo), state, todo, left=aside, why=reason(e),
                             conflict=second, stopped=stopped)
    return conflict


def write_catalog(path, catalog):
    """Write `catalog` to `path` atomically; an existing file stays untouched on failure."""
    directory = os.path.dirname(os.path.abspath(path))
    binary = _writer_binary()
    with tempfile.TemporaryDirectory(dir=directory, prefix=".catalog-") as tmp:
        source = os.path.join(tmp, "in.json")
        result = os.path.join(tmp, "out.xcstrings")
        with open(source, "w", encoding="utf-8") as f:
            json.dump(catalog, f, ensure_ascii=False)
        res = subprocess.run([binary, source, result], capture_output=True, text=True)
        if res.returncode != 0:
            raise CatalogIOError("catalog_writer failed: " + res.stderr.strip())
        os.replace(result, path)
