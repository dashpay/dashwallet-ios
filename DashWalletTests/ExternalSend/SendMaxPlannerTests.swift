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
import SwiftDashSDK
import XCTest

/// The Send screen's per-route Max (`LiveSendMaxPlanner`): only the edges are faked (the Core read, the fee estimate,
/// the Platform funding checks and addresses); the planner and the policies it sizes the Max with are the real ones.
@MainActor
final class SendMaxPlannerTests: XCTestCase {
    private let oneDash: UInt64 = 100_000_000

    // MARK: - Fakes

    /// The Core balance the Core read reports, by source.
    private final class FakeBalances {
        var table: [SendSource: UInt64] = [:]
    }

    @MainActor
    private final class FakeEstimator: SendFeeEstimating {
        var results: [SendRoute: SendFeeEstimate] = [:]
        private(set) var calls: [(route: SendRoute, amount: UInt64)] = []

        func estimate(route: SendRoute, amount: UInt64) async -> SendFeeEstimate {
            calls.append((route, amount))
            return results[route] ?? .fee(1_000)
        }
    }

    private final class FakeFundingCandidates: PlatformFundingCandidatesReading {
        /// nil: the addresses cannot be read.
        var candidates: [PlatformPaymentIdentityFundingPolicy.Candidate]? = []

        func fundingCandidates() async -> [PlatformPaymentIdentityFundingPolicy.Candidate]? {
            candidates
        }
    }

    private let balances = FakeBalances()
    private let estimator = FakeEstimator()
    private let fundingCandidates = FakeFundingCandidates()
    private lazy var platformFunding = FakePlatformSendFunding(candidates: fundingCandidates)

    /// The Platform funding checks the executor makes; the live planner must ask the same ones.
    private final class FakePlatformSendFunding: PlatformSendFundingChecking {
        var withdrawal: SendFundingCheck = .fundable
        var transfer: SendFundingCheck = .fundable
        /// nil: answered from the addresses, as `LivePlatformSendFunding` does.
        var identity: SendFundingCheck?
        private let candidates: FakeFundingCandidates
        /// The SDK's Platform to Platform maximum; nil reads as a lookup that threw.
        var transferableMax: UInt64?
        /// The destinations and duffs a transfer was preflighted for, in order.
        private(set) var transferRequests: [String] = []
        private(set) var withdrawalAmounts: [UInt64] = []

        init(candidates: FakeFundingCandidates) {
            self.candidates = candidates
        }

        func withdrawalCheck(amountCredits: UInt64) async -> PlatformWithdrawalAmountCheck? {
            withdrawalAmounts.append(amountCredits / 1000)
            switch withdrawal {
            case .withdrawal(let check): return check
            case .notChecked, .fundable: return .answer(amountCredits, canWithdraw: true)
            case .notFundable, .aboveShieldedCeiling: return .answer(amountCredits, canWithdraw: false)
            case .unknown, .earlierPaymentPending: return nil
            }
        }
        /// The SDK's Platform to Core maximum; nil reads as unreadable.
        var withdrawableMax: UInt64?
        func withdrawalMaxProbe() async -> PlatformWithdrawalMaxProbe {
            withdrawableMax.map { .answered(.answer($0 * 1000, canWithdraw: true, maxCredits: $0 * 1000)) } ?? .failed
        }
        func transferCheck(destination: String, amountCredits: UInt64) async -> PlatformWithdrawalAmountCheck? {
            transferRequests.append("\(destination) \(amountCredits / 1000)")
            switch transfer {
            case .withdrawal(let check): return check
            case .notChecked, .fundable: return .answer(amountCredits, canWithdraw: true)
            case .notFundable, .aboveShieldedCeiling: return .answer(amountCredits, canWithdraw: false)
            case .unknown, .earlierPaymentPending: return nil
            }
        }
        func transferMaxProbe(destination: String) async -> PlatformWithdrawalMaxProbe {
            transferableMax.map { .answered(.answer($0 * 1000, canWithdraw: true, maxCredits: $0 * 1000)) } ?? .failed
        }
        func canFundIdentity(amountDuffs: UInt64) async -> SendFundingCheck {
            if let identity { return identity }
            guard let list = candidates.candidates else { return .unknown }
            return PlatformPaymentIdentityFundingPolicy.canFund(candidates: list, fundingDuffs: amountDuffs)
                ? .fundable : .notFundable
        }

        /// The SDK's shield preflight; nil reads as a preflight that threw. By default it can shield 10 DASH.
        var capacity: PlatformShieldCapacity? = .init(
            canShield: true, accountBalanceCredits: 1_000_000_000_000, usableBalanceCredits: 1_000_000_000_000,
            feeReserveCredits: 0, maxShieldableCredits: 1_000_000_000_000)
        private(set) var limitReads = 0
        func shieldCapacity() async -> PlatformShieldCapacity? {
            limitReads += 1
            return capacity
        }
        /// The most one Shielded transition can carry, in credits; nil while the notes cannot price one.
        var shieldedCeiling: UInt64?
        func shieldedSpendCeiling(feeKind: PlatformWalletManager.ShieldedFeeKind) async -> UInt64? {
            limitReads += 1
            return shieldedCeiling
        }
        /// What the app's records say of earlier Shielded spends.
        var spendWaiting = ShieldedSpendWaiting.clear
        func shieldedSpendWaiting() async -> ShieldedSpendWaiting { spendWaiting }
    }

