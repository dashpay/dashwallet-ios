@testable import dashpay
import Foundation
import SwiftDashSDK
import Combine
import XCTest

/// The Internal Transfer form between Shielded and Identity Shielded is driven by the planner
/// (AC-08, AC-14). The SDK plan call is a fake; every figure the form shows is read off its plans.
@MainActor
final class IdentityShieldedFormTests: XCTestCase {
    private final class ManagerToken {}

    private let manager = ManagerToken()
    private let fee: UInt64 = 1_000_000
    /// 0.1 DASH in credits (1 duff = 1000 credits).
    private let balance: UInt64 = 10_000_000_000
    private lazy var scope = IdentityShieldedScope(
        walletId: Data(repeating: 7, count: 32), network: "testnet",
        identityId: Data(repeating: 1, count: 32), identityIndex: 0,
        managerInstance: ObjectIdentifier(manager))

    // MARK: Fakes

    @MainActor
    private final class ToggleSDK: IdentityShieldedSDKCalling {
        struct Failure: Error {}

        var amount: UInt64?

        init(amount: UInt64?) { self.amount = amount }
        func prepare(scope: IdentityShieldedScope) async throws {
            if amount == nil { throw Failure() }
        }
        func readBalance(scope: IdentityShieldedScope) async throws -> IdentityShieldedBalanceReading {
            guard let amount else { throw Failure() }
            return .scannedThisSession(amount)
        }
        func isTransientReadError(_ error: Error) -> Bool { false }
        func mayBeLastingFailure(_ error: Error) -> Bool { false }
    }

    @MainActor
    private final class Calls {
        var accounts: [UInt32] = []
        var amounts: [IdentityShieldedSpendAmount] = []
    }

    /// An account holding `balance` credits whose every plan costs `fee`; `ceiling` is the most one
    /// transfer can carry.
    private struct Ledger {
        var balance: UInt64
        var fee: UInt64
        var ceiling: UInt64?
        /// The source's notes when a test sets them; otherwise `notes` derives them from the balance.
        var noteValues: [UInt64]?
        /// The SDK's fee per action when a test sets it; otherwise every plan costs `fee`.
        var feePerAction: UInt64?

        func plan(_ amount: IdentityShieldedSpendAmount) throws -> IdentityShieldedSpendPlan {
            switch amount {
            case .exact(let value):
                // The notes together cannot pay: the SDK says so before it looks at one transfer's limit.
                if value + fee > balance { throw PlatformWalletError.walletOperation("raw platform text") }
                if let ceiling, value > ceiling {
                    throw PlatformWalletError.shieldedSpendTooManyNotes("raw platform text")
                }
                return make(value)
            case .sweepAll:
                if balance <= fee { throw PlatformWalletError.walletOperation("raw platform text") }
                return make(min(balance - fee, ceiling ?? UInt64.max))
            }
        }

        /// The source's notes: the largest one, which the sweep takes, and past one transfer's ceiling smaller
        /// ones that stay.
        var notes: [UInt64] {
            if let noteValues { return noteValues }
            guard let ceiling, ceiling + fee < balance else { return [balance] }
            let taken = ceiling + fee
            let rest = balance - taken
            let count = rest / taken + 1
            return [taken] + Array(repeating: rest / count, count: Int(count) - 1) + [rest - rest / count * (count - 1)]
        }

        private func make(_ amount: UInt64) -> IdentityShieldedSpendPlan {
            IdentityShieldedSpendPlan(
                amount: amount, fee: fee, totalInput: amount + fee, totalDebited: amount + fee,
                noteCount: 1, digest: Data(repeating: 1, count: 32))
        }
    }

    private func planner(_ calls: Calls, ledger: Ledger) -> IdentityShieldedTransferPlanner {
        IdentityShieldedTransferPlanner(
            plan: { account, amount in
                calls.accounts.append(account)
                calls.amounts.append(amount)
                return try ledger.plan(amount)
            },
            smallestFee: { ledger.fee },
            spendable: { _ in ledger.balance },
            noteValues: { _ in ledger.notes },
            feeForActions: { actions in ledger.feePerAction.map { $0 * UInt64(actions) } ?? ledger.fee })
    }

    /// Answers each call only when the test releases it.
    @MainActor
    private final class Gate {
        private var waiting: [CheckedContinuation<Void, Never>] = []
        var requested: [IdentityShieldedSpendAmount] = []

        func hold(_ amount: IdentityShieldedSpendAmount) async {
            requested.append(amount)
            await withCheckedContinuation { waiting.append($0) }
        }

        func release(_ index: Int) { waiting[index].resume() }
    }

    private func gatedPlanner(_ gate: Gate) -> IdentityShieldedTransferPlanner {
        IdentityShieldedTransferPlanner(plan: { _, amount in
            await gate.hold(amount)
            guard case .exact(let value) = amount else { throw PlatformWalletError.walletOperation("x") }
            return IdentityShieldedSpendPlan(
                amount: value, fee: 1, totalInput: value + 1, totalDebited: value + 1, noteCount: 1,
                digest: Data(repeating: 1, count: 32))
        })
    }

    // MARK: Models

    private func store(balance: UInt64?) async -> IdentityShieldedAccountStore {
        let store = IdentityShieldedAccountStore(sdk: ToggleSDK(amount: balance))
        store.setScope(scope)
        await store.syncPassFinished()
        return store
    }

    /// Shielded (source) → Identity Shielded (destination); the source balance is `balance`.
    private func shieldedToIdentity(
        planner: IdentityShieldedTransferPlanner, store: IdentityShieldedAccountStore? = nil
    ) -> InternalTransferViewModel {
        let store = store ?? IdentityShieldedAccountStore(sdk: ToggleSDK(amount: 0))
        store.setScope(scope)
        let model = InternalTransferViewModel.makeForPreview(
            shieldedCredits: balance, identityShieldedStore: store, identityShieldedPlanner: planner)
        model.selectStandaloneDestination(.identityShielded)
        return model
    }

    /// Identity Shielded (source) → Shielded; the source balance is the store's.
    private func identityToShielded(
        planner: IdentityShieldedTransferPlanner, store: IdentityShieldedAccountStore
    ) -> InternalTransferViewModel {
        let model = InternalTransferViewModel.makeForPreview(
            identityShieldedStore: store, identityShieldedPlanner: planner)
        model.selectStandaloneSource(.identityShielded)
        return model
    }

    private func waitUntil(_ condition: () -> Bool) async {
        for _ in 0..<400 where !condition() { try? await Task.sleep(nanoseconds: 5_000_000) }
    }

    private func credits(ofDash text: String) -> UInt64 {
        NSDecimalNumber(decimal: (Decimal(string: text) ?? 0) * 100_000_000).uint64Value * 1000
    }

    private func dash(_ credits: UInt64) -> String {
        (credits / 1000).formattedDashAmountWithoutCurrencySymbol
    }

    private let errorText = "There was an error, please try again later"
    private let unmovableText = "This balance is not larger than the transfer fee and cannot be moved"

    // MARK: Typing and Max ask the planner for the source account and balance

    func testTypingFromShieldedAsksForAccountZero() async {
        let calls = Calls()
        let model = shieldedToIdentity(planner: planner(calls, ledger: Ledger(balance: balance, fee: fee)))
        model.amountText = "0.01"
        await waitUntil { model.identityShieldedPlan != nil }
        XCTAssertEqual(calls.accounts, [0])
        XCTAssertEqual(calls.amounts, [.exact(credits(ofDash: "0.01"))])
    }

    func testTypingFromIdentityShieldedAsksForTheIdentitysAccount() async {
        let calls = Calls()
        let model = identityToShielded(
            planner: planner(calls, ledger: Ledger(balance: balance, fee: fee)), store: await store(balance: balance))
        model.amountText = "0.01"
        await waitUntil { model.identityShieldedPlan != nil }
        XCTAssertEqual(calls.accounts, [IdentityShieldedAccountStore.accountBase + 0])
        XCTAssertEqual(calls.amounts, [.exact(credits(ofDash: "0.01"))])
    }

