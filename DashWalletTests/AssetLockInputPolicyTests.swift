//
//  AssetLockInputPolicyTests.swift
//  DashWalletTests
//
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

import XCTest
@testable import dashpay
import SwiftDashSDK

/// Pins the pre-check every Core-funded asset-lock route runs before building
/// a lock: an asset lock over 100 inputs is dropped by Dash Core and refused
/// by Platform (dashpay/platform#5513), so a lock the coins could only cover
/// with more inputs than the route's budget must be refused before anything
/// is built — and the SDK's own refusal must reach the same sheet.
final class AssetLockInputPolicyTests: XCTestCase {

    private typealias Policy = AssetLockInputPolicy

    /// Coin size well above the per-input fee step, so the input count a
    /// lock needs is set by the amount alone.
    private let coin: UInt64 = 1_000_000

    /// The lock amount that `inputs` coins of `coin` cover exactly, at the
    /// lowest fee the pre-check prices — so `inputs - 1` coins fall short.
    private func amountNeeding(inputs: Int) -> UInt64 {
        UInt64(inputs) * coin - Policy.minimumFeeDuffs(inputCount: inputs)
    }

    private func coins(_ count: Int) -> [UInt64] {
        Array(repeating: coin, count: count)
    }

    // MARK: - Budgets

    func testTheBudgetIsTheNetworkCap() {
        // Shielded locks included: the SDK resubmits an oversized one with a
        // ChainLock proof (dashpay/platform#5460).
        XCTAssertEqual(Policy.platformInputBudget, 100)
    }

    // MARK: - Input count against the budget

    func testHundredInputsFitAndHundredAndOneDoNotAtTheNetworkCap() {
        XCTAssertEqual(
            Policy.verdict(utxoValues: coins(150), amountDuffs: amountNeeding(inputs: 100), inputBudget: 100),
            .fits)
        XCTAssertEqual(
            Policy.verdict(utxoValues: coins(150), amountDuffs: amountNeeding(inputs: 101), inputBudget: 100),
            .needsConsolidation)
    }

    func testFiftyInputsFitAndFiftyOneDoNotAtABudgetOfFifty() {
        XCTAssertEqual(
            Policy.verdict(utxoValues: coins(150), amountDuffs: amountNeeding(inputs: 50), inputBudget: 50),
            .fits)
        XCTAssertEqual(
            Policy.verdict(utxoValues: coins(150), amountDuffs: amountNeeding(inputs: 51), inputBudget: 50),
            .needsConsolidation)
    }

    func testHundredAndOneCoinsOverTheCapAreFineWhenFewerCoverTheAmount() {
        // Only the coins the selection takes count, not the coins held.
        XCTAssertEqual(
            Policy.verdict(utxoValues: coins(101), amountDuffs: amountNeeding(inputs: 10), inputBudget: 100),
            .fits)
    }

    // MARK: - Largest first

    func testAFewLargeCoinsCoverTheAmountAheadOfManySmallOnes() {
        let values = Array(repeating: UInt64(100_000), count: 500) + [10_000_000_000, 10_000_000_000, 10_000_000_000]
        XCTAssertEqual(
            Policy.verdict(utxoValues: values.shuffled(), amountDuffs: 25_000_000_000, inputBudget: 100),
            .fits)
    }

    func testManySmallCoinsBehindOneLargeOneStillCountWhenNeeded() {
        // The large coin goes first, and the rest of the amount takes 150
        // small ones.
        let values = [5_000_000_000] + coins(200)
        let amount: UInt64 = 5_000_000_000 + 150 * coin - Policy.minimumFeeDuffs(inputCount: 151)
        XCTAssertEqual(
            Policy.verdict(utxoValues: values, amountDuffs: amount, inputBudget: 100),
            .needsConsolidation)
    }

    // MARK: - Fee

    func testTheFeePushesABorderlineAmountOverTheBudget() {
        // 100 coins hold the amount exactly, but not the fee on top of it.
        let amount = 100 * coin
        XCTAssertEqual(
            Policy.verdict(utxoValues: coins(100), amountDuffs: amount, inputBudget: 100),
            .insufficientFunds)
        XCTAssertEqual(
            Policy.verdict(utxoValues: coins(150), amountDuffs: amount, inputBudget: 100),
            .needsConsolidation)
    }

    func testFeeGrowsWithEachInput() {
        XCTAssertGreaterThan(Policy.estimatedFeeDuffs(inputCount: 101), Policy.estimatedFeeDuffs(inputCount: 100))
        XCTAssertGreaterThan(Policy.minimumFeeDuffs(inputCount: 101), Policy.minimumFeeDuffs(inputCount: 100))
        XCTAssertGreaterThan(
            Policy.estimatedFeeDuffs(inputCount: 1),
            SwiftDashSDKTransactionSender.estimatedFee(inputCount: 1))
    }

    func testTheLowestFeeIsTheNoChangeAssetLock() {
        // key-wallet's one-credit asset lock without change: 81 bytes + 148 per input,
        // at 100 duffs per byte.
        XCTAssertEqual(Policy.minimumFeeDuffs(inputCount: 100), (81 + 100 * 148) * 100)
        XCTAssertLessThan(Policy.minimumFeeDuffs(inputCount: 100), Policy.estimatedFeeDuffs(inputCount: 100))
    }

