//
//  ShieldedTransferCoordinatorPlanTests.swift
//  DashWalletTests
//
//  Sending a reviewed Identity Shielded plan through the coordinator
//  (identity-shielded AC-09, AC-10, AC-15, AC-16; ADR-0106, ADR-0107,
//  ADR-0123): one-submit guard per review, then the PIN / biometric check, then
//  the scope re-check against the store and the live wallet, manager and
//  network, then the destination's default address, then the SDK's plan-bound
//  transfer exactly once. The result is one value of a closed set, never Platform's text.
//
//  The seam these tests drive:
//  - `ShieldedSpendSDK.shieldedTransfer(account:recipientRaw43:plan:)`, the
//    plan-bound transfer (throws `PlatformWalletError.shieldedPlanChanged` with
//    nothing sent when the notes moved);
//  - `ShieldedTransferCoordinator.init(failureStore:authorize:spendSDK:liveSpendScope:identityShieldedStore:)`;
//  - `IdentityShieldedReview(id:plan:sourceAccount:destinationAccount:scope:)`;
//  - `IdentityShieldedSendOutcome`, the closed outcome set;
//  - `ShieldedTransferCoordinator.sendReviewedPlan(_:) async -> IdentityShieldedSendOutcome`.
//

@testable import dashpay
import Foundation
import SwiftDashSDK
import XCTest

@MainActor
private final class FakeSpendSDK: ShieldedSpendSDK {
    enum Event: Equatable {
        case auth
        case defaultAddress(account: UInt32)
        case transfer(account: UInt32, recipient: Data, digest: Data)
    }

    var walletId = Data(repeating: 7, count: 32)
    var events: [Event] = []
    var transferError: Error?
    var addresses: [UInt32: Data] = [:]
    var addressError: Error?
    /// While set, a transfer waits here, so a test can confirm again mid-flight.
    var holdTransfer = false
    private var held: CheckedContinuation<Void, Never>?

    var transferIsHeld: Bool { held != nil }

    func releaseTransfer() {
        held?.resume()
        held = nil
    }

    var transferCount: Int {
        events.filter { if case .transfer = $0 { return true } else { return false } }.count
    }

    func shieldedDefaultAddress(account: UInt32) throws -> Data? {
        events.append(.defaultAddress(account: account))
        if let addressError { throw addressError }
        return addresses[account]
    }

    func spendsByAmount(from account: UInt32) -> Bool { account == 0 }

    func sweepAvailability(
        feeKind: PlatformWalletManager.ShieldedFeeKind,
        account: UInt32
    ) -> ShieldedSweepAvailability {
        .unavailable
    }

    func oneTransactionCeiling(
        feeKind: PlatformWalletManager.ShieldedFeeKind, account: UInt32
    ) -> ShieldedSpendCeiling {
        .known(.max)
    }

    func shieldedWithdraw(account: UInt32, toCoreAddress: String, amount: UInt64) async throws {}
    func shieldedUnshield(account: UInt32, toPlatformAddress: String, amount: UInt64) async throws {}
    func shieldedTransfer(account: UInt32, recipientRaw43: Data, amount: UInt64) async throws {}

    func shieldedTip(_ review: ContactPaymentReview) async throws {}

    func shieldedTransfer(account: UInt32, recipientRaw43: Data, plan: IdentityShieldedSpendPlan) async throws {
        events.append(.transfer(account: account, recipient: recipientRaw43, digest: plan.digest))
        if holdTransfer {
            await withCheckedContinuation { held = $0 }
        }
        if let transferError { throw transferError }
    }

    /// The external send's plan-bound spends are not exercised by these tests: each refuses, sending nothing.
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

    func shieldedWithdraw(
        account: UInt32, toCoreAddress: String, amount: UInt64, coreFeePerByte: UInt32, plan: ShieldedSpendPlan
    ) async throws {
        throw PlatformWalletError.shieldedPlanChanged("not exercised")
    }

    func shieldedUnshield(account: UInt32, toPlatformAddress: String, amount: UInt64, plan: ShieldedSpendPlan) async throws {
        throw PlatformWalletError.shieldedPlanChanged("not exercised")
    }

    func shieldedTransfer(account: UInt32, recipientRaw43: Data, amount: UInt64, plan: ShieldedSpendPlan) async throws {
        throw PlatformWalletError.shieldedPlanChanged("not exercised")
    }

    func shieldedIdentityTopUpFromPool(
        account: UInt32, identityId: Data, amount: UInt64, plan: ShieldedSpendPlan?
    ) async throws {
        throw PlatformWalletError.shieldedPlanChanged("not exercised")
    }
}

@MainActor
private final class FakeIdentityCalls: IdentityShieldedSDKCalling {
    func prepare(scope: IdentityShieldedScope) async throws {}
    func readBalance(scope: IdentityShieldedScope) async throws -> IdentityShieldedBalanceReading { .noHistory }
    func isTransientReadError(_ error: Error) -> Bool { false }
    func mayBeLastingFailure(_ error: Error) -> Bool { false }
}

