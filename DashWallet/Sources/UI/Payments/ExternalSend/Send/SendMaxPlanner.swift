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


import Foundation
import SwiftDashSDK

/// A route's Max: in duffs whatever the source's own unit, and for a Shielded source the sweep plan's exact
/// credits, which need not be whole duffs, and the plan's fee for the notes it spends (`sweepFeeCredits`), which Send
/// shows for that Max. `notice` is what the old Send says next to such a Max (a drain of too many separate payments),
/// nil for none.
struct SendMaxPlan: Equatable {
    let duffs: UInt64
    let sweepCredits: UInt64?
    var sweepFeeCredits: UInt64? = nil
    var notice: String? = nil
}

/// A route's Max, or why there is none now.
enum SendMaxPlanResult: Equatable {
    case planned(SendMaxPlan)
    /// No Max now. `reason` is what the old Send and Internal Transfer say for it (an earlier payment still pending, a
    /// balance too low for the fee, the SDK's own reason); nil when what the Max is planned from could not be read or
    /// estimated, which Send shows as the fee failure with Try again (AC-01b).
    case unavailable(reason: String?)
}

/// The Max for one route, or why there is none.
protocol SendMaxPlanning {
    /// `limit` is the source's read of the route's funding limit, which a Platform to Shielded Max is. `destination`
    /// is the one a Shielded withdrawal's sweep is planned for (`LiveShieldedSpendPlanner`).
    func maxPlan(route: SendRoute, destination: Destination, limit: SendFundingLimit) async -> SendMaxPlanResult
    /// The route's funding step (`PlatformSendFundingChecking.fundingCheck`); `fee` is the estimate, nil when unknown,
    /// `isMax` exempts a Max the seam sizes itself, as preparation does, and `limit` is the source's one read of it.
    func canFund(route: SendRoute, amount: UInt64, fee: UInt64?, isMax: Bool, limit: SendFundingLimit) async
        -> SendFundingCheck
    /// The route's funding limit (`PlatformSendFundingChecking.fundingLimit`), read once per source.
    func fundingLimit(route: SendRoute) async -> SendFundingLimit
}

/// One read of the Core wallet state for a Core Max: the fee-aware maximum Core to Core sends, the pooled spendable
/// balance Core to Identity spends (nil before the wallet state is read), and why a Core Max is 0 in the old screens'
/// words (`coreZeroMaxMessage`: an empty balance, one still confirming, mixed coins, a balance too low for the fee).
struct CoreMaxRead {
    let feeAwareMax: UInt64
    let spendable: UInt64?
    let zeroReason: String

    @MainActor
    static func live() -> CoreMaxRead {
        let state = SwiftDashSDKWalletState.shared
        return CoreMaxRead(
            feeAwareMax: state.feeAwareMaxSendable(), spendable: state.balance == nil ? nil : state.sendableDuffs,
            zeroReason: InternalTransferViewModel.coreZeroMaxMessage(
                totalDuffs: state.balance?.total ?? 0, confirmedSpendableDuffs: state.balance?.spendable ?? 0,
                excludedFromPoolDuffs: state.excludedFromSendPoolDuffs))
    }
}

/// Today's per-route Max of the old Send, asked once per route: the fee-aware Core maximum, the Core drain
/// preview, the Platform planners the internal transfer shares. Platform to Platform is the credits of the account the
/// transfer pays from, less the fee reserve, as preparation checks it. Platform to an Identity is the most the
/// top-up's input planning can fund (`PlatformPaymentIdentityFundingPolicy.maxFundableDuffs`). A Shielded source's Max
/// is the SDK's sweep plan for the route's spend (`shieldedPlanSpend`, a withdrawal's capped at Platform's largest
/// withdrawal), which Continue plans again for exactly those credits. A Core lock to an Identity or a Platform address is
/// planned from the final coins less the Platform fee and the lock's own fee ceiling (`AssetLockFeeQuote.maxLock`).
/// The Identity source's Max is the ViewModel's (`AmountRules.identityMax`). A route with no Max now says why, in the
/// old screens' words, or that what it plans from could not be read (`SendMaxPlanResult.unavailable`).
struct LiveSendMaxPlanner: SendMaxPlanning {
    private let fees: SendFeeEstimating
    private let coreRead: @MainActor () -> CoreMaxRead
    private let fundingCandidates: PlatformFundingCandidatesReading
    private let platformFunding: PlatformSendFundingChecking
    private let shieldedPlans: ShieldedSpendPlanning
    /// Whether an earlier Shielded spend still confirms (`ShieldedTransferCoordinator.spendWaitingForConfirmation`).
    private let shieldedSpendWaiting: @MainActor () -> ShieldedSpendWaiting
    /// The coins a Core lock spends (`AssetLockFeeQuote.pooledCoins`): final now, and all of them.
    private let pooledCoins: @MainActor () -> AssetLockFeeQuote.PooledCoins?