    func testMaxThatLeavesSpendableCreditsBehindAsksForNoSecondPlan() async {
        // A sweep that spends less than the source's spendable credits: what stays is judged on its notes, not on
        // a second plan over the notes the sweep takes (precheck P3).
        let calls = Calls()
        let ledger = Ledger(balance: balance, fee: fee, ceiling: 4_000_000_000)
        let model = shieldedToIdentity(planner: planner(calls, ledger: ledger))
        model.fillMaxFromWallet()
        await waitUntil { model.identityShieldedPlan != nil }
        XCTAssertEqual(calls.amounts, [.sweepAll])

        let identityCalls = Calls()
        let identity = identityToShielded(
            planner: planner(identityCalls, ledger: Ledger(balance: balance, fee: fee, ceiling: 4_000_000_000)),
            store: await store(balance: balance))
        identity.fillMaxFromWallet()
        await waitUntil { identity.identityShieldedPlan != nil }
        XCTAssertEqual(identityCalls.amounts, [.sweepAll])
    }

    func testPickingShieldedOnTheIdentityShieldedSideReleasesThePair() async {
        let calls = Calls()
        let model = shieldedToIdentity(planner: planner(calls, ledger: Ledger(balance: balance, fee: fee)))
        XCTAssertEqual(model.identityShieldedSide, .destination)
        model.selectStandaloneDestination(.balance(.shielded))
        XCTAssertNil(model.identityShieldedSide, "the tap is taken: Shielded becomes the destination")
    }

    func testAMaxTheHolderClearedIsNotFilledAgainWhenTheBalanceChanges() async {
        let calls = Calls()
        let model = shieldedToIdentity(planner: planner(calls, ledger: Ledger(balance: balance, fee: fee)))
        model.fillMaxFromWallet()
        await waitUntil { model.identityShieldedPlan != nil }
        model.amountText = "0"
        let asked = calls.amounts.count

        model.applyShieldedBalanceState(.refreshed(balance + 1_000_000))
        for _ in 0..<20 { await Task.yield() }

        XCTAssertEqual(model.amountText, "0", "the holder's empty amount stays")
        XCTAssertFalse(calls.amounts.dropFirst(asked).contains(.sweepAll), "no sweep is asked again")
    }

    func testAPassEndThatReadsTheSameIdentityBalanceDoesNotPlanAgain() async {
        let calls = Calls()
        let store = await store(balance: balance)
        let model = identityToShielded(planner: planner(calls, ledger: Ledger(balance: balance, fee: fee)), store: store)
        model.amountText = "0.01"
        await waitUntil { model.identityShieldedPlan != nil }
        let asked = calls.amounts.count

        await store.syncPassFinished()
        for _ in 0..<20 { await Task.yield() }

        XCTAssertEqual(calls.amounts.count, asked, "the same balance read again changes no plan")
        XCTAssertNotNil(model.identityShieldedPlan)
    }

    func testAFailedPlanIsAskedAgainWhenAPassReadsTheSameBalance() async {
        final class Flaky { var fails = true }
        struct Transient: Error {}
        let flaky = Flaky()
        let ledger = Ledger(balance: balance, fee: fee)
        let planner = IdentityShieldedTransferPlanner(
            plan: { _, amount in
                if flaky.fails { throw Transient() }
                return try ledger.plan(amount)
            },
            smallestFee: { ledger.fee },
            spendable: { _ in ledger.balance },
            noteValues: { _ in ledger.notes },
            feeForActions: { _ in ledger.fee })
        let store = await store(balance: balance)
        let model = identityToShielded(planner: planner, store: store)
        model.amountText = "0.01"
        await waitUntil { model.identityShieldedErrorMessage != nil }
        XCTAssertNil(model.identityShieldedPlan)

        flaky.fails = false
        await store.syncPassFinished()

        await waitUntil { model.identityShieldedPlan != nil }
        XCTAssertNotNil(model.identityShieldedPlan, "a failed plan is not a plan of this balance: it is asked again")
    }

    func testAZeroAmountAsksNothing() async {
        let calls = Calls()
        let model = shieldedToIdentity(planner: planner(calls, ledger: Ledger(balance: balance, fee: fee)))
        model.amountText = "0.01"
        await waitUntil { model.identityShieldedPlan != nil }
        model.amountText = "0"
        await waitUntil { model.identityShieldedPlan == nil }
        // A planner call started for 0 would run in these turns.
        for _ in 0..<20 { await Task.yield() }
        XCTAssertNil(model.identityShieldedPlan)
        XCTAssertFalse(model.isIdentityShieldedPlanning)
        XCTAssertFalse(model.canContinue)
        XCTAssertNil(model.amountValidationMessage)
        XCTAssertEqual(calls.amounts, [.exact(credits(ofDash: "0.01"))], "typing 0 asks the planner nothing")
    }

    func testOtherRoutesNeverAskTheIdentityShieldedPlanner() async {
        let calls = Calls()
        let model = InternalTransferViewModel.makeForPreview(
            source: .core, target: .platform,
            identityShieldedPlanner: planner(calls, ledger: Ledger(balance: balance, fee: fee)))
        model.amountText = "0.01"
        await waitUntil { false }
        XCTAssertTrue(calls.amounts.isEmpty)
    }

    // MARK: Loading and Continue

    func testWhilePlanningTheFormIsLoadingAndContinueIsDisabledThenOnlyAFitEnablesIt() async {
        let gate = Gate()
        let model = shieldedToIdentity(planner: gatedPlanner(gate))
        model.amountText = "0.01"
        await waitUntil { !gate.requested.isEmpty }
        XCTAssertTrue(model.isIdentityShieldedPlanning)
        XCTAssertFalse(model.canContinue)
        XCTAssertNil(model.amountValidationMessage)

        gate.release(0)
        await waitUntil { !model.isIdentityShieldedPlanning }
        XCTAssertFalse(model.isIdentityShieldedPlanning)
        XCTAssertEqual(model.identityShieldedPlan?.amount, credits(ofDash: "0.01"))
        XCTAssertTrue(model.canContinue)
        XCTAssertNil(model.amountValidationMessage)
        XCTAssertNil(model.identityShieldedErrorMessage)
    }

    func testAFittingAmountInTheReverseDirectionEnablesContinue() async {
        let model = identityToShielded(
            planner: planner(Calls(), ledger: Ledger(balance: balance, fee: fee)), store: await store(balance: balance))
        model.amountText = "0.01"
        await waitUntil { model.identityShieldedPlan != nil }
        XCTAssertTrue(model.canContinue)
    }

    func testANewAmountWhilePlanningDisablesContinueAgain() async {
        let model = shieldedToIdentity(planner: planner(Calls(), ledger: Ledger(balance: balance, fee: fee)))
        model.amountText = "0.01"
        await waitUntil { model.canContinue }
        XCTAssertTrue(model.canContinue)
        model.amountText = "0.02"
        XCTAssertFalse(model.canContinue, "the old plan is not the plan for the new amount")
    }

    // MARK: AC-08 refusals, inline, before the review, and when Continue is enabled

    func testAnAmountThatDoesNotFitNamesTheMissingAmountFromThePlan() async {
        let model = shieldedToIdentity(planner: planner(Calls(), ledger: Ledger(balance: balance, fee: fee)))
        model.amountText = "0.1"
        await waitUntil { model.amountValidationMessage != nil }
        // balance - fee is the most that can leave; the missing amount is the fee.
        XCTAssertEqual(
            model.amountValidationMessage,
            "You need \(dash(fee)) DASH more to cover this amount and the transfer fee")
        XCTAssertFalse(model.canContinue)
        XCTAssertNil(model.identityShieldedPlan)
    }

    // Precheck P2: a missing amount that is not whole duffs is never named as less than it is.
    func testAMissingAmountThatIsNotWholeDuffsRoundsUp() async {
        let oddFee: UInt64 = 1_000_500
        let model = shieldedToIdentity(planner: planner(Calls(), ledger: Ledger(balance: balance, fee: oddFee)))
        model.amountText = "0.1"
        await waitUntil { model.amountValidationMessage != nil }
        XCTAssertEqual(
            model.amountValidationMessage,
            "You need \(UInt64(1001).formattedDashAmountWithoutCurrencySymbol) DASH more to cover this amount and the "
                + "transfer fee")
    }

    func testTheMissingAmountIsTheSameInTheReverseDirection() async {
        let model = identityToShielded(
            planner: planner(Calls(), ledger: Ledger(balance: balance, fee: fee)), store: await store(balance: balance))
        model.amountText = "0.1"
        await waitUntil { model.amountValidationMessage != nil }
        XCTAssertEqual(
            model.amountValidationMessage,
            "You need \(dash(fee)) DASH more to cover this amount and the transfer fee")
        XCTAssertFalse(model.canContinue)
    }

