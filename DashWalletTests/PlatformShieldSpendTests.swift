//
//  PlatformShieldSpendTests.swift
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

import SwiftData
import SwiftDashSDK
import XCTest
@testable import dashpay

@MainActor
final class PlatformShieldSpendTests: XCTestCase {
    private struct Call: Equatable {
        let walletId: Data
        let shieldedAccount: UInt32
        let paymentAccount: UInt32
        let recipient: Data?
        let amount: UInt64
        let memo: String?
        let maxFeeCredits: UInt64?
    }

    private final class RecordingSDK: PlatformShielding {
        var calls: [Call] = []
        var error: Error?

        func shieldedShieldWithP2pqkh(
            walletId: Data, shieldedAccount: UInt32, paymentAccount: UInt32,
            amount: UInt64, maxFeeCredits: UInt64?, addressSigner: KeychainSigner, storage: WalletStorage
        ) async throws {
            calls.append(Call(
                walletId: walletId, shieldedAccount: shieldedAccount, paymentAccount: paymentAccount,
                recipient: nil, amount: amount, memo: nil, maxFeeCredits: maxFeeCredits))
            if let error { throw error }
        }

        func shieldedShieldToRecipientWithP2pqkh(
            walletId: Data, shieldedAccount: UInt32, paymentAccount: UInt32, recipientRaw43: Data,
            amount: UInt64, memo: String?, maxFeeCredits: UInt64?,
            addressSigner: KeychainSigner, storage: WalletStorage
        ) async throws {
            calls.append(Call(
                walletId: walletId, shieldedAccount: shieldedAccount, paymentAccount: paymentAccount,
                recipient: recipientRaw43, amount: amount, memo: memo, maxFeeCredits: maxFeeCredits))
            if let error { throw error }
        }
    }

    private let walletId = Data(repeating: 7, count: 32)

    private func run(on sdk: RecordingSDK, amountCredits: UInt64, maxFeeCredits: UInt64 = 1, recipientRaw43: Data?) async throws {
        let container = try DashModelContainer.inMemoryWithoutCloudKit()
        try await PlatformShieldSpend.run(
            on: sdk, walletId: walletId, amountCredits: amountCredits, maxFeeCredits: maxFeeCredits,
            recipientRaw43: recipientRaw43, signer: KeychainSigner(modelContainer: container, network: .testnet))
    }

    func testShouldShieldIntoTheOwnPoolWithoutARecipient() async throws {
        let sdk = RecordingSDK()
        try await run(on: sdk, amountCredits: 123_456_000, maxFeeCredits: 337_231_750, recipientRaw43: nil)
        XCTAssertEqual(sdk.calls, [Call(
            walletId: walletId, shieldedAccount: 0, paymentAccount: 0,
            recipient: nil, amount: 123_456_000, memo: nil, maxFeeCredits: 337_231_750)])
    }

    func testShouldShieldToTheGivenRecipient() async throws {
        let sdk = RecordingSDK()
        let recipient = Data(repeating: 3, count: 43)
        try await run(on: sdk, amountCredits: 5_000, maxFeeCredits: 284_311_750, recipientRaw43: recipient)
        XCTAssertEqual(sdk.calls, [Call(
            walletId: walletId, shieldedAccount: 0, paymentAccount: 0,
            recipient: recipient, amount: 5_000, memo: nil, maxFeeCredits: 284_311_750)])
    }

    func testShouldPassTheSDKErrorOnAndCallItOnce() async {
        let sdk = RecordingSDK()
        sdk.error = CocoaError(.userCancelled)
        do {
            try await run(on: sdk, amountCredits: 5_000, recipientRaw43: nil)
            XCTFail("the SDK's error was swallowed")
        } catch {
            XCTAssertEqual((error as? CocoaError)?.code, .userCancelled)
        }
        XCTAssertEqual(sdk.calls.count, 1)
    }

    func testShouldPassARefusalOverTheFeeLimitOnUnchanged() async {
        let sdk = RecordingSDK()
        sdk.error = PlatformWalletError.addressFeeAboveLimit(
            feeCredits: 337_231_750, maxFeeCredits: 284_311_750,
            payment: PlatformPaymentClass(delivery: .notSent, isRetryable: false))
        do {
            try await run(on: sdk, amountCredits: 5_000, maxFeeCredits: 284_311_750, recipientRaw43: nil)
            XCTFail("the SDK's refusal was swallowed")
        } catch {
            guard case PlatformWalletError.addressFeeAboveLimit(let feeCredits, let maxFeeCredits, _) = error else {
                return XCTFail("changed on the way: \(error)")
            }
            XCTAssertEqual(feeCredits, 337_231_750)
            XCTAssertEqual(maxFeeCredits, 284_311_750)
            XCTAssertTrue(SpendFailureProof.sentNothing(error, afterSpendCall: true))
        }
        XCTAssertEqual(sdk.calls.count, 1)
    }

    // MARK: - Max

