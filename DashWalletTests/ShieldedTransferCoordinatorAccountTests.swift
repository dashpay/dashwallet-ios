//
//  ShieldedTransferCoordinatorAccountTests.swift
//  DashWalletTests
//
//  The coordinator's shielded spends take the source account as an explicit
//  parameter (ADR-0123): each route given account 0 (the
//  Shielded balance) spends from account 0. The tests with a nonzero source
//  account (Identity Shielded) prove the account is threaded through the seam:
//  a route spends from that account only, its row filters read that account
//  only, and a cancelled or failed PIN / biometric check sends nothing and can
//  confirm again. The live app does not spend a nonzero account by amount
//  until per-account availability exists (roadmap step 4): a route refuses it
//  with `unsupportedSourceAccount` before reading or sending anything, and the
//  static sweep read answers `.unavailable` for it.
//
//  The seam these tests drive:
//  - `ShieldedSpendSDK`, the SDK calls the coordinator makes, and
//    `spendsByAmount(from:)`, whether it spends an account by amount;
//  - `ShieldedTransferCoordinator.init(failureStore:authorize:spendSDK:liveSpendScope:identityShieldedStore:)`;
//  - `sourceAccount: UInt32` on `performWithdraw`, `performUnshield` and
//    `performShieldedTransfer`;
//  - `unspentNoteValues`, the row filter.
//

@testable import dashpay
import Foundation
import SwiftDashSDK
import SwiftData
import XCTest

@MainActor
private final class FakeShieldedSpendSDK: ShieldedSpendSDK {
    enum Spend: Equatable {
        case withdraw(account: UInt32)
        case unshield(account: UInt32)
        case transfer(account: UInt32)
    }

    let walletId = Data(repeating: 7, count: 32)
    var spends: [Spend] = []
    var defaultAddressAccounts: [UInt32] = []
    var availabilityAccounts: [UInt32] = []
    var defaultAddress: Data? = Data(repeating: 0xAB, count: 43)
    /// Which accounts this SDK spends by amount; every account unless a test narrows it.
    var spendsByAmountRule: (UInt32) -> Bool = { _ in true }
    /// Thrown by the by-amount spends after they are recorded.
    var spendError: Error?

    func spendsByAmount(from account: UInt32) -> Bool {
        spendsByAmountRule(account)
    }

    func shieldedDefaultAddress(account: UInt32) throws -> Data? {
        defaultAddressAccounts.append(account)
        return defaultAddress
    }

    /// The fake's sweep plan: above the withdrawal's Core fee, so a withdrawal's recipient gets a part of it.
    static let planCredits: UInt64 = 10_000_000_000

    func oneTransactionCeiling(
        feeKind: PlatformWalletManager.ShieldedFeeKind, account: UInt32
    ) -> ShieldedSpendCeiling {
        availabilityAccounts.append(account)
        return .known(ShieldedTransferCoordinator.recipientCredits(ofSpend: Self.planCredits, feeKind: feeKind))
    }

    func sweepAvailability(
        feeKind: PlatformWalletManager.ShieldedFeeKind,
        account: UInt32
    ) -> ShieldedSweepAvailability {
        availabilityAccounts.append(account)
        return .ready(ShieldedSweepPlan(
            amountCredits: FakeShieldedSpendSDK.planCredits, feeCredits: 1, inputCredits: FakeShieldedSpendSDK.planCredits + 1,
            remainingCredits: 0, followUpCredits: 0))
    }

    func shieldedWithdraw(account: UInt32, toCoreAddress: String, amount: UInt64) async throws {
        spends.append(.withdraw(account: account))
        if let spendError { throw spendError }
    }

    func shieldedUnshield(account: UInt32, toPlatformAddress: String, amount: UInt64) async throws {
        spends.append(.unshield(account: account))
        if let spendError { throw spendError }
    }

    func shieldedTransfer(account: UInt32, recipientRaw43: Data, amount: UInt64) async throws {
        spends.append(.transfer(account: account))
        if let spendError { throw spendError }
    }