    func testAnAmountOneTransferCannotCarryNamesTheMostOneTransferCanCarry() async {
        let ceiling: UInt64 = 4_000_000_000
        let ledger = Ledger(balance: balance, fee: fee, ceiling: ceiling)
        let model = shieldedToIdentity(planner: planner(Calls(), ledger: ledger))
        model.amountText = "0.08"
        await waitUntil { model.amountValidationMessage != nil }
        XCTAssertEqual(
            model.amountValidationMessage,
            "Your balance is split across notes, and at most \(dash(ceiling)) DASH of it can be sent in one transfer")
        XCTAssertFalse(model.canContinue)
        XCTAssertNil(model.identityShieldedPlan)
    }

    func testABalanceNotLargerThanTheFeeIsRefusedAsUnmovableForAnAmountAndForMax() async {
        let small = Ledger(balance: fee / 2, fee: fee)
        let typed = identityToShielded(planner: planner(Calls(), ledger: small), store: await store(balance: fee / 2))
        typed.amountText = "0.00000001"
        await waitUntil { typed.amountValidationMessage != nil }
        XCTAssertEqual(typed.amountValidationMessage, unmovableText)
        XCTAssertFalse(typed.canContinue)
        XCTAssertFalse(typed.isIdentityShieldedMaxEnabled)

        // Shielded shows the same balance its notes hold: a shown balance above the fee is not unmovable.
        let identityStore = IdentityShieldedAccountStore(sdk: ToggleSDK(amount: 0))
        identityStore.setScope(scope)
        let max = InternalTransferViewModel.makeForPreview(
            shieldedCredits: fee / 2, identityShieldedStore: identityStore,
            identityShieldedPlanner: planner(Calls(), ledger: small))
        max.selectStandaloneDestination(.identityShielded)
        max.fillMaxFromWallet()
        await waitUntil { max.amountValidationMessage != nil }
        XCTAssertEqual(max.amountValidationMessage, unmovableText)
        XCTAssertFalse(max.canContinue)
        XCTAssertFalse(max.isIdentityShieldedMaxEnabled)
        XCTAssertEqual(max.amountText, "0", "nothing can be filled")
    }

    func testAZeroSourceBalanceNamesTheMissingAmountAndOffersNoMax() async {
        let empty = Ledger(balance: 0, fee: fee)
        let identityStore = IdentityShieldedAccountStore(sdk: ToggleSDK(amount: 0))
        identityStore.setScope(scope)
        let shielded = InternalTransferViewModel.makeForPreview(
            shieldedCredits: 0, identityShieldedStore: identityStore,
            identityShieldedPlanner: planner(Calls(), ledger: empty))
        shielded.selectStandaloneDestination(.identityShielded)
        XCTAssertFalse(shielded.isIdentityShieldedMaxEnabled, "a known zero balance has nothing for Max to fill")
        shielded.amountText = "0.01"
        await waitUntil { shielded.amountValidationMessage != nil }
        XCTAssertEqual(
            shielded.amountValidationMessage, "You need 0.01 DASH more to cover this amount",
            "an empty source has no plan and so no fee to name")
        XCTAssertFalse(shielded.canContinue)

        // A known empty Identity Shielded is a source only in Advanced mode (AC-14).
        let identity = InternalTransferViewModel.makeForPreview(
            advancedMode: true, identityShieldedStore: await store(balance: 0),
            identityShieldedPlanner: planner(Calls(), ledger: empty))
        identity.selectStandaloneSource(.identityShielded)
        XCTAssertFalse(identity.isIdentityShieldedMaxEnabled)
        identity.amountText = "0.01"
        await waitUntil { identity.amountValidationMessage != nil }
        XCTAssertEqual(
            identity.amountValidationMessage, "You need 0.01 DASH more to cover this amount",
            "an empty source has no plan and so no fee to name")
    }

    // MARK: A held Shielded balance

    // A Shielded balance held while its change is not scanned has no spendable notes behind it.
    func testAHeldShieldedBalanceIsNotPlannedAndSaysBalancesAreUpdating() async {
        let calls = Calls()
        let store = IdentityShieldedAccountStore(sdk: ToggleSDK(amount: 0))
        store.setScope(scope)
        let model = InternalTransferViewModel.makeForPreview(
            shieldedCredits: balance, identityShieldedStore: store,
            identityShieldedPlanner: planner(calls, ledger: Ledger(balance: 0, fee: fee)), shieldedReconciling: true)
        model.selectStandaloneDestination(.identityShielded)
        model.amountText = "0.01"
        model.fillMaxFromWallet()
        await waitUntil { false }
        XCTAssertTrue(calls.amounts.isEmpty, "no plan from a held balance")
        XCTAssertNil(model.amountValidationMessage, "nothing is said about the balance")
        XCTAssertEqual(model.pendingBannerText, updatingText)
        XCTAssertFalse(model.canContinue)
        XCTAssertFalse(model.isIdentityShieldedMaxEnabled)
    }

    func testAShieldedBalanceNoLongerHeldIsPlannedForTheAmountOnScreen() async {
        let calls = Calls()
        let store = IdentityShieldedAccountStore(sdk: ToggleSDK(amount: 0))
        store.setScope(scope)
        let model = InternalTransferViewModel.makeForPreview(
            shieldedCredits: balance, identityShieldedStore: store,
            identityShieldedPlanner: planner(calls, ledger: Ledger(balance: balance, fee: fee)),
            shieldedReconciling: true)
        model.selectStandaloneDestination(.identityShielded)
        model.amountText = "0.01"
        model.applyShieldedHolds(.none)
        await waitUntil { model.canContinue }
        XCTAssertEqual(calls.amounts, [.exact(credits(ofDash: "0.01"))])
        XCTAssertNil(model.pendingBannerText)

        model.applyShieldedHolds(ShieldedHoldState(held: [:], shieldedReconciling: true))
        XCTAssertFalse(model.canContinue, "a balance held again has no plan")
        XCTAssertEqual(model.pendingBannerText, updatingText)
    }

    // MARK: The pair held on either side (T76, AC-06, AC-10, AC-17)

    private let updatingText = "Your Shielded balance is updating. This can take a few minutes."
    private let identityUpdatingText = "Your Identity Shielded balance is updating. This can take a few minutes."
    private let confirmingText = "A transfer is still confirming. Don't resend it."
    private var identityAccount: UInt32 { IdentityShieldedAccountStore.accountBase + scope.identityIndex }

    private func hold(_ account: UInt32, _ reason: ShieldedHoldReason = .awaitingScan) -> ShieldedHoldState {
        ShieldedHoldState(
            held: [account: ShieldedBalanceHold(reason: reason, since: Date(timeIntervalSince1970: 1))],
            shieldedReconciling: false)
    }

    private func assertHeld(
        _ model: InternalTransferViewModel, _ calls: Calls, banner: String, line: UInt = #line
    ) async {
        model.fillMaxFromWallet()
        await waitUntil { false }
        XCTAssertTrue(calls.amounts.isEmpty, "nothing is planned while held", line: line)
        XCTAssertEqual(model.pendingBannerText, banner, line: line)
        XCTAssertFalse(model.canContinue, line: line)
        XCTAssertFalse(model.isIdentityShieldedMaxEnabled, line: line)
        XCTAssertEqual(model.amountText, "0.01", "the amount stays on screen", line: line)
    }

    func testAHeldShieldedSourceShowsSyncingAndPlansNothing() async {
        let calls = Calls()
        let store = IdentityShieldedAccountStore(sdk: ToggleSDK(amount: 0))
        store.setScope(scope)
        let model = InternalTransferViewModel.makeForPreview(
            shieldedCredits: balance, identityShieldedStore: store,
            identityShieldedPlanner: planner(calls, ledger: Ledger(balance: balance, fee: fee)))
        model.applyShieldedHolds(hold(0))
        model.selectStandaloneDestination(.identityShielded)
        model.amountText = "0.01"

        XCTAssertTrue(model.isShieldedHeld)
        XCTAssertNil(TransferEndpointDisplay.network(.shielded, in: model).dashBalance, "no amount while held")
        await assertHeld(model, calls, banner: updatingText)
    }

