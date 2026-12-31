import Foundation
import SwiftDashSDK
import XCTest
@testable import dashpay

/// Every withdrawal to Core pays the Core fee out of what it withdraws. The
/// amount the user enters (and Max) is what the Core recipient receives, so
/// each route submits that amount plus the fee and shows the fee with it.
@MainActor
final class WithdrawalCoreFeeTests: XCTestCase {
    private var fee: UInt64 { WithdrawalCoreFee.feeCredits }

    // MARK: The fee

    func testFeeIsTheAssetUnlockSizeAtTheSDKsDefaultRate() {
        XCTAssertEqual(WithdrawalCoreFee.ratePerByte, WithdrawalFees.defaultCoreFeePerByte)
        XCTAssertEqual(WithdrawalCoreFee.assetUnlockTxBytes, 190)
        XCTAssertEqual(WithdrawalCoreFee.feeDuffs, 190 * UInt64(WithdrawalFees.defaultCoreFeePerByte))
        XCTAssertEqual(WithdrawalCoreFee.feeCredits, WithdrawalCoreFee.feeDuffs * 1000)
        XCTAssertGreaterThan(WithdrawalCoreFee.feeDuffs, 190, "The SDK's default rate is above 1 duff/byte")
    }

    func testGrossIsTheRecipientAmountPlusTheFee() {
        XCTAssertEqual(WithdrawalCoreFee.grossCredits(forRecipientCredits: 1_000_000), 1_000_000 + fee)
        XCTAssertEqual(WithdrawalCoreFee.grossCredits(forRecipientCredits: 0), fee)
        XCTAssertEqual(WithdrawalCoreFee.grossCredits(forRecipientCredits: .max), .max, "Saturates, never traps")
    }

    func testRecipientIsTheGrossLessTheFeeFlooredAtZero() {
        XCTAssertEqual(WithdrawalCoreFee.recipientCredits(fromGrossCredits: 5_000_000 + fee), 5_000_000)
        XCTAssertEqual(WithdrawalCoreFee.recipientCredits(fromGrossCredits: fee), 0)
        XCTAssertEqual(WithdrawalCoreFee.recipientCredits(fromGrossCredits: fee - 1), 0)
        XCTAssertEqual(
            WithdrawalCoreFee.recipientCredits(
                fromGrossCredits: WithdrawalCoreFee.grossCredits(forRecipientCredits: 123_456_000)),
            123_456_000)
    }

    // MARK: The range

    /// One withdrawal range, in what the recipient receives, for every reader: its floor carried with the Core fee
    /// on top is Platform's protocol-14 minimum reserve (`min_withdrawal_amount` 1_000_000 plus the Core fee,
    /// `rs-dpp` `withdrawal::min_withdrawal_amount_with_core_fee`), and its top carried with that fee is Platform's
    /// `max_withdrawal_amount` (500 DASH, the limit on the reserve up to protocol 15).
    func testTheWithdrawalRangeIsInRecipientTermsForEveryReader() {
        let range = IdentityWithdrawViewModel.withdrawalCreditsRange
        XCTAssertEqual(range.lowerBound, 1_000_000)
        XCTAssertEqual(WithdrawalCoreFee.grossCredits(forRecipientCredits: range.lowerBound), 1_000_000 + fee)
        XCTAssertEqual(WithdrawalCoreFee.grossCredits(forRecipientCredits: range.upperBound), 50_000_000_000_000)
        XCTAssertEqual(ShieldedTransferCoordinator.spendRange(feeKind: .withdrawal), range)
        XCTAssertEqual(ExternalSendExecutor.withdrawalCreditsRange(.shieldedToCore), range)
        XCTAssertEqual(ExternalSendExecutor.withdrawalCreditsRange(.identityToCore), range)
        XCTAssertEqual(ShieldedTransferCoordinator.withdrawalCoreFeePerByte, WithdrawalCoreFee.ratePerByte)
    }

    // MARK: A. Platform address → Core

    /// The SDK answered about the gross amount: its range is gross, its fee
    /// the transition fee alone. The screens read recipient amounts.
    func testPlatformAnswerIsTranslatedToTheRecipientAmount() {
        let check = PlatformWithdrawalAmountCheck(
            recipientCredits: 100_000_000,
            canWithdraw: true,
            transitionFeeCredits: 1_240_000,
            reason: nil,
            grossMinWithdrawableCredits: 1_000_000 + fee,
            grossMaxWithdrawableCredits: 799_998_760_000)
        XCTAssertEqual(check.amountCredits, 100_000_000)
        XCTAssertEqual(check.estimatedFeeCredits, 1_240_000 + fee)
        XCTAssertEqual(check.minWithdrawableCredits, 1_000_000)
        XCTAssertEqual(check.maxWithdrawableCredits, 799_998_760_000 - fee)
    }

