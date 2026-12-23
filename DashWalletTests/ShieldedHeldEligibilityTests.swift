//
//  ShieldedHeldEligibilityTests.swift
//  DashWalletTests
//
//  Every display or eligibility read of the Shielded balance reads the published hold (identity-shielded T92,
//  AC-17, review EF8): no amount and no eligibility from a held balance — Masternode Unban's top-up, Sync Info,
//  the profile top-up from Shielded and the username funding from Shielded.
//

@testable import dashpay
import XCTest

@MainActor
final class ShieldedHeldEligibilityTests: XCTestCase {
    private let updatingText = "Your Shielded balance is updating. This can take a few minutes."
    private let confirmingText = "A transfer is still confirming. Don't resend it."
    private let enough = MasternodeUnbanViewModel.topUpCredits

    func testUnbanCannotTopUpFromAHeldShieldedAndCanOnceTheHoldEnds() {
        XCTAssertFalse(MasternodeUnbanViewModel.canTopUp(available: true, ceilingCredits: enough, held: true))
        XCTAssertTrue(MasternodeUnbanViewModel.canTopUp(available: true, ceilingCredits: enough, held: false))
    }

    func testSyncInfoShowsSyncingForAHeldShieldedBalance() {
        XCTAssertEqual(ShieldedSyncInfoScreen.balanceText(credits: 30_000_000, isHeld: true), "Syncing")
        XCTAssertNotEqual(ShieldedSyncInfoScreen.balanceText(credits: 30_000_000, isHeld: false), "Syncing")
    }

    func testTheProfileTopUpIsNotOfferedFromAHeldShielded() {
        let model = IdentityTopUpViewModel()
        model.shieldedHoldReason = { .awaitingScan }
        XCTAssertFalse(model.canTopUp(from: .shielded))
        XCTAssertTrue(model.canTopUp(from: .transparent), "another source is not held by Shielded's hold")
        model.shieldedHoldReason = { nil }
        XCTAssertTrue(model.canTopUp(from: .shielded))
    }

    // T96 (EG4): the disabled Shielded source says why, with the SCR-04 texts.
    func testTheProfileTopUpNamesWhyAHeldShieldedCannotFundIt() {
        let model = IdentityTopUpViewModel()
        model.shieldedHoldReason = { .pending }
        XCTAssertEqual(model.shieldedHeldNote, confirmingText)
        model.shieldedHoldReason = { .awaitingScan }
        XCTAssertEqual(model.shieldedHeldNote, updatingText)
        model.shieldedHoldReason = { nil }
        XCTAssertNil(model.shieldedHeldNote)
    }

    func testUsernameFundingIsUpdatingWhileShieldedIsHeld() {
        let old = Date(timeIntervalSince1970: 1_000_000)
        let notes = [ShieldedIdentityFundingReadiness.Note(value: 10_000_000_000, createdAt: old)]
        let now = old.addingTimeInterval(30 * 24 * 3600)
        let held = ShieldedIdentityFundingReadiness.snapshot(
            notes: notes, requiredCredits: 3_000_000_000, poolNoteCount: 1_000, now: now, shieldedHold: .awaitingScan)
        XCTAssertEqual(held.state, .balanceUpdating(pending: false))
        let free = ShieldedIdentityFundingReadiness.snapshot(
            notes: notes, requiredCredits: 3_000_000_000, poolNoteCount: 1_000, now: now, shieldedHold: nil)
        XCTAssertEqual(free.state, .ready)
        XCTAssertEqual(
            CreateUsernameViewModel.shieldedCostBlocker(for: .balanceUpdating(pending: false)),
            .balanceUpdating(pending: false))
        XCTAssertEqual(
            CreateUsernameViewModel.ShieldedCostBlocker.balanceUpdating(pending: false).criterion().text, updatingText)
    }

    // T96 (EG4): a pending transfer is named as one on the username funding screens and the refusal.
    func testUsernameFundingNamesAPendingTransferAsStillConfirming() {
        let old = Date(timeIntervalSince1970: 1_000_000)
        let notes = [ShieldedIdentityFundingReadiness.Note(value: 10_000_000_000, createdAt: old)]
        let pending = ShieldedIdentityFundingReadiness.snapshot(
            notes: notes, requiredCredits: 3_000_000_000, poolNoteCount: 1_000, now: old, shieldedHold: .pending)
        XCTAssertEqual(pending.state, .balanceUpdating(pending: true))
        XCTAssertEqual(
            CreateUsernameViewModel.ShieldedCostBlocker.balanceUpdating(pending: true).criterion().text, confirmingText)
        // The create's error is a refusal before any spend: it says nothing was sent.
        XCTAssertEqual(
            DWIdentityRegistrationCoordinator.CoordinatorError.shieldedBalanceUpdating(pending: true).errorDescription,
            ShieldedSpendRefusal.held(.pending).errorDescription)
        XCTAssertEqual(
            DWIdentityRegistrationCoordinator.CoordinatorError.shieldedBalanceUpdating(pending: false).errorDescription,
            ShieldedSpendRefusal.held(.awaitingScan).errorDescription)
    }

    /// Sync info reads Shielded's held state and expected balance from the one hold read.
    func testSyncInfoTakesShieldedsHeldStateAndFigureFromTheHoldRead() {
        let held = ShieldedHoldState(
            held: [0: ShieldedBalanceHold(reason: .awaitingScan, since: Date(timeIntervalSince1970: 1),
                                          missingCredits: 300)],
            shieldedReconciling: false)
        XCTAssertEqual(
            ShieldedSyncInfoScreen.balanceText(credits: 700, holds: held),
            ShieldedSyncInfoScreen.balanceText(credits: 700, isHeld: true, expected: 1000))
        XCTAssertEqual(
            ShieldedSyncInfoScreen.balanceText(credits: 700, holds: .none),
            ShieldedSyncInfoScreen.balanceText(credits: 700, isHeld: false, expected: 700))
    }
}
