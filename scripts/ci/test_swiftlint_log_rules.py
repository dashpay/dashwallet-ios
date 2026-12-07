#!/usr/bin/env python3
"""Fixture tests for the log-line SwiftLint rules in .swiftlint.yml (raw-error-logs AC-07).

Each fixture line is linted on its own, in a file under DashWallet/Sources of a temporary
root, with the repository's .swiftlint.yml. A violating line must report the named rule; a
sanctioned line must report none of the three log rules.

Needs `swiftlint` on PATH (or SWIFTLINT=/path/to/swiftlint).
"""
import json
import os
import shutil
import subprocess
import tempfile
import unittest

REPO = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
CONFIG = os.path.join(REPO, ".swiftlint.yml")
SWIFTLINT = os.environ.get("SWIFTLINT", "swiftlint")
LOG_RULES = {"no_print", "no_os_logger", "no_raw_error_log"}

CONSOLE_ONLY = [
    ('print("x")', "no_print"),
    ('print ("x")', "no_print"),
    ('Swift.print("x")', "no_print"),
    ('debugPrint("x")', "no_print"),
    ('dump(value)', "no_print"),
    ('NSLog("x")', "no_os_logger"),
    ('os_log("x")', "no_os_logger"),
    ('let l = Logger(subsystem: "s", category: "c")', "no_os_logger"),
]

RAW_ERROR = [
    'DWLogger.log("x \\(error)")',
    'DWLogger.log("x \\(err)")',
    'DWLogger.log("x \\(sendError)")',
    'DWLogger.logError("x \\(error.localizedDescription)")',
    'DWLogger.log("x \\(error.description)")',
    'DWLogger.log("x \\(error.debugDescription)")',
    'DWLogger.log("x \\(String(describing: error))")',
    'DWLogger.log("x \\(String(reflecting: error))")',
    'DWLogger.log("x \\(String(describing: self.error))")',
    'DWLogger.log("x \\(error as NSError)")',
    'DWLogger.log("x \\(error as Any)")',
    'DWLogger.log("x \\(self.error)")',
    'DWLogger.log("x \\(wSelf.error)")',
    'DWLogger.log("x \\(strongSelf.error)")',
    'DWLogger.log("x \\(String(describing: weakSelf.lastError))")',
    'DWLogger.log("x \\( error )")',
    'DWLogger.log("x \\(error!)")',
    'DWLogger.log("x \\(error ?? fallback)")',
    'DWLogger.log("x \\(e)")',
    'DWLogger.log("x \\(String(describing: e))")',
    'DWLogger.log("x \\(lastErr)")',
    'DWLogger.log("x \\(error.errorDescription ?? "")")',
    'DWLogger.log("x \\(error.failureReason ?? "")")',
    'DWLogger.log("x \\(error.localizedFailureReason ?? "")")',
    'DWLogger.log("x \\(nsError.userInfo)")',
    'DWLogger.log("x \\((error as NSError).userInfo)")',
    'DWLogger.log("x \\(self?.error)")',
    'DWLogger.log("x \\(self!.error)")',
    'DWLogger.log("x \\(wSelf?.lastError)")',
    'DWLogger.log("x \\(error?.description)")',
    'DWLogger.log("x \\(error?.localizedFailureReason ?? "")")',
    'DWLogger.log("x \\(error!.debugDescription)")',
    'DWLogger.log("x \\(self?.error?.description)")',
    'DWLogger.log("x \\(String(describing: self?.error))")',
    'DWLogger.log("x \\(String(describing: error!))")',
    'DWLogger.log("x \\(String(describing: error as NSError))")',
    'DWLogger.log("x \\(String(reflecting: error as Any))")',
    'DWLogger.log("x \\(String(describing: error?.description))")',
    'DWLogger.log("x \\(String(describing: error ?? fallback))")',
    'DWLogger.log("x \\(result.error)")',
    'DWLogger.log("x \\(self.model.error)")',
    'DWLogger.log("x \\(viewModel.lastError!)")',
    'DWLogger.log("x \\(task?.error?.description)")',
    'DWLogger.log("x \\(String.init(describing: error))")',
    'DWLogger.log("x \\(String(describing: (error as NSError)))")',
    'DWLogger.log("x \\(String(describing: result.error))")',
    'DWLogger.log("x \\(error.map { String(describing: $0) } ?? "none")")',
    'DWLogger.log("x \\(error as NSError).code")',
    'DWLogger.log("x \\((error as NSError))")',
    'DWLogger.log("x \\((error as NSError).code) \\(error)")',
    'DWLogger.log("x " + error.description)',
    'DWLogger.log("x " + (error as NSError).debugDescription)',
]