    func testPlatformMaxIsTheSDKMaximumLessTheFeeInWholeDuffs() {
        let grossMax: UInt64 = 799_998_760_999
        let probe = PlatformWithdrawalMaxProbe.answered(PlatformWithdrawalAmountCheck(
            recipientCredits: 800_000_000_000,
            canWithdraw: false,
            transitionFeeCredits: 0,
            reason: "above the maximum",
            grossMinWithdrawableCredits: 1_000_000 + fee,
            grossMaxWithdrawableCredits: grossMax))
        XCTAssertEqual(
            PlatformWithdrawalAmountPolicy.latestMaximumDuffs(probe: probe, amountState: .idle),
            (grossMax - fee) / 1000)
    }

    func testRefusedPlatformAnswerHasNoFeeAndKeepsUnknownLimitsUnknown() {
        let check = PlatformWithdrawalAmountCheck(
            recipientCredits: 100_000_000,
            canWithdraw: false,
            transitionFeeCredits: 0,
            reason: "cannot read balances",
            grossMinWithdrawableCredits: nil,
            grossMaxWithdrawableCredits: nil)
        XCTAssertEqual(check.estimatedFeeCredits, 0)
        XCTAssertNil(check.minWithdrawableCredits)
        XCTAssertNil(check.maxWithdrawableCredits)
    }

    /// The SDK's minimum is the protocol floor plus the Core fee; the screen
    /// names the floor, what the recipient must at least receive.
    func testPlatformMinimumMessageNamesTheRecipientMinimum() throws {
        let requested: UInt64 = 500_000
        let state = PlatformWithdrawalAmountCheckState.resolved(PlatformWithdrawalAmountCheck(
            recipientCredits: requested,
            canWithdraw: false,
            transitionFeeCredits: 0,
            reason: "below the minimum",
            grossMinWithdrawableCredits: 1_000_000 + fee,
            grossMaxWithdrawableCredits: 5_000_000_000))
        let text = try XCTUnwrap(PlatformWithdrawalAmountPolicy.validationMessage(
            requestedCredits: requested, state: state,
            localShortfallMessage: nil, unavailableMessage: "unavailable"))
        XCTAssertTrue(text.contains(UInt64(1_000).formattedDashAmountWithoutCurrencySymbol), text)
    }

    /// Total = what leaves Platform: the recipient amount, the transition fee
    /// and the Core fee.
    func testPlatformTotalAddsTheCoreFee() {
        let check = PlatformWithdrawalAmountCheck(
            recipientCredits: 100_000_000,
            canWithdraw: true,
            transitionFeeCredits: 1_240_000,
            reason: nil,
            grossMinWithdrawableCredits: nil,
            grossMaxWithdrawableCredits: nil)
        let feeCredits = PlatformWithdrawalAmountPolicy.feeCredits(
            requestedCredits: 100_000_000, state: .resolved(check))
        XCTAssertEqual(
            PlatformWithdrawalAmountPolicy.totalDuffs(amountDuffs: 100_000, feeCredits: try XCTUnwrap(feeCredits)),
            100_000 + 1_240 + WithdrawalCoreFee.feeDuffs)
    }

    // MARK: B. Shielded → Core

    func testShieldedWithdrawalRecipientIsThePlanLessTheCoreFee() {
        let plan: UInt64 = 2_100_000_000_123
        XCTAssertEqual(
            ShieldedTransferCoordinator.recipientCredits(ofSpend: plan, feeKind: .withdrawal),
            plan - fee)
        XCTAssertEqual(ShieldedTransferCoordinator.recipientCredits(ofSpend: fee, feeKind: .withdrawal), 0)
        for kind in [PlatformWalletManager.ShieldedFeeKind.transfer, .unshield, .shieldFromIdentity,
                     .identityTopUpFromPool, .tokenPurchaseFromPool] {
            XCTAssertEqual(
                ShieldedTransferCoordinator.recipientCredits(ofSpend: plan, feeKind: kind), plan, "\(kind)")
        }
    }

    func testShieldedWithdrawalBelowTheRecipientMinimumIsRefused() {
        let model = InternalTransferViewModel.makeForPreview(
            source: .shielded, target: .core, amountText: "0.000009")
        XCTAssertEqual(model.route, .shieldedToCore)
        XCTAssertEqual(model.amountValidationMessage, InternalTransferViewModel.coreWithdrawalMinimumMessage)
        XCTAssertFalse(model.canContinue)
    }

    // MARK: C. Identity → Core

    func testIdentityTransparentReserveHoldsBackTheCoreFee() {
        XCTAssertEqual(
            IdentityWithdrawViewModel.feeReserveCredits(target: .transparent),
            400_000_000 + 100_000_000 + fee)
        XCTAssertEqual(IdentityWithdrawViewModel.feeReserveCredits(target: .platform), 200_000_000)
        let balance: UInt64 = 4_619_310_760
        XCTAssertEqual(
            IdentityWithdrawViewModel.spendableCredits(balanceCredits: balance, target: .transparent),
            balance - 500_000_000 - fee)
    }

