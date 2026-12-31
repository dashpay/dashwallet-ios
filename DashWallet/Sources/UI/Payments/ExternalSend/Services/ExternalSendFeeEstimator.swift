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

/// A per-route fee estimate. `fee` is in the unit of the route's source: duffs for Core, Shielded and
/// Platform sources, credits for Identity sources (as `AmountRules` counts them). On the Core asset-lock routes
/// `assetLockMinerFee` is the part of `fee` the lock transaction pays the Core miners; it is 0 on every other
/// route. `unavailable` means the fee could not be worked out; it is never a zero fee.
enum SendFeeEstimate: Equatable {
    case fee(UInt64, assetLockMinerFee: UInt64 = 0)
    case unavailable

    var assetLockMinerFee: UInt64 {
        if case .fee(_, let minerFee) = self { return minerFee }
        return 0
    }
}

@MainActor
protocol SendFeeEstimating {
    func estimate(route: SendRoute, amount: UInt64) async -> SendFeeEstimate
}

extension SendRoute {
    /// The routes whose `ExternalSendFeeEstimator` fee ignores the amount: the fixed top-up and Identity fees. Core,
    /// Shielded, the asset-lock routes, Platform to Shielded (its reserve follows the addresses' balances) and the
    /// routes the SDK preflight prices for the exact amount are left out.
    var hasAmountIndependentFee: Bool {
        switch self {
        case .platformToIdentity, .identityToCore, .identityToPlatform, .identityToIdentity:
            return true
        case .coreToCore, .coreToShielded, .coreToIdentity, .coreToPlatform, .shieldedToCore, .shieldedToShielded,
             .shieldedToContact, .shieldedToPlatform, .shieldedToIdentity, .platformToShielded, .platformToCore,
             .platformToPlatform:
            return false
        }
    }

    /// The spend the SDK preflights for one exact amount, as its lines word it; nil on the routes it does not.
    var checkedPlatformSpend: PlatformWithdrawalAmountPolicy.Subject? {
        switch self {
        case .platformToCore:
            return .withdrawal
        case .platformToPlatform:
            return .transfer
        case .coreToCore, .coreToShielded, .coreToIdentity, .coreToPlatform, .shieldedToCore, .shieldedToShielded,
             .shieldedToContact, .shieldedToPlatform, .shieldedToIdentity, .platformToShielded, .platformToIdentity,
             .identityToCore, .identityToPlatform, .identityToIdentity:
            return nil
        }
    }

    /// The routes whose fee and whether an amount fits are the SDK preflight's answer for that exact amount, in
    /// credits. Send and preparation take that answer alone: the aggregate balance in duffs (rounded down, the fee
    /// rounded up, read once) would refuse an amount that fits. With no amount there is nothing to ask.
    var isDecidedBySDKPreflight: Bool { checkedPlatformSpend != nil }

    /// Platform to Shielded: whether an amount fits is the SDK's shield capacity's answer, in credits, with the fee
    /// reserve already taken off. The aggregate balance in duffs less that reserve is not asked either: rounding could
    /// refuse the Max by one duff.
    var isFundedByShieldCapacity: Bool { self == .platformToShielded }
}

/// The SDK and wallet edge of the estimate. Every method throws when it cannot answer.
protocol SendFeeSourcing: Sendable {
    func coreSendFeeDuffs(amountDuffs: UInt64) async throws -> UInt64
    func shieldedFeeCredits(kind: PlatformWalletManager.ShieldedFeeKind, numActions: Int) async throws -> UInt64
    /// The fee of a Platform to Core withdrawal of exactly `amountCredits`.
    func platformWithdrawalFeeCredits(amountCredits: UInt64) async throws -> UInt64
    /// What the SDK keeps on the paying address for the fee of a shield from Platform addresses, the most it can cost.
    func platformShieldReserveCredits() async throws -> UInt64
    /// Platform's minimum fee for an address funding from an asset lock with two outputs (the recipient and the
    /// sender's remainder), in credits.
    func addressFundingFeeCredits() async throws -> UInt64
}

struct ExternalSendFeeEstimator: SendFeeEstimating {
    private static let shieldedActionCount = 2

    let sources: SendFeeSourcing

    nonisolated init(sources: SendFeeSourcing = LiveSendFeeSources()) {
        self.sources = sources
    }

