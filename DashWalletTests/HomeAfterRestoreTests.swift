//
//  HomeAfterRestoreTests.swift
//  DashWalletTests
//
//  Copyright © 2026 Dash Core Group. All rights reserved.
//

import Combine
import CoreData
import SwiftData
import SwiftDashSDK
import XCTest
@testable import dashpay

/// Home after a reset or a restore: a Core → Shielded transfer has one row,
/// the rows follow the lock lookup, and the username gets its star back.
@MainActor
final class HomeAfterRestoreTests: XCTestCase {
    private let walletId = Data(repeating: 0xA1, count: 32)
    /// The pool fee of a two-action transfer: 0.00164114 DASH.
    private let fee: UInt64 = 164_114_000

    private func bytes(_ value: UInt8) -> Data { Data(repeating: value, count: 32) }

    // MARK: - Matching the wallet's own outputs with its locks

    private func covered(
        rows: [(id: UInt8, own: [UInt64])], locks: [(UInt8, UInt64)], expected: UInt64?
    ) -> Set<Data> {
        RestoredShieldingMatchPolicy.coveredEntryIds(
            rows: rows.map { .init(entryId: bytes($0.id), date: nil, ownNoteCredits: $0.own) },
            locks: locks.map { .init(txid: bytes($0.0), amountDuffs: $0.1, date: Date(), isPending: false) },
            expectedFeeCredits: expected)
    }

    func testAnOwnNoteThatIsALockLessTheFeeIsCovered() {
        for expected in [fee, nil] {
            XCTAssertEqual(
                covered(rows: [(1, [10_000_000_000])], locks: [(9, 10_164_114)], expected: expected), [bytes(1)])
        }
        // The fee was different when the transfer was made.
        XCTAssertEqual(covered(rows: [(1, [10_000_000_000])], locks: [(9, 10_213_000)], expected: fee), [bytes(1)])
        // A batch of 16 actions at protocol 16.
        XCTAssertEqual(covered(rows: [(1, [10_000_000_000])], locks: [(9, 11_030_000)], expected: fee), [bytes(1)])
    }

    func testANoteNoLockCanExplainKeepsItsRow() {
        let lock: UInt64 = 10_164_114
        XCTAssertEqual(covered(rows: [(1, [10_000_000_000])], locks: [], expected: fee), [])
        XCTAssertEqual(covered(rows: [(1, [lock * 1_000])], locks: [(9, lock)], expected: fee), [], "no fee was paid")
        XCTAssertEqual(covered(rows: [(1, [lock * 1_000 + 1])], locks: [(9, lock)], expected: fee), [], "above the lock")
        XCTAssertEqual(covered(rows: [(1, [8_000_000_000])], locks: [(9, lock)], expected: fee), [], "too far below it")
        XCTAssertEqual(covered(rows: [(1, [0])], locks: [(9, 100_000)], expected: fee), [], "an unknown amount")
        XCTAssertEqual(covered(rows: [(1, [])], locks: [(9, lock)], expected: fee), [], "not the wallet's own")
    }

    func testALockCoversOneRowAtMost() {
        let rows: [(id: UInt8, own: [UInt64])] = [(1, [10_000_000_000]), (2, [10_000_000_000])]
        XCTAssertEqual(covered(rows: rows, locks: [(9, 10_164_114)], expected: fee).count, 1)
        XCTAssertEqual(
            covered(rows: rows, locks: [(8, 10_164_114), (9, 10_164_114)], expected: fee), [bytes(1), bytes(2)])
    }

    func testALockTakesTheNoteWhoseFeeIsTheExpectedOne() {
        // Note 2 came from the Platform balance and lands close to the lock's amount.
        XCTAssertEqual(
            covered(rows: [(1, [10_000_000_000]), (2, [10_100_000_000])], locks: [(9, 10_164_114)], expected: fee),
            [bytes(1)])
    }

    /// The scan puts the wallet's own outputs of one batch into one row.
    func testARowOfSeveralNotesNeedsALockForEach() {
        let row: (id: UInt8, own: [UInt64]) = (1, [10_000_000_000, 5_000_000_000])
        XCTAssertEqual(covered(rows: [row], locks: [(8, 10_164_114), (9, 5_164_114)], expected: fee), [bytes(1)])
        XCTAssertEqual(covered(rows: [row], locks: [(8, 10_164_114)], expected: fee), [])
    }

    // MARK: - The history

