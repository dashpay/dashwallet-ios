"""Tests for catalog_io.publish_file / publish_text: the one way a tool puts a file into the checkout
(the Catalog by the sync phase, the key map, the plural-fidelity fixture).

Run from the repository root:

    python3 -m unittest discover -s scripts/localization/tests -p 'test_*.py'

Contract: publish_file(path, staged, want, watched) puts the finished file `staged` at `path` only over
the bytes `want` (None: `path` must not exist) and only while every file in `watched` still holds the
bytes the caller read. It never replaces bytes it did not verify: a save that lands at any moment of
the publication stays (at `path`, or in a conflict file the error names) and CatalogIOError is raised.
publish_text(path, text, expect) stages `text` and publishes it with want=expect[path].
No staging or moved-aside file is left behind.
"""
import ast
import json
import os
import shutil
import sys
import tempfile
import unittest
from unittest import mock

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.dirname(HERE))

import catalog_io  # noqa: E402


class PublishTextTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="catalog-io-test-")
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.source = os.path.join(self.tmp, "Localizable.xcstrings")
        self.out = os.path.join(self.tmp, "map.json")
        for path, text in ((self.source, b"source v1"), (self.out, b"old map")):
            with open(path, "wb") as f:
                f.write(text)

    def read(self, path):
        with open(path, "rb") as f:
            return f.read()

    def test_writes_while_every_read_file_is_unchanged(self):
        catalog_io.publish_text(self.out, "new map\n", {self.source: b"source v1", self.out: b"old map"})
        self.assertEqual(self.read(self.out), b"new map\n")
        self.assertEqual(sorted(os.listdir(self.tmp)), ["Localizable.xcstrings", "map.json"])

    def test_a_source_saved_after_it_was_read_refuses_the_write(self):
        with open(self.source, "wb") as f:
            f.write(b"source v2")
        with self.assertRaises(catalog_io.CatalogIOError) as cm:
            catalog_io.publish_text(self.out, "new map\n", {self.source: b"source v1", self.out: b"old map"})
        self.assertIn(self.source, str(cm.exception))
        self.assertEqual(self.read(self.out), b"old map")
        self.assertEqual(sorted(os.listdir(self.tmp)), ["Localizable.xcstrings", "map.json"])

    def test_an_edit_of_the_target_itself_is_not_overwritten(self):
        with open(self.out, "wb") as f:
            f.write(b"hand-edited map")
        with self.assertRaises(catalog_io.CatalogIOError):
            catalog_io.publish_text(self.out, "new map\n", {self.out: b"old map"})
        self.assertEqual(self.read(self.out), b"hand-edited map")

    def test_a_file_that_appeared_after_it_was_read_as_absent_refuses_the_write(self):
        fresh = os.path.join(self.tmp, "fresh.json")
        with open(fresh, "wb") as f:
            f.write(b"someone else's")
        with self.assertRaises(catalog_io.CatalogIOError):
            catalog_io.publish_text(fresh, "mine\n", {fresh: None})
        self.assertEqual(self.read(fresh), b"someone else's")

    def test_read_bytes_is_none_for_a_missing_file(self):
        self.assertIsNone(catalog_io.read_bytes(os.path.join(self.tmp, "missing")))
        self.assertEqual(catalog_io.read_bytes(self.source), b"source v1")

    def without_its_aside(self, call, when=lambda *a: True):
        """os.<call> that, after it ran on the target's moved-aside file, removes that file as another program would."""
        real = getattr(os, call)

        def wrapped(src, dst, **kw):
            real(src, dst, **kw)
            aside = next((n for n in (src, dst) if n.endswith(".aside")), None)
            if aside and when(src, dst):
                os.remove(aside)
        return mock.patch.object(catalog_io.os, call, wrapped)

    def test_a_moved_aside_file_that_is_gone_before_the_check_is_stated(self):  # AC-06b
        with self.without_its_aside("rename"), self.assertRaises(catalog_io.CatalogIOError) as cm:
            catalog_io.publish_text(self.out, "new map\n", {self.out: b"old map"})
        self.assertFalse(os.path.exists(self.out))
        self.assertIn("%s is missing, and " % self.out, cm.exception.state)
        self.assertIn(", the file it was moved to while it was published, is gone", cm.exception.state)
        self.assertEqual((cm.exception.todo, cm.exception.changed), ("restore %s" % self.out, False))
        self.assertNotIn("left as it is", str(cm.exception))

    def test_a_moved_aside_file_gone_under_a_newer_save_says_the_save_is_there(self):
        def saved(src, dst):
            with open(self.out, "wb") as f:
                f.write(b"newer")
            return True
        with self.without_its_aside("rename", saved), self.assertRaises(catalog_io.CatalogIOError) as cm:
            catalog_io.publish_text(self.out, "new map\n", {self.out: b"old map"})
        self.assertEqual(self.read(self.out), b"newer")
        self.assertIn("%s holds another program's save, and " % self.out, cm.exception.state)
        self.assertEqual(cm.exception.todo, "check %s" % self.out)

    def test_a_moved_aside_file_gone_at_the_put_back_is_stated(self):
        real_link = os.link

        def link(src, dst, **kw):
            if dst == self.out and not src.endswith(".aside"):
                raise OSError(28, "No space left")
            if src.endswith(".aside"):
                os.remove(src)
            return real_link(src, dst, **kw)
        with mock.patch.object(catalog_io.os, "link", link), self.assertRaises(catalog_io.CatalogIOError) as cm:
            catalog_io.publish_text(self.out, "new map\n", {self.out: b"old map"})
        self.assertIn("%s is missing, and " % self.out, cm.exception.state)
        self.assertNotIn("move ", str(cm.exception))
        self.assertTrue(cm.exception.state.startswith("[Errno 28] No space left; "), cm.exception.state)  # R135

    def test_a_moved_aside_file_gone_after_the_link_claims_no_write(self):
        real_link = os.link

        def link(src, dst, **kw):
            real_link(src, dst, **kw)
            if dst == self.out:
                for name in os.listdir(self.tmp):
                    if name.endswith(".aside"):
                        os.remove(os.path.join(self.tmp, name))
        with mock.patch.object(catalog_io.os, "link", link):
            catalog_io.publish_text(self.out, "new map\n", {self.out: b"old map"})
        self.assertEqual(self.read(self.out), b"new map\n")

    def test_a_written_moved_aside_file_gone_before_it_is_kept_claims_no_file(self):
        real_link = os.link

        def link(src, dst, **kw):
            if ".conflict-" in dst:
                os.remove(src)
            real_link(src, dst, **kw)
            if dst == self.out:
                for name in os.listdir(self.tmp):
                    if name.endswith(".aside"):
                        with open(os.path.join(self.tmp, name), "ab") as f:
                            f.write(b"meanwhile")
        with mock.patch.object(catalog_io.os, "link", link), self.assertRaises(catalog_io.CatalogIOError) as cm:
            catalog_io.publish_text(self.out, "new map\n", {self.out: b"old map"})
        self.assertIn("a write into %s made while it was published was in " % self.out, cm.exception.state)
        self.assertTrue(cm.exception.state.endswith(", which is gone"), cm.exception.state)
        self.assertEqual((cm.exception.todo, cm.exception.left), ("check %s" % self.out, None))

    def test_a_moved_aside_file_gone_under_a_save_made_before_the_link_claims_no_write(self):
        real_link = os.link

        def link(src, dst, **kw):
            if src.endswith(".aside"):
                os.remove(src)
                raise FileExistsError(17, "File exists")
            if dst == self.out:
                with open(self.out, "wb") as f:
                    f.write(b"newer")
            return real_link(src, dst, **kw)
        with mock.patch.object(catalog_io.os, "link", link), self.assertRaises(catalog_io.CatalogIOError) as cm:
            catalog_io.publish_text(self.out, "new map\n", {self.out: b"old map"})
        self.assertTrue(cm.exception.changed)
        self.assertEqual((self.read(self.out), cm.exception.todo), (b"newer", None))

    def test_a_file_that_was_never_moved_stays_untouched_when_its_aside_is_gone(self):
        def rename(src, dst):
            os.remove(dst)
            raise OSError(5, "I/O error")
        with mock.patch.object(catalog_io.os, "rename", rename), self.assertRaises(OSError) as cm:
            catalog_io.publish_text(self.out, "new map\n", {self.out: b"old map"})
        self.assertEqual((cm.exception.errno, self.read(self.out)), (5, b"old map"))


