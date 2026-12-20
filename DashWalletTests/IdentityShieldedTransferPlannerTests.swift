@testable import dashpay
import Foundation
import SwiftDashSDK
import XCTest

/// The planner turns the SDK's spend plan into the refusal, the Max amount and
/// what stays. The SDK call is injected; the app does no fee arithmetic.
@MainActor
final class IdentityShieldedTransferPlannerTests: XCTestCase {
    private typealias Plan = IdentityShieldedSpendPlan
    private typealias Outcome = IdentityShieldedPlanOutcome

    /// Fee the fake SDK charges per plan; a fixture, the planner never sees it as a constant.
    private let fee: UInt64 = 1_000
    private let account: UInt32 = 9

    private func plan(amount: UInt64, input: UInt64? = nil, fee: UInt64? = nil, notes: UInt32 = 1) -> Plan {
        let fee = fee ?? self.fee
        return Plan(
            amount: amount, fee: fee, totalInput: input ?? amount + fee, totalDebited: amount + fee,
            noteCount: notes, digest: Data(repeating: 1, count: 32))
    }

    /// The outcome a plan must produce: amount, fee and total read off the plan itself.
    private func fits(_ plan: Plan, stays: IdentityShieldedStays) -> Outcome {
        .fits(plan: plan, amount: plan.amount, fee: plan.fee, total: plan.totalDebited, stays: stays)
    }

    /// The source account's spendable credits the SDK reports (reserved notes excluded); `run(_:balance:_:)` sets
    /// it, `nil` means the SDK could not be read. `asked` records the accounts the planner read them for.
    private final class Spendable {
        var credits: UInt64?
        var asked: [UInt32] = []
    }

    private let spendable = Spendable()

    /// `smallestFee` is the SDK's estimate of the smallest transfer fee; the fixture's `fee` unless a test says
    /// otherwise (`nil`: the estimate could not be read).
    /// `notes` are the source's unspent note values (`nil`: not read); the fixture's fee is `feePerAction` per
    /// action, so the smallest transfer (two actions) costs `fee` (`nil`: the estimate fails).
    private func planner(
        calls: CallLog = CallLog(),
        smallestFee: UInt64?? = nil,
        notes: [UInt64]? = nil,
        feePerAction: UInt64? = 500,
        _ answer: @escaping @MainActor (IdentityShieldedSpendAmount) async throws -> Plan
    ) -> IdentityShieldedTransferPlanner {
        let estimate: UInt64? = smallestFee ?? fee
        let spendable = self.spendable
        return IdentityShieldedTransferPlanner(
            plan: { account, amount in
                calls.accounts.append(account)
                calls.amounts.append(amount)
                return try await answer(amount)
            },
            smallestFee: { estimate },
            spendable: { account in
                spendable.asked.append(account)
                return spendable.credits
            },
            noteValues: { _ in notes },
            feeForActions: { actions in feePerAction.map { $0 * UInt64(actions) } })
    }

    private final class CallLog {
        var accounts: [UInt32] = []
        var amounts: [IdentityShieldedSpendAmount] = []
    }

    private func outcome(_ planner: IdentityShieldedTransferPlanner) -> Outcome? {
        if case .result(let outcome) = planner.state { return outcome }
        return nil
    }

    private func run(
        _ planner: IdentityShieldedTransferPlanner,
        balance: UInt64?,
        _ amount: IdentityShieldedSpendAmount
    ) async -> Outcome? {
        spendable.credits = balance
        await planner.request(account: account, amount: amount).value
        return outcome(planner)
    }

    // MARK: - AC-07: a plan from the request's account gives amount, fee, total and what stays

    func testAnAmountThatFitsGivesAmountFeeAndTotalFromThePlan() async {
        let planner = planner { _ in self.plan(amount: 5_000) }
        let result = await run(planner, balance: 10_000, .exact(5_000))
        XCTAssertEqual(result, fits(plan(amount: 5_000), stays: .none))
    }

    func testBalanceExactlyTheAmountPlusFeeFitsAndLeavesNothing() async {
        let planner = planner { _ in self.plan(amount: 9_000) }
        let result = await run(planner, balance: 10_000, .exact(9_000))
        XCTAssertEqual(result, fits(plan(amount: 9_000), stays: .none))
    }

    func testEveryRequestPlansFromTheGivenSourceAccount() async {
        let calls = CallLog()
        let planner = planner(calls: calls) { _ in self.plan(amount: 1) }
        _ = await run(planner, balance: 10_000, .exact(1))
        _ = await run(planner, balance: 10_000, .sweepAll)
        XCTAssertFalse(calls.accounts.isEmpty)
        XCTAssertTrue(calls.accounts.allSatisfy { $0 == account })
    }

    func testMaxIsWhatOneTransferCarriesMinusItsFeeAndNamesNothingWhenEveryNoteGoes() async {
        let calls = CallLog()
        // One transfer carries all of 10_000: the SDK's plan for the sweep.
        let planner = planner(calls: calls) { _ in self.plan(amount: 9_000, input: 10_000) }
        let result = await run(planner, balance: 10_000, .sweepAll)
        XCTAssertEqual(calls.amounts, [.sweepAll])
        XCTAssertEqual(result, fits(plan(amount: 9_000, input: 10_000), stays: .none))
    }

