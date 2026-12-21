//
//  ShieldedHeldSendAndHomeTests.swift
//  DashWalletTests
//
//  Send with Shielded as the source and Home's Shielded row read the sync owner's one published hold
//  (identity-shielded T78, AC-17, SCR-11, SCR-02): while Shielded is held its balance reads «Syncing» with no
//  amount, Send explains it with the SCR-04 texts and plans nothing; Home shows its syncing marker.
//

@testable import dashpay
import XCTest

@MainActor
final class ShieldedHeldSendAndHomeTests: XCTestCase {
    private let updatingText = "Your Shielded balance is updating. This can take a few minutes."
    private let confirmingText = "A transfer is still confirming. Don't resend it."

    private func hold(_ reason: ShieldedHoldReason = .awaitingScan, account: UInt32 = 0) -> ShieldedHoldState {
        ShieldedHoldState(
            held: [account: ShieldedBalanceHold(reason: reason, since: Date(timeIntervalSince1970: 1))],
            shieldedReconciling: false)
    }

    // MARK: Send (SCR-11): a resolved route, without and with the hold (T88, EF1–EF3)

    private let raw43 = Data(repeating: 0xB0, count: 43)
    private var routes: [SendViewModel.DestinationKind] { [.core, .platform, .shielded(raw43: raw43)] }

    private func send(
        to destination: SendViewModel.DestinationKind, holds: ShieldedHoldState
    ) -> SendViewModel {
        // The ceiling covers the amount, so without a hold the route can continue.
        SendViewModel.makeForPreview(
            source: .shielded, amountText: "0.01", shieldedHolds: holds, destination: destination,
            shieldedSpendCeilingCredits: 10_000_000_000)
    }

    func testEveryRouteFromAFreeShieldedContinuesWithNoMessageAndOffersMax() {
        for destination in routes {
            let model = send(to: destination, holds: .none)
            XCTAssertNotNil(model.route, "\(destination)")
            XCTAssertTrue(model.canContinue, "\(destination)")
            XCTAssertNil(model.amountValidationMessage, "\(destination)")
            XCTAssertTrue(model.isMaxEnabled, "\(destination)")
            XCTAssertNil(model.heldBannerText, "\(destination)")
        }
    }

    func testEveryRouteFromAHeldShieldedShowsNoErrorNoMaxAndNoContinue() {
        for destination in routes {
            let model = send(to: destination, holds: hold())
            XCTAssertTrue(model.isShieldedSourceHeld, "\(destination)")
            XCTAssertEqual(model.shieldedBalanceFormatted, "Syncing", "\(destination)")
            XCTAssertEqual(model.heldBannerText, updatingText, "\(destination)")
            XCTAssertFalse(model.canContinue, "\(destination)")
            XCTAssertNil(model.amountValidationMessage, "\(destination): the banner explains it, no made-up error")
            XCTAssertFalse(model.isMaxEnabled, "\(destination)")
        }
    }

    func testAHeldSourceWithNoCeilingReadStillShowsNoError() {
        // The live path while held: no ceiling and no fee reserve are read (EF1).
        let model = SendViewModel.makeForPreview(
            source: .shielded, amountText: "0.01", shieldedHolds: hold(), destination: .core)
        XCTAssertNil(model.amountValidationMessage)
    }

    func testSendFromShieldedWhileATransferIsPendingSaysItIsStillConfirming() {
        let model = send(to: .core, holds: hold(.pending))
        XCTAssertEqual(model.heldBannerText, confirmingText)
    }

    func testTheHoldEndShowsTheBalanceAgain() {
        let model = send(to: .core, holds: hold())
        model.applyShieldedHolds(.none)
        XCTAssertFalse(model.isShieldedSourceHeld)
        XCTAssertNil(model.heldBannerText)
        XCTAssertNotEqual(model.shieldedBalanceFormatted, "Syncing")
        XCTAssertTrue(model.isMaxEnabled)
    }

    func testAnotherSourceIsNotHeldByAHoldOfShielded() {
        let model = SendViewModel.makeForPreview(source: .core, shieldedHolds: hold(), destination: .core)
        XCTAssertFalse(model.isShieldedSourceHeld)
        XCTAssertNil(model.heldBannerText)
        XCTAssertTrue(model.isMaxEnabled)
        XCTAssertEqual(model.shieldedBalanceFormatted, "Syncing", "the Shielded row of the picker still reads held")
    }

    func testAHoldOfAnIdentityAccountLeavesShieldedAlone() {
        let model = send(to: .core, holds: hold(account: IdentityShieldedAccountStore.accountBase))
        XCTAssertFalse(model.isShieldedSourceHeld)
        XCTAssertTrue(model.canContinue)
    }

    // MARK: Home (SCR-02)