    /// Stands for `shieldedPlanSpend`'s sweep: `answer` for every plan, recording the route and amount asked.
    private final class FakeShieldedPlans: ShieldedSpendPlanning {
        var answer: Result<PlannedShieldedSpend, Error> = .failure(LiveShieldedSpendPlanner.PlanUnavailable())
        private(set) var calls: [(route: SendRoute, amount: ShieldedSpendAmount)] = []
        /// The withdrawal destination each plan was asked for, in order.
        private(set) var coreAddresses: [String?] = []

        func plan(route: SendRoute, amount: ShieldedSpendAmount, toCoreAddress: String?) async throws
            -> PlannedShieldedSpend {
            calls.append((route, amount))
            coreAddresses.append(toCoreAddress)
            return try answer.get()
        }
    }

    private let shieldedPlans = FakeShieldedPlans()
    /// Whether an earlier spend still confirms, as the app's records say.
    private var shieldedWaiting = ShieldedSpendWaiting.clear

    private func livePlanner() -> LiveSendMaxPlanner {
        LiveSendMaxPlanner(fees: estimator, coreRead: coreRead, fundingCandidates: fundingCandidates,
                           platformFunding: platformFunding, shieldedPlans: shieldedPlans,
                           shieldedSpendWaiting: { [unowned self] in shieldedWaiting },
                           pooledCoins: { [balances] in balances.table[.core].map { .init(finalValues: [$0], allValues: [$0]) } })
    }

    private static func planned(_ credits: UInt64, fee: UInt64 = 1) -> PlannedShieldedSpend {
        PlannedShieldedSpend(amountCredits: credits, recipientCredits: credits, feeCredits: fee,
                             totalDebitedCredits: credits + fee, digest: Data([0x01]))
    }

    /// The Core read the live planner gets: the fake balances' Core figure, and a fixed zero reason.
    private var coreRead: @MainActor () -> CoreMaxRead {
        { [balances] in CoreMaxRead(feeAwareMax: 0, spendable: balances.table[.core], zeroReason: "core zero") }
    }


    private func address(_ firstByte: UInt8, credits: UInt64) -> PlatformPaymentIdentityFundingPolicy.Candidate {
        PlatformPaymentIdentityFundingPolicy.Candidate(
            addressType: 0, hash: Data([firstByte] + Array(repeating: 0, count: 19)), balance: credits)
    }

    // MARK: - LiveSendMaxPlanner: the balance less the fee on the routes without a planner of their own

    func testTheLivePlannerFillsTheBalanceLessTheFeeOnTheRouteWithoutAPlanner() async {
        balances.table = [.core: 5_000_000, .shielded: 3_000_000, .platform: 2_000_000]
        estimator.results = [.coreToIdentity: .fee(2_250, assetLockMinerFee: 2_250)]
        let live = livePlanner()
        let coreToIdentity = await live.maxPlan(route: .coreToIdentity).plan?.duffs
        // One final coin: the lock's 81 bytes, one 148-byte input and a 34-byte change output.
        XCTAssertEqual(coreToIdentity, 5_000_000 - SwiftDashSDKTransactionSender.fee(forBytes: 263))
    }

    /// A Core lock's Max ceiling is at least what the SDK's lock over those inputs pays, with or without a change
    /// output: n = 1, 2 and 10 inputs, by the lock's literal sizes (81 bytes, 148 an input, 34 for change).
    func testACoreLockMaxCeilingCoversTheLockWithOrWithoutChange() {
        for (inputs, noChangeBytes, withChangeBytes) in [(1, 229, 263), (2, 377, 411), (10, 1_561, 1_595)] {
            let ceiling = AssetLockInputPolicy.maxLockFeeDuffs(inputCount: inputs)
            XCTAssertGreaterThanOrEqual(ceiling, SwiftDashSDKTransactionSender.fee(forBytes: UInt64(noChangeBytes)))
            XCTAssertGreaterThanOrEqual(ceiling, SwiftDashSDKTransactionSender.fee(forBytes: UInt64(withChangeBytes)))
        }
        // The Max spends every final coin: 3 coins of 1 DASH leave 3 DASH less the 3-input ceiling (81 + 3 × 148 + 34).
        XCTAssertEqual(
            AssetLockFeeQuote.maxLock(
                coins: .init(finalValues: [100_000_000, 100_000_000, 100_000_000],
                             allValues: [100_000_000, 100_000_000, 100_000_000]),
                platformFeeDuffs: 50_000),
            .max(amountDuffs: 300_000_000 - 50_000 - SwiftDashSDKTransactionSender.fee(forBytes: 559),
                 feeDuffs: SwiftDashSDKTransactionSender.fee(forBytes: 559)))
        XCTAssertEqual(AssetLockFeeQuote.maxLock(coins: nil, platformFeeDuffs: 0), .unreadable)
    }

