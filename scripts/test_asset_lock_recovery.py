#!/usr/bin/env python3
"""Test the production resume entry point and durable probe store in isolation."""
from pathlib import Path
import os
import subprocess
import tempfile

repository = Path(__file__).resolve().parents[1]


def check_spend_calls_are_marked():
    """Every SDK spend call is preceded, in its function, by `spendCalled = true`,
    `beginLockCall()` (an asset lock), the shared top-up's `spendStarting()` /
    `secondLegStarting()`, or a resume's `beginTransfer(consuming:)`: a failure
    before that marker proves nothing was sent (`SpendFailureProof`), so a call
    without it would read its own failures as unsent. The shared helpers that
    hold the SDK call and record it for History (`IdentityTopUpFromAddresses`,
    `IdentityCreditSpend`) are checked at their callers."""
    import re
    files = {
        "DashWallet/Sources/UI/Payments/InternalTransfer/Shielded/ShieldedTransferCoordinator.swift":
            # Every SDK spend of the shielded manager; reads and plans spend nothing.
            r"env\.manager\.shielded(?!PlanSpend\b|WalletDrainPreview\b|DefaultAddress\b)\w+\("
            r"|ShieldedPoolSpend\.(run|topUpIdentity)\("
            r"|PlatformAddressSyncCoordinator\.shared\.(fundFromCore|resumeFundFromCore|withdrawToCore)\("
            r"|PlatformSendExecutor\.shared\.transfer\(|PlatformShieldSpend\.run\(",
        "DashWallet/Sources/UI/DashPay/Profile/SDKIdentityProfileSheet.swift":
            r"wallet\.topUpIdentityWithFunding\(|IdentityTopUpFromAddresses\.recordedTopUp\("
            r"|ShieldedPoolSpend\.(run|topUpIdentity)\(",
        "DashWallet/Sources/UI/Payments/InternalTransfer/IdentityWithdrawViewModel.swift":
            r"IdentityCreditSpend\.(withdraw|transfer)\(",
    }
    for path, pattern in files.items():
        text = (repository / path).read_text()
        calls = list(re.finditer(pattern, text))
        assert calls, f"{path}: no spend call found; update this check"
        for call in calls:
            # The innermost function whose body holds the call, declared at
            # any indent and with any modifiers or attributes.
            def body_end(declaration):
                index = text.index("{", declaration.end())
                depth = 1
                while depth:
                    index += 1
                    depth += (text[index] == "{") - (text[index] == "}")
                return index
            declarations = [d for d in re.finditer(r"\n[ \t]*(?:@\w+(?:\([^)]*\))?\s+)*(?:\w+\s+)*func \w+",
                                                   text[:call.start()])
                            if body_end(d) > call.start()]
            assert declarations, f"{path}: spend call outside a function"
            start = declarations[-1].start()
            before = text[start:call.start()]
            assert re.search(r"spendCalled = true|beginLockCall\(\)|spendStarting\(\)|secondLegStarting\(\)"
                             r"|beginTransfer\(\s*consuming:", before), \
                f"{path}:{text.count(chr(10), 0, call.start()) + 1}: spend call without `spendCalled = true` before it"



def check_withdrawals_to_core_gross_up_once():
    """Every withdrawal to Core is in what the recipient receives, and carries the Core fee on top exactly once, at
    its SDK call (`WithdrawalCoreFee.grossCredits`): Platform in `withdrawToCore`, Identity in
    `IdentityCreditSpend.withdraw`, Shielded in the coordinator's `spendCredits`. Their callers pass the recipient's
    amount, so a gross-up added at a caller, or dropped at the call, pays the Core fee twice or not at all."""
    import re
    def body(path, marker):
        text = (repository / path).read_text()
        start = text.index(marker)
        index = text.index("{", start)
        depth = 1
        while depth:
            index += 1
            depth += (text[index] == "{") - (text[index] == "}")
        return text[start:index]
    gross = "WithdrawalCoreFee.grossCredits("
    sites = {
        ("DashWallet/Sources/Infrastructure/SwiftDashSDK/PlatformAddressSyncCoordinator.swift", "    func withdrawToCore("): 1,
        ("DashWallet/Sources/UI/Payments/InternalTransfer/IdentityWithdrawViewModel.swift",
         "    static func withdraw(\n        wallet: ManagedPlatformWallet"): 1,
        ("DashWallet/Sources/UI/Payments/InternalTransfer/Shielded/ShieldedTransferCoordinator.swift",
         "    nonisolated static func spendCredits("): 1,
        ("DashWallet/Sources/UI/Payments/InternalTransfer/Shielded/ShieldedTransferCoordinator.swift",
         "    func performPlatformWithdraw("): 0,
    }
    for (path, marker), count in sites.items():
        marker = marker.replace("\\n", "\n")
        found = body(path, marker).count(gross)
        assert found == count, f"{path} {marker.strip()}: {found} gross-ups, expected {count}"