@MainActor
final class ShieldedTransferCoordinatorPlanTests: XCTestCase {
    /// Rust's class for a failure that moved nothing (`PlatformPaymentClass.delivery`).
    private static let notSent = PlatformPaymentClass(delivery: .notSent, isRetryable: true)

    private final class ManagerToken {}

    private let manager = ManagerToken()
    private let identityAccount = IdentityShieldedAccountStore.accountBase + 1
    private let mainAddress = Data(repeating: 0xA0, count: 43)
    private let identityAddress = Data(repeating: 0xB1, count: 43)
    private let rawPlatformText = "raw platform text: nullifier already spent at 0xDEADBEEF"

    private lazy var scope = makeScope(identity: 1, index: 1)

    private func makeScope(identity: UInt8, index: UInt32, network: String = "testnet") -> IdentityShieldedScope {
        IdentityShieldedScope(
            walletId: Data(repeating: 7, count: 32), network: network,
            identityId: Data(repeating: identity, count: 32), identityIndex: index,
            managerInstance: ObjectIdentifier(manager))
    }

    private func makePlan(digest: UInt8 = 1) -> IdentityShieldedSpendPlan {
        IdentityShieldedSpendPlan(
            amount: 1_000_000, fee: 100, totalInput: 1_000_100, totalDebited: 1_000_100, noteCount: 1,
            digest: Data(repeating: digest, count: 32))
    }

    private func makeReview(
        source: UInt32 = 0, destination: UInt32? = nil, scope: IdentityShieldedScope? = nil, digest: UInt8 = 1
    ) -> IdentityShieldedReview {
        IdentityShieldedReview(
            plan: makePlan(digest: digest), sourceAccount: source,
            destinationAccount: destination ?? identityAccount, scope: scope ?? self.scope)
    }

    private struct Fixture {
        let sdk: FakeSpendSDK
        let store: IdentityShieldedAccountStore
        let coordinator: ShieldedTransferCoordinator
        let auth: AuthBox
        let gate: RecordingSpendGate
    }

    @MainActor
    private final class AuthBox {
        var error: Error?
        var calls = 0
        var hold = false
        var held: CheckedContinuation<Void, Never>?
        var sdk: FakeSpendSDK?

        func run() async throws {
            calls += 1
            sdk?.events.append(.auth)
            if hold {
                await withCheckedContinuation { held = $0 }
            }
            if let error { throw error }
        }

        func release() {
            held?.resume()
            held = nil
        }
    }

    private func makeFixture(
        storeScope: IdentityShieldedScope? = nil, liveScope: ShieldedTransferCoordinator.LiveSpendScope? = nil,
        spendOutcome: (@MainActor () -> Void)? = nil, runningWallet: Bool = true
    ) throws -> Fixture {
        let sdk = FakeSpendSDK()
        sdk.addresses = [0: mainAddress, identityAccount: identityAddress]
        let store = IdentityShieldedAccountStore(sdk: FakeIdentityCalls())
        store.setScope(storeScope ?? scope)
        let auth = AuthBox()
        auth.sdk = sdk
        let suite = "ShieldedTransferCoordinatorPlanTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let gate = RecordingSpendGate()
        gate.onEnd = { _ in spendOutcome?() }
        let coordinator = ShieldedTransferCoordinator(
            failureStore: AssetLockFailureStore(defaults: defaults),
            authorize: { try await auth.run() },
            spendSDK: runningWallet ? sdk : nil,
            liveSpendScope: liveScope,
            identityShieldedStore: store,
            spendOutcome: spendOutcome,
            spendGate: gate)
        return Fixture(sdk: sdk, store: store, coordinator: coordinator, auth: auth, gate: gate)
    }

    private func spinUntil(_ condition: () -> Bool) async {
        for _ in 0 ..< 200 where !condition() { await Task.yield() }
    }

    // MARK: - Order and the happy path


    // A destination with no address is known before the PIN: no PIN is asked for a send that is certain to be refused.
    func testADestinationWithNoAddressIsRejectedBeforeThePIN() async throws {
        let f = try makeFixture()
        f.sdk.addresses = [0: mainAddress]
        let outcome = await f.coordinator.sendReviewedPlan(makeReview(source: 0))
        XCTAssertEqual(outcome, .rejected)
        XCTAssertEqual(f.auth.calls, 0)
        XCTAssertEqual(f.sdk.transferCount, 0)
    }

    // Nothing can be sent without a running wallet: refused before the PIN, and the review stays confirmable.
    func testWithoutARunningWalletTheSendIsRefusedBeforeThePINAndTheReviewStaysConfirmable() async throws {
        let f = try makeFixture(runningWallet: false)
        let review = makeReview(source: 0, digest: 5)

        let outcome = await f.coordinator.sendReviewedPlan(review)
        XCTAssertEqual(outcome, .refused(.balanceNotRead))
        XCTAssertEqual(f.auth.calls, 0, "no PIN for a send that cannot happen")
        let again = await f.coordinator.sendReviewedPlan(review)
        XCTAssertEqual(again, .refused(.balanceNotRead), "the review was not used up: not busy")
    }

