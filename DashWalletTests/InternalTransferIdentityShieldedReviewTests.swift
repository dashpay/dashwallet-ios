//
//  InternalTransferIdentityShieldedReviewTests.swift
//  DashWalletTests
//
//  The review of a Shielded <-> Identity Shielded transfer and the notice of its outcome.
//  The API under test:
//  - `IdentityShieldedPlanSending`, the seam over `ShieldedTransferCoordinator.sendReviewedPlan(_:)`;
//  - `IdentityShieldedDirection`;
//  - `IdentityShieldedReviewViewModel` (init, display, `confirm()`, `notice`).
//  Every figure is read off the plan (ADR-0106); the coordinator is a fake that answers each
//  outcome. No text of Platform is in any string.
//

@testable import dashpay
import Foundation
import SwiftDashSDK
import XCTest

@MainActor
final class IdentityShieldedReviewTests: XCTestCase {
    private final class ManagerToken {}

    private let manager = ManagerToken()
    private let identityAccount = IdentityShieldedAccountStore.accountBase + 0
    private lazy var scope = IdentityShieldedScope(
        walletId: Data(repeating: 7, count: 32), network: "testnet",
        identityId: Data(repeating: 1, count: 32), identityIndex: 0,
        managerInstance: ObjectIdentifier(manager))

    // MARK: Fakes

    /// Answers `sendReviewedPlan` from a script, one outcome per call; may hold the call open.
    @MainActor
    private final class FakeSender: IdentityShieldedPlanSending {
        var outcomes: [IdentityShieldedSendOutcome]
        private(set) var reviews: [IdentityShieldedReview] = []
        var hold = false
        private var held: CheckedContinuation<Void, Never>?

        init(_ outcomes: [IdentityShieldedSendOutcome]) { self.outcomes = outcomes }

        func sendReviewedPlan(_ review: IdentityShieldedReview) async -> IdentityShieldedSendOutcome {
            reviews.append(review)
            if hold { await withCheckedContinuation { held = $0 } }
            return outcomes.isEmpty ? .unknown : outcomes.removeFirst()
        }

        func release() {
            held?.resume()
            held = nil
        }
    }

    @MainActor
    private final class Replans {
        var outcomes: [IdentityShieldedPlanOutcome]
        private(set) var calls = 0

        init(_ outcomes: [IdentityShieldedPlanOutcome]) { self.outcomes = outcomes }

        func next() -> IdentityShieldedPlanOutcome {
            calls += 1
            return outcomes.isEmpty ? .failed : outcomes.removeFirst()
        }
    }

    // MARK: Fixtures

    private func plan(
        amount: UInt64 = 1_000_000_000, fee: UInt64 = 1_000_000, digest: UInt8 = 1
    ) -> IdentityShieldedSpendPlan {
        IdentityShieldedSpendPlan(
            amount: amount, fee: fee, totalInput: amount + fee, totalDebited: amount + fee,
            noteCount: 2, digest: Data(repeating: digest, count: 32))
    }

    private func fits(
        _ plan: IdentityShieldedSpendPlan, stays: IdentityShieldedStays = .none
    ) -> IdentityShieldedPlanOutcome {
        .fits(plan: plan, amount: plan.amount, fee: plan.fee, total: plan.totalDebited, stays: stays)
    }

    private func model(
        plan: IdentityShieldedSpendPlan? = nil,
        stays: IdentityShieldedStays = .none,
        direction: IdentityShieldedDirection = .shieldedToIdentity,
        sender: FakeSender,
        replans: Replans? = nil,
        fiat: @escaping (UInt64) -> String = { "fiat of \($0) credits" }
    ) -> IdentityShieldedReviewViewModel {
        let source: UInt32 = direction == .shieldedToIdentity ? 0 : identityAccount
        let destination: UInt32 = direction == .shieldedToIdentity ? identityAccount : 0
        return IdentityShieldedReviewViewModel(
            plan: plan ?? self.plan(), stays: stays, direction: direction,
            sourceAccount: source, destinationAccount: destination, scope: scope,
            replan: { [replans] in replans?.next() ?? .failed }, sender: sender, fiat: fiat)
    }