class PublishWindowTest(unittest.TestCase):
    """UU1: a save landing inside the publication itself is never replaced."""

    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="catalog-io-window-")
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.path = os.path.join(self.tmp, "Localizable.xcstrings")
        with open(self.path, "wb") as f:
            f.write(b"as read")
        os.chmod(self.path, 0o640)

    def read(self, path):
        with open(path, "rb") as f:
            return f.read()

    def others(self):
        return sorted(n for n in os.listdir(self.tmp) if n != "Localizable.xcstrings")

    def test_publishes_over_the_verified_bytes_and_keeps_the_mode(self):
        catalog_io.publish_text(self.path, "result", {self.path: b"as read"})
        self.assertEqual(self.read(self.path), b"result")
        self.assertEqual(os.stat(self.path).st_mode & 0o777, 0o640)
        self.assertEqual(self.others(), [])

    def test_an_editor_save_between_the_move_and_the_link_stays(self):
        # An atomic save (what Xcode does) creates a new file at the path while it is moved aside.
        real_rename = os.rename

        def rename_then_save(src, dst):
            real_rename(src, dst)
            if src == self.path:
                with open(self.path, "wb") as f:
                    f.write(b"saved in the window")
        with mock.patch.object(catalog_io.os, "rename", rename_then_save):
            with self.assertRaises(catalog_io.CatalogIOError) as cm:
                catalog_io.publish_text(self.path, "result", {self.path: b"as read"})
        self.assertIn(self.path, str(cm.exception))
        self.assertEqual(self.read(self.path), b"saved in the window")
        self.assertEqual(self.others(), [])

    def test_a_write_into_the_moved_aside_file_is_kept_as_a_conflict_file(self):
        # A writer holding the file open writes into the moved-aside file after it was verified.
        handle = open(self.path, "r+b")
        self.addCleanup(handle.close)
        real_link = os.link

        def write_then_link(src, dst, **kw):
            if dst == self.path:
                handle.seek(0)
                handle.write(b"written in the window")
                handle.flush()
            return real_link(src, dst, **kw)
        with mock.patch.object(catalog_io.os, "link", write_then_link):
            with self.assertRaises(catalog_io.CatalogIOError) as cm:
                catalog_io.publish_text(self.path, "result", {self.path: b"as read"})
        conflicts = [n for n in self.others() if ".conflict-" in n]
        self.assertEqual(len(conflicts), 1, self.others())
        self.assertIn(conflicts[0], str(cm.exception))
        self.assertEqual(self.read(os.path.join(self.tmp, conflicts[0])), b"written in the window")
        self.assertEqual(self.others(), conflicts)

    def test_a_save_between_the_check_and_the_move_stays(self):
        # The live file is verified only after it was moved aside, so no check-to-replace window remains.
        real_rename = os.rename

        def save_then_rename(src, dst):
            if src == self.path:
                with open(self.path, "wb") as f:
                    f.write(b"saved just before the move")
            real_rename(src, dst)
        with mock.patch.object(catalog_io.os, "rename", save_then_rename):
            with self.assertRaises(catalog_io.CatalogIOError):
                catalog_io.publish_text(self.path, "result", {self.path: b"as read"})
        self.assertEqual(self.read(self.path), b"saved just before the move")
        self.assertEqual(self.others(), [])

    def test_a_file_created_while_an_absent_target_is_published_stays(self):
        fresh = os.path.join(self.tmp, "fresh.json")
        real_link = os.link

        def create_then_link(src, dst, **kw):
            if dst == fresh:
                with open(fresh, "wb") as f:
                    f.write(b"someone else's")
            return real_link(src, dst, **kw)
        with mock.patch.object(catalog_io.os, "link", create_then_link):
            with self.assertRaises(catalog_io.CatalogIOError):
                catalog_io.publish_text(fresh, "mine", {fresh: None})
        self.assertEqual(self.read(fresh), b"someone else's")

    def assert_back_and_clean(self):
        self.assertEqual(self.read(self.path), b"as read")
        self.assertEqual(os.stat(self.path).st_mode & 0o777, 0o640)
        self.assertEqual(self.others(), [])

    def test_a_failing_link_puts_the_file_back(self):
        # VV1: a filesystem error after the move must not leave the path missing
        real_link = os.link

        def failing_link(src, dst, **kw):
            if dst == self.path and not src.endswith(".aside"):
                raise PermissionError(1, "Operation not permitted")
            return real_link(src, dst, **kw)
        with mock.patch.object(catalog_io.os, "link", failing_link):
            with self.assertRaises(PermissionError):
                catalog_io.publish_text(self.path, "result", {self.path: b"as read"})
        self.assert_back_and_clean()

    def test_an_interrupt_during_the_check_puts_the_file_back(self):
        real_read = catalog_io.read_bytes

        def interrupted(path):
            if path.endswith(".aside"):
                raise KeyboardInterrupt
            return real_read(path)
        with mock.patch.object(catalog_io, "read_bytes", interrupted):
            with self.assertRaises(KeyboardInterrupt):
                catalog_io.publish_text(self.path, "result", {self.path: b"as read"})
        self.assert_back_and_clean()

    def test_an_interrupt_right_after_the_move_puts_the_file_back(self):
        # WW1: the rename finished, then Ctrl-C arrived before the next statement
        real_rename = os.rename

        def rename_then_interrupt(src, dst):
            real_rename(src, dst)
            if src == self.path:
                raise KeyboardInterrupt
        with mock.patch.object(catalog_io.os, "rename", rename_then_interrupt):
            with self.assertRaises(KeyboardInterrupt):
                catalog_io.publish_text(self.path, "result", {self.path: b"as read"})
        self.assert_back_and_clean()

    def test_a_filesystem_without_hard_links_refuses_before_the_move(self):
        # WW2: every link fails (exFAT, some network shares); the file must never be moved
        with mock.patch.object(catalog_io.os, "link", side_effect=OSError(45, "Operation not supported")), \
                mock.patch.object(catalog_io.os, "rename", side_effect=AssertionError("moved")):
            with self.assertRaises(catalog_io.CatalogIOError) as cm:
                catalog_io.publish_text(self.path, "result", {self.path: b"as read"})
        self.assertIn("hard link", str(cm.exception))
        self.assert_back_and_clean()

    def test_a_staged_file_that_cannot_be_removed_keeps_the_error_that_stopped_the_publish(self):
        with open(self.path, "wb") as f:
            f.write(b"saved meanwhile")
        real_remove = os.remove

        def remove(name):
            if os.path.basename(name).startswith(".Localizable.xcstrings."):
                raise PermissionError(13, "Permission denied", name)
            return real_remove(name)
        with mock.patch.object(catalog_io.os, "remove", remove):
            with self.assertRaises(catalog_io.CatalogIOError) as cm:
                catalog_io.publish_text(self.path, "result", {self.path: b"as read"})
        self.assertIn("changed on disk since it was read", str(cm.exception))
        self.assertEqual(self.read(self.path), b"saved meanwhile")

    def test_a_staged_file_left_before_the_link_is_named_with_the_error(self):
        with open(self.path, "wb") as f:
            f.write(b"saved meanwhile")
        real_remove, refused = os.remove, []

        def remove(name):
            if not refused:
                refused.append(name)
                raise PermissionError(13, "Permission denied", name)
            return real_remove(name)
        with mock.patch.object(catalog_io.os, "remove", remove):
            with self.assertRaises(catalog_io.CatalogIOError) as cm:
                catalog_io.publish_text(self.path, "result", {self.path: b"as read"})
        error = cm.exception
        self.assertEqual((error.staged, error.todo, error.changed), (refused[0], "delete " + refused[0], True))
        self.assertIn("changed on disk since it was read", error.state)
        self.assertEqual(self.read(refused[0]), b"result")

    def test_publish_text_keeps_a_staged_file_named_beside_another_file(self):
        real_remove, refused = os.remove, []

        def remove(name):
            if name.endswith(".aside") or not name.endswith(".link") and not refused:
                if not name.endswith(".aside"):
                    refused.append(name)
                raise PermissionError(13, "Permission denied", name)
            return real_remove(name)
        with mock.patch.object(catalog_io.os, "remove", remove):
            with self.assertRaises(catalog_io.CatalogIOError) as cm:
                catalog_io.publish_text(self.path, "result", {self.path: b"as read"})
        self.assertTrue(cm.exception.left.endswith(".aside"))
        self.assertEqual(cm.exception.staged, refused[0])
        self.assertTrue(os.path.exists(refused[0]))

    def test_a_text_that_cannot_be_written_leaves_no_file(self):
        with self.assertRaises(UnicodeEncodeError):
            catalog_io.publish_text(self.path, "\ud800", {self.path: b"as read"})
        self.assert_back_and_clean()

    def test_a_moved_aside_file_that_cannot_be_examined_is_put_back(self):
        real_stat, real_rename, moved = os.stat, os.rename, []

        def rename(src, dst):
            real_rename(src, dst)
            moved.append(dst)
            raise OSError(5, "I/O error")

        def stat(name, *args, **kw):
            if moved and name == moved[0]:
                raise OSError(5, "I/O error", name)
            return real_stat(name, *args, **kw)
        with mock.patch.object(catalog_io.os, "rename", rename), mock.patch.object(catalog_io.os, "stat", stat):
            with self.assertRaises(OSError):
                catalog_io.publish_text(self.path, "result", {self.path: b"as read"})
        self.assert_back_and_clean()

    def test_a_rename_that_did_not_happen_moves_nothing_back(self):
        real_stat = os.stat
        for error in (PermissionError(1, "Operation not permitted"), FileNotFoundError(2, "No such file")):
            for broken in (False, True):
                with self.subTest(error=error, broken=broken):
                    def rename(src, dst):
                        raise error

                    def stat(name, *args, **kw):
                        if str(name).endswith(".aside") and real_stat(name).st_size == 0 and stat.armed:
                            raise OSError(5, "I/O error", name)
                        stat.armed = broken and (stat.armed or str(name).endswith(".aside"))
                        return real_stat(name, *args, **kw)
                    stat.armed = False
                    with mock.patch.object(catalog_io.os, "rename", rename), \
                            mock.patch.object(catalog_io.os, "stat", stat):
                        with self.assertRaises((OSError, catalog_io.CatalogIOError)) as cm:
                            catalog_io.publish_text(self.path, "result", {self.path: b"as read"})
                    self.assertIsNone(getattr(cm.exception, "conflict", None))
                    if not broken:  # the empty file it made, identified by its inode, is removed
                        self.assert_back_and_clean()
                        continue
                    # R135: an empty file that cannot be identified may be the old file emptied; it is kept and named
                    aside = cm.exception.left
                    self.assertEqual(self.others(), [os.path.basename(aside)])
                    self.assertEqual(self.read(self.path), b"as read")
                    self.assertEqual(cm.exception.todo, "compare %s with %s, keep what is needed, delete %s"
                                     % (aside, self.path, aside))
                    os.remove(aside)

    def test_a_folder_closed_as_the_file_is_moved_aside_is_compared(self):  # a real fault
        folder, real = os.path.dirname(self.path), os.rename

        def rename(src, dst):
            os.chmod(folder, 0)
            return real(src, dst)
        self.addCleanup(os.chmod, folder, 0o700)
        with mock.patch.object(catalog_io.os, "rename", rename):
            with self.assertRaises(catalog_io.CatalogIOError) as cm:
                catalog_io.publish_text(self.path, "result", {self.path: b"as read"})
        os.chmod(folder, 0o700)
        self.assertEqual(self.read(self.path), b"as read")
        (aside,) = [os.path.join(folder, n) for n in os.listdir(folder) if n.endswith(".aside")]
        self.assertIn("compare %s with %s, keep what is needed, delete %s" % (aside, self.path, aside),
                      cm.exception.todo)
        self.assertNotIn("move ", cm.exception.todo)

    def test_a_conflict_file_stays_when_its_moved_aside_file_is_gone(self):
        real_remove, real_rename = os.remove, os.rename

        def remove(name):
            if name.endswith(".aside"):  # another program moves it away as the removal fails
                real_rename(name, os.path.join(self.tmp, "moved away"))
                raise PermissionError(13, "Permission denied", name)
            return real_remove(name)
        real_link = os.link

        def link(src, dst):
            real_link(src, dst)
            if dst == self.path:  # the write lands after the link, before the final comparison
                aside = [n for n in os.listdir(self.tmp) if n.endswith(".aside")][0]
                with open(os.path.join(self.tmp, aside), "ab") as f:
                    f.write(b", then written")
        with mock.patch.object(catalog_io.os, "link", link), mock.patch.object(catalog_io.os, "remove", remove):
            with self.assertRaises(catalog_io.CatalogIOError) as cm:
                catalog_io.publish_text(self.path, "result", {self.path: b"as read"})
        self.assertEqual(self.read(cm.exception.conflict), b"as read, then written")
        self.assertEqual(cm.exception.todo, "merge %s into %s" % (cm.exception.conflict, self.path))

    def test_a_watched_file_that_is_missing_names_its_moved_aside_file(self):
        other = os.path.join(self.tmp, "other")
        aside = os.path.join(self.tmp, ".other.abc.aside")
        with open(aside, "wb") as f:
            f.write(b"other")
        with self.assertRaises(catalog_io.CatalogIOError) as cm:
            catalog_io.publish_text(self.path, "result", {self.path: b"as read", other: b"other"})
        self.assertIn(aside, str(cm.exception))

    def test_a_probe_link_that_cannot_be_removed_keeps_the_hard_link_error(self):
        real_link, real_remove = os.link, os.remove

        def link(src, dst, **kw):
            real_link(src, dst, **kw)
            raise OSError(45, "Operation not supported")

        def remove(name):
            if name.endswith(".link"):
                raise PermissionError(13, "Permission denied", name)
            return real_remove(name)
        with mock.patch.object(catalog_io.os, "link", link), mock.patch.object(catalog_io.os, "remove", remove):
            with self.assertRaises(catalog_io.CatalogIOError) as cm:
                catalog_io.publish_text(self.path, "result", {self.path: b"as read"})
        self.assertIn("hard link", str(cm.exception))
        self.assertEqual(self.read(self.path), b"as read")

    def test_a_probe_link_that_cannot_be_removed_stops_the_publish_before_the_move(self):
        real_remove = os.remove

        def remove(name):
            if name.endswith(".link"):
                raise PermissionError(13, "Permission denied", name)
            return real_remove(name)
        with mock.patch.object(catalog_io.os, "remove", remove), \
                mock.patch.object(catalog_io.os, "rename", side_effect=AssertionError("moved")):
            with self.assertRaises(catalog_io.CatalogIOError) as cm:
                catalog_io.publish_text(self.path, "result", {self.path: b"as read"})
        self.assertEqual(self.read(self.path), b"as read")
        probe = cm.exception.left
        self.assertTrue(probe.endswith(".link") and os.path.exists(probe), probe)
        self.assertEqual(cm.exception.state, "%s, staged for %s, could not be removed ([Errno 13] Permission denied)"
                         % (probe, self.path))
        self.assertEqual(cm.exception.todo, "delete %s" % probe)

    def test_a_staged_file_that_cannot_be_removed_after_the_publish_fails_it(self):
        real_remove = os.remove

        def remove(name):
            base = os.path.basename(name)
            if base.startswith(".Localizable.xcstrings.") and not base.endswith((".link", ".aside")):
                raise PermissionError(13, "Permission denied", name)
            return real_remove(name)
        for expect in ({self.path: b"as read"}, {self.path + ".new": None}):
            target = next(iter(expect))
            with self.subTest(target=target), mock.patch.object(catalog_io.os, "remove", remove):
                with self.assertRaises(catalog_io.CatalogIOError) as cm:
                    catalog_io.publish_text(target, "result", expect)
            staged = cm.exception.left
            self.assertTrue(os.path.basename(staged).startswith("." + os.path.basename(target) + "."), staged)
            self.assertTrue(os.path.exists(staged))
            self.assertEqual(cm.exception.state, "%s, staged for %s, could not be removed ([Errno 13] Permission "
                                                 "denied)" % (staged, target))
            self.assertEqual(cm.exception.todo, "delete %s" % staged)
            self.assertEqual(self.read(target), b"result")
            real_remove(staged)

    def test_a_staged_file_another_program_removed_after_the_publish_does_not_fail_it(self):
        real_remove = os.remove

        def remove(name):
            base = os.path.basename(name)
            if base.startswith(".Localizable.xcstrings.") and not base.endswith((".link", ".aside")):
                real_remove(name)  # another program removed it first
            return real_remove(name)
        with mock.patch.object(catalog_io.os, "remove", remove):
            catalog_io.publish_text(self.path, "result", {self.path: b"as read"})
        self.assertEqual(self.read(self.path), b"result")

    def test_a_conflict_file_never_replaces_another_made_in_the_same_second(self):
        taken = self.path + ".conflict-20261128-120000"
        with open(taken, "wb") as f:
            f.write(b"first write")
        aside = self.path + ".x.aside"
        with open(aside, "wb") as f:
            f.write(b"second write")
        with mock.patch.object(catalog_io.time, "strftime", return_value="20261128-120000"):
            conflict = catalog_io._keep_as_conflict(self.path, aside)
        self.assertEqual(conflict, taken + "-2")
        self.assertEqual(self.read(taken), b"first write")
        self.assertEqual(self.read(conflict), b"second write")
        self.assertFalse(os.path.exists(aside))

    def test_a_moved_aside_file_that_cannot_be_removed_keeps_the_error_that_stopped_the_publish(self):
        real_link, real_remove = os.link, os.remove

        def link(src, dst, **kw):
            if dst == self.path and src.endswith(".aside"):
                real_link(src, dst, **kw)  # the put-back links the old file back
                return
            if dst == self.path:
                raise OSError(5, "Input/output error")
            return real_link(src, dst, **kw)

        def remove(name):
            if name.endswith(".aside"):
                raise PermissionError(13, "Permission denied", name)
            return real_remove(name)
        with mock.patch.object(catalog_io.os, "link", link), mock.patch.object(catalog_io.os, "remove", remove):
            with self.assertRaises(catalog_io.CatalogIOError) as cm:
                catalog_io.publish_text(self.path, "result", {self.path: b"as read"})
        self.assertEqual(self.read(self.path), b"as read")
        aside = cm.exception.left
        self.assertTrue(aside.endswith(".aside") and os.path.exists(aside), aside)
        self.assertEqual(cm.exception.state, "[Errno 5] Input/output error; %s, moved aside from %s, could not be "
                                             "removed ([Errno 13] Permission denied)" % (aside, self.path))
        self.assertEqual(cm.exception.todo, "delete %s" % aside)

    def test_a_moved_aside_file_that_cannot_be_removed_after_the_publication_fails_it(self):
        real_remove = os.remove

        def remove(name):
            if name.endswith(".aside"):
                raise PermissionError(13, "Permission denied", name)
            return real_remove(name)
        with mock.patch.object(catalog_io.os, "remove", remove):
            with self.assertRaises(catalog_io.CatalogIOError) as cm:
                catalog_io.publish_text(self.path, "result", {self.path: b"as read"})
        self.assertEqual(self.read(self.path), b"result")
        aside = cm.exception.left
        self.assertEqual(self.read(aside), b"as read")
        self.assertEqual(cm.exception.state, "%s, moved aside from %s, could not be removed ([Errno 13] Permission "
                                             "denied)" % (aside, self.path))
        self.assertEqual(cm.exception.todo, "delete %s" % aside)

    def test_a_moved_aside_file_a_newer_save_replaces_that_cannot_be_removed_is_named(self):
        real_link, real_remove = os.link, os.remove

        def link(src, dst, **kw):
            if dst == self.path and not src.endswith(".aside"):
                with open(dst, "wb") as f:  # an editor saves while the old file is aside
                    f.write(b"newer")
            return real_link(src, dst, **kw)

        def remove(name):
            if name.endswith(".aside"):
                raise PermissionError(13, "Permission denied", name)
            return real_remove(name)
        with mock.patch.object(catalog_io.os, "link", link), mock.patch.object(catalog_io.os, "remove", remove):
            with self.assertRaises(catalog_io.CatalogIOError) as cm:
                catalog_io.publish_text(self.path, "result", {self.path: b"as read"})
        self.assertEqual(self.read(self.path), b"newer")
        aside = cm.exception.left
        self.assertEqual(self.read(aside), b"as read")
        self.assertEqual(cm.exception.state, "%s was saved while it was published; it was left as it is and the "
                                             "result was not written; %s, moved aside from %s, could not be removed "
                                             "([Errno 13] Permission denied)" % (self.path, aside, self.path))

    def staged_removal_fails(self):
        """os.remove that fails for the publish's staged file (not its probe or moved-aside file)."""
        real_remove = os.remove

        def remove(name):
            base = os.path.basename(name)
            if base.startswith(".Localizable.xcstrings.") and not base.endswith((".link", ".aside")):
                raise PermissionError(13, "Permission denied", name)
            return real_remove(name)
        return mock.patch.object(catalog_io.os, "remove", remove)

    def test_a_staged_file_left_after_a_kept_write_is_named_with_the_conflict(self):
        handle = open(self.path, "r+b")
        self.addCleanup(handle.close)
        real_link = os.link

        def write_then_link(src, dst, **kw):
            if dst == self.path:
                handle.seek(0)
                handle.write(b"written in the window")
                handle.flush()
            return real_link(src, dst, **kw)
        with mock.patch.object(catalog_io.os, "link", write_then_link), self.staged_removal_fails():
            with self.assertRaises(catalog_io.CatalogIOError) as cm:
                catalog_io.publish_text(self.path, "result", {self.path: b"as read"})
        e = cm.exception
        self.assertEqual(self.read(self.path), b"result")
        self.assertTrue(e.conflict and os.path.exists(e.conflict), e.conflict)
        self.assertTrue(e.staged and os.path.exists(e.staged), e.staged)
        self.assertEqual(os.stat(e.staged).st_ino, os.stat(self.path).st_ino)  # a second name of the result
        self.assertEqual(e.state, "%s was written while it was published; that write is kept in %s; %s, staged for %s, "
                                  "could not be removed ([Errno 13] Permission denied)"
                         % (self.path, e.conflict, e.staged, self.path))
        self.assertEqual(e.todo, "merge %s into %s, delete %s" % (e.conflict, self.path, e.staged))

    def test_a_staged_file_left_with_a_moved_aside_file_is_named_with_it(self):
        real_remove = os.remove

        def remove(name):
            if os.path.basename(name).startswith(".Localizable.xcstrings.") and not name.endswith(".link"):
                raise PermissionError(13, "Permission denied", name)
            return real_remove(name)
        with mock.patch.object(catalog_io.os, "remove", remove):
            with self.assertRaises(catalog_io.CatalogIOError) as cm:
                catalog_io.publish_text(self.path, "result", {self.path: b"as read"})
        e = cm.exception
        self.assertEqual(self.read(self.path), b"result")
        self.assertEqual(self.read(e.left), b"as read")
        self.assertTrue(e.staged and os.path.exists(e.staged), e.staged)
        self.assertEqual(e.state, "%s, moved aside from %s, could not be removed ([Errno 13] Permission denied); %s, "
                                  "staged for %s, could not be removed ([Errno 13] Permission denied)"
                         % (e.left, self.path, e.staged, self.path))
        self.assertEqual(e.todo, "delete %s, delete %s" % (e.left, e.staged))

    def test_a_conflict_file_never_replaces_a_file_another_program_creates_at_its_name(self):
        base = self.path + ".conflict-20261128-120000"
        aside = self.path + ".x.aside"
        with open(aside, "wb") as f:
            f.write(b"kept write")
        real_link, real_rename = os.link, os.rename

        def created_first(real):
            def call(src, dst, **kw):
                if dst == base and not os.path.exists(base):
                    with open(base, "wb") as f:  # another program, between any check and the create
                        f.write(b"another program's")
                return real(src, dst, **kw)
            return call
        with mock.patch.object(catalog_io.time, "strftime", return_value="20261128-120000"), \
                mock.patch.object(catalog_io.os, "link", created_first(real_link)), \
                mock.patch.object(catalog_io.os, "rename", created_first(real_rename)):
            conflict = catalog_io._keep_as_conflict(self.path, aside)
        self.assertEqual(self.read(base), b"another program's")
        self.assertEqual(conflict, base + "-2")
        self.assertEqual(self.read(conflict), b"kept write")
        self.assertFalse(os.path.exists(aside))

    def test_a_conflict_file_whose_moved_aside_file_cannot_be_removed_is_named_beside_it(self):
        aside = self.path + ".x.aside"
        with open(aside, "wb") as f:
            f.write(b"kept write")
        real_remove = os.remove

        def remove(name):
            if name == aside:
                raise PermissionError(13, "Permission denied", name)
            return real_remove(name)
        with mock.patch.object(catalog_io.os, "remove", remove):
            with self.assertRaises(catalog_io.CatalogIOError) as cm:
                catalog_io._keep_as_conflict(self.path, aside)
        conflict = cm.exception.conflict
        self.assertEqual(self.others(), sorted([os.path.basename(aside), os.path.basename(conflict)]))
        self.assertEqual(cm.exception.left, aside)
        self.assertEqual(cm.exception.state, "a write into %s made while it was published is in %s and could not be "
                                             "renamed ([Errno 13] Permission denied); %s is a second name of %s"
                         % (self.path, aside, conflict, aside))

    def test_a_put_back_that_cannot_link_names_the_moved_aside_file(self):
        real_link = os.link

        def links_fail_after_the_probe(src, dst, **kw):
            if dst == self.path:
                raise OSError(5, "Input/output error")
            return real_link(src, dst, **kw)
        with mock.patch.object(catalog_io.os, "link", links_fail_after_the_probe):
            with self.assertRaises(catalog_io.CatalogIOError) as cm:
                catalog_io.publish_text(self.path, "result", {self.path: b"as read"})
        aside = [n for n in self.others() if n.endswith(".aside")]
        self.assertEqual(len(aside), 1, self.others())
        self.assertIn(os.path.join(self.tmp, aside[0]), str(cm.exception))
        self.assertEqual(self.read(os.path.join(self.tmp, aside[0])), b"as read")

    def test_an_interrupt_sent_while_the_file_is_moved_aside_waits_for_the_publication(self):
        # XX1: a signal at any point between the move and the link is delivered only after the link
        import signal
        real_read = catalog_io.read_bytes

        def read_and_interrupt(path):
            if path.endswith(".aside"):
                os.kill(os.getpid(), signal.SIGINT)
            return real_read(path)
        with mock.patch.object(catalog_io, "read_bytes", read_and_interrupt):
            with self.assertRaises(KeyboardInterrupt):
                catalog_io.publish_text(self.path, "result", {self.path: b"as read"})
        self.assertEqual(self.read(self.path), b"result")
        self.assertEqual(self.others(), [])

    def test_a_signal_sent_at_the_callee_s_entry_waits_too(self):
        import signal
        real = catalog_io._move_aside_and_link

        def interrupted_at_entry(*args):
            os.kill(os.getpid(), signal.SIGINT)
            return real(*args)
        with mock.patch.object(catalog_io, "_move_aside_and_link", interrupted_at_entry):
            with self.assertRaises(KeyboardInterrupt):
                catalog_io.publish_text(self.path, "result", {self.path: b"as read"})
        self.assertEqual(self.read(self.path), b"result")
        self.assertEqual(self.others(), [])

    def test_a_conflict_file_that_cannot_be_renamed_names_the_moved_aside_file(self):
        handle = open(self.path, "r+b")
        self.addCleanup(handle.close)
        real_link = os.link

        def write_then_link(src, dst, **kw):
            if ".conflict-" in dst:
                raise OSError(5, "Input/output error")
            if dst == self.path:
                handle.seek(0)
                handle.write(b"written in the window")
                handle.flush()
            return real_link(src, dst, **kw)
        with mock.patch.object(catalog_io.os, "link", write_then_link):
            with self.assertRaises(catalog_io.CatalogIOError) as cm:
                catalog_io.publish_text(self.path, "result", {self.path: b"as read"})
        aside = [n for n in self.others() if n.endswith(".aside")]
        self.assertEqual(len(aside), 1, self.others())
        self.assertIn(os.path.join(self.tmp, aside[0]), str(cm.exception))
        self.assertEqual(self.read(os.path.join(self.tmp, aside[0])), b"written in the window")

    def test_an_empty_leftover_moved_aside_file_refuses_too(self):
        # It may be another run's, about to receive the old file; never remove it.
        leftover = os.path.join(self.tmp, ".Localizable.xcstrings.abc123.aside")
        with open(leftover, "wb"):
            pass
        with self.assertRaises(catalog_io.CatalogIOError) as cm:
            catalog_io.publish_text(self.path, "result", {self.path: b"as read"})
        self.assertIn(leftover, str(cm.exception))
        self.assertTrue(os.path.exists(leftover))
        self.assertEqual(self.read(self.path), b"as read")

    def test_an_interrupt_while_the_hold_starts_restores_the_mask(self):
        import signal
        before = signal.pthread_sigmask(signal.SIG_BLOCK, [])
        real = signal.pthread_sigmask
        calls = []

        def interrupted(how, mask):
            calls.append(how)
            result = real(how, mask)
            if how == signal.SIG_BLOCK and mask:
                raise KeyboardInterrupt
            return result
        with mock.patch.object(catalog_io.signal, "pthread_sigmask", interrupted):
            with self.assertRaises(KeyboardInterrupt):
                catalog_io.publish_text(self.path, "result", {self.path: b"as read"})
        self.assertEqual(signal.pthread_sigmask(signal.SIG_BLOCK, []), before)
        self.assert_back_and_clean()

    def test_a_leftover_moved_aside_file_refuses_and_is_named(self):
        # Bytes of an interrupted publication may be in it; nobody may publish past them.
        leftover = os.path.join(self.tmp, ".Localizable.xcstrings.abc123.aside")
        with open(leftover, "wb") as f:
            f.write(b"only copy")
        with self.assertRaises(catalog_io.CatalogIOError) as cm:
            catalog_io.publish_text(self.path, "result", {self.path: b"as read"})
        self.assertIn(leftover, str(cm.exception))
        self.assertEqual(self.read(self.path), b"as read")
        self.assertEqual(self.read(leftover), b"only copy")

    def test_a_changed_live_file_is_never_moved(self):
        # VV6: a mismatch found before the move leaves the path in place the whole time
        with open(self.path, "wb") as f:
            f.write(b"saved before")
        with mock.patch.object(catalog_io.os, "rename", side_effect=AssertionError("moved")):
            with self.assertRaises(catalog_io.CatalogIOError):
                catalog_io.publish_text(self.path, "result", {self.path: b"as read"})
        self.assertEqual(self.read(self.path), b"saved before")

    def test_a_path_removed_before_publication_is_the_tool_s_own_error(self):
        os.remove(self.path)
        with self.assertRaises(catalog_io.CatalogIOError):
            catalog_io.publish_text(self.path, "result", {self.path: b"as read"})
        self.assertEqual(self.others(), [])

    def test_a_write_into_the_aside_file_survives_an_editor_save_in_the_same_window(self):
        # VV3: both land between the move and the link; neither may be dropped
        handle = open(self.path, "r+b")
        self.addCleanup(handle.close)
        real_link = os.link

        def both_then_link(src, dst, **kw):
            if dst == self.path and not src.endswith(".aside"):
                handle.seek(0)
                handle.write(b"written in the window")
                handle.flush()
                with open(self.path, "wb") as f:
                    f.write(b"saved in the window")
            return real_link(src, dst, **kw)
        with mock.patch.object(catalog_io.os, "link", both_then_link):
            with self.assertRaises(catalog_io.CatalogIOError) as cm:
                catalog_io.publish_text(self.path, "result", {self.path: b"as read"})
        self.assertEqual(self.read(self.path), b"saved in the window")
        conflicts = [n for n in self.others() if ".conflict-" in n]
        self.assertEqual(len(conflicts), 1, self.others())
        self.assertIn(conflicts[0], str(cm.exception))
        self.assertEqual(self.read(os.path.join(self.tmp, conflicts[0])), b"written in the window")

    def unidentified_stat(self):
        """os.stat that fails for the moved-aside file after the call that made it."""
        real_stat = os.stat

        def stat(name, *args, **kw):
            if str(name).endswith(".aside") and stat.made:
                raise OSError(5, "Input/output error", name)
            stat.made = stat.made or str(name).endswith(".aside")
            return real_stat(name, *args, **kw)
        stat.made = False
        return mock.patch.object(catalog_io.os, "stat", stat)

    def test_an_emptied_moved_aside_file_that_cannot_be_identified_is_kept_and_named(self):  # R135, FF1
        real_link = os.link

        def link(src, dst, **kw):
            if dst == self.path:
                aside = [os.path.join(self.tmp, n) for n in self.others() if n.endswith(".aside")][0]
                with open(aside, "r+b") as f:  # a write through a handle opened earlier empties the old file
                    f.truncate()
                raise OSError(28, "No space left on device")
            return real_link(src, dst, **kw)
        with mock.patch.object(catalog_io.os, "link", link), self.unidentified_stat():
            with self.assertRaises(catalog_io.CatalogIOError) as cm:
                catalog_io.publish_text(self.path, "result", {self.path: b"as read"})
        e = cm.exception
        self.assertFalse(os.path.exists(self.path))
        self.assertTrue(e.left and e.left.endswith(".aside") and os.path.exists(e.left), e.left)
        self.assertEqual(e.stopped.errno, 28)
        self.assertTrue(e.state.startswith("[Errno 28] No space left on device; %s may hold the only copy of %s"
                                           % (e.left, self.path)), e.state)
        self.assertEqual(e.todo, "compare %s with %s, keep what is needed, delete %s" % (e.left, self.path, e.left))

    def test_a_write_kept_at_the_put_back_keeps_why_the_publication_stopped(self):  # R135, FF34
        handle = open(self.path, "r+b")
        self.addCleanup(handle.close)
        real_link = os.link

        def link(src, dst, **kw):
            if dst == self.path and not src.endswith(".aside"):
                handle.seek(0)
                handle.write(b"written in the window")
                handle.flush()
                with open(self.path, "wb") as f:
                    f.write(b"saved in the window")
                raise OSError(28, "No space left on device")
            return real_link(src, dst, **kw)
        with mock.patch.object(catalog_io.os, "link", link):
            with self.assertRaises(catalog_io.CatalogIOError) as cm:
                catalog_io.publish_text(self.path, "result", {self.path: b"as read"})
        e = cm.exception
        self.assertEqual(self.read(self.path), b"saved in the window")
        self.assertEqual(self.read(e.conflict), b"written in the window")
        self.assertEqual(getattr(e.stopped, "errno", None), 28)
        self.assertTrue(e.state.startswith("[Errno 28] No space left on device; %s holds a newer file" % self.path),
                        e.state)
        self.assertEqual(e.todo, "merge %s into %s" % (e.conflict, self.path))

    def test_a_put_back_that_cannot_link_keeps_why_the_publication_stopped(self):  # R135
        real_link = os.link

        def link(src, dst, **kw):
            if dst == self.path:
                raise OSError(5, "Input/output error") if src.endswith(".aside") else OSError(28, "No space left")
            return real_link(src, dst, **kw)
        with mock.patch.object(catalog_io.os, "link", link):
            with self.assertRaises(catalog_io.CatalogIOError) as cm:
                catalog_io.publish_text(self.path, "result", {self.path: b"as read"})
        e = cm.exception
        self.assertEqual(self.read(e.aside), b"as read")
        self.assertEqual((getattr(e.stopped, "errno", None), e.why), (28, "[Errno 5] Input/output error"))
        self.assertTrue(e.state.startswith("[Errno 28] No space left; %s could not be put back ([Errno 5] "
                                           "Input/output error)" % self.path), e.state)
        self.assertEqual(e.todo, "move %s back to %s" % (e.aside, self.path))

    def test_a_conflict_file_is_never_removed_after_its_moved_aside_file_failed_to_go(self):  # R135, FF35
        aside, conflict = self.path + ".x.aside", self.path + ".conflict-20261202-120000"
        real_remove, real_gone = os.remove, catalog_io.is_gone
        for removed in ("never", "before the check", "after the check"):  # by another program
            with self.subTest(removed=removed):
                with open(aside, "wb") as f:
                    f.write(b"kept write")

                def remove(name):
                    if name == aside:
                        if removed == "before the check":
                            real_remove(aside)
                        raise PermissionError(13, "Permission denied", name)
                    return real_remove(name)

                def is_gone(name):
                    gone = real_gone(name)
                    if removed == "after the check" and name == aside and not gone:
                        real_remove(aside)
                    return gone
                with mock.patch.object(catalog_io.time, "strftime", return_value="20261202-120000"), \
                        mock.patch.object(catalog_io.os, "remove", remove), \
                        mock.patch.object(catalog_io, "is_gone", is_gone):
                    try:
                        kept = catalog_io._keep_as_conflict(self.path, aside)
                    except catalog_io.CatalogIOError as e:
                        self.assertNotEqual(removed, "before the check", e.state)
                        self.assertEqual(e.conflict, conflict)
                        self.assertIn("%s is a second name of %s" % (conflict, aside), e.state)
                        self.assertIn("delete %s" % conflict, e.todo)
                    else:
                        self.assertEqual((removed, kept), ("before the check", conflict))
                self.assertEqual(self.read(conflict), b"kept write")
                for name in (conflict, aside):
                    if os.path.exists(name):
                        real_remove(name)

    def test_a_probe_name_another_program_holds_is_not_removed(self):  # R135
        real_link = os.link
        foreign = []

        def link(src, dst, **kw):
            if dst.endswith(".link"):
                with open(dst, "wb") as f:
                    f.write(b"another program's")
                foreign.append(dst)
                raise FileExistsError(17, "File exists", dst)
            return real_link(src, dst, **kw)
        with mock.patch.object(catalog_io.os, "link", link):
            with self.assertRaises(catalog_io.CatalogIOError):
                catalog_io.publish_text(self.path, "result", {self.path: b"as read"})
        self.assertEqual(self.read(foreign[0]), b"another program's")
        self.assertEqual(self.read(self.path), b"as read")

    def test_the_target_must_be_among_the_verified_files(self):
        with self.assertRaises(KeyError):
            catalog_io.publish_text(self.path, "result", {})
        self.assertEqual(self.read(self.path), b"as read")


