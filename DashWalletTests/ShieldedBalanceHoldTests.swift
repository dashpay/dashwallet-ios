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
        wallet: Data? = nil, minNotePosition: UInt64? = nil
    ) -> PersistentShieldedActivity {
        PersistentShieldedActivity(
            walletId: wallet ?? walletId, accountIndex: account, entryId: Data(repeating: entry, count: 32),
            kindTag: kind, direction: 1, status: status, amount: rowAmount ?? amount, fee: hasFee ? fee : 0,
            hasFee: hasFee,
            blockHeight: 0, hasBlockHeight: false, createdAtMs: createdAtMs,
            minNotePosition: minNotePosition ?? 0, hasMinNotePosition: minNotePosition != nil, identityId: Data(),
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

    /// The key of the row `row(account:entry:)` builds.
    private func key(_ entry: UInt8 = 1, account: UInt32 = 0) -> ShieldedHoldRowKey {
        ShieldedHoldRowKey(accountIndex: account, entryId: Data(repeating: entry, count: 32))
    }

    // MARK: Two-output own transfer (change + paid output into the identity account)

    func testTwoOutputOwnTransferHoldsSourceAndTargetUntilBothOutputsAreFound() {
        let notes = [spentNote()]
        XCTAssertEqual(
            held([row()], notes),
            [0: ShieldedBalanceHold(reason: .awaitingScan, since: since, missingCredits: 300, rows: [key()]),
             identityAccount: ShieldedBalanceHold(
                reason: .awaitingScan, since: since, missingCredits: amount, rows: [key()])])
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
            held([payment], [spentNote()]),
            [0: ShieldedBalanceHold(reason: .awaitingScan, since: since, missingCredits: 300, rows: [key()])],
            "only the source is held; the paid output never enters the note store")
        let change = note(account: 0, cmx: changeCmx, nullifier: 0xF2, value: 300)
        XCTAssertEqual(held([payment], [spentNote(), change]), [:])
    }

    // A spent note missing from the store is no proof that there was no change: the row's own outputs decide.
    func testAPaymentWhoseSpentNoteIsNotInTheStoreHoldsUntilItsChangeIsFound() {
        let payment = row(counterparty: otherAddress)
        XCTAssertEqual(Set(held([payment], []).keys), [0], "its change is not found yet")
        let change = note(account: 0, cmx: changeCmx, nullifier: 0xF2, value: 300)
        XCTAssertEqual(held([payment], [change]), [:])
    }

    func testAnOwnTransferWhoseSpentNoteIsNotInTheStoreHoldsUntilBothOutputsAreFound() {
        let transfer = row()
        let change = note(account: 0, cmx: changeCmx, nullifier: 0xF2, value: 300)
        XCTAssertEqual(Set(held([transfer], [change]).keys), [0, identityAccount], "the paid note is not found yet")
        let paid = note(account: identityAccount, cmx: paidCmx, nullifier: 0xF1, value: amount)
        XCTAssertEqual(held([transfer], [change, paid]), [:])
    }

    func testAMaxPaymentWhoseSpentNoteIsNotInTheStoreHoldsNothing() {
        XCTAssertEqual(held([row(counterparty: otherAddress, cmxs: [paidCmx])], []), [:])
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
            [0: ShieldedBalanceHold(reason: .pending, since: since, missingCredits: 0, rows: [key()]),
             identityAccount: ShieldedBalanceHold(reason: .pending, since: since, missingCredits: 0, rows: [key()])])
    }

    func testFailedHoldsNothing() {
        XCTAssertEqual(held([row(status: 2)], [spentNote()]), [:])
    }

    func testRowRebuiltFromASyncHoldsNothing() {
        XCTAssertEqual(held([row(hasFee: false, cmxs: [])], [spentNote()]), [:])
    }

    // A sync can rebuild one row from several payments, fee included (rho linkage): it holds nothing.
    func testARebuiltRowWithAFeeFoldingSeveralPaymentsHoldsNothing() {
        let rebuilt = row(counterparty: otherAddress, cmxs: [paidCmx, 0xC3, changeCmx, 0xC4], createdAtMs: 0)
        let change = note(account: 0, cmx: changeCmx, nullifier: 0xF2, value: 300)
        XCTAssertEqual(held([rebuilt], [spentNote(), change]), [:])
    }

    // A later sync that dates the row it rebuilt keeps its note position: the row is still rebuilt and holds nothing.
    func testARebuiltRowALaterSyncDatedHoldsNothing() {
        let rebuilt = row(counterparty: otherAddress, cmxs: [paidCmx, 0xC3, changeCmx, 0xC4], minNotePosition: 5)
        XCTAssertEqual(held([rebuilt], [spentNote()]), [:])
    }

    // A payment the app sent to two people: with the spent notes' values known, the change alone decides.
    func testAPaymentToSeveralPeopleEndsOnceItsChangeIsFound() {
        let payment = row(counterparty: otherAddress, cmxs: [paidCmx, 0xC3, changeCmx])
        XCTAssertEqual(Set(held([payment], [spentNote()]).keys), [0])
        let change = note(account: 0, cmx: changeCmx, nullifier: 0xF2, value: 300)
        XCTAssertEqual(held([payment], [spentNote(), change]), [:])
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
            [0: ShieldedBalanceHold(
                reason: .pending, since: Date(timeIntervalSince1970: 1_700_000_000),
                latest: Date(timeIntervalSince1970: 1_800_000_000), missingCredits: 600, rows: [key(1), key(2)])],
            "each row's change is still to be found: the two add up")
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
            0: ShieldedBalanceHold(reason: .awaitingScan, since: since, missingCredits: 0, rows: [key()]),
            identityAccount: ShieldedBalanceHold(
                reason: .awaitingScan, since: since, missingCredits: amount, rows: [key()]),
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

    // MARK: What a hold still has to find

    /// The balance shown while held is the read balance plus what the hold still has to find: one output found
    /// leaves only the other one's value.
    func testAFoundOutputLeavesOnlyTheOtherOnesValueToFind() {
        let notes = [spentNote(), note(account: 0, cmx: changeCmx, nullifier: 0xF2, value: 300)]
        let result = held([row()], notes)
        XCTAssertEqual(result[0]?.missingCredits, 0, "the change is found")
        XCTAssertEqual(result[identityAccount]?.missingCredits, amount)
    }

    func testAMaxToAnOwnAccountHasNoChangeToFindOnTheSource() {
        let result = held([row(cmxs: [paidCmx])], [spentNote(value: amount + fee)])
        XCTAssertEqual(result[0]?.missingCredits, 0)
        XCTAssertEqual(result[identityAccount]?.missingCredits, amount)
    }

    func testAKindWhoseAmountIsTheFeeHasOnlyItsChangeToFind() {
        let request = row(kind: 14, amount: fee, counterparty: Data(repeating: 0x55, count: 32), cmxs: [changeCmx])
        XCTAssertEqual(held([request], [spentNote(value: fee + 50)])[0]?.missingCredits, 50)
    }

    /// The paid output may be any account's: no account's expected balance is known.
    func testUnknownOwnershipKnowsNoAccountsMissingCredits() {
        let result = ShieldedBalanceHoldPredicate.heldAccounts(
            rows: [row()], notes: [spentNote()], candidates: candidates, owner: { _ in .unknown })
        for account in candidates {
            XCTAssertNotNil(result[account])
            XCTAssertNil(result[account]?.missingCredits, "account \(account)")
        }
    }

    func testTheExpectedBalanceIsTheReadOnePlusWhatTheHoldStillHasToFind() {
        let state = ShieldedHoldState(
            held: [0: ShieldedBalanceHold(reason: .awaitingScan, since: since, missingCredits: 300),
                   identityAccount: ShieldedBalanceHold(reason: .pending, since: since)],
            shieldedReconciling: false)
        XCTAssertEqual(state.expectedCredits(of: 0, read: 700), 1000)
        XCTAssertNil(state.expectedCredits(of: identityAccount, read: 700), "unknown missing: no amount")
        XCTAssertNil(state.expectedCredits(of: 0, read: nil), "no read: no amount")
        XCTAssertEqual(state.expectedCredits(of: otherIdentityAccount, read: 5), 5, "not held: the read balance")
        let reconciling = ShieldedHoldState(held: [:], shieldedReconciling: true)
        XCTAssertNil(reconciling.expectedCredits(of: 0, read: 700), "develop's transient zero has no row to count")
    }

    // MARK: A figure only beside a read that no longer counts the spent notes

    /// Until the spent note is marked spent (at the settled outcome, or by a sync) a read may still count it, and
    /// adding the figure to it would count the money twice.
    func testARowWhoseSpentNoteIsNotSeenSpentYetHasNoFigure() {
        let unseen = note(account: 0, cmx: 0xD1, nullifier: spentNullifier, value: 1000, spent: false)
        let result = held([row()], [unseen])
        XCTAssertEqual(Set(result.keys), [0, identityAccount], "still held")
        XCTAssertNil(result[0]?.missingCredits, "the read still counts the spent note")
        XCTAssertNil(result[identityAccount]?.missingCredits)
        XCTAssertEqual(held([row()], [spentNote()])[0]?.missingCredits, 300, "once seen spent: the change")
    }

    func testARowWhoseSpentNoteIsNotInTheStoreHasNoFigure() {
        XCTAssertNil(held([row()], [])[0]?.missingCredits)
    }

    /// While the sync owner keeps develop's transient zero, Shielded's read is the snapshot from before the transfer:
    /// no figure is added to it, whatever the hold holds.
    func testDevelopsTransientZeroShowsNoExpectedAmountForAHeldShielded() {
        let state = ShieldedHoldState(
            held: [0: ShieldedBalanceHold(reason: .awaitingScan, since: since, missingCredits: 300),
                   identityAccount: ShieldedBalanceHold(reason: .awaitingScan, since: since, missingCredits: 600)],
            shieldedReconciling: true)
        XCTAssertNil(state.expectedCredits(of: 0, read: 1000))
        XCTAssertEqual(state.expectedCredits(of: identityAccount, read: 100), 700, "another account has no snapshot")
    }

    // MARK: A figure is counted once and only beside a read taken after the transfer

    /// A payment to the paying account's own address: its change and its paid amount both come back to that account,
    /// counted once.
    func testARowPayingItsOwnAccountCountsItsMissingCreditsOnce() {
        let result = ShieldedBalanceHoldPredicate.heldAccounts(
            rows: [row()], notes: [spentNote()], candidates: candidates, owner: { _ in .own(0) })
        XCTAssertEqual(result[0]?.missingCredits, 1000 - fee, "change 300 and paid 600, once")
    }

    func testTheNewestHoldingRowIsTheHoldsLatest() {
        let older = row(status: 1, counterparty: otherAddress, createdAtMs: 1_700_000_000_000, entry: 1)
        let newer = row(status: 1, counterparty: otherAddress, createdAtMs: 1_800_000_000_000, entry: 2)
        XCTAssertEqual(held([newer, older], [spentNote()])[0]?.latest, Date(timeIntervalSince1970: 1_800_000_000))
    }

    /// A check that cannot end a hold describes the same rows the published read did: it adds nothing to the figure.
    func testKeepingTheSameRowsKeepsThePublishedFigure() {
        let published: [UInt32: ShieldedBalanceHold] = [
            0: ShieldedBalanceHold(reason: .awaitingScan, since: since, missingCredits: 300)]
        let fresh: [UInt32: ShieldedBalanceHold] = [
            0: ShieldedBalanceHold(reason: .awaitingScan, since: since, missingCredits: 300)]
        XCTAssertEqual(ShieldedBalanceHoldPredicate.keeping(published, fresh)[0]?.missingCredits, 300)
        XCTAssertEqual(
            ShieldedBalanceHoldPredicate.keeping(
                published, [0: ShieldedBalanceHold(reason: .awaitingScan, since: since, missingCredits: 0)]
            )[0]?.missingCredits,
            300, "notes found between passes are not in the read yet: the published figure stays")
    }

    func testKeepingANewerRowOrAHoldOnlyTheCheckSawPublishesNoFigure() {
        let later = since.addingTimeInterval(60)
        let published: [UInt32: ShieldedBalanceHold] = [
            0: ShieldedBalanceHold(reason: .awaitingScan, since: since, missingCredits: 300, rows: [key(1)])]
        let fresh: [UInt32: ShieldedBalanceHold] = [
            0: ShieldedBalanceHold(reason: .pending, since: since, latest: later, missingCredits: 600, rows: [key(2)]),
            identityAccount: ShieldedBalanceHold(reason: .pending, since: later, missingCredits: 600),
        ]
        let kept = ShieldedBalanceHoldPredicate.keeping(published, fresh)
        XCTAssertNil(kept[0]?.missingCredits, "a transfer the read does not reflect yet")
        XCTAssertEqual(kept[0]?.reason, .pending)
        XCTAssertEqual(kept[0]?.latest, later)
        // A clock set back: the new row is older by its time, and still a new row by its key.
        let backdated: [UInt32: ShieldedBalanceHold] = [
            0: ShieldedBalanceHold(
                reason: .pending, since: since.addingTimeInterval(-60), missingCredits: 600, rows: [key(1), key(2)])]
        XCTAssertNil(ShieldedBalanceHoldPredicate.keeping(published, backdated)[0]?.missingCredits)
        XCTAssertNil(kept[identityAccount]?.missingCredits, "a hold no pass has read beside yet")
    }

    /// The balance read beside a figure must postdate the transfer: two completed passes since a check first saw the
    /// transfer (the first may have started before it).
    func testAFigureIsPublishedOnlyTwoPassesAfterItsNewestRowWasSeen() {
        var baseline = ShieldedHoldFigureBaseline()
        let hold = ShieldedBalanceHold(reason: .awaitingScan, since: since, missingCredits: 300, rows: [key(1)])
        XCTAssertNil(baseline.publishing([0: hold], passCount: 5)[0]?.missingCredits, "first seen")
        XCTAssertNil(baseline.publishing([0: hold], passCount: 6)[0]?.missingCredits, "one pass since")
        XCTAssertEqual(baseline.publishing([0: hold], passCount: 7)[0]?.missingCredits, 300, "two passes since")
        // An earlier time than the first row (a clock set back): a new row by its key all the same.
        let newer = ShieldedBalanceHold(
            reason: .pending, since: since.addingTimeInterval(-60), missingCredits: 600, rows: [key(1), key(2)])
        XCTAssertNil(baseline.publishing([0: newer], passCount: 7)[0]?.missingCredits, "a new row starts again")
        XCTAssertNil(baseline.publishing([0: newer], passCount: 8)[0]?.missingCredits)
        XCTAssertEqual(baseline.publishing([0: newer], passCount: 9)[0]?.missingCredits, 600)
        XCTAssertTrue(baseline.publishing([:], passCount: 9).isEmpty)
        XCTAssertNil(baseline.publishing([0: newer], passCount: 10)[0]?.missingCredits, "an ended hold starts again")
    }

    /// Only a new row waits again: when one holding row stops holding and another still holds, the figure stays.
    func testAnOlderNewestRowKeepsThePublishedFigure() {
        var baseline = ShieldedHoldFigureBaseline()
        let newer = ShieldedBalanceHold(
            reason: .awaitingScan, since: since, latest: since.addingTimeInterval(1), missingCredits: 600,
            rows: [key(1), key(2)])
        _ = baseline.publishing([0: newer], passCount: 1)
        XCTAssertEqual(baseline.publishing([0: newer], passCount: 3)[0]?.missingCredits, 600)
        let older = ShieldedBalanceHold(reason: .awaitingScan, since: since, missingCredits: 300, rows: [key(1)])
        XCTAssertEqual(baseline.publishing([0: older], passCount: 3)[0]?.missingCredits, 300)
    }

    // MARK: A held balance is never spent from

    func testAHeldAccountHasNoSpendableBalance() {
        let state = ShieldedHoldState(
            held: [0: ShieldedBalanceHold(reason: .awaitingScan, since: since, missingCredits: 300)],
            shieldedReconciling: false)
        XCTAssertNil(state.spendableCredits(of: 0, read: 700), "held: not a balance to spend, whatever its figure")
        XCTAssertEqual(state.spendableCredits(of: identityAccount, read: 700), 700)
        XCTAssertNil(state.spendableCredits(of: identityAccount, read: nil))
        XCTAssertNil(ShieldedHoldState(held: [:], shieldedReconciling: true).spendableCredits(of: 0, read: 700))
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
        ], "a hold already published keeps its newest row: a failed read is no newer transfer")
    }

    /// A failed read cannot tell the figure: the published one is dropped, nothing else of the hold changes.
    func testAFailedReadDropsAPublishedFigureAndKeepsTheRestOfTheHold() {
        let earlier = Date(timeIntervalSince1970: 1)
        let held = ShieldedBalanceHoldPredicate.heldAfterFailedRead(
            previous: [0: ShieldedBalanceHold(reason: .awaitingScan, since: earlier, missingCredits: 300)],
            candidates: [0], now: Date(timeIntervalSince1970: 50))
        XCTAssertEqual(held, [0: ShieldedBalanceHold(reason: .awaitingScan, since: earlier)])
    }

    // MARK: The rows holding each account, and growth over the published read

    func testEveryHeldAccountCarriesTheKeysOfTheRowsHoldingIt() {
        let first = row(status: 0, counterparty: otherAddress, entry: 1)
        let second = row(status: 0, counterparty: otherAddress, createdAtMs: 1_700_000_000_000, entry: 2)
        let ownPayment = row(status: 0, entry: 3)
        let fromIdentity = row(account: identityAccount, status: 0, counterparty: otherAddress, entry: 1)
        let result = held([first, second, ownPayment, fromIdentity], [spentNote()])
        XCTAssertEqual(result[0]?.rows, [key(1), key(2), key(3)], "two rows of its own and a payment it made")
        XCTAssertEqual(
            result[identityAccount]?.rows, [key(3), key(1, account: identityAccount)],
            "the payer's row it was paid by, and its own row: the same entry on another account is another row")
    }

    func testKeepingHoldsAnAccountByTheRowsOfBothReads() {
        let published: [UInt32: ShieldedBalanceHold] = [
            0: ShieldedBalanceHold(reason: .awaitingScan, since: since, rows: [key(1)])]
        let fresh: [UInt32: ShieldedBalanceHold] = [
            0: ShieldedBalanceHold(reason: .awaitingScan, since: since, rows: [key(2)]),
            identityAccount: ShieldedBalanceHold(reason: .pending, since: since, rows: [key(2)]),
        ]
        let kept = ShieldedBalanceHoldPredicate.keeping(published, fresh)
        XCTAssertEqual(kept[0]?.rows, [key(1), key(2)])
        XCTAssertEqual(kept[identityAccount]?.rows, [key(2)])
        XCTAssertTrue(ShieldedBalanceHoldPredicate.changes(published, to: kept))
    }

    func testANewAccountARowOrAReleasedHoldChangesTheSetAndARepublishDoesNot() {
        let published = held([row(status: 0, counterparty: otherAddress)], [spentNote()])
        XCTAssertTrue(ShieldedBalanceHoldPredicate.changes(nil, to: [:]), "no published read: the first read of a wallet")
        XCTAssertFalse(ShieldedBalanceHoldPredicate.changes(published, to: published), "the same pairs again")
        XCTAssertTrue(ShieldedBalanceHoldPredicate.changes(published, to: [:]), "a hold released")
        let pending: [UInt32: ShieldedBalanceHold] = [
            0: ShieldedBalanceHold(reason: .pending, since: since, rows: [key(1)])]
        let awaiting: [UInt32: ShieldedBalanceHold] = [
            0: ShieldedBalanceHold(reason: .awaitingScan, since: since, rows: [key(1)])]
        XCTAssertTrue(ShieldedBalanceHoldPredicate.changes(pending, to: awaiting), "a pending hold released")
        XCTAssertFalse(
            ShieldedBalanceHoldPredicate.changes(pending, to: [0: pending[0]!.withMissingCredits(300)]),
            "a figure is not part of the set")
        let flipped = held([row(status: 1, counterparty: otherAddress)], [spentNote()])
        XCTAssertNotEqual(flipped[0]?.reason, published[0]?.reason)
        XCTAssertFalse(
            ShieldedBalanceHoldPredicate.changes(published, to: ShieldedBalanceHoldPredicate.keeping(published, flipped)),
            "pending to confirmed keeps the row's key")
        let another = held(
            [row(status: 0, counterparty: otherAddress), row(status: 0, counterparty: otherAddress, entry: 2)],
            [spentNote()])
        XCTAssertTrue(ShieldedBalanceHoldPredicate.changes(published, to: another), "another row on a held account")
        let paid = held([row(status: 0)], [spentNote()])
        XCTAssertTrue(ShieldedBalanceHoldPredicate.changes(published, to: paid), "an account held newly")
    }

    func testAFailedReadKeepsTheRowsOfEveryPreviousHoldAndHoldsANewCandidateByNone() {
        let previous: [UInt32: ShieldedBalanceHold] = [
            0: ShieldedBalanceHold(reason: .awaitingScan, since: since, missingCredits: 300, rows: [key(1)])]
        let failed = ShieldedBalanceHoldPredicate.heldAfterFailedRead(
            previous: previous, candidates: [0, identityAccount], now: since)
        XCTAssertEqual(failed[0]?.rows, [key(1)])
        XCTAssertEqual(failed[identityAccount]?.rows, [])
        XCTAssertTrue(ShieldedBalanceHoldPredicate.changes(previous, to: failed), "a candidate held newly")
        XCTAssertFalse(
            ShieldedBalanceHoldPredicate.changes(
                failed,
                to: ShieldedBalanceHoldPredicate.heldAfterFailedRead(
                    previous: failed, candidates: [0, identityAccount], now: since.addingTimeInterval(10))),
            "failed reads in a row change nothing")
    }
}