    /// Not exercised here; the plan-bound transfer is covered by `ShieldedTransferCoordinatorPlanTests`.
    func shieldedTransfer(account: UInt32, recipientRaw43: Data, plan: IdentityShieldedSpendPlan) async throws {
        spends.append(.transfer(account: account))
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

    /// The pool top-up refuses unless a test lets it complete.
    var poolTopUpCompletes = false

    func shieldedIdentityTopUpFromPool(
        account: UInt32, identityId: Data, amount: UInt64, plan: ShieldedSpendPlan?
    ) async throws {
        guard poolTopUpCompletes else { throw PlatformWalletError.shieldedPlanChanged("not exercised") }
    }
}

@MainActor
final class ShieldedTransferCoordinatorAccountTests: XCTestCase {
    private let identityAccount: UInt32 = 0x4000_0001
    private let recipient = Data(repeating: 0xCD, count: 43)

    private enum Route: CaseIterable {
        case toCore
        case toPlatform
        case shieldedToShielded
    }

    private func makeCoordinator(
        _ sdk: FakeShieldedSpendSDK,
        authorize: @escaping @MainActor () async throws -> Void = {},
        spendOutcome: (@MainActor () -> Void)? = nil,
        gate: RecordingSpendGate? = nil,
        liveSpendScope: ShieldedTransferCoordinator.LiveSpendScope? = nil
    ) throws -> ShieldedTransferCoordinator {
        let gate = gate ?? RecordingSpendGate()
        let suite = "ShieldedTransferCoordinatorAccountTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        gate.onEnd = { _ in spendOutcome?() }
        return ShieldedTransferCoordinator(
            failureStore: AssetLockFailureStore(defaults: defaults),
            authorize: authorize,
            spendSDK: sdk,
            liveSpendScope: liveSpendScope,
            spendOutcome: spendOutcome,
            spendGate: gate)
    }

    /// A sweep asks for the fake's whole sweep plan, so it matches the re-priced amount: what its recipient
    /// receives, which for a withdrawal is the plan less the Core fee.
    private func run(
        _ route: Route, on coordinator: ShieldedTransferCoordinator, account: UInt32, sweepAll: Bool = false
    ) async {
        let feeKind: PlatformWalletManager.ShieldedFeeKind
        switch route {
        case .toCore: feeKind = .withdrawal
        case .toPlatform: feeKind = .unshield
        case .shieldedToShielded: feeKind = .transfer
        }
        // A typed amount within Platform's withdrawal range, which a withdrawal to Core checks before anything else.
        let amount: UInt64 = sweepAll
            ? ShieldedTransferCoordinator.recipientCredits(ofSpend: FakeShieldedSpendSDK.planCredits, feeKind: feeKind)
            : 2_000_000
        switch route {
        case .toCore:
            await coordinator.performWithdraw(
                amountCredits: amount, sourceAccount: account, sweepAll: sweepAll,
                toCoreAddress: "yTestCoreAddress")
        case .toPlatform:
            await coordinator.performUnshield(
                amountCredits: amount, sourceAccount: account, sweepAll: sweepAll,
                toPlatformAddress: "tdash1testplatform")
        case .shieldedToShielded:
            await coordinator.performShieldedTransfer(
                amountCredits: amount, sourceAccount: account, sweepAll: sweepAll, recipientRaw43: recipient)
        }
    }

    private func expectedSpend(_ route: Route, account: UInt32) -> FakeShieldedSpendSDK.Spend {
        switch route {
        case .toCore: return .withdraw(account: account)
        case .toPlatform: return .unshield(account: account)
        case .shieldedToShielded: return .transfer(account: account)
        }
    }

    // MARK: - Every outcome asks the sync owner (T75, AC-06, AC-17)