    nonisolated init(fees: SendFeeEstimating = ExternalSendFeeEstimator(),
                     coreRead: @escaping @MainActor () -> CoreMaxRead = { CoreMaxRead.live() },
                     fundingCandidates: PlatformFundingCandidatesReading = LivePlatformFundingCandidates(),
                     platformFunding: PlatformSendFundingChecking = LivePlatformSendFunding(),
                     shieldedPlans: ShieldedSpendPlanning = LiveShieldedSpendPlanner(),
                     shieldedSpendWaiting: @escaping @MainActor () -> ShieldedSpendWaiting = {
                         ShieldedTransferCoordinator.spendWaitingForConfirmation()
                     },
                     pooledCoins: @escaping @MainActor () -> AssetLockFeeQuote.PooledCoins? = {
                         AssetLockFeeQuote.pooledCoins()
                     }) {
        self.pooledCoins = pooledCoins
        self.fees = fees
        self.coreRead = coreRead
        self.fundingCandidates = fundingCandidates
        self.platformFunding = platformFunding
        self.shieldedPlans = shieldedPlans
        self.shieldedSpendWaiting = shieldedSpendWaiting
    }

    /// A planned Max is never an amount the route refuses: one below the route's minimum (`SendAmountViewModel
    /// .minimumDuffs`) is unavailable with Send's minimum reason, and a route whose minimum cannot be read
    /// (`ExternalSendExecutor.routeMinimum`) has no Max (the fee failure, Try again), as Send reads a typed amount. Applied once, to
    /// every source's Max, in `SendAmountViewModel.planMax`.
    @MainActor
    static func checkingMinimum(_ result: SendMaxPlanResult, route: SendRoute) -> SendMaxPlanResult {
        // A Max of nothing keeps its own reason (`planMax`): there is no amount to check.
        guard case .planned(let plan) = result, plan.duffs > 0 else { return result }
        if ExternalSendExecutor.routeMinimum(route) == .unreadable {
            return .unavailable(reason: nil)
        }
        guard let minimum = SendAmountViewModel.minimumDuffs(route), plan.duffs < minimum else { return result }
        return .unavailable(reason: SendAmountViewModel.minimumAmountText(minimum))
    }