    func testMaxThatLeavesNotesNamesTheMovableAmountThatStays() async {
        // Balance 100_000; one transfer carries the five largest notes, 60_000; four notes of 10_000 stay.
        let notes = Array(repeating: UInt64(12_000), count: 5) + Array(repeating: 10_000, count: 4)
        let planner = planner(notes: notes) { amount in
            switch amount {
            case .sweepAll: return self.plan(amount: 59_000, input: 60_000, notes: 5)
            case .exact: return self.plan(amount: 1, input: 100_000)
            }
        }
        let result = await run(planner, balance: 100_000, .sweepAll)
        XCTAssertEqual(result, fits(plan(amount: 59_000, input: 60_000, notes: 5), stays: .movable(40_000)))
    }

    func testMaxThatLeavesAnUnmovableRemainderNamesItAsSuch() async {
        // A note of 500 stays; the smallest transfer fee is 1_000.
        let planner = planner(notes: Array(repeating: 12_000, count: 5) + [500]) { amount in
            switch amount {
            case .sweepAll: return self.plan(amount: 59_000, input: 60_000, notes: 5)
            case .exact: return self.plan(amount: 1)
            }
        }
        let result = await run(planner, balance: 60_500, .sweepAll)
        XCTAssertEqual(result, fits(plan(amount: 59_000, input: 60_000, notes: 5), stays: .unmovableRemainder(500)))
    }

    func testARemainderEqualToTheSmallestFeeIsUnmovable() async {
        let planner = planner(notes: Array(repeating: 12_000, count: 5) + [1_000]) { amount in
            switch amount {
            case .sweepAll: return self.plan(amount: 59_000, input: 60_000, notes: 5)
            case .exact: return self.plan(amount: 1)
            }
        }
        let result = await run(planner, balance: 61_000, .sweepAll)
        guard case .fits(_, _, _, _, let stays)? = result else {
            return XCTFail("expected fits, got \(String(describing: result))")
        }
        XCTAssertEqual(stays, .unmovableRemainder(1_000))
    }

    // MARK: - Precheck P3: a remainder is judged on the notes it consists of

    func testARestOfNotesEachWorthLessThanItsActionIsUnmovableThoughLargerThanTheSmallestFee() async {
        // The sweep takes the two largest notes; five notes of 400 stay, 2_000 in all. Each costs 500 to carry,
        // so no set of them pays its own fee, although 2_000 is more than the smallest fee of 1_000.
        let calls = CallLog()
        let sweep = plan(amount: 59_000, input: 60_000, notes: 2)
        let planner = planner(calls: calls, notes: [30_000, 30_000] + Array(repeating: 400, count: 5)) { _ in sweep }
        let result = await run(planner, balance: 62_000, .sweepAll)
        XCTAssertEqual(result, fits(sweep, stays: .unmovableRemainder(2_000)))
        XCTAssertEqual(calls.amounts, [.sweepAll], "no plan over the notes the sweep takes")
    }

    func testARestWhoseNotesCanPayTheirFeeIsMovable() async {
        let sweep = plan(amount: 59_000, input: 60_000, notes: 2)
        let planner = planner(notes: [30_000, 30_000, 700, 700]) { _ in sweep }
        let result = await run(planner, balance: 61_400, .sweepAll)
        XCTAssertEqual(result, fits(sweep, stays: .movable(1_400)), "two notes of 700 pay 1_000 and move 400")
    }

    // A note that arrives between the Max plan and the reads after it: the notes are read again from a new plan.
    func testNotesThatChangedDuringTheMaxPlanArePlannedAgain() async {
        let stale = plan(amount: 59_000, input: 60_000, notes: 2)
        // The stale plan leaves 2_000 by the balance, but the notes read after it leave 5_000.
        let fresh = plan(amount: 64_000, input: 65_000, notes: 3)
        let calls = CallLog()
        let planner = planner(calls: calls, notes: [30_000, 30_000, 5_000]) { _ in
            calls.amounts.count == 1 ? stale : fresh
        }
        let result = await run(planner, balance: 62_000, .sweepAll)
        XCTAssertEqual(result, fits(fresh, stays: .none))
        XCTAssertEqual(calls.amounts, [.sweepAll, .sweepAll])
    }

    // MARK: - walletOperation proves no shortage: only the app's own read does

    func testARefusedPlanOverABalanceThatCoversTheAmountAndFeeIsAFailure() async {
        let planner = planner { _ in throw PlatformWalletError.walletOperation("store failure") }
        let result = await run(planner, balance: 100_000, .exact(5_000))
        XCTAssertEqual(result, .failed, "a store, binding or planning failure is not a missing balance")
    }

    // The smallest fee is a floor: notes that each add their own action's fee can fall short where it does not.
    func testARefusedPlanOverNotesWhoseBestPayoutFallsShortIsRefusedWithTheMissingAmount() async {
        let sweep = plan(amount: 3_000, input: 6_000, notes: 6)
        let planner = planner(notes: Array(repeating: 1_000, count: 6)) { amount in
            if case .sweepAll = amount { return sweep }
            throw PlatformWalletError.walletOperation("raw")
        }
        let result = await run(planner, balance: 6_000, .exact(5_000))
        XCTAssertEqual(result, .refusedMissing(2_000))
    }

    // Notes that cover the amount only past the one-transfer limit are not short of it: that is the SDK's
    // too-many-notes refusal, so a walletOperation there proves nothing.
    func testNotesShortOnlyByTheOneTransferLimitAreNoShortage() async {
        let planner = planner(notes: Array(repeating: 10_000, count: 8), feePerAction: 100) { _ in
            throw PlatformWalletError.walletOperation("raw")
        }
        let result = await run(planner, balance: 80_000, .exact(70_000))
        XCTAssertEqual(result, .failed)
    }

