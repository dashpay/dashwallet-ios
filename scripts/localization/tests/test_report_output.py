"""Tests for report_output: a report that cannot be written never changes what the command's run was.

Run from the repository root:

    python3 -m unittest discover -s scripts/localization/tests -p 'test_*.py'

Each case runs a command as a subprocess whose stdout or stderr cannot take the report: it cannot encode
the em dash, is closed, or is a pipe nobody reads (with and without Python's buffer).
"""
import os
import subprocess
import sys
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from test_zero_loss_release import ReleaseCase  # noqa: E402
from translation_sync_case import (  # noqa: E402
    CATALOG, DICT, FIXTURE, LOCALIZATION_DIR, RECORD, SCRIPT, TranslationSyncCase, git)

STATES = ("ascii", "closed", "broken", "broken-unbuffered")


def run(argv, cwd, env, state, stream="stdout"):
    """(exit code, what `stream` got, what the other stream got) of `argv` run with `stream` in `state`."""
    env = dict(env)
    if state == "ascii":
        env["PYTHONIOENCODING"] = "ascii:strict"
    if state == "broken-unbuffered":
        env["PYTHONUNBUFFERED"] = "1"
    other = "stderr" if stream == "stdout" else "stdout"
    streams = {stream: subprocess.PIPE, other: subprocess.PIPE}
    if state == "closed":
        argv = ["/bin/sh", "-c", 'exec "$@" %s' % {"stdout": ">&-", "stderr": "2>&-"}[stream], "sh"] + argv
    writer = None
    if state.startswith("broken"):
        reader, writer = os.pipe()
        os.close(reader)
        streams[stream] = writer
    try:
        res = subprocess.run(argv, cwd=cwd, env=env, **streams)
    finally:
        if writer is not None:
            os.close(writer)
    return res.returncode, getattr(res, stream) or b"", getattr(res, other) or b""


class HelperTests(unittest.TestCase):
    def test_a_stream_that_cannot_take_the_text_changes_neither_the_exit_code_nor_the_other_stream(self):
        for name in ("stdout", "stderr"):
            for state in STATES:
                with self.subTest(stream=name, state=state):
                    code = "import sys, report_output; report_output.write(sys.%s, 'a — b\\n'); sys.exit(7)" % name
                    exit_code, got, other = run([sys.executable, "-c", code], LOCALIZATION_DIR, os.environ, state, name)
                    self.assertEqual((exit_code, other), (7, b""))
                    if state == "ascii":
                        self.assertEqual(got, b"a \\u2014 b\n")


class TranslationSyncReportTests(TranslationSyncCase):  # AC-06b
    def sync(self, command, state, stream="stdout"):
        return run([sys.executable, SCRIPT, command], self.repo, self.env, state, stream)

    def test_a_finished_pull_stays_finished(self):
        for state in STATES:
            with self.subTest(state=state):
                git(self.repo, "reset", "-q", "--hard")
                git(self.repo, "clean", "-fdq")
                code, out, err = self.sync("pull", state)
                self.assertEqual((code, err), (0, b""))
                if state == "ascii":
                    self.assertIn(b"RESULT: DONE", out)
                changed = set(git(self.repo, "status", "--porcelain", "-uall", "--", CATALOG, RECORD, FIXTURE).split())
                self.assertEqual(changed & {CATALOG, RECORD, FIXTURE}, {CATALOG, RECORD, FIXTURE})

    def test_a_pull_that_finds_nothing_new_stays_finished(self):
        self.assertEqual(self.run_sync("pull").returncode, 0)
        self.commit("first pull")
        for state in STATES:
            with self.subTest(state=state):
                code, _, err = self.sync("pull", state)
                self.assertEqual((code, err), (0, b""))

    def test_a_finished_push_stays_finished(self):
        for state in STATES:
            with self.subTest(state=state):
                earlier = len(self.calls())
                code, _, err = self.sync("push", state)
                self.assertEqual((code, err), (0, b""))
                self.assert_uploaded(earlier, code, err.decode())
                self.assertIn(b"%lld words", self.served(DICT))  # the service holds it only after a push

    def test_a_stop_keeps_exit_2_when_stderr_cannot_take_its_message(self):
        os.remove(self.path(CATALOG))
        for state in STATES:
            with self.subTest(state=state):
                code, _, out = self.sync("pull", state, "stderr")
                self.assertEqual((code, out), (2, b""))

    def test_the_help_keeps_exit_0(self):
        for state in STATES:
            with self.subTest(state=state):
                self.assertEqual(self.sync("--help", state)[0], 0)


class ReleaseReportTests(ReleaseCase):  # AC-13
    def release_in(self, state, stream="stdout"):
        check = os.path.join(LOCALIZATION_DIR, "zero_loss_check.py")
        return run([sys.executable, check, "--release"], self.repo, os.environ, state, stream)

    def assert_keeps(self, code):
        for state in STATES:
            with self.subTest(state=state):
                self.assertEqual(self.release_in(state)[0], code)

    def test_a_pass_stays_a_pass_and_a_finding_stays_a_finding(self):
        self.assert_keeps(0)
        self.write(RECORD, "# Last translation pull\n")
        self.commit("translation pull")
        self.assert_keeps(0)
        self.cat["strings"]["Hello"]["localizations"]["de"]["stringUnit"]["value"] = "Servus"
        self.install_catalog()
        self.assert_keeps(1)

    def test_a_check_that_cannot_run_keeps_exit_2(self):
        os.remove(self.map_path)
        for state in STATES:
            with self.subTest(state=state):
                self.assertEqual(self.release_in(state, "stderr")[0], 2)


if __name__ == "__main__":
    unittest.main()