    func testAHeldIdentityShieldedDestinationPlansNothing() async {
        let calls = Calls()
        let store = IdentityShieldedAccountStore(sdk: ToggleSDK(amount: 5))
        store.setScope(scope)
        await store.syncPassFinished()
        let model = InternalTransferViewModel.makeForPreview(
            shieldedCredits: balance, identityShieldedStore: store,
            identityShieldedPlanner: planner(calls, ledger: Ledger(balance: balance, fee: fee)))
        model.selectStandaloneDestination(.identityShielded)
        model.amountText = "0.01"
        await waitUntil { model.canContinue }
        calls.amounts = []

        model.applyShieldedHolds(hold(identityAccount))
        store.setHeld(true)

        XCTAssertEqual(model.identityShieldedHelpText, "Syncing")
        await assertHeld(model, calls, banner: identityUpdatingText)
    }

    func testAHeldIdentityShieldedSourceKeepsTheAmountAndPlansNothing() async {
        let calls = Calls()
        let store = IdentityShieldedAccountStore(sdk: ToggleSDK(amount: balance))
        store.setScope(scope)
        await store.syncPassFinished()
        let model = InternalTransferViewModel.makeForPreview(
            shieldedCredits: balance, identityShieldedStore: store,
            identityShieldedPlanner: planner(calls, ledger: Ledger(balance: balance, fee: fee)))
        model.selectStandaloneSource(.identityShielded)
        model.amountText = "0.01"
        await waitUntil { model.canContinue }
        calls.amounts = []

        model.applyShieldedHolds(hold(identityAccount))
        store.setHeld(true)

        await assertHeld(model, calls, banner: identityUpdatingText)
    }

    func testAPendingTransferHoldsThePairAndSaysItIsStillConfirming() async {
        let calls = Calls()
        let store = IdentityShieldedAccountStore(sdk: ToggleSDK(amount: 0))
        store.setScope(scope)
        let model = InternalTransferViewModel.makeForPreview(
            shieldedCredits: balance, identityShieldedStore: store,
            identityShieldedPlanner: planner(calls, ledger: Ledger(balance: balance, fee: fee)))
        model.applyShieldedHolds(hold(0, .pending))
        model.selectStandaloneDestination(.identityShielded)
        model.amountText = "0.01"

        await assertHeld(model, calls, banner: confirmingText)
    }

    func testTheHoldEndPlansTheAmountOnScreenAgain() async {
        let calls = Calls()
        let store = IdentityShieldedAccountStore(sdk: ToggleSDK(amount: 0))
        store.setScope(scope)
        let model = InternalTransferViewModel.makeForPreview(
            shieldedCredits: balance, identityShieldedStore: store,
            identityShieldedPlanner: planner(calls, ledger: Ledger(balance: balance, fee: fee)))
        model.applyShieldedHolds(hold(identityAccount))
        model.selectStandaloneDestination(.identityShielded)
        model.amountText = "0.01"
        XCTAssertTrue(calls.amounts.isEmpty)

        model.applyShieldedHolds(.none)

        await waitUntil { model.canContinue }
        XCTAssertEqual(calls.amounts, [.exact(credits(ofDash: "0.01"))])
        XCTAssertNil(model.pendingBannerText)
    }

    func testAHoldOfAnotherIdentitysAccountDoesNotHoldThePair() async {
        let calls = Calls()
        let store = IdentityShieldedAccountStore(sdk: ToggleSDK(amount: 0))
        store.setScope(scope)
        let model = InternalTransferViewModel.makeForPreview(
            shieldedCredits: balance, identityShieldedStore: store,
            identityShieldedPlanner: planner(calls, ledger: Ledger(balance: balance, fee: fee)))
        model.applyShieldedHolds(hold(identityAccount + 1, .pending))
        model.selectStandaloneDestination(.identityShielded)
        model.amountText = "0.01"

        await waitUntil { model.canContinue }
        XCTAssertNil(model.pendingBannerText)
    }

    // MARK: Planned again on every change of the source's free notes (T79, AC-08, AC-10)

    @MainActor
    private final class LedgerBox {
        var ledger: Ledger

        init(_ ledger: Ledger) { self.ledger = ledger }
    }

    private func planner(_ calls: Calls, box: LedgerBox) -> IdentityShieldedTransferPlanner {
        IdentityShieldedTransferPlanner(
            plan: { account, amount in
                calls.accounts.append(account)
                calls.amounts.append(amount)
                return try box.ledger.plan(amount)
            },
            smallestFee: { box.ledger.fee },
            spendable: { _ in box.ledger.balance })
    }

    func testANewShieldedBalancePlansTheAmountOnScreenAgain() async {
        let box = LedgerBox(Ledger(balance: fee + 100_000, fee: fee))
        let model = shieldedToIdentity(planner: planner(Calls(), box: box))
        model.amountText = "0.01"
        await waitUntil { model.amountValidationMessage != nil }
        XCTAssertFalse(model.canContinue)

        // The form was opened on a balance of `balance`; the sync now reads more.
        box.ledger.balance = balance * 2
        model.applyShieldedBalanceState(.refreshed(balance * 2))

        await waitUntil { model.canContinue }
        XCTAssertTrue(model.canContinue, "the refusal is planned again against the new free notes")
        XCTAssertNil(model.amountValidationMessage)
    }

    func testANewIdentityShieldedBalancePlansTheAmountOnScreenAgain() async {
        let sdk = ToggleSDK(amount: fee + 100_000)
        let store = IdentityShieldedAccountStore(sdk: sdk)
        store.setScope(scope)
        await store.syncPassFinished()
        let box = LedgerBox(Ledger(balance: fee + 100_000, fee: fee))
        let model = identityToShielded(planner: planner(Calls(), box: box), store: store)
        model.amountText = "0.01"
        await waitUntil { model.amountValidationMessage != nil }
        XCTAssertFalse(model.canContinue)

        box.ledger.balance = balance
        sdk.amount = balance
        await store.syncPassFinished()

        await waitUntil { model.canContinue }
        XCTAssertTrue(model.canContinue)
    }

    func testMaxAsksForASweepAgainWhenTheFreeNotesChange() async {
        let calls = Calls()
        let box = LedgerBox(Ledger(balance: balance, fee: fee))
        let model = shieldedToIdentity(planner: planner(calls, box: box))
        model.fillMaxFromWallet()
        await waitUntil { model.canContinue }
        let firstMax = model.amountText

        box.ledger.balance = balance / 2
        model.applyShieldedBalanceState(.refreshed(balance / 2))

        await waitUntil { model.amountText != firstMax }
        XCTAssertEqual(calls.amounts.filter { $0 == .sweepAll }.count, 2, "Max asked again, not kept")
        XCTAssertNotEqual(model.amountText, firstMax)
    }

    // MARK: An unmovable remainder is named when the source is selected (T81, AC-08, AC-14)

    private let remainderText = "This balance is not larger than the transfer fee and cannot be moved"

    func testSelectingARemainderSourceNamesItAndDisablesMaxWithTheAmountEmpty() async {
        let box = LedgerBox(Ledger(balance: fee / 2, fee: fee))
        let model = shieldedToIdentity(planner: planner(Calls(), box: box))

        await waitUntil { model.amountValidationMessage != nil }

        XCTAssertEqual(model.amountValidationMessage, remainderText)
        XCTAssertFalse(model.isIdentityShieldedMaxEnabled)
        XCTAssertEqual(model.amountText, "0")
    }

    func testABalanceThatMakesTheRemainderMovableClearsTheNote() async {
        let box = LedgerBox(Ledger(balance: fee / 2, fee: fee))
        let model = shieldedToIdentity(planner: planner(Calls(), box: box))
        await waitUntil { model.amountValidationMessage != nil }
        XCTAssertEqual(model.amountValidationMessage, remainderText)

        box.ledger.balance = balance * 2
        model.applyShieldedBalanceState(.refreshed(balance * 2))

        await waitUntil { model.amountValidationMessage == nil }
        XCTAssertNil(model.amountValidationMessage)
        XCTAssertTrue(model.isIdentityShieldedMaxEnabled)
    }

    // Precheck P3, second round: a balance above the smallest fee whose notes are each worth less than the fee they
    // cost is named as split, not as not larger than the fee.
    private let splitText = "This balance is split into amounts smaller than their transfer fee, so it cannot be moved."

    private var splitLedger: Ledger {
        var ledger = Ledger(balance: 2_000, fee: 1_000)
        ledger.noteValues = Array(repeating: 400, count: 5)
        ledger.feePerAction = 500
        return ledger
    }

