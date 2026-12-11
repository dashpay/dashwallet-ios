#!/usr/bin/env python3
"""The backup of the translation service's app texts before a pull or push (TRANSLATION_SYNC.md §2 step 2).

    python3 scripts/localization/backup_service.py

Downloads the English source and both lists of every locale into a new folder of ~/dash-translation-backups/ and
checks it: both English files, and both lists in every language the service's project lists, in every locale of the
last complete backup (one listed in RETIRED_LOCALES left out) and in every locale this download brought. A complete
backup gets a BACKUP_COMPLETE file and prints `BACKUP COMPLETE: <folder>, <n> locales`, exit 0; anything else exits 2
and writes no such file.
"""
import datetime
import os
import shutil
import stat
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)

import report_output  # noqa: E402
import service_tx  # noqa: E402
import translation_sync  # noqa: E402
from translation_sync import Stop  # noqa: E402

ROOT = "dash-translation-backups"
FOLDER_FORMAT = "%Y-%m-%d-%H%M%S"  # the name of each backup folder
MARKER = "BACKUP_COMPLETE"
RETIRED = "RETIRED_LOCALES"
FILES = [service_tx.FILES[r][0] for r in service_tx.RESOURCES]


def mode(path, follow=True):
    """The st_mode of `path`, or None when nothing is there. Any other error (no permission, an I/O error) raises
    OSError: a lookup that failed must not read as an absent file and leave a locale out of the check."""
    try:
        return os.stat(path, follow_symlinks=follow).st_mode
    except (FileNotFoundError, NotADirectoryError):
        return None


def is_dir(path, follow=True):
    found = mode(path, follow)
    return found is not None and stat.S_ISDIR(found)


def folder_locales(folder):
    """The locale codes of the .lproj folders in `folder`."""
    return {name[:-len(".lproj")] for name in os.listdir(folder)
            if name.endswith(".lproj") and is_dir(os.path.join(folder, name))}


def is_backup_name(name):
    """A name backup() gives its folder: FOLDER_FORMAT exactly as strftime writes it."""
    try:
        return datetime.datetime.strptime(name, FOLDER_FORMAT).strftime(FOLDER_FORMAT) == name
    except ValueError:
        return False


def last_complete(root):
    """The newest backup folder of `root` (by its timestamp name) that holds MARKER, else None. Only entries named like
    a backup folder are looked at, so another folder in `root` (the root of a volume holds system folders nobody may
    search) is left alone. A folder inside `root` reached through a link is skipped; `root` itself may be a link. A
    listing, or a lookup of a backup folder, that fails raises OSError."""
    for name in sorted((n for n in os.listdir(root) if is_backup_name(n)), reverse=True):
        path = os.path.join(root, name)
        if is_dir(path, follow=False):
            marker = mode(os.path.join(path, MARKER))
            if marker is not None and stat.S_ISREG(marker):
                return path
    return None


def read_retired(root):
    try:
        with open(os.path.join(root, RETIRED), encoding="utf-8") as f:
            return [line.strip() for line in f if line.strip()]
    except FileNotFoundError:
        return []


def backup():
    service_tx.check_host()
    if shutil.which("tx") is None:
        raise Stop("tx not found on PATH")
    repo = translation_sync.checkout_root()
    root = os.path.join(os.path.expanduser("~"), ROOT)
    os.makedirs(root, exist_ok=True)
    previous = last_complete(root)
    retired = read_retired(root)
    shipped = translation_sync.shipped_locales(repo)
    rc = service_tx.transifexrc()  # read once: the inventory and the downloads ask the same service
    try:
        service = set(translation_sync.service_call(service_tx.service_locales, rc))
    except service_tx.ServiceError as e:
        raise Stop(str(e))
    folder = os.path.join(root, datetime.datetime.now().strftime(FOLDER_FORMAT))
    os.mkdir(folder)  # a new, empty folder: no file of an earlier run can pass the check
    report_output.write(sys.stdout, "backup folder: %s\n" % folder)
    downloaded = translation_sync.service_call(service_tx.download_backup, folder, rc)

    got = folder_locales(folder)
    expected = {service_tx.SOURCE_LANG} | service | got
    if previous is not None:
        expected |= folder_locales(previous) - set(retired)
    missing = ["%s.lproj/%s" % (l, f) for l in sorted(expected) for f in FILES
               if not os.path.isfile(os.path.join(folder, l + ".lproj", f))
               or os.path.getsize(os.path.join(folder, l + ".lproj", f)) == 0]
    local_only = sorted(set(shipped) - service - {service_tx.SOURCE_LANG})
    if local_only:
        report_output.write(sys.stdout, "LOCAL ONLY: %s\n" % " ".join(local_only))
    if missing or not downloaded:
        report_output.write(sys.stdout, "BACKUP INCOMPLETE: %s\n"
                            % (" ".join(missing) if missing else "a tx download failed"))
        return 2
    # A retired locale this backup holds again is retired no more: rewritten before the marker, so a stop between
    # the two leaves no complete backup that still trusts the old list.
    # Each file is created new under a name nobody else can have prepared (a link there would be written through).
    if retired:
        fd, staged = tempfile.mkstemp(prefix=RETIRED + ".", dir=root)
        try:
            with os.fdopen(fd, "w", encoding="utf-8") as f:
                f.write("".join(l + "\n" for l in retired if l not in got))
            os.replace(staged, os.path.join(root, RETIRED))
        except BaseException:
            os.unlink(staged)
            raise
    os.close(os.open(os.path.join(folder, MARKER), os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o644))
    report_output.write(sys.stdout, "BACKUP COMPLETE: %s, %d locales\n"
                        % (folder, len(got - {service_tx.SOURCE_LANG})))
    return 0


def main(argv):
    if argv in (["-h"], ["--help"]):
        report_output.write(sys.stdout, __doc__)
        return 0
    try:
        if argv:
            raise Stop("usage: python3 scripts/localization/backup_service.py")
        return backup()
    except Stop as e:
        message = str(e)
    except service_tx.HostOverride:
        message = "TX_HOSTNAME is set: unset it"
    except Exception as e:  # a local error (a folder that cannot be listed or written): no traceback
        message = "%s: %s" % (type(e).__name__, e)
    report_output.write(sys.stderr, "error: %s\n" % " ".join(message.split()))
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
