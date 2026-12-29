//
//  CardsRelayRefundFitTests.swift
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
@testable import SwiftDashSDK
import XCTest

/// AC-14: the one incoming payment that may be named a refund without CardsRelay's transaction id.
final class CardsRelayRefundFitTests: XCTestCase {
    private let address = "yRefundAddressFixture"
    private let paidAt = Date(timeIntervalSince1970: 1_800_000_000)
    private let paid: UInt64 = 1_000_000

    private func incoming(_ byte: UInt8 = 1, amount: UInt64 = 1_000_000, after: TimeInterval = 60,
                          addresses: [String] = ["yRefundAddressFixture"]) -> CardsRelayRefundFit.IncomingPayment {
        .init(txId: Data(repeating: byte, count: 32), date: paidAt.addingTimeInterval(after),
              received: Dictionary(uniqueKeysWithValues: addresses.map { ($0, amount) }))
    }

    private func fit(_ candidates: [CardsRelayRefundFit.IncomingPayment], address: String? = "yRefundAddressFixture",
                     taken: Set<Data> = []) -> Data? {
        CardsRelayRefundFit.refundTxId(refundAddress: address, paidAmount: paid, paidAt: paidAt,
                                       incoming: candidates, taken: taken)
    }

    func testTheOnePaymentThatFitsIsNamed() {
        XCTAssertEqual(fit([incoming()]), Data(repeating: 1, count: 32))
    }

    func testThePaymentLessTheNetworkFeeAndAnotherOutputAddressStillFit() {
        let refund = paid - CardsRelayRefundFit.maxRefundFee
        XCTAssertEqual(fit([incoming(amount: refund, addresses: ["yChange", address])]), Data(repeating: 1, count: 32))
    }

    /// The refund address is not reserved for the order, so another payment to it must not be named a refund.
    func testAnUnrelatedSmallerPaymentIsNotNamed() {
        XCTAssertNil(fit([incoming(amount: paid - CardsRelayRefundFit.maxRefundFee - 1)]))
        XCTAssertNil(fit([incoming(amount: 1)]))
    }

    func testOnlyWhatArrivedAtTheRefundAddressIsCompared() {
        func payment(toRefundAddress: UInt64, elsewhere: UInt64) -> CardsRelayRefundFit.IncomingPayment {
            .init(txId: Data(repeating: 1, count: 32), date: paidAt.addingTimeInterval(60),
                  received: ["yRefundAddressFixture": toRefundAddress, "yOtherAddress": elsewhere])
        }
        XCTAssertNil(fit([payment(toRefundAddress: 1, elsewhere: paid - 1)]),
                     "the total fits, the refund output does not")
        XCTAssertEqual(fit([payment(toRefundAddress: paid, elsewhere: paid)]), Data(repeating: 1, count: 32),
                       "the total is over the payment, the refund output fits")
    }

    /// The fit reads what the wallet's own outputs paid to each address.
    func testAStoredTransactionGivesTheAmountOfEachOwnAddress() {
        let wallet = Data(repeating: 9, count: 32)
        let row = PersistentTransaction(txid: Data(repeating: 7, count: 32), transactionData: Data(), firstSeen: 1)
        row.outputs = [(0, 300, "yA", wallet), (1, 200, "yA", wallet), (2, 50, "yB", wallet),
                       (3, 900, "yA", Data(repeating: 8, count: 32))].map { vout, amount, address, owner in
            let output = PersistentTxo(transaction: row, vout: UInt32(vout), amount: UInt64(amount), address: address)
            output.walletId = owner
            return output
        }
        XCTAssertEqual(Transaction(persistentTransaction: row, walletId: wallet).receivedAmountByAddress,
                       ["yA": 500, "yB": 50])
    }

    func testTwoPaymentsThatFitNameNone() {
        XCTAssertNil(fit([incoming(1), incoming(2)]))
    }

    func testEachConditionExcludes() {
        XCTAssertNil(fit([incoming(addresses: ["yOtherAddress"])]), "another address")
        XCTAssertNil(fit([incoming(after: 0)]), "at the payment's time")
        XCTAssertNil(fit([incoming(after: -1)]), "before the payment")
        XCTAssertNil(fit([incoming(amount: paid + 1)]), "larger than the payment")
        XCTAssertNil(fit([incoming(1)], taken: [Data(repeating: 1, count: 32)]), "labelled or another order's")
    }

    func testAPaymentThatIsExcludedDoesNotStopTheOtherFromBeingTheOnlyFit() {
        XCTAssertEqual(fit([incoming(1), incoming(2)], taken: [Data(repeating: 1, count: 32)]),
                       Data(repeating: 2, count: 32))
    }

    func testNoRefundAddressNamesNone() {
        XCTAssertNil(fit([incoming()], address: nil))
        XCTAssertNil(fit([incoming(addresses: [""])], address: ""))
    }
}