    func testSelectingABalanceSplitIntoNotesSmallerThanTheirFeeNamesTheSplit() async {
        let model = shieldedToIdentity(planner: planner(Calls(), ledger: splitLedger))
        await waitUntil { model.amountValidationMessage != nil }
        XCTAssertEqual(model.amountValidationMessage, splitText)
        XCTAssertFalse(model.isIdentityShieldedMaxEnabled)
    }

    func testTheSplitIsNamedForIdentityShieldedAsTheSourceToo() async {
        let model = identityToShielded(
            planner: planner(Calls(), ledger: splitLedger), store: await store(balance: 2_000))
        await waitUntil { model.amountValidationMessage != nil }
        XCTAssertEqual(model.amountValidationMessage, splitText)
    }

    func testZeroFreeCreditsAreNotARemainder() async {
        let box = LedgerBox(Ledger(balance: 0, fee: fee))
        let model = shieldedToIdentity(planner: planner(Calls(), box: box))
        await waitUntil { model.amountValidationMessage != nil }
        XCTAssertNil(model.amountValidationMessage)
    }

    func testAHeldSourceShowsTheHeldStateNotARemainder() async {
        let box = LedgerBox(Ledger(balance: fee / 2, fee: fee))
        let store = IdentityShieldedAccountStore(sdk: ToggleSDK(amount: 0))
        store.setScope(scope)
        let model = InternalTransferViewModel.makeForPreview(
            shieldedCredits: balance, identityShieldedStore: store,
            identityShieldedPlanner: planner(Calls(), box: box),
            shieldedHolds: ShieldedHoldState(held: [:], shieldedReconciling: true))
        model.selectStandaloneDestination(.identityShielded)
        await waitUntil { model.amountValidationMessage != nil }
        XCTAssertNil(model.amountValidationMessage)
        XCTAssertEqual(model.pendingBannerText, updatingText)
    }

    // MARK: More refusals, and Continue agrees with the review

    func testARefusedPlanOverABalanceAboveTheFeeIsAPlainErrorNotUnmovable() async {
        // The SDK refuses every plan though the balance is far above any fee: a failure, Max stays offered.
        let planner = IdentityShieldedTransferPlanner(
            plan: { _, _ in throw PlatformWalletError.walletOperation("raw platform text") },
            smallestFee: { self.fee })
        let model = shieldedToIdentity(planner: planner)
        model.amountText = "0.01"
        await waitUntil { model.identityShieldedErrorMessage != nil }
        XCTAssertEqual(model.identityShieldedErrorMessage, errorText)
        XCTAssertNil(model.amountValidationMessage)
        XCTAssertTrue(model.isIdentityShieldedMaxEnabled)
        XCTAssertFalse(model.canContinue)
    }

    // One transfer cannot carry every note, so no shortfall can be named.
    func testAnAmountAboveABalanceOverMoreNotesThanOneTransferCarriesNamesTheOneTransferLimit() async {
        let ceiling: UInt64 = 4_000_000_000
        let ledger = Ledger(balance: balance, fee: fee, ceiling: ceiling)
        let model = shieldedToIdentity(planner: planner(Calls(), ledger: ledger))
        model.amountText = "0.5"
        await waitUntil { model.amountValidationMessage != nil }
        XCTAssertEqual(
            model.amountValidationMessage,
            "Your balance is split across notes, and at most \(dash(ceiling)) DASH of it can be sent in one transfer")
    }

    // Continue is enabled exactly when the review can be built.
    func testAnAmountTypedWhileShieldedIsUnreadIsPlannedWhenTheSameBalanceComesBack() async {
        let calls = Calls()
        let model = shieldedToIdentity(planner: planner(calls, ledger: Ledger(balance: balance, fee: fee)))
        model.applyShieldedBalanceState(.unavailable)
        model.amountText = "0.01"
        XCTAssertFalse(model.canContinue)

        model.applyShieldedBalanceState(.refreshed(balance))

        await waitUntil { model.canContinue }
        XCTAssertEqual(calls.amounts.last, .exact(credits(ofDash: "0.01")))
    }

    func testChoosingThePairEndsARouteHandOffSoItsAmountIsNotGivenBackHere() async {
        let settlement = PassthroughSubject<InternalTransferRunner.Settlement?, Never>()
        let model = InternalTransferViewModel.makeForPreview(
            shieldedCredits: balance, identityShieldedStore: await store(balance: balance),
            identityShieldedPlanner: planner(Calls(), ledger: Ledger(balance: balance, fee: fee)))
        model.amountText = "0.3"
        model.transferWasHandedOff(settlement: settlement.eraseToAnyPublisher())
        model.keepFormAfterHandOff()
        XCTAssertEqual(model.amountText, "0")

        model.selectStandaloneDestination(.identityShielded)
        settlement.send(.sentNothing)

        XCTAssertEqual(model.amountText, "0", "the route's amount was typed for another entry")
    }

    func testAShieldedBalanceGoingUnavailableAfterAFitDisablesContinueAndBuildsNoReview() async {
        let model = shieldedToIdentity(planner: planner(Calls(), ledger: Ledger(balance: balance, fee: fee)))
        model.amountText = "0.01"
        await waitUntil { model.canContinue }
        XCTAssertNotNil(model.makeIdentityShieldedReview())

        model.applyShieldedBalanceState(.unavailable)
        XCTAssertFalse(model.canContinue)
        XCTAssertNil(model.makeIdentityShieldedReview())

        model.applyShieldedBalanceState(.refreshed(balance))
        XCTAssertTrue(model.canContinue)
        XCTAssertNotNil(model.makeIdentityShieldedReview())
    }

    func testContinueAndTheReviewAgreeInEveryFormState() async {
        let model = shieldedToIdentity(planner: planner(Calls(), ledger: Ledger(balance: balance, fee: fee)))
        func agree(_ name: String) {
            XCTAssertEqual(model.canContinue, model.makeIdentityShieldedReview() != nil, name)
        }
        agree("empty")
        model.amountText = "0.01"
        await waitUntil { model.canContinue }
        agree("fits")
        model.applyShieldedHolds(ShieldedHoldState(held: [:], shieldedReconciling: true))
        agree("held")
        model.applyShieldedHolds(.none)
        await waitUntil { model.canContinue }
        model.applyShieldedBalanceState(.unavailable)
        agree("unavailable")
        model.amountText = "0"
        agree("zero")
    }

    func testARefusalGoesAwayWhenTheAmountIsChangedToOneThatFits() async {
        let model = shieldedToIdentity(planner: planner(Calls(), ledger: Ledger(balance: balance, fee: fee)))
        model.amountText = "0.1"
        await waitUntil { model.amountValidationMessage != nil }
        model.amountText = "0.01"
        await waitUntil { model.canContinue }
        XCTAssertNil(model.amountValidationMessage)
        XCTAssertTrue(model.canContinue)
    }

    // MARK: Max

    func testMaxAsksForASweepAndFillsTheAmountFromThePlan() async {
        let calls = Calls()
        let model = shieldedToIdentity(planner: planner(calls, ledger: Ledger(balance: balance, fee: fee)))
        XCTAssertTrue(model.isIdentityShieldedMaxEnabled)
        model.fillMaxFromWallet()
        await waitUntil { model.identityShieldedPlan != nil }
        let planned = balance - fee
        XCTAssertEqual(calls.amounts, [.sweepAll], "filling the amount does not ask again")
        XCTAssertEqual(model.identityShieldedPlan?.amount, planned)
        XCTAssertEqual(model.amountText, dash(planned))
        XCTAssertEqual(model.dashDuffsUnsigned, planned / 1000)
        XCTAssertTrue(model.canContinue)
        XCTAssertNil(model.amountValidationMessage)
    }

    // Precheck P2, second round: Max fills the amount rounded down, as the one-transfer limit names it.
    func testMaxFillsAnAmountThatIsNotWholeDuffsRoundedDown() async {
        let model = shieldedToIdentity(planner: planner(Calls(), ledger: Ledger(balance: 12_050, fee: 1_950)))
        model.fillMaxFromWallet()
        await waitUntil { model.identityShieldedPlan != nil }
        XCTAssertEqual(model.identityShieldedPlan?.amount, 10_100)
        XCTAssertEqual(model.amountText, UInt64(10).formattedDashAmountWithoutCurrencySymbol)
    }

