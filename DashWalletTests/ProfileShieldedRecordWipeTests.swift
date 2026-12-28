//
//  ProfileShieldedRecordWipeTests.swift
//  DashWalletTests
//
//  The wiper's own calls clear the automatic publish's record: a wallet's
//  deletion clears that wallet's keys on every network (unless the wallet is
//  kept on another scope), and the full wipe clears every wallet's keys.
//  Against `UserDefaults.standard`, where the app keeps the record.
//

@testable import dashpay
import XCTest

@MainActor
final class ProfileShieldedRecordWipeTests: XCTestCase {
    private let drainDirectory = FileManager.default.temporaryDirectory
        .appendingPathComponent("ProfileShieldedRecordWipeTests.\(UUID().uuidString)")
    private let record = ProfileShieldedAddressPublishRecord(defaults: .standard)
    private let manager = NSObject()
    private let networks = ["0", "1"]
    private var seeded: [Data] = []

    override func tearDown() {
        for wallet in seeded {
            record.clear(walletIdHex: wallet.hexEncodedString())
        }
        seeded = []
        try? FileManager.default.removeItem(at: drainDirectory)
        super.tearDown()
    }

    /// Hex digits a-f prove the clear matches the lowercase segment the record writes.
    private func makeWalletId() -> Data {
        Data([0xab, 0xcd]) + Data((0..<30).map { _ in UInt8.random(in: 0...255) })
    }

    private func scope(_ wallet: Data, _ network: String) -> IdentityShieldedScope {
        IdentityShieldedScope(walletId: wallet, network: network, identityId: Data([0xef, 0x01]), identityIndex: 0,
                              managerInstance: ObjectIdentifier(manager))
    }

    private func seed(_ wallets: [Data]) {
        for wallet in wallets {
            for network in networks {
                // The message before the mark: a marked scope takes none.
                record.setCreditsMessage(scope(wallet, network), since: record.ticket(scope(wallet, network)))
                record.recordMark(scope(wallet, network))
                record.setLastKnownState(.published, scope: scope(wallet, network))
            }
        }
        seeded += wallets
    }

    private func assertCleared(_ wallet: Data, file: StaticString = #filePath, line: UInt = #line) {
        for network in networks {
            XCTAssertFalse(record.isMarked(scope(wallet, network)), "network \(network)", file: file, line: line)
            XCTAssertNil(record.lastKnownState(scope(wallet, network)), "network \(network)", file: file, line: line)
            XCTAssertFalse(record.hasCreditsMessage(scope(wallet, network)), "network \(network)", file: file, line: line)
        }
    }

    private func assertKept(_ wallet: Data, file: StaticString = #filePath, line: UInt = #line) {
        for network in networks {
            XCTAssertTrue(record.isMarked(scope(wallet, network)), "network \(network)", file: file, line: line)
            XCTAssertEqual(record.lastKnownState(scope(wallet, network)), .published, "network \(network)",
                           file: file, line: line)
            XCTAssertTrue(record.hasCreditsMessage(scope(wallet, network)), "network \(network)", file: file, line: line)
        }
    }

    private func delete(_ wallet: Data, keepsWalletOnAnotherScope: Bool) throws {
        try SwiftDashSDKWalletWiper.deleteWalletFromSDK(
            wallet,
            deleteWallet: { _ in },
            keepsWalletOnAnotherScope: keepsWalletOnAnotherScope,
            scope: "testnet",
            drainStore: CoreShieldedDrainFileStore(directory: drainDirectory))
    }

    func testDeletingAWalletClearsOnlyItsRecordOnEveryNetwork() throws {
        let deleted = makeWalletId(), other = makeWalletId()
        seed([deleted, other])

        try delete(deleted, keepsWalletOnAnotherScope: false)

        assertCleared(deleted)
        assertKept(other)
    }

    func testDeletingAWalletKeptOnAnotherScopeKeepsItsRecord() throws {
        let wallet = makeWalletId()
        seed([wallet])

        try delete(wallet, keepsWalletOnAnotherScope: true)

        assertKept(wallet)
    }

    func testDeletingAWalletWithAnInjectedAppStateClearStillClearsItsRecord() throws {
        let wallet = makeWalletId()
        seed([wallet])

        try SwiftDashSDKWalletWiper.deleteWalletFromSDK(
            wallet, deleteWallet: { _ in }, clearAppState: { _ in }, scope: "testnet",
            drainStore: CoreShieldedDrainFileStore(directory: drainDirectory))

        assertCleared(wallet)
    }

    func testFailedDeletionKeepsTheRecord() {
        let wallet = makeWalletId()
        seed([wallet])

        XCTAssertThrowsError(try SwiftDashSDKWalletWiper.deleteWalletFromSDK(
            wallet, deleteWallet: { _ in throw CocoaError(.fileWriteUnknown) }, scope: "testnet",
            drainStore: CoreShieldedDrainFileStore(directory: drainDirectory)))

        assertKept(wallet)
    }

    func testFullWipeClearsEveryWalletsRecord() {
        let first = makeWalletId(), second = makeWalletId()
        seed([first, second])

        SwiftDashSDKWalletWiper.clearProfileShieldedAddressRecordsForWipe()

        assertCleared(first)
        assertCleared(second)
    }
}