def check_non_form_payments_drop_the_forms_link():
    """A payment that is not the Send form's (a QR scan, the pasteboard, NFC,
    a link) drops the form's `paymentSendingDidChange` link before anything
    else: otherwise its outcome would mark or end the form's hand-off. The
    camera, pasteboard and NFC entry points cannot run in a unit test, so the
    rule is checked here at each of them."""
    text = (repository / "DashWallet/Sources/UI/Payments/Pay/DWBasePayViewController.m").read_text()
    for entry in ("performScanQRCodeAction", "performPayToPasteboardAction",
                  "performNFCReadingAction"):
        start = text.index("- (void)" + entry)
        body = text[text.index("{", start) + 1:]
        first_statement = next(line.strip() for line in body.splitlines()
                               if line.strip() and not line.strip().startswith("//"))
        assert first_statement == "self.paymentSendingDidChange = nil;", \
            f"{entry}: must drop the Send form's link first, found `{first_statement}`"


check_spend_calls_are_marked()
check_non_form_payments_drop_the_forms_link()
check_withdrawals_to_core_gross_up_once()
with tempfile.TemporaryDirectory(prefix="asset-lock-recovery-tests-") as directory:
    package = Path(directory)
    source = package / "Sources/RecoveryHarness"
    tests = package / "Tests/RecoveryHarnessTests"
    source.mkdir(parents=True)
    tests.mkdir(parents=True)
    (source / "AssetLockProbeStore.swift").symlink_to(repository / "DashWallet/Sources/Infrastructure/SwiftDashSDK/AssetLockProbeStore.swift")
    failure_store = repository / "DashWallet/Sources/Infrastructure/SwiftDashSDK/AssetLockFailureStore.swift"
    (source / failure_store.name).write_text(failure_store.read_text().replace("import SwiftDashSDK\n", ""))
    app_logger = repository / "DashWallet/Sources/Infrastructure/AppLogger.swift"
    (source / app_logger.name).write_text(app_logger.read_text().replace("import SwiftDashSDK\n", ""))
    production = (repository / "DashWallet/Sources/UI/Payments/InternalTransfer/Shielded/ShieldedTransferCoordinator.swift").read_text()
    methods = []
    for marker in ("    func resumeFundPlatform(", "    func resumeAssetLock(", "    static func alreadyConsumedAssetLockResumePhase(",
                   "    var canResumeUnconfirmedAssetLock: Bool",
                   "    func retryLastAssetLock(", "    func reset()", "    private func handleSpendError(",
                   "    private func handlePlatformSpendError(", "    private func isStillBound(",
                   "    private func beginTransfer()", "    private func beginTransfer(\n",
                   "    private static func logGateRefusal(", "    private func releaseInFlightOutPoint()",
                   "    private func markInFlightLockConsumed(", "    func finishResumedAssetLock(",
                   "    private static func releaseDrainClaim(", "    static func isRecipientMismatch(",
                   "    var resumePaidOwnBalanceWithoutRecord: Bool", "    var raisedAssetLockFeeDuffs: UInt64?",
                   "    var changedShieldedQuote: ShieldedSpendQuote?",
                   "    var lastFailureIsHeldRefusal: Bool",
                   "    nonisolated static func resumePaidOwnBalanceWithoutRecord(",
                   "    nonisolated static func failureProvesNothingSent(",
                   "    nonisolated static func failureAllowsSendingAgain(",
                   "    nonisolated static func sdkAllowsRunningAgain(",
                   "    private func handleFeeAboveCeiling(",
                   "    private func handleFailure(",
                   "    func finishNewAssetLock(", "    static func keepsLockForRetry(",
                   "    var inputLimitCheck: AssetLockInputLimit.Check?"):
        start = production.index(marker)
        opening = production.index("{", start)
        depth, end = 1, opening + 1
        while depth:
            depth += (production[end] == "{") - (production[end] == "}")
            end += 1
        methods.append(production[start:end])
    registry = repository / "DashWallet/Sources/Infrastructure/SwiftDashSDK/ShieldedAssetLocksInFlight.swift"
    (source / registry.name).symlink_to(registry)
    for name in ("CoreShieldedDrainStore.swift",):
        (source / name).symlink_to(repository / "DashWallet/Sources/UI/Payments/InternalTransfer/Shielded" / name)
    (source / "DurableFileStorage.swift").symlink_to(repository / "DashWallet/Sources/Infrastructure/SwiftDashSDK/DurableFileStorage.swift")
    (source / "ShieldedProverWarmup.swift").symlink_to(repository / "DashWallet/Sources/Infrastructure/SwiftDashSDK/ShieldedProverWarmup.swift")
    (source / "ShieldedProverWarmupStub.swift").symlink_to(repository / "scripts/fixtures/ShieldedProverWarmupStub.swift")
    service = (repository / "DashWallet/Sources/UI/Payments/InternalTransfer/Shielded/CoreShieldedDrainService.swift").read_text()
    types = service[service.index("enum CoreShieldedDrainVerdict:"):service.index("@MainActor\nstruct CoreShieldedDrainService")]
    (source / "DrainRecipient.swift").write_text("import Foundation\n" + types)
    harness = (repository / "scripts/fixtures/AssetLockRecoveryHarness.swift").read_text()
    def caller_method(path, marker):
        text = (repository / path).read_text()
        start = text.index(marker)
        end = text.index("{", start) + 1
        depth = 1
        while depth:
            depth += (text[end] == "{") - (text[end] == "}")
            end += 1
        return text[start:end].replace("private func", "func", 1)
    harness = harness.replace("// PRODUCTION_METHODS", "\n".join(methods).replace(
        "    private func handleFeeAboveCeiling(", "    func handleFeeAboveCeiling(").replace(
        "    private func handleFailure(", "    func handleFailure("))
    harness = harness.replace("// COINJOIN_RETRY", caller_method(
        "DashWallet/Sources/UI/Home/Views/CoinJoinMoveFunds/CoinJoinMoveFundsViewModel.swift",
        "    func retryShielded()"))
    harness = harness.replace("// COINJOIN_MOVE", caller_method(
        "DashWallet/Sources/UI/Home/Views/CoinJoinMoveFunds/CoinJoinMoveFundsViewModel.swift",
        "    func moveToShielded()"))
    harness = harness.replace("// COINJOIN_FINISH", caller_method(
        "DashWallet/Sources/UI/Home/Views/CoinJoinMoveFunds/CoinJoinMoveFundsViewModel.swift",
        "    private func finishFromCoordinatorPhase()"))
    coinjoin = "DashWallet/Sources/UI/Home/Views/CoinJoinMoveFunds/CoinJoinMoveFundsViewModel.swift"
    helpers = []
    for marker in ("    private var committedLock:", "    private var hasCommittedLock:",
                   "    private func resetCoordinator()", "    nonisolated static func stageAfterAuthCancel(",
                   "    nonisolated static var unresumedLockStage:"):
        helpers.append(caller_method(coinjoin, marker).replace("private var", "var", 1))
    harness = harness.replace("// COINJOIN_HELPERS", "\n".join(helpers))
    send = "DashWallet/Sources/UI/Payments/Pay/SendScreen.swift"
    harness = harness.replace("// SEND_RETRY", "\n".join((
        caller_method(send, "    private func tryAgain()"),
        caller_method(send, "    private var canTryAgain: Bool").replace("private var", "var", 1),
        caller_method(send, "    private var closeAction: () -> Void").replace("private var", "var", 1),
        caller_method(send, "    private var isSwipeDismissible: Bool").replace("private var", "var", 1),
        caller_method(send, "    private var isInFlight: Bool").replace("private var", "var", 1),
        caller_method(send, "    nonisolated static func leavesAsSent("),
        caller_method(send, "    nonisolated static func consolidationCheck("),
        caller_method(send, "    private var retriesRecordedLock: Bool").replace("private var", "var", 1),
        caller_method(send, "    private var canResumeUnconfirmedLock: Bool").replace("private var", "var", 1),
        caller_method(send, "    private var coreLockMinerFeeDuffs: UInt64?").replace("private var", "var", 1),
        caller_method(send, "    private var shieldedQuote: ShieldedSpendQuote?").replace("private var", "var", 1))))
    harness = harness.replace("    // SEND_CORE_LOCK", caller_method(
        "DashWallet/Sources/UI/Payments/Pay/SendViewModel.swift", "    struct CoreLockSubmission: Equatable {"))
    runner = "DashWallet/Sources/UI/Payments/InternalTransfer/Confirm/InternalTransferRunner.swift"
    harness = harness.replace("    // RUNNER_RESUME", "\n".join(
        caller_method(runner, marker) for marker in (
            "    enum Phase: Equatable {", "    enum Notice: Equatable {",
            "    struct PlatformShieldCapacityChange: Equatable {",
            "    func resumeCoreDrain(", "    private func apply(", "    private func notePlatformShieldCapacityChange(")))
    policy = (repository / "DashWallet/Sources/Infrastructure/SwiftDashSDK/AssetLockInputPolicy.swift").read_text()
    start = policy.index("enum PossibleSendText {")
    end, depth = policy.index("{", start) + 1, 1
    while depth:
        depth += (policy[end] == "{") - (policy[end] == "}")
        end += 1
    possible_send = policy[start:end]
    (source / "Coordinator.swift").write_text(harness + "\n" + possible_send)
    (tests / "RecoveryTests.swift").symlink_to(repository / "scripts/fixtures/AssetLockRecoveryTests.swift")
    (package / "Package.swift").write_text('''// swift-tools-version: 5.9
import PackageDescription
let package = Package(name: "RecoveryHarness", platforms: [.macOS("15.0")], targets: [
    .target(name: "RecoveryHarness"),
    .testTarget(name: "RecoveryHarnessTests", dependencies: ["RecoveryHarness"])
])
''')
    environment = os.environ.copy()
    environment["CLANG_MODULE_CACHE_PATH"] = str(package / "modules")
    environment["SWIFTPM_MODULECACHE_OVERRIDE"] = str(package / "modules")
    subprocess.run(["xcrun", "swift", "test", "--package-path", str(package),
                    "--scratch-path", str(package / ".build"), "--cache-path", str(package / "cache"),
                    "--config-path", str(package / "configuration"), "--security-path", str(package / "security"),
                    "--disable-sandbox"], check=True, env=environment)
