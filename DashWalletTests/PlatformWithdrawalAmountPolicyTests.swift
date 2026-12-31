import Foundation
import XCTest
@testable import dashpay

/// Platform → Core amount screen: the limits, the refusal reason and the
/// Continue gate all come from the SDK's answer for the amount on screen.
@MainActor
final class PlatformWithdrawalAmountPolicyTests: XCTestCase {
    private let unavailable = "unavailable"
    private enum Failure: Error { case preflight }

    private func accepted(_ amount: UInt64, fee: UInt64 = 1_240_000) -> PlatformWithdrawalAmountCheck {
        PlatformWithdrawalAmountCheck(
            amountCredits: amount, canWithdraw: true, estimatedFeeCredits: fee, reason: nil,
            minWithdrawableCredits: 190_000, maxWithdrawableCredits: 799_998_760_000)
    }

    private func refused(
        _ amount: UInt64,
        reason: String? = "refused by the wallet",
        min: UInt64? = nil,
        max: UInt64? = nil
    ) -> PlatformWithdrawalAmountCheck {
        PlatformWithdrawalAmountCheck(
            amountCredits: amount, canWithdraw: false, estimatedFeeCredits: 0, reason: reason,
            minWithdrawableCredits: min, maxWithdrawableCredits: max)
    }

    private func message(
        _ requested: UInt64,
        _ state: PlatformWithdrawalAmountCheckState,
        localShortfall: String? = nil
    ) -> String? {
        PlatformWithdrawalAmountPolicy.validationMessage(
            requestedCredits: requested, state: state,
            localShortfallMessage: localShortfall, unavailableMessage: unavailable)
    }

    // MARK: Continue gate

    /// 4, 3 and 1 DASH on three addresses: 5 DASH is more than any one address
    /// holds. The app has no cap of its own, so the SDK's yes is enough.
    func testAmountAboveTheLargestAddressSubmitsWhenTheSDKAcceptsIt() {
        let fiveDash: UInt64 = 500_000_000_000
        XCTAssertTrue(PlatformWithdrawalAmountPolicy.canSubmit(
            requestedCredits: fiveDash, state: .resolved(accepted(fiveDash))))
    }

    func testOnlyAPositiveAnswerForTheAmountOnScreenSubmits() {
        let amount: UInt64 = 100_000_000
        let policy = PlatformWithdrawalAmountPolicy.self
        XCTAssertFalse(policy.canSubmit(requestedCredits: amount, state: .idle))
        XCTAssertFalse(policy.canSubmit(requestedCredits: amount, state: .checking(amountCredits: amount)))
        XCTAssertFalse(policy.canSubmit(requestedCredits: amount, state: .failed(amountCredits: amount)))
        XCTAssertFalse(policy.canSubmit(requestedCredits: amount, state: .resolved(refused(amount))))
        // An answer about an earlier amount says nothing about this one.
        XCTAssertFalse(policy.canSubmit(requestedCredits: amount, state: .resolved(accepted(amount + 1000))))
        XCTAssertFalse(policy.canSubmit(requestedCredits: 0, state: .resolved(accepted(0))))
    }

    func testFeeIsTheSDKsFigureForTheAmountOnScreen() {
        let amount: UInt64 = 100_000_000
        let policy = PlatformWithdrawalAmountPolicy.self
        XCTAssertEqual(
            policy.feeCredits(requestedCredits: amount, state: .resolved(accepted(amount, fee: 77))), 77)
        XCTAssertNil(policy.feeCredits(requestedCredits: amount, state: .resolved(accepted(amount + 1000))))
        XCTAssertNil(policy.feeCredits(requestedCredits: amount, state: .resolved(refused(amount))))
        XCTAssertNil(policy.feeCredits(requestedCredits: amount, state: .checking(amountCredits: amount)))
    }

    // MARK: Message under the amount