    private func dash(_ credits: UInt64) -> String {
        PlatformCreditsFormatter.dashString(credits)
    }

    private var separator: String { Locale.current.decimalSeparator ?? "." }

    private func waitUntilConfirming(_ model: IdentityShieldedReviewViewModel) async {
        for _ in 0..<400 where !model.isConfirming { try? await Task.sleep(nanoseconds: 5_000_000) }
    }

    // MARK: AC-06 the review shows the plan's figures

    func testReviewShowsAmountFeeAndTotalOfThePlan() {
        let plan = plan(amount: 1_000_000_000, fee: 1_141_000)
        let model = model(plan: plan, sender: FakeSender([]))
        XCTAssertEqual(model.amountText, PlatformCreditsFormatter.numberString(plan.amount))
        XCTAssertEqual(model.fiatText, "fiat of \(plan.amount) credits")
        XCTAssertEqual(model.feeText, dash(plan.fee))
        XCTAssertEqual(model.totalText, dash(plan.totalDebited))
        XCTAssertEqual(model.feeTitle, "Transfer fee")
        XCTAssertEqual(model.totalTitle, "Total")
    }

    // thepastaclaw B1: the review shows the credits the confirm sends, not duffs rounded from them. A plan with parts of
    // a duff shows its exact amount, fee and total, and they add up.
    func testAPlanWithPartsOfADuffShowsItsExactCredits() {
        let plan = IdentityShieldedSpendPlan(
            amount: 2_000_000_600, fee: 114_140_700, totalInput: 2_114_141_300, totalDebited: 2_114_141_300,
            noteCount: 2, digest: Data(repeating: 1, count: 32))
        var fiatOf: [UInt64] = []
        let model = model(plan: plan, sender: FakeSender([]), fiat: { fiatOf.append($0); return "$1" })
        XCTAssertEqual(model.amountText, "0\(separator)020000006")
        XCTAssertEqual(model.feeText, "0\(separator)001141407 DASH")
        XCTAssertEqual(model.totalText, "0\(separator)021141413 DASH")
        XCTAssertEqual(model.fiatText, "$1")
        XCTAssertEqual(fiatOf, [plan.amount], "fiat is computed from the exact credits")
        XCTAssertEqual(
            PlatformCreditsFormatter.dashDecimal(plan.amount) + PlatformCreditsFormatter.dashDecimal(plan.fee),
            PlatformCreditsFormatter.dashDecimal(plan.totalDebited), "the three shown figures add up")
    }

    func testAPlanBelowOneDuffIsNotShownAsZeroOrRounded() {
        let plan = IdentityShieldedSpendPlan(
            amount: 10_100, fee: 1_950, totalInput: 12_050, totalDebited: 12_050,
            noteCount: 1, digest: Data(repeating: 1, count: 32))
        let model = model(plan: plan, sender: FakeSender([]))
        XCTAssertEqual(model.amountText, "0\(separator)000000101")
        XCTAssertEqual(model.feeText, "0\(separator)0000000195 DASH")
        XCTAssertEqual(model.totalText, "0\(separator)0000001205 DASH")
    }

    func testWhatStaysIsShownAtCreditPrecision() {
        let model = model(stays: .unmovableRemainder(500_500), sender: FakeSender([]))
        XCTAssertEqual(model.staysRow?.amountText, "0\(separator)000005005 DASH")
    }

    func testTheNumberAloneIsTheDashStringWithoutItsUnit() {
        let german = Locale(identifier: "de_DE")
        XCTAssertEqual(PlatformCreditsFormatter.numberString(2_000_000_600, locale: german), "0,020000006")
        XCTAssertEqual(PlatformCreditsFormatter.numberString(200_000_000_000, locale: german), "2")
        XCTAssertEqual(PlatformCreditsFormatter.dashString(2_000_000_600, locale: german), "0,020000006 DASH")
        XCTAssertEqual(PlatformCreditsFormatter.dashDecimal(2_000_000_600), Decimal(string: "0.020000006"))
    }

