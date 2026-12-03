//
//  ShieldedFreshAddressTimingTests.swift
//  DashWalletTests
//

@testable import dashpay
import SwiftDashSDK
import XCTest

#if targetEnvironment(simulator)
/// NFR (spec §6, public-api G1.6): a fresh shielded address — SDK derivation
/// plus Bech32m encoding — takes ≤ 500 ms at p95 over 100 calls. Runs the
/// real SDK offline: an in-memory store, a wallet from the BIP-39 test-vector
/// phrase, and a bound shielded account. No address is printed.
@MainActor
final class ShieldedFreshAddressTimingTests: XCTestCase {
    /// The BIP-39 test vector for all-zero entropy, never a real wallet's
    /// phrase. The SDK's resolver reads only the keychain `WalletStorage`, so
    /// the phrase goes there, under the test keychain service the
    /// `dashwallet-dashpay` scheme sets (`DASH_KEYCHAIN_SERVICE`): the app's
    /// own launches never read it, and a run stopped before its teardown
    /// leaves this known phrase, which the next run removes first.
    private static let phrase =
        "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about"

    func testFreshAddressDerivationP95IsWithin500ms() async throws {
        try XCTSkipIf(
            WalletStorage.keychainService == "org.dashfoundation.wallet",
            "writes a phrase to the keychain: runs only under the test keychain service")
        let manager = PlatformWalletManager()
        try manager.configure(
            sdk: SDK(network: .testnet),
            modelContainer: ShieldedWithdrawalHistoryFixture.makeContainer())
        let walletId = try await manager.createWallet(mnemonic: Self.phrase, network: .testnet).walletId

        let storage = WalletStorage()
        try? storage.deleteMnemonic(for: walletId)
        try storage.storeMnemonic(Self.phrase, for: walletId)
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("fresh-address-timing-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock {
            try? storage.deleteMnemonic(for: walletId)
            _ = await manager.shutdown()
            try? FileManager.default.removeItem(at: directory)
        }

        try manager.configureShielded(dbPath: directory.appendingPathComponent("shielded.sqlite").path)
        try manager.bindShielded(walletId: walletId, resolver: MnemonicResolver(storage: storage))

        let source = SDKShieldedReceiveAddressSource(
            freshAddress: { try manager.shieldedFreshAddress(walletId: $0) },
            defaultAddress: { _ in nil },
            isMainnet: { false })

        var durations: [TimeInterval] = []
        var addresses = Set<String>()
        for _ in 0..<100 {
            let start = Date()
            let result = source.receiveAddress(walletId: walletId)
            durations.append(Date().timeIntervalSince(start))
            guard case .fresh(let address) = result else {
                return XCTFail("every call yields a fresh address")
            }
            addresses.insert(address)
        }

        XCTAssertEqual(addresses.count, 100, "every fresh address is distinct")
        let p95 = durations.sorted()[94]
        XCTAssertLessThanOrEqual(p95, 0.5, String(format: "p95 = %.1f ms", p95 * 1000))
    }
}
#endif