    func testARefusedPlanWithoutTheSmallestFeeIsAFailure() async {
        let planner = planner(smallestFee: .some(nil)) { _ in throw PlatformWalletError.walletOperation("raw") }
        let result = await run(planner, balance: 1_000, .exact(5_000))
        XCTAssertEqual(result, .failed)
    }

    func testARefusedPlanOverAReadShortBalanceIsRefusedWithTheMissingAmount() async {
        let sweep = plan(amount: 2_000, input: 3_000)
        let planner = planner { amount in
            if case .sweepAll = amount { return sweep }
            throw PlatformWalletError.walletOperation("raw")
        }
        let result = await run(planner, balance: 3_000, .exact(5_000))
        XCTAssertEqual(result, .refusedMissing(3_000))
    }

    func testNotesThatDoNotAddUpToTheRestLeaveTheEstimateToDecide() async {
        let sweep = plan(amount: 59_000, input: 60_000, notes: 2)
        let planner = planner(notes: [30_000, 30_000, 5_000]) { _ in sweep }
        let result = await run(planner, balance: 62_000, .sweepAll)
        XCTAssertEqual(result, .failed, "2_000 stays, the notes say 5_000: nothing proves the rest cannot move")
    }

    func testAMissingFeeEstimateLeavesTheEstimateToDecide() async {
        let sweep = plan(amount: 59_000, input: 60_000, notes: 2)
        let planner = planner(notes: [30_000, 30_000] + Array(repeating: 400, count: 5), feePerAction: nil) { _ in
            sweep
        }
        let result = await run(planner, balance: 62_000, .sweepAll)
        XCTAssertEqual(result, .failed)
    }

    func testTheSelectionProbeNamesABalanceOfNotesThatCannotPayTheirFeeAsUnmovable() async {
        let planner = planner(notes: Array(repeating: 400, count: 5)) { _ in
            throw PlatformWalletError.walletOperation("raw")
        }
        spendable.credits = 2_000
        await planner.probeRemainder(account: account).value
        XCTAssertEqual(outcome(planner), .refusedUnmovableRemainder(.splitBelowFee))
    }

    // Second round: the reason says which of the two it is.
    func testABalanceOfNotesNotLargerThanTheSmallestFeeIsNamedSoNotAsSplit() async {
        let planner = planner(notes: [400, 400]) { _ in throw PlatformWalletError.walletOperation("raw") }
        spendable.credits = 800
        await planner.probeRemainder(account: account).value
        XCTAssertEqual(outcome(planner), .refusedUnmovableRemainder(.notLargerThanFee))
    }

    func testTheSelectionProbeSaysNothingOfABalanceThatCanMove() async {
        let planner = planner(notes: [700, 700]) { _ in throw PlatformWalletError.walletOperation("raw") }
        spendable.credits = 1_400
        await planner.probeRemainder(account: account).value
        XCTAssertEqual(planner.state, .idle)
    }

    func testARefusedSweepOfNotesThatCannotPayTheirFeeIsUnmovable() async {
        let planner = planner(notes: Array(repeating: 400, count: 5)) { _ in
            throw PlatformWalletError.walletOperation("raw")
        }
        let max = await run(planner, balance: 2_000, .sweepAll)
        XCTAssertEqual(max, .refusedUnmovableRemainder(.splitBelowFee))
        let typed = await run(planner, balance: 2_000, .exact(1_500))
        XCTAssertEqual(typed, .refusedUnmovableRemainder(.splitBelowFee))
    }

    // MARK: - AC-08: refusals

    func testAnAmountThatDoesNotFitIsRefusedWithTheMissingAmount() async {
        // Balance 10_000: the most one transfer sends is 9_000 (fee 1_000). Asking 12_000 misses 3_000.
        let planner = planner { amount in
            switch amount {
            case .exact: throw PlatformWalletError.walletOperation("raw platform text")
            case .sweepAll: return self.plan(amount: 9_000, input: 10_000)
            }
        }
        let result = await run(planner, balance: 10_000, .exact(12_000))
        XCTAssertEqual(result, .refusedMissing(3_000))
    }

    func testTheMissingAmountIsTheOneTheReviewWouldShow() async {
        // Needed = amount + the fee of the plan the SDK would run; missing = needed - balance.
        let sweep = plan(amount: 9_000, fee: 1_500, notes: 3)
        let planner = planner { amount in
            switch amount {
            case .exact: throw PlatformWalletError.walletOperation("x")
            case .sweepAll: return sweep
            }
        }
        let requested: UInt64 = 12_000
        let result = await run(planner, balance: 10_500, .exact(requested))
        guard case .refusedMissing(let missing)? = result else {
            return XCTFail("expected refusal, got \(String(describing: result))")
        }
        XCTAssertEqual(missing, requested + sweep.fee - 10_500)
    }

    func testAnAmountWithinTheBalanceThatOneTransferCannotCarryIsRefusedWithTheOneTransferLimit() async {
        // The balance covers the amount, so nothing is missing: the refusal names
        // what one transfer can carry (the Max plan's amount), not a shortfall.
        let planner = planner { amount in
            switch amount {
            case .exact: throw PlatformWalletError.shieldedSpendTooManyNotes("raw")
            case .sweepAll: return self.plan(amount: 40_000, input: 41_000, notes: 5)
            }
        }
        let result = await run(planner, balance: 100_000, .exact(70_000))
        XCTAssertEqual(result, .refusedAboveOneTransfer(max: 40_000))
    }