    /// A Core lock's Max that only coins still confirming would fund says so, never that the fee eats the balance.
    func testACoreLockMaxFundedOnlyOnceFinalSaysTheCoinsAreConfirming() async {
        balances.table = [.core: 5_000_000]
        estimator.results = [.coreToIdentity: .fee(2_250, assetLockMinerFee: 2_250),
                             .coreToPlatform: .fee(2_250, assetLockMinerFee: 2_250)]
        let confirming = SendAmountError.fundsStillConfirming(6_000_000, nothingUsableYet: true).errorDescription
        for finalValues in [[UInt64](), [10_000]] {
            let live = LiveSendMaxPlanner(
                fees: estimator, coreRead: coreRead, fundingCandidates: fundingCandidates,
                platformFunding: platformFunding,
                pooledCoins: { .init(finalValues: finalValues, allValues: finalValues + [6_000_000]) })
            for route in [SendRoute.coreToIdentity, .coreToPlatform] {
                let plan = await live.maxPlan(route: route)
                guard case .unavailable(let reason) = plan else { return XCTFail("\(route): \(plan)") }
                XCTAssertNotEqual(reason, InternalTransferViewModel.feeReserveExceedsBalanceMessage(.core))
                if finalValues.isEmpty { XCTAssertEqual(reason, confirming, "\(route)") }
                XCTAssertTrue(reason?.isEmpty == false, "\(route)")
            }
        }
        // Final coins that fund it: the Max is planned.
        let funded = LiveSendMaxPlanner(
            fees: estimator, coreRead: coreRead, fundingCandidates: fundingCandidates, platformFunding: platformFunding,
            pooledCoins: { .init(finalValues: [5_000_000], allValues: [5_000_000]) })
        let fundedPlan = await funded.maxPlan(route: .coreToIdentity)
        XCTAssertNotNil(fundedPlan.plan)
    }

    /// A planned Max is never an amount its route refuses: a Core lock's Max spends every final coin, so with more of
    /// them than one asset lock may spend (`AssetLockInputPolicy.platformInputBudget`) there is no Max, with the
    /// drain's reason, instead of a Max that Confirm's Send would refuse for its inputs.
    func testACoreLockMaxOverTheInputBudgetIsNotPlanned() async {
        let budget = AssetLockInputPolicy.platformInputBudget
        let over = [UInt64](repeating: 1_000_000, count: budget + 1)
        let within = [UInt64](repeating: 1_000_000, count: budget)
        XCTAssertEqual(AssetLockFeeQuote.maxLock(coins: .init(finalValues: over, allValues: over), platformFeeDuffs: 50_000),
                       .tooManyInputs)
        // Coins still confirming that would take the Max over the budget: no wait is offered, waiting cannot help.
        XCTAssertEqual(AssetLockFeeQuote.maxLock(coins: .init(finalValues: within, allValues: over),
                                                 platformFeeDuffs: 50_000), .tooManyInputs)
        XCTAssertEqual(AssetLockFeeQuote.maxLock(coins: .init(finalValues: over, allValues: over + [1_000_000]),
                                                 platformFeeDuffs: 50_000), .tooManyInputs)
        guard case .max = AssetLockFeeQuote.maxLock(
            coins: .init(finalValues: within, allValues: within), platformFeeDuffs: 50_000) else {
            return XCTFail("a Max within the budget")
        }
        balances.table = [.core: over.reduce(0, +)]
        estimator.results = [.coreToIdentity: .fee(52_250, assetLockMinerFee: 2_250),
                             .coreToPlatform: .fee(52_250, assetLockMinerFee: 2_250)]
        let live = LiveSendMaxPlanner(fees: estimator, coreRead: coreRead, fundingCandidates: fundingCandidates,
                                      platformFunding: platformFunding,
                                      pooledCoins: { .init(finalValues: over, allValues: over) })
        for route in [SendRoute.coreToIdentity, .coreToPlatform] {
            let plan = await live.maxPlan(route: route)
            XCTAssertEqual(plan, .unavailable(reason: CoreShieldedDrainMaxController.inputLimitNotice), "\(route)")
        }
    }

    /// Owner decision (pass 5): 1.0 DASH, of which 0.7 DASH is still confirming, offers no Max from the 0.3 DASH that
    /// is final; it says 0.7 DASH is still confirming, as the old Send did. Prepare reads the same answer.
    func testACoreLockMaxWithCoinsStillConfirmingIsNotOffered() async {
        let coins = AssetLockFeeQuote.PooledCoins(finalValues: [30_000_000], allValues: [30_000_000, 70_000_000])
        XCTAssertEqual(AssetLockFeeQuote.maxLock(coins: coins, platformFeeDuffs: 50_000),
                       .coversOnceFinal(confirmingDuffs: 70_000_000, nothingUsableYet: false))
        balances.table = [.core: 100_000_000]
        estimator.results = [.coreToIdentity: .fee(52_250, assetLockMinerFee: 2_250),
                             .coreToPlatform: .fee(52_250, assetLockMinerFee: 2_250)]
        let live = LiveSendMaxPlanner(fees: estimator, coreRead: coreRead, fundingCandidates: fundingCandidates,
                                      platformFunding: platformFunding, pooledCoins: { coins })
        for route in [SendRoute.coreToIdentity, .coreToPlatform] {
            let plan = await live.maxPlan(route: route)
            XCTAssertNil(plan.plan, "\(route)")
            XCTAssertEqual(plan, .unavailable(
                reason: SendAmountError.fundsStillConfirming(70_000_000, nothingUsableYet: false).errorDescription))
        }
    }