    func testALegalHundredInputLockAtTheBoundaryIsNotRefused() {
        // 100 coins of 10,000,000 fund 998,510,000 without change (fee
        // 1,488,100, surplus 1,900); only a fee priced with change would need
        // a 101st.
        let values = Array(repeating: UInt64(10_000_000), count: 101)
        XCTAssertEqual(Policy.verdict(utxoValues: values, amountDuffs: 998_510_000, inputBudget: 100), .fits)
    }

    // MARK: - Insufficient funds

    func testCoinsThatCannotCoverTheLockAreLeftToTheSDK() {
        XCTAssertEqual(
            Policy.verdict(utxoValues: coins(10), amountDuffs: 10 * coin, inputBudget: 100),
            .insufficientFunds)
        XCTAssertEqual(
            Policy.verdict(utxoValues: [], amountDuffs: 1, inputBudget: 100),
            .insufficientFunds)
    }

    func testAnAmountThatOverflowsWithTheFeeIsInsufficient() {
        XCTAssertEqual(
            Policy.verdict(utxoValues: [UInt64.max], amountDuffs: UInt64.max, inputBudget: 100),
            .insufficientFunds)
    }

    // MARK: - Whole-balance drain

    func testADrainCountsEveryFinalCoin() {
        XCTAssertEqual(Policy.drainVerdict(finalCount: 100, inputBudget: 100), .fits)
        XCTAssertEqual(Policy.drainVerdict(finalCount: 101, inputBudget: 100), .needsConsolidation)
        XCTAssertEqual(Policy.drainVerdict(finalCount: 0, inputBudget: 100), .insufficientFunds)
    }

    // MARK: - After combining

    func testCombiningTheBip44CoinsMakesTheLockFit() {
        let amount = amountNeeding(inputs: 101)
        XCTAssertEqual(Policy.verdict(utxoValues: coins(150), amountDuffs: amount, inputBudget: 100), .needsConsolidation)
        XCTAssertEqual(
            Policy.verdictAfterCombining(combinable: coins(150), other: [], amountDuffs: amount, inputBudget: 100),
            .fits)
    }

    func testCoinsOutsideBip44StillNeedTooManyInputsAfterCombining() {
        // Most coins arrived as DashPay contact payments; combining the two
        // BIP44 coins cannot bring the lock under the cap.
        XCTAssertEqual(
            Policy.verdictAfterCombining(
                combinable: coins(2), other: coins(120), amountDuffs: amountNeeding(inputs: 110), inputBudget: 100),
            .needsConsolidation)
    }

    func testADrainCountsTheCombinedCoinsAsOne() {
        XCTAssertEqual(
            Policy.verdictAfterCombining(combinable: coins(150), other: coins(30), amountDuffs: nil, inputBudget: 100),
            .fits)
        XCTAssertEqual(
            Policy.verdictAfterCombining(combinable: coins(150), other: coins(100), amountDuffs: nil, inputBudget: 100),
            .needsConsolidation)
    }

    func testCombineIsNotOfferedWhenTheCombinedCoinWouldFallShort() {
        // 101 coins hold the lock, but once combined the consolidation fee
        // leaves too little for it.
        let amount: UInt64 = 99_493_400
        XCTAssertEqual(Policy.verdict(utxoValues: coins(101), amountDuffs: amount, inputBudget: 100), .needsConsolidation)
        XCTAssertEqual(
            Policy.verdictAfterCombining(combinable: coins(101), other: [], amountDuffs: amount, inputBudget: 100),
            .insufficientFunds)
    }

    func testTheConsolidationFeeCoversEveryTransaction() {
        let fee = SwiftDashSDKTransactionSender.estimatedFee
        XCTAssertEqual(Policy.consolidationFeeDuffs(coinCount: 150), fee(150))
        XCTAssertEqual(Policy.consolidationFeeDuffs(coinCount: 1_200), 3 * fee(400))
        XCTAssertEqual(Policy.consolidationFeeDuffs(coinCount: 1), 0)
    }

    func testAnAwaitedOutputSpentElsewhereIsNoLongerAwaited() {
        let seenAndGone = Data([1]), present = Data([2]), notSeenYet = Data([3])
        XCTAssertEqual(
            CoreCoinConsolidationViewModel.stillAwaited(
                [seenAndGone, present, notSeenYet], present: [present], observed: [seenAndGone, present]),
            [present, notSeenYet])
    }

    func testCombiningLeavesOneCoinPerTransactionLessItsFee() {
        // 1 200 coins take three transactions of 400 inputs.
        let combined = Policy.combinedValues(coins(1_200))
        XCTAssertEqual(combined.count, 3)
        XCTAssertEqual(combined, Array(
            repeating: 400 * coin - SwiftDashSDKTransactionSender.estimatedFee(inputCount: 400), count: 3))
        XCTAssertEqual(Policy.combinedValues([coin]), [coin])
    }

    // MARK: - The SDK's refusal

    private typealias Limit = AssetLockInputLimit

    private let check = AssetLockInputLimit.Check(amountDuffs: 1_000_000, inputBudget: 100)