    func testABalanceNotLargerThanTheFeeIsRefusedAsAnUnmovableRemainder() async {
        let planner = planner { _ in throw PlatformWalletError.walletOperation("raw") }
        let typed = await run(planner, balance: 1_000, .exact(1))
        XCTAssertEqual(typed, .refusedUnmovableRemainder(.notLargerThanFee))
        let max = await run(planner, balance: 1_000, .sweepAll)
        XCTAssertEqual(max, .refusedUnmovableRemainder(.notLargerThanFee))
    }

    func testAnUnmovableRemainderIsNotAMissingAmount() async {
        // Exact refused, and Max refused too: nothing can leave the account.
        let planner = planner { _ in throw PlatformWalletError.walletOperation("raw") }
        let result = await run(planner, balance: 500, .exact(400))
        XCTAssertEqual(result, .refusedUnmovableRemainder(.notLargerThanFee))
    }

    func testAZeroBalanceNamesTheWholeAmountAsMissingNotAnUnmovableRemainder() async {
        // Nothing to spend: no plan, so no fee to add; the amount itself is what is missing (AC-08).
        let planner = planner { _ in throw PlatformWalletError.walletOperation("raw") }
        let result = await run(planner, balance: 0, .exact(5_000))
        XCTAssertEqual(result, .refusedEmptySource(missing: 5_000))
    }

    // MARK: - Refusals and what stays name only what the plans and the spendable credits prove

    func testAnAmountAboveABalanceThatOneTransferCannotCarryWhollyIsTheOneTransferLimit() async {
        // 100_000 over many notes; one transfer carries notes worth 41_000 (40_000 after its fee). Asking 150_000
        // is short by about 50_000 + fee, not by 110_000; and one transfer could not carry it anyway.
        let calls = CallLog()
        let planner = planner(calls: calls) { amount in
            switch amount {
            case .exact(150_000): throw PlatformWalletError.walletOperation("raw")
            // One credit more than the sweep carries: the free notes hold it, one transfer does not.
            case .exact: throw PlatformWalletError.shieldedSpendTooManyNotes("raw")
            case .sweepAll: return self.plan(amount: 40_000, input: 41_000, notes: 6)
            }
        }
        let result = await run(planner, balance: 100_000, .exact(150_000))
        XCTAssertEqual(result, .refusedAboveOneTransfer(max: 40_000))
        XCTAssertEqual(calls.amounts, [.exact(150_000), .sweepAll, .exact(40_001)])
    }

    // The shown balance still counts notes a pending spend holds; the SDK's answers decide, not the balance.
    func testWithNotesHeldByAPendingSpendTheMissingAmountIsNamedAgainstTheFreeNotes() async {
        // A pending spend holds 300_000 more; the free notes are 200_000 and carry 199_000 after the fee.
        let planner = planner { amount in
            switch amount {
            case .exact: throw PlatformWalletError.walletOperation("raw")
            case .sweepAll: return self.plan(amount: 199_000, input: 200_000, notes: 1)
            }
        }
        let result = await run(planner, balance: 200_000, .exact(250_000))
        XCTAssertEqual(result, .refusedMissing(51_000), "not a one-transfer limit: the free notes fall short")
    }

    // What stays, an unmovable balance and an empty source come from the SDK's spendable credits.
    func testWhatStaysAfterMaxComesFromTheSpendableCreditsNotTheShownBalance() async {
        // A pending spend holds 300_000 more; the SDK reports 200_000 spendable, all of it in the sweep.
        let sweep = plan(amount: 199_000, input: 200_000, notes: 1)
        let planner = planner { amount in
            if case .exact = amount { return self.plan(amount: 1) }
            return sweep
        }
        let result = await run(planner, balance: 200_000, .sweepAll)
        XCTAssertEqual(result, fits(sweep, stays: .none), "nothing stays: the held notes are not the source's to move")
    }

    // Zero free credits (a pending transfer holds every note) are not an unmovable remainder.
    func testZeroFreeCreditsOnMaxAreAFailureNotAnUnmovableRemainder() async {
        let refused = planner { _ in throw PlatformWalletError.walletOperation("raw") }
        let max = await run(refused, balance: 0, .sweepAll)
        XCTAssertEqual(max, .failed)
        let typed = await run(refused, balance: 0, .exact(5_000))
        XCTAssertEqual(typed, .refusedEmptySource(missing: 5_000), "an amount: the whole of it is missing")
    }

    // The spendable credits are read for the account being planned, on every path that reads them.
    func testTheSpendableCreditsAreReadForTheRequestsAccount() async {
        let leaves = planner { amount in
            if case .exact = amount { return self.plan(amount: 1) }
            return self.plan(amount: 59_000, input: 60_000, notes: 5)
        }
        _ = await run(leaves, balance: 100_000, .sweepAll)
        let refused = planner { _ in throw PlatformWalletError.walletOperation("raw") }
        _ = await run(refused, balance: 500, .sweepAll)
        _ = await run(refused, balance: 0, .exact(5_000))
        XCTAssertEqual(spendable.asked, [account, account, account], "Max, refused sweep, empty source")
    }

    func testWithoutTheSpendableCreditsNothingIsSaidAboutTheBalance() async {
        let sweep = plan(amount: 59_000, input: 60_000, notes: 5)
        let leaves = planner { amount in
            if case .exact = amount { return self.plan(amount: 1) }
            return sweep
        }
        let max = await run(leaves, balance: nil, .sweepAll)
        XCTAssertEqual(max, .failed, "what stays cannot be named")
        let refused = planner { _ in throw PlatformWalletError.walletOperation("raw") }
        let empty = await run(refused, balance: nil, .exact(5_000))
        XCTAssertEqual(empty, .failed, "neither empty nor unmovable can be named")
    }