    func testEveryRouteOutcomeConfirmedRejectedOrUnknownAsksTheSyncOwnerOnce() async throws {
        let outcomes: [(String, Error?)] = [
            ("confirmed", nil),
            ("rejected", PlatformWalletError.shieldedBroadcastFailed("refused")),
            ("unknown", PlatformWalletError.shieldedSpendUnconfirmed("not known")),
        ]
        for route in Route.allCases {
            for (name, error) in outcomes {
                let sdk = FakeShieldedSpendSDK()
                sdk.spendError = error
                var asked = 0
                let coordinator = try makeCoordinator(sdk, spendOutcome: { asked += 1 })
                await run(route, on: coordinator, account: 0)
                XCTAssertEqual(asked, 1, "\(route) \(name)")
            }
        }
    }

    func testARouteRefusedBeforeAnySpendAsksNothing() async throws {
        struct Cancelled: Error {}
        for route in Route.allCases {
            let sdk = FakeShieldedSpendSDK()
            var asked = 0
            let coordinator = try makeCoordinator(sdk, authorize: { throw Cancelled() }, spendOutcome: { asked += 1 })
            await run(route, on: coordinator, account: 0)
            XCTAssertEqual(asked, 0, "\(route): nothing was sent")
        }
    }

    // MARK: - A held source is refused before the PIN and sends nothing (AC-17)

    func testEveryRouteFromAHeldSourceIsRefusedBeforeThePINAndSendsNothing() async throws {
        for route in Route.allCases {
            for sweepAll in [false, true] {
                let sdk = FakeShieldedSpendSDK()
                let gate = RecordingSpendGate()
                gate.refusal = .held(.pending)
                var authorizeCalls = 0
                let coordinator = try makeCoordinator(sdk, authorize: { authorizeCalls += 1 }, gate: gate)
                await run(route, on: coordinator, account: 0, sweepAll: sweepAll)
                let label = "\(route) sweepAll=\(sweepAll)"
                XCTAssertEqual(sdk.spends, [], "\(label): nothing is sent")
                XCTAssertEqual(authorizeCalls, 0, "\(label): no PIN for a refused spend")
                XCTAssertTrue(coordinator.lastFailureSentNothing, label)
                XCTAssertEqual(
                    coordinator.phase,
                    .failed(ShieldedTransferCoordinator.failureMessage(
                        for: ShieldedSpendRefusal.held(.pending), sentNothing: true)), label)
            }
        }
    }

    // MARK: - Account 0: a route given it spends from it; Core to Shielded asks for its address

    func testEachRouteGivenAccountZeroSpendsFromAccountZero() async throws {
        for route in Route.allCases {
            let sdk = FakeShieldedSpendSDK()
            let coordinator = try makeCoordinator(sdk)
            await run(route, on: coordinator, account: 0)
            XCTAssertEqual(sdk.spends, [expectedSpend(route, account: 0)], "\(route)")
            XCTAssertEqual(sdk.availabilityAccounts, [0], "\(route): the spend ceiling reads account 0")
            XCTAssertEqual(coordinator.phase, .success, "\(route)")
        }
    }

    func testCoreToShieldedAsksForTheShieldedAddressOfAccountZero() async throws {
        let sdk = FakeShieldedSpendSDK()
        sdk.defaultAddress = nil
        let coordinator = try makeCoordinator(sdk)
        await coordinator.performAssetLock(funding: .coinJoinDrain)
        XCTAssertEqual(sdk.defaultAddressAccounts, [0])
        XCTAssertEqual(sdk.spends, [])
    }

    // MARK: - A non-zero source account is the one spent and read

    func testEachRouteSpendsFromTheRoutesSourceAccount() async throws {
        for route in Route.allCases {
            let sdk = FakeShieldedSpendSDK()
            let coordinator = try makeCoordinator(sdk)
            await run(route, on: coordinator, account: identityAccount)
            XCTAssertEqual(sdk.spends, [expectedSpend(route, account: identityAccount)], "\(route)")
            XCTAssertEqual(
                sdk.availabilityAccounts, [identityAccount], "\(route): the spend ceiling reads that account only")
            XCTAssertEqual(coordinator.phase, .success, "\(route)")
        }
    }

    // MARK: - A source account the SDK does not spend by amount is refused

