@testable import SwiftDashSDK
import XCTest
@testable import dashpay

@MainActor
final class IdentityShieldedMoveTests: XCTestCase {
    private typealias Coordinator = ShieldedTransferCoordinator
    private typealias CoordinatorError = ShieldedTransferCoordinator.CoordinatorError

    private var plans: [Result<ShieldedSpendPlan, Error>] = []
    private var outcomes: [IdentityShieldedMoveOutcome] = []
    private var moved: [ShieldedSpendPlan] = []
    private var balance: UInt64? = 10_000_000_000

    private lazy var viewModel = IdentityShieldedMoveViewModel(
        balanceCredits: { [unowned self] in balance },
        actions: .init(
            plan: { [unowned self] in try plans.removeFirst().get() },
            move: { [unowned self] plan in
                moved.append(plan)
                return outcomes.removeFirst()
            }))

    // MARK: The sheet

    func testShowsWhatArrivesTheFeeAndWhatStays() async {
        balance = 10_100_000_500
        plans = [.success(plan(amount: 9_830_000_000, fee: 169_999_001))]
        await viewModel.price()
        guard case .review(let review, let changed) = viewModel.phase else { return XCTFail("\(viewModel.phase)") }
        XCTAssertFalse(changed)
        XCTAssertEqual(review.arrivesDuffs, 9_830_000)
        XCTAssertEqual(review.feeDuffs, 170_000, "never less than what is paid")
        XCTAssertEqual(review.staysDuffs, 100_001)
    }

    func testNothingStaysWhenTheMoveTakesAllOrTheBalanceIsNotKnown() {
        let all = plan(amount: 900, fee: 100)
        XCTAssertNil(IdentityShieldedMoveReview(plan: all, balanceCredits: 1_000).staysDuffs)
        XCTAssertNil(IdentityShieldedMoveReview(plan: all, balanceCredits: 1_999).staysDuffs, "less than a duff")
        XCTAssertNil(IdentityShieldedMoveReview(plan: all, balanceCredits: 999).staysDuffs, "an older balance")
        XCTAssertNil(IdentityShieldedMoveReview(plan: all, balanceCredits: nil).staysDuffs)
    }

    func testMovesThePlanThatWasShownOnce() async {
        let shown = plan()
        plans = [.success(shown)]
        outcomes = [.sent]
        await viewModel.move()
        XCTAssertTrue(moved.isEmpty, "nothing was shown yet")
        await viewModel.price()
        await viewModel.move()
        XCTAssertEqual(moved, [shown])
        XCTAssertEqual(viewModel.phase, .sent)
        await viewModel.move()
        XCTAssertEqual(moved.count, 1)
    }

    func testChangedAmountsAreShownAgainBeforeAnotherMove() async {
        let first = plan(amount: 5_000_000), second = plan(amount: 8_000_000)
        plans = [.success(first), .success(second)]
        outcomes = [.planChanged, .sent]
        await viewModel.price()
        await viewModel.move()
        XCTAssertEqual(viewModel.phase, .review(.init(plan: second, balanceCredits: balance), changed: true))
        XCTAssertEqual(moved, [first], "the new amounts wait for the user")
        await viewModel.move()
        XCTAssertEqual(moved, [first, second])
    }

    func testAClosedPINPromptKeepsTheAmounts() async {
        let shown = plan()
        plans = [.success(shown)]
        outcomes = [.cancelled]
        await viewModel.price()
        await viewModel.move()
        XCTAssertEqual(viewModel.phase, .review(.init(plan: shown, balanceCredits: balance), changed: false))
    }

    func testAMoveThatMayHaveGoneOutIsNotOfferedAgain() async {
        plans = [.success(plan())]
        outcomes = [.mayHaveBeenSent("text")]
        await viewModel.price()
        await viewModel.move()
        XCTAssertEqual(viewModel.phase, .mayHaveBeenSent("text"))
        await viewModel.move()
        XCTAssertEqual(moved.count, 1)
    }

    func testARefusalOffersAnotherTryOnlyWhereOneCanHelp() async {
        for maySendAgain in [true, false] {
            plans = [.success(plan())]
            outcomes = [.notSent("text", maySendAgain: maySendAgain)]
            await viewModel.price()
            await viewModel.move()
            XCTAssertEqual(viewModel.phase, .notSent("text", offersRetry: maySendAgain))
        }
    }

    func testAMoveThatCannotBePricedSentNothingAndCanBeTriedAgain() async {
        plans = [.failure(PlatformWalletError.shieldedInsufficientBalance("raw SDK text")), .success(plan())]
        await viewModel.price()
        guard case .notSent(let text, offersRetry: true) = viewModel.phase else { return XCTFail("\(viewModel.phase)") }
        XCTAssertFalse(text.contains("raw SDK text"))
        await viewModel.price()
        guard case .review = viewModel.phase else { return XCTFail("\(viewModel.phase)") }
    }

    // MARK: The move

    private let account: UInt32 = 0x4000_0000
    private let walletId = Data(repeating: 7, count: 32)
    private let recipient = Data(repeating: 3, count: 43)