    func testTheSharedConversionRoundsDebitsUpAndWhatIsLeftDown() {
        XCTAssertEqual(IdentityShieldedCreditsDisplay.duffsRoundedUp(1_000), 1)
        XCTAssertEqual(IdentityShieldedCreditsDisplay.duffsRoundedUp(1_001), 2)
        XCTAssertEqual(IdentityShieldedCreditsDisplay.duffsRoundedUp(0), 0)
        XCTAssertEqual(IdentityShieldedCreditsDisplay.duffsRoundedDown(1_999), 1)
    }

    func testReviewNamesFromAndToForBothDirections() {
        let forward = model(direction: .shieldedToIdentity, sender: FakeSender([]))
        XCTAssertEqual(forward.fromName, "Shielded")
        XCTAssertEqual(forward.toName, "Identity Shielded")
        let reverse = model(direction: .identityToShielded, sender: FakeSender([]))
        XCTAssertEqual(reverse.fromName, "Identity Shielded")
        XCTAssertEqual(reverse.toName, "Shielded")
    }

    func testDefaultReviewHasNoStaysRowIsNotStaleAndCanConfirm() {
        let model = model(stays: .none, sender: FakeSender([]))
        XCTAssertNil(model.staysRow)
        XCTAssertFalse(model.isStale)
        XCTAssertFalse(model.isConfirming)
        XCTAssertTrue(model.isConfirmEnabled)
        XCTAssertTrue(model.isCancelEnabled)
        XCTAssertNil(model.notice)
    }

    // MARK: AC-07 what stays is named before the PIN

    func testMovableRestIsNamedWithItsAmountOnTheSource() {
        let sender = FakeSender([])
        let model = model(stays: .movable(3_000_000_000), direction: .shieldedToIdentity, sender: sender)
        XCTAssertEqual(model.staysRow, IdentityShieldedReviewViewModel.StaysRow(
            title: "Stays on Shielded", amountText: dash(3_000_000_000), note: nil))
        XCTAssertTrue(sender.reviews.isEmpty, "named before any check")
    }

    func testUnmovableRemainderIsNamedAsSuch() {
        let model = model(stays: .unmovableRemainder(500_000), direction: .identityToShielded, sender: FakeSender([]))
        XCTAssertEqual(model.staysRow, IdentityShieldedReviewViewModel.StaysRow(
            title: "Stays on Identity Shielded", amountText: dash(500_000), note: "cannot be moved"))
    }

    // MARK: Confirm builds one review, calls the coordinator once, and is loading with Cancel disabled while it runs

    func testConfirmSendsOneReviewBuiltFromThePlanAndThePair() async {
        let plan = plan()
        let sender = FakeSender([.confirmed])
        let model = model(plan: plan, direction: .identityToShielded, sender: sender)
        _ = await model.confirm()
        XCTAssertEqual(sender.reviews.count, 1)
        XCTAssertEqual(sender.reviews.first?.plan, plan)
        XCTAssertEqual(sender.reviews.first?.sourceAccount, identityAccount)
        XCTAssertEqual(sender.reviews.first?.destinationAccount, 0)
        XCTAssertEqual(sender.reviews.first?.scope, scope)
    }

    func testWhileTheCheckAndSendRunConfirmIsLoadingAndCancelDisabled() async {
        let sender = FakeSender([.confirmed])
        sender.hold = true
        let model = model(sender: sender)
        let task = Task { await model.confirm() }
        await waitUntilConfirming(model)
        XCTAssertTrue(model.isConfirming)
        XCTAssertFalse(model.isConfirmEnabled)
        XCTAssertFalse(model.isCancelEnabled)
        sender.release()
        _ = await task.value
        XCTAssertFalse(model.isConfirming)
    }

    func testASecondConfirmWhileTheFirstRunsCallsTheCoordinatorOnce() async {
        let sender = FakeSender([.confirmed])
        sender.hold = true
        let model = model(sender: sender)
        let first = Task { await model.confirm() }
        await waitUntilConfirming(model)
        let second = await model.confirm()
        XCTAssertFalse(second)
        sender.release()
        _ = await first.value
        XCTAssertEqual(sender.reviews.count, 1)
    }