    func testMaxFromIdentityShieldedUsesItsAccount() async {
        let calls = Calls()
        let model = identityToShielded(
            planner: planner(calls, ledger: Ledger(balance: balance, fee: fee)), store: await store(balance: balance))
        model.fillMaxFromWallet()
        await waitUntil { model.identityShieldedPlan != nil }
        XCTAssertEqual(calls.accounts, [IdentityShieldedAccountStore.accountBase + 0])
        XCTAssertEqual(model.amountText, dash(balance - fee))
    }

    func testMaxIsLoadingWhilePlanning() async {
        let gate = Gate()
        let model = shieldedToIdentity(planner: gatedPlanner(gate))
        model.fillMaxFromWallet()
        await waitUntil { !gate.requested.isEmpty }
        XCTAssertEqual(gate.requested, [.sweepAll])
        XCTAssertTrue(model.isIdentityShieldedPlanning)
        XCTAssertFalse(model.canContinue)
    }

    // MARK: Error

    func testAnSdkFailureShowsAPlainErrorKeepsTheInputAndOffersNoContinue() async {
        struct Boom: Error, CustomStringConvertible { var description: String { "raw platform text" } }
        let planner = IdentityShieldedTransferPlanner(plan: { _, _ in throw Boom() })
        let model = shieldedToIdentity(planner: planner)
        model.amountText = "0.01"
        await waitUntil { model.identityShieldedErrorMessage != nil }
        XCTAssertEqual(model.identityShieldedErrorMessage, errorText)
        XCTAssertFalse(model.identityShieldedErrorMessage?.contains("raw") ?? true)
        XCTAssertEqual(model.amountText, "0.01", "the form keeps its input")
        XCTAssertFalse(model.canContinue)
        XCTAssertNil(model.identityShieldedPlan)
        XCTAssertFalse(model.isIdentityShieldedPlanning)
        XCTAssertNil(model.amountValidationMessage, "an error is a Toast, not an inline refusal")
    }

    func testTheErrorGoesAwayWhenTheNextAmountFits() async {
        let ledger = Ledger(balance: balance, fee: fee)

        var failing = true
        let planner = IdentityShieldedTransferPlanner(plan: { _, amount in
            if failing { throw NSError(domain: "x", code: 1) }
            return try ledger.plan(amount)
        })
        let model = shieldedToIdentity(planner: planner)
        model.amountText = "0.01"
        await waitUntil { model.identityShieldedErrorMessage != nil }
        failing = false
        model.amountText = "0.02"
        await waitUntil { model.canContinue }
        XCTAssertNil(model.identityShieldedErrorMessage)
        XCTAssertTrue(model.canContinue)
    }

    // MARK: AC-14 balance not read

    func testASourceStillSyncingCanMoveNoAmount() async {
        let calls = Calls()
        let syncing = IdentityShieldedAccountStore(sdk: ToggleSDK(amount: balance))
        syncing.setScope(scope)
        XCTAssertEqual(syncing.state, .syncing)
        let ledger = Ledger(balance: balance, fee: fee)
        let model = identityToShielded(planner: planner(calls, ledger: ledger), store: syncing)
        model.amountText = "0.01"
        model.fillMaxFromWallet()
        await waitUntil { false }
        XCTAssertTrue(calls.amounts.isEmpty, "no planner call without a read balance")
        XCTAssertFalse(model.canContinue)
        XCTAssertFalse(model.isIdentityShieldedMaxEnabled)
        XCTAssertNil(model.identityShieldedPlan)
    }

    func testASourceWithAnUnknownBalanceCanMoveNoAmount() async {
        let calls = Calls()
        let unknown = await store(balance: nil)
        XCTAssertEqual(unknown.state, .unknown)
        let ledger = Ledger(balance: balance, fee: fee)
        let model = identityToShielded(planner: planner(calls, ledger: ledger), store: unknown)
        model.amountText = "0.01"
        model.fillMaxFromWallet()
        await waitUntil { false }
        XCTAssertTrue(calls.amounts.isEmpty)
        XCTAssertFalse(model.canContinue)
        XCTAssertFalse(model.isIdentityShieldedMaxEnabled)
    }

    func testTheBalanceGoingUnknownWhileTheFormIsOpenClearsTheAmountAndDisablesTheControls() async {
        let sdk = ToggleSDK(amount: balance)
        let live = IdentityShieldedAccountStore(sdk: sdk)
        live.setScope(scope)
        await live.syncPassFinished()
        let ledger = Ledger(balance: balance, fee: fee)
        let model = identityToShielded(planner: planner(Calls(), ledger: ledger), store: live)
        model.amountText = "0.01"
        await waitUntil { model.canContinue }
        XCTAssertTrue(model.canContinue)

        sdk.amount = nil
        await live.syncPassFinished()
        XCTAssertEqual(live.state, .unknown)
        XCTAssertEqual(model.amountText, "0")
        XCTAssertNil(model.identityShieldedPlan)
        XCTAssertFalse(model.canContinue)
        XCTAssertFalse(model.isIdentityShieldedMaxEnabled)
    }

    // MARK: Stale answers

    func testAnOlderAnswerNeverOverwritesANewerAmount() async {
        let gate = Gate()
        let model = shieldedToIdentity(planner: gatedPlanner(gate))
        model.amountText = "0.01"
        await waitUntil { gate.requested.count == 1 }
        model.amountText = "0.02"
        await waitUntil { gate.requested.count == 2 }

        gate.release(1)
        await waitUntil { model.identityShieldedPlan != nil }
        XCTAssertEqual(model.identityShieldedPlan?.amount, credits(ofDash: "0.02"))

        gate.release(0)
        await waitUntil { false }
        XCTAssertEqual(model.identityShieldedPlan?.amount, credits(ofDash: "0.02"), "the older answer is dropped")
        XCTAssertTrue(model.canContinue)
    }

    func testAnOlderAnswerArrivingFirstDoesNotShowForTheNewerAmount() async {
        let gate = Gate()
        let model = shieldedToIdentity(planner: gatedPlanner(gate))
        model.amountText = "0.01"
        await waitUntil { gate.requested.count == 1 }
        model.amountText = "0.02"
        await waitUntil { gate.requested.count == 2 }

        gate.release(0)
        await waitUntil { false }
        XCTAssertNil(model.identityShieldedPlan, "still waiting for the newer amount")
        XCTAssertTrue(model.isIdentityShieldedPlanning)
        XCTAssertFalse(model.canContinue)
        gate.release(1)
    }
    // MARK: How the form sends a review and how a closed review returns to it

    @MainActor
    private final class OneOutcomeSender: IdentityShieldedPlanSending {
        let outcome: IdentityShieldedSendOutcome

        init(_ outcome: IdentityShieldedSendOutcome) { self.outcome = outcome }
        func sendReviewedPlan(_ review: IdentityShieldedReview) async -> IdentityShieldedSendOutcome { outcome }
    }

    private struct EndedReview {
        let model: InternalTransferViewModel
        let review: IdentityShieldedReviewViewModel
        let closes: Bool
    }

    private func reviewThatEnded(_ outcome: IdentityShieldedSendOutcome, calls: Calls) async throws -> EndedReview {
        let model = shieldedToIdentity(planner: planner(calls, ledger: Ledger(balance: balance, fee: fee)))
        model.amountText = "0.01"
        await waitUntil { model.canContinue }
        let review = try XCTUnwrap(model.makeIdentityShieldedReview(sender: OneOutcomeSender(outcome)))
        let closes = await review.confirm()
        return EndedReview(model: model, review: review, closes: closes)
    }

    func testAReviewClosedOnAStaleScopeSendsTheFormBackToPlanTheSameAmount() async throws {
        let calls = Calls()
        let ended = try await reviewThatEnded(.staleScope, calls: calls)
        let (model, review, closes) = (ended.model, ended.review, ended.closes)
        let asked = calls.amounts.count
        XCTAssertEqual(model.identityShieldedReviewEnded(review, closes: closes), .backToForm)
        XCTAssertFalse(model.canContinue, "the plan made before the close is not offered again")
        await waitUntil { calls.amounts.count > asked && model.canContinue }
        XCTAssertEqual(calls.amounts.count, asked + 1, "the form planned its current input again")
        XCTAssertEqual(calls.amounts.last, .exact(credits(ofDash: "0.01")))
    }

