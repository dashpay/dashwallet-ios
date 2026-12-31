//
//  Created by Roman Chornyi
//  Copyright © 2026 Dash Core Group. All rights reserved.
//
//  Licensed under the MIT License (the "License");
//  you may not use this file except in compliance with the License.
//  You may obtain a copy of the License at
//
//  https://opensource.org/licenses/MIT
//
//  Unless required by applicable law or agreed to in writing, software
//  distributed under the License is distributed on an "AS IS" BASIS,
//  WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
//  See the License for the specific language governing permissions and
//  limitations under the License.
//

@testable import dashpay
import Foundation
import SwiftDashSDK
import XCTest

@MainActor
private final class FakeTipSDK: ShieldedSpendSDK {
    struct Tip: Equatable {
        let source: ShieldedTipSource
        let username: String
        let expectedRecipient: ShieldedTipRecipient
        let contactIdentityId: Data
        let amount: UInt64
        let digest: Data
    }

    var walletId = Data(repeating: 7, count: 32)
    var tips: [Tip] = []
    var tipError: Error?
    var holdTip = false
    private var held: CheckedContinuation<Void, Never>?

    var tipIsHeld: Bool { held != nil }

    func releaseTip() {
        held?.resume()
        held = nil
    }

    func shieldedTip(_ review: ContactPaymentReview) async throws {
        tips.append(Tip(source: review.source, username: review.username, expectedRecipient: review.expectedRecipient,
                        contactIdentityId: review.contactIdentityId, amount: review.amount,
                        digest: review.plan.digest))
        if holdTip {
            await withCheckedContinuation { held = $0 }
        }
        if let tipError { throw tipError }
    }

    func shieldedDefaultAddress(account: UInt32) throws -> Data? { nil }
    func spendsByAmount(from account: UInt32) -> Bool { account == 0 }
    func sweepAvailability(
        feeKind: PlatformWalletManager.ShieldedFeeKind, account: UInt32
    ) -> ShieldedSweepAvailability { .unavailable }
    func shieldedWithdraw(account: UInt32, toCoreAddress: String, amount: UInt64) async throws {}
    func shieldedUnshield(account: UInt32, toPlatformAddress: String, amount: UInt64) async throws {}
    func shieldedTransfer(account: UInt32, recipientRaw43: Data, amount: UInt64) async throws {}
    func oneTransactionCeiling(
        feeKind: PlatformWalletManager.ShieldedFeeKind, account: UInt32
    ) -> ShieldedSpendCeiling { .known(.max) }
    func shieldedTransfer(account: UInt32, recipientRaw43: Data, plan: IdentityShieldedSpendPlan) async throws {}
    func shieldedPlanSpend(
        account: UInt32, kind: ShieldedSpendKind, amount: ShieldedSpendAmount, coreFeePerByte: UInt32?
    ) async throws -> ShieldedSpendPlan {
        throw PlatformWalletError.shieldedPlanChanged("not exercised")
    }
    func shieldedPlanWithdrawal(
        account: UInt32, toCoreAddress: String, amount: ShieldedSpendAmount, coreFeePerByte: UInt32
    ) async throws -> ShieldedSpendPlan {
        throw PlatformWalletError.shieldedPlanChanged("not exercised")
    }
    func shieldedIdentityTopUpFromPool(
        account: UInt32, identityId: Data, amount: UInt64, plan: ShieldedSpendPlan?
    ) async throws {}
    func shieldedWithdraw(
        account: UInt32, toCoreAddress: String, amount: UInt64, coreFeePerByte: UInt32, plan: ShieldedSpendPlan
    ) async throws {}
    func shieldedUnshield(
        account: UInt32, toPlatformAddress: String, amount: UInt64, plan: ShieldedSpendPlan
    ) async throws {}
    func shieldedTransfer(
        account: UInt32, recipientRaw43: Data, amount: UInt64, plan: ShieldedSpendPlan
    ) async throws {}
}