    func testPlansAllThatTheAccountCanSend() async throws {
        let pool = RecordingPool(fee: 1_000)
        pool.sweepCredits = 5_000_000
        let plan = try await Coordinator.planIdentityAccountMove(account: account, on: pool, walletId: walletId)
        XCTAssertEqual(pool.priced, [.init(kind: .transfer, amount: .sweepAll, coreAddress: nil, coreFeePerByte: nil)])
        XCTAssertEqual(pool.accounts, [account])
        XCTAssertEqual(plan.amount, 5_000_000)
    }

    func testRunsThePlanFromTheIdentitysAccountAfterThePIN() async {
        let pool = RecordingPool(fee: 1_000)
        let plan = plan()
        var askedForPIN = 0
        let outcome = await move(plan, on: pool) {
            XCTAssertTrue(pool.ran.isEmpty)
            askedForPIN += 1
        }
        XCTAssertEqual(outcome, .sent)
        XCTAssertEqual(askedForPIN, 1)
        XCTAssertEqual(pool.ran, [.transfer(raw43: recipient, amount: plan.amount, plan: plan)])
        XCTAssertEqual(pool.accounts, [account])
    }

    func testAnEarlierSpendThatIsStillConfirmingStopsItBeforeThePIN() async {
        let pool = RecordingPool(fee: 1_000)
        for earlier in [ShieldedSpendWaiting.waiting(5), .unknown] {
            let refused = await move(plan(), on: pool, earlierSpend: earlier) { XCTFail("asked for the PIN") }
            guard case .notSent(_, maySendAgain: true) = refused else { return XCTFail("\(refused)") }
        }
        XCTAssertTrue(pool.ran.isEmpty)
    }

    /// The SDK broadcasts a spend also when the store refused its pending row, so the credits it holds count alone.
    func testAnyOneSignOfAnUnsettledSpendMakesTheNextOneWait() {
        func waiting(row: Bool = false, held: UInt64 = 0, reconciling: Bool = false) -> ShieldedSpendWaiting {
            ShieldedTransferCoordinator.spendWaiting(
                hasPendingRow: row, heldCredits: held, isReconciling: reconciling, balance: 5)
        }
        XCTAssertEqual(waiting(), .clear)
        XCTAssertEqual(waiting(held: 1), .waiting(5), "held credits and no row")
        XCTAssertEqual(waiting(row: true), .waiting(5), "a row before the first balance read of a launch")
        XCTAssertEqual(waiting(reconciling: true), .waiting(5))
        XCTAssertEqual(waiting(row: true, held: 1, reconciling: true), .waiting(5))
    }

    func testWithoutThePINNothingIsSent() async {
        let pool = RecordingPool(fee: 1_000)
        let cancelled = await move(plan(), on: pool) { throw DWIdentityAuthorizer.AuthError.cancelled }
        XCTAssertEqual(cancelled, .cancelled)
        let failed = await move(plan(), on: pool) { throw DWIdentityAuthorizer.AuthError.failed }
        XCTAssertEqual(failed, .notSent(CoordinatorError.authFailed.localizedDescription, maySendAgain: true))
        XCTAssertTrue(pool.ran.isEmpty)
    }

    func testOnlyAProvenRefusalIsCalledNotSent() {
        XCTAssertEqual(Coordinator.identityAccountMoveOutcome(of: PlatformWalletError.shieldedPlanChanged("x")), .planChanged)
        XCTAssertEqual(
            Coordinator.identityAccountMoveOutcome(of: PlatformWalletError.shieldedSpendUnconfirmed("x")),
            .mayHaveBeenSent(PossibleSendText.message))
        XCTAssertEqual(
            Coordinator.identityAccountMoveOutcome(of: PlatformWalletError.unknown("no class")),
            .mayHaveBeenSent(PossibleSendText.message))
        for isRetryable in [true, false] {
            let error = PlatformWalletError.shieldedNoRecordedAnchor(
                "x", payment: PlatformPaymentClass(delivery: .notSent, isRetryable: isRetryable))
            guard case .notSent(_, maySendAgain: isRetryable) = Coordinator.identityAccountMoveOutcome(of: error)
            else { return XCTFail("\(Coordinator.identityAccountMoveOutcome(of: error))") }
        }
    }

    private func move(
        _ plan: ShieldedSpendPlan, on pool: RecordingPool,
        earlierSpend: ShieldedSpendWaiting = .clear, authorize: () async throws -> Void
    ) async -> IdentityShieldedMoveOutcome {
        let warmup = ShieldedProverWarmup(backend: ReadyProver(), conditions: { .init(isLowPowerModeEnabled: false, isInForeground: true) }, log: { _ in })
        return await Coordinator.performIdentityAccountMove(
            account: account, plan: plan, on: pool, walletId: walletId, recipientRaw43: recipient,
            earlierSpend: earlierSpend, timing: warmup.beginProofOperation(.shieldedToShielded), authorize: authorize)
    }

    private struct ReadyProver: ShieldedProverBackend {
        let isReady = true
        func prepare() async -> Bool { true }
    }

    private func plan(amount: UInt64 = 5_000_000, fee: UInt64 = 1_000) -> ShieldedSpendPlan {
        ShieldedSpendPlan(
            kind: .transfer, coreFeePerByte: 0, amount: amount, recipientAmount: amount, fee: fee,
            totalInput: amount + fee, totalDebited: amount + fee, noteCount: 1, digest: Data(repeating: 1, count: 32),
            nullifiers: [Data(repeating: 1, count: 32)])
    }
}
