#!/usr/bin/env python3
"""Tests for check_shielded_spend_outcome.py."""
import os
import shutil
import subprocess
import sys
import tempfile
import unittest

SCRIPT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "check_shielded_spend_outcome.py")
ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))


class ShieldedSpendOutcomeGuardTest(unittest.TestCase):
    def setUp(self):
        self.root = tempfile.mkdtemp(prefix="shielded-spend-guard-")
        self.addCleanup(shutil.rmtree, self.root, True)

    def write(self, rel, text):
        path = os.path.join(self.root, rel)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w", encoding="utf-8") as f:
            f.write(text)

    def run_guard(self, root=None):
        return subprocess.run([sys.executable, SCRIPT, "--root", root or self.root],
                              capture_output=True, text=True, timeout=60)

    def test_every_spend_method_outside_the_block_fails_and_is_named(self):
        self.write("DashWallet/Sources/A.swift",
                   "func a() async throws {\n"
                   "    try await manager.shieldedUnshield(walletId: w, amount: 1)\n"
                   "    try await manager.shieldedWithdraw(walletId: w, amount: 1)\n"
                   "    try await manager.shieldedTransfer(walletId: w, amount: 1)\n"
                   "    _ = try await manager.shieldedIdentityCreateFromPool(walletId: w)\n"
                   "    _ = try await manager.shieldedIdentityTopUpFromPool(walletId: w)\n"
                   "}\n")
        res = self.run_guard()
        self.assertEqual(res.returncode, 1)
        for line, method in [(2, "shieldedUnshield"), (3, "shieldedWithdraw"), (4, "shieldedTransfer"),
                             (5, "shieldedIdentityCreateFromPool"), (6, "shieldedIdentityTopUpFromPool")]:
            self.assertIn("DashWallet/Sources/A.swift:%d: %s outside runShieldedSpend" % (line, method),
                          res.stdout)

    def test_every_other_note_spending_method_outside_the_block_fails(self):
        # Each verified at the SDK pin (packages/swift-sdk/Sources/SwiftDashSDK/PlatformWallet).
        names = ["sendShieldedTip", "sendPrivateContactRequest", "acceptPrivateContactRequest",
                 "createPrivateDocumentEntry", "shieldedTokenTransfer", "shieldedTokenUnshield",
                 "shieldedTokenPurchaseFromPool"]
        for name in names:
            with self.subTest(name=name):
                self.write("DashWallet/Sources/A.swift",
                           "func a() async throws {\n    _ = try await manager.%s(walletId: w)\n}\n" % name)
                res = self.run_guard()
                self.assertEqual(res.returncode, 1, name)
                self.assertIn("DashWallet/Sources/A.swift:2: %s outside runShieldedSpend" % name,
                              res.stdout)

    def test_a_call_inside_the_block_passes(self):
        self.write("DashWallet/Sources/A.swift",
                   "func a() async throws {\n"
                   "    try await runShieldedSpend {\n"
                   "        try await manager.shieldedUnshield(walletId: w, amount: 1)\n"
                   "    }\n"
                   "    let id = try await runShieldedSpend(gate: gate) {\n"
                   "        try await manager.shieldedIdentityCreateFromPool(walletId: w)\n"
                   "    }\n"
                   "}\n")
        res = self.run_guard()
        self.assertEqual(res.returncode, 0, res.stdout)

    def test_a_call_after_the_block_still_fails(self):
        self.write("DashWallet/Sources/A.swift",
                   "func a() async throws {\n"
                   "    try await runShieldedSpend { try await work() }\n"
                   "    try await manager.shieldedUnshield(walletId: w, amount: 1)\n"
                   "}\n")
        res = self.run_guard()
        self.assertEqual(res.returncode, 1)
        self.assertIn("A.swift:3: shieldedUnshield outside", res.stdout)

    def test_comments_and_strings_are_not_calls(self):
        self.write("DashWallet/Sources/A.swift",
                   "// manager.shieldedUnshield(walletId: w)\n"
                   "let s = \"manager.shieldedTransfer(\"\n")
        self.assertEqual(self.run_guard().returncode, 0)

    def test_the_transfer_coordinator_is_not_exempt(self):
        self.write("DashWallet/Sources/UI/Payments/InternalTransfer/Shielded/ShieldedTransferCoordinator.swift",
                   "func a() async throws {\n    try await env.sdk.shieldedWithdraw(account: 0)\n}\n")
        res = self.run_guard()
        self.assertEqual(res.returncode, 1)
        self.assertIn("ShieldedTransferCoordinator.swift:2: shieldedWithdraw outside", res.stdout)

    def test_the_spend_sdk_adapter_calls_the_sdk_and_its_callers_are_checked(self):
        self.write("DashWallet/Sources/A.swift",
                   "final class Live: ShieldedSpendSDK {\n"
                   "    func shieldedWithdraw(account: UInt32) async throws {\n"
                   "        try await manager.shieldedWithdraw(walletId: w, account: account)\n"
                   "    }\n"
                   "}\n"
                   "func a() async throws {\n"
                   "    try await env.sdk.shieldedWithdraw(account: 0)\n"
                   "}\n")
        res = self.run_guard()
        self.assertEqual(res.returncode, 1)
        self.assertIn("A.swift:7: shieldedWithdraw outside", res.stdout)
        self.assertNotIn("A.swift:3:", res.stdout)

    def test_the_app_sources_pass_today(self):
        res = self.run_guard(ROOT)
        self.assertEqual(res.returncode, 0, res.stdout)


if __name__ == "__main__":
    unittest.main()