    func estimate(route: SendRoute, amount: UInt64) async -> SendFeeEstimate {
        do {
            switch route {
            case .coreToShielded, .coreToIdentity, .coreToPlatform:
                return try await assetLockEstimate(route: route, amount: amount)
            default:
                guard let fee = try await fee(route: route, amount: amount), fee > 0 else { return .unavailable }
                return .fee(fee)
            }
        } catch {
            return .unavailable
        }
    }

    /// The Platform side's fee plus the L1 miner fee the asset-lock transaction pays on top of the lock. The miner fee
    /// is the pool-sized estimate the old Send reserves for a Max send, so it never under-counts what leaves Core.
    private func assetLockEstimate(route: SendRoute, amount: UInt64) async throws -> SendFeeEstimate {
        guard let platformFee = try await assetLockPlatformFee(route: route) else { return .unavailable }
        let minerFee = try await sources.coreSendFeeDuffs(amountDuffs: amount)
        let (total, overflow) = platformFee.addingReportingOverflow(minerFee)
        guard !overflow, minerFee > 0 else { return .unavailable }
        return .fee(total, assetLockMinerFee: minerFee)
    }

    /// `nil` when the sum of the parts overflows, or when the route has no estimate.
    private func fee(route: SendRoute, amount: UInt64) async throws -> UInt64? {
        switch route {
        case .coreToCore:
            return try await sources.coreSendFeeDuffs(amountDuffs: amount)
        case .coreToShielded, .coreToIdentity, .coreToPlatform:
            preconditionFailure("\(route) is estimated by assetLockEstimate")
        case .shieldedToCore, .shieldedToShielded, .shieldedToContact, .shieldedToPlatform, .shieldedToIdentity:
            return try await shieldedSourceFee(route: route)
        case .platformToCore:
            let (credits, overflow) = amount.multipliedReportingOverflow(
                by: PlatformPaymentIdentityFundingPolicy.creditsPerDuff)
            guard !overflow else { return nil }
            return try await Self.duffs(sources.platformWithdrawalFeeCredits(amountCredits: credits))
        case .platformToShielded:
            return try await Self.duffs(sources.platformShieldReserveCredits())
        case .platformToPlatform:
            // Priced for its destination, which an estimate does not know: Send and preparation ask the SDK's preflight
            // (`PlatformSendFundingChecking.sdkCheck`) instead of this estimate.
            return nil
        case .platformToIdentity:
            return Self.duffs(IdentityTopUpViewModel.observedTopUpTransitionFeeCredits)
        case .identityToCore:
            // The transition fee and the Core fee the withdrawal carries on top (`WithdrawalCoreFee`).
            return IdentityWithdrawViewModel.estimatedWithdrawalFeeCredits
        case .identityToPlatform:
            // The reserve the internal transfer shows and keeps for it: the network charges more than its minimum fee.
            return IdentityWithdrawViewModel.feeReserveCredits(target: .platform)
        case .identityToIdentity:
            return IdentityWithdrawViewModel.identityCreditTransferMinimumFeeCredits
        }
    }

    /// The Platform fee a Core → Identity lock carries on top of the amount, in duffs: Platform's minimum fee for an
    /// asset-lock identity top-up, `IdentityTopUpTransition::calculate_min_required_fee` (v1, protocol 11 and later),
    /// `identity_topup_base_cost` 500_000 credits plus
    /// `required_asset_lock_duff_balance_for_processing_start_for_identity_top_up` 50_000 duffs, which the SDK's
    /// Core top-up also takes as its floor (`DWIdentityRegistrationCoordinator.minimumCoreTopUpDuffs`). Platform
    /// meters the fee it charges and credits the identity with the rest of the lock, so the part of this reserve it
    /// does not charge goes to the identity too: the identity receives at least the amount.
    nonisolated static let coreTopUpPlatformFeeDuffs = DWIdentityRegistrationCoordinator.minimumCoreTopUpDuffs

    /// Platform's minimum for one address-funds output (`min_output_amount`, read from the SDK), in credits; nil while
    /// it cannot be read. The route minimums to a Platform address read it (`ExternalSendExecutor.routeMinimum`); tests
    /// answer for the SDK.
    @MainActor static var minOutputCredits: () -> UInt64? = {
        PlatformAddressSyncCoordinator.shared.minOutputAmountCredits
    }

    /// The smallest Core → Identity amount the SDK accepts. Its minimum (`minimumCoreTopUpDuffs`) applies to the lock,
    /// which carries `platformFeeDuffs` on top of the amount, so the amount's own floor is what the fee leaves of the
    /// minimum, and at least one duff. Send and the dispatch check both read it.
    nonisolated static func minimumCoreTopUpAmountDuffs(platformFeeDuffs: UInt64 = coreTopUpPlatformFeeDuffs) -> UInt64 {
        let minimum = DWIdentityRegistrationCoordinator.minimumCoreTopUpDuffs
        return minimum > platformFeeDuffs ? minimum - platformFeeDuffs : 1
    }