    func testAProbeThatFitsOrFailsOtherwiseIsAFailure() async {
        let fitting = planner { amount in
            switch amount {
            case .exact(150_000): throw PlatformWalletError.walletOperation("raw")
            case .exact(let value): return self.plan(amount: value)
            case .sweepAll: return self.plan(amount: 40_000, input: 41_000, notes: 6)
            }
        }
        let fits = await run(fitting, balance: 100_000, .exact(150_000))
        XCTAssertEqual(fits, .failed)
        let failing = planner { amount in
            switch amount {
            case .exact(150_000): throw PlatformWalletError.walletOperation("raw")
            case .exact: throw PlatformWalletError.invalidHandle("raw")
            case .sweepAll: return self.plan(amount: 40_000, input: 41_000, notes: 6)
            }
        }
        let failed = await run(failing, balance: 100_000, .exact(150_000))
        XCTAssertEqual(failed, .failed)
    }

    func testARefusedPlanOverABalanceAboveTheSmallestFeeIsAFailureNotAnUnmovableRemainder() async {
        // The SDK refuses every plan although the balance is larger than any transfer fee: its notes are not
        // spendable yet (a change note not scanned) or the SDK failed. Nothing proves the balance cannot move.
        let planner = planner { _ in throw PlatformWalletError.walletOperation("raw") }
        let typed = await run(planner, balance: 500_000_000, .exact(1_000))
        XCTAssertEqual(typed, .failed)
        let max = await run(planner, balance: 500_000_000, .sweepAll)
        XCTAssertEqual(max, .failed)
    }

    func testTooManyNotesWithARefusedSweepOverABalanceAboveTheSmallestFeeIsAFailure() async {
        let planner = planner { amount in
            switch amount {
            case .exact: throw PlatformWalletError.shieldedSpendTooManyNotes("raw")
            case .sweepAll: throw PlatformWalletError.walletOperation("raw")
            }
        }
        let result = await run(planner, balance: 500_000_000, .exact(70_000))
        XCTAssertEqual(result, .failed)
    }

    func testTooManyNotesWithARefusedSweepOverABalanceNotLargerThanTheSmallestFeeIsUnmovable() async {
        let planner = planner { amount in
            switch amount {
            case .exact: throw PlatformWalletError.shieldedSpendTooManyNotes("raw")
            case .sweepAll: throw PlatformWalletError.walletOperation("raw")
            }
        }
        let result = await run(planner, balance: 900, .exact(1))
        XCTAssertEqual(result, .refusedUnmovableRemainder(.notLargerThanFee))
    }

    func testWithoutAKnownSmallestFeeNoBalanceIsCalledUnmovable() async {
        let planner = planner(smallestFee: .some(nil)) { _ in throw PlatformWalletError.walletOperation("raw") }
        let typed = await run(planner, balance: 500, .exact(1))
        XCTAssertEqual(typed, .failed)
        let max = await run(planner, balance: 500, .sweepAll)
        XCTAssertEqual(max, .failed)
    }

    func testARestTheNotesCannotJudgeIsUnmovableOnlyWhenNotLargerThanTheSmallestFee() async {
        // The sweep leaves notes behind and the notes are not read: the estimate decides.
        let sweep = plan(amount: 59_000, input: 60_000, notes: 5)
        let probeRefused = { (smallestFee: UInt64?) in
            self.planner(smallestFee: .some(smallestFee)) { amount in
                if case .exact = amount { throw PlatformWalletError.walletOperation("raw") }
                return sweep
            }
        }
        let small = await run(probeRefused(1_000), balance: 60_800, .sweepAll)
        XCTAssertEqual(small, fits(sweep, stays: .unmovableRemainder(800)))
        let large = await run(probeRefused(1_000), balance: 100_000, .sweepAll)
        XCTAssertEqual(large, .failed, "40_000 stays and nothing proves it cannot move")
        let unknown = await run(probeRefused(nil), balance: 60_800, .sweepAll)
        XCTAssertEqual(unknown, .failed)
    }

    func testAOneOffPlanAnswersWithoutTouchingThePlannersState() async {
        let fitting = plan(amount: 500)
        spendable.credits = fitting.totalDebited
        let planner = planner { _ in fitting }
        let outcome = await planner.outcomeOnce(account: account, amount: .exact(500))
        XCTAssertEqual(outcome, fits(fitting, stays: .none))
        XCTAssertEqual(planner.state, .idle, "the form's own state is not the review's")
    }

    // MARK: - The spendable read names every snapshot state and retries a busy store

    private func snapshot(
        _ credits: UInt64, account: UInt32 = 9, source: ShieldedBalanceSource = .scannedThisSession
    ) -> ShieldedLocalBalanceState {
        .ready(ShieldedLocalBalanceSnapshot(accounts: [
            account: ShieldedLocalAccountBalance(spendableCredits: credits, lastScannedIndex: 1, source: source),
        ]))
    }

    private struct SpendableRead {
        let credits: UInt64?
        let reads: Int
        let pauses: Int
        let lines: [String]
    }