    func maxPlan(route: SendRoute, destination: Destination, limit: SendFundingLimit) async -> SendMaxPlanResult {
        switch route {
        // A contact's Max is the sweep of the paying account: Shielded's or the active identity's (AC-06).
        case .shieldedToCore, .shieldedToPlatform, .shieldedToShielded, .shieldedToIdentity, .shieldedToContact,
             .identityShieldedToContact:
            guard let feeKind = ExternalSendExecutor.shieldedFeeKind(route) else { return .unavailable(reason: nil) }
            return await sweepPlan(
                route, feeKind: feeKind,
                toCoreAddress: LiveShieldedSpendPlanner.coreAddress(route: route, destination: destination))
        case .coreToShielded:
            return await coreDrainMax()
        // One SDK answer gives the Max or says why there is none, as on the old Send.
        case .platformToCore:
            return Self.withdrawalPlan(await platformFunding.withdrawalMaxProbe())
        case .coreToCore:
            // One read of the wallet state gives the Max and why it is 0.
            let core = await MainActor.run { coreRead() }
            return Self.plan(core.feeAwareMax, zeroReason: core.zeroReason)
        case .coreToIdentity, .coreToPlatform:
            return await lockMax(route)
        case .platformToPlatform:
            let duffs = await platformFunding.transferAccountCredits().map {
                TransferSpendAmountPolicy.spendableCredits(
                    balanceCredits: $0, feeReserveCredits: SendViewModel.platformTransferFeeReserveCredits) / 1000
            }
            return Self.plan(duffs, zeroReason: InternalTransferViewModel.feeReserveExceedsBalanceMessage(.platform))
        case .platformToShielded:
            guard case .shieldCapacity(let capacity) = limit else { return .unavailable(reason: nil) }
            return Self.plan(PlatformShieldAmountPolicy.maximumDuffs(capacity: capacity),
                             zeroReason: InternalTransferViewModel.platformShieldHeadroomUnavailableMessage)
        case .platformToIdentity:
            let duffs = await fundingCandidates.fundingCandidates().map {
                PlatformPaymentIdentityFundingPolicy.maxFundableDuffs(candidates: $0)
            }
            return Self.plan(duffs, zeroReason: InternalTransferViewModel.feeReserveExceedsBalanceMessage(.platform))
        // The Identity source's Max is the ViewModel's (`AmountRules.identityMax`); no planner reads it.
        case .identityToCore, .identityToPlatform, .identityToIdentity:
            return .unavailable(reason: nil)
        }
    }

    func canFund(route: SendRoute, amount: UInt64, fee: UInt64?, isMax: Bool, limit: SendFundingLimit) async
        -> SendFundingCheck {
        await platformFunding.fundingCheck(route: route, amountDuffs: amount, feeDuffs: fee, isMax: isMax, limit: limit)
    }

    func fundingLimit(route: SendRoute) async -> SendFundingLimit {
        await platformFunding.fundingLimit(route: route)
    }

    /// A Max of `duffs`; nil was not read (no reason: the fee failure), 0 leaves nothing to send, with `zeroReason`.
    static func plan(_ duffs: UInt64?, zeroReason: String) -> SendMaxPlanResult {
        guard let duffs else { return .unavailable(reason: nil) }
        guard duffs > 0 else { return .unavailable(reason: zeroReason) }
        return .planned(SendMaxPlan(duffs: duffs, sweepCredits: nil))
    }

    /// Platform to Core: the SDK's maximum, or the SDK's reason why there is none (the old Send's words when it gives
    /// none, or when the lookup threw). The executor sends a Max only while this is still the SDK's maximum
    /// (`platformMaxRefusal`).
    static func withdrawalPlan(_ probe: PlatformWithdrawalMaxProbe) -> SendMaxPlanResult {
        if let duffs = probe.maxDuffs, duffs > 0 { return .planned(SendMaxPlan(duffs: duffs, sweepCredits: nil)) }
        return .unavailable(reason: PlatformWithdrawalAmountPolicy.maxUnavailableNotice(
            probe: probe, noReasonMessage: InternalTransferViewModel.feeReserveExceedsBalanceMessage(.platform),
            unavailableMessage: InternalTransferViewModel.platformWithdrawalPreflightUnavailableMessage))
    }

    /// A Core lock's Max (to an Identity or a Platform address); unread when the balance, the fee or the coins cannot
    /// be read. With no Core balance the balance itself is why, in Core to Core's words (`CoreMaxRead`); with coins
    /// that only fund it once confirmed, that is why; with one the fee takes, the fee is.
    private func lockMax(_ route: SendRoute) async -> SendMaxPlanResult {
        let core = await MainActor.run { coreRead() }
        guard let balance = core.spendable else { return .unavailable(reason: nil) }
        guard balance > 0 else { return .unavailable(reason: core.zeroReason) }
        guard case .fee(let fee, let minerFee) = await fees.estimate(route: route, amount: balance) else {
            return .unavailable(reason: nil)
        }
        // Every final coin less the Platform fee and the lock's own fee ceiling (`AssetLockFeeQuote.maxLock`), the
        // fee Confirm shows; the pool estimate's miner fee is no part of it.
        let platformFee = fee - min(fee, minerFee)
        switch AssetLockFeeQuote.maxLock(coins: await MainActor.run(body: { pooledCoins() }), platformFeeDuffs: platformFee) {
        case .max(let amount, _):
            return Self.plan(amount, zeroReason: InternalTransferViewModel.feeReserveExceedsBalanceMessage(.core))
        case let .coversOnceFinal(confirming, nothingUsableYet):
            return .unavailable(reason: SendAmountError.fundsStillConfirming(
                confirming, nothingUsableYet: nothingUsableYet).errorDescription)
        case .cannotCover:
            return .unavailable(reason: InternalTransferViewModel.feeReserveExceedsBalanceMessage(.core))
        case .tooManyInputs:
            return .unavailable(reason: CoreShieldedDrainMaxController.inputLimitNotice)
        case .unreadable:
            return .unavailable(reason: nil)
        }
    }