SANCTIONED = [
    'logger.error("x \\(error)")',
    'DWLogger.log("x \\(AppLogMessage.errorSummary(error))")',
    'DWLogger.log("x \\(hasError)")',
    'DWLogger.log("x \\(errorCount)")',
    'DWLogger.log("x \\(String(describing: errorCount))")',
    'DWLogger.log("x \\(String(describing: terrain))")',
    'DWLogger.log("x \\(wSelf.errorCount)")',
    'DWLogger.log("x \\(itself)")',
    'DWLogger.log("x \\(self?.errorCount)")',
    'DWLogger.log("x \\(error?.code ?? 0)")',
    'DWLogger.log("x \\(String(describing: self?.errorCount))")',
    'DWLogger.log("x \\(String(describing: type(of: error)))")',
    'DWLogger.log("x \\(edge)")',
    'DWLogger.log("x \\(error != nil)")',
    'DWLogger.log("x \\(error == nil)")',
    'DWLogger.log("x \\((error as NSError).code)")',
    'DWLogger.log("x \\((error as NSError).domain)")',
    'DWLogger.log("x \\(error as? NSError == nil)")',
    'DWLogger.log("x \\((error as? NSError)?.code ?? 0)")',
    'DWLogger.log("x \\((error as NSError?)?.code ?? 0)")',
    'DWLogger.log("x \\((error as NSError?)?.domain ?? "")")',
    'DWLogger.log("x \\((error as? URLError)?.code.rawValue ?? 0)")',
    'DWLogger.log("x \\(String(describing: (error as NSError).code))")',
    'DWLogger.log("x \\(error!.code)")',
    'DWLogger.log("x \\(nsError!.domain)")',
    'DWLogger.log("x \\((error as? NSError) != nil)")',
    'DWLogger.log("x \\((error as? Foo.Bar) == nil)")',
    'DWLogger.log("x \\(result.errorCount)")',
    'DWLogger.log("x \\(result.hasError)")',
    'DWLogger.log("x \\(String(describing: result.hasError))")',
    '// DWLogger.log("x \\(error)")',
    '/* print("x") */',
    'let printer = Printer()',
]


class SwiftLintLogRulesTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if shutil.which(SWIFTLINT) is None:
            raise unittest.SkipTest(f"{SWIFTLINT} not found")

    def lint(self, line):
        root = tempfile.mkdtemp(prefix="log-rules-")
        self.addCleanup(shutil.rmtree, root, True)
        src = os.path.join(root, "DashWallet", "Sources")
        os.makedirs(src)
        with open(os.path.join(src, "Fixture.swift"), "w", encoding="utf-8") as f:
            f.write(f"func fixture() {{\n    {line}\n}}\n")
        shutil.copy(CONFIG, os.path.join(root, ".swiftlint.yml"))
        out = subprocess.run(
            [SWIFTLINT, "lint", "--quiet", "--reporter", "json", "--config", ".swiftlint.yml"],
            cwd=root, capture_output=True, text=True, timeout=120)
        found = json.loads(out.stdout or "[]")
        return {v["rule_id"] for v in found} & LOG_RULES

    def test_each_console_only_call_form_fails_with_its_rule(self):
        for line, rule in CONSOLE_ONLY:
            with self.subTest(line=line):
                self.assertEqual(self.lint(line), {rule})

    def test_single_line_legacy_logger_call_with_a_raw_error_fails(self):
        for line in RAW_ERROR:
            with self.subTest(line=line):
                self.assertEqual(self.lint(line), {"no_raw_error_log"})

    def test_sanctioned_log_forms_pass(self):
        for line in SANCTIONED:
            with self.subTest(line=line):
                self.assertEqual(self.lint(line), set())


if __name__ == "__main__":
    unittest.main()