    func testQuietWhileCheckingAndWhenAccepted() {
        let amount: UInt64 = 100_000_000
        XCTAssertNil(message(amount, .idle))
        XCTAssertNil(message(amount, .checking(amountCredits: amount)))
        XCTAssertNil(message(amount, .resolved(accepted(amount))))
    }

    func testAmountAboveTheSDKMaximumNamesThatMaximumRoundedDown() throws {
        let maximum: UInt64 = 799_998_760_999
        let requested: UInt64 = 800_000_000_000
        let text = try XCTUnwrap(message(requested, .resolved(refused(requested, min: 190_000, max: maximum))))
        let shown = UInt64(799_998_760).formattedDashAmountWithoutCurrencySymbol
        XCTAssertTrue(text.contains(shown), text)
        XCTAssertFalse(text.contains("refused by the wallet"))
    }

    func testAmountBelowTheSDKMinimumNamesThatMinimumRoundedUp() throws {
        let minimum: UInt64 = 190_001
        let requested: UInt64 = 100_000
        let text = try XCTUnwrap(message(requested, .resolved(refused(requested, min: minimum, max: 5_000_000))))
        XCTAssertTrue(text.contains(UInt64(191).formattedDashAmountWithoutCurrencySymbol), text)
    }

    /// The SDK reports no range when it could not tell (the balances could
    /// not be read, or no withdrawal can be funded): its reason is shown.
    func testRefusalWithoutLimitsShowsTheSDKReason() {
        let amount: UInt64 = 100_000_000
        XCTAssertEqual(
            message(amount, .resolved(refused(amount, reason: "Cannot reserve the withdrawal fee"))),
            "Cannot reserve the withdrawal fee")
    }

    /// Inside the range and still refused: the limits do not explain it.
    /// The preflight answers beside an unsettled payment with the text of the
    /// SDK's error, which names that payment.
    func testARefusalBesideAnUnsettledPaymentIsWordedByTheApp() {
        let id = String(repeating: "ab", count: 16)
        let reason = "an earlier operation (\(id)) is still in progress"

        XCTAssertEqual(
            PlatformWithdrawalAmountCheck.shownReason(reason, operationIds: ["0011", id]),
            NotSentReason.earlierPaymentPending.localizedMessage)
    }

    func testAReasonThatNamesNoOperationOfTheWalletIsTheSDKs() {
        let reason = "Cannot reserve the withdrawal fee"

        XCTAssertEqual(
            PlatformWithdrawalAmountCheck.shownReason(reason, operationIds: [String(repeating: "ab", count: 16)]), reason)
        XCTAssertEqual(PlatformWithdrawalAmountCheck.shownReason(reason, operationIds: []), reason)
        XCTAssertNil(PlatformWithdrawalAmountCheck.shownReason(nil, operationIds: ["ab"]))
    }

    func testRefusalInsideTheRangeShowsTheSDKReason() {
        let amount: UInt64 = 100_000_000
        XCTAssertEqual(
            message(amount, .resolved(refused(amount, reason: "each must give more", min: 190_000, max: 500_000_000))),
            "each must give more")
    }

    func testRefusalWithoutAReasonStillSaysSomething() throws {
        let amount: UInt64 = 100_000_000
        let text = try XCTUnwrap(message(amount, .resolved(refused(amount, reason: nil))))
        XCTAssertFalse(text.isEmpty)
    }

    func testFailedCheckIsNamedAndAStaleAnswerIsNot() {
        let amount: UInt64 = 100_000_000
        XCTAssertEqual(message(amount, .failed(amountCredits: amount)), unavailable)
        XCTAssertNil(message(amount, .failed(amountCredits: amount + 1000)))
        XCTAssertNil(message(amount, .resolved(refused(amount + 1000))))
    }

