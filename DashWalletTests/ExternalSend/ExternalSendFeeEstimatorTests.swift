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

/// The per-route fee estimate of the Send screen (AC-01b, AC-08 input): only the SDK and wallet edge
/// (`SendFeeSourcing`) is scripted. The fee comes back in the source's unit: duffs for Core, Shielded and
/// Platform, credits for Identity (as `AmountRules` counts them); a failing edge is `.unavailable`, never a fee.
final class ExternalSendFeeEstimatorTests: XCTestCase {
    private enum EdgeError: Error { case noAnswer }

    private final class FakeSources: SendFeeSourcing, @unchecked Sendable {
        var coreFeeDuffs: UInt64? = 2_250
        var shieldedFeeCredits: [PlatformWalletManager.ShieldedFeeKind: UInt64] = [
            .transfer: 7_000_001, .unshield: 9_000_002, .withdrawal: 11_000_003, .identityTopUpFromPool: 13_000_004
        ]
        var withdrawalFeeCredits: UInt64? = 3_000_001
        var addressFundingCredits: UInt64? = 12_345_678
        var shieldReserveCredits: UInt64? = 21_000_005
        private(set) var coreAmounts: [UInt64] = []
        private(set) var shieldedCalls: [(kind: PlatformWalletManager.ShieldedFeeKind, numActions: Int)] = []
        private(set) var withdrawalReads = 0
        private(set) var totalReads = 0

        func coreSendFeeDuffs(amountDuffs: UInt64) async throws -> UInt64 {
            totalReads += 1
            coreAmounts.append(amountDuffs)
            guard let coreFeeDuffs else { throw EdgeError.noAnswer }
            return coreFeeDuffs
        }

        func shieldedFeeCredits(kind: PlatformWalletManager.ShieldedFeeKind, numActions: Int) async throws -> UInt64 {
            totalReads += 1
            shieldedCalls.append((kind, numActions))
            guard let fee = shieldedFeeCredits[kind] else { throw EdgeError.noAnswer }
            return fee
        }

        func platformShieldReserveCredits() async throws -> UInt64 {
            totalReads += 1
            guard let shieldReserveCredits else { throw EdgeError.noAnswer }
            return shieldReserveCredits
        }

        func addressFundingFeeCredits() async throws -> UInt64 {
            totalReads += 1
            guard let addressFundingCredits else { throw EdgeError.noAnswer }
            return addressFundingCredits
        }

        private(set) var withdrawalAmounts: [UInt64] = []

        func platformWithdrawalFeeCredits(amountCredits: UInt64) async throws -> UInt64 {
            totalReads += 1
            withdrawalReads += 1
            withdrawalAmounts.append(amountCredits)
            guard let withdrawalFeeCredits else { throw EdgeError.noAnswer }
            return withdrawalFeeCredits
        }

        func failEverything() {
            coreFeeDuffs = nil
            shieldedFeeCredits = [:]
            withdrawalFeeCredits = nil
            addressFundingCredits = nil
            shieldReserveCredits = nil
        }
    }

    private let allRoutes: [SendRoute] = [
        .coreToCore, .coreToShielded, .coreToIdentity, .coreToPlatform,
        .shieldedToCore, .shieldedToShielded, .shieldedToContact, .shieldedToPlatform, .shieldedToIdentity,
        .platformToCore, .platformToShielded, .platformToPlatform, .platformToIdentity,
        .identityToCore, .identityToPlatform, .identityToIdentity
    ]
    private let amount: UInt64 = 123_456

    private func estimate(_ route: SendRoute, _ sources: FakeSources) async -> SendFeeEstimate {
        await ExternalSendFeeEstimator(sources: sources).estimate(route: route, amount: amount)
    }

    // MARK: - One case per route

    func testCoreToCoreIsTheWalletSendFeeInDuffsForThatAmount() async {
        let sources = FakeSources()
        let result = await estimate(.coreToCore, sources)
        XCTAssertEqual(result, .fee(2_250))
        XCTAssertEqual(sources.coreAmounts, [amount])
    }