    func testConfirmedChecksTheDestinationBeforeAndAfterThePINThenSendsOneTransferOfTheReviewedPlan() async throws {
        let f = try makeFixture()
        let review = makeReview(source: 0, digest: 5)

        let outcome = await f.coordinator.sendReviewedPlan(review)

        XCTAssertEqual(outcome, .confirmed)
        XCTAssertEqual(
            f.sdk.events,
            [.defaultAddress(account: identityAccount), .auth, .defaultAddress(account: identityAccount),
             .transfer(account: 0, recipient: identityAddress, digest: Data(repeating: 5, count: 32))],
            "the destination checked before the PIN and again after it, then exactly one transfer of the reviewed plan")
    }

    func testBothDirectionsGoThroughThisOneEntryToTheDestinationAccountsDefaultAddress() async throws {
        // Main -> Identity Shielded.
        let forward = try makeFixture()
        let forwardOutcome = await forward.coordinator.sendReviewedPlan(
            makeReview(source: 0, destination: identityAccount))
        XCTAssertEqual(forwardOutcome, .confirmed)
        XCTAssertEqual(
            forward.sdk.events.last,
            .transfer(account: 0, recipient: identityAddress, digest: Data(repeating: 1, count: 32)))
        XCTAssertEqual(forward.sdk.transferCount, 1)

        // Identity Shielded -> Main.
        let back = try makeFixture()
        let backOutcome = await back.coordinator.sendReviewedPlan(
            makeReview(source: identityAccount, destination: 0))
        XCTAssertEqual(backOutcome, .confirmed)
        XCTAssertEqual(
            back.sdk.events.last,
            .transfer(account: identityAccount, recipient: mainAddress, digest: Data(repeating: 1, count: 32)))
        XCTAssertEqual(back.sdk.transferCount, 1)
    }

    // MARK: - AC-15: a refused check sends nothing and the same review can confirm again

    func testRefusedAuthIsAuthCancelledSendsNothingAndTheSameReviewCanConfirmAgain() async throws {
        let refusals: [Error] = [DWIdentityAuthorizer.AuthError.cancelled, DWIdentityAuthorizer.AuthError.failed]
        for refusal in refusals {
            let f = try makeFixture()
            f.auth.error = refusal
            let review = makeReview()

            let first = await f.coordinator.sendReviewedPlan(review)
            XCTAssertEqual(first, .authCancelled, "\(refusal)")
            XCTAssertEqual(f.sdk.transferCount, 0, "\(refusal): nothing is sent")
            XCTAssertEqual(f.coordinator.phase, .idle, "\(refusal): the coordinator is back to idle")

            f.auth.error = nil
            let second = await f.coordinator.sendReviewedPlan(review)
            XCTAssertEqual(second, .confirmed, "\(refusal): a refused check does not consume the review")
            XCTAssertEqual(f.sdk.transferCount, 1, "\(refusal)")
        }
    }

    // MARK: - AC-09: a changed scope or plan sends nothing

    // Known before the PIN: no PIN is asked for a send that cannot happen.
    func testScopeChangedSinceReviewIsStaleScopeBeforeAuthAndSendsNothing() async throws {
        let changes: [(name: String, scope: IdentityShieldedScope?)] = [
            ("another identity", makeScope(identity: 2, index: 2)),
            ("another network", makeScope(identity: 1, index: 1, network: "mainnet")),
            ("no scope any more", nil),
        ]
        for change in changes {
            let f = try makeFixture()
            let review = makeReview()
            f.store.setScope(change.scope)

            let outcome = await f.coordinator.sendReviewedPlan(review)

            XCTAssertEqual(outcome, .staleScope, change.name)
            XCTAssertEqual(f.sdk.events, [], "\(change.name): no PIN, nothing sent, no address read")
            XCTAssertEqual(f.coordinator.phase, .idle, change.name)
        }
    }

    func testScopeIsReadFromTheStoreAfterAuthNotBeforeIt() async throws {
        let f = try makeFixture()
        f.auth.hold = true
        let review = makeReview()

        let task = Task { await f.coordinator.sendReviewedPlan(review) }
        await spinUntil { f.auth.held != nil }
        f.store.setScope(makeScope(identity: 2, index: 2)) // changes while the check is open
        f.auth.release()
        let outcome = await task.value

        XCTAssertEqual(outcome, .staleScope)
        XCTAssertEqual(f.sdk.transferCount, 0)
    }

    func testPlanChangedFromTheSDKIsPlanChangedWithoutRawText() async throws {
        let f = try makeFixture()
        f.sdk.transferError = PlatformWalletError.shieldedPlanChanged(rawPlatformText)

        let outcome = await f.coordinator.sendReviewedPlan(makeReview())

        XCTAssertEqual(outcome, .planChanged)
        XCTAssertEqual(f.sdk.transferCount, 1)
        XCTAssertFalse(String(describing: outcome).contains(rawPlatformText))
        XCTAssertFalse(String(describing: f.coordinator.phase).contains(rawPlatformText))
    }