    /// The balance held by the app can be behind the chain. The SDK reads the
    /// chain, so its yes or its refusal is shown, not the local shortfall.
    func testSDKVerdictWinsOverTheLocalBalance() {
        let amount: UInt64 = 500_000_000_000
        XCTAssertNil(message(amount, .resolved(accepted(amount)), localShortfall: "local"))
        XCTAssertNil(message(amount, .checking(amountCredits: amount), localShortfall: "local"))
        XCTAssertEqual(
            message(amount, .resolved(refused(amount, reason: "from the SDK")), localShortfall: "local"),
            "from the SDK")
    }

    /// No answer at all (an empty balance makes the preflight throw): the
    /// local shortfall explains it where there is one.
    func testFailedCheckFallsBackToTheLocalShortfall() {
        let amount: UInt64 = 100_000_000
        XCTAssertEqual(message(amount, .failed(amountCredits: amount), localShortfall: "local"), "local")
        XCTAssertNil(message(amount, .failed(amountCredits: amount + 1000), localShortfall: "local"))
    }

    /// A balance read that timed out comes back as a refusal, not a failure.
    func testMaxAsksAgainAfterAnyAnswerThatIsNotAYes() {
        let amount: UInt64 = 100_000_000
        let policy = PlatformWithdrawalAmountPolicy.self
        XCTAssertTrue(policy.shouldRecheckOnMax(state: .failed(amountCredits: amount)))
        XCTAssertTrue(policy.shouldRecheckOnMax(state: .resolved(refused(amount, reason: "timed out"))))
        XCTAssertFalse(policy.shouldRecheckOnMax(state: .resolved(accepted(amount))))
        XCTAssertFalse(policy.shouldRecheckOnMax(state: .checking(amountCredits: amount)))
        XCTAssertFalse(policy.shouldRecheckOnMax(state: .idle))
    }

    /// Max asks the amount planner about one credit, below every minimum: the
    /// SDK answers with the range, whose maximum does not depend on the amount.
    func testMaxComesFromTheMaximumTheSDKReported() {
        let policy = PlatformWithdrawalAmountPolicy.self
        XCTAssertEqual(policy.maxProbeCredits, 1)
        XCTAssertEqual(
            policy.latestMaximumDuffs(probe: .answered(accepted(800_000_000_000)), amountState: .idle),
            799_998_760)
        XCTAssertEqual(
            policy.latestMaximumDuffs(
                probe: .answered(refused(800_000_000_000, min: 190_000, max: 500_000_000_999)),
                amountState: .idle),
            500_000_000)
        // No maximum reported (nothing can be withdrawn, or the balances
        // could not be read) and no answer yet: both unknown, never zero.
        XCTAssertNil(policy.latestMaximumDuffs(probe: .answered(refused(800_000_000_000)), amountState: .idle))
        XCTAssertNil(policy.latestMaximumDuffs(probe: .asking, amountState: .idle))
        XCTAssertNil(policy.latestMaximumDuffs(probe: .failed, amountState: .idle))
        XCTAssertNil(
            policy.latestMaximumDuffs(probe: .answered(refused(1, min: 190_000, max: 999)), amountState: .idle))
    }

    /// The probe timed out when the screen opened; the check of a typed
    /// amount then named the range. Max fills that maximum and does not
    /// reset the field. An answer for the amount on screen also beats an
    /// older probe.
    func testMaxUsesTheRangeFromTheCheckOfTheAmountOnScreen() {
        let policy = PlatformWithdrawalAmountPolicy.self
        let typed: UInt64 = 900_000_000_000
        let range = PlatformWithdrawalAmountCheckState.resolved(
            refused(typed, min: 190_000, max: 500_000_000_000))
        XCTAssertEqual(
            policy.latestMaximumDuffs(probe: .answered(refused(typed, reason: "timed out")), amountState: range),
            500_000_000)
        XCTAssertEqual(policy.latestMaximumDuffs(probe: .failed, amountState: range), 500_000_000)
        XCTAssertEqual(
            policy.latestMaximumDuffs(probe: .answered(accepted(typed)), amountState: range), 500_000_000)
        // An amount check without a range leaves the probe's maximum standing.
        XCTAssertEqual(
            policy.latestMaximumDuffs(
                probe: .answered(accepted(typed)),
                amountState: .resolved(refused(typed, reason: "timed out"))),
            799_998_760)
    }