    func testCoreToShieldedIsTheShieldPoolFeeRoundedUpToWholeDuffs() async {
        let sources = FakeSources()
        // (transfer, 2) 7_000_001 credits + asset-lock base cost 50_000_000 = 57_000_001 credits -> 57_001 duffs.
        // Plus the asset lock's own L1 miner fee, 2_250 duffs, which the Core wallet pays on top.
        let result = await estimate(.coreToShielded, sources)
        XCTAssertEqual(result, .fee(57_001 + 2_250, assetLockMinerFee: 2_250))
        XCTAssertEqual(sources.shieldedCalls.map(\.kind), [.transfer])
        XCTAssertEqual(sources.shieldedCalls.map(\.numActions), [2])
    }

    /// Every Core asset-lock send delivers the typed amount: the top-up's Platform fee goes into the lock on top of
    /// the amount, like the Shielded pool fee, and is part of the fee. Plus the lock's L1 miner fee.
    func testCoreToIdentityIsTheTopUpPlatformFeePlusTheL1MinerFee() async {
        let result = await estimate(.coreToIdentity, FakeSources())
        XCTAssertEqual(result, .fee(50_500 + 2_250, assetLockMinerFee: 2_250))
        guard case .fee(let fee, let minerFee) = result else { return XCTFail("\(result)") }
        XCTAssertGreaterThan(fee - minerFee, 0, "the sender pays the Platform side, not the identity")
    }

    /// Core → someone else's Platform address: the two-output address-funding fee, rounded up to duffs, rides in the
    /// lock on top of the amount, plus the lock's L1 miner fee.
    func testCoreToPlatformIsTheAddressFundingFeePlusTheL1MinerFee() async {
        let result = await estimate(.coreToPlatform, FakeSources())
        XCTAssertEqual(result, .fee(12_346 + 2_250, assetLockMinerFee: 2_250))
        let sources = FakeSources()
        sources.addressFundingCredits = nil
        let unreadable = await estimate(.coreToPlatform, sources)
        XCTAssertEqual(unreadable, .unavailable)
    }

    /// Platform's `IdentityTopUpTransition::calculate_min_required_fee` (v1): `identity_topup_base_cost` 500_000
    /// credits + `required_asset_lock_duff_balance_for_processing_start_for_identity_top_up` 50_000 duffs.
    func testTheTopUpPlatformFeeIsPlatformsMinimumTopUpFee() {
        XCTAssertEqual(ExternalSendFeeEstimator.coreTopUpPlatformFeeDuffs, 500_000 / 1000 + 50_000)
    }

    func testCoreAssetLockRoutesWithoutAnL1FeeAreUnavailable() async {
        for route in [SendRoute.coreToShielded, .coreToIdentity, .coreToPlatform] {
            let sources = FakeSources()
            sources.coreFeeDuffs = nil
            let result = await estimate(route, sources)
            XCTAssertEqual(result, .unavailable, "\(route)")
        }
    }

    func testOnlyCoreAssetLockRoutesCarryAnAssetLockMinerFee() async {
        for route in allRoutes where ![.coreToShielded, .coreToIdentity, .coreToPlatform].contains(route) {
            let result = await estimate(route, FakeSources())
            XCTAssertEqual(result.assetLockMinerFee, 0, "\(route)")
        }
    }

    /// The pool fee of two actions plus the Core fee the withdrawal carries on top (`WithdrawalCoreFee`), as Confirm
    /// shows it.
    func testShieldedToCoreIsTheWithdrawalFloorOfTwoActionsAndTheCoreFeeInDuffs() async {
        let sources = FakeSources()
        let result = await estimate(.shieldedToCore, sources)
        // 11_000_003 credits of pool fee and the Core fee, rounded up to duffs.
        let expected = await MainActor.run { ExternalSendFeeEstimator.duffs(11_000_003 + WithdrawalCoreFee.feeCredits) }
        XCTAssertEqual(result, .fee(expected))
        XCTAssertEqual(sources.shieldedCalls.map(\.kind), [.withdrawal])
        XCTAssertEqual(sources.shieldedCalls.map(\.numActions), [2])
    }

    func testShieldedToShieldedIsTheTransferFloorOfTwoActionsInDuffs() async {
        let sources = FakeSources()
        let result = await estimate(.shieldedToShielded, sources)
        XCTAssertEqual(result, .fee(7_001))
        XCTAssertEqual(sources.shieldedCalls.map(\.kind), [.transfer])
        XCTAssertEqual(sources.shieldedCalls.map(\.numActions), [2])
        let toContact = await estimate(.shieldedToContact, sources)
        XCTAssertEqual(toContact, result, "a contact's address is a Shielded one")
    }