    func testAReviewWithAnOutcomeLeavesWithItsNoticeAndPlansNothing() async throws {
        for (outcome, notice) in [
            (IdentityShieldedSendOutcome.confirmed, IdentityShieldedReviewViewModel.Notice.done),
            (.rejected, .failed), (.unknown, .stillConfirming), (.busy, .busy)
        ] {
            let calls = Calls()
            let ended = try await reviewThatEnded(outcome, calls: calls)
            let asked = calls.amounts.count
            XCTAssertEqual(ended.model.identityShieldedReviewEnded(ended.review, closes: ended.closes), .leaves(notice))
            XCTAssertEqual(calls.amounts.count, asked)
            switch notice {
            case .done, .stillConfirming:
                XCTAssertEqual(ended.model.amountText, "0", "a kept form never offers an amount that may have moved")
                XCTAssertFalse(ended.model.canContinue)
            case .failed, .busy:
                XCTAssertEqual(ended.model.amountText, "0.01", "nothing was sent: the amount stays for a retry")
            }
        }
    }

    func testAReviewThatStaysOpenChangesNothing() async throws {
        let ended = try await reviewThatEnded(.authCancelled, calls: Calls())
        XCTAssertFalse(ended.closes)
        XCTAssertEqual(ended.model.identityShieldedReviewEnded(ended.review, closes: ended.closes), .stays)
        XCTAssertTrue(ended.model.canContinue)
    }
    func testAChangedPlanWhileTheSourceIsNoLongerReadClosesTheReviewWithoutAFreshPlan() async throws {
        let sdk = ToggleSDK(amount: balance)
        let store = IdentityShieldedAccountStore(sdk: sdk)
        store.setScope(scope)
        await store.syncPassFinished()
        let model = identityToShielded(
            planner: planner(Calls(), ledger: Ledger(balance: balance, fee: fee)), store: store)
        model.amountText = "0.01"
        await waitUntil { model.canContinue }
        let review = try XCTUnwrap(model.makeIdentityShieldedReview(sender: OneOutcomeSender(.planChanged)))
        // The source's balance is no longer read when the coordinator answers that the plan changed.
        sdk.amount = nil
        await store.syncPassFinished()
        let closes = await review.confirm()
        XCTAssertTrue(closes, "no balance to plan from: the review closes instead of showing a plan of the old balance")
        XCTAssertFalse(review.isStale)
    }
    func testAMaxStaysAMaxThroughAnUnreadSpellOfShielded() async {
        let calls = Calls()
        let box = LedgerBox(Ledger(balance: balance, fee: fee))
        let model = shieldedToIdentity(planner: planner(calls, box: box))
        model.fillMaxFromWallet()
        await waitUntil { model.canContinue }

        model.applyShieldedBalanceState(.unavailable)
        box.ledger.balance = balance / 2
        model.applyShieldedBalanceState(.refreshed(balance / 2))

        await waitUntil { calls.amounts.count >= 2 && model.canContinue }
        XCTAssertEqual(calls.amounts.last, .sweepAll, "the Max is asked again, not its old figure")
    }

    func testANewManagerForTheSameIdentityKeepsTheAmountSentToIt() async {
        // As the source, the identity's balance is not read again yet, so its amount goes (an unread source moves
        // nothing); as the destination nothing of the amount depends on the manager.
        let store = await store(balance: balance)
        let model = shieldedToIdentity(planner: planner(Calls(), ledger: Ledger(balance: balance, fee: fee)), store: store)
        model.amountText = "0.01"
        await waitUntil { model.canContinue }
        let otherManager = ManagerToken()

        store.setScope(IdentityShieldedScope(
            walletId: scope.walletId, network: scope.network, identityId: scope.identityId,
            identityIndex: scope.identityIndex, managerInstance: ObjectIdentifier(otherManager)))

        XCTAssertEqual(model.amountText, "0.01", "the same identity: the amount stays, planned once read again")
    }

    func testAnAmountKeptThroughAHoldStaysWhenTheHoldEndsBeforeTheBalanceIsRead() async {
        let store = await store(balance: balance)
        let model = identityToShielded(planner: planner(Calls(), ledger: Ledger(balance: balance, fee: fee)), store: store)
        model.amountText = "0.01"
        await waitUntil { model.canContinue }
        model.applyShieldedHolds(hold(identityAccount))
        store.setHeld(true)

        model.applyShieldedHolds(.none)

        XCTAssertEqual(model.amountText, "0.01", "kept through the hold, planned again once read (AC-17)")
    }

    func testAnIdentitySourceThatStopsBeingReadDuringAShieldedHoldLosesItsAmount() async {
        let sdk = ToggleSDK(amount: balance)
        let store = IdentityShieldedAccountStore(sdk: sdk)
        store.setScope(scope)
        await store.syncPassFinished()
        let model = identityToShielded(planner: planner(Calls(), ledger: Ledger(balance: balance, fee: fee)), store: store)
        model.amountText = "0.01"
        await waitUntil { model.canContinue }
        model.applyShieldedHolds(hold(0))

        sdk.amount = nil
        await store.syncPassFinished()
        model.applyShieldedHolds(.none)

        XCTAssertEqual(model.amountText, "0", "the identity was read and is no longer: a Shielded hold does not hide that")
    }

    func testTheStoresOwnHoldKeepsTheAmountBeforeTheHoldsArePublished() async {
        let store = await store(balance: balance)
        let model = identityToShielded(planner: planner(Calls(), ledger: Ledger(balance: balance, fee: fee)), store: store)
        model.amountText = "0.01"
        await waitUntil { model.canContinue }

        store.setHeld(true)

        XCTAssertEqual(model.amountText, "0.01", "held, not unread: kept through the hold (AC-17)")
        XCTAssertFalse(model.canContinue)
        XCTAssertNotNil(model.pendingBannerText, "the form says why")
    }

    func testAPairMaxSurvivesAHoldAndIsSweptAgainWhenItEnds() async {
        for heldAccount in [UInt32(0), identityAccount] {
            let calls = Calls()
            let box = LedgerBox(Ledger(balance: balance, fee: fee))
            let store = await store(balance: balance)
            let model = identityToShielded(planner: planner(calls, box: box), store: store)
            model.fillMaxFromWallet()
            await waitUntil { model.canContinue }

            model.applyShieldedHolds(hold(heldAccount))
            XCTAssertFalse(model.canContinue, "nothing is planned while held")
            box.ledger.balance = balance / 2
            model.applyShieldedHolds(.none)

            await waitUntil { model.canContinue && calls.amounts.count >= 2 }
            XCTAssertEqual(calls.amounts.last, .sweepAll, "Max stays all that can move (account \(heldAccount))")
        }
    }

    func testAPairMaxSurvivesAHoldWhoseEndReadsNothingYet() async {
        let calls = Calls()
        let sdk = ToggleSDK(amount: balance)
        let store = IdentityShieldedAccountStore(sdk: sdk)
        store.setScope(scope)
        await store.syncPassFinished()
        let model = identityToShielded(planner: planner(calls, ledger: Ledger(balance: balance, fee: fee)), store: store)
        model.fillMaxFromWallet()
        await waitUntil { model.canContinue }

        store.setHeld(true)
        sdk.amount = nil
        store.setHeld(false)
        await store.syncPassFinished()
        sdk.amount = balance
        await store.syncPassFinished()

        await waitUntil { model.canContinue && calls.amounts.count >= 2 }
        XCTAssertEqual(calls.amounts.last, .sweepAll, "Max survives the hold and an unread hold-end read")
    }

    func testAPairMaxSurvivesAUnitSwitchAndCanStillBeReviewed() async {
        let calls = Calls()
        let model = shieldedToIdentity(planner: planner(calls, ledger: Ledger(balance: balance, fee: fee)))
        model.fillMaxFromWallet()
        await waitUntil { model.canContinue }

        model.unit = .fiat

        XCTAssertEqual(calls.amounts.last, .sweepAll, "the Max is still asked for")
        XCTAssertTrue(model.canContinue, "the Max figure is filled again with its exact duffs")
        XCTAssertNotNil(model.makeIdentityShieldedReview())
    }

    func testAMaxTappedJustBeforeAHoldIsNotLost() async {
        let calls = Calls()
        let store = await store(balance: balance)
        let model = identityToShielded(planner: planner(calls, ledger: Ledger(balance: balance, fee: fee)), store: store)
        model.fillMaxFromWallet()
        model.applyShieldedHolds(hold(0))
        model.applyShieldedHolds(.none)

        await waitUntil { model.canContinue }
        XCTAssertEqual(calls.amounts.last, .sweepAll)
        XCTAssertNotEqual(model.amountText, "0", "the sweep filled the amount once the hold ended")
    }