    /// A planned Max is never an amount its route refuses: a Core → Platform Max below Platform's minimum output is
    /// unavailable with Send's minimum reason, and one whose minimum cannot be read has no Max (the fee failure, Try
    /// again). Every other route's Max goes through the same check of its minimum.
    @MainActor
    func testAMaxBelowTheRouteMinimumOrWithAnUnreadableMinimumIsNotPlanned() throws {
        let saved = ExternalSendFeeEstimator.minOutputCredits
        defer { ExternalSendFeeEstimator.minOutputCredits = saved }
        ExternalSendFeeEstimator.minOutputCredits = { 500_000 }
        let minimum = try XCTUnwrap(SendAmountViewModel.minimumDuffs(.coreToPlatform))
        func max(_ duffs: UInt64) -> SendMaxPlanResult { .planned(SendMaxPlan(duffs: duffs, sweepCredits: nil)) }
        XCTAssertEqual(LiveSendMaxPlanner.checkingMinimum(max(minimum - 1), route: .coreToPlatform),
                       .unavailable(reason: SendAmountViewModel.minimumAmountText(minimum)))
        XCTAssertEqual(LiveSendMaxPlanner.checkingMinimum(max(minimum), route: .coreToPlatform), max(minimum))
        ExternalSendFeeEstimator.minOutputCredits = { nil }
        XCTAssertEqual(LiveSendMaxPlanner.checkingMinimum(max(minimum * 10), route: .coreToPlatform),
                       .unavailable(reason: nil), "an unreadable minimum: Try again")
        // The other routes with a minimum: Core → Core and the withdrawals.
        for route in [SendRoute.coreToCore, .shieldedToCore, .platformToCore] {
            guard let routeMinimum = SendAmountViewModel.minimumDuffs(route), routeMinimum > 1 else { continue }
            XCTAssertEqual(LiveSendMaxPlanner.checkingMinimum(max(routeMinimum - 1), route: route),
                           .unavailable(reason: SendAmountViewModel.minimumAmountText(routeMinimum)), "\(route)")
        }
        let unavailable = SendMaxPlanResult.unavailable(reason: "why")
        XCTAssertEqual(LiveSendMaxPlanner.checkingMinimum(unavailable, route: .coreToPlatform), unavailable)
    }

    /// The real estimate: a Core → Identity Max pays the top-up's Platform fee and the lock's miner fee out of the
    /// balance, so the lock (Max plus the Platform fee) and the miner fee spend the balance.
    func testACoreToIdentityMaxLeavesTheTopUpPlatformFeeAndTheMinerFeeOutOfTheBalance() async throws {
        struct MinerFeeOnly: SendFeeSourcing {
            func coreSendFeeDuffs(amountDuffs: UInt64) async throws -> UInt64 { 2_250 }
            func shieldedFeeCredits(kind: PlatformWalletManager.ShieldedFeeKind, numActions: Int) async throws
                -> UInt64 { throw CancellationError() }
            func platformWithdrawalFeeCredits(amountCredits: UInt64) async throws -> UInt64 {
                throw CancellationError()
            }
            func platformShieldReserveCredits() async throws -> UInt64 { throw CancellationError() }
            func addressFundingFeeCredits() async throws -> UInt64 { throw CancellationError() }
        }
        balances.table = [.core: 5_000_000]
        let live = LiveSendMaxPlanner(fees: ExternalSendFeeEstimator(sources: MinerFeeOnly()), coreRead: coreRead,
                                      fundingCandidates: fundingCandidates, platformFunding: platformFunding,
                                      pooledCoins: { .init(finalValues: [5_000_000], allValues: [5_000_000]) })
        let plan = await live.maxPlan(route: .coreToIdentity)
        let max = try XCTUnwrap(plan.plan?.duffs)
        let platformFee = ExternalSendFeeEstimator.coreTopUpPlatformFeeDuffs
        let ceiling = SwiftDashSDKTransactionSender.fee(forBytes: 263)
        XCTAssertEqual(max, 5_000_000 - platformFee - ceiling, "the lock's own ceiling, not the 2_250 pool estimate")
        let lock = LiveCoreTwoStepSend.identityTopUpLockDuffs(amountDuffs: max, platformFeeDuffs: platformFee)
        XCTAssertEqual(lock.map { $0 + ceiling }, 5_000_000)
    }

    /// Shielded to an Identity ID is sized like the other Shielded routes, by the sweep plan of the pool top-up, so
    /// the Send screen's fee estimate is never asked for it.
    func testTheLivePlannerSizesShieldedToIdentityByTheSweepPlanNotTheBalanceLessTheFee() async {
        balances.table = [.shielded: 3_000_000]
        estimator.results = [.shieldedToIdentity: .fee(13_001)]
        shieldedPlans.answer = .success(Self.planned(2_000_000_000))
        let live = livePlanner()
        let plan = await live.maxPlan(route: .shieldedToIdentity)
        XCTAssertEqual(plan.plan?.duffs, 2_000_000)
        XCTAssertTrue(estimator.calls.isEmpty, "\(estimator.calls)")
    }