/// The contact payment's plan-bound tip through the coordinator: the same one-submit,
/// in-flight and scope guards as the reviewed Identity Shielded plan, then exactly one tip of the reviewed plan.
@MainActor
final class ContactPaymentCoordinatorTests: XCTestCase {
    private final class ManagerToken {}

    private let manager = ManagerToken()
    private let contactId = Data(repeating: 0xC1, count: 32)
    private let recipient = ShieldedTipRecipient(identityId: Data(repeating: 0xC1, count: 32),
                                                 address: Data(repeating: 0xD4, count: 43))
    private lazy var scope = makeScope(identity: 1)
    /// What the next authorization throws; nil lets it pass.
    private var authError: Error?

    private func makeScope(identity: UInt8, network: String = "testnet") -> PayerScope {
        PayerScope(
            walletId: Data(repeating: 7, count: 32), network: network, managerInstance: ObjectIdentifier(manager),
            identityId: Data(repeating: identity, count: 32), hasUsername: true)
    }

    private func makeReview(
        id: UUID = UUID(), route: SendRoute = .shieldedToContact, digest: UInt8 = 1
    ) throws -> ContactPaymentReview {
        let plan = IdentityShieldedSpendPlan(
            amount: 2_000_000, fee: 100, totalInput: 2_000_100, totalDebited: 2_000_100, noteCount: 1,
            digest: Data(repeating: digest, count: 32))
        let source = try XCTUnwrap(ContactPaymentReview.tipSource(for: route, scope: scope))
        return ContactPaymentReview(
            id: id, scope: scope, source: source,
            sourceAccount: route == .shieldedToContact ? 0 : IdentityShieldedAccountStore.accountBase + 1,
            username: "alice", contactIdentityId: contactId, expectedRecipient: recipient, amount: 2_000_000,
            plan: plan)
    }

    private struct Fixture {
        let sdk: FakeTipSDK
        let coordinator: ShieldedTransferCoordinator
        let gate: RecordingSpendGate
        let authCalls: () -> Int
    }

