//
//  ShieldedBalanceHoldTests.swift
//  DashWalletTests
//
//  The one hold predicate (identity-shielded data-model «Hold predicate», AC-06, AC-10, AC-17): a
//  transfer holds the balances it touches while it is pending, and after its outcome until a sync has
//  found its own outputs (the change, and the paid output when it went to an account of the wallet) in
//  the note store. Failed rows, rows rebuilt from a sync and transfers with no own outputs hold nothing.
//

@testable import dashpay
import Foundation
import SwiftDashSDK
import SwiftData
import XCTest

final class ShieldedBalanceHoldTests: XCTestCase {
    private let walletId = Data(repeating: 0x71, count: 32)
    private let identityAccount = IdentityShieldedAccountStore.accountBase + 1
    private let ownAddress = Data(repeating: 0xA0, count: 43)
    private let otherAddress = Data(repeating: 0xB0, count: 43)
    private let paidCmx: UInt8 = 0xC1
    private let changeCmx: UInt8 = 0xC2
    private let spentNullifier: UInt8 = 0xE1
    private let amount: UInt64 = 600
    private let fee: UInt64 = 100

    private let otherIdentityAccount = IdentityShieldedAccountStore.accountBase + 2
    private var candidates: [UInt32] { [0, identityAccount, otherIdentityAccount] }

    private func owner(_ address: Data) -> ShieldedAddressOwner {
        address == ownAddress ? .own(identityAccount) : .notOwn
    }

    private func row(
        account: UInt32 = 0, kind: Int = 3, status: Int = 1, amount rowAmount: UInt64? = nil, hasFee: Bool = true,
        counterparty: Data? = nil,
        cmxs: [UInt8]? = nil, nullifiers: [UInt8]? = nil, createdAtMs: UInt64 = 1_800_000_000_000, entry: UInt8 = 1,
        wallet: Data? = nil
    ) -> PersistentShieldedActivity {
        PersistentShieldedActivity(
            walletId: wallet ?? walletId, accountIndex: account, entryId: Data(repeating: entry, count: 32),
            kindTag: kind, direction: 1, status: status, amount: rowAmount ?? amount, fee: hasFee ? fee : 0,
            hasFee: hasFee,
            blockHeight: 0, hasBlockHeight: false, createdAtMs: createdAtMs, identityId: Data(),
            counterparty: counterparty ?? ownAddress, memo: Data(),
            noteCmxs: Data((cmxs ?? [paidCmx, changeCmx]).flatMap { Array(repeating: $0, count: 32) }),
            spentNullifiers: Data((nullifiers ?? [spentNullifier]).flatMap { Array(repeating: $0, count: 32) }))
    }

    private func note(
        account: UInt32, cmx: UInt8, nullifier: UInt8, value: UInt64, spent: Bool = false, wallet: Data? = nil
    ) -> PersistentShieldedNote {
        PersistentShieldedNote(
            walletId: wallet ?? walletId, accountIndex: account, position: UInt64(cmx),
            cmx: Data(repeating: cmx, count: 32), nullifier: Data(repeating: nullifier, count: 32),
            blockHeight: 1, isSpent: spent, value: value, noteData: Data())
    }

    /// The note the transfer spent, still in the store with its value.
    private func spentNote(value: UInt64 = 1000) -> PersistentShieldedNote {
        note(account: 0, cmx: 0xD1, nullifier: spentNullifier, value: value, spent: true)
    }

    private func held(
        _ rows: [PersistentShieldedActivity], _ notes: [PersistentShieldedNote]
    ) -> [UInt32: ShieldedBalanceHold] {
        ShieldedBalanceHoldPredicate.heldAccounts(rows: rows, notes: notes, candidates: candidates, owner: owner)
    }

    private var since: Date { Date(timeIntervalSince1970: 1_800_000_000) }

    // MARK: Two-output own transfer (change + paid output into the identity account)

    func testTwoOutputOwnTransferHoldsSourceAndTargetUntilBothOutputsAreFound() {
        let notes = [spentNote()]
        XCTAssertEqual(
            held([row()], notes),
            [0: ShieldedBalanceHold(reason: .awaitingScan, since: since),
             identityAccount: ShieldedBalanceHold(reason: .awaitingScan, since: since)])
    }

    func testTwoOutputOwnTransferStaysHeldWhenOneOutputIsFound() {
        let notes = [spentNote(), note(account: 0, cmx: changeCmx, nullifier: 0xF2, value: 300)]
        XCTAssertEqual(Set(held([row()], notes).keys), [0, identityAccount])
    }