    /// The live planner reads the SDK's refusal of a sweep through the one reading (`ShieldedRefusal.read`): the fold
    /// code is too little for the fee, a blocking code an earlier payment, 81 a refusal no retry lifts, a retryable
    /// code the fee failure with Try again.
    func testTheLivePlannerReadsTheSDKsSweepRefusalOnce() async {
        let refused = PlatformPaymentClass(delivery: .notSent, isRetryable: false)
        let cases: [(Error, String?)] = [
            (PlatformWalletError.walletOperation("notes", payment: refused),
             InternalTransferViewModel.feeReserveExceedsBalanceMessage(.shielded)),
            (PlatformWalletError.shieldedTipPending("tip", payment: refused),
             NotSentReason.earlierPaymentPending.localizedMessage),
            (PlatformWalletError.networkProtocolVersionUnsupported("81", payment: refused), ShieldedRefusal.permanentText),
            (PlatformWalletError.shieldedRecoveryCorrupted("record", payment: refused), ShieldedRefusal.needsRecoveryText),
            (PlatformWalletError.invalidHandle("not configured"), nil),
            (PlatformWalletError.shieldedNoRecordedAnchor(
                "19", payment: PlatformPaymentClass(delivery: .notSent, isRetryable: true)), nil),
        ]
        let live = livePlanner()
        for (error, reason) in cases {
            shieldedPlans.answer = .failure(error)
            let plan = await live.maxPlan(route: .shieldedToShielded)
            XCTAssertEqual(plan, .unavailable(reason: reason), "\(SendDecision.errorName(error))")
        }
    }

    /// Every Shielded route's Max is the SDK's sweep plan of that route's own spend; while an earlier spend still
    /// confirms, the planner says so without asking the SDK.
    func testTheLivePlannerAsksTheSDKForEachShieldedRoutesSweep() async {
        let routes: [SendRoute] = [
            .shieldedToCore, .shieldedToShielded, .shieldedToContact, .shieldedToPlatform, .shieldedToIdentity
        ]
        shieldedPlans.answer = .success(Self.planned(6_082_800, fee: 7_000_001))
        let live = livePlanner()
        for route in routes {
            let plan = await live.maxPlan(route: route)
            XCTAssertEqual(plan, .planned(SendMaxPlan(duffs: 6_082, sweepCredits: 6_082_800,
                                                      sweepFeeCredits: 7_000_001)), "\(route)")
        }
        XCTAssertEqual(shieldedPlans.calls.map(\.route), routes)
        XCTAssertEqual(shieldedPlans.calls.map(\.amount), routes.map { _ in .sweepAll })
        // A withdrawal's sweep is planned for its destination, as the spend runs it; the others for no Core address.
        XCTAssertEqual(shieldedPlans.coreAddresses, [sendMaxPlannerTestDestination.text, nil, nil, nil, nil])

        shieldedWaiting = .waiting(5_000_000)
        let waiting = await live.maxPlan(route: .shieldedToCore)
        XCTAssertEqual(waiting, .unavailable(reason: NotSentReason.earlierPaymentPending.localizedMessage))
        // Records that cannot be read: the fee failure with Try again, still without asking the SDK.
        shieldedWaiting = .unknown
        let unknown = await live.maxPlan(route: .shieldedToCore)
        XCTAssertEqual(unknown, .unavailable(reason: nil))
        XCTAssertEqual(shieldedPlans.calls.count, routes.count)
    }

    /// The sweep answer from the notes: with the fee priced but no note prefix paying more than it, too little for the
    /// fee; an unpriced fee or no notes, unavailable; a published balance that differs, waiting; otherwise the plan.
    func testTheSweepAnswerTellsTooLittleForTheFeeFromAnUnpricedFee() {
        let fee: (Int) -> UInt64? = { 1_000 * UInt64($0) }
        func answer(_ notes: [UInt64], _ published: UInt64, _ fee: (Int) -> UInt64?) -> ShieldedSweepAvailability {
            ShieldedSweepPlanner.availability(noteValues: notes, publishedBalance: published, feeForActions: fee)
        }
        XCTAssertEqual(answer([900, 800], 1_700, fee), .insufficientForFee)
        XCTAssertEqual(answer([900, 800], 1_700, { _ in nil }), .unavailable)
        XCTAssertEqual(answer([], 0, fee), .unavailable)
        XCTAssertEqual(answer([9_000], 1, fee), .waitingForConfirmation(1))
        guard case .ready(let plan) = answer([9_000], 9_000, fee) else { return XCTFail("a pool that pays its fee") }
        XCTAssertEqual(plan.amountCredits, 7_000)
    }