    // MARK: AC-15 a cancelled check leaves the same review

    func testAuthCancelledKeepsTheSameReviewAndItConfirmsAgain() async {
        let sender = FakeSender([.authCancelled, .confirmed])
        let replans = Replans([])
        let model = model(sender: sender, replans: replans)
        let closes = await model.confirm()
        XCTAssertFalse(closes, "the sheet stays")
        XCTAssertNil(model.notice)
        XCTAssertFalse(model.isStale)
        XCTAssertTrue(model.isConfirmEnabled)
        XCTAssertTrue(model.isCancelEnabled)
        XCTAssertEqual(replans.calls, 0, "nothing changed: no new plan")

        let closesAgain = await model.confirm()
        XCTAssertTrue(closesAgain)
        XCTAssertEqual(sender.reviews.count, 2)
        XCTAssertEqual(sender.reviews[0], sender.reviews[1], "the same review, the same id")
    }

    // MARK: AC-09 stale: nothing sent; a changed scope closes, a changed plan is reviewed again

    func testStaleScopeClosesTheSheetWithNoNoticeAndNeverPlansInTheOldScope() async {
        // AC-09, AC-05: the wallet, network or main identity changed; the form plans again in the new scope.
        let sender = FakeSender([.staleScope, .confirmed])
        let replans = Replans([fits(plan(digest: 2))])
        let model = model(sender: sender, replans: replans)
        let closes = await model.confirm()
        XCTAssertTrue(closes, "the sheet closes")
        XCTAssertNil(model.notice, "nothing was sent: no outcome to announce")
        XCTAssertEqual(replans.calls, 0, "no plan of the old scope, account or balance")
        XCTAssertFalse(model.isStale)
        let again = await model.confirm()
        XCTAssertFalse(again)
        XCTAssertEqual(sender.reviews.count, 1, "a closed review is never sent again")
    }

    func testPlanChangedShowsTheReviewAgainWithTheFreshPlan() async {
        await assertStale(outcome: .planChanged)
    }

    private func assertStale(outcome: IdentityShieldedSendOutcome, line: UInt = #line) async {
        let fresh = plan(amount: 990_000_000, fee: 2_000_000, digest: 2)
        let sender = FakeSender([outcome, .confirmed])
        let replans = Replans([fits(fresh, stays: .movable(7_000_000))])
        let model = model(sender: sender, replans: replans)
        let closes = await model.confirm()
        XCTAssertFalse(closes, "the sheet stays", line: line)
        XCTAssertEqual(sender.reviews.count, 1, "never re-sent by itself", line: line)
        XCTAssertEqual(replans.calls, 1, line: line)
        XCTAssertTrue(model.isStale, line: line)
        XCTAssertEqual(model.staleTitle, "The transfer changed", line: line)
        XCTAssertEqual(model.feeText, dash(fresh.fee), line: line)
        XCTAssertEqual(model.totalText, dash(fresh.totalDebited), line: line)
        XCTAssertEqual(model.amountText, PlatformCreditsFormatter.numberString(fresh.amount), line: line)
        XCTAssertEqual(model.staysRow?.amountText, dash(7_000_000), line: line)
        XCTAssertTrue(model.isConfirmEnabled, line: line)
        XCTAssertNil(model.notice, line: line)

        // The holder confirms the fresh review: a new id, the fresh plan.
        _ = await model.confirm()
        XCTAssertEqual(sender.reviews.count, 2, line: line)
        XCTAssertEqual(sender.reviews[1].plan, fresh, line: line)
        XCTAssertNotEqual(sender.reviews[0].id, sender.reviews[1].id, "a new review id per fresh plan", line: line)
    }

    // MARK: Outcomes that close the sheet

    func testConfirmedClosesTheSheetWithTheSuccessNotice() async {
        let model = model(sender: FakeSender([.confirmed]))
        let closes = await model.confirm()
        XCTAssertTrue(closes)
        XCTAssertEqual(model.notice, .done)
        XCTAssertEqual(IdentityShieldedReviewViewModel.Notice.done.message, "Transfer done")
    }

    // MARK: AC-16 rejected: a plain error, a new review is needed