    /// Max with nothing to fill says why: still asking, the call failed, or
    /// the SDK's own reason.
    func testMaxWithoutAnAmountSaysWhy() {
        let policy = PlatformWithdrawalAmountPolicy.self
        func notice(_ probe: PlatformWithdrawalMaxProbe) -> String {
            policy.maxUnavailableNotice(probe: probe, noReasonMessage: "fallback", unavailableMessage: "failed")
        }
        XCTAssertEqual(
            notice(.answered(refused(1, reason: "Cannot reserve the withdrawal fee"))),
            "Cannot reserve the withdrawal fee")
        XCTAssertEqual(notice(.answered(refused(1, reason: nil))), "fallback")
        XCTAssertEqual(notice(.failed), "failed")
        XCTAssertEqual(notice(.asking), notice(.idle))
        XCTAssertFalse(notice(.asking).isEmpty)
        XCTAssertFalse(["fallback", "failed"].contains(notice(.asking)))
    }

    /// Max said "could not check" or "still calculating"; the answers that
    /// arrive afterwards must not leave that line standing over them.
    func testTheLineMaxLeftFollowsTheAnswersThatArriveLater() {
        let policy = PlatformWithdrawalAmountPolicy.self
        let amount: UInt64 = 100_000_000
        func afterProbe(_ probe: PlatformWithdrawalMaxProbe, _ state: PlatformWithdrawalAmountCheckState) -> String? {
            policy.maxNoticeAfterProbe(
                probe: probe, amountState: state, noReasonMessage: "fallback", unavailableMessage: "failed")
        }
        // The lookup came back with a maximum: nothing left to explain.
        XCTAssertNil(afterProbe(.answered(accepted(amount)), .idle))
        // It came back without one, or failed again: the line says so now.
        XCTAssertEqual(afterProbe(.answered(refused(amount, reason: "no funds")), .idle), "no funds")
        XCTAssertEqual(afterProbe(.failed, .checking(amountCredits: amount)), "failed")
        // The lookup failed but the amount check has since named a range.
        XCTAssertNil(afterProbe(.failed, .resolved(refused(amount, min: 190_000, max: 50_000_000))))

        // The retry approved or refused the amount: its own line takes over.
        XCTAssertTrue(policy.amountAnswerClearsMaxNotice(state: .resolved(accepted(amount))))
        XCTAssertTrue(policy.amountAnswerClearsMaxNotice(state: .resolved(refused(amount))))
        XCTAssertTrue(policy.amountAnswerClearsMaxNotice(state: .failed(amountCredits: amount)))
        // The retry Max itself started is still running: the line stays.
        XCTAssertFalse(policy.amountAnswerClearsMaxNotice(state: .checking(amountCredits: amount)))
        XCTAssertFalse(policy.amountAnswerClearsMaxNotice(state: .idle))
    }

    /// The transition fee is paid on top of the amount, from the same balance.
    func testTotalIsTheAmountPlusTheFeeRoundedUpToADuff() {
        let policy = PlatformWithdrawalAmountPolicy.self
        XCTAssertEqual(policy.totalDuffs(amountDuffs: 500_000_000, feeCredits: 1_240_000), 500_001_240)
        XCTAssertEqual(policy.totalDuffs(amountDuffs: 500_000_000, feeCredits: 1_240_001), 500_001_241)
        XCTAssertEqual(policy.totalDuffs(amountDuffs: 500_000_000, feeCredits: 0), 500_000_000)
        XCTAssertNil(policy.totalDuffs(amountDuffs: .max, feeCredits: 1_000))
    }