    /// The reasons the live planner gives, in the old screens' words: a sweep waiting for an earlier spend, a sweep
    /// under one duff, a pool it cannot read; a pending drain, a drain without enough funds, one of too many inputs
    /// (planned, with its notice); a Core Max of 0; a Platform balance that cannot shield anything.
    func testTheLivePlannerSaysWhyThereIsNoMaxOnEachRoute() async {
        func sweep(_ credits: UInt64) -> Result<PlannedShieldedSpend, ShieldedRefusal> {
            .success(Self.planned(credits))
        }
        XCTAssertEqual(LiveSendMaxPlanner.sweepPlan(sweep(999), feeKind: .withdrawal),
                       .unavailable(reason: InternalTransferViewModel.feeReserveExceedsBalanceMessage(.shielded)))
        XCTAssertEqual(LiveSendMaxPlanner.sweepPlan(.failure(.unreadable), feeKind: .withdrawal),
                       .unavailable(reason: nil))
        XCTAssertEqual(LiveSendMaxPlanner.sweepPlan(.failure(.planChanged), feeKind: .withdrawal),
                       .unavailable(reason: nil))
        // Max has no smaller amount to suggest: no "send less".
        XCTAssertEqual(LiveSendMaxPlanner.sweepPlan(.failure(.tooManyNotes), feeKind: .withdrawal),
                       .unavailable(reason: ShieldedRefusal.maxTooManyNotesText))
        XCTAssertEqual(LiveSendMaxPlanner.sweepPlan(.failure(.needsRecovery), feeKind: .withdrawal),
                       .unavailable(reason: ShieldedRefusal.needsRecoveryText))
        XCTAssertEqual(LiveSendMaxPlanner.sweepPlan(.failure(.permanent), feeKind: .withdrawal),
                       .unavailable(reason: ShieldedRefusal.permanentText))
        // The notes cannot pay their fee: too little for the fee, not the fee failure.
        XCTAssertEqual(LiveSendMaxPlanner.sweepPlan(.failure(.notesShort), feeKind: .withdrawal),
                       .unavailable(reason: InternalTransferViewModel.feeReserveExceedsBalanceMessage(.shielded)))
        // An earlier payment blocks it: an earlier payment is still pending.
        XCTAssertEqual(LiveSendMaxPlanner.sweepPlan(.failure(.earlierPaymentPending), feeKind: .transfer),
                       .unavailable(reason: NotSentReason.earlierPaymentPending.localizedMessage))
        // The SDK caps a withdrawal sweep at the maximum, so its own bounds refuse one below the minimum.
        XCTAssertEqual(LiveSendMaxPlanner.sweepPlan(.failure(.outsideWithdrawalRange), feeKind: .withdrawal),
                       .unavailable(reason: IdentityWithdrawViewModel.minimumWithdrawalMessage))
        // The plan's fee for the notes it spends goes with the Max, for Send to show.
        XCTAssertEqual(LiveSendMaxPlanner.sweepPlan(sweep(2_500), feeKind: .transfer),
                       .planned(SendMaxPlan(duffs: 2, sweepCredits: 2_500, sweepFeeCredits: 1)))
        // A withdrawal sweep is the Max of what the recipient receives: the sweep less the Core fee it carries, which
        // goes with the pool fee into the fee Send shows (everything that leaves the pool beyond the recipient).
        let gross: UInt64 = 250_000_000
        let core = WithdrawalCoreFee.feeCredits
        let withdrawal = PlannedShieldedSpend(amountCredits: gross, recipientCredits: gross - core, feeCredits: 4,
                                              totalDebitedCredits: gross + 4, digest: Data([0x02]))
        XCTAssertEqual(LiveSendMaxPlanner.sweepPlan(.success(withdrawal), feeKind: .withdrawal),
                       .planned(SendMaxPlan(duffs: (gross - core) / 1000, sweepCredits: gross, sweepFeeCredits: core + 4)))
        // A sweep to Core above Platform's maximum withdrawal cannot be cut down to it: no Max, with the limit named.
        // The other fee kinds have no such maximum.
        let maximum = IdentityWithdrawViewModel.maximumWithdrawalCredits
        XCTAssertEqual(LiveSendMaxPlanner.sweepPlan(sweep(maximum), feeKind: .withdrawal),
                       .planned(SendMaxPlan(duffs: maximum / 1000, sweepCredits: maximum, sweepFeeCredits: 1)))
        XCTAssertEqual(LiveSendMaxPlanner.sweepPlan(sweep(maximum + 1), feeKind: .withdrawal),
                       .unavailable(reason: IdentityWithdrawViewModel.maximumWithdrawalMessage))
        let minimum = IdentityWithdrawViewModel.minimumWithdrawalCredits
        XCTAssertEqual(LiveSendMaxPlanner.sweepPlan(sweep(minimum - 1), feeKind: .withdrawal),
                       .unavailable(reason: IdentityWithdrawViewModel.minimumWithdrawalMessage))
        for kind in [PlatformWalletManager.ShieldedFeeKind.transfer, .unshield, .identityTopUpFromPool] {
            XCTAssertEqual(LiveSendMaxPlanner.sweepPlan(sweep(maximum + 1), feeKind: kind),
                           .planned(SendMaxPlan(duffs: maximum / 1000, sweepCredits: maximum + 1, sweepFeeCredits: 1)))
        }

        func quote(_ status: WalletDrainPreview.Status, credits: UInt64?) -> WalletDrainPreview {
            WalletDrainPreview(candidateInputCount: 3, candidateBalanceDuffs: 1_000_000, poolFeeCredits: 9_000_000,
                               estimatedL1FeeDuffs: 500, estimatedRecipientCredits: credits, status: status)
        }
        // A marker left by an earlier Max: only a pending one stops the Max; a finished or never-sent one is cleared.
        XCTAssertEqual(LiveSendMaxPlanner.drainMarkerPlan(.pending(hasOutpoint: true)),
                       .unavailable(reason: NotSentReason.earlierPaymentPending.localizedMessage))
        XCTAssertNil(LiveSendMaxPlanner.drainMarkerPlan(.completed))
        XCTAssertNil(LiveSendMaxPlanner.drainMarkerPlan(.notSent))
        XCTAssertEqual(LiveSendMaxPlanner.drainPlan(quote: nil, insufficientFunds: "short"),
                       .unavailable(reason: NotSentReason.earlierPaymentPending.localizedMessage))
        XCTAssertEqual(LiveSendMaxPlanner.drainPlan(quote: quote(.insufficientFunds, credits: nil), insufficientFunds: "short"),
                       .unavailable(reason: "short"))
        XCTAssertEqual(LiveSendMaxPlanner.drainPlan(quote: quote(.ready, credits: 999), insufficientFunds: "short"),
                       .unavailable(reason: "short"), "under one duff pays nothing")
        // Only a ready quote carries the lock value the drain holds its build to (#1576): a drain of too many inputs
        // has no Max, with the input-limit notice, not insufficient funds, whether or not the quote has an amount.
        let inputLimitNotice = CoreShieldedDrainMaxController.estimate(
            from: quote(.inputLimitMayBeExceeded, credits: 900_000_000), insufficientFundsMessage: { "short" }).notice
        XCTAssertNotEqual(inputLimitNotice, "short")
        for credits in [900_000_000, nil] as [UInt64?] {
            XCTAssertEqual(
                LiveSendMaxPlanner.drainPlan(quote: quote(.inputLimitMayBeExceeded, credits: credits), insufficientFunds: "short"),
                .unavailable(reason: inputLimitNotice), "credits \(String(describing: credits))")
        }

        XCTAssertEqual(LiveSendMaxPlanner.plan(0, zeroReason: "fee"), .unavailable(reason: "fee"), "a Core Max of 0")
        platformFunding.capacity = PlatformShieldCapacity(
            canShield: false, accountBalanceCredits: 1_000, usableBalanceCredits: 0, feeReserveCredits: 1_000,
            maxShieldableCredits: 0)
        let cannotShield = await livePlanner().maxPlan(route: .platformToShielded)
        XCTAssertEqual(cannotShield, .unavailable(reason: InternalTransferViewModel.platformShieldHeadroomUnavailableMessage))
    }