    /// The SDK's input-limit refusal as Rust classes a fresh build's: not sent.
    private func refusal(_ message: String) -> PlatformWalletError {
        .assetLockTooManyInputs(message, payment: PlatformPaymentClass(delivery: .notSent, isRetryable: false))
    }

    func testTheSDKRefusalIsFFICodeSixty() {
        XCTAssertEqual(PlatformWalletResultCode.errorAssetLockTooManyInputs.rawValue, 60)
        XCTAssertTrue(Limit.isTooManyInputs(refusal("121 inputs, max 100")))
    }

    /// An unclassified refusal proves nothing sent (`SpendFailureProof`), so combining coins is never offered for it.
    func testAnUnclassifiedRefusalIsNotTheInputLimit() {
        XCTAssertFalse(Limit.isTooManyInputs(PlatformWalletError.assetLockTooManyInputs("121 inputs, max 100")))
        XCTAssertNil(Limit.check(for: PlatformWalletError.assetLockTooManyInputs("x")))
    }

    func testOtherAssetLockErrorsAreNotTheInputLimit() {
        XCTAssertFalse(Limit.isTooManyInputs(PlatformWalletError.assetLockInsufficientFunds("short")))
        XCTAssertFalse(Limit.isTooManyInputs(PlatformWalletError.noSelectableInputs("none")))
        XCTAssertFalse(Limit.isTooManyInputs(
            ShieldedTransferCoordinator.CoordinatorError.transferFailed(PlatformWalletError.coreInsufficientFunds("short"))))
        XCTAssertNil(Limit.check(for: PlatformWalletError.assetLockInsufficientFunds("short")))
    }

    func testTheRefusalIsRecognisedThroughTheCoordinatorsWrappers() {
        let sdk = refusal("121 inputs, max 100")
        XCTAssertTrue(Limit.isTooManyInputs(ShieldedTransferCoordinator.CoordinatorError.transferFailed(sdk)))
        XCTAssertTrue(Limit.isTooManyInputs(DWIdentityRegistrationCoordinator.CoordinatorError.identityRegistration(sdk)))
        XCTAssertTrue(Limit.isTooManyInputs(DWIdentityRegistrationCoordinator.CoordinatorError.identityTopUp(sdk)))
        XCTAssertTrue(Limit.isTooManyInputs(DWIdentityRegistrationCoordinator.CoordinatorError.purchase(sdk)))
        XCTAssertFalse(Limit.isTooManyInputs(DWIdentityRegistrationCoordinator.CoordinatorError.dpnsRegistration(sdk)))
    }

    func testTheRefusalSurvivesTheRegistrationBridge() {
        // `DWIdentityRegistrationBridge` hands the create screen an NSError.
        let bridged = DWIdentityRegistrationCoordinator.CoordinatorError.identityRegistration(
            Limit.TooManyInputsError(check: check)) as NSError
        XCTAssertEqual(Limit.check(for: bridged), check)
        XCTAssertEqual(bridged.localizedDescription, Limit.message)
    }

    func testARefusalCarriesTheLockToRecheck() {
        let wrapped = ShieldedTransferCoordinator.CoordinatorError.transferFailed(Limit.TooManyInputsError(check: check))
        XCTAssertEqual(Limit.check(for: wrapped), check)
        // An SDK refusal no route mapped re-checks as a drain within the cap.
        XCTAssertEqual(
            Limit.check(for: refusal("x")),
            .drain(inputBudget: Policy.platformInputBudget))
    }

    func testTheRefusalReadsAsTheSharedMessage() {
        XCTAssertEqual(Limit.TooManyInputsError(check: check).localizedDescription, Limit.message)
        XCTAssertEqual(
            DWIdentityRegistrationCoordinator.CoordinatorError
                .identityTopUp(Limit.TooManyInputsError(check: check)).localizedDescription,
            Limit.message)
        XCTAssertEqual(Limit.userMessage(for: refusal("x")), Limit.message)
    }

    func testMappingRefusalTurnsTheSDKErrorIntoTheCarriedCheck() async {
        do {
            _ = try await Limit.mappingRefusal(check) { [refusal] () async throws -> Int in
                throw refusal("x")
            }
            XCTFail("expected the refusal")
        } catch {
            XCTAssertEqual((error as? Limit.TooManyInputsError)?.check, check)
        }
        do {
            _ = try await Limit.mappingRefusal(check) { () async throws -> Int in
                throw PlatformWalletError.assetLockInsufficientFunds("short")
            }
            XCTFail("expected the error")
        } catch {
            XCTAssertFalse(error is Limit.TooManyInputsError)
        }
    }

