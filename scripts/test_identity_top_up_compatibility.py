#!/usr/bin/env python3
"""Exercise the production identity top-up routes with deterministic SDK refusals."""
from pathlib import Path
import os
import subprocess
import tempfile

repository = Path(__file__).resolve().parents[1]
production = (repository / "DashWallet/Sources/UI/DashPay/Profile/SDKIdentityProfileSheet.swift").read_text()


def declaration(marker, text=production):
    production = text
    start = production.index(marker)
    opening = production.index("{", start)
    depth, end = 1, opening + 1
    while depth:
        depth += (production[end] == "{") - (production[end] == "}")
        end += 1
    return production[start:end].replace("private func", "func", 1)


with tempfile.TemporaryDirectory(prefix="identity-top-up-compatibility-") as directory:
    package = Path(directory)
    source = package / "Sources/IdentityTopUpHarness"
    tests = package / "Tests/IdentityTopUpHarnessTests"
    source.mkdir(parents=True)
    tests.mkdir(parents=True)
    policy = repository / "DashWallet/Sources/Infrastructure/SwiftDashSDK/AssetLockInputPolicy.swift"
    (source / policy.name).write_text(policy.read_text().replace("import SwiftDashSDK\n", ""))
    # Its reading of a refusal beside an earlier unfinished lock.
    refusal = repository / "DashWallet/Sources/Infrastructure/SwiftDashSDK/UnfinishedLocks/UnfinishedLocksRefusal.swift"
    (source / refusal.name).write_text(refusal.read_text().replace("import SwiftDashSDK\n", ""))
    # The completion event and the in-flight registry the top-up posts to are production code too.
    for name in ("IdentityTopUpDidComplete.swift", "IdentityTopUpsInFlight.swift"):
        event = repository / "DashWallet/Sources/Infrastructure/SwiftDashSDK/Identity" / name
        (source / name).write_text(event.read_text().replace("import SwiftDashSDK\n", ""))
    # So are the pricing of a spend from the shielded pool and the step that runs it.
    for path in ("UI/Payments/InternalTransfer/Shielded/ShieldedPoolSpend.swift",
                 "Infrastructure/SwiftDashSDK/WithdrawalCoreFee.swift"):
        spend = repository / "DashWallet/Sources" / path
        (source / spend.name).write_text(spend.read_text().replace("import SwiftDashSDK\n", ""))
    (source / "ShieldedProverWarmup.swift").symlink_to(
        repository / "DashWallet/Sources/Infrastructure/SwiftDashSDK/ShieldedProverWarmup.swift")
    (source / "ShieldedProverWarmupStub.swift").symlink_to(repository / "scripts/fixtures/ShieldedProverWarmupStub.swift")
    # The production control flow and error classification are unchanged.
    # Only the native SDK, persistence, and address-provider boundaries are fakes.
    methods = "\n".join(declaration(marker) for marker in (
        "    var canTopUp: Bool",
        "    func topUp(",
        "    private func executeTopUp(",
        "    enum TopUpError: LocalizedError {",
        "    nonisolated static func isOutcomeUnknown(",
        "    private func topUpFromShielded(",
        "    private func currentShieldedQuote(",
        "    private func noteFailure(",
        "    func notedHeldRefusal(",
        "    private func logFailure(",
        "    var mayHaveSent: Bool",
    ))
    scaffold = (repository / "scripts/fixtures/IdentityTopUpCompatibilityHarness.swift").read_text()
    scaffold = scaffold.replace("    // PRODUCTION_FUNDING_SOURCE", declaration("    enum FundingSource:"))
    runner = (repository / "DashWallet/Sources/UI/Payments/InternalTransfer/Confirm/InternalTransferRunner.swift").read_text()
    scaffold = scaffold.replace("    // PRODUCTION_RUNNER", "\n".join(
        declaration(marker, runner) for marker in (
            "    enum Phase:", "    enum Notice:", "    private func runTopUp(",
            "    private func announce(", "    private func outcome(", "    private func consume<Value>(")))
    sender = (repository / "DashWallet/Sources/Infrastructure/SwiftDashSDK/SwiftDashSDKTransactionSender.swift").read_text()
    scaffold = scaffold.replace("    // PRODUCTION_SENDER_HELPERS", "\n".join(
        declaration(marker, sender) for marker in (
            "    static func fee(forBytes", "    static func estimatedSizeBytes(",
            "    static func estimatedFee(", "    static func balancedChunks<T>(")))
    host = (repository / "DashWallet/Sources/Infrastructure/SwiftDashSDK/SwiftDashSDKHost.swift").read_text()
    host_sentinel = "    // PRODUCTION_HOST_SIGNER"
    assert scaffold.count(host_sentinel) == 1
    scaffold = scaffold.replace(host_sentinel, declaration("    func keychainSigner(over", host))
    sentinel = "    // PRODUCTION_TOP_UP"
    assert scaffold.count(sentinel) == 1
    (source / "IdentityTopUpHarness.swift").write_text(
        scaffold.replace(sentinel, methods) + "\n@MainActor\n" + declaration("struct IdentityCreditsTopUp {") + "\n")
    (tests / "IdentityTopUpCompatibilityTests.swift").symlink_to(
        repository / "scripts/fixtures/IdentityTopUpCompatibilityTests.swift")
    (package / "Package.swift").write_text("""// swift-tools-version: 5.9
import PackageDescription
let package = Package(name: "IdentityTopUpHarness", platforms: [.macOS("15.0")], targets: [
    .target(name: "IdentityTopUpHarness"),
    .testTarget(name: "IdentityTopUpHarnessTests", dependencies: ["IdentityTopUpHarness"])
])
""")
    environment = os.environ.copy()
    environment["CLANG_MODULE_CACHE_PATH"] = str(package / "modules")
    environment["SWIFTPM_MODULECACHE_OVERRIDE"] = str(package / "modules")
    subprocess.run([
        "xcrun", "swift", "test", "--package-path", str(package),
        "--scratch-path", str(package / ".build"), "--cache-path", str(package / "cache"),
        "--config-path", str(package / "configuration"), "--security-path", str(package / "security"),
        "--disable-sandbox",
    ], check=True, env=environment)
