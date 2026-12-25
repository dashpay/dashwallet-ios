//
//  PlatformAddressActivityRestoreTests.swift
//  DashWalletTests
//
//  Copyright © 2026 Dash Core Group. All rights reserved.
//

import SQLite
import SwiftData
import SwiftDashSDK
import XCTest
@testable import dashpay

/// What the Platform history holds after a wallet is removed and one is
/// restored or created: the ledger's own tables in memory, the recorder's
/// comparison, and the wiper's per-wallet deletion.
@MainActor
final class PlatformAddressActivityRestoreTests: XCTestCase {
    private let walletA = Data(repeating: 0xA1, count: 32)
    private let walletB = Data(repeating: 0xB2, count: 32)
    private let testnet = Int64(Network.testnet.rawValue)
    private let address = "tdash1-first"
    private let otherAddress = "tdash1-second"
    /// The balance the wallet held before it was removed, in duffs.
    private let standing: Int64 = 905_000

    private var dao: PlatformAddressActivityDAO!

    override func setUpWithError() throws {
        try super.setUpWithError()
        let connection = try Connection(.inMemory)
        try AddPlatformAddressActivityTables().migrateDatabase(connection)
        try AddOwnPlatformCreditTable().migrateDatabase(connection)
        dao = PlatformAddressActivityDAO(connection: connection)
    }

    override func tearDown() {
        dao = nil
        super.tearDown()
    }

    // MARK: - Helpers

    /// One read of the wallet's balances, as the sync coordinator hands it
    /// to the recorder. `synced` false is a read before the wallet's first
    /// finished Platform sync pass.
    private func read(_ walletId: Data, _ balancesDuffs: [String: Int64], synced: Bool = true) {
        let addresses = balancesDuffs.sorted { $0.key < $1.key }.enumerated().map { index, entry in
            DerivedPlatformAddress(
                address: entry.key, accountIndex: 0, addressIndex: UInt32(index), isUsed: entry.value > 0,
                balance: UInt64(entry.value) * PlatformAddressActivityUnitPolicy.creditsPerDuff)
        }
        PlatformAddressActivityRecorder.observe(
            addresses: addresses, walletId: walletId, networkRaw: testnet,
            afterCompletedSyncPass: synced, dao: dao,
            isOwnOperation: { _, _ in false })
    }

    private func received(_ walletId: Data) -> [Int64] {
        dao.activities(walletId: walletId, networkRaw: testnet).map(\.amountDuffs)
    }

    private func remove(_ walletId: Data) throws {
        try SwiftDashSDKWalletWiper.deleteWalletFromSDK(
            walletId,
            deleteWallet: { _ in },
            clearAppState: { _ in },
            scope: "testnet",
            platformActivity: dao)
    }

    /// A wallet restored from its phrase: the first reads find zero, then a
    /// finished sync pass finds what the wallet holds.
    private func restore(_ walletId: Data, holding balancesDuffs: [String: Int64]) {
        dao.startLedger(walletId: walletId, networkRaw: testnet, isImported: true)
        let zeroes = balancesDuffs.mapValues { _ in Int64(0) }
        read(walletId, zeroes, synced: false)
        read(walletId, zeroes, synced: false)
        read(walletId, balancesDuffs)
    }

    // MARK: - Restoring the same wallet

    func testShouldShowNoRowsAndNoReceivedWhenTheSameWalletIsRestored() throws {
        restore(walletA, holding: [address: standing - 1_000])
        read(walletA, [address: standing])
        XCTAssertEqual(received(walletA), [1_000])

        try remove(walletA)
        XCTAssertEqual(received(walletA), [])
        XCTAssertEqual(dao.baselineBalances(walletId: walletA, networkRaw: testnet), [:])

        restore(walletA, holding: [address: standing])

        XCTAssertEqual(received(walletA), [])
        XCTAssertEqual(dao.baselineBalances(walletId: walletA, networkRaw: testnet), [address: standing])
    }

    func testShouldRecordAPaymentThatArrivesAfterTheRestore() throws {
        restore(walletA, holding: [address: standing])
        try remove(walletA)
        restore(walletA, holding: [address: standing])

        read(walletA, [address: standing + 2_500])

        XCTAssertEqual(received(walletA), [2_500])
    }

    /// The rows a version without the removal cleanup left behind, and the
    /// baseline with them: importing the phrase drops both.
    func testShouldDropRowsLeftBehindByAnEarlierRemovalWhenTheWalletIsImported() {
        dao.insertActivity(
            walletId: walletA, networkRaw: testnet, address: address,
            amountDuffs: 1_000, balanceAfterDuffs: standing)
        dao.upsertBaseline(walletId: walletA, networkRaw: testnet, address: address, balanceDuffs: standing)

        restore(walletA, holding: [address: standing])

        XCTAssertEqual(received(walletA), [])
    }