    /// A refusal the wallet classes as a payment that may have left (a resumed tracked lock) is not the input limit:
    /// it keeps its class through `mappingRefusal`, and no surface offers to combine coins and fund another lock.
    func testARefusalClassedMaybeSentIsNotTheInputLimit() async {
        let held = PlatformPaymentClass(
            delivery: .lockHeld(AssetLockBuiltOutPoint(rawBytes: Data(repeating: 0xab, count: 36))!), isRetryable: false)
        for payment in [PlatformPaymentClass.maybeSent, held] {
            let refusal = PlatformWalletError.assetLockTooManyInputs("x", payment: payment)
            XCTAssertFalse(Limit.isTooManyInputs(refusal))
            XCTAssertFalse(Limit.isTooManyInputs(ShieldedTransferCoordinator.CoordinatorError.transferFailed(refusal)))
            do {
                _ = try await Limit.mappingRefusal(check) { () async throws -> Int in throw refusal }
                XCTFail("expected the refusal")
            } catch {
                XCTAssertEqual((error as? PlatformWalletError)?.delivery, payment.delivery, "thrown as it came")
            }
        }
        for isRetryable in [false, true] {
            let classedNotSent = PlatformWalletError.assetLockTooManyInputs(
                "x", payment: PlatformPaymentClass(delivery: .notSent, isRetryable: isRetryable))
            XCTAssertTrue(Limit.isTooManyInputs(classedNotSent))
            do {
                _ = try await Limit.mappingRefusal(check) { () async throws -> Int in throw classedNotSent }
                XCTFail("expected the refusal")
            } catch {
                XCTAssertTrue(error is Limit.TooManyInputsError, "a fresh build's refusal is the input limit")
            }
        }
    }

    /// A drain the wallet reports not sent ends with the input limit only when its refusal is not classed as a payment
    /// that may have left; that one, and any other failure, reaches the outcome as it came.
    func testADrainNotSentFailureKeepsAMaybeSentClass() {
        typealias Coordinator = ShieldedTransferCoordinator
        let fresh = PlatformWalletError.assetLockTooManyInputs(
            "x", payment: PlatformPaymentClass(delivery: .notSent, isRetryable: false))
        XCTAssertTrue(Coordinator.drainNotSentFailure(fresh) is Limit.TooManyInputsError)
        XCTAssertTrue(Coordinator.drainNotSentFailure(PlatformWalletError.assetLockTooManyInputs("x"))
            is Limit.TooManyInputsError)
        let held = PlatformPaymentClass(
            delivery: .lockHeld(AssetLockBuiltOutPoint(rawBytes: Data(repeating: 0xab, count: 36))!), isRetryable: false)
        for payment in [PlatformPaymentClass.maybeSent, held] {
            let resumed = PlatformWalletError.assetLockTooManyInputs("x", payment: payment)
            let failure = Coordinator.drainNotSentFailure(resumed)
            XCTAssertEqual((failure as? PlatformWalletError)?.delivery, payment.delivery, "thrown as it came")
            guard case .inFlight = SendOutcome(error: failure) else { return XCTFail("a Retry could fund a second lock") }
        }
        XCTAssertTrue(Coordinator.drainNotSentFailure(nil) is CoreShieldedDrainService.ServiceError)
        XCTAssertEqual((Coordinator.drainNotSentFailure(PlatformWalletError.walletOperation("x")) as? PlatformWalletError)?
            .delivery, nil)
    }
    /// The miner fee shown with a Core-funded lock is priced for the fewest of
    /// the largest coins that cover the lock plus that fee.
    func testLockFeeCountsTheInputsTheLockNeeds() {
        let one = AssetLockInputPolicy.estimatedFeeDuffs(inputCount: 1)
        let two = AssetLockInputPolicy.estimatedFeeDuffs(inputCount: 2)
        XCTAssertEqual(AssetLockInputPolicy.lockFeeDuffs(utxoValues: [50_000_000, 10_000_000], amountDuffs: 30_000_000), one)
        XCTAssertEqual(AssetLockInputPolicy.lockFeeDuffs(utxoValues: [20_000_000, 20_000_000], amountDuffs: 30_000_000), two)
        XCTAssertNil(AssetLockInputPolicy.lockFeeDuffs(utxoValues: [10_000_000], amountDuffs: 30_000_000))
    }

    /// A coin that covers the lock without change but not with it: the lock
    /// is built change-free and its whole surplus is the fee.
    func testLockFeeWithoutRoomForChangeIsTheWholeSurplus() {
        let noChange = AssetLockInputPolicy.minimumFeeDuffs(inputCount: 1)
        let withChange = AssetLockInputPolicy.estimatedFeeDuffs(inputCount: 1)
        let coin: UInt64 = 1_000_000
        XCTAssertEqual(
            AssetLockInputPolicy.lockFeeDuffs(utxoValues: [coin], amountDuffs: coin - noChange), noChange)
        XCTAssertEqual(
            AssetLockInputPolicy.lockFeeDuffs(utxoValues: [coin], amountDuffs: coin - withChange - 100), withChange + 100)
        XCTAssertEqual(
            AssetLockInputPolicy.lockFeeDuffs(
                utxoValues: [coin], amountDuffs: coin - withChange - AssetLockInputPolicy.dustThresholdDuffs - 1),
            withChange)
        XCTAssertNil(AssetLockInputPolicy.lockFeeDuffs(utxoValues: [coin], amountDuffs: coin - noChange + 1))
    }