    func testDuffRounding() {
        XCTAssertEqual(PlatformWithdrawalAmountPolicy.maximumDuffs(1_999), 1)
        XCTAssertEqual(PlatformWithdrawalAmountPolicy.minimumDuffs(1_000), 1)
        XCTAssertEqual(PlatformWithdrawalAmountPolicy.minimumDuffs(1_001), 2)
    }

    // MARK: Checker

    private final class Recorder {
        var asked: [UInt64] = []
        var states: [PlatformWithdrawalAmountCheckState] = []
        var onSettled: (() -> Void)?
        var fail = false
    }

    private func makeChecker(_ recorder: Recorder) -> PlatformWithdrawalAmountChecker {
        PlatformWithdrawalAmountChecker(
            debounce: .milliseconds(20),
            preflight: { [self] request in
                let amount = request.amountCredits
                recorder.asked.append(amount)
                if recorder.fail { throw Failure.preflight }
                return self.accepted(amount)
            },
            onChange: { state in
                recorder.states.append(state)
                switch state {
                case .resolved, .failed: recorder.onSettled?()
                case .idle, .checking: break
                }
            })
    }

    private func settle(_ recorder: Recorder, _ action: () -> Void) async {
        let settled = expectation(description: "settled")
        recorder.onSettled = { settled.fulfill() }
        action()
        await fulfillment(of: [settled], timeout: 5)
        recorder.onSettled = nil
    }

    func testOnlyTheLastTypedAmountIsAsked() async {
        let recorder = Recorder()
        let checker = makeChecker(recorder)
        await settle(recorder) {
            checker.update(.init(amountCredits: 1_000, balanceCredits: 9_000))
            checker.update(.init(amountCredits: 2_000, balanceCredits: 9_000))
        }
        XCTAssertEqual(recorder.asked, [2_000])
        XCTAssertEqual(recorder.states, [
            .checking(amountCredits: 1_000),
            .checking(amountCredits: 2_000),
            .resolved(accepted(2_000)),
        ])
    }

    func testUnchangedRequestIsNotAskedAgainButAChangedBalanceIs() async {
        let recorder = Recorder()
        let checker = makeChecker(recorder)
        await settle(recorder) { checker.update(.init(amountCredits: 1_000, balanceCredits: 9_000)) }
        checker.update(.init(amountCredits: 1_000, balanceCredits: 9_000))
        XCTAssertEqual(recorder.states.count, 2)
        await settle(recorder) { checker.update(.init(amountCredits: 1_000, balanceCredits: 8_000)) }
        XCTAssertEqual(recorder.asked, [1_000, 1_000])
    }

    func testNothingToCheckGoesIdleAndDropsTheRunningCheck() async throws {
        let recorder = Recorder()
        let checker = makeChecker(recorder)
        checker.update(.init(amountCredits: 1_000, balanceCredits: 9_000))
        checker.update(nil)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(recorder.asked, [])
        XCTAssertEqual(recorder.states, [.checking(amountCredits: 1_000), .idle])
    }

    /// After a wallet change the same amount and balance are asked again.
    func testResetForgetsTheAnswerSoTheSameRequestIsAskedAgain() async {
        let recorder = Recorder()
        let checker = makeChecker(recorder)
        let request = PlatformWithdrawalAmountChecker.Request(amountCredits: 1_000, balanceCredits: 9_000)
        await settle(recorder) { checker.update(request) }
        checker.reset()
        XCTAssertEqual(recorder.states.last, .idle)
        await settle(recorder) { checker.update(request) }
        XCTAssertEqual(recorder.asked, [1_000, 1_000])
    }