    func testTwoOutputOwnTransferHoldsNothingOnceBothOutputsAreFound() {
        let notes = [
            spentNote(),
            note(account: 0, cmx: changeCmx, nullifier: 0xF2, value: 300),
            note(account: identityAccount, cmx: paidCmx, nullifier: 0xF1, value: amount),
        ]
        XCTAssertEqual(held([row()], notes), [:])
    }

    // MARK: Max: no change, the destination alone

    func testMaxOwnTransferHoldsUntilTheDestinationAloneIsFound() {
        let maxRow = row(cmxs: [paidCmx])
        let spent = spentNote(value: amount + fee)
        XCTAssertEqual(Set(held([maxRow], [spent]).keys), [0, identityAccount])
        let found = note(account: identityAccount, cmx: paidCmx, nullifier: 0xF1, value: amount)
        XCTAssertEqual(held([maxRow], [spent, found]), [:])
    }

    // MARK: Payment to someone else: the change alone

    func testPaymentToSomeoneElseHoldsTheSourceUntilItsChangeAloneIsFound() {
        let payment = row(counterparty: otherAddress)
        XCTAssertEqual(
            held([payment], [spentNote()]), [0: ShieldedBalanceHold(reason: .awaitingScan, since: since)],
            "only the source is held; the paid output never enters the note store")
        let change = note(account: 0, cmx: changeCmx, nullifier: 0xF2, value: 300)
        XCTAssertEqual(held([payment], [spentNote(), change]), [:])
    }

    func testMaxPaymentToSomeoneElseHoldsNothing() {
        let payment = row(counterparty: otherAddress, cmxs: [paidCmx])
        XCTAssertEqual(held([payment], [spentNote(value: amount + fee)]), [:])
    }

    func testNonAddressCounterpartyIsNeverAskedAndIsNotOwn() {
        let script = Data(repeating: 0x76, count: 25)
        var asked: [Data] = []
        let result = ShieldedBalanceHoldPredicate.heldAccounts(
            rows: [row(counterparty: script)], notes: [spentNote()],
            candidates: candidates, owner: { asked.append($0); return .own(0) })
        XCTAssertEqual(Set(result.keys), [0])
        XCTAssertEqual(asked, [], "only a 43-byte address can be an account of the wallet")
    }

    func testAKindWhoseAmountIsTheFeeCountsTheFeeOnceForItsChange() {
        let request = row(kind: 14, amount: fee, counterparty: Data(repeating: 0x55, count: 32), cmxs: [changeCmx])
        XCTAssertEqual(
            Set(held([request], [spentNote(value: fee + 50)]).keys), [0],
            "a contact request's amount is its fee, not a second charge: 50 came back as change")
    }

    // MARK: Pending, Failed, rebuilt

    func testPendingHoldsSourceAndOwnTargetEvenWhenItsOutputsAreFound() {
        let notes = [
            spentNote(),
            note(account: 0, cmx: changeCmx, nullifier: 0xF2, value: 300),
            note(account: identityAccount, cmx: paidCmx, nullifier: 0xF1, value: amount),
        ]
        XCTAssertEqual(
            held([row(status: 0)], notes),
            [0: ShieldedBalanceHold(reason: .pending, since: since),
             identityAccount: ShieldedBalanceHold(reason: .pending, since: since)])
    }

    func testFailedHoldsNothing() {
        XCTAssertEqual(held([row(status: 2)], [spentNote()]), [:])
    }

    func testRowRebuiltFromASyncHoldsNothing() {
        XCTAssertEqual(held([row(hasFee: false, cmxs: [])], [spentNote()]), [:])
    }

    func testRowWithNoSpentNullifiersIsNotASpendAndHoldsNothing() {
        XCTAssertEqual(held([row(nullifiers: [])], [spentNote()]), [:])
    }

    func testAnUnknownOrUnrecognisedStatusHoldsUntilItsOwnOutputsAreFound() {
        for status in [3, 9] {
            XCTAssertEqual(
                Set(held([row(status: status)], [spentNote()]).keys), [0, identityAccount], "status \(status)")
        }
    }

    // MARK: Several rows on one account

    func testPendingWinsAndTheOldestHeldRowGivesTheStartTime() {
        let older = row(status: 1, counterparty: otherAddress, createdAtMs: 1_700_000_000_000, entry: 1)
        let newer = row(status: 0, counterparty: otherAddress, createdAtMs: 1_800_000_000_000, entry: 2)
        XCTAssertEqual(
            held([newer, older], [spentNote()]),
            [0: ShieldedBalanceHold(reason: .pending, since: Date(timeIntervalSince1970: 1_700_000_000))])
    }