    /// Max locks every coin with no change, and that lock has a fee to show.
    func testMaxLockSpendsEveryCoinWithoutChange() {
        let values: [UInt64] = [700_000, 300_000]
        let fee = AssetLockInputPolicy.minimumFeeDuffs(inputCount: 2)
        let max = AssetLockInputPolicy.maxLockDuffs(utxoValues: values)
        XCTAssertEqual(max, 1_000_000 - fee)
        XCTAssertEqual(AssetLockInputPolicy.lockFeeDuffs(utxoValues: values, amountDuffs: max), fee)
        XCTAssertEqual(AssetLockInputPolicy.maxLockDuffs(utxoValues: []), 0)
        XCTAssertEqual(AssetLockInputPolicy.maxLockDuffs(utxoValues: [AssetLockInputPolicy.minimumFeeDuffs(inputCount: 1)]), 0)
    }

    /// After the SDK refuses a lock over its fee ceiling, the next
    /// confirmation of that lock over the same coins shows the SDK's fee;
    /// another lock or other coins go back to the estimate.
    @MainActor
    func testRefusedFeeReplacesTheEstimateForThatLockAndCoins() {
        AssetLockFeeQuote.resetForTesting()
        defer { AssetLockFeeQuote.resetForTesting() }
        let coins: [UInt64] = [300_000, 700_000]
        let lock: UInt64 = 500_000
        let estimate = AssetLockInputPolicy.lockFeeDuffs(utxoValues: coins, amountDuffs: lock)
        XCTAssertEqual(AssetLockFeeQuote.feeDuffs(lockDuffs: lock, finalCoinValues: coins), estimate)

        AssetLockFeeQuote.recordRefusal(lockDuffs: lock, feeDuffs: 45_000, finalCoinValues: coins)
        XCTAssertEqual(AssetLockFeeQuote.feeDuffs(lockDuffs: lock, finalCoinValues: coins.reversed()), 45_000)
        XCTAssertEqual(
            AssetLockFeeQuote.feeDuffs(lockDuffs: lock + 1, finalCoinValues: coins),
            AssetLockInputPolicy.lockFeeDuffs(utxoValues: coins, amountDuffs: lock + 1))
        XCTAssertEqual(
            AssetLockFeeQuote.feeDuffs(lockDuffs: lock, finalCoinValues: coins + [50_000]),
            AssetLockInputPolicy.lockFeeDuffs(utxoValues: coins + [50_000], amountDuffs: lock))
    }

    func testOnlyTheFeeCeilingRefusalCarriesARefusedFee() {
        XCTAssertEqual(
            AssetLockFeeQuote.refusedFeeDuffs(
                PlatformWalletError.assetLockFeeAboveCeiling(feeDuffs: 45_000, maxFeeDuffs: 30_000)),
            45_000)
        XCTAssertNil(AssetLockFeeQuote.refusedFeeDuffs(PlatformWalletError.unknown("other")))
    }

    /// Send's Core → Shielded message and its Continue gate read the same
    /// coins: every amount without a lock miner fee quote is above the
    /// ceiling the message names, and every amount with one is within it.
    @MainActor
    func testEveryCoreToShieldedAmountWithoutAFeeQuoteIsAboveTheMessageCeiling() {
        AssetLockFeeQuote.resetForTesting()
        let poolFeeDuffs: UInt64 = 50_000
        for coins: [UInt64] in [[10_000_000], [5_000_000, 3_000_000], [4_000_000, 1_000_000, 600_000],
                                [10_000_000, 1_000], [5_000_000, 3_000_000, 500]] {
            let ceiling = SendViewModel.coreToShieldedCeilingDuffs(
                spendableDuffs: .max, finalCoinValues: coins, poolFeeDuffs: poolFeeDuffs)
            let total = coins.reduce(0, +)
            for amountDuffs in stride(from: total - 200_000, through: total, by: 100) {
                let quote = AssetLockFeeQuote.feeDuffs(
                    lockDuffs: amountDuffs + poolFeeDuffs, finalCoinValues: coins)
                XCTAssertEqual(quote == nil, amountDuffs > ceiling, "coins \(coins), amount \(amountDuffs)")
            }
        }
    }

    /// One coin whose lock would leave 21,000 duffs: more than an ordinary
    /// one-input send reserves, less than the lock's minimum miner fee. The
    /// amount has no quote, and the message names the shortfall.
    @MainActor
    func testALockLeavingLessThanItsMinerFeeIsNamedAsAShortfall() {
        AssetLockFeeQuote.resetForTesting()
        let coin: UInt64 = 10_000_000
        let poolFeeDuffs: UInt64 = 50_000
        let amountDuffs = coin - poolFeeDuffs - 21_000
        XCTAssertNil(AssetLockFeeQuote.feeDuffs(lockDuffs: amountDuffs + poolFeeDuffs, finalCoinValues: [coin]))
        XCTAssertGreaterThan(amountDuffs, SendViewModel.coreToShieldedCeilingDuffs(
            spendableDuffs: coin, finalCoinValues: [coin], poolFeeDuffs: poolFeeDuffs))
    }