    private func makeFixture(
        payerScopeNow: PayerScope? = nil, liveNetwork: String = "testnet", scopeAfterPIN: PayerScope? = nil
    ) throws -> Fixture {
        let sdk = FakeTipSDK()
        var now = payerScopeNow ?? scope
        let gate = RecordingSpendGate()
        var calls = 0
        let suite = "ContactPaymentCoordinatorTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let coordinator = ShieldedTransferCoordinator(
            failureStore: AssetLockFailureStore(defaults: defaults),
            authorize: { [unowned self] in
                calls += 1
                if let scopeAfterPIN { now = scopeAfterPIN }
                if let authError = self.authError { throw authError }
            },
            spendSDK: sdk,
            liveSpendScope: .init(managerInstance: ObjectIdentifier(manager), network: liveNetwork),
            payerScope: { now }, spendGate: gate)
        return Fixture(sdk: sdk, coordinator: coordinator, gate: gate, authCalls: { calls })
    }

    private func isSent(_ outcome: ContactPaymentSendOutcome) -> Bool {
        if case .sent = outcome { return true }
        return false
    }

    // MARK: - The tip

    func testSendsExactlyOneTipOfTheReviewedPlanToTheReviewedRecipient() async throws {
        let f = try makeFixture()
        let review = try makeReview(digest: 5)

        let outcome = await f.coordinator.sendContactPayment(review)

        XCTAssertTrue(isSent(outcome), "\(outcome)")
        XCTAssertEqual(f.sdk.tips, [FakeTipSDK.Tip(
            source: .account(0), username: "alice", expectedRecipient: recipient, contactIdentityId: contactId,
            amount: 2_000_000, digest: Data(repeating: 5, count: 32))])
    }

    func testTheTipSourceIsTheWalletsShieldedAccountOrTheActiveIdentity() {
        XCTAssertEqual(ContactPaymentReview.tipSource(for: .shieldedToContact, scope: scope), .account(0))
        XCTAssertEqual(ContactPaymentReview.tipSource(for: .identityShieldedToContact, scope: scope),
                       scope.identityId.map { .identity($0) })
        for route in [SendRoute.shieldedToShielded, .coreToCore, .identityToCore, .platformToIdentity] {
            XCTAssertNil(ContactPaymentReview.tipSource(for: route, scope: scope), "\(route)")
        }
    }

    func testAnIdentityShieldedPaymentPaysFromTheActiveIdentity() async throws {
        let f = try makeFixture()
        _ = await f.coordinator.sendContactPayment(try makeReview(route: .identityShieldedToContact))
        XCTAssertEqual(f.sdk.tips.map(\.source), scope.identityId.map { [.identity($0)] })
    }

    // MARK: - AC-15: one confirmation moves money at most once

    func testTheSameReviewTwiceSendsOneTip() async throws {
        let f = try makeFixture()
        let review = try makeReview()

        _ = await f.coordinator.sendContactPayment(review)
        let second = await f.coordinator.sendContactPayment(review)

        guard case .alreadySubmitted = second else { return XCTFail("\(second)") }
        XCTAssertEqual(f.sdk.tips.count, 1)
    }

    func testAnotherPaymentWhileOneIsInFlightIsBusy() async throws {
        let f = try makeFixture()
        f.sdk.holdTip = true
        let firstReview = try makeReview()
        let secondReview = try makeReview()
        let first = Task { await f.coordinator.sendContactPayment(firstReview) }
        for _ in 0 ..< 200 where !f.sdk.tipIsHeld { await Task.yield() }
        XCTAssertTrue(f.sdk.tipIsHeld)

        let second = await f.coordinator.sendContactPayment(secondReview)

        guard case .busy = second else { return XCTFail("\(second)") }
        f.sdk.releaseTip()
        let firstOutcome = await first.value
        XCTAssertTrue(isSent(firstOutcome), "\(firstOutcome)")
        XCTAssertEqual(f.sdk.tips.count, 1)
    }

    // MARK: - AC-19: a review is sent only for the scope it was made for

    func testAnotherActiveIdentityIsStaleAndSendsNothing() async throws {
        let f = try makeFixture(payerScopeNow: makeScope(identity: 2))
        let outcome = await f.coordinator.sendContactPayment(try makeReview())
        guard case .staleScope = outcome else { return XCTFail("\(outcome)") }
        XCTAssertTrue(f.sdk.tips.isEmpty)
    }

    func testAnotherLiveNetworkIsStaleAndSendsNothing() async throws {
        let f = try makeFixture(liveNetwork: "mainnet")
        let outcome = await f.coordinator.sendContactPayment(try makeReview())
        guard case .staleScope = outcome else { return XCTFail("\(outcome)") }
        XCTAssertTrue(f.sdk.tips.isEmpty)
    }

    func testARefusedAuthorizationSendsNothingAndLeavesTheReviewConfirmable() async throws {
        authError = DWIdentityAuthorizer.AuthError.cancelled
        let f = try makeFixture()
        let review = try makeReview()
        let outcome = await f.coordinator.sendContactPayment(review)
        guard case .authCancelled = outcome else { return XCTFail("\(outcome)") }
        XCTAssertTrue(f.sdk.tips.isEmpty)
        XCTAssertEqual(f.authCalls(), 1)

        authError = nil
        let again = await f.coordinator.sendContactPayment(review)
        XCTAssertTrue(isSent(again), "the same review is confirmable again: \(again)")
        XCTAssertEqual(f.sdk.tips.count, 1)
    }

    // MARK: - The sync owner's gate (`runShieldedSpend`)

    /// A held source is refused before the PIN, nothing is sent, and the same review is confirmable once it ends.
    func testAHeldSourceIsRefusedBeforeThePINAndTheReviewStaysConfirmable() async throws {
        let f = try makeFixture()
        f.gate.refusal = .held(.pending)
        let review = try makeReview()

        let outcome = await f.coordinator.sendContactPayment(review)

        guard case .refused(.held(.pending)) = outcome else { return XCTFail("\(outcome)") }
        XCTAssertTrue(f.sdk.tips.isEmpty)
        XCTAssertEqual(f.authCalls(), 0, "no PIN is asked for a payment that cannot start")
        f.gate.refusal = nil
        let again = await f.coordinator.sendContactPayment(review)
        XCTAssertTrue(isSent(again), "\(again)")
    }

    /// The refusals the payment meets before its PIN are answered the same, asked without sending, marking or asking
    /// for a PIN: Confirm's Send asks them before its prompt (`contactPaymentRefusal`). A held or unread source, a
    /// stale scope, a review already submitted, another payment running; none for a payment that would go.
    func testThePaymentsRefusalsBeforeItsPINAreAskedWithoutSending() async throws {
        let f = try makeFixture()
        let review = try makeReview()
        XCTAssertNil(f.coordinator.contactPaymentRefusal(review))
        for refusal in [ShieldedSpendRefusal.held(.pending), .balanceNotRead] {
            f.gate.refusal = refusal
            guard case .refused(let asked) = f.coordinator.contactPaymentRefusal(review), asked == refusal else {
                return XCTFail("\(refusal)")
            }
            guard case .refused(let sent) = await f.coordinator.sendContactPayment(review), sent == refusal else {
                return XCTFail("send \(refusal)")
            }
        }
        f.gate.refusal = nil
        XCTAssertTrue(f.sdk.tips.isEmpty)
        XCTAssertEqual(f.authCalls(), 0)
        XCTAssertNil(f.coordinator.contactPaymentRefusal(review), "asking marks nothing: the review is still sendable")
        let sent = await f.coordinator.sendContactPayment(review)
        XCTAssertTrue(isSent(sent), "\(sent)")
        guard case .alreadySubmitted = f.coordinator.contactPaymentRefusal(review) else {
            return XCTFail("a submitted review")
        }

        let stale = try makeFixture(payerScopeNow: makeScope(identity: 2))
        guard case .staleScope = stale.coordinator.contactPaymentRefusal(try makeReview()) else {
            return XCTFail("stale scope")
        }

        let busy = try makeFixture()
        busy.sdk.holdTip = true
        let first = Task { await busy.coordinator.sendContactPayment(try makeReview()) }
        for _ in 0 ..< 200 where !busy.sdk.tipIsHeld { await Task.yield() }
        guard case .busy = busy.coordinator.contactPaymentRefusal(try makeReview()) else {
            return XCTFail("another payment running")
        }
        busy.sdk.releaseTip()
        _ = try await first.value
    }

    /// A hold that starts while the PIN is asked is refused at the spend's start: nothing is sent.
    func testAHoldThatStartsAfterThePINIsRefusedAtTheSpend() async throws {
        let f = try makeFixture()
        f.gate.beginRefusal = .held(.awaitingScan)
        let outcome = await f.coordinator.sendContactPayment(try makeReview())
        guard case .refused(.held(.awaitingScan)) = outcome else { return XCTFail("\(outcome)") }
        XCTAssertTrue(f.sdk.tips.isEmpty)
        XCTAssertTrue(f.gate.ends.isEmpty, "a spend that never started has no end")
    }

    /// Every tip runs through the gate, which hears its outcome: sent, or failed with the SDK's class.
    func testTheGateHearsEveryTipsOutcome() async throws {
        let f = try makeFixture()
        _ = await f.coordinator.sendContactPayment(try makeReview())
        f.sdk.tipError = PlatformWalletError.shieldedSpendUnconfirmed("unconfirmed")
        _ = await f.coordinator.sendContactPayment(try makeReview())
        XCTAssertEqual(f.gate.ends, [false, false], "neither proves nothing was sent")
        XCTAssertTrue(f.coordinator.spendCalled, "the tip is marked as the attempt's SDK spend call")
    }

    /// The one proof decides a tip's hold: a refusal the wallet classes not sent drops it, unless another payment
    /// caused it (`shieldedTipPending`: that payment may be this same one, owner 2026-12-21); an unclassified or
    /// maybe-sent tip keeps it.
    func testATipsHoldIsDecidedByTheOneProof() async throws {
        let notSent = PlatformPaymentClass(delivery: .notSent, isRetryable: false)
        let maybeSent = PlatformPaymentClass(delivery: .maybeSent, isRetryable: false)
        let cases: [(PlatformWalletError, Bool)] = [
            (.shieldedTipPending("pending", payment: notSent), false),
            (.shieldedTipPending("pending"), false),
            (.shieldedTipPending("pending", payment: maybeSent), false),
            (.shieldedTipRecipientChanged("changed", payment: notSent), true),
        ]
        for (error, sentNothing) in cases {
            let f = try makeFixture()
            f.sdk.tipError = error
            _ = await f.coordinator.sendContactPayment(try makeReview())
            XCTAssertEqual(f.gate.ends, [sentNothing], "\(error)")
        }
    }

    // MARK: - ADR-0002: the runner's one door for contact payments and Internal Transfer

    private func routeRequest() -> InternalTransferRequest {
        InternalTransferRequest(
            kind: .route(.shieldedToCore), amountDuffsUnsigned: 100_000, creditsAmount: 100_000_000,
            coreToPlatformLockDuffs: nil, isFullShieldedSweep: false, platformShieldAmountWasMax: false)
    }

    func testWhileARouteTransferRunsNoContactPaymentStarts() async throws {
        let f = try makeFixture()
        let runner = InternalTransferRunner.makeForTesting(coordinator: f.coordinator)
        let review = try makeReview()
        // Asked in the step the route started in: its transfer cannot have run yet, so the door is still its own.
        let (route, outcome) = await DWIdentityAuthorizer.preauthorized {
            (await runner.start(routeRequest()), await runner.sendContactPayment(review))
        }
        XCTAssertEqual(route, .started)
        guard case .busy = outcome else { return XCTFail("\(outcome)") }
        XCTAssertTrue(f.sdk.tips.isEmpty)
        XCTAssertEqual(f.authCalls(), 0, "no PIN is asked for a payment that cannot start")
    }

    /// The door's answer is asked before Confirm's prompt without taking the door: busy while a route transfer runs,
    /// and with no PIN asked; the coordinator's own refusals otherwise.
    func testTheDoorsRefusalIsAskedBeforeThePromptWithoutTakingTheDoor() async throws {
        let f = try makeFixture()
        let runner = InternalTransferRunner.makeForTesting(coordinator: f.coordinator)
        XCTAssertNil(runner.contactPaymentRefusal(try makeReview()))
        f.gate.refusal = .balanceNotRead
        guard case .refused(.balanceNotRead) = runner.contactPaymentRefusal(try makeReview()) else {
            return XCTFail("the coordinator's refusal")
        }
        f.gate.refusal = nil
        let review = try makeReview()
        // Asked in the step the route started in: its transfer cannot have run yet, so the door is still its own.
        let (route, refusal) = await DWIdentityAuthorizer.preauthorized {
            (await runner.start(routeRequest()), runner.contactPaymentRefusal(review))
        }
        XCTAssertEqual(route, .started)
        guard case .busy = refusal else { return XCTFail("door") }
        XCTAssertEqual(f.authCalls(), 0)
    }

    /// A contact payment goes through the reviewed-send door: the coordinator's phase while it is sent never reaches
    /// the runner's route state, so the route before it keeps its outcome on screen.
    func testAContactPaymentLeavesTheRouteBeforeItsOutcome() async throws {
        let f = try makeFixture()
        let runner = InternalTransferRunner.makeForTesting(coordinator: f.coordinator)
        let route = await DWIdentityAuthorizer.preauthorized { await runner.start(routeRequest()) }
        XCTAssertEqual(route, .started)
        for _ in 0 ..< 2000 where runner.phase == .inFlight || runner.phase == .idle { await Task.yield() }
        let routeOutcome = runner.phase
        XCTAssertNotEqual(routeOutcome, .inFlight)
        f.sdk.holdTip = true
        let payment = Task { await runner.sendContactPayment(try makeReview()) }
        for _ in 0 ..< 200 where !f.sdk.tipIsHeld { await Task.yield() }
        XCTAssertTrue(f.sdk.tipIsHeld)
        XCTAssertEqual(runner.phase, routeOutcome, "the payment's phase does not reach the route's state")
        f.sdk.releaseTip()
        _ = try await payment.value
        XCTAssertEqual(runner.phase, routeOutcome, "the route's outcome stays when the payment ends")
    }

    func testWhileAContactPaymentIsSentNoRouteTransferOrSecondPaymentStarts() async throws {
        let f = try makeFixture()
        f.sdk.holdTip = true
        let runner = InternalTransferRunner.makeForTesting(coordinator: f.coordinator)
        let review = try makeReview()
        let first = Task { await runner.sendContactPayment(review) }
        for _ in 0 ..< 200 where !f.sdk.tipIsHeld { await Task.yield() }
        XCTAssertTrue(f.sdk.tipIsHeld)

        let route = await runner.start(routeRequest())
        XCTAssertEqual(route, .busy, "a route transfer waits for the contact payment")
        let second = await runner.sendContactPayment(try makeReview())
        guard case .busy = second else { return XCTFail("\(second)") }

        f.sdk.releaseTip()
        let firstOutcome = await first.value
        XCTAssertTrue(isSent(firstOutcome), "\(firstOutcome)")
        XCTAssertEqual(f.sdk.tips.count, 1)
    }

    func testTheExecutorSendsContactPaymentsThroughTheSharedRunner() {
        XCTAssertIdentical(ExternalSendExecutor().contactPayments() as AnyObject, InternalTransferRunner.shared)
    }

    // MARK: - The SDK's answer, unchanged for the outcome table

    func testAnSDKErrorIsHandedOverUnchanged() async throws {
        let f = try makeFixture()
        f.sdk.tipError = PlatformWalletError.shieldedTipRecipientChanged("changed")
        let outcome = await f.coordinator.sendContactPayment(try makeReview())
        guard case .failed(.shieldedTipRecipientChanged) = outcome else { return XCTFail("\(outcome)") }
    }

    func testAnErrorOfAnotherTypeIsAnUnknownWalletError() async throws {
        struct Opaque: Error {}
        let f = try makeFixture()
        f.sdk.tipError = Opaque()
        let outcome = await f.coordinator.sendContactPayment(try makeReview())
        guard case .failed(.unknown) = outcome else { return XCTFail("\(outcome)") }
    }
    /// pay-any-username AC-14: a name won while the PIN is asked sends nothing.
    func testAPayerChangedWhileThePINIsAskedSendsNothing() async throws {
        let changed = PayerScope(walletId: scope.walletId, network: scope.network,
                                 managerInstance: scope.managerInstance, identityId: scope.identityId,
                                 hasUsername: scope.hasUsername == false)
        let f = try makeFixture(scopeAfterPIN: changed)

        let outcome = await f.coordinator.sendContactPayment(try makeReview())

        guard case .staleScope = outcome else { return XCTFail("\(outcome)") }
        XCTAssertEqual(f.authCalls(), 1)
        XCTAssertTrue(f.sdk.tips.isEmpty)
    }
}
