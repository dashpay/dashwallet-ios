//
//  IdentityShieldedPendingTests.swift
//  DashWalletTests
//
//  A transfer whose outcome is unknown is marked pending in Internal Transfer, stays out of the
//  app's hands (never resent, no timer) and is logged at launch (identity-shielded AC-10;
//  ADR-0107). Pending is read from the SDK's rows: an activity row of the wallet with status
//  Pending (0) that carries spent nullifiers, i.e. a reserved spend whose outcome is not settled.
//
//  The API under test:
//  - `struct PendingShieldedSpend: Equatable { account: UInt32; kindTag: Int; createdAtMs: UInt64;
//     init(account:kindTag:createdAtMs:); func ageInWholeHours(now: Date) -> Int }`;
//  - `ShieldedTransferCoordinator.pendingShieldedSpends(in: ModelContext, walletId: Data) -> [PendingShieldedSpend]`
//    (every account of the wallet; status 0 and non-empty `spentNullifiers`);
//  - `ShieldedTransferCoordinator.logUnsettledSpendsAtLaunch(in:walletId:now:log:)`, one line per
//    pending spend, format `Pending shielded spend at launch: kind=<kindTag> source=<source> age=<hours>h`,
//    `log` defaulting to `DWLogger.log`;
//  - on the view model `applyShieldedHolds(_:)` (the sync owner's one published hold read, T76),
//    `hasPendingForPair: Bool` and `pendingBannerText: String?`.
//
//  Text: "A transfer is still confirming. Don't resend it." (SCR-04 pending, SystemMessageView).
//

@testable import dashpay
import Foundation
import SwiftDashSDK
import SwiftData
import XCTest

@MainActor
private final class PendingFakeSDK: ShieldedSpendSDK {
    let walletId = Data(repeating: 7, count: 32)
    var transfers: [(account: UInt32, digest: Data)] = []
    var transferError: Error?