    func testEachRouteRefusesASourceAccountTheSDKDoesNotSpendByAmountAndCanSendFromShieldedAfter() async throws {
        let refusal = ShieldedTransferCoordinator.CoordinatorError.unsupportedSourceAccount
        for route in Route.allCases {
            for sweepAll in [false, true] {
                let label = "\(route) sweepAll=\(sweepAll)"
                let sdk = FakeShieldedSpendSDK()
                sdk.spendsByAmountRule = { $0 == 0 }
                var authorizeCalls = 0
                let coordinator = try makeCoordinator(sdk) { authorizeCalls += 1 }

                await run(route, on: coordinator, account: identityAccount, sweepAll: sweepAll)
                XCTAssertEqual(sdk.spends, [], "\(label): nothing is sent")
                XCTAssertEqual(sdk.availabilityAccounts, [], "\(label): no availability is read")
                XCTAssertEqual(sdk.defaultAddressAccounts, [], "\(label): no address is read")
                XCTAssertEqual(authorizeCalls, 0, "\(label): the PIN / biometric check is not asked")
                XCTAssertTrue(coordinator.lastFailureSentNothing, "\(label): the refusal proves nothing was sent")
                XCTAssertEqual(
                    coordinator.phase,
                    .failed(ShieldedTransferCoordinator.failureMessage(for: refusal, sentNothing: true)), label)
                guard case .unsupportedSourceAccount? =
                        coordinator.lastFailure as? ShieldedTransferCoordinator.CoordinatorError else {
                    XCTFail("\(label): got \(String(describing: coordinator.lastFailure))")
                    continue
                }

                // The confirm sheet resets the coordinator and the holder sends from Shielded.
                coordinator.reset()
                await run(route, on: coordinator, account: 0, sweepAll: sweepAll)
                XCTAssertEqual(sdk.spends, [expectedSpend(route, account: 0)], "\(label): account 0 sends")
                XCTAssertEqual(authorizeCalls, 1, label)
                XCTAssertEqual(coordinator.phase, .success, label)
            }
        }
    }

    func testTheSweepReadAnswersUnavailableAndNoCeilingForAnIdentityAccount() {
        let feeKinds: [PlatformWalletManager.ShieldedFeeKind] = [
            .transfer, .unshield, .withdrawal, .shieldFromIdentity, .identityTopUpFromPool, .tokenPurchaseFromPool,
        ]
        for feeKind in feeKinds {
            XCTAssertEqual(
                ShieldedTransferCoordinator.sweepAvailability(feeKind: feeKind, account: identityAccount),
                .unavailable, "\(feeKind)")
            XCTAssertNil(
                ShieldedTransferCoordinator.spendCeilingCredits(feeKind: feeKind, account: identityAccount),
                "\(feeKind)")
        }
    }

    func testTheLiveSDKSpendsByAmountFromShieldedOnly() {
        XCTAssertTrue(ShieldedTransferCoordinator.liveSpendsByAmount(from: 0))
        XCTAssertFalse(ShieldedTransferCoordinator.liveSpendsByAmount(from: IdentityShieldedAccountStore.accountBase))
        XCTAssertFalse(ShieldedTransferCoordinator.liveSpendsByAmount(from: identityAccount))
    }

    // MARK: - The row filters read the route's account only

    private func makeContext() throws -> ModelContext {
        let configuration = ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        return ModelContext(try ModelContainer(for: DashModelContainer.schema, configurations: [configuration]))
    }

    func testUnspentNoteFilterReadsTheRoutesAccountOnly() throws {
        let context = try makeContext()
        let walletId = Data(repeating: 7, count: 32)
        func note(account: UInt32, position: UInt64, value: UInt64, spent: Bool = false) {
            context.insert(PersistentShieldedNote(
                walletId: walletId, accountIndex: account, position: position,
                cmx: Data([UInt8(position)]), nullifier: Data([UInt8(position)]), blockHeight: 1,
                isSpent: spent, value: value, noteData: Data()))
        }
        note(account: 0, position: 1, value: 5)
        note(account: 0, position: 2, value: 6, spent: true)
        note(account: identityAccount, position: 3, value: 7)
        try context.save()

        XCTAssertEqual(
            ShieldedTransferCoordinator.unspentNoteValues(in: context, walletId: walletId, account: 0), [5])
        XCTAssertEqual(
            ShieldedTransferCoordinator.unspentNoteValues(in: context, walletId: walletId, account: identityAccount),
            [7])
    }