    func testIdentityToCoreFeeRowAddsTheCoreFeeToTheMinimum() {
        let cost = IdentityWithdrawViewModel.confirmCost(amountDuffs: 5_000_000, target: .transparent)
        XCTAssertEqual(
            cost.feeCredits, IdentityWithdrawViewModel.minimumFeeCredits(target: .transparent) + fee)
        XCTAssertEqual(cost.feePrecision, .estimate)
    }

    /// At protocol version 16 the network charged 31,027,120 credits for such
    /// a transfer, 4.8 times the minimum: the row names the reserve, as a limit.
    func testIdentityToPlatformFeeRowIsTheReserveAsALimit() {
        let model = InternalTransferViewModel.makeForPreview(
            target: .platform, identitySource: true, amountText: "0.05")
        XCTAssertEqual(model.resolvedWithdrawalTarget, .platform)

        let cost = model.confirmCost(shieldedQuote: nil)

        XCTAssertEqual(cost.feeCredits, IdentityWithdrawViewModel.feeReserveCredits(target: .platform))
        XCTAssertEqual(cost.feePrecision, .limit)
        XCTAssertEqual(cost.totalDuffs, 5_200_000, "The amount and the most the fee can be")
        XCTAssertEqual(cost.totalPrecision, .limit)
    }

    func testIdentityToTransparentMaxLeavesTheCoreFee() {
        let balance: UInt64 = 4_619_310_760
        let model = InternalTransferViewModel.makeForPreview(
            target: .core, identitySource: true, identityCredits: balance)
        XCTAssertEqual(model.resolvedWithdrawalTarget, .transparent)
        model.fillMaxFromWallet()
        XCTAssertEqual(model.dashDuffsUnsigned, (balance - 500_000_000 - fee) / 1000)
    }

    // MARK: D. Masternode

    func testMasternodeReserveAndFeeRowIncludeTheCoreFee() {
        XCTAssertEqual(
            EvonodeWithdrawalViewModel.feeReserveCredits,
            IdentityWithdrawViewModel.feeReserveCredits(target: .transparent))
        XCTAssertEqual(EvonodeWithdrawalViewModel.estimatedFeeCredits, 400_000_000 + fee)
        XCTAssertEqual(EvonodeWithdrawalViewModel.minWithdrawalCredits, 1_000_000)
    }

    // MARK: History

    func testReceiptMatchesAtTheWithdrawnAmountLessTheCurrentCoreFee() {
        let date = Date(timeIntervalSince1970: 1_000_000)
        let withdrawn: UInt64 = 5_000_000
        let candidates = [
            CoreWithdrawalReceiptCandidate(amountDuffs: withdrawn, date: date.addingTimeInterval(60)),
            CoreWithdrawalReceiptCandidate(
                amountDuffs: withdrawn - WithdrawalCoreFee.feeDuffs, date: date.addingTimeInterval(120)),
        ]
        XCTAssertEqual(
            CoreWithdrawalReceiptMatchPolicy.selectedIndex(
                withdrawnAmountDuffs: withdrawn, activityDate: date, candidates: candidates),
            1)
    }

    /// Withdrawals submitted before the app chose a rate paid 1 duff/byte.
    func testReceiptMatchesAtTheWithdrawnAmountLessTheOneDuffPerByteFee() {
        let date = Date(timeIntervalSince1970: 1_000_000)
        let withdrawn: UInt64 = 5_000_000
        let candidates = [
            CoreWithdrawalReceiptCandidate(amountDuffs: 4_000_000, date: date.addingTimeInterval(60)),
            CoreWithdrawalReceiptCandidate(amountDuffs: withdrawn - 190, date: date.addingTimeInterval(120)),
        ]
        XCTAssertEqual(
            CoreWithdrawalReceiptMatchPolicy.selectedIndex(
                withdrawnAmountDuffs: withdrawn, activityDate: date, candidates: candidates),
            1)
        XCTAssertEqual(
            CoreWithdrawalReceiptMatchPolicy.expectedReceiptDuffs(withdrawnAmountDuffs: withdrawn),
            [withdrawn - WithdrawalCoreFee.feeDuffs, withdrawn - 190])
        XCTAssertEqual(CoreWithdrawalReceiptMatchPolicy.expectedReceiptDuffs(withdrawnAmountDuffs: 0), [])
    }

    /// Before protocol version 14 the payout kept the whole withdrawn amount.
    func testReceiptOfTheWholeAmountMatchesWhenNoReceiptLessTheFeeDoes() {
        let date = Date(timeIntervalSince1970: 1_000_000)
        let withdrawn: UInt64 = 5_000_000
        let candidates = [
            CoreWithdrawalReceiptCandidate(amountDuffs: 4_000_000, date: date.addingTimeInterval(60)),
            CoreWithdrawalReceiptCandidate(amountDuffs: withdrawn, date: date.addingTimeInterval(120)),
        ]
        XCTAssertEqual(
            CoreWithdrawalReceiptMatchPolicy.selectedIndex(
                withdrawnAmountDuffs: withdrawn, activityDate: date, candidates: candidates),
            1)
    }
}