    // MARK: - AC-10: an unknown outcome is never sent again

    func testUnknownOutcomeIsNeverRetriedOrResent() async throws {
        let unknowns: [Error] = [
            PlatformWalletError.shieldedSpendUnconfirmed(rawPlatformText),
            PlatformWalletError.transactionBroadcastUnconfirmed(rawPlatformText),
            SDKError.stateTransitionResultUnconfirmed(rawPlatformText),
        ]
        for error in unknowns {
            let f = try makeFixture()
            f.sdk.transferError = error
            let review = makeReview()

            let outcome = await f.coordinator.sendReviewedPlan(review)
            XCTAssertEqual(outcome, .unknown, "\(error)")
            XCTAssertFalse(String(describing: outcome).contains(rawPlatformText))
            XCTAssertFalse(String(describing: f.coordinator.phase).contains(rawPlatformText))
            XCTAssertEqual(f.sdk.transferCount, 1, "\(error): no retry inside the entry")

            await spinUntil { false } // give any stray retry a chance to run
            let again = await f.coordinator.sendReviewedPlan(review)
            XCTAssertEqual(again, .busy, "\(error): the same review is not sent again")
            XCTAssertEqual(f.sdk.transferCount, 1, "\(error): the SDK is not called a second time")
        }
    }

    // MARK: - AC-16: a certain rejection

    func testCertainRejectionIsRejectedWithoutRawTextAndNeedsANewReview() async throws {
        let f = try makeFixture()
        f.sdk.transferError = PlatformWalletError.transactionBroadcastRejected(rawPlatformText, payment: Self.notSent)
        let review = makeReview()

        let outcome = await f.coordinator.sendReviewedPlan(review)

        XCTAssertEqual(outcome, .rejected)
        XCTAssertFalse(String(describing: outcome).contains(rawPlatformText))
        XCTAssertFalse(String(describing: f.coordinator.phase).contains(rawPlatformText))

        let again = await f.coordinator.sendReviewedPlan(review)
        XCTAssertEqual(again, .busy, "the rejected review is consumed; sending again needs a new review")
        XCTAssertEqual(f.sdk.transferCount, 1)

        f.sdk.transferError = nil
        let fresh = await f.coordinator.sendReviewedPlan(makeReview(digest: 9))
        XCTAssertEqual(fresh, .confirmed, "a new review is sent")
        XCTAssertEqual(f.sdk.transferCount, 2)
    }

    // T82 (AC-10, sad.md §7): the line written before the transition leaves the device says «sending».
    func testTheLineBeforeTheBroadcastSaysSendingNotSubmitted() async throws {
        let capture = CapturingLogger(marker: "Identity shielded send")
        DDLog.add(capture, with: .all)
        defer { DDLog.remove(capture) }
        let f = try makeFixture()

        _ = await f.coordinator.sendReviewedPlan(makeReview())
        DDLog.flushLog()

        let lines = capture.texts
        XCTAssertTrue(lines.contains { $0.hasSuffix(": sending") }, "\(lines)")
        XCTAssertFalse(lines.contains { $0.hasSuffix(": submitted") }, "\(lines)")
        let sending = lines.firstIndex { $0.hasSuffix(": sending") }
        let settled = lines.firstIndex { $0.contains(": settled") }
        XCTAssertNotNil(settled)
        XCTAssertLessThan(sending ?? .max, settled ?? .min, "sending is written before the outcome")
    }

    func testEveryOutcomeOfAReviewedSendAsksTheSyncOwnerOnce() async throws {
        let errors: [Error?] = [
            nil,
            PlatformWalletError.shieldedBroadcastFailed(rawPlatformText),
            PlatformWalletError.shieldedSpendUnconfirmed(rawPlatformText),
            PlatformWalletError.shieldedPlanChanged(rawPlatformText),
        ]
        for error in errors {
            var asked = 0
            let f = try makeFixture(spendOutcome: { asked += 1 })
            f.sdk.transferError = error
            let outcome = await f.coordinator.sendReviewedPlan(makeReview())
            XCTAssertEqual(asked, 1, "\(outcome)")
        }
    }

    func testEveryErrorTheSDKDocumentsAsNothingSentIsRejected() async throws {
        // The SDK documents each of these as refused before anything was broadcast, notes released (AC-16).
        let nothingSent: [Error] = [
            PlatformWalletError.shieldedBroadcastFailed(rawPlatformText, payment: Self.notSent),
            PlatformWalletError.shieldedNoRecordedAnchor(rawPlatformText, payment: Self.notSent),
            PlatformWalletError.shieldedMerkleWitnessUnavailable(rawPlatformText, payment: Self.notSent),
            PlatformWalletError.shieldedSpendTooManyNotes(rawPlatformText, payment: Self.notSent),
            PlatformWalletError.networkProtocolVersionUnsupported(rawPlatformText, payment: Self.notSent),
            PlatformWalletError.transactionBroadcastRejected(rawPlatformText, payment: Self.notSent),
        ]
        for error in nothingSent {
            let f = try makeFixture()
            f.sdk.transferError = error
            let outcome = await f.coordinator.sendReviewedPlan(makeReview())
            XCTAssertEqual(outcome, .rejected, "\(error)")
            XCTAssertEqual(f.sdk.transferCount, 1, "\(error)")
        }
    }