    func testAnIdentityAccountSourceIsHeldLikeShielded() {
        let reverse = row(account: identityAccount, counterparty: otherAddress)
        let spent = note(account: identityAccount, cmx: 0xD1, nullifier: spentNullifier, value: 1000, spent: true)
        XCTAssertEqual(Set(held([reverse], [spent]).keys), [identityAccount])
    }

    // MARK: Fail closed on unknown ownership, ask only rows that can still hold (T89, EF4, EF5)

    func testUnknownOwnershipKeepsTheSourceAndEveryCandidateHeldAfterTheChangeIsFound() {
        let notes = [spentNote(), note(account: 0, cmx: changeCmx, nullifier: 0xF2, value: 300)]
        let result = ShieldedBalanceHoldPredicate.heldAccounts(
            rows: [row()], notes: notes, candidates: candidates, owner: { _ in .unknown })
        XCTAssertEqual(Set(result.keys), Set(candidates), "the paid output may be the wallet's: no early end")
    }

    func testAPendingRowWithUnknownOwnershipHoldsEveryCandidate() {
        let result = ShieldedBalanceHoldPredicate.heldAccounts(
            rows: [row(status: 0)], notes: [spentNote()], candidates: candidates, owner: { _ in .unknown })
        XCTAssertEqual(Set(result.keys), Set(candidates))
    }

    func testARowWhoseOutputsAreAllFoundAsksNoOwnership() {
        var asked = 0
        let notes = [
            spentNote(),
            note(account: 0, cmx: changeCmx, nullifier: 0xF2, value: 300),
            note(account: identityAccount, cmx: paidCmx, nullifier: 0xF1, value: amount),
        ]
        let result = ShieldedBalanceHoldPredicate.heldAccounts(
            rows: [row(), row(status: 2, entry: 2), row(hasFee: false, entry: 3)], notes: notes,
            candidates: candidates, owner: { _ in asked += 1; return .unknown })
        XCTAssertEqual(result, [:])
        XCTAssertEqual(asked, 0, "settled rows with every output found, Failed and rebuilt rows ask nothing")
    }

    // MARK: Integration over the real row schema

    @MainActor
    func testTheStoredRowsGiveTheSameAnswerInAFreshRead() throws {
        let configuration = ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        let container = try ModelContainer(for: DashModelContainer.schema, configurations: [configuration])
        let writer = ModelContext(container)
        let otherWallet = Data(repeating: 0x72, count: 32)
        writer.insert(row(entry: 1))
        writer.insert(row(status: 0, counterparty: otherAddress, entry: 2, wallet: otherWallet))
        writer.insert(spentNote())
        writer.insert(note(account: 0, cmx: changeCmx, nullifier: 0xF2, value: 300))
        try writer.save()

        let expected: [UInt32: ShieldedBalanceHold] = [
            0: ShieldedBalanceHold(reason: .awaitingScan, since: since),
            identityAccount: ShieldedBalanceHold(reason: .awaitingScan, since: since),
        ]
        XCTAssertEqual(
            ShieldedBalanceHoldPredicate.read(
                in: writer, walletId: walletId, candidates: candidates, owner: owner),
            expected)
        XCTAssertEqual(
            ShieldedBalanceHoldPredicate.read(
                in: ModelContext(container), walletId: walletId, candidates: candidates, owner: owner),
            expected, "a fresh read of the same rows, as after a relaunch")
    }

    // MARK: A failed read never ends a hold (precheck P1)

    private struct FetchFailure: Error {}

    func testAFailedRowFetchIsNoEmptyRead() {
        let read = ShieldedBalanceHoldPredicate.read(
            rows: { throw FetchFailure() }, notes: { [] }, candidates: candidates, owner: owner)
        XCTAssertNil(read, "a failed fetch of the rows is not an empty store")
    }

    func testAFailedNoteFetchIsNoEmptyRead() {
        let read = ShieldedBalanceHoldPredicate.read(
            rows: { [self.row()] }, notes: { throw FetchFailure() }, candidates: candidates, owner: owner)
        XCTAssertNil(read, "a failed fetch of the notes is not an empty store")
    }

    func testAFailedReadKeepsEveryPreviousHoldAndHoldsEveryCandidate() {
        let earlier = Date(timeIntervalSince1970: 1)
        let now = Date(timeIntervalSince1970: 50)
        let held = ShieldedBalanceHoldPredicate.heldAfterFailedRead(
            previous: [identityAccount: ShieldedBalanceHold(reason: .pending, since: earlier)],
            candidates: [0, identityAccount], now: now)
        XCTAssertEqual(held, [
            0: ShieldedBalanceHold(reason: .awaitingScan, since: now),
            identityAccount: ShieldedBalanceHold(reason: .pending, since: earlier),
        ])
    }
}
