//
//  ShieldedHeldRoutesTests.swift
//  DashWalletTests
//
//  Every Internal Transfer route from Shielded shows the held state from the sync owner's one published hold
//  (identity-shielded T77, AC-17): the Shielded card says «Syncing» with no amount, the banner explains it,
//  Continue is disabled and Max and the amount check ask nothing; the sweep read answers from the same hold.
//

@testable import dashpay
import XCTest

@MainActor
final class ShieldedHeldRoutesTests: XCTestCase {
    private let updatingText = "Your Shielded balance is updating. This can take a few minutes."
    private let confirmingText = "A transfer is still confirming. Don't resend it."

    private func hold(_ account: UInt32 = 0, _ reason: ShieldedHoldReason = .awaitingScan) -> ShieldedHoldState {
        ShieldedHoldState(
            held: [account: ShieldedBalanceHold(reason: reason, since: Date(timeIntervalSince1970: 1))],
            shieldedReconciling: false)
    }

    /// A resolved Shielded route whose ceiling covers the amount: without a hold it can continue.
    private func model(target: ChainNetwork, holds: ShieldedHoldState) -> InternalTransferViewModel {
        InternalTransferViewModel.makeForPreview(
            source: .shielded, target: target, amountText: "0.01", shieldedCredits: 10_000_000_000,
            shieldedHolds: holds, shieldedSpendCeilingCredits: 10_000_000_000)
    }

    func testEveryRouteFromAFreeShieldedContinuesWithNoMessageAndOffersMax() {
        for target in [ChainNetwork.core, .platform] {
            let model = model(target: target, holds: .none)
            XCTAssertTrue(model.canContinue, "\(target)")
            XCTAssertNil(model.amountValidationMessage, "\(target)")
            XCTAssertTrue(model.isRouteMaxEnabled, "\(target)")
            XCTAssertNil(model.pendingBannerText, "\(target)")
        }
    }

    func testAHeldRouteOffersNoMax() {
        for target in [ChainNetwork.core, .platform] {
            XCTAssertFalse(model(target: target, holds: hold()).isRouteMaxEnabled, "\(target)")
        }
    }

    func testEveryRouteFromAHeldShieldedShowsTheHeldStateAndAsksNothing() {
        for target in [ChainNetwork.core, .platform] {
            let model = model(target: target, holds: hold())
            XCTAssertTrue(model.isShieldedSourceHeld, "\(target)")
            XCTAssertNil(TransferEndpointDisplay.network(.shielded, in: model).dashBalance, "\(target)")
            XCTAssertEqual(model.pendingBannerText, updatingText, "\(target)")
            XCTAssertFalse(model.canContinue, "\(target)")
            XCTAssertNil(model.amountValidationMessage, "\(target): the banner explains it")

            model.fillMaxFromWallet()

            XCTAssertNil(model.maxNotice, "\(target): Max asks nothing while held")
            XCTAssertEqual(model.amountText, "0.01", "\(target): the amount stays")
        }
    }

    func testAPendingHoldOfShieldedSaysItIsStillConfirming() {
        let model = model(target: .core, holds: hold(0, .pending))
        XCTAssertEqual(model.pendingBannerText, confirmingText)
    }

    func testDevelopsTransientZeroHoldsTheRoutesThroughTheSameRead() {
        let model = model(target: .platform, holds: ShieldedHoldState(held: [:], shieldedReconciling: true))
        XCTAssertTrue(model.isShieldedSourceHeld)
        XCTAssertFalse(model.canContinue)
    }

    func testAHoldOfAnotherAccountLeavesTheRoutesAlone() {
        let model = model(target: .core, holds: hold(IdentityShieldedAccountStore.accountBase))
        XCTAssertFalse(model.isShieldedSourceHeld)
        XCTAssertNil(model.pendingBannerText)
    }

    func testARouteIntoShieldedIsNotHeldBySomethingThatHoldsShielded() {
        let model = InternalTransferViewModel.makeForPreview(
            source: .core, target: .shielded, amountText: "0.01", shieldedHolds: hold())
        XCTAssertFalse(model.isShieldedSourceHeld, "only a route that spends Shielded plans from it")
        XCTAssertNil(model.pendingBannerText)
    }

    // MARK: The sweep read answers from the one hold

    func testTheSweepReadIsUnavailableWhileHeldAndReadsNoNotes() {
        var notesRead = false
        let answer = ShieldedTransferCoordinator.sweepAvailability(
            holds: hold(), balance: .refreshed(1_000_000),
            noteValues: { notesRead = true; return [1_000_000] }, feeForActions: { _ in 1 })
        XCTAssertEqual(answer, .unavailable)
        XCTAssertFalse(notesRead)
    }

    func testTheSweepReadPlansWhenNothingHoldsShielded() {
        let answer = ShieldedTransferCoordinator.sweepAvailability(
            holds: .none, balance: .refreshed(1_000_000),
            noteValues: { [1_000_000] }, feeForActions: { _ in 1_000 })
        guard case .ready(let plan) = answer else { return XCTFail("\(answer)") }
        XCTAssertEqual(plan.amountCredits + plan.feeCredits, 1_000_000)
    }

    func testTheSweepReadPlansNothingWhileTheNotesDoNotAddUpToThePublishedBalance() {
        // A sync found a transfer's outputs before it marked the notes the transfer spent.
        var answer = ShieldedTransferCoordinator.sweepAvailability(
            holds: .none, balance: .refreshed(1_000_000),
            noteValues: { [1_000_000, 400_000] }, feeForActions: { _ in 1_000 })
        XCTAssertEqual(answer, .unavailable)
        answer = ShieldedTransferCoordinator.sweepAvailability(
            holds: .none, balance: .refreshed(1_400_000),
            noteValues: { [1_000_000, 400_000] }, feeForActions: { _ in 1_000 })
        guard case .ready = answer else { return XCTFail("\(answer)") }
    }

    func testARunningSpendOfShieldedSaysItIsStillConfirming() {
        let running = ShieldedHoldState(held: [:], shieldedReconciling: false, spending: [0])
        XCTAssertEqual(model(target: .core, holds: running).pendingBannerText,
                       "A transfer is still confirming. Don't resend it.")
    }

    func testAHoldRefusalSaysNothingWasSent() {
        for reason in [ShieldedHoldReason.pending, .awaitingScan] {
            let text = ShieldedSpendRefusal.held(reason).errorDescription ?? ""
            XCTAssertTrue(text.hasPrefix("Nothing was sent"), text)
        }
        XCTAssertTrue(
            (ShieldedSpendRefusal.held(.pending).errorDescription ?? "").contains("an earlier transfer"),
            "the pending transfer is an earlier one, not this attempt")
    }
}