    // MARK: - AC-09: the send runs only in the reviewed scope

    func testALiveWalletOtherThanTheReviewedOneIsStaleScopeAndSendsNothing() async throws {
        let f = try makeFixture()
        f.sdk.walletId = Data(repeating: 8, count: 32)
        let outcome = await f.coordinator.sendReviewedPlan(makeReview())
        XCTAssertEqual(outcome, .staleScope, "the store's scope still matches; the wallet the send would use does not")
        XCTAssertEqual(f.sdk.transferCount, 0)
    }

    func testTheLiveManagerAndNetworkTheSendWouldUseMustBeTheReviewedOnes() async throws {
        // The store still holds the reviewed scope; what the send would run on does not.
        let same = ShieldedTransferCoordinator.LiveSpendScope(
            managerInstance: ObjectIdentifier(manager), network: "testnet")
        let other = ManagerToken()
        for (live, expected) in [
            (same, IdentityShieldedSendOutcome.confirmed),
            (.init(managerInstance: ObjectIdentifier(other), network: "testnet"), .staleScope),
            (.init(managerInstance: ObjectIdentifier(manager), network: "mainnet"), .staleScope),
        ] {
            let f = try makeFixture(liveScope: live)
            let outcome = await f.coordinator.sendReviewedPlan(makeReview())
            XCTAssertEqual(outcome, expected, "\(live)")
            XCTAssertEqual(f.sdk.transferCount, expected == .confirmed ? 1 : 0)
        }
        withExtendedLifetime(other) {}
    }

    func testTheLiveSpendScopeIsBuiltAsTheReviewsScopeRecordsIt() {
        // What the live send environment builds from the host's manager and network compares equal to a review
        // scope recorded on the same manager and network, both through `IdentityShieldedScope.networkKey`.
        XCTAssertNotEqual(IdentityShieldedScope.networkKey(.testnet), IdentityShieldedScope.networkKey(.mainnet))
        let recorded = makeReview(scope: IdentityShieldedScope(
            walletId: scope.walletId, network: IdentityShieldedScope.networkKey(.testnet), identityId: scope.identityId,
            identityIndex: scope.identityIndex, managerInstance: ObjectIdentifier(manager)))
        func matches(_ live: ShieldedTransferCoordinator.LiveSpendScope) -> Bool {
            ShieldedTransferCoordinator.matchesReviewedScope(
                recorded, walletId: recorded.scope.walletId,
                managerInstance: live.managerInstance, network: live.network)
        }
        let other = ManagerToken()
        XCTAssertTrue(matches(.init(manager: manager, network: .testnet)))
        XCTAssertFalse(matches(.init(manager: manager, network: .mainnet)))
        XCTAssertFalse(matches(.init(manager: other, network: .testnet)))
        withExtendedLifetime(other) {}
    }

    func testAReviewWhoseIdentityAccountIsNotTheScopesIdentityIsStaleScopeAndSendsNothing() async throws {
        let f = try makeFixture()
        let other = IdentityShieldedAccountStore.accountBase + 2
        let toOther = await f.coordinator.sendReviewedPlan(makeReview(source: 0, destination: other))
        XCTAssertEqual(toOther, .staleScope)
        let fromOther = await f.coordinator.sendReviewedPlan(makeReview(source: other, destination: 0, digest: 2))
        XCTAssertEqual(fromOther, .staleScope)
        XCTAssertEqual(f.sdk.transferCount, 0)
    }

    func testTheLiveScopeMustMatchInWalletManagerAndNetwork() {
        // The live check compares what the send would use against the reviewed scope, field by field.
        let review = makeReview()
        let other = ManagerToken()
        XCTAssertTrue(ShieldedTransferCoordinator.matchesReviewedScope(
            review, walletId: scope.walletId, managerInstance: ObjectIdentifier(manager), network: "testnet"))
        XCTAssertFalse(ShieldedTransferCoordinator.matchesReviewedScope(
            review, walletId: scope.walletId, managerInstance: ObjectIdentifier(other), network: "testnet"),
                       "another manager than the reviewed one")
        XCTAssertFalse(ShieldedTransferCoordinator.matchesReviewedScope(
            review, walletId: scope.walletId, managerInstance: ObjectIdentifier(manager), network: "mainnet"),
                       "the same wallet and a reused manager address on another network")
        XCTAssertFalse(ShieldedTransferCoordinator.matchesReviewedScope(
            review, walletId: Data(repeating: 8, count: 32), managerInstance: ObjectIdentifier(manager),
            network: "testnet"))
    }

    // MARK: - Logs name the source kind and the error that decided the outcome, never its text