    /// Without any cleanup at all: a kept baseline is neither lowered by the
    /// zero a restored wallet reads first, nor does the balance returning
    /// count as a payment.
    func testShouldNotLowerAKeptBaselineFromAReadBeforeTheFirstSyncPass() {
        dao.upsertBaseline(walletId: walletA, networkRaw: testnet, address: address, balanceDuffs: standing)

        read(walletA, [address: 0], synced: false)
        XCTAssertEqual(dao.baselineBalances(walletId: walletA, networkRaw: testnet), [address: standing])
        read(walletA, [address: standing])

        XCTAssertEqual(received(walletA), [])
    }

    // MARK: - Restoring a different wallet

    func testShouldShowNoRowsOfTheRemovedWalletWhenADifferentWalletIsRestored() throws {
        restore(walletA, holding: [address: standing - 1_000])
        read(walletA, [address: standing])
        XCTAssertEqual(received(walletA), [1_000])

        try remove(walletA)
        restore(walletB, holding: [otherAddress: 40_000])

        XCTAssertEqual(received(walletA), [])
        XCTAssertEqual(received(walletB), [])
        XCTAssertEqual(dao.baselineBalances(walletId: walletB, networkRaw: testnet), [otherAddress: 40_000])
    }

    func testShouldKeepAnotherWalletsRowsWhenAWalletIsRemoved() throws {
        restore(walletA, holding: [address: standing])
        restore(walletB, holding: [otherAddress: 40_000])
        read(walletB, [otherAddress: 41_000])

        try remove(walletA)

        XCTAssertEqual(received(walletB), [1_000])
        XCTAssertEqual(dao.baselineBalances(walletId: walletB, networkRaw: testnet), [otherAddress: 41_000])
    }

    /// One wallet id covers every devnet scope: a sweep of one scope's rows
    /// leaves the ledger to the deletion that removes the wallet itself.
    func testShouldKeepTheLedgerWhileTheWalletStaysOnAnotherScope() throws {
        restore(walletA, holding: [address: standing])
        read(walletA, [address: standing + 700])

        try SwiftDashSDKWalletWiper.deleteWalletFromSDK(
            walletA,
            deleteWallet: { _ in },
            clearAppState: { _ in },
            keepsWalletOnAnotherScope: true,
            scope: "devnet-one",
            platformActivity: dao)

        XCTAssertEqual(received(walletA), [700])
    }

    /// The ledger goes first: when it cannot be deleted the wallet is left
    /// as it was, for a retry.
    func testShouldLeaveTheWalletWhenItsLedgerCouldNotBeDeleted() throws {
        // No tables, so every delete fails.
        let broken = PlatformAddressActivityDAO(connection: try Connection(.inMemory))
        var walletDeleted = false

        XCTAssertThrowsError(try SwiftDashSDKWalletWiper.deleteWalletFromSDK(
            walletA,
            deleteWallet: { _ in walletDeleted = true },
            clearAppState: { _ in },
            scope: "testnet",
            platformActivity: broken))

        XCTAssertFalse(walletDeleted)
    }

    /// A wallet whose deletion failed after its ledger went: no row comes
    /// back, and the balance it still holds is not a payment.
    func testShouldNotRecordTheStandingBalanceWhenTheWalletOutlivesItsLedger() {
        restore(walletA, holding: [address: standing])
        read(walletA, [address: standing + 700])

        XCTAssertThrowsError(try SwiftDashSDKWalletWiper.deleteWalletFromSDK(
            walletA,
            deleteWallet: { _ in throw SwiftDashSDKWalletDeletionError.walletDeletionIncomplete },
            clearAppState: { _ in },
            scope: "testnet",
            platformActivity: dao))
        read(walletA, [address: standing + 700])

        XCTAssertEqual(received(walletA), [])
        XCTAssertEqual(dao.baselineBalances(walletId: walletA, networkRaw: testnet), [address: standing + 700])
    }

    // MARK: - A fresh wallet

    func testShouldShowReceivedWhenAFreshWalletIsPaidBeforeItsFirstSyncPass() throws {
        try remove(walletA)
        dao.startLedger(walletId: walletB, networkRaw: testnet, isImported: false)
        read(walletB, [otherAddress: 0], synced: false)

        // The payment is already there when the first pass finishes.
        read(walletB, [otherAddress: 50_000])

        XCTAssertEqual(received(walletB), [50_000])
    }