    /// A final coin worth less than its own input fee: the lock the larger
    /// coin funds alone has a quote, and the message ceiling admits it.
    @MainActor
    func testACoinBelowItsInputFeeDoesNotLowerTheMessageCeiling() {
        AssetLockFeeQuote.resetForTesting()
        let coins: [UInt64] = [10_000_000, 1_000]
        let poolFeeDuffs: UInt64 = 50_000
        let amountDuffs: UInt64 = 9_970_000 - poolFeeDuffs
        XCTAssertNotNil(AssetLockFeeQuote.feeDuffs(lockDuffs: amountDuffs + poolFeeDuffs, finalCoinValues: coins))
        XCTAssertLessThanOrEqual(amountDuffs, SendViewModel.coreToShieldedCeilingDuffs(
            spendableDuffs: .max, finalCoinValues: coins, poolFeeDuffs: poolFeeDuffs))
        XCTAssertEqual(AssetLockInputPolicy.maxLockDuffs(utxoValues: coins),
                       AssetLockInputPolicy.maxLockDuffs(utxoValues: [10_000_000]))
    }

    /// A pending coin worth less than its input fee does not make a lock the
    /// final coin cannot fund fundable once it confirms.
    func testAPendingCoinBelowItsInputFeeDoesNotFundTheLockOnceFinal() {
        let lockDuffs: UInt64 = 9_979_000
        XCTAssertLessThan(AssetLockInputPolicy.maxLockDuffs(utxoValues: [10_000_000]), lockDuffs)
        let smallPending = AssetLockFeeQuote.PooledCoins(finalValues: [10_000_000], allValues: [10_000_000, 1_000])
        XCTAssertFalse(smallPending.fundsOnceFinal(lockDuffs: lockDuffs))
        let largePending = AssetLockFeeQuote.PooledCoins(finalValues: [10_000_000], allValues: [10_000_000, 100_000])
        XCTAssertTrue(largePending.fundsOnceFinal(lockDuffs: lockDuffs))
    }
}

/// `SpendFailureProof`: before the spend call every failure proves nothing was
/// sent; after it only Rust's `.notSent` class does, wrapped or not.
final class SpendFailureProofTests: XCTestCase {
    private typealias Limit = AssetLockInputLimit
    private let notSent = PlatformPaymentClass(delivery: .notSent, isRetryable: true)
    private let check = AssetLockInputLimit.Check(amountDuffs: 1_000, inputBudget: 100)

    /// Before the spend call a failure proves nothing was sent, unless Rust classes it as a payment that may have left
    /// or a lock it holds: Rust's class outranks where the app thinks the attempt was.
    func testBeforeTheSpendCallOnlyAnUnclassedOrNotSentFailureProvesNothingWasSent() {
        let provesIt: [Error] = [
            NSError(domain: "test", code: 1),
            ShieldedTransferCoordinator.CoordinatorError.noWallet,
            ShieldedTransferCoordinator.CoordinatorError.transferFailed(NSError(domain: "test", code: 2)),
            PlatformWalletError.walletOperation("unclassified"),
            PlatformWalletError.walletOperation("not sent", payment: notSent),
        ]
        for error in provesIt {
            XCTAssertTrue(SpendFailureProof.sentNothing(error, afterSpendCall: false), "\(error)")
        }
        let lock = AssetLockBuiltOutPoint(rawBytes: Data(repeating: 0xab, count: 36))!
        let classedLeft: [Error] = [
            PlatformWalletError.walletOperation("maybe sent", payment: .maybeSent),
            ShieldedTransferCoordinator.CoordinatorError.transferFailed(
                PlatformWalletError.walletOperation("lock held", payment: PlatformPaymentClass(
                    delivery: .lockHeld(lock), isRetryable: false))),
        ]
        for error in classedLeft {
            XCTAssertFalse(SpendFailureProof.sentNothing(error, afterSpendCall: false), "\(error)")
        }
    }

    func testAfterTheSpendCallOnlyRustsNotSentClassProvesIt() {
        XCTAssertTrue(SpendFailureProof.sentNothing(
            PlatformWalletError.assetLockFeeAboveCeiling(feeDuffs: 30_000, maxFeeDuffs: 22_600, payment: notSent),
            afterSpendCall: true))
        XCTAssertTrue(SpendFailureProof.sentNothing(
            ShieldedTransferCoordinator.CoordinatorError.transferFailed(
                PlatformWalletError.walletOperation("refused", payment: notSent)),
            afterSpendCall: true), "a wrapped SDK refusal keeps its class")
        XCTAssertFalse(SpendFailureProof.sentNothing(
            PlatformWalletError.walletOperation("refused", payment: .maybeSent), afterSpendCall: true))
        XCTAssertFalse(SpendFailureProof.sentNothing(
            PlatformWalletError.walletOperation("unclassified"), afterSpendCall: true))
        XCTAssertFalse(SpendFailureProof.sentNothing(NSError(domain: "test", code: 1), afterSpendCall: true))
        XCTAssertFalse(SpendFailureProof.sentNothing(
            ShieldedTransferCoordinator.CoordinatorError.assetLockFeeRose(feeDuffs: 30_000), afterSpendCall: true),
            "the app's own case carries no class; the coordinator passes the SDK error's")
    }