    func testHomesShieldedRowIsSyncingWithNoAmountWhileHeldWithNoExpectedBalance() {
        let balance = HomeBalancePresentation(
            transparentDuffs: 1_000, platformState: .unavailable, shieldedCredits: 30_000,
            showsPlatformBalance: false, isShieldedHeld: true)
        XCTAssertNil(balance.shieldedRowDuffs)
        XCTAssertTrue(balance.isShieldedRowSyncing(scanning: false))
    }

    /// Held after a transfer, the row shows the balance once the transfer's own outputs are found, with Syncing,
    /// not «—».
    func testHomesShieldedRowShowsTheExpectedBalanceWithSyncingWhileHeld() {
        let balance = HomeBalancePresentation(
            transparentDuffs: 1_000, platformState: .unavailable, shieldedCredits: 20_000,
            showsPlatformBalance: false, isShieldedHeld: true, shieldedExpectedCredits: 25_000)
        XCTAssertEqual(balance.shieldedRowDuffs, 25)
        XCTAssertTrue(balance.isShieldedRowSyncing(scanning: false))
    }

    func testHomesShieldedRowShowsItsAmountWhenNotHeld() {
        let balance = HomeBalancePresentation(
            transparentDuffs: 1_000, platformState: .unavailable, shieldedCredits: 30_000,
            showsPlatformBalance: false, isShieldedHeld: false)
        XCTAssertEqual(balance.shieldedRowDuffs, 30)
        XCTAssertFalse(balance.isShieldedRowSyncing(scanning: false))
        XCTAssertTrue(balance.isShieldedRowSyncing(scanning: true))
    }

    // MARK: Home's total: a held balance counts with its expected amount, marked Syncing

    func testHomesTotalIncludesTheExpectedShieldedBalanceWithSyncingWhileHeld() {
        let held = HomeBalancePresentation(
            transparentDuffs: 1_000, platformState: .unavailable, shieldedCredits: 20_000,
            showsPlatformBalance: false, isShieldedHeld: true, shieldedExpectedCredits: 25_000)
        XCTAssertEqual(held.totalDuffs, 1_025, "the expected Shielded balance, never the stale read")
        XCTAssertTrue(held.isTotalSyncing)
    }

    func testHomesTotalIsSyncingWithNoAmountWhileShieldedIsHeldWithNoExpectedBalance() {
        let held = HomeBalancePresentation(
            transparentDuffs: 1_000, platformState: .unavailable, shieldedCredits: 30_000,
            showsPlatformBalance: false, isShieldedHeld: true)
        XCTAssertNil(held.totalDuffs, "the old Shielded amount is not summed")
        XCTAssertTrue(held.isTotalSyncing)
    }

    func testHomesTotalComesBackWhenTheHoldEnds() {
        let free = HomeBalancePresentation(
            transparentDuffs: 1_000, platformState: .unavailable, shieldedCredits: 30_000,
            showsPlatformBalance: false, isShieldedHeld: false)
        XCTAssertEqual(free.totalDuffs, 1_030)
        XCTAssertFalse(free.isTotalSyncing)
    }

    func testAnUnreadTransparentBalanceIsUnavailableNotSyncing() {
        let unread = HomeBalancePresentation(
            transparentDuffs: nil, platformState: .unavailable, shieldedCredits: 30_000,
            showsPlatformBalance: false, isShieldedHeld: true)
        XCTAssertNil(unread.totalDuffs)
        XCTAssertFalse(unread.isTotalSyncing, "the total waits for Core first, as before")
    }

    func testAShieldedAddressKeepsAHeldShieldedThatMayHoldMoneyAndMovesOnOnceItIsEmpty() {
        let address = SendViewModel.DestinationKind.shielded(raw43: Data(repeating: 7, count: 43))
        let model = SendViewModel.makeForPreview(source: .core, shieldedCredits: 0, destination: address)

        model.applyShieldedHolds(hold(.pending))
        XCTAssertEqual(model.source, .shielded, "its change is not found yet: no silent on-chain shield")

        model.applyShieldedHolds(.none)
        XCTAssertEqual(model.source, .core, "read empty once the hold ends: the funded source is derived again")
    }

    // A source accepted on the From step is the user's: a hold ending after Continue does not move a private payment
    // to an on-chain one.
    func testTheHoldEndAfterContinueKeepsTheAcceptedSource() {
        let address = SendViewModel.DestinationKind.shielded(raw43: Data(repeating: 7, count: 43))
        let model = SendViewModel.makeForPreview(source: .core, shieldedCredits: 0, destination: address)
        model.applyShieldedHolds(hold(.pending))
        XCTAssertEqual(model.source, .shielded)

        model.commitSourceSelection()
        model.applyShieldedHolds(.none)

        XCTAssertEqual(model.source, .shielded, "accepted on Continue: it stays")
        XCTAssertFalse(model.canContinue, "an empty Shielded blocks the amount until another source is picked")
    }
}