    /// The SDK call cannot be cancelled once started. A new amount waits for
    /// it instead of running beside it, and its answer is dropped.
    func testOnlyOneCallRunsAtATime() async {
        var asked: [UInt64] = []
        var running = 0
        var mostRunning = 0
        var release: CheckedContinuation<Void, Never>?
        let firstStarted = expectation(description: "first call started")
        let settled = expectation(description: "settled")
        var states: [PlatformWithdrawalAmountCheckState] = []
        let checker = PlatformWithdrawalAmountChecker(
            debounce: .milliseconds(10),
            preflight: { [self] request in
                let amount = request.amountCredits
                asked.append(amount)
                running += 1
                mostRunning = max(mostRunning, running)
                if amount == 1_000 {
                    firstStarted.fulfill()
                    await withCheckedContinuation { release = $0 }
                }
                running -= 1
                return self.accepted(amount)
            },
            onChange: { state in
                states.append(state)
                if case .resolved = state { settled.fulfill() }
            })
        checker.update(.init(amountCredits: 1_000, balanceCredits: 9_000))
        await fulfillment(of: [firstStarted], timeout: 5)
        checker.update(.init(amountCredits: 2_000, balanceCredits: 9_000))
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(asked, [1_000], "the second call must wait for the first")
        release?.resume()
        await fulfillment(of: [settled], timeout: 5)
        XCTAssertEqual(asked, [1_000, 2_000])
        XCTAssertEqual(mostRunning, 1)
        XCTAssertEqual(states.last, .resolved(accepted(2_000)))
        XCTAssertFalse(states.contains(.resolved(accepted(1_000))))
    }

    func testThrownPreflightFailsAndRetryAsksAgain() async {
        let recorder = Recorder()
        recorder.fail = true
        let checker = makeChecker(recorder)
        await settle(recorder) { checker.update(.init(amountCredits: 1_000, balanceCredits: 9_000)) }
        XCTAssertEqual(recorder.states.last, .failed(amountCredits: 1_000))
        recorder.fail = false
        await settle(recorder) { checker.retry() }
        XCTAssertEqual(recorder.asked, [1_000, 1_000])
        XCTAssertEqual(recorder.states.last, .resolved(accepted(1_000)))
    }

    // MARK: - A transfer to another Platform address

    private func transfer(
        _ amount: UInt64, canTransfer: Bool, reserve: UInt64 = 0, reason: String? = nil, max: UInt64? = nil
    ) -> PlatformWithdrawalAmountCheck {
        PlatformWithdrawalAmountCheck(
            transferCredits: amount, canTransfer: canTransfer, feeReserveCredits: reserve,
            reason: reason, maxSendableCredits: max)
    }

    /// The fee shown is the SDK's reserve, and the transfer is held to it.
    func testATransferIsHeldToTheReserveTheSDKReported() {
        let state = PlatformWithdrawalAmountCheckState.resolved(
            transfer(5_000_000, canTransfer: true, reserve: 337_000_000, max: 9_000_000))
        XCTAssertTrue(PlatformWithdrawalAmountPolicy.canSubmit(requestedCredits: 5_000_000, state: state))
        XCTAssertEqual(
            PlatformWithdrawalAmountPolicy.feeLimitCredits(requestedCredits: 5_000_000, state: state), 337_000_000)
        XCTAssertEqual(
            PlatformWithdrawalAmountPolicy.shownFeeCredits(feeLimitCredits: 337_000_000, subject: .transfer),
            337_000_000)
        // An answer about another amount is no limit for this one.
        XCTAssertNil(PlatformWithdrawalAmountPolicy.feeLimitCredits(requestedCredits: 5_000_001, state: state))
    }

    func testARefusedTransferHasNoFeeLimit() {
        let check = transfer(5_000_000, canTransfer: false, reserve: 337_000_000, reason: "no", max: 1_000_000)
        XCTAssertNil(check.feeLimitCredits)
        XCTAssertEqual(check.estimatedFeeCredits, 0)
        XCTAssertNil(PlatformWithdrawalAmountPolicy.feeLimitCredits(
            requestedCredits: 5_000_000, state: .resolved(check)))
        XCTAssertFalse(PlatformWithdrawalAmountPolicy.canSubmit(
            requestedCredits: 5_000_000, state: .resolved(check)))
    }