    func testThePairGoingAwayWithoutAPickTakesItsAmountWithIt() async {
        let store = await store(balance: balance)
        let model = shieldedToIdentity(planner: planner(Calls(), ledger: Ledger(balance: balance, fee: fee)), store: store)
        model.amountText = "0.01"
        await waitUntil { model.canContinue }

        store.markUnresolved()

        XCTAssertNil(model.identityShieldedSide)
        XCTAssertEqual(model.amountText, "0", "the amount was the pair's, not the route the cards fall back to")
    }

    func testALateOutcomeOfAGoneReviewLeavesTheOpenReviewsForm() async throws {
        let model = shieldedToIdentity(planner: planner(Calls(), ledger: Ledger(balance: balance, fee: fee)))
        model.amountText = "0.01"
        await waitUntil { model.canContinue }
        let gone = try XCTUnwrap(model.makeIdentityShieldedReview(sender: OneOutcomeSender(.confirmed)))
        let goneCloses = await gone.confirm()
        model.identityShieldedReviewDidClose(gone)
        let open = try XCTUnwrap(model.makeIdentityShieldedReview(sender: OneOutcomeSender(.confirmed)))

        _ = model.identityShieldedReviewEnded(gone, closes: goneCloses)

        XCTAssertEqual(model.amountText, "0.01", "the open review's amount stays")
        XCTAssertTrue(model.canContinue)
        withExtendedLifetime(open) {}
    }

    func testAnOpenReviewKeepsTheAmountItWasMadeOf() async throws {
        let calls = Calls()
        let model = shieldedToIdentity(planner: planner(calls, ledger: Ledger(balance: balance, fee: fee)))
        model.amountText = "0.01"
        await waitUntil { model.canContinue }
        let review = try XCTUnwrap(model.makeIdentityShieldedReview(sender: OneOutcomeSender(.planChanged)))
        let asked = calls.amounts.count

        // Another DASH value for the same text (a rate change) while the sheet is up.
        model.amountText = "0.02"
        XCTAssertEqual(calls.amounts.count, asked, "the reviewed transfer is not planned as another one")
        let closes = await review.confirm()
        XCTAssertFalse(closes, "the review's fresh plan is still its own transfer")

        model.identityShieldedReviewDidClose(review)
        await waitUntil { calls.amounts.last == .exact(credits(ofDash: "0.02")) }
        XCTAssertEqual(calls.amounts.last, .exact(credits(ofDash: "0.02")), "closed, the form plans its own amount")
    }

    func testAFreshPlanShownByTheReviewIsTheFormsPlanOnceTheReviewIsCancelled() async throws {
        let box = LedgerBox(Ledger(balance: balance, fee: fee))
        let model = shieldedToIdentity(planner: planner(Calls(), box: box))
        model.amountText = "0.01"
        await waitUntil { model.canContinue }
        let review = try XCTUnwrap(model.makeIdentityShieldedReview(sender: OneOutcomeSender(.planChanged)))
        box.ledger.fee = fee * 2

        let closes = await review.confirm()

        XCTAssertFalse(closes)
        XCTAssertTrue(review.isStale, "the fresh plan is shown")
        XCTAssertEqual(model.identityShieldedPlan?.fee, fee * 2, "cancelled, the form shows the same fresh plan")
        XCTAssertNotNil(model.makeIdentityShieldedReview())
    }

    func testABalanceThatArrivesWhileTheReviewPlansAgainStillAnswersTheReview() async throws {
        let model = shieldedToIdentity(planner: planner(Calls(), ledger: Ledger(balance: balance, fee: fee)))
        model.amountText = "0.01"
        await waitUntil { model.canContinue }
        let review = try XCTUnwrap(model.makeIdentityShieldedReview(sender: OneOutcomeSender(.planChanged)))

        let confirm = Task { await review.confirm() }
        model.applyShieldedBalanceState(.refreshed(balance + 1_000_000))
        let closes = await confirm.value

        XCTAssertFalse(closes, "the same transfer's newest plan answers the review")
        XCTAssertTrue(review.isStale)
    }

    func testAnotherIdentityClearsTheAmountTypedForTheOldOneAtOnce() async {
        let store = await store(balance: balance)
        let model = identityToShielded(planner: planner(Calls(), ledger: Ledger(balance: balance, fee: fee)), store: store)
        model.amountText = "0.01"
        await waitUntil { model.canContinue }

        store.setScope(IdentityShieldedScope(
            walletId: scope.walletId, network: scope.network, identityId: Data(repeating: 0x22, count: 32),
            identityIndex: scope.identityIndex + 1, managerInstance: scope.managerInstance))

        XCTAssertEqual(model.amountText, "0", "nothing typed for the old identity is planned from the new one")
        XCTAssertFalse(model.canContinue)
    }

    func testTheFormSendsItsReviewThroughTheSharedRunner() async throws {
        let model = shieldedToIdentity(planner: planner(Calls(), ledger: Ledger(balance: balance, fee: fee)))
        model.amountText = "0.01"
        await waitUntil { model.canContinue }
        let review = try XCTUnwrap(model.makeIdentityShieldedReview())
        XCTAssertIdentical(review.sender, InternalTransferRunner.shared, "one runner holds one transfer at a time")
    }
    func testAChangedPlanIsNotPlannedForAnotherIdentityThanTheReviews() async throws {
        // The main identity changes while the SDK answers that the plan changed: the fresh plan would be for
        // another account than the review sends from, so the review closes instead of showing it.
        let sdk = ToggleSDK(amount: balance)
        let store = IdentityShieldedAccountStore(sdk: sdk)
        store.setScope(scope)
        await store.syncPassFinished()
        let calls = Calls()
        let model = identityToShielded(
            planner: planner(calls, ledger: Ledger(balance: balance, fee: fee)), store: store)
        model.amountText = "0.01"
        await waitUntil { model.canContinue }
        let review = try XCTUnwrap(model.makeIdentityShieldedReview(sender: OneOutcomeSender(.planChanged)))
        let asked = calls.accounts.count
        store.setScope(IdentityShieldedScope(
            walletId: scope.walletId, network: scope.network, identityId: Data(repeating: 0x22, count: 32),
            identityIndex: scope.identityIndex + 1, managerInstance: scope.managerInstance))
        await store.syncPassFinished()
        let closes = await review.confirm()
        XCTAssertTrue(closes)
        XCTAssertFalse(review.isStale, "no plan of the new identity under the old review")
        let otherAccount = IdentityShieldedAccountStore.accountBase + scope.identityIndex + 1
        XCTAssertFalse(calls.accounts.dropFirst(asked).contains(otherAccount),
                       "the review never asks for a plan of another identity's account")
    }

    func testAChangedPlanOfShieldedToIdentityShieldedIsNotShownUnderAnotherIdentitysReview() async throws {
        // Shielded is always account 0, so only the store's scope tells that the review's identity is gone: the
        // fresh account-0 plan is not shown under the old identity's review, the review closes.
        let store = await store(balance: balance)
        let calls = Calls()
        let model = shieldedToIdentity(
            planner: planner(calls, ledger: Ledger(balance: balance, fee: fee)), store: store)
        model.amountText = "0.01"
        await waitUntil { model.canContinue }
        let review = try XCTUnwrap(model.makeIdentityShieldedReview(sender: OneOutcomeSender(.planChanged)))
        store.setScope(IdentityShieldedScope(
            walletId: scope.walletId, network: scope.network, identityId: Data(repeating: 0x22, count: 32),
            identityIndex: scope.identityIndex + 1, managerInstance: scope.managerInstance))
        XCTAssertEqual(model.amountText, "0", "the amount was typed for the old identity")
        await store.syncPassFinished()
        model.amountText = "0.01"
        await waitUntil { model.canContinue }
        XCTAssertEqual(model.identityShieldedSide, .destination, "the new identity is a destination again")
        let asked = calls.accounts.count
        let closes = await review.confirm()
        XCTAssertTrue(closes)
        XCTAssertFalse(review.isStale, "no fresh plan under the old identity's review")
        XCTAssertEqual(calls.accounts.count, asked, "the closed review asks the planner for nothing")
    }
}