    /// The same one-shot quote the controller's `refresh` takes, without its recovery states: a Max transfer still
    /// pending is for the old Send's Resume to finish, so there is no amount to plan; Send says an earlier payment is
    /// still being processed. A quote that cannot pay a Max says why, as the old Send does (insufficient funds), and a
    /// Max of too many separate payments carries the old Send's notice.
    @MainActor
    private func coreDrainMax() async -> SendMaxPlanResult {
        do {
            let context = try CoreShieldedDrainService.currentContext()
            let service = CoreShieldedDrainService()
            // A marker left by an earlier Max is reconciled first, as the old Send's drain controller does: `status`
            // removes a finished or never-sent one, and only a pending one stops the Max.
            if let operation = try service.store.load(context),
               let earlier = Self.drainMarkerPlan(try await service.status(for: operation).drainVerdict) {
                return earlier
            }
            // A new drain only where the wallet offers one.
            guard CoreShieldedDrainService.isNewDrainOfferedNow else {
                return .unavailable(reason: CoreShieldedDrainService.ServiceError.startNotOffered.localizedDescription)
            }
            let quote = try await service.manager(for: context).shieldedWalletDrainPreview(walletId: context.walletId)
            let state = SwiftDashSDKWalletState.shared
            return Self.drainPlan(quote: quote, insufficientFunds: InternalTransferViewModel.coreDrainInsufficientFundsMessage(
                coreSpendableDuffs: state.feeAwareMaxSendable(), coreBalanceDuffs: state.balance?.total ?? 0))
        } catch {
            return .unavailable(reason: nil)
        }
    }

    /// What a reconciled drain marker leaves of the Max: a pending one is an earlier payment; a completed or never-sent
    /// one (its marker removed) leaves the Max to be planned.
    static func drainMarkerPlan(_ verdict: CoreShieldedDrainVerdict) -> SendMaxPlanResult? {
        switch verdict {
        case .pending: return drainPlan(quote: nil, insufficientFunds: "")
        case .completed, .notSent: return nil
        }
    }

    /// The drain's Max from its quote; nil `quote` is a Max transfer still pending, an earlier payment.
    static func drainPlan(quote: WalletDrainPreview?, insufficientFunds: String) -> SendMaxPlanResult {
        guard let quote else { return .unavailable(reason: NotSentReason.earlierPaymentPending.localizedMessage) }
        let estimate = CoreShieldedDrainMaxController.estimate(from: quote, insufficientFundsMessage: {
            insufficientFunds
        })
        guard estimate.isConfirmable, let duffs = estimate.amountDuffs else {
            // A quote that may exceed the input limit is no Max, with or without an amount (develop #1576: the old
            // Send's drain Max refuses it too, "Enter a smaller amount instead"); any other without one is too little.
            return .unavailable(reason: quote.status == .inputLimitMayBeExceeded ? estimate.notice : insufficientFunds)
        }
        return .planned(SendMaxPlan(duffs: duffs, sweepCredits: nil))
    }