    private func readSpendable(_ answers: [Result<ShieldedLocalBalanceState?, Error>]) async -> SpendableRead {
        var answers = answers
        var reads = 0
        var pauses = 0
        let capture = CapturingLogger(marker: "Identity shielded transfer plan")
        DDLog.add(capture, with: .all)
        let credits = await IdentityShieldedTransferPlanner.spendable(
            account: 9,
            read: {
                reads += 1
                guard !answers.isEmpty else {
                    XCTFail("read \(reads) times, more than the answers given")
                    return nil
                }
                return try answers.removeFirst().get()
            },
            pause: { pauses += 1 })
        DDLog.flushLog()
        DDLog.remove(capture)
        return SpendableRead(credits: credits, reads: reads, pauses: pauses, lines: capture.texts)
    }

    func testAnIdentityAccountNotScannedThisSessionIsNotRead() async {
        // The store shows Syncing for both; the SDK says a zero with no history proves nothing.
        let noHistory = await readSpendable([.success(snapshot(0, source: .noHistory))])
        XCTAssertNil(noHistory.credits)
        let restored = await readSpendable([.success(snapshot(700, source: .restored))])
        XCTAssertNil(restored.credits)
    }

    func testAReadySnapshotGivesTheAccountsSpendableCredits() async {
        let read = await readSpendable([.success(snapshot(700))])
        XCTAssertEqual(read.credits, 700)
        XCTAssertEqual(read.reads, 1)
    }

    func testABusyStoreIsReadAgainUpToTwice() async {
        let busy = PlatformWalletError.walletOperation("raw platform text")
        let second = await readSpendable([.failure(busy), .success(snapshot(5))])
        XCTAssertEqual(second.credits, 5)
        XCTAssertEqual(second.pauses, 1)
        let third = await readSpendable([.failure(busy), .failure(ShieldedLocalBalanceReadError.bindingChanged),
                                         .success(snapshot(6))])
        XCTAssertEqual(third.credits, 6)
        let never = await readSpendable([.failure(busy), .failure(busy), .failure(busy)])
        XCTAssertNil(never.credits)
        XCTAssertEqual(never.reads, 3)
        XCTAssertTrue(never.lines.contains { $0.contains("walletOperation") }, "\(never.lines)")
        XCTAssertFalse(never.lines.contains { $0.contains("raw platform text") }, "\(never.lines)")
    }

    func testEveryStateWithoutCreditsIsNamedInTheLogAndNotReadAgain() async {
        let cases: [(Result<ShieldedLocalBalanceState?, Error>, String)] = [
            (.success(nil), "no running wallet"),
            (.success(.unbound), "unbound"),
            (.success(.restoreIncomplete), "restore incomplete"),
            (.success(snapshot(5, account: 0)), "account missing"),
            (.failure(PlatformWalletError.invalidHandle("raw")), "invalidHandle"),
        ]
        for (answer, reason) in cases {
            let read = await readSpendable([answer])
            XCTAssertNil(read.credits, reason)
            XCTAssertEqual(read.reads, 1, reason)
            XCTAssertTrue(read.lines.contains { $0.contains("spendable not read") && $0.contains(reason) },
                          "\(reason): \(read.lines)")
        }
    }

    // MARK: - An SDK error that is not a refusal: a plain failure, logged by its type

    func testANonRefusalSDKErrorIsFailedAndNothingIsSpent() async {
        let calls = CallLog()
        let planner = planner(calls: calls) { _ in throw PlatformWalletError.invalidHandle("raw platform text") }
        let result = await run(planner, balance: 10_000, .exact(5_000))
        XCTAssertEqual(result, .failed)
        // Only plans were asked: the seam has no spend, so nothing can be reserved.
        XCTAssertEqual(calls.amounts, [.exact(5_000)])
    }

    func testAnErrorOfAnotherTypeIsAlsoFailed() async {
        struct Boom: Error, LocalizedError { var errorDescription: String? { "raw text" } }
        let planner = planner { _ in throw Boom() }
        let result = await run(planner, balance: 10_000, .sweepAll)
        XCTAssertEqual(result, .failed)
    }

    func testAFailedPlanLogsTheErrorTypeWithoutPlatformText() async {
        // app-logging: the outcome of an action names its error type, never Platform's text.
        let capture = CapturingLogger(marker: "Identity shielded transfer plan")
        DDLog.add(capture, with: .all)
        let planner = planner { _ in throw PlatformWalletError.invalidHandle("raw platform text") }
        let result = await run(planner, balance: 10_000, .exact(5_000))
        DDLog.flushLog()
        DDLog.remove(capture)
        XCTAssertEqual(result, .failed)
        XCTAssertTrue(capture.texts.contains { $0.contains("invalidHandle") }, "\(capture.texts)")
        XCTAssertFalse(capture.texts.contains { $0.contains("raw platform text") }, "\(capture.texts)")
    }

    func testEverySweepCatchSiteLogsTheErrorTypeWithoutPlatformText() async {
        // The sweep's catch site; what stays is judged on its notes, with no second plan (precheck P3).
        let failingSweep = planner { _ in throw PlatformWalletError.invalidHandle("raw platform text") }
        for (name, planner) in [("sweep", failingSweep)] {
            let capture = CapturingLogger(marker: "Identity shielded transfer plan")
            DDLog.add(capture, with: .all)
            let result = await run(planner, balance: 10_000_000, .sweepAll)
            DDLog.flushLog()
            DDLog.remove(capture)
            XCTAssertEqual(result, .failed, name)
            XCTAssertTrue(capture.texts.contains { $0.contains("SDK error") && $0.contains("invalidHandle") },
                          "\(name): \(capture.texts)")
            XCTAssertFalse(capture.texts.contains { $0.contains("raw platform text") }, "\(name): \(capture.texts)")
        }
    }

