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

    func testATransferCanSpendEveryCreditOfItsAccountOfEitherType() {
        let classical = [Row(accountIndex: 0, balance: 600), Row(accountIndex: 1, balance: 100)]
        let postQuantum = [Row(accountIndex: 1, balance: 700), Row(accountIndex: 1, balance: 5)]
        XCTAssertEqual(OwnPlatformFunds.transferAccountCredits(classical: classical, postQuantum: postQuantum), 805)
        XCTAssertEqual(OwnPlatformFunds.transferAccountCredits(
            classical: [Row(accountIndex: 0, balance: .max)], postQuantum: [Row(accountIndex: 0, balance: 1)]), .max)
        XCTAssertNil(OwnPlatformFunds.transferAccountCredits(classical: [Row(accountIndex: 0, balance: 0)], postQuantum: []))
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

    // MARK: - The remainder address of a Core → Platform funding

    private func slot(_ byte: UInt8, account: UInt32 = 0, index: UInt32, used: Bool = false) -> OwnPlatformFunds.Slot {
        OwnPlatformFunds.Slot(
            hash: Data(repeating: byte, count: 32), accountIndex: account, addressIndex: index, isUsed: used)
    }

    func testTheRemainderGoesToTheNextUnusedAddressOfTheRecipientsAccount() {
        let slots = [slot(1, index: 0), slot(2, index: 1, used: true), slot(3, index: 2), slot(4, account: 1, index: 0)]
        XCTAssertEqual(
            OwnPlatformFunds.remainderSlot(among: slots, recipient: slots[0].hash)?.hash, slots[2].hash)
    }

    func testTheRemainderGoesToAUsedAddressWhenNoOtherIsUnused() {
        let slots = [slot(1, index: 0), slot(2, index: 1, used: true), slot(3, index: 2, used: true)]
        XCTAssertEqual(
            OwnPlatformFunds.remainderSlot(among: slots, recipient: slots[0].hash)?.hash, slots[1].hash)
    }

    func testThereIsNoRemainderAddressWithoutASecondAddressInTheAccount() {
        let slots = [slot(1, index: 0), slot(4, account: 1, index: 0)]
        XCTAssertNil(OwnPlatformFunds.remainderSlot(among: slots, recipient: slots[0].hash))
        XCTAssertNil(OwnPlatformFunds.remainderSlot(among: slots, recipient: Data(repeating: 9, count: 32)))
    }

    // MARK: - Observing received payments

    func testActivityIsObservedOnceEveryPostQuantumAddressHasItsForm() {
        let slots = [slot(1, index: 0), slot(2, index: 1)]
        XCTAssertTrue(OwnPlatformFunds.activityCanBeObserved(
            slots: slots, hasForm: { _ in true }, formsReadFinished: false))
        XCTAssertTrue(OwnPlatformFunds.activityCanBeObserved(
            slots: [], hasForm: { _ in false }, formsReadFinished: false))
    }

    func testActivityWaitsWhileTheFormsAreStillBeingRead() {
        XCTAssertFalse(OwnPlatformFunds.activityCanBeObserved(
            slots: [slot(1, index: 0)], hasForm: { _ in false }, formsReadFinished: false))
    }

    /// A funded address that gets its form later would read as a payment.
    func testActivityWaitsForAFundedAddressWithoutAForm() {
        var funded = slot(2, index: 1)
        funded.balance = 5
        let slots = [slot(1, index: 0), funded]
        XCTAssertFalse(OwnPlatformFunds.activityCanBeObserved(
            slots: slots, hasForm: { $0 == slots[0].hash }, formsReadFinished: true))
        XCTAssertTrue(OwnPlatformFunds.activityCanBeObserved(
            slots: [slot(1, index: 0), slot(2, index: 1)],
            hasForm: { $0 == slots[0].hash }, formsReadFinished: true))
    }
}
