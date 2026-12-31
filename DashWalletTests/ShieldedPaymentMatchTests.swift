//
//  ShieldedPaymentMatchTests.swift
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

@testable import dashpay
import SwiftDashSDK
import XCTest

final class ShieldedPaymentMatchTests: XCTestCase {
    private struct Payment: SavedShieldedPayment, Equatable {
        var name = "first"
        var recipientAddress = Data(repeating: 0xAA, count: 43)
        var nullifiers: Set<Data> = [note(1), note(2)]
        var startedAtMs: UInt64 = 1_000
    }

    private static func note(_ byte: UInt8) -> Data { Data(repeating: byte, count: 32) }

    private func row(counterparty: Data = Data(repeating: 0xAA, count: 43),
                     nullifiers: Set<Data> = [note(1), note(2)], createdAtMs: UInt64 = 1_500,
                     hasNotePosition: Bool = false) -> ShieldedPaymentMatch {
        ShieldedPaymentMatch(counterparty: counterparty, nullifiers: nullifiers, createdAtMs: createdAtMs,
                             hasNotePosition: hasNotePosition)
    }

    private func sdkRow(spentNullifiers: Data, createdAtMs: UInt64 = 1_500,
                        hasMinNotePosition: Bool = false) -> PersistentShieldedActivity {
        PersistentShieldedActivity(
            walletId: Data(repeating: 7, count: 32), accountIndex: 0, entryId: Data(repeating: 8, count: 32),
            kindTag: 3, direction: 1, status: 1, amount: 1, fee: 0, hasFee: false, blockHeight: 0,
            hasBlockHeight: false, createdAtMs: createdAtMs, minNotePosition: 5, hasMinNotePosition: hasMinNotePosition, identityId: Data(),
            counterparty: Data(repeating: 0xAA, count: 43), memo: Data(), noteCmxs: Data(),
            spentNullifiers: spentNullifiers)
    }

    func testTheRowOfASavedPaymentIsThatPayment() {
        XCTAssertEqual(row().payment(in: [Payment()]), Payment())
        XCTAssertNil(row().payment(in: [Payment]()))
    }

    func testAnotherAddressIsNoMatch() {
        XCTAssertNil(row(counterparty: Data(repeating: 0xAB, count: 43)).payment(in: [Payment()]))
    }

    func testTheWholeSetOfNotesMustBeEqual() {
        let sets: [Set<Data>] = [[Self.note(1)], [Self.note(1), Self.note(2), Self.note(3)],
                                 [Self.note(1), Self.note(3)], []]
        for set in sets {
            XCTAssertNil(row(nullifiers: set).payment(in: [Payment()]), "\(set.count) notes")
        }
    }

    func testTwoEmptySetsAreNoMatch() {
        XCTAssertNil(row(nullifiers: []).payment(in: [Payment(nullifiers: [])]))
    }

    func testAPaymentStartedAfterTheRowIsNoMatch() {
        XCTAssertNil(row(createdAtMs: 999).payment(in: [Payment()]))
        XCTAssertNotNil(row(createdAtMs: 1_000).payment(in: [Payment()]))
    }

    func testARowRebuiltByASyncIsNoMatch() {
        XCTAssertNil(row(createdAtMs: 0).payment(in: [Payment(startedAtMs: 0)]), "no time")
        XCTAssertNil(row(hasNotePosition: true).payment(in: [Payment()]), "a note position")
    }

    func testTwoPaymentsToOneAddressKeepTheirOwnRows() {
        let first = Payment()
        let second = Payment(name: "second", nullifiers: [Self.note(3)])
        XCTAssertEqual(row().payment(in: [first, second]), first)
        XCTAssertEqual(row(nullifiers: [Self.note(3)]).payment(in: [first, second]), second)
        XCTAssertNil(row(nullifiers: [Self.note(4)]).payment(in: [first, second]), "a third payment to that address")
    }

    func testOfTwoPaymentsWithTheSameNotesTheLatestStartNotAfterTheRowWins() {
        let payments = [Payment(name: "second", startedAtMs: 1_400), Payment(name: "first", startedAtMs: 1_000),
                        Payment(name: "third", startedAtMs: 1_600)]
        XCTAssertEqual(row().payment(in: payments)?.name, "second")
        XCTAssertEqual(row().payment(in: payments.reversed())?.name, "second")
    }

    // MARK: - The SDK's row

    func testTheNotesOfTheSDKsRowAreSplit() {
        let match = ShieldedPaymentMatch(sdkRow(spentNullifiers: Self.note(2) + Self.note(1)))
        XCTAssertEqual(match.nullifiers, [Self.note(1), Self.note(2)])
        XCTAssertEqual(match.payment(in: [Payment()]), Payment())
    }

    func testNotesThatCannotBeReadWholeAreNoMatch() {
        let match = ShieldedPaymentMatch(sdkRow(spentNullifiers: Self.note(1) + Self.note(2) + Data([3])))
        XCTAssertTrue(match.nullifiers.isEmpty)
        XCTAssertNil(match.payment(in: [Payment()]))
    }

    func testTheSDKsTimeAndNotePositionAreRead() {
        let notes = Self.note(1) + Self.note(2)
        XCTAssertNil(ShieldedPaymentMatch(sdkRow(spentNullifiers: notes, createdAtMs: 0)).payment(in: [Payment()]))
        XCTAssertNil(ShieldedPaymentMatch(sdkRow(spentNullifiers: notes, hasMinNotePosition: true))
            .payment(in: [Payment()]))
    }

    func testNotesAreSplitWhereverTheirBytesStart() {
        let slice = (Data([9]) + Self.note(1) + Self.note(2)).dropFirst()
        XCTAssertEqual(ShieldedPaymentMatch.nullifiers(in: slice), [Self.note(1), Self.note(2)])
        XCTAssertEqual(ShieldedPaymentMatch.nullifiers(in: Data()), [])
        XCTAssertNil(ShieldedPaymentMatch.nullifiers(in: Data([1])))
    }
}