    /// The SDK's sweep plan of the route's spend; a sweep waiting for an earlier spend to confirm says an earlier
    /// payment is pending, without asking the SDK.
    private func sweepPlan(
        _ route: SendRoute, feeKind: PlatformWalletManager.ShieldedFeeKind, toCoreAddress: String?
    ) async -> SendMaxPlanResult {
        switch await ShieldedSpendWaiting.of(route, { await MainActor.run(body: { shieldedSpendWaiting() }) }) {
        case .clear:
            break
        case .waiting:
            return .unavailable(reason: NotSentReason.earlierPaymentPending.localizedMessage)
        // Earlier spends cannot be read: the fee failure, with Try again.
        case .unknown:
            DWLogger.log("External send: no Shielded Max route=\(route), earlier spends cannot be read")
            return .unavailable(reason: nil)
        }
        let planned: Result<PlannedShieldedSpend, ShieldedRefusal>
        do {
            planned = .success(try await shieldedPlans.plan(route: route, amount: .sweepAll, toCoreAddress: toCoreAddress))
        } catch {
            let waiting = await ShieldedSpendWaiting.of(route, { await MainActor.run(body: { shieldedSpendWaiting() }) })
            let refusal = ShieldedRefusal.read(error, earlierSpendWaiting: waiting)
            DWLogger.log("External send: no Shielded Max route=\(route) refusal=\(refusal)")
            planned = .failure(refusal)
        }
        return await Self.sweepPlan(planned, feeKind: feeKind)
    }

    /// The Max of a sweep plan, or why there is none (`ShieldedRefusal`): notes that cannot pay their fee are too
    /// little for the fee, not a fee failure; an earlier payment, too many notes or a refusal no retry lifts say so; a
    /// plan the SDK could not make is the fee failure. A sweep outside the withdrawal range of `kind`
    /// (`withdrawalRangeError`, or the SDK's own bounds after its Core fee) is no Max; Send says why.
    @MainActor
    static func sweepPlan(_ planned: Result<PlannedShieldedSpend, ShieldedRefusal>,
                          feeKind: PlatformWalletManager.ShieldedFeeKind) -> SendMaxPlanResult {
        switch planned {
        case .success(let plan):
            guard plan.amountCredits >= PlatformPaymentIdentityFundingPolicy.creditsPerDuff else {
                return .unavailable(reason: InternalTransferViewModel.feeReserveExceedsBalanceMessage(.shielded))
            }
            // What the recipient receives: a withdrawal's sweep less the Core fee (`WithdrawalCoreFee`).
            if let outside = ShieldedTransferCoordinator.withdrawalRangeError(plan.recipientCredits, feeKind: feeKind) {
                return .unavailable(reason: outside.errorDescription)
            }
            return .planned(SendMaxPlan(
                duffs: plan.recipientCredits / PlatformPaymentIdentityFundingPolicy.creditsPerDuff,
                // Everything that leaves the pool beyond what the recipient receives: the pool fee and, on a
                // withdrawal, the Core fee the sweep carries.
                sweepCredits: plan.amountCredits,
                sweepFeeCredits: plan.totalDebitedCredits - min(plan.totalDebitedCredits, plan.recipientCredits)))
        case .failure(.notesShort):
            return .unavailable(reason: InternalTransferViewModel.feeReserveExceedsBalanceMessage(.shielded))
        case .failure(.earlierPaymentPending), .failure(.blockedByAnotherPayment):
            return .unavailable(reason: NotSentReason.earlierPaymentPending.localizedMessage)
        case .failure(.tooManyNotes):
            return .unavailable(reason: ShieldedRefusal.maxTooManyNotesText)
        case .failure(.needsRecovery):
            return .unavailable(reason: ShieldedRefusal.needsRecoveryText)
        // The SDK caps a withdrawal sweep at the largest withdrawal, so a sweep outside its bounds is below the least.
        case .failure(.outsideWithdrawalRange):
            return .unavailable(
                reason: ShieldedTransferCoordinator.CoordinatorError.withdrawalBelowMinimum.errorDescription)
        case .failure(.permanent):
            return .unavailable(reason: ShieldedRefusal.permanentText)
        // A plan change comes only from a spend; a plan not made is the fee failure with Try again.
        case .failure(.planChanged), .failure(.unreadable), .failure(.recipientShortOfLink):
            return .unavailable(reason: nil)
        }
    }
}