    // MARK: - Log lines and failed outcomes: the source kind and the reason, never Platform's text

    // spec §6.1: the plan lines name the kind of source, never the account number.
    func testThePlanLinesNameTheSourceKind() async {
        for (account, kind) in [(UInt32(0), "source=shielded"), (UInt32(0x4000_0003), "source=identityShielded")] {
            let capture = CapturingLogger(marker: "Identity shielded transfer plan")
            DDLog.add(capture, with: .all)
            let fits = planner { _ in self.plan(amount: 1) }
            await fits.request(account: account, amount: .exact(1)).value
            let failing = planner { _ in throw PlatformWalletError.invalidHandle("raw") }
            await failing.request(account: account, amount: .exact(1)).value
            DDLog.flushLog()
            DDLog.remove(capture)
            XCTAssertEqual(capture.texts.count, 3, "outcome, SDK error, outcome: \(capture.texts)")
            XCTAssertTrue(capture.texts.allSatisfy { $0.contains(kind) }, "\(capture.texts)")
            XCTAssertFalse(capture.texts.contains { $0.contains(String(0x4000_0003)) }, "\(capture.texts)")
        }
    }

    // A plan that fails without an SDK error still says why.
    func testEveryFailedPlanWithoutAnSDKErrorLogsItsReason() async {
        let capture = CapturingLogger(marker: "Identity shielded transfer plan")
        DDLog.add(capture, with: .all)
        // The exact plan is refused although the sweep carries the amount.
        let covered = planner { amount in
            if case .exact = amount { throw PlatformWalletError.walletOperation("raw") }
            return self.plan(amount: 9_000, input: 10_000)
        }
        _ = await run(covered, balance: 5_500, .exact(5_000))
        // The exact plan is refused although the free credits cover the amount and its fee.
        _ = await run(covered, balance: 100_000, .exact(5_000))
        // One credit more than the sweep fits.
        let probeFits = planner { amount in
            switch amount {
            case .exact(150_000): throw PlatformWalletError.walletOperation("raw")
            case .exact(let value): return self.plan(amount: value)
            case .sweepAll: return self.plan(amount: 40_000, input: 41_000, notes: 6)
            }
        }
        _ = await run(probeFits, balance: 100_000, .exact(150_000))
        // A refused sweep: over credits above the smallest fee, over no free credits, with no fee estimate.
        let refused = planner { _ in throw PlatformWalletError.walletOperation("raw") }
        _ = await run(refused, balance: 500_000, .sweepAll)
        _ = await run(refused, balance: 0, .sweepAll)
        let refusedNoFee = planner(smallestFee: .some(nil)) { _ in throw PlatformWalletError.walletOperation("raw") }
        _ = await run(refusedNoFee, balance: 500, .sweepAll)
        // Max leaves a rest its notes cannot judge (not read): above the smallest fee, or with no fee estimate.
        let restUnplanned = { (smallestFee: UInt64?) in
            self.planner(smallestFee: .some(smallestFee)) { amount in
                if case .exact = amount { throw PlatformWalletError.walletOperation("raw") }
                return self.plan(amount: 9_000, input: 10_000)
            }
        }
        _ = await run(restUnplanned(1_000), balance: 15_000, .sweepAll)
        _ = await run(restUnplanned(nil), balance: 15_000, .sweepAll)
        // No manager or no wallet runs: the SDK was never asked, so it is no SDK error.
        let noWallet = planner { _ in throw IdentityShieldedTransferPlanner.LiveError.noRunningWallet }
        _ = await run(noWallet, balance: 15_000, .exact(5_000))
        DDLog.flushLog()
        DDLog.remove(capture)
        let reasons = [
            "sweep carries the amount", "plan refused, free credits cover the amount and its fee", "one credit more fits",
            "sweep refused: credits above the smallest fee", "sweep refused: no free credits",
            "sweep refused: fee estimate unavailable",
            "rest not judged: rest above the smallest fee", "rest not judged: fee estimate unavailable",
            "no running wallet",
        ]
        for reason in reasons {
            XCTAssertEqual(capture.texts.filter { $0.contains("failed reason=\(reason)") }.count, 1,
                           "\(reason): \(capture.texts)")
        }
        XCTAssertEqual(capture.texts.filter { $0.contains("failed reason=") }.count, reasons.count,
                       "one line per failure, each with its own reason: \(capture.texts)")
        XCTAssertFalse(capture.texts.contains { $0.contains("raw") }, "\(capture.texts)")
        XCTAssertFalse(capture.texts.contains { $0.contains("SDK error") }, "\(capture.texts)")
    }

    // A fee estimate the SDK cannot give says why; no estimate is nil, never a made-up fee.
    func testAFailedFeeEstimateLogsItsReasonAndGivesNoFee() {
        let capture = CapturingLogger(marker: "Identity shielded transfer plan")
        DDLog.add(capture, with: .all)
        let fee = IdentityShieldedTransferPlanner.liveSmallestFee {
            throw PlatformWalletError.walletOperation("raw platform text")
        }
        DDLog.flushLog()
        DDLog.remove(capture)
        XCTAssertNil(fee)
        let failed = capture.texts.filter { $0.contains("fee estimate failed reason=") }
        XCTAssertTrue(failed.contains { $0.contains("walletOperation") }, "\(capture.texts)")
        XCTAssertFalse(capture.texts.contains { $0.contains("raw") }, "\(capture.texts)")
        XCTAssertEqual(IdentityShieldedTransferPlanner.liveSmallestFee { 4_000 }, 4_000)
    }