    /// What the sender pays the Platform side, in duffs. It goes into the lock on top of the amount: the Shielded
    /// pool fee, or the identity top-up's fee.
    private func assetLockPlatformFee(route: SendRoute) async throws -> UInt64? {
        switch route {
        case .coreToShielded:
            return try await CoreToShieldedAmountPolicy.poolFeeCredits(addingBaseCostTo: shieldedFee(.transfer))
                .map(CoreToShieldedAmountPolicy.poolFeeDuffs(poolFeeCredits:))
        case .coreToIdentity:
            return Self.coreTopUpPlatformFeeDuffs
        case .coreToPlatform:
            // The address-funding reserve for two outputs (recipient + own remainder), rounded up to duffs; the
            // unused part stays on the sender's remainder address.
            return try await CoreToPlatformAmountPolicy.reserveDuffs(reserveCredits: sources.addressFundingFeeCredits())
        default:
            preconditionFailure("\(route) is not a Core asset-lock route")
        }
    }

    private func shieldedSourceFee(route: SendRoute) async throws -> UInt64? {
        switch route {
        case .shieldedToCore:
            // The pool fee and the Core fee the withdrawal carries on top (`WithdrawalCoreFee`), as Confirm shows.
            let (credits, overflow) = try await shieldedFee(.withdrawal).addingReportingOverflow(WithdrawalCoreFee.feeCredits)
            return overflow ? nil : Self.duffs(credits)
        case .shieldedToPlatform:
            return try await Self.duffs(shieldedFee(.unshield))
        case .shieldedToIdentity:
            return try await Self.duffs(shieldedFee(.identityTopUpFromPool))
        default:
            return try await Self.duffs(shieldedFee(.transfer))
        }
    }

    private func shieldedFee(_ kind: PlatformWalletManager.ShieldedFeeKind) async throws -> UInt64 {
        try await sources.shieldedFeeCredits(kind: kind, numActions: Self.shieldedActionCount)
    }

    /// Credits as whole duffs, rounded up, so a fee never shows below what is paid.
    static func duffs(_ credits: UInt64) -> UInt64 {
        CoreToShieldedAmountPolicy.poolFeeDuffs(poolFeeCredits: credits)
    }
}

/// The live fee edge: the pool-sized Core fee of the transaction sender, the shielded fee
/// estimate of the running `PlatformWalletManager`, and the Platform withdrawal and shield preflights.
struct LiveSendFeeSources: SendFeeSourcing {
    private struct Unavailable: Error {}

    /// The pool-sized estimate does not depend on the amount; it throws when the spendable accounts cannot be read.
    func coreSendFeeDuffs(amountDuffs: UInt64) async throws -> UInt64 {
        guard let fee = SwiftDashSDKTransactionSender.poolSizedSendFeeDuffs() else { throw Unavailable() }
        return fee
    }

    func shieldedFeeCredits(kind: PlatformWalletManager.ShieldedFeeKind, numActions: Int) async throws -> UInt64 {
        try await MainActor.run {
            guard let manager = SwiftDashSDKHost.shared.manager else { throw Unavailable() }
            return try manager.estimateShieldedFee(kind: kind, numActions: numActions)
        }
    }

    /// A refused amount has no fee (the SDK reports 0), so it is no answer.
    /// The fee Confirm shows for this withdrawal (`ExternalSendExecutor`'s preflight): the transition fee and the Core
    /// fee the coordinator's withdrawal carries on top (`WithdrawalCoreFee`, develop's #1606).
    func platformWithdrawalFeeCredits(amountCredits: UInt64) async throws -> UInt64 {
        let check = try await PlatformWithdrawalAmountCheck.preflight(recipientCredits: amountCredits)
        guard check.canWithdraw else { throw Unavailable() }
        return check.estimatedFeeCredits
    }

    func platformShieldReserveCredits() async throws -> UInt64 {
        try await PlatformAddressSyncCoordinator.shared.preflightShield().feeReserveCredits
    }

    func addressFundingFeeCredits() async throws -> UInt64 {
        try await MainActor.run {
            guard let credits = CoreToPlatformAmountPolicy.currentReserveCredits else { throw Unavailable() }
            return credits
        }
    }
}