    func shieldedDefaultAddress(account: UInt32) throws -> Data? { Data(repeating: 0xB1, count: 43) }
    func spendsByAmount(from account: UInt32) -> Bool { account == 0 }
    func sweepAvailability(
        feeKind: PlatformWalletManager.ShieldedFeeKind, account: UInt32
    ) -> ShieldedSweepAvailability { .unavailable }
    func oneTransactionCeiling(
        feeKind: PlatformWalletManager.ShieldedFeeKind, account: UInt32
    ) -> ShieldedSpendCeiling { .known(.max) }
    func shieldedWithdraw(account: UInt32, toCoreAddress: String, amount: UInt64) async throws {}
    func shieldedUnshield(account: UInt32, toPlatformAddress: String, amount: UInt64) async throws {}
    func shieldedTransfer(account: UInt32, recipientRaw43: Data, amount: UInt64) async throws {}
    func shieldedTip(_ review: ContactPaymentReview) async throws {}
    func shieldedTransfer(account: UInt32, recipientRaw43: Data, plan: IdentityShieldedSpendPlan) async throws {
        transfers.append((account, plan.digest))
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
private final class PendingFakeIdentityCalls: IdentityShieldedSDKCalling {
    func prepare(scope: IdentityShieldedScope) async throws {}
    func readBalance(scope: IdentityShieldedScope) async throws -> IdentityShieldedBalanceReading { .noHistory }
    func isTransientReadError(_ error: Error) -> Bool { false }
    func mayBeLastingFailure(_ error: Error) -> Bool { false }
}

@MainActor
final class IdentityShieldedPendingTests: XCTestCase {
    private final class ManagerToken {}

    private let manager = ManagerToken()
    private let walletId = Data(repeating: 7, count: 32)
    private let identityAccount = IdentityShieldedAccountStore.accountBase + 1
    private let otherIdentityAccount = IdentityShieldedAccountStore.accountBase + 2
    private let balance: UInt64 = 10_000_000_000
    private let sentKind = 3
    private let withdrawalKind = 5
    private let bannerText = "A transfer is still confirming. Don't resend it."
    private lazy var scope = IdentityShieldedScope(
        walletId: walletId, network: "testnet", identityId: Data(repeating: 1, count: 32),
        identityIndex: 1, managerInstance: ObjectIdentifier(manager))

    // MARK: Rows

    private func makeContext() throws -> ModelContext {
        let configuration = ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        return ModelContext(try ModelContainer(for: DashModelContainer.schema, configurations: [configuration]))
    }

    private func insertRow(
        _ context: ModelContext, wallet: Data? = nil, account: UInt32, kind: Int = 3, status: Int = 0,
        nullifiers: Data = Data(repeating: 9, count: 32), createdAtMs: UInt64 = 0, entry: UInt8 = 1
    ) {
        context.insert(PersistentShieldedActivity(
            walletId: wallet ?? walletId, accountIndex: account, entryId: Data([entry]), kindTag: kind, direction: 1,
            status: status, amount: 777_001, fee: 1, hasFee: true, blockHeight: 0, hasBlockHeight: false,
            createdAtMs: createdAtMs, identityId: Data(), counterparty: Data(), memo: Data(),
            noteCmxs: Data(repeating: 0xCC, count: 32), spentNullifiers: nullifiers))
    }

    // MARK: Pending read from the rows

    func testPendingIsASpendRowWithStatusPendingOnAnyAccountOfTheWallet() throws {
        let context = try makeContext()
        insertRow(context, account: 0, entry: 1)
        insertRow(context, account: identityAccount, entry: 2)
        insertRow(context, account: 0, status: 1, entry: 3)
        insertRow(context, account: 0, status: 2, entry: 4)
        insertRow(context, account: 0, status: 3, entry: 5)
        insertRow(context, account: 0, nullifiers: Data(), entry: 6)
        insertRow(context, wallet: Data(repeating: 8, count: 32), account: 0, entry: 7)
        try context.save()

        let pending = ShieldedTransferCoordinator.pendingShieldedSpends(in: context, walletId: walletId)

        XCTAssertEqual(
            pending.map(\.account).sorted(), [0, identityAccount],
            "only Pending rows with a reserved spend of this wallet; settled, received and other-wallet rows are not")
    }

    func testAgeIsInWholeHours() {
        let spend = PendingShieldedSpend(account: 0, kindTag: sentKind, createdAtMs: 1_000_000)
        let start = Date(timeIntervalSince1970: 1_000)
        XCTAssertEqual(spend.ageInWholeHours(now: start.addingTimeInterval(3 * 3600 + 3599)), 3)
        XCTAssertEqual(spend.ageInWholeHours(now: start.addingTimeInterval(59 * 60)), 0)
        XCTAssertEqual(spend.ageInWholeHours(now: start.addingTimeInterval(-3600)), 0, "never negative")
    }

    // MARK: Launch log

    func testLaunchLogsOneLineForEachUnsettledSpendWithKindSourceAndAgeAndNothingElse() throws {
        let context = try makeContext()
        let created: UInt64 = 5_000_000
        insertRow(context, account: 0, kind: sentKind, createdAtMs: created, entry: 1)
        insertRow(context, account: identityAccount, kind: withdrawalKind, createdAtMs: created, entry: 2)
        insertRow(context, account: 0, status: 1, createdAtMs: created, entry: 3)
        try context.save()
        let now = Date(timeIntervalSince1970: Double(created) / 1000 + 5 * 3600 + 120)

        var lines: [String] = []
        ShieldedTransferCoordinator.logUnsettledSpendsAtLaunch(
            in: context, walletId: walletId, now: now, log: { lines.append($0) })

        XCTAssertEqual(
            lines.sorted(),
            [
                "Pending shielded spend at launch: kind=3 source=shielded age=5h",
                "Pending shielded spend at launch: kind=5 source=identityShielded age=5h",
            ])
        for line in lines {
            XCTAssertFalse(line.contains("777001"), "no amount")
            XCTAssertFalse(line.lowercased().contains("cc"), "no note data")
            XCTAssertFalse(line.contains("09"), "no nullifier or entry id")
        }
    }

    func testLaunchLogsNothingWhenNothingIsPending() throws {
        let context = try makeContext()
        insertRow(context, account: 0, status: 1, entry: 1)
        try context.save()

        var lines: [String] = []
        ShieldedTransferCoordinator.logUnsettledSpendsAtLaunch(
            in: context, walletId: walletId, now: Date(), log: { lines.append($0) })
        XCTAssertEqual(lines, [])
    }

    func testLaunchLogSendsNothingAndLeavesTheCoordinatorIdle() async throws {
        let context = try makeContext()
        insertRow(context, account: 0, entry: 1)
        try context.save()
        let sdk = PendingFakeSDK()
        let coordinator = try makeCoordinator(sdk)
        ShieldedTransferCoordinator.logUnsettledSpendsAtLaunch(
            in: context, walletId: walletId, now: Date(), log: { _ in })
        await Task.yield()
        XCTAssertEqual(sdk.transfers.count, 0, "launch reads and logs; it sends nothing")
        XCTAssertEqual(coordinator.phase, .idle)
    }

    // MARK: New transfers stay possible, a confirmation sends at most once

    private func makeCoordinator(_ sdk: PendingFakeSDK) throws -> ShieldedTransferCoordinator {
        let store = IdentityShieldedAccountStore(sdk: PendingFakeIdentityCalls())
        store.setScope(scope)
        let suite = "IdentityShieldedPendingTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return ShieldedTransferCoordinator(
            failureStore: AssetLockFailureStore(defaults: defaults), authorize: {}, spendSDK: sdk,
            identityShieldedStore: store, spendGate: RecordingSpendGate())
    }

    private func review(digest: UInt8) -> IdentityShieldedReview {
        IdentityShieldedReview(
            plan: IdentityShieldedSpendPlan(
                amount: 1_000_000, fee: 100, totalInput: 1_000_100, totalDebited: 1_000_100, noteCount: 1,
                digest: Data(repeating: digest, count: 32)),
            sourceAccount: 0, destinationAccount: identityAccount, scope: scope)
    }

    func testAPendingTransferDoesNotBlockANewReviewAndAnUnknownOutcomeIsNeverResent() async throws {
        let sdk = PendingFakeSDK()
        sdk.transferError = PlatformWalletError.shieldedSpendUnconfirmed("raw platform text")
        let coordinator = try makeCoordinator(sdk)
        let first = review(digest: 1)

        let firstOutcome = await coordinator.sendReviewedPlan(first)
        XCTAssertEqual(firstOutcome, .unknown)
        XCTAssertEqual(sdk.transfers.count, 1)

        let again = await coordinator.sendReviewedPlan(first)
        XCTAssertEqual(again, .busy, "the same review is never submitted twice")
        XCTAssertEqual(sdk.transfers.count, 1, "no resend by the app")

        sdk.transferError = nil
        let second = await coordinator.sendReviewedPlan(review(digest: 2))
        XCTAssertEqual(second, .confirmed, "a new review is not blocked by the pending transfer")
        XCTAssertEqual(sdk.transfers.map(\.digest), [Data(repeating: 1, count: 32), Data(repeating: 2, count: 32)])
    }

    // MARK: The mark in Internal Transfer, read from the one published hold (T76)

    private func pending(_ account: UInt32) -> ShieldedHoldState {
        ShieldedHoldState(
            held: [account: ShieldedBalanceHold(reason: .pending, since: Date(timeIntervalSince1970: 1))],
            shieldedReconciling: false)
    }

    private func makeStore() async -> IdentityShieldedAccountStore {
        let store = IdentityShieldedAccountStore(sdk: PendingFakeIdentityCalls())
        store.setScope(scope)
        await store.syncPassFinished()
        return store
    }

    private func identityToShielded(_ holds: ShieldedHoldState) async -> InternalTransferViewModel {
        let model = InternalTransferViewModel.makeForPreview(
            shieldedCredits: balance, identityShieldedStore: await makeStore(),
            identityShieldedPlanner: ledgerPlanner())
        model.applyShieldedHolds(holds)
        model.selectStandaloneSource(.identityShielded)
        return model
    }

    private func shieldedToIdentity(_ holds: ShieldedHoldState) async -> InternalTransferViewModel {
        let model = InternalTransferViewModel.makeForPreview(
            shieldedCredits: balance, identityShieldedStore: await makeStore(),
            identityShieldedPlanner: ledgerPlanner())
        model.applyShieldedHolds(holds)
        model.selectStandaloneDestination(.identityShielded)
        return model
    }

    private func ledgerPlanner() -> IdentityShieldedTransferPlanner {
        IdentityShieldedTransferPlanner(plan: { [balance] _, amount in
            guard case .exact(let value) = amount, value + 1_000_000 <= balance else {
                throw PlatformWalletError.walletOperation("x")
            }
            return IdentityShieldedSpendPlan(
                amount: value, fee: 1_000_000, totalInput: value + 1_000_000, totalDebited: value + 1_000_000,
                noteCount: 1, digest: Data(repeating: 1, count: 32))
        }, spendable: { [balance] _ in balance })
    }

    private func waitUntil(_ condition: () -> Bool) async {
        for _ in 0..<400 where !condition() { try? await Task.sleep(nanoseconds: 5_000_000) }
    }

    func testAPendingSpendOfShieldedMarksTheShieldedAndIdentityPair() async {
        let model = await shieldedToIdentity(pending(0))
        XCTAssertTrue(model.hasPendingForPair)
        XCTAssertEqual(model.pendingBannerText, bannerText)
    }

    func testAPendingSpendOfTheIdentitysAccountMarksThePairInBothDirections() async {
        let holds = pending(identityAccount)
        for model in [await shieldedToIdentity(holds), await identityToShielded(holds)] {
            XCTAssertTrue(model.hasPendingForPair)
            XCTAssertEqual(model.pendingBannerText, bannerText)
        }
    }

    func testNothingPendingShowsNoMark() async {
        let model = await shieldedToIdentity(.none)
        XCTAssertFalse(model.hasPendingForPair)
        XCTAssertNil(model.pendingBannerText)
    }

    func testAPendingSpendOfANonActiveIdentityDoesNotMark() async {
        let model = await shieldedToIdentity(pending(otherIdentityAccount))
        XCTAssertFalse(model.hasPendingForPair, "it stays in History only")
        XCTAssertNil(model.pendingBannerText)
    }

    // AC-17 (2026-12-05): a pending spend of Shielded by any route holds the balances it touches.
    func testAPendingSpendOfShieldedByAnotherRouteMarksThePairToo() async {
        let model = await shieldedToIdentity(pending(0))
        XCTAssertTrue(model.hasPendingForPair)
    }

    func testAPairOnScreenThatIsNotShieldedAndIdentityShieldedIsNotMarked() async {
        let model = InternalTransferViewModel.makeForPreview(source: .core, target: .shielded, shieldedCredits: balance)
        model.applyShieldedHolds(pending(0))
        XCTAssertFalse(model.hasPendingForPair)
    }

    func testTheMarkGoesAwayWhenTheOutcomeSettles() async {
        let model = await shieldedToIdentity(pending(0))
        XCTAssertTrue(model.hasPendingForPair)

        model.applyShieldedHolds(.none)

        XCTAssertFalse(model.hasPendingForPair)
        XCTAssertNil(model.pendingBannerText)
    }

    // MARK: AC-10 amended 2026-12-05: a pending transfer holds the pair; nothing is planned until it settles

    func testWhilePendingNothingIsPlannedAndAfterTheOutcomeTheAmountOnScreenIs() async {
        let model = await shieldedToIdentity(pending(0))

        model.amountText = "0.01"
        await waitUntil { model.identityShieldedPlan != nil }

        XCTAssertNil(model.identityShieldedPlan, "no plan while a pending transfer holds the pair")
        XCTAssertFalse(model.canContinue)

        model.applyShieldedHolds(.none)
        await waitUntil { model.identityShieldedPlan != nil }
        XCTAssertNotNil(model.identityShieldedPlan, "the amount on screen is planned once the hold ends")
        XCTAssertTrue(model.canContinue)
    }
}