    func testShieldedToPlatformIsTheUnshieldFloorOfTwoActionsInDuffs() async {
        let sources = FakeSources()
        let result = await estimate(.shieldedToPlatform, sources)
        XCTAssertEqual(result, .fee(9_001))
        XCTAssertEqual(sources.shieldedCalls.map(\.kind), [.unshield])
        XCTAssertEqual(sources.shieldedCalls.map(\.numActions), [2])
    }

    func testShieldedToIdentityIsThePoolTopUpFloorOfTwoActionsInDuffs() async {
        let sources = FakeSources()
        let result = await estimate(.shieldedToIdentity, sources)
        XCTAssertEqual(result, .fee(13_001)) // 13_000_004 credits, rounded up
        XCTAssertEqual(sources.shieldedCalls.map(\.kind), [.identityTopUpFromPool])
        XCTAssertEqual(sources.shieldedCalls.map(\.numActions), [2])
    }

    func testPlatformToCoreIsTheWithdrawalPreflightFeeInDuffs() async {
        let sources = FakeSources()
        let result = await estimate(.platformToCore, sources)
        XCTAssertEqual(result, .fee(3_001)) // 3_000_001 credits, rounded up
        XCTAssertEqual(sources.withdrawalReads, 1)
        XCTAssertEqual(sources.withdrawalAmounts, [amount * 1000], "the preflight is asked about the amount")
    }

    /// The figure the shield is held to (`performShield`), not the pool fee alone, which is below it.
    func testPlatformToShieldedIsTheReserveTheSDKKeepsForTheShield() async {
        let sources = FakeSources()
        let result = await estimate(.platformToShielded, sources)
        XCTAssertEqual(result, .fee(21_001)) // 21_000_005 credits, rounded up
        XCTAssertTrue(sources.shieldedCalls.isEmpty)
        sources.shieldReserveCredits = 0
        let zero = await estimate(.platformToShielded, sources)
        XCTAssertEqual(zero, .unavailable, "a zero reserve is no answer")
    }

    /// The SDK prices a transfer for its recipient, which an estimate does not know: never a fixed figure.
    func testPlatformToPlatformHasNoEstimateOfItsOwn() async {
        let result = await estimate(.platformToPlatform, FakeSources())
        XCTAssertEqual(result, .unavailable)
        XCTAssertTrue(SendRoute.platformToPlatform.isDecidedBySDKPreflight)
    }

    /// The routes the SDK's preflight decides, and how their lines word the spend.
    func testTheSDKPreflightDecidesPlatformToCoreAndToAPlatformAddress() {
        for route in allRoutes {
            switch route {
            case .platformToCore: XCTAssertEqual(route.checkedPlatformSpend, .withdrawal)
            case .platformToPlatform: XCTAssertEqual(route.checkedPlatformSpend, .transfer)
            default: XCTAssertNil(route.checkedPlatformSpend, "\(route)")
            }
            XCTAssertEqual(route.isDecidedBySDKPreflight, route.checkedPlatformSpend != nil, "\(route)")
            if route.isDecidedBySDKPreflight { XCTAssertFalse(route.hasAmountIndependentFee, "\(route)") }
        }
    }

    func testPlatformToIdentityIsTheObservedTopUpFeeInDuffs() async {
        let result = await estimate(.platformToIdentity, FakeSources())
        XCTAssertEqual(result, .fee(IdentityTopUpViewModel.observedTopUpTransitionFeeCredits / 1000))
    }

    /// An Identity withdrawal to Core carries the Core fee on top of the typed amount (#1606), so its fee is
    /// Platform's withdrawal minimum plus `WithdrawalCoreFee.feeCredits`.
    func testIdentityToCoreIsTheWithdrawalMinimumPlusTheCoreFeeInCredits() async {
        let result = await estimate(.identityToCore, FakeSources())
        let expected = await MainActor.run { IdentityWithdrawViewModel.estimatedWithdrawalFeeCredits }
        XCTAssertEqual(result, .fee(expected))
        XCTAssertEqual(result, .fee(IdentityWithdrawViewModel.minimumFeeCredits(target: .transparent)
                + WithdrawalCoreFee.feeCredits))
    }