    func testTheInputLimitRefusalKeepsTheClassOfTheSDKRefusal() async {
        for (payment, sentNothing) in [(notSent, true), (PlatformPaymentClass.maybeSent, false)] {
            do {
                _ = try await Limit.mappingRefusal(check) { () async throws -> Int in
                    throw PlatformWalletError.assetLockTooManyInputs("x", payment: payment)
                }
                XCTFail("expected the refusal")
            } catch {
                // A not-sent refusal becomes the input limit; a maybe-sent one is thrown as it came (#1642).
                let delivery = (error as? Limit.TooManyInputsError)?.delivery ?? (error as? PlatformWalletError)?.delivery
                XCTAssertEqual(delivery, payment.delivery)
                XCTAssertEqual(SpendFailureProof.sentNothing(error, afterSpendCall: true), sentNothing)
            }
        }
        XCTAssertFalse(SpendFailureProof.sentNothing(Limit.TooManyInputsError(check: check), afterSpendCall: true),
                       "a refusal with no class proves nothing after the spend call")
    }

    /// A not-sent refusal another payment may have caused proves nothing: that payment may be this one.
    func testANotSentRefusalAnotherPaymentMayCauseProvesNothing() {
        for blocked in [PlatformWalletError.shieldedTipPending("pending", payment: notSent),
                        .shieldedBalanceHeld("held", payment: notSent),
                        .unfinishedAssetLocks(outPoints: ["aa:0"], payment: notSent)] {
            XCTAssertTrue(blocked.mayBeBlockedByAnotherPayment)
            XCTAssertFalse(SpendFailureProof.sentNothing(blocked, afterSpendCall: true))
            XCTAssertTrue(SpendFailureProof.sentNothing(blocked, afterSpendCall: false), "before the call nothing was sent")
        }
        let fold = PlatformWalletError.walletOperation(
            "refused", payment: PlatformPaymentClass(delivery: .notSent, isRetryable: false))
        XCTAssertFalse(SpendFailureProof.sentNothing(fold, afterSpendCall: true), "a fold code Rust will not rerun")
    }

    /// A Max drain the wallet reports not sent proves it by its own verdict, unless its error is classed as a payment
    /// that may have left or another payment may have caused it: the same rule as every other proof.
    func testADrainNotSentProvesNothingSentByTheSameRule() {
        typealias Coordinator = ShieldedTransferCoordinator
        XCTAssertTrue(Coordinator.drainNotSentProvesNothingSent(nil))
        XCTAssertTrue(Coordinator.drainNotSentProvesNothingSent(PlatformWalletError.assetLockTooManyInputs("x")))
        XCTAssertTrue(Coordinator.drainNotSentProvesNothingSent(
            PlatformWalletError.assetLockTooManyInputs("x", payment: notSent)))
        XCTAssertFalse(Coordinator.drainNotSentProvesNothingSent(
            PlatformWalletError.assetLockTooManyInputs("x", payment: .maybeSent)))
        XCTAssertFalse(Coordinator.drainNotSentProvesNothingSent(
            Coordinator.CoordinatorError.transferFailed(PlatformWalletError.shieldedTipPending("p", payment: notSent))))
    }

    /// FFI 98 on the Platform top-up is "removed before send" only when Rust classes it not sent.
    func testRemovedBeforeSendNeedsTheNotSentClass() {
        XCTAssertTrue(IdentityTopUpFromAddresses.isRemovedBeforeSend(PlatformWalletError.notFound("x", payment: notSent)))
        XCTAssertFalse(IdentityTopUpFromAddresses.isRemovedBeforeSend(PlatformWalletError.notFound("x")))
        XCTAssertFalse(IdentityTopUpFromAddresses.isRemovedBeforeSend(
            PlatformWalletError.notFound("x", payment: .maybeSent)))
    }

    // MARK: The coordinator's proof

    private typealias Coordinator = ShieldedTransferCoordinator

    func testALockHeldForThePaymentNeverProvesNothingWasSent() {
        let refusal = PlatformWalletError.walletOperation("refused", payment: notSent)
        XCTAssertTrue(Coordinator.failureProvesNothingSent(refusal, spendCalled: true, lockHeld: false, proven: nil))
        XCTAssertFalse(Coordinator.failureProvesNothingSent(refusal, spendCalled: true, lockHeld: true, proven: nil),
                       "a resume, or a fresh build that reported its lock")
        XCTAssertFalse(Coordinator.failureProvesNothingSent(refusal, spendCalled: true, lockHeld: true, proven: true))
    }

    func testARouteProofStandsInForTheReplacedSDKError() {
        let feeRose = Coordinator.CoordinatorError.assetLockFeeRose(feeDuffs: 30_000)
        XCTAssertTrue(Coordinator.failureProvesNothingSent(feeRose, spendCalled: true, lockHeld: false, proven: true))
        XCTAssertFalse(Coordinator.failureProvesNothingSent(feeRose, spendCalled: true, lockHeld: false, proven: nil))
    }

    func testAPlatformAddressHelperRefusalComesBeforeItsSDKCall() {
        let refusal = Coordinator.CoordinatorError.transferFailed(PlatformAddressSyncCoordinator.SendError.coordinatorNotReady)
        XCTAssertTrue(Coordinator.failureProvesNothingSent(refusal, spendCalled: true, lockHeld: false, proven: nil))
        XCTAssertTrue(Coordinator.failureAllowsSendingAgain(
            refusal, spendCalled: true, lockHeld: false, proven: nil, retryable: nil))
    }

