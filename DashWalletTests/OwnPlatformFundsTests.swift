//
//  OwnPlatformFundsTests.swift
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

final class OwnPlatformFundsTests: XCTestCase {
    private typealias Row = OwnPlatformFunds.Row

    // MARK: - The account a spend uses

    func testATransferSpendsFromTheAccountHoldingTheMostOverBothTypes() {
        // Account 0 holds more on classical addresses, account 1 more in all.
        let classical = [Row(accountIndex: 0, balance: 600), Row(accountIndex: 1, balance: 100)]
        let postQuantum = [Row(accountIndex: 1, balance: 700)]
        XCTAssertEqual(OwnPlatformFunds.transferAccount(classical: classical, postQuantum: postQuantum), 1)
        XCTAssertEqual(OwnPlatformFunds.transferAccount(classical: classical, postQuantum: []), 0)
    }

    func testATransferFindsABalanceThatSitsOnlyOnPostQuantumAddresses() {
        let classical = [Row(accountIndex: 0, balance: 0)]
        let postQuantum = [Row(accountIndex: 2, balance: 50)]
        XCTAssertEqual(OwnPlatformFunds.transferAccount(classical: classical, postQuantum: postQuantum), 2)
        XCTAssertEqual(OwnPlatformFunds.transferAccount(classical: [], postQuantum: postQuantum), 2)
    }

    func testATransferHasNoAccountWithoutCredits() {
        XCTAssertNil(OwnPlatformFunds.transferAccount(classical: [], postQuantum: []))
        XCTAssertNil(OwnPlatformFunds.transferAccount(
            classical: [Row(accountIndex: 0, balance: 0)], postQuantum: [Row(accountIndex: 1, balance: 0)]))
    }

    func testEqualAccountsResolveToTheLowestIndex() {
        let classical = [Row(accountIndex: 3, balance: 10)]
        let postQuantum = [Row(accountIndex: 1, balance: 10)]
        XCTAssertEqual(OwnPlatformFunds.transferAccount(classical: classical, postQuantum: postQuantum), 1)
        XCTAssertEqual(OwnPlatformFunds.withdrawalAccount(classical: classical, postQuantum: postQuantum), 1)
    }

    func testAWithdrawalFallsBackToTheLowestAccountThatHasAnAddress() {
        // The cached balances are all zero; the SDK reads the real ones.
        let classical = [Row(accountIndex: 2, balance: 0)]
        let postQuantum = [Row(accountIndex: 1, balance: 0)]
        XCTAssertEqual(OwnPlatformFunds.withdrawalAccount(classical: classical, postQuantum: postQuantum), 1)
        XCTAssertNil(OwnPlatformFunds.withdrawalAccount(classical: [], postQuantum: []))
    }

    func testAWithdrawalUsesTheAccountHoldingTheMostOverBothTypes() {
        let classical = [Row(accountIndex: 0, balance: 5), Row(accountIndex: 0, balance: 5)]
        let postQuantum = [Row(accountIndex: 1, balance: 9), Row(accountIndex: 1, balance: 2)]
        XCTAssertEqual(OwnPlatformFunds.withdrawalAccount(classical: classical, postQuantum: postQuantum), 1)
    }

    func testAnOverflowingAccountTotalStillWins() {
        let classical = [Row(accountIndex: 0, balance: .max), Row(accountIndex: 0, balance: 1)]
        let postQuantum = [Row(accountIndex: 1, balance: 10)]
        XCTAssertEqual(OwnPlatformFunds.transferAccount(classical: classical, postQuantum: postQuantum), 0)
    }

    // MARK: - The transfer reserve

    func testTheReserveIsKnownWhileNothingSitsOnPostQuantumAddresses() {
        XCTAssertEqual(
            OwnPlatformFunds.transferReserve(postQuantumCredits: 0, classicalReserveCredits: 100),
            .known(100))
    }

    func testTheReserveIsUnknownWithAnyCreditsOnPostQuantumAddresses() {
        XCTAssertEqual(
            OwnPlatformFunds.transferReserve(postQuantumCredits: 1, classicalReserveCredits: 100),
            .unknown)
    }

    // MARK: - Notes

    func testNoNoteWithoutPostQuantumCredits() {
        XCTAssertNil(OwnPlatformFunds.notShieldableNote(postQuantumCredits: 0))
        XCTAssertNil(OwnPlatformFunds.notUsableForIdentityNote(postQuantumCredits: 0))
        // Less than one duff shows as nothing, so it is not mentioned.
        XCTAssertNil(OwnPlatformFunds.notShieldableNote(postQuantumCredits: 999))
        XCTAssertEqual(
            OwnPlatformFunds.appendingNotShieldableNote(to: "Too low.", postQuantumCredits: 0), "Too low.")
    }

    func testTheNoteNamesTheAmountAndFollowsTheMessage() throws {
        let credits: UInt64 = 150_000_000_000 // 1.5 DASH
        let amount = (credits / 1000).formattedDashAmountWithoutCurrencySymbol
        let note = try XCTUnwrap(OwnPlatformFunds.notShieldableNote(postQuantumCredits: credits))
        XCTAssertTrue(note.contains(amount))
        XCTAssertEqual(
            OwnPlatformFunds.appendingNotShieldableNote(to: "Too low.", postQuantumCredits: credits),
            "Too low. " + note)
        XCTAssertTrue(try XCTUnwrap(OwnPlatformFunds.notUsableForIdentityNote(postQuantumCredits: credits)).contains(amount))
    }
}