    private func sendLogLines(_ run: () async -> Void) async -> [String] {
        let capture = CapturingLogger(marker: "Identity shielded send")
        DDLog.add(capture, with: .all)
        await run()
        DDLog.flushLog()
        DDLog.remove(capture)
        return capture.texts
    }

    func testTheSettledLineNamesTheErrorCaseWithoutPlatformText() async throws {
        for (error, outcome, name) in [
            (PlatformWalletError.shieldedNoRecordedAnchor(rawPlatformText, payment: Self.notSent), "rejected", "shieldedNoRecordedAnchor"),
            (PlatformWalletError.shieldedSpendUnconfirmed(rawPlatformText), "unknown", "shieldedSpendUnconfirmed"),
        ] {
            let f = try makeFixture()
            f.sdk.transferError = error
            let lines = await sendLogLines { _ = await f.coordinator.sendReviewedPlan(makeReview()) }
            let settled = lines.filter { $0.contains("settled") }
            XCTAssertEqual(settled.count, 1, "\(lines)")
            XCTAssertTrue(settled.allSatisfy { $0.contains(outcome) && $0.contains(name) }, "\(settled)")
            XCTAssertFalse(lines.contains { $0.contains(rawPlatformText) }, "\(lines)")
        }
    }

    // spec §6.1: every send line names the kind of source, and nothing that identifies it.
    func testEverySendLineNamesTheSourceKind() async throws {
        for (source, kind) in [(UInt32(0), "source=shielded"), (identityAccount, "source=identityShielded")] {
            let f = try makeFixture()
            let review = makeReview(source: source, destination: source == 0 ? identityAccount : 0)
            let lines = await sendLogLines { _ = await f.coordinator.sendReviewedPlan(review) }
            XCTAssertFalse(lines.isEmpty)
            XCTAssertTrue(lines.allSatisfy { $0.contains(kind) }, "\(lines)")
            XCTAssertFalse(lines.contains { $0.contains(String(identityAccount)) }, "no account number: \(lines)")
        }
    }

    func testARefusedSendLineNamesTheSourceKind() async throws {
        let f = try makeFixture()
        f.sdk.addressError = PlatformWalletError.invalidHandle(rawPlatformText)
        let lines = await sendLogLines {
            _ = await f.coordinator.sendReviewedPlan(makeReview(source: identityAccount, destination: 0))
        }
        let refused = lines.filter { $0.contains("refused") }
        XCTAssertEqual(refused.count, 1, "\(lines)")
        XCTAssertTrue(refused.allSatisfy { $0.contains("source=identityShielded") }, "\(refused)")
    }

    // A failed read of the destination's address proves nothing about it: refused before the PIN, review not used up.
    func testAFailedDestinationReadIsRefusedBeforeThePINAndTheReviewStaysConfirmable() async throws {
        let f = try makeFixture()
        f.sdk.addressError = PlatformWalletError.invalidHandle(rawPlatformText)
        let review = makeReview(source: 0, digest: 6)
        let outcome = await f.coordinator.sendReviewedPlan(review)
        XCTAssertEqual(outcome, .refused(.balanceNotRead))
        XCTAssertEqual(f.auth.calls, 0)
        f.sdk.addressError = nil
        f.sdk.addresses = [0: mainAddress, identityAccount: mainAddress]
        let again = await f.coordinator.sendReviewedPlan(review)
        XCTAssertNotEqual(again, .busy, "the review was used up by a failed read")
    }

    func testAnUnavailableDestinationLineNamesTheError() async throws {
        let f = try makeFixture()
        f.sdk.addressError = PlatformWalletError.invalidHandle(rawPlatformText)
        let lines = await sendLogLines { _ = await f.coordinator.sendReviewedPlan(makeReview()) }
        let refused = lines.filter { $0.contains("destination unavailable") }
        XCTAssertEqual(refused.count, 1, "\(lines)")
        XCTAssertTrue(refused.allSatisfy { $0.contains("invalidHandle") }, "\(refused)")
        XCTAssertFalse(lines.contains { $0.contains(rawPlatformText) }, "\(lines)")
    }

    func testTheReviewedSendReadsRustsClassNotAListOfCases() async throws {
        let f = try makeFixture()
        f.sdk.transferError = PlatformWalletError.shieldedBalanceBusy(rawPlatformText, payment: Self.notSent)
        let busy = await f.coordinator.sendReviewedPlan(makeReview())
        XCTAssertEqual(busy, .rejected, "Rust classed it NotSent: nothing moved, as the gate reads it")

        let g = try makeFixture()
        g.sdk.transferError = PlatformWalletError.shieldedBroadcastFailed(rawPlatformText, payment: .maybeSent)
        let maybe = await g.coordinator.sendReviewedPlan(makeReview())
        XCTAssertEqual(maybe, .unknown, "Rust could not prove it: possibly sent")
    }