    // MARK: - A cancelled or failed check sends nothing and can confirm again

    func testCancelledOrFailedAuthOnANonZeroAccountSendsNothingAndCanConfirmAgain() async throws {
        let refusals: [(error: Error, message: String)] = [
            (DWIdentityAuthorizer.AuthError.cancelled, "Authentication cancelled"),
            (DWIdentityAuthorizer.AuthError.failed, "Authentication failed"),
        ]
        for route in Route.allCases {
            for refusal in refusals {
                let sdk = FakeShieldedSpendSDK()
                var refuse = true
                let coordinator = try makeCoordinator(sdk) {
                    if refuse { throw refusal.error }
                }

                await run(route, on: coordinator, account: identityAccount)
                XCTAssertEqual(sdk.spends, [], "\(route): nothing is sent")
                XCTAssertEqual(coordinator.phase, .failed(refusal.message), "\(route)")

                // The confirm sheet resets the coordinator and the holder confirms again.
                coordinator.reset()
                XCTAssertEqual(coordinator.phase, .idle, "\(route)")
                refuse = false
                await run(route, on: coordinator, account: identityAccount)
                XCTAssertEqual(
                    sdk.spends, [expectedSpend(route, account: identityAccount)], "\(route): the second confirm sends")
                XCTAssertEqual(coordinator.phase, .success, "\(route)")
            }
        }
    }

    // MARK: - A Send of Shielded funds to an identity is a top-up the holder made

    func testACompletedPoolTopUpOfAnIdentityIsAnnouncedAsTheHoldersTopUpAndAFailedOneIsNot() async throws {
        let identity = Data(repeating: 9, count: 32)
        for completes in [true, false] {
            let sdk = FakeShieldedSpendSDK()
            sdk.poolTopUpCompletes = completes
            let coordinator = try makeCoordinator(
                sdk, liveSpendScope: .init(managerInstance: ObjectIdentifier(sdk), network: "1"))
            var events: [String] = []
            let observer = NotificationCenter.default.addObserver(
                forName: HolderIdentityTopUpDidComplete.name, object: nil, queue: nil
            ) { note in
                HolderIdentityTopUpDidComplete(notification: note).map {
                    events.append("\($0.walletId.hexEncodedString())/\($0.network)/\($0.identityId.hexEncodedString())")
                }
            }
            await coordinator.performIdentityTopUpFromPool(amountCredits: 2_000_000, identityId: identity)
            NotificationCenter.default.removeObserver(observer)
            let expected = completes
                ? ["\(sdk.walletId.hexEncodedString())/1/\(identity.hexEncodedString())"] : []
            XCTAssertEqual(events, expected, "completes=\(completes)")
        }
    }
}

/// A spend gate for coordinator tests: lets every spend start (unless `refusal` is set) and counts its ends, the
/// sync owner hearing each outcome.
@MainActor
final class RecordingSpendGate: ShieldedSpendGate {
    var refusal: ShieldedSpendRefusal?
    /// A refusal at the spend's start only, after the check before the PIN passed.
    var beginRefusal: ShieldedSpendRefusal?
    var onEnd: (Bool) -> Void = { _ in }
    private(set) var ends: [Bool] = []

    func checkShieldedSpendNow(account: UInt32, walletId: Data) throws {
        if let refusal { throw refusal }
    }

    func beginShieldedSpend(account: UInt32, walletId: Data) throws -> ShieldedSpendTicket {
        if let refusal = refusal ?? beginRefusal { throw refusal }
        return ShieldedSpendTicket(id: UUID(), account: account)
    }

    func endShieldedSpend(_ ticket: ShieldedSpendTicket, sentNothing: Bool) {
        ends.append(sentNothing)
        onEnd(sentNothing)
    }
}