    /// No fee read is the fee failure (no reason); a fee that eats the balance says so, as the old screens do.
    func testTheLivePlannerHasNoMaxWithoutABalanceOrAFeeAndSaysWhyWhenTheFeeEatsTheBalance() async {
        balances.table = [.core: 1_000]
        estimator.results = [.coreToIdentity: .unavailable]
        let live = livePlanner()
        let noFee = await live.maxPlan(route: .coreToIdentity)
        estimator.results = [.coreToIdentity: .fee(2_250, assetLockMinerFee: 2_250)]
        let feeAboveBalance = await live.maxPlan(route: .coreToIdentity)
        XCTAssertEqual(noFee, .unavailable(reason: nil))
        XCTAssertEqual(feeAboveBalance,
                       .unavailable(reason: InternalTransferViewModel.feeReserveExceedsBalanceMessage(.core)))
        // No Core balance: the balance itself is why, from the same read as the balance, in Core to Core's words.
        balances.table = [.core: 0]
        let empty = await live.maxPlan(route: .coreToIdentity)
        XCTAssertEqual(empty, .unavailable(reason: "core zero"))
        let coreToCore = await live.maxPlan(route: .coreToCore)
        XCTAssertEqual(coreToCore, .unavailable(reason: "core zero"), "one rule for both Core routes")
    }

    /// One address of 1 DASH: the top-up keeps its fee headroom on that address, so the Max is below the balance
    /// less the observed fee.
    func testThePlatformToIdentityMaxIsWhatTheTopUpCanFundNotTheBalanceLessTheFee() async {
        let candidates = [address(1, credits: oneDash * PlatformPaymentIdentityFundingPolicy.creditsPerDuff)]
        fundingCandidates.candidates = candidates
        balances.table = [.platform: oneDash]
        estimator.results = [.platformToIdentity: .fee(41_500)]
        let live = livePlanner()

        let max = await live.maxPlan(route: .platformToIdentity)

        let fundable = PlatformPaymentIdentityFundingPolicy.maxFundableDuffs(candidates: candidates)
        XCTAssertEqual(max, .planned(SendMaxPlan(duffs: fundable, sweepCredits: nil)))
        XCTAssertLessThan(fundable, oneDash - 41_500)
    }

    func testThePlatformToIdentityMaxSaysWhyWhenNoAddressCanPayAndIsUnreadWhenTheyCannotBeRead() async {
        balances.table = [.platform: oneDash]
        let live = livePlanner()
        fundingCandidates.candidates = [address(1, credits: PlatformPaymentIdentityFundingPolicy.feeHeadroomCredits)]
        let nothingFundable = await live.maxPlan(route: .platformToIdentity)
        fundingCandidates.candidates = nil
        let unreadable = await live.maxPlan(route: .platformToIdentity)
        XCTAssertEqual(nothingFundable,
                       .unavailable(reason: InternalTransferViewModel.feeReserveExceedsBalanceMessage(.platform)))
        XCTAssertEqual(unreadable, .unavailable(reason: nil))
    }