    func testAReviewLeavesTheOutcomeOfAnEarlierRouteOnTheCoordinator() async throws {
        let f = try makeFixture()
        // A route refused for its source account: a failed route outcome, nothing sent.
        await f.coordinator.performWithdraw(
            amountCredits: 1_000, sourceAccount: identityAccount, toCoreAddress: "yTestCoreAddress")
        guard case .failed = f.coordinator.phase else { return XCTFail("\(f.coordinator.phase)") }
        let before = f.coordinator.phase

        _ = await f.coordinator.sendReviewedPlan(makeReview())

        XCTAssertEqual(f.coordinator.phase, before, "the review does not rewrite the route's outcome")
    }

    func testAReviewFromAHeldSourceIsRefusedBeforeThePINAndCanBeConfirmedLater() async throws {
        let f = try makeFixture()
        f.gate.refusal = .held(.pending)
        let review = makeReview()
        let refused = await f.coordinator.sendReviewedPlan(review)
        XCTAssertEqual(refused, .refused(.held(.pending)), "the reason comes back, nothing sent")
        XCTAssertEqual(f.auth.calls, 0, "no PIN for a refused spend")
        XCTAssertEqual(f.sdk.events, [], "nothing read or sent")

        f.gate.refusal = nil
        let sent = await f.coordinator.sendReviewedPlan(review)
        XCTAssertEqual(sent, .confirmed, "the review was not consumed by the refusal")
    }

    func testAReviewRefusedAtTheSpendsStartAfterThePINStaysConfirmable() async throws {
        let f = try makeFixture()
        f.gate.beginRefusal = .held(.pending)
        let review = makeReview()
        let refused = await f.coordinator.sendReviewedPlan(review)
        XCTAssertEqual(refused, .refused(.held(.pending)), "the reason comes back, nothing sent")

        f.gate.beginRefusal = nil
        let sent = await f.coordinator.sendReviewedPlan(review)
        XCTAssertEqual(sent, .confirmed, "a refusal sent nothing and does not consume the review")
    }

    // MARK: - An error of another type never proves nothing was sent

    func testAnErrorOfAnotherTypeNeverProvesNothingWasSent() {
        struct Opaque: Error {}
        XCTAssertFalse(ShieldedTransferCoordinator.provesNothingWasSent(Opaque()))
        XCTAssertFalse(ShieldedTransferCoordinator.provesNothingWasSent(
            PlatformWalletError.shieldedSpendUnconfirmed(rawPlatformText)))
        XCTAssertFalse(ShieldedTransferCoordinator.provesNothingWasSent(
            PlatformWalletError.transactionBroadcastUnconfirmed(rawPlatformText)))
    }

    // MARK: - ADR-0123: one transfer at a time across Internal Transfer

    private func routeRequest() -> InternalTransferRequest {
        InternalTransferRequest(
            kind: .route(.shieldedToCore), amountDuffsUnsigned: 100_000, creditsAmount: 100_000_000,
            coreToPlatformLockDuffs: nil, isFullShieldedSweep: false, platformShieldAmountWasMax: false)
    }

    func testWhileTheRunnerSendsAReviewNoRouteTransferAndNoSecondReviewStarts() async throws {
        let f = try makeFixture()
        f.sdk.holdTransfer = true
        let runner = InternalTransferRunner.makeForTesting(coordinator: f.coordinator)
        var first: IdentityShieldedSendOutcome?
        Task { first = await runner.sendReviewedPlan(self.makeReview()) }
        await spinUntil { f.sdk.transferIsHeld }
        XCTAssertTrue(f.sdk.transferIsHeld)

        let route = await runner.start(routeRequest())
        XCTAssertEqual(route, .busy, "a route transfer waits for the review's send")
        let second = await runner.sendReviewedPlan(makeReview(digest: 2))
        XCTAssertEqual(second, .busy, "a second review waits too")

        f.sdk.releaseTransfer()
        await spinUntil { first != nil }
        XCTAssertEqual(first, .confirmed)
        XCTAssertEqual(f.sdk.transferCount, 1)
    }

    func testWhileTheRunnerAuthorizesAReviewNoRouteTransferStarts() async throws {
        let f = try makeFixture()
        f.auth.hold = true
        let runner = InternalTransferRunner.makeForTesting(coordinator: f.coordinator)
        var first: IdentityShieldedSendOutcome?
        Task { first = await runner.sendReviewedPlan(self.makeReview()) }
        await spinUntil { f.auth.held != nil }

        let route = await runner.start(routeRequest())
        XCTAssertEqual(route, .busy, "the PIN check of the review holds the door")

        f.auth.release()
        await spinUntil { first != nil }
        XCTAssertEqual(first, .confirmed)
    }

    func testWhileARouteTransferRunsNoReviewStarts() async throws {
        // The route is in flight on the runner while the coordinator's own phase is still idle: only the
        // runner's door can refuse the review.
        let f = try makeFixture()
        let runner = InternalTransferRunner.makeForTesting(coordinator: f.coordinator)
        let route = await DWIdentityAuthorizer.preauthorized { await runner.start(routeRequest()) }
        XCTAssertEqual(route, .started)
        let review = await runner.sendReviewedPlan(makeReview())
        XCTAssertEqual(review, .busy)
        XCTAssertEqual(f.sdk.transferCount, 0)
        XCTAssertEqual(f.auth.calls, 0, "no PIN is asked for a review that cannot start")
    }