    func testAFailedOutcomeCarriesNoErrorText() {
        // `failed` has no payload; the closed set of outcomes cannot hold Platform's text.
        let all: [Outcome] = [
            .failed, .refusedUnmovableRemainder(.notLargerThanFee), .refusedUnmovableRemainder(.splitBelowFee),
            .refusedMissing(1), .refusedEmptySource(missing: 1), .refusedAboveOneTransfer(max: 1),
        ]
        for outcome in all {
            switch outcome {
            case .failed: XCTAssertEqual(String(describing: outcome), "failed")
            case .refusedUnmovableRemainder, .refusedMissing, .refusedEmptySource, .refusedAboveOneTransfer, .fits:
                break
            }
        }
    }

    // MARK: - Answers on their way: planning, stale and cleared answers

    func testALateAnswerForAnOlderAmountNeverReplacesTheNewerOne() async {
        let gate = AsyncStream<Void>.makeStream()
        let started = expectation(description: "first plan started")
        let planner = planner { amount in
            if amount == .exact(1) {
                started.fulfill()
                for await _ in gate.stream { break }
                return self.plan(amount: 1)
            }
            return self.plan(amount: 2)
        }
        let old = planner.request(account: account, amount: .exact(1))
        await fulfillment(of: [started], timeout: 5)
        await planner.request(account: account, amount: .exact(2)).value
        gate.continuation.finish()
        await old.value
        XCTAssertEqual(outcome(planner), fits(plan(amount: 2), stays: .none))
    }

    func testALateRefusalForAnOlderAmountNeverReplacesTheNewerPlan() async {
        let gate = AsyncStream<Void>.makeStream()
        let started = expectation(description: "first plan started")
        let planner = planner { amount in
            if amount == .exact(1) {
                started.fulfill()
                for await _ in gate.stream { break }
                throw PlatformWalletError.invalidHandle("late")
            }
            return self.plan(amount: 2)
        }
        let old = planner.request(account: account, amount: .exact(1))
        await fulfillment(of: [started], timeout: 5)
        await planner.request(account: account, amount: .exact(2)).value
        gate.continuation.finish()
        await old.value
        XCTAssertEqual(outcome(planner), fits(plan(amount: 2), stays: .none))
    }

    /// A request its caller cancelled (a newer amount overtook it) asks the SDK nothing more and reports nothing.
    func testACancelledRequestMakesNoFurtherPlanAndReportsNothing() async {
        let calls = CallLog()
        let running = Box<Task<Void, Never>>()
        // The exact plan is refused, so the planner would go on to plan the sweep; the request is cancelled first.
        let planner = planner(calls: calls) { amount in
            if amount == .exact(5_000) {
                running.value?.cancel()
                throw PlatformWalletError.walletOperation("refused")
            }
            return self.plan(amount: 1_000)
        }
        spendable.credits = 2_000
        let task = planner.request(account: account, amount: .exact(5_000))
        running.value = task
        await task.value
        XCTAssertEqual(calls.amounts, [.exact(5_000)])
        XCTAssertEqual(planner.state, .planning)
        XCTAssertTrue(spendable.asked.isEmpty)
    }

    func testACancelledSweepReadsNothingMore() async {
        let calls = CallLog()
        let running = Box<Task<Void, Never>>()
        let planner = planner(calls: calls) { _ in
            running.value?.cancel()
            return self.plan(amount: 1_000, input: 2_000)
        }
        spendable.credits = 5_000
        let task = planner.request(account: account, amount: .sweepAll)
        running.value = task
        await task.value
        XCTAssertEqual(calls.amounts, [.sweepAll])
        XCTAssertTrue(spendable.asked.isEmpty, "the rest is not read for a cancelled request")
        XCTAssertEqual(planner.state, .planning)
    }

    private final class Box<Value> {
        var value: Value?
    }

    func testClearDropsAnAnswerStillOnItsWay() async {
        let gate = AsyncStream<Void>.makeStream()
        let started = expectation(description: "plan started")
        let planner = planner { _ in
            started.fulfill()
            for await _ in gate.stream { break }
            return self.plan(amount: 1)
        }
        let task = planner.request(account: account, amount: .exact(1))
        await fulfillment(of: [started], timeout: 5)
        planner.clear()
        gate.continuation.finish()
        await task.value
        XCTAssertEqual(planner.state, .idle)
    }

    func testWhileTheSDKAnswersTheStateIsPlanning() async {
        let gate = AsyncStream<Void>.makeStream()
        let started = expectation(description: "plan started")
        let planner = planner { _ in
            started.fulfill()
            for await _ in gate.stream { break }
            return self.plan(amount: 1)
        }
        let task = planner.request(account: account, amount: .exact(1))
        XCTAssertEqual(planner.state, .planning)
        await fulfillment(of: [started], timeout: 5)
        gate.continuation.finish()
        await task.value
    }

    // MARK: - No fee arithmetic in the app

    func testThePlannerFileHoldsNoFeeConstant() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let source = root.appendingPathComponent(
            "DashWallet/Sources/UI/Payments/InternalTransfer/IdentityShieldedTransfer.swift")
        let text = try String(contentsOf: source, encoding: .utf8)
        for constant in ["11414", "114140000", "114_140_000", "0.0011414"] {
            XCTAssertFalse(text.contains(constant), "fee constant \(constant) in the app")
        }
    }
}