    /// O10: Send asks the funding checks preparation asks (`requireFundable`), route for route.
    func testTheLivePlannerAsksTheSameFundingChecksAsPreparation() async {
        let live = livePlanner()
        platformFunding.withdrawal = .notFundable
        platformFunding.transfer = .notFundable
        platformFunding.identity = .unknown
        let toCore = await live.canFund(route: .platformToCore, amount: 7, isMax: false)
        let toPlatform = await live.canFund(route: .platformToPlatform, amount: 7, isMax: false)
        let toIdentity = await live.canFund(route: .platformToIdentity, amount: 7, isMax: false)
        let core = await live.canFund(route: .coreToCore, amount: 7, isMax: false)
        let toCoreMax = await live.canFund(route: .platformToCore, amount: 7, isMax: true)
        let toPlatformMax = await live.canFund(route: .platformToPlatform, amount: 7, isMax: true)
        let refusal = SendFundingCheck.withdrawal(.answer(7_000, canWithdraw: false))
        XCTAssertEqual(toCore, refusal, "the SDK's answer, kept whole")
        XCTAssertEqual(toPlatform, refusal, "a transfer's answer too")
        XCTAssertEqual(toIdentity, .unknown)
        XCTAssertEqual(core, .notChecked)
        XCTAssertEqual(toCoreMax, refusal, "a Platform to Core Max is the SDK's to accept, like a typed amount")
        XCTAssertEqual(toPlatformMax, refusal, "a transfer Max too")
        XCTAssertEqual(platformFunding.withdrawalAmounts, [7, 7])
        let recipient = sendMaxPlannerTestDestination.text
        XCTAssertEqual(platformFunding.transferRequests, ["\(recipient) 7", "\(recipient) 7"],
                       "a transfer is asked about for its recipient")
        platformFunding.transfer = .unknown
        let threw = await live.canFund(route: .platformToPlatform, amount: 7, isMax: false)
        XCTAssertEqual(threw, .unknown, "a transfer preflight that threw is no answer")
        platformFunding.capacity = nil
        let toShieldedUnread = await live.canFund(route: .platformToShielded, amount: 7, isMax: false)
        XCTAssertEqual(toShieldedUnread, .unknown, "a shield preflight that threw is no answer")
    }

    /// A Platform to Core Max is the SDK's maximum the executor checks again at Send (`platformMaxRefusal`), so the two
    /// read the same number; unreadable stays unknown rather than 0.
    func testThePlatformToCoreMaxIsTheMaximumTheExecutorChecksAtSend() async {
        let live = livePlanner()
        platformFunding.withdrawableMax = 123_456_789
        let readable = await live.maxPlan(route: .platformToCore)
        XCTAssertEqual(readable, .planned(SendMaxPlan(duffs: 123_456_789, sweepCredits: nil)))
        platformFunding.withdrawableMax = nil
        let unreadable = await live.maxPlan(route: .platformToCore)
        XCTAssertEqual(unreadable,
                       .unavailable(reason: InternalTransferViewModel.platformWithdrawalPreflightUnavailableMessage),
                       "a lookup that threw says so, never a Max of 0")
    }


    /// A Platform transfer's Max is the most the SDK can send to that recipient, whatever the wallet holds in total; a
    /// lookup that threw says so in the transfer's words, never a Max of 0.
    func testThePlatformTransferMaxIsTheSDKsMaximum() async {
        balances.table = [.platform: 3 * oneDash]
        platformFunding.transferableMax = 123_456_789
        let live = livePlanner()
        let max = await live.maxPlan(route: .platformToPlatform)
        XCTAssertEqual(max, .planned(SendMaxPlan(duffs: 123_456_789, sweepCredits: nil)))
        platformFunding.transferableMax = nil
        let unreadable = await live.maxPlan(route: .platformToPlatform)
        XCTAssertEqual(unreadable, .unavailable(
            reason: "Could not check this amount against your Platform balance. Sync and try again."))
    }

    /// Without a maximum the SDK's own reason is the line; one without a reason is a balance the fee takes.
    func testAPlatformMaxWithoutAMaximumSaysTheSDKsReason() {
        for subject in [PlatformWithdrawalAmountPolicy.Subject.withdrawal, .transfer] {
            XCTAssertEqual(LiveSendMaxPlanner.probePlan(
                .answered(.answer(1, canWithdraw: false, reason: "Only dust")), subject: subject),
                .unavailable(reason: "Only dust"))
            XCTAssertEqual(LiveSendMaxPlanner.probePlan(.answered(.answer(1, canWithdraw: false)), subject: subject),
                           .unavailable(reason: InternalTransferViewModel.feeReserveExceedsBalanceMessage(.platform)))
        }
    }
}

private extension SendMaxPlanResult {
    var plan: SendMaxPlan? {
        if case .planned(let plan) = self { return plan }
        return nil
    }
}

private extension LiveSendMaxPlanner {
    /// The plan on a fresh read of the route's funding limit, as a source read gives it.
    func maxPlan(route: SendRoute, destination: Destination = sendMaxPlannerTestDestination) async -> SendMaxPlanResult {
        await maxPlan(route: route, destination: destination, limit: await fundingLimit(route: route))
    }

    func canFund(route: SendRoute, amount: UInt64, isMax: Bool) async -> SendFundingCheck {
        await canFund(route: route, destination: sendMaxPlannerTestDestination, amount: amount, isMax: isMax,
                      limit: await fundingLimit(route: route))
    }
}

/// The address a test Max is planned for and an amount is checked for.
private let sendMaxPlannerTestDestination = Destination(type: .coreAddress, text: "yP8A3cbdxRtLRduy5mXDsBnJtMzHWs6ZXr")