    /// A withdrawal's limit is the transition fee alone; the Core fee is
    /// shown with it and is not part of the limit.
    func testAWithdrawalIsHeldToTheTransitionFeeAndShowsTheCoreFeeWithIt() {
        let check = PlatformWithdrawalAmountCheck(
            recipientCredits: 100_000_000, canWithdraw: true, transitionFeeCredits: 1_240_000, reason: nil,
            grossMinWithdrawableCredits: nil, grossMaxWithdrawableCredits: nil)
        XCTAssertEqual(check.feeLimitCredits, 1_240_000)
        XCTAssertEqual(
            PlatformWithdrawalAmountPolicy.shownFeeCredits(feeLimitCredits: 1_240_000, subject: .withdrawal),
            check.estimatedFeeCredits)
        XCTAssertNil(PlatformWithdrawalAmountPolicy.shownFeeCredits(feeLimitCredits: .max, subject: .withdrawal))
    }

    func testAnAmountAboveWhatATransferCanCarryNamesTheMostThatCanBeSent() throws {
        let state = PlatformWithdrawalAmountCheckState.resolved(
            transfer(9_000_000_000, canTransfer: false, reason: "above the balance", max: 4_000_000_999))
        let text = try XCTUnwrap(PlatformWithdrawalAmountPolicy.validationMessage(
            requestedCredits: 9_000_000_000, state: state,
            localShortfallMessage: nil, unavailableMessage: unavailable, subject: .transfer))
        XCTAssertTrue(text.contains(UInt64(4_000_000).formattedDashAmountWithoutCurrencySymbol), text)
        let withdrawal = try XCTUnwrap(PlatformWithdrawalAmountPolicy.validationMessage(
            requestedCredits: 9_000_000_000, state: state,
            localShortfallMessage: nil, unavailableMessage: unavailable))
        XCTAssertNotEqual(text, withdrawal)
    }

    /// Max of a transfer fills the SDK's `maxSendable`, in whole duffs, from
    /// the probe that named the whole balance.
    func testMaxOfATransferIsTheMostTheSDKCanSend() {
        let probe = PlatformWithdrawalMaxProbe.answered(
            transfer(10_000_000_000, canTransfer: false, reason: "fee on top", max: 9_662_768_250))
        XCTAssertEqual(
            PlatformWithdrawalAmountPolicy.latestMaximumDuffs(probe: probe, amountState: .idle), 9_662_768)
        // Without a maximum the SDK's reason is the line under the amount.
        let unknown = PlatformWithdrawalMaxProbe.answered(
            transfer(10_000_000_000, canTransfer: false, reason: "balances not read", max: nil))
        XCTAssertNil(PlatformWithdrawalAmountPolicy.latestMaximumDuffs(probe: unknown, amountState: .idle))
        XCTAssertEqual(
            PlatformWithdrawalAmountPolicy.maxUnavailableNotice(
                probe: unknown, noReasonMessage: "fallback", unavailableMessage: unavailable, subject: .transfer),
            "balances not read")
    }

    /// The answer about one destination does not stand for another.
    func testTheCheckerAsksAgainWhenTheTransferDestinationChanges() async {
        let recorder = Recorder()
        var destinations: [String?] = []
        let checker = PlatformWithdrawalAmountChecker(
            debounce: .milliseconds(10),
            preflight: { [self] request in
                destinations.append(request.transferDestination)
                return self.transfer(request.amountCredits, canTransfer: true, reserve: 1)
            },
            onChange: { state in
                if case .resolved = state { recorder.onSettled?() }
            })
        for destination in ["first", "second"] {
            let settled = expectation(description: destination)
            recorder.onSettled = { settled.fulfill() }
            checker.update(.init(amountCredits: 1_000, balanceCredits: 5_000, transferDestination: destination))
            await fulfillment(of: [settled], timeout: 2)
        }
        XCTAssertEqual(destinations, ["first", "second"])
    }
}