    func testRejectedClosesWithAPlainErrorAndNeedsANewReview() async {
        let sender = FakeSender([.rejected, .confirmed])
        let model = model(sender: sender)
        let closes = await model.confirm()
        XCTAssertTrue(closes)
        XCTAssertEqual(model.notice, .failed)
        XCTAssertEqual(IdentityShieldedReviewViewModel.Notice.failed.message, "Transfer failed. Nothing moved.")

        let again = await model.confirm()
        XCTAssertFalse(again, "the spent review is not confirmed again")
        XCTAssertEqual(sender.reviews.count, 1, "a resend needs a new review")
    }

    // MARK: AC-10 unknown and busy: a notice, never resent

    func testUnknownClosesWithThePendingNoticeAndIsNeverResent() async {
        let sender = FakeSender([.unknown, .confirmed])
        let model = model(sender: sender)
        let closes = await model.confirm()
        XCTAssertTrue(closes)
        XCTAssertEqual(model.notice, .stillConfirming)
        XCTAssertEqual(
            IdentityShieldedReviewViewModel.Notice.stillConfirming.message, "Still confirming. Don't resend it.")

        let again = await model.confirm()
        XCTAssertFalse(again)
        XCTAssertEqual(sender.reviews.count, 1, "never resent")
    }

    func testBusyClosesWithTheBusyNoticeAndSendsNoSecondTransfer() async {
        let sender = FakeSender([.busy, .confirmed])
        let model = model(sender: sender)
        let closes = await model.confirm()
        XCTAssertTrue(closes)
        XCTAssertEqual(model.notice, .busy)
        XCTAssertEqual(
            IdentityShieldedReviewViewModel.Notice.busy.message, "Another transfer is in progress. Nothing was sent.")
        XCTAssertEqual(sender.reviews.count, 1)

        let again = await model.confirm()
        XCTAssertFalse(again, "the closed review is not confirmed again")
        XCTAssertEqual(sender.reviews.count, 1, "no second transfer")
    }

    // MARK: No raw Platform text anywhere

    func testARefusedSendKeepsTheReviewSaysWhyAndConfirmsLater() async {
        let sender = FakeSender([.refused(.held(.pending)), .confirmed])
        let model = model(sender: sender)
        let closes = await model.confirm()
        XCTAssertFalse(closes, "nothing was sent and the review is still valid")
        XCTAssertEqual(model.refusalText, ShieldedSpendRefusal.held(.pending).errorDescription)
        XCTAssertNil(model.notice)

        let again = await model.confirm()
        XCTAssertTrue(again)
        XCTAssertEqual(model.notice, .done)
        XCTAssertNil(model.refusalText)
    }

    func testARefusalNamesIdentityShieldedWhenItIsTheSource() {
        let updating = IdentityShieldedReviewViewModel.refusalText(.held(.awaitingScan), sourceIsIdentity: true)
        XCTAssertEqual(updating, "Nothing was sent: your Identity Shielded balance is updating. Try again in a few minutes.")
        let loading = IdentityShieldedReviewViewModel.refusalText(.balanceNotRead, sourceIsIdentity: true)
        XCTAssertEqual(loading, "Your Identity Shielded balance is still loading. Nothing was sent. Try again in a moment.")
        XCTAssertEqual(
            IdentityShieldedReviewViewModel.refusalText(.held(.pending), sourceIsIdentity: true),
            ShieldedSpendRefusal.held(.pending).errorDescription, "a pending transfer's text names no balance")
        XCTAssertEqual(
            IdentityShieldedReviewViewModel.refusalText(.held(.awaitingScan), sourceIsIdentity: false),
            ShieldedSpendRefusal.held(.awaitingScan).errorDescription)
    }

    func testNoNoticeCarriesPlatformText() {
        let notices: [IdentityShieldedReviewViewModel.Notice] = [.done, .failed, .stillConfirming, .busy]
        for notice in notices {
            switch notice {
            case .done, .failed, .stillConfirming, .busy:
                XCTAssertFalse(notice.message.lowercased().contains("platform"), "\(notice)")
            }
        }
    }
}