    /// The reserve the internal transfer keeps and shows, not the consensus minimum the network charges above.
    func testIdentityToPlatformIsTheReserveKeptForTheTransferInCredits() async {
        let result = await estimate(.identityToPlatform, FakeSources())
        XCTAssertEqual(result, .fee(200_000_000)) // 0.002 DASH
        let reserve = await MainActor.run { IdentityWithdrawViewModel.feeReserveCredits(target: .platform) }
        XCTAssertEqual(result, .fee(reserve))
    }

    func testIdentityToIdentityIsTheCreditTransferMinimumInCredits() async {
        let result = await estimate(.identityToIdentity, FakeSources())
        XCTAssertEqual(result, .fee(100_000)) // STATE_TRANSITION_MIN_FEES_VERSION1 credit_transfer
    }

    func testEveryRouteGivesAFeeWhenTheEdgeAnswers() async {
        // Platform to Platform is priced by the SDK's preflight alone.
        for route in allRoutes where route != .platformToPlatform {
            let result = await estimate(route, FakeSources())
            guard case .fee(let fee, _) = result else { XCTFail("\(route): expected a fee, got \(result)"); continue }
            XCTAssertGreaterThan(fee, 0, "\(route): a zero fee is never assumed")
        }
    }

    // MARK: - No answer (AC-01b)

    func testEdgeBackedRoutesAreUnavailableNotZeroWhenTheirEdgeFails() async {
        let sources = FakeSources()
        sources.failEverything()
        for route in [SendRoute.coreToCore, .coreToShielded, .shieldedToCore, .shieldedToShielded,
                      .shieldedToPlatform, .shieldedToIdentity, .platformToCore, .platformToShielded] {
            let result = await estimate(route, sources)
            XCTAssertEqual(result, .unavailable, "\(route)")
            XCTAssertNotEqual(result, .fee(0), "\(route)")
        }
    }

    func testOnlyTheFailingEdgeMakesItsRoutesUnavailable() async {
        let sources = FakeSources()
        sources.coreFeeDuffs = nil
        let coreResult = await estimate(.coreToCore, sources)
        let shieldedResult = await estimate(.shieldedToShielded, sources)
        XCTAssertEqual(coreResult, .unavailable)
        XCTAssertEqual(shieldedResult, .fee(7_001))
    }

    func testAMissingShieldedKindIsUnavailableForRoutesThatNeedIt() async {
        let sources = FakeSources()
        sources.shieldedFeeCredits[.unshield] = nil
        let unshield = await estimate(.shieldedToPlatform, sources)
        let transfer = await estimate(.shieldedToShielded, sources)
        XCTAssertEqual(unshield, .unavailable)
        XCTAssertEqual(transfer, .fee(7_001))
    }

    func testAFeeThatOverflowsWhenTheAssetLockCostIsAddedIsUnavailable() async {
        let sources = FakeSources()
        sources.shieldedFeeCredits[.transfer] = UInt64.max
        let result = await estimate(.coreToShielded, sources)
        XCTAssertEqual(result, .unavailable)
    }

    func testRetryAsksTheEdgeAgainAndRecovers() async {
        let sources = FakeSources()
        let estimator = ExternalSendFeeEstimator(sources: sources)
        sources.coreFeeDuffs = nil
        let first = await estimator.estimate(route: .coreToCore, amount: amount)
        XCTAssertEqual(first, .unavailable)
        sources.coreFeeDuffs = 1_800
        let second = await estimator.estimate(route: .coreToCore, amount: amount)
        XCTAssertEqual(second, .fee(1_800))
        XCTAssertEqual(sources.coreAmounts.count, 2, "a failure is never cached")
    }

    func testEachCallReadsTheEdgeAgainSoTheLatestAmountIsEstimated() async {
        let sources = FakeSources()
        let estimator = ExternalSendFeeEstimator(sources: sources)
        _ = await estimator.estimate(route: .coreToCore, amount: 1_000)
        _ = await estimator.estimate(route: .coreToCore, amount: 2_000)
        XCTAssertEqual(sources.coreAmounts, [1_000, 2_000])
    }

    // MARK: - Fixed minimums

    func testIdentityRoutesNeedNoNetworkRead() async {
        let sources = FakeSources()
        for route in [SendRoute.identityToCore, .identityToPlatform, .identityToIdentity, .platformToPlatform] {
            _ = await estimate(route, sources)
        }
        XCTAssertEqual(sources.totalReads, 0)
    }
}