class WritersGoThroughPublishTextTest(unittest.TestCase):
    """The key map and the plural-fidelity fixture refuse to replace what changed since it was read."""

    def setUp(self):
        import zero_loss_check
        self.zl = zero_loss_check
        self.repo = tempfile.mkdtemp(prefix="catalog-io-repo-")
        self.addCleanup(shutil.rmtree, self.repo, True)
        self.catalog = os.path.join(self.repo, zero_loss_check.CATALOG)
        self.key_map = os.path.join(self.repo, zero_loss_check.KEY_MAP)
        os.makedirs(os.path.join(self.repo, "DashWallet.xcodeproj"))
        for path, text in ((self.catalog, b'{"strings": {}}'), (self.key_map, b'{"old": 1}\n')):
            os.makedirs(os.path.dirname(path), exist_ok=True)
            with open(path, "wb") as f:
                f.write(text)
        self.read_before = {self.catalog: b'{"strings": {}}', self.key_map: b'{"old": 1}\n'}

    def test_the_key_map_is_not_written_over_a_catalog_saved_after_the_run_read_it(self):
        with open(self.catalog, "wb") as f:
            f.write(b'{"strings": {"saved later": {}}}')
        with self.assertRaises(catalog_io.CatalogIOError):
            self.zl.write_key_map(self.repo, "0" * 40, {"a": ["a"]}, self.read_before)
        with open(self.key_map, "rb") as f:
            self.assertEqual(f.read(), b'{"old": 1}\n')

    def test_the_key_map_is_written_when_nothing_changed(self):
        self.zl.write_key_map(self.repo, "0" * 40, {"a": ["a"]}, self.read_before)
        with open(self.key_map, encoding="utf-8") as f:
            self.assertEqual(json.load(f), {"baseline": "0" * 40, "keys": {"a": ["a"]}})

    def test_the_fixture_is_not_written_from_a_key_map_changed_after_it_was_read(self):
        import baseline_plural_forms
        with open(self.key_map, "wb") as f:
            f.write(b'{"new": 2}\n')
        self.assertFalse(os.path.exists(os.path.join(self.repo, baseline_plural_forms.PROJECT)))  # read as absent
        with self.assertRaises(catalog_io.CatalogIOError) as cm:
            baseline_plural_forms.write_fixture(self.repo, {"counts": []}, project_bytes=None,
                                                key_map_bytes=b'{"old": 1}\n', fixture_bytes=None)
        self.assertTrue(cm.exception.state.startswith(self.key_map + " changed on disk since it was read, so "),
                        cm.exception.state)
        self.assertFalse(os.path.exists(os.path.join(self.repo, baseline_plural_forms.OUT)))

    def test_the_fixture_command_watches_the_key_map_and_the_project_file(self):  # with and without a pull record
        import baseline_plural_forms as bpf
        project = os.path.join(self.repo, bpf.PROJECT)
        listed = b"XCSTRINGS_LANGUAGES_TO_COMPILE = (\n de,\n);\n"
        os.makedirs(os.path.dirname(project), exist_ok=True)
        good = json.dumps({"baseline": "0" * 40, "keys": {"a": ["b"]}}).encode("utf-8")
        for recorded in (None, ("1" * 40, {"strings": {}})):
            for changed in (self.key_map, project, None):
                for path, data in ((self.key_map, good), (project, listed)):
                    with open(path, "wb") as f:
                        f.write(data)

                def build(source, locales):
                    self.assertEqual(locales, ["de"])
                    if changed:
                        with open(changed, "ab") as f:
                            f.write(b"\n")
                    return {"phrases": []}
                with self.subTest(recorded=bool(recorded), changed=changed), \
                        mock.patch.object(self.zl, "repo_root", return_value=self.repo), \
                        mock.patch.object(bpf.pull_record, "reference_catalog", return_value=recorded), \
                        mock.patch.object(bpf.baseline_lists, "build_catalog", return_value={"strings": {}}), \
                        mock.patch.object(bpf.report_output, "write"), \
                        mock.patch.object(bpf, "build_fixture", build):
                    out = os.path.join(self.repo, bpf.OUT)
                    if os.path.exists(out):
                        os.remove(out)
                    if changed:
                        with self.assertRaises(catalog_io.CatalogIOError):
                            bpf.main()
                    else:
                        bpf.main()
                    self.assertEqual(os.path.exists(out), changed is None)

    def test_the_fixture_is_not_written_over_a_fixture_saved_after_it_was_read(self):
        import baseline_plural_forms
        fixture = os.path.join(self.repo, baseline_plural_forms.OUT)
        os.makedirs(os.path.dirname(fixture), exist_ok=True)
        with open(fixture, "wb") as f:
            f.write(b"saved later")
        with self.assertRaises(catalog_io.CatalogIOError) as cm:
            baseline_plural_forms.write_fixture(self.repo, {"counts": []}, project_bytes=None,
                                                key_map_bytes=b'{"old": 1}\n', fixture_bytes=b"as read")
        self.assertTrue(cm.exception.state.startswith(fixture + " changed on disk since it was read;"),
                        cm.exception.state)
        with open(fixture, "rb") as f:
            self.assertEqual(f.read(), b"saved later")

    def test_the_fixture_writer_names_a_moved_aside_fixture_before_any_work(self):
        import baseline_plural_forms
        fixture = os.path.join(self.repo, baseline_plural_forms.OUT)
        os.makedirs(os.path.dirname(fixture), exist_ok=True)
        aside = os.path.join(os.path.dirname(fixture), "." + os.path.basename(fixture) + ".abc123.aside")
        with open(aside, "wb") as f:
            f.write(b"only copy")
        with mock.patch.object(self.zl, "repo_root", return_value=self.repo), \
                mock.patch.object(self.zl, "load_key_map", return_value=("0" * 40, {}, b"{}")), \
                mock.patch.object(baseline_plural_forms, "compiled_locales",
                                  side_effect=AssertionError("worked past the leftover")):
            with self.assertRaises(self.zl.CannotRun) as cm:
                baseline_plural_forms.main()
        self.assertIn(aside, str(cm.exception))

    def test_refuse_leftover_names_only_the_path_s_own_moved_aside_files(self):
        other = os.path.join(os.path.dirname(self.catalog), ".Other.xcstrings.abc123.aside")
        with open(other, "wb"):
            pass
        catalog_io.refuse_leftover(self.catalog)
        own = os.path.join(os.path.dirname(self.catalog), ".Localizable.xcstrings.abc123.aside")
        with open(own, "wb"):
            pass
        with self.assertRaises(catalog_io.CatalogIOError) as cm:
            catalog_io.refuse_leftover(self.catalog)
        self.assertIn(own, str(cm.exception))

    def while_a_publication_holds_the_lock(self, path, call):
        """Run `call` in a thread while this test, as another process publishing `path`, holds its folder
        lock with the file moved aside. Once `call` reaches that lock (no timing guess), put the file back,
        release the lock and return what `call` returned."""
        import fcntl
        import threading
        folder = os.path.dirname(path)
        lock = os.open(folder, os.O_RDONLY)
        fcntl.flock(lock, fcntl.LOCK_EX)
        aside = os.path.join(folder, "." + os.path.basename(path) + ".abc123.aside")
        os.rename(path, aside)
        folder_ino = os.stat(folder).st_ino
        reached = threading.Event()
        real_flock = fcntl.flock

        def flock(fd, operation):
            if os.fstat(fd).st_ino == folder_ino:
                reached.set()
            return real_flock(fd, operation)
        outcome = {}

        def run():
            try:
                outcome["value"] = call()
            except BaseException as e:  # reported below, on the test's thread
                outcome["error"] = e
        caller = threading.Thread(target=run)
        try:
            with mock.patch.object(catalog_io.fcntl, "flock", flock):
                caller.start()
                reached_lock = reached.wait(10)
                os.rename(aside, path)
                os.close(lock)
                caller.join(10)
        finally:
            if os.path.exists(aside):
                os.rename(aside, path)
        self.assertTrue(reached_lock, "the caller never took the folder lock: %r" % outcome)
        self.assertNotIn("error", outcome)
        return outcome.get("value")

    def test_read_published_waits_for_a_publication_in_progress(self):
        got = self.while_a_publication_holds_the_lock(self.catalog,
                                                      lambda: catalog_io.read_published(self.catalog))
        self.assertEqual(got, b'{"strings": {}}')

    def test_the_key_map_is_published_after_a_catalog_publication_in_progress_ends(self):
        # publish_text holds the lock of each folder it watches: the Catalog, missing for a moment while
        # another process publishes it, is compared once that publication is done.
        self.while_a_publication_holds_the_lock(
            self.catalog, lambda: self.zl.write_key_map(self.repo, "0" * 40, {"a": ["a"]}, self.read_before))
        with open(self.key_map, encoding="utf-8") as f:
            self.assertEqual(json.load(f)["keys"], {"a": ["a"]})

    def test_the_tools_read_published_files_only_through_read_published(self):
        # One choke point for "is it missing": read under the publishers' lock (catalog_io.read_published).
        for name in ("zero_loss_check.py", "baseline_plural_forms.py"):
            with open(os.path.join(os.path.dirname(HERE), name), encoding="utf-8") as f:
                tree = ast.parse(f.read())
            called = {n.func.attr for n in ast.walk(tree)
                      if isinstance(n, ast.Call) and isinstance(n.func, ast.Attribute)
                      and isinstance(n.func.value, ast.Name) and n.func.value.id == "catalog_io"}
            with self.subTest(name=name):
                self.assertEqual(called & {"read_bytes", "read_catalog", "refuse_leftover"}, set())
            source = ast.unparse(tree)
            with self.subTest(name=name, what="no live Catalog compile"):
                self.assertNotIn("compile_catalog(os.path.join(repo, CATALOG)", source)

    def test_every_writer_publishes_through_publish_file(self):
        # One choke point: no tool writes a checkout file by os.replace or an open() for writing.
        import re
        for name in ("sync_catalog.py", "zero_loss_check.py", "baseline_plural_forms.py"):
            with open(os.path.join(os.path.dirname(HERE), name), encoding="utf-8") as f:
                source = f.read()
            self.assertIsNone(re.search(r"os\.replace\(", source), name)
        with open(os.path.join(os.path.dirname(HERE), "sync_catalog.py"), encoding="utf-8") as f:
            self.assertIn("catalog_io.publish_file(", f.read())
        self.assertTrue(re.search(r"def publish_text\(.*\n(.*\n)*?.*publish_file\(",
                                  open(os.path.join(os.path.dirname(HERE), "catalog_io.py"), encoding="utf-8").read()))


if __name__ == "__main__":
    unittest.main()