    func testShouldShowReceivedWhenAFreshWalletIsPaidAfterItsFirstSyncPass() {
        dao.startLedger(walletId: walletB, networkRaw: testnet, isImported: false)
        read(walletB, [otherAddress: 0], synced: false)
        read(walletB, [otherAddress: 0])

        read(walletB, [otherAddress: 50_000])
        read(walletB, [otherAddress: 50_000])

        XCTAssertEqual(received(walletB), [50_000])
    }

    /// A wallet the ledger was never started for (one that predates the
    /// marker): the first finished pass is its baseline, the next payment
    /// is recorded.
    func testShouldSeedFromTheFirstSyncPassWhenNoLedgerWasStarted() {
        read(walletB, [otherAddress: 0], synced: false)
        read(walletB, [otherAddress: 30_000])
        XCTAssertEqual(received(walletB), [])

        read(walletB, [otherAddress: 80_000])

        XCTAssertEqual(received(walletB), [50_000])
    }

    // MARK: - Full wipe

    func testShouldDeleteEveryWalletsLedgerOnAFullWipe() {
        restore(walletA, holding: [address: standing])
        read(walletA, [address: standing + 700])
        dao.startLedger(walletId: walletB, networkRaw: testnet, isImported: false)
        read(walletB, [otherAddress: 50_000])

        XCTAssertTrue(dao.deleteAll())

        XCTAssertEqual(received(walletA), [])
        XCTAssertEqual(received(walletB), [])
        XCTAssertEqual(dao.baselineBalances(walletId: walletA, networkRaw: testnet), [:])
        XCTAssertEqual(dao.baselineBalances(walletId: walletB, networkRaw: testnet), [:])
    }

    // MARK: - The recorder as the sync coordinator calls it

    func testShouldRecordThroughTheCoordinatorsEntryOnlyAfterTheWalletsCheckpoint() throws {
        let container = try DashModelContainer.inMemoryWithoutCloudKit()
        func coordinatorRead(_ balanceDuffs: Int64) {
            PlatformAddressActivityRecorder.observe(
                addresses: [DerivedPlatformAddress(
                    address: address, accountIndex: 0, addressIndex: 0, isUsed: true,
                    balance: UInt64(balanceDuffs) * PlatformAddressActivityUnitPolicy.creditsPerDuff)],
                walletId: walletA, network: .testnet, container: container, dao: dao)
        }

        coordinatorRead(0)
        XCTAssertEqual(dao.baselineBalances(walletId: walletA, networkRaw: testnet), [:])

        container.mainContext.insert(PersistentPlatformAddressesSyncState(
            walletId: walletA, network: .testnet, syncHeight: 1_234, syncTimestamp: 0, lastKnownRecentBlock: 0))
        try container.mainContext.save()
        coordinatorRead(standing)
        XCTAssertEqual(received(walletA), [])
        XCTAssertEqual(dao.baselineBalances(walletId: walletA, networkRaw: testnet), [address: standing])

        coordinatorRead(standing + 2_500)
        XCTAssertEqual(received(walletA), [2_500])
    }

    // MARK: - The finished-pass reading

    func testShouldCountASyncPassAsFinishedOnlyFromTheWalletsOwnCheckpoint() throws {
        let container = try DashModelContainer.inMemoryWithoutCloudKit()
        let context = container.mainContext
        XCTAssertFalse(PlatformAddressActivityRecorder.hasCompletedSyncPass(walletId: walletA, container: container))

        // Rust rewinds the position to zero for a resync.
        let checkpoint = PersistentPlatformAddressesSyncState(
            walletId: walletA, network: .testnet, syncHeight: 0, syncTimestamp: 0, lastKnownRecentBlock: 0)
        context.insert(checkpoint)
        try context.save()
        XCTAssertFalse(PlatformAddressActivityRecorder.hasCompletedSyncPass(walletId: walletA, container: container))

        checkpoint.syncHeight = 1_234
        try context.save()
        XCTAssertTrue(PlatformAddressActivityRecorder.hasCompletedSyncPass(walletId: walletA, container: container))
        XCTAssertFalse(PlatformAddressActivityRecorder.hasCompletedSyncPass(walletId: walletB, container: container))

        // The SDK deletes the checkpoint with the wallet.
        context.delete(checkpoint)
        try context.save()
        XCTAssertFalse(PlatformAddressActivityRecorder.hasCompletedSyncPass(walletId: walletA, container: container))
    }
}