    /// The address read before `withdraw`/`transfer` is local: its failure
    /// comes back as a `SendError`, so it settles as sent-nothing.
    func testAnUnreadablePlatformAddressStoreSentNothing() {
        let refusal = Coordinator.CoordinatorError.transferFailed(PlatformAddressSyncCoordinator.SendError.addressesUnreadable)
        XCTAssertTrue(Coordinator.failureProvesNothingSent(refusal, spendCalled: true, lockHeld: false, proven: nil))
        XCTAssertTrue(Coordinator.failureAllowsSendingAgain(
            refusal, spendCalled: true, lockHeld: false, proven: nil, retryable: nil))
    }

    /// The own address a Core lock would credit is chosen before the SDK call.
    func testShouldProveNothingWasSentWhenNoOwnAddressCouldBeChosen() {
        let refusal = Coordinator.CoordinatorError.transferFailed(PlatformRecipientPolicy.OwnFundingRefusal.versionUnknown)
        XCTAssertTrue(Coordinator.failureProvesNothingSent(refusal, spendCalled: true, lockHeld: false, proven: nil))
        XCTAssertTrue(Coordinator.failureAllowsSendingAgain(
            refusal, spendCalled: true, lockHeld: false, proven: nil, retryable: nil))
        XCTAssertFalse(Coordinator.failureProvesNothingSent(refusal, spendCalled: true, lockHeld: true, proven: nil))
    }

    /// The network's refusal of a retired address arrives after the spend
    /// call (Shielded → Platform) and the app's own before it.
    func testShouldAskForAnotherAddressAndNotOfferARetryWhenTheRecipientIsRefused() {
        typealias Refusal = PlatformRecipientPolicy.Refusal
        for (refusal, retryable) in [(Refusal.retired, false), (.notActiveYet, false), (.versionUnknown, true)] {
            for error in [refusal, Coordinator.CoordinatorError.transferFailed(refusal)] as [Error] {
                for spendCalled in [false, true] {
                    XCTAssertTrue(Coordinator.failureProvesNothingSent(
                        error, spendCalled: spendCalled, lockHeld: false, proven: nil), "\(error)")
                    XCTAssertEqual(Coordinator.failureAllowsSendingAgain(
                        error, spendCalled: spendCalled, lockHeld: false, proven: nil, retryable: nil), retryable, "\(error)")
                }
            }
        }
    }

    /// The proof is each case's own answer, not the error's type.
    func testAPlatformAddressRefusalProvesNoSendByItsCase() {
        typealias SendError = PlatformAddressSyncCoordinator.SendError
        let all: [SendError] = [.coordinatorNotReady, .noFundedAddress, .addressesUnreadable, .invalidDestination,
                                .p2shNotSupported, .noPlatformReceiveAddress, .invalidAmount,
                                .mnemonicUnavailable, .keyDecodeFailed("x")]
        for refusal in all {
            let wrapped = Coordinator.CoordinatorError.transferFailed(refusal)
            XCTAssertEqual(Coordinator.failureProvesNothingSent(wrapped, spendCalled: true, lockHeld: false, proven: nil),
                           refusal.isRaisedBeforeItsSDKCall, "\(refusal)")
            XCTAssertEqual(Coordinator.sdkAllowsRunningAgain(wrapped), refusal.isRaisedBeforeItsSDKCall, "\(refusal)")
        }
    }

    // MARK: Sending again

    private var maybeSent: PlatformWalletError { .walletOperation("timed out", payment: .maybeSent) }

    func testAPaymentIsSentAgainOnlyWhereRustAllowsRunningItAgain() {
        let retryable = PlatformWalletError.walletOperation("transient", payment: notSent)
        let final = PlatformWalletError.walletOperation(
            "pending", payment: PlatformPaymentClass(delivery: .notSent, isRetryable: false))
        XCTAssertTrue(Coordinator.failureAllowsSendingAgain(retryable, spendCalled: true, lockHeld: false, proven: nil, retryable: nil))
        XCTAssertFalse(Coordinator.failureAllowsSendingAgain(final, spendCalled: true, lockHeld: false, proven: nil, retryable: nil),
                       "sent nothing, but running it again is not allowed")
        XCTAssertTrue(Coordinator.failureAllowsSendingAgain(final, spendCalled: false, lockHeld: false, proven: nil, retryable: nil),
                      "a refusal before the spend call")
        XCTAssertTrue(Coordinator.failureAllowsSendingAgain(
            Coordinator.CoordinatorError.assetLockFeeRose(feeDuffs: 30_000),
            spendCalled: true, lockHeld: false, proven: true, retryable: true),
            "a new confirmation at the raised fee")
        XCTAssertFalse(Coordinator.failureAllowsSendingAgain(
            final, spendCalled: true, lockHeld: false, proven: true, retryable: false),
            "a route proof does not override Rust's retry flag")
        XCTAssertFalse(Coordinator.failureAllowsSendingAgain(retryable, spendCalled: true, lockHeld: true, proven: nil, retryable: nil))
    }

}
