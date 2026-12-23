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
    }

    private final class RecordingSDK: PlatformShielding {
        var calls: [Call] = []
        var error: Error?

        func shieldedShieldWithP2pqkh(
            walletId: Data, shieldedAccount: UInt32, paymentAccount: UInt32,
            amount: UInt64, addressSigner: KeychainSigner, storage: WalletStorage
        ) async throws {
            calls.append(Call(
                walletId: walletId, shieldedAccount: shieldedAccount, paymentAccount: paymentAccount,
                recipient: nil, amount: amount, memo: nil))
            if let error { throw error }
        }

        func shieldedShieldToRecipientWithP2pqkh(
            walletId: Data, shieldedAccount: UInt32, paymentAccount: UInt32, recipientRaw43: Data,
            amount: UInt64, memo: String?, addressSigner: KeychainSigner, storage: WalletStorage
        ) async throws {
            calls.append(Call(
                walletId: walletId, shieldedAccount: shieldedAccount, paymentAccount: paymentAccount,
                recipient: recipientRaw43, amount: amount, memo: memo))
            if let error { throw error }
        }
    }

    private let walletId = Data(repeating: 7, count: 32)

    private func run(on sdk: RecordingSDK, amountCredits: UInt64, recipientRaw43: Data?) async throws {
        let container = try DashModelContainer.inMemoryWithoutCloudKit()
        try await PlatformShieldSpend.run(
            on: sdk, walletId: walletId, amountCredits: amountCredits, recipientRaw43: recipientRaw43,
            signer: KeychainSigner(modelContainer: container, network: .testnet))
    }

    func testShouldShieldIntoTheOwnPoolWithoutARecipient() async throws {
        let sdk = RecordingSDK()
        try await run(on: sdk, amountCredits: 123_456_000, recipientRaw43: nil)
        XCTAssertEqual(sdk.calls, [Call(
            walletId: walletId, shieldedAccount: 0, paymentAccount: 0,
            recipient: nil, amount: 123_456_000, memo: nil)])
    }

    func testShouldShieldToTheGivenRecipient() async throws {
        let sdk = RecordingSDK()
        let recipient = Data(repeating: 3, count: 43)
        try await run(on: sdk, amountCredits: 5_000, recipientRaw43: recipient)
        XCTAssertEqual(sdk.calls, [Call(
            walletId: walletId, shieldedAccount: 0, paymentAccount: 0,
            recipient: recipient, amount: 5_000, memo: nil)])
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
}