    private func maxMessage(accountBalanceCredits: UInt64) -> String {
        PlatformShieldAmountPolicy.maxUnavailableMessage(
            capacity: PlatformShieldCapacity(
                canShield: false, accountBalanceCredits: accountBalanceCredits, usableBalanceCredits: 0,
                feeReserveCredits: 337_231_750, maxShieldableCredits: 0, reason: "no capacity"),
            headroom: "headroom", empty: "empty")
    }

    func testShouldNameTheHeadroomWhenTheAccountHoldsTooLittleToShield() {
        XCTAssertEqual(maxMessage(accountBalanceCredits: 200_000_000), "headroom")
    }

    func testShouldCallTheBalanceEmptyOnlyWhenTheAccountHoldsNothing() {
        XCTAssertEqual(maxMessage(accountBalanceCredits: 0), "empty")
    }

    // MARK: - Fee limit

    /// What the SDK reports for an account holding one `dash1q` address.
    private let postQuantumCapacity = PlatformShieldCapacity(
        canShield: true, accountBalanceCredits: 5_337_231_750, usableBalanceCredits: 5_337_231_750,
        feeReserveCredits: 337_231_750, maxShieldableCredits: 5_000_000_000)

    func testShouldHoldAShieldToTheReserveTheSDKReports() {
        XCTAssertEqual(
            PlatformShieldAmountPolicy.feeLimitCredits(
                requestedCredits: 5_000_000_000, capacity: postQuantumCapacity),
            337_231_750)
    }

    func testShouldHaveNoFeeLimitForAnAmountTheSDKCannotShield() {
        XCTAssertNil(PlatformShieldAmountPolicy.feeLimitCredits(
            requestedCredits: 5_000_000_001, capacity: postQuantumCapacity))
        XCTAssertNil(PlatformShieldAmountPolicy.feeLimitCredits(requestedCredits: 1, capacity: nil))
    }

    func testShouldStartAShieldWhoseFeeReserveIsTheConfirmedOne() {
        XCTAssertNil(ShieldedTransferCoordinator.shieldRefusal(
            amountCredits: 5_000_000_000, maxFeeCredits: 337_231_750, capacity: postQuantumCapacity))
    }

    func testShouldRefuseAShieldWhoseFeeReserveRoseAfterTheConfirmation() {
        let refusal = ShieldedTransferCoordinator.shieldRefusal(
            amountCredits: 1_000, maxFeeCredits: 284_311_750, capacity: postQuantumCapacity)
        guard case .platformFeeRose(let feeCredits)? = refusal else {
            return XCTFail("not refused over its fee: \(String(describing: refusal))")
        }
        XCTAssertEqual(feeCredits, 337_231_750)
    }

    func testShouldRefuseAShieldTheAccountNoLongerCovers() {
        let refusal = ShieldedTransferCoordinator.shieldRefusal(
            amountCredits: 5_000_000_001, maxFeeCredits: 337_231_750, capacity: postQuantumCapacity)
        guard case .platformShieldCapacityChanged(let maxShieldableCredits)? = refusal else {
            return XCTFail("not refused over its amount: \(String(describing: refusal))")
        }
        XCTAssertEqual(maxShieldableCredits, 5_000_000_000)
    }

    func testShouldRefuseAShieldWithoutAConfirmedFee() async throws {
        let suiteName = "PlatformShieldSpendTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let coordinator = ShieldedTransferCoordinator(
            failureStore: AssetLockFailureStore(defaults: defaults),
            authorize: { XCTFail("asked for the PIN") })
        await coordinator.performShield(amountCredits: 1_000, maxFeeCredits: nil)
        guard case ShieldedTransferCoordinator.CoordinatorError.platformFeeUnavailable? = coordinator.lastFailure
        else { return XCTFail("not refused: \(String(describing: coordinator.lastFailure))") }
    }

    private func summary(route: InternalTransferRoute) -> TransferConfirmSummary {
        TransferConfirmSummary(
            route: route, identityTopUp: nil, identityWithdrawal: nil, dashDuffs: 5_000_000,
            networkFeeCredits: 337_231_750, totalDuffs: 5_337_232)
    }

    func testShouldShowTheFeeAndTheTotalOfAShieldAsLimits() {
        let shield = summary(route: .platformToShielded)
        XCTAssertEqual(
            shield.total, InternalTransferSummaryFigures.upTo(Int64(5_337_232).formattedDashAmount))
        XCTAssertFalse(shield.networkFee.hasPrefix("~"), shield.networkFee)
        XCTAssertNotEqual(shield.networkFee, TransferConfirmSummary.unavailable)
    }

    func testShouldKeepAnEstimateOnTheOtherRoutes() {
        let unshield = summary(route: .shieldedToPlatform)
        XCTAssertEqual(unshield.total, Int64(5_337_232).formattedDashAmount)
        XCTAssertTrue(unshield.networkFee.hasPrefix("~"), unshield.networkFee)
    }
}