    private func makeContainer() throws -> ModelContainer {
        try ModelContainer(
            for: Schema(DashModelContainer.modelTypes),
            configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
    }

    /// A row as the scan stores it: one note, `id` its commitment too. An own
    /// output is also among the notes the wallet sent, and listed twice.
    private func addRow(
        _ id: UInt8, credits: UInt64, isOwn: Bool, kindTag: Int = 2, direction: Int? = nil,
        amount: UInt64? = nil, createdAtMs: UInt64 = 0,
        to container: ModelContainer
    ) throws {
        let context = container.mainContext
        context.insert(PersistentShieldedNote(
            walletId: walletId, accountIndex: 0, position: UInt64(id), cmx: bytes(id), nullifier: bytes(id),
            blockHeight: 1, isSpent: false, value: credits, noteData: Data()))
        if isOwn {
            context.insert(PersistentShieldedOutgoingNote(
                walletId: walletId, accountIndex: 0, cmx: bytes(id), recipient: Data(repeating: 1, count: 43),
                value: credits, memo: Data(), blockHeight: 1))
        }
        context.insert(PersistentShieldedActivity(
            walletId: walletId, accountIndex: 0, entryId: bytes(id),
            kindTag: kindTag, direction: direction ?? (kindTag == 2 ? 0 : 1), status: 1, amount: amount ?? credits, fee: 0, hasFee: false,
            blockHeight: 0, hasBlockHeight: false, createdAtMs: createdAtMs,
            identityId: Data(), counterparty: Data(), memo: Data(),
            noteCmxs: isOwn ? bytes(id) + bytes(id) : bytes(id), spentNullifiers: Data()))
        try context.save()
    }

    /// The rows Home adds for `container` next to the Core transaction of one
    /// Core → Shielded transfer, whose lock is in the shared lookup meanwhile.
    private func items(
        in container: ModelContainer, lockDuffs: UInt64, status: AssetLockStatus = .consumed, transactionDate: Date = Date()
    ) throws -> [ShieldedActivityItem] {
        let lookup = ShieldedTxLookup.shared
        let saved = Dictionary(uniqueKeysWithValues: lookup.allEntries().map { ($0.txidHex, $0.info) })
        defer { lookup.store(saved) }
        let txid = bytes(0x77)
        lookup.store([Transaction.displayHex(txid): .init(
            amountDuffs: lockDuffs, statusRaw: status.rawValue, vout: 0,
            fundingTypeRaw: 5, walletId: walletId, drainOperation: nil)])
        let suite = "home-after-restore-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        return SwiftDashSDKWalletSource.fetchShieldedActivity(
            container: container, walletId: walletId,
            coreTransactions: [Transaction(
                syntheticTxid: txid, directionRaw: 2, netAmount: 0, fee: nil, contextRaw: 3, date: transactionDate)],
            shieldingFeeCredits: fee,
            withdrawalStore: ShieldedWithdrawalStore(defaults: defaults))
    }

    func testARestoredCoreToShieldedTransferHasOneRow() throws {
        let container = try makeContainer()
        try addRow(1, credits: 10_000_000_000, isOwn: true, to: container)
        for status in [AssetLockStatus.consumed, .recoveredFromChain] {
            XCTAssertEqual(
                try items(in: container, lockDuffs: 10_164_114, status: status).map(\.entryId), [], "\(status)")
        }
    }

    /// The payment has the amount of the wallet's own transfer, whose note the
    /// scan put into another row.
    func testAPaymentOfTheAmountOfAnOwnTransferKeepsItsRow() throws {
        let container = try makeContainer()
        try addRow(1, credits: 5_000_000_000, isOwn: true, kindTag: 7, to: container)
        try addRow(2, credits: 5_000_000_000, isOwn: false, to: container)
        XCTAssertEqual(Set(try items(in: container, lockDuffs: 5_164_114).map(\.entryId)), [bytes(1), bytes(2)])
    }

    /// Received shortly before the wallet's own transfer, of any amount.
    func testAPaymentWithADateNearAnOwnTransferKeepsItsRow() throws {
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        for credits: UInt64 in [1_000_000_000, 5_000_000_000, 5_164_114_000] {
            let container = try makeContainer()
            try addRow(1, credits: credits, isOwn: false, createdAtMs: 1_799_999_400_000, to: container)
            XCTAssertEqual(
                try items(in: container, lockDuffs: 5_164_114, transactionDate: date).map(\.entryId), [bytes(1)])
        }
    }

    func testAPendingLockHasCreditedNothing() throws {
        let container = try makeContainer()
        try addRow(1, credits: 10_000_000_000, isOwn: true, to: container)
        XCTAssertEqual(
            try items(in: container, lockDuffs: 10_164_114, status: .chainLocked).map(\.entryId), [bytes(1)])
    }