    // MARK: - One review submits at most once

    func testSecondConfirmOfAConfirmedReviewIsBusyAndNeverCallsTheSDKTwice() async throws {
        let f = try makeFixture()
        let review = makeReview()

        let first = await f.coordinator.sendReviewedPlan(review)
        let second = await f.coordinator.sendReviewedPlan(review)

        XCTAssertEqual(first, .confirmed)
        XCTAssertEqual(second, .busy)
        XCTAssertEqual(f.sdk.transferCount, 1)
        XCTAssertEqual(f.auth.calls, 1, "the guard comes before auth: a busy confirm asks for no PIN")
    }

    func testDoubleTapWhileTheTransferIsInFlightCallsTheSDKOnce() async throws {
        let f = try makeFixture()
        f.sdk.holdTransfer = true
        let review = makeReview()

        let first = Task { await f.coordinator.sendReviewedPlan(review) }
        await spinUntil { f.sdk.transferIsHeld }
        XCTAssertTrue(f.sdk.transferIsHeld)

        let second = await f.coordinator.sendReviewedPlan(review)
        XCTAssertEqual(second, .busy)

        f.sdk.releaseTransfer()
        let firstOutcome = await first.value
        XCTAssertEqual(firstOutcome, .confirmed)
        XCTAssertEqual(f.sdk.transferCount, 1)
        XCTAssertEqual(f.auth.calls, 1)
    }

    func testDoubleTapWhileTheCheckIsOpenAsksOnceAndSendsOnce() async throws {
        let f = try makeFixture()
        f.auth.hold = true
        let review = makeReview()

        let first = Task { await f.coordinator.sendReviewedPlan(review) }
        await spinUntil { f.auth.held != nil }

        let second = await f.coordinator.sendReviewedPlan(review)
        XCTAssertEqual(second, .busy)

        f.auth.release()
        let firstOutcome = await first.value
        XCTAssertEqual(firstOutcome, .confirmed)
        XCTAssertEqual(f.auth.calls, 1)
        XCTAssertEqual(f.sdk.transferCount, 1)
    }

    // MARK: - An SDK error outside the known set

    func testAnSDKErrorOutsideTheKnownSetIsUnknownNeverRejectedAndNeverResent() async throws {
        // AC-16: «rejected» only when the outcome says for certain no money moved;
        // anything else leaves it unknown whether money moved, which is AC-10.
        let f = try makeFixture()
        struct Opaque: Error {}
        f.sdk.transferError = Opaque()
        let review = makeReview()
        let first = await f.coordinator.sendReviewedPlan(review)
        XCTAssertEqual(first, .unknown)
        let again = await f.coordinator.sendReviewedPlan(review)
        XCTAssertEqual(again, .busy)
        XCTAssertEqual(f.sdk.transferCount, 1)
    }

    // MARK: - A missing address, a stale scope, a changed plan

    func testAMissingDestinationAddressSendsNothingAndIsAPlainError() async throws {
        let f = try makeFixture()
        f.sdk.addresses = [0: mainAddress]
        let outcome = await f.coordinator.sendReviewedPlan(makeReview(source: 0, destination: identityAccount))
        XCTAssertEqual(outcome, .rejected)
        XCTAssertEqual(f.sdk.transferCount, 0)
    }

    func testAStaleScopeConsumesTheReviewSoOnlyAFreshReviewCanBeSent() async throws {
        let f = try makeFixture()
        let review = makeReview(scope: makeScope(identity: 9, index: 1))
        let first = await f.coordinator.sendReviewedPlan(review)
        XCTAssertEqual(first, .staleScope)
        let again = await f.coordinator.sendReviewedPlan(review)
        XCTAssertEqual(again, .busy)
        XCTAssertEqual(f.sdk.transferCount, 0)
        let fresh = await f.coordinator.sendReviewedPlan(makeReview())
        XCTAssertEqual(fresh, .confirmed)
    }

    func testAChangedPlanConsumesTheReviewSoOnlyAFreshReviewCanBeSent() async throws {
        let f = try makeFixture()
        f.sdk.transferError = PlatformWalletError.shieldedPlanChanged(rawPlatformText)
        let review = makeReview()
        let first = await f.coordinator.sendReviewedPlan(review)
        XCTAssertEqual(first, .planChanged)
        let again = await f.coordinator.sendReviewedPlan(review)
        XCTAssertEqual(again, .busy)
        XCTAssertEqual(f.sdk.transferCount, 1)
        f.sdk.transferError = nil
        let fresh = await f.coordinator.sendReviewedPlan(makeReview(digest: 2))
        XCTAssertEqual(fresh, .confirmed)
        XCTAssertEqual(
            f.sdk.events.last,
            .transfer(account: 0, recipient: identityAddress, digest: Data(repeating: 2, count: 32)))
    }
}