    /// The lock belongs to the own row with a date near it, so the one without
    /// a date came from elsewhere.
    func testARowWithADateTakesTheLockFirst() throws {
        let container = try makeContainer()
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        try addRow(1, credits: 10_000_000_000, isOwn: true, to: container)
        try addRow(2, credits: 10_000_000_000, isOwn: true, createdAtMs: 1_800_000_000_000, to: container)
        XCTAssertEqual(
            try items(in: container, lockDuffs: 10_164_114, transactionDate: date).map(\.entryId), [bytes(1)])
        XCTAssertEqual(
            Set(try items(in: container, lockDuffs: 10_164_114, transactionDate: date.addingTimeInterval(90_000))
                .map(\.entryId)), [bytes(2)], "a lock of another day is not the dated row's")
    }

    /// The scan lists an own output twice and may leave the amount open.
    func testANoteListedTwiceCountsOnce() throws {
        let container = try makeContainer()
        try addRow(1, credits: 5_000_000_000, isOwn: true, amount: 0, to: container)
        XCTAssertEqual(try items(in: container, lockDuffs: 1).map(\.amountDuffs), [5_000_000])
    }

    // MARK: - An amount the wallet does not know

    /// The scan stores zero for a spend whose amount it cannot tell. Its notes
    /// are the change, and the wallet's own deposits of the same batch.
    func testARestoredSpendIsNotGivenTheSumOfItsNotes() throws {
        for isOwn in [true, false] {
            let container = try makeContainer()
            try addRow(1, credits: 218_337_856_000, isOwn: isOwn, kindTag: 7, amount: 0, to: container)
            let item = try XCTUnwrap(try items(in: container, lockDuffs: 1).first)
            XCTAssertNil(item.amountDuffs)
            XCTAssertNil(item.signedDashAmount)
            XCTAssertNil(item.fiatAmount)
            XCTAssertNotEqual(item.restoredNote, restoredTypeNote, "the card says that the amount is missing too")
            XCTAssertNotNil(item.restoredNote)
        }
    }

    /// A change the scan could not link to its spend looks like a transfer to
    /// the wallet itself: the stored amount is the sum of the notes.
    func testAnUnlinkedSpendHasNoAmount() throws {
        let container = try makeContainer()
        try addRow(1, credits: 130_000_000_000, isOwn: true, kindTag: 7, direction: 2, to: container)
        XCTAssertEqual(try items(in: container, lockDuffs: 1).map(\.amountDuffs), [nil])
    }

    func testARestoredSpendWithARecordedAmountKeepsIt() throws {
        let container = try makeContainer()
        try addRow(1, credits: 30_000_000_000, isOwn: true, kindTag: 7, amount: 19_000_000_000, to: container)
        let item = try XCTUnwrap(try items(in: container, lockDuffs: 1).first)
        XCTAssertEqual(item.signedDashAmount, -19_000_000)
        XCTAssertNotNil(item.fiatAmount)
        XCTAssertEqual(item.restoredNote, restoredTypeNote)
    }

    private var restoredTypeNote: String {
        String(localized: "Restored wallets can't always recover the operation type. This entry was reconstructed from on-chain note data.")
    }

    // MARK: - Refreshing

    func testAChangedLockLookupAsksForAReload() {
        let lookup = ShieldedTxLookup()
        var changes = 0
        let observation = HomeViewModel.lockReadingChanges(lookup: lookup).sink { changes += 1 }
        defer { observation.cancel() }
        let pending = ShieldedTxLookup.ShieldedLockInfo(
            amountDuffs: 1_000, statusRaw: 3, vout: 0, fundingTypeRaw: 5, walletId: walletId, drainOperation: nil)
        lookup.store(["aa": pending])
        XCTAssertEqual(changes, 1)
        lookup.store(["aa": pending])
        XCTAssertEqual(changes, 1, "nothing changed")
        ShieldedTxLookup().store(["bb": pending])
        XCTAssertEqual(changes, 1, "another lookup")
    }

    func testOnlyASaveOfALockRefreshesTheLookup() throws {
        let container = try makeContainer()
        var saves: [Bool] = []
        let observation = NotificationCenter.default.publisher(for: .NSManagedObjectContextDidSave)
            .sink { saves.append(HomeViewModel.saveTouchesAssetLocks($0)) }
        defer { observation.cancel() }

        container.mainContext.insert(PersistentWallet(walletId: walletId))
        try container.mainContext.save()
        XCTAssertFalse(saves.contains(true))

        let lock = PersistentAssetLock(
            outPointHex: "aa:0", walletId: walletId, transactionBytes: Data(), fundingTypeRaw: 5,
            identityIndexRaw: 0, amountDuffs: 1_000, statusRaw: 3)
        container.mainContext.insert(lock)
        try container.mainContext.save()
        XCTAssertEqual(saves.last, true)

        saves = []
        lock.statusRaw = 4
        try container.mainContext.save()
        XCTAssertEqual(saves.last, true)
    }
}
