//
//  CardsRelayOrderStateTests.swift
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
import XCTest

/// AC-06, AC-08 to AC-12: what each answer of CardsRelay means on the card screen.
final class CardsRelayOrderStateTests: XCTestCase {
    private typealias State = CardsRelayOrderState

    func testEveryStatusAndReason() {
        let reasons: [String?] = [nil, "QUOTE_EXPIRED", "UNDERPAID", "CANCELLED", "REFUND_PENDING", "REFUNDED",
                                  "FULFILMENT_FAILED", "SOMETHING_NEW"]
        let rejected: [State] = [.rejected, .expired, .underpaid, .cancelled, .refundPending, .refunded, .rejected,
                                 .rejected]
        for (reason, state) in zip(reasons, rejected) {
            XCTAssertEqual(State(status: "rejected", reason: reason), state, reason ?? "no reason")
        }
        for status in ["unpaid", "paid", "fulfilled", "something new", nil] {
            for reason in reasons {
                XCTAssertEqual(State(status: status, reason: reason), .waiting, "\(status ?? "never answered")")
            }
        }
    }

    func testTheTextsOfEveryState() {
        let texts: [State: [String]] = [
            .waiting: ["Your gift card is on its way"],
            .underpaid: ["The payment was too small",
                         "CardsRelay will either accept it or return it to this wallet. Don't send anything more."],
            .expired: ["This order expired", "It expired before your payment was received. If the payment reaches "
                + "CardsRelay, they will complete the order or return your Dash. Don't pay again."],
            .cancelled: ["This order was cancelled", "A payment that reached CardsRelay is returned. Don't pay again."],
            .refundPending: ["A refund is on its way", "Your payment is being returned to this wallet."],
            .refunded: ["Payment returned", "Your payment was returned to this wallet."],
            .rejected: ["This order was rejected", "Contact Support for help."],
        ]
        XCTAssertEqual(texts.count, State.allCases.count)
        for state in State.allCases {
            XCTAssertEqual([state.title, state.detail(takingLonger: false)].compactMap { $0 }, texts[state])
        }
    }

    func testOnlyAWaitingOrderIsTakingLonger() {
        XCTAssertEqual(State.waiting.detail(takingLonger: true), "This is taking longer than usual.")
        for state in State.allCases where state != .waiting {
            XCTAssertEqual(state.detail(takingLonger: true), state.detail(takingLonger: false))
        }
    }

    func testTheSlowPointIsThirtySecondsAfterThePayment() {
        let paidAt = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertFalse(State.isTakingLonger(paidAt: paidAt, now: paidAt.addingTimeInterval(29.9)))
        XCTAssertTrue(State.isTakingLonger(paidAt: paidAt, now: paidAt.addingTimeInterval(30)))
        XCTAssertTrue(State.isTakingLonger(paidAt: paidAt, now: paidAt.addingTimeInterval(86_400)))
    }

    /// No text offers or suggests paying again.
    func testNoStateSuggestsPayingAgain() {
        for state in State.allCases {
            for takingLonger in [false, true] {
                var text = [state.title, state.detail(takingLonger: takingLonger)].compactMap { $0 }
                    .joined(separator: " ").lowercased()
                for allowed in ["don't pay again", "don't send anything more"] {
                    text = text.replacingOccurrences(of: allowed, with: "")
                }
                for word in ["again", "send", "retry", "try ", "pay now"] {
                    XCTAssertFalse(text.contains(word), "\(state): \(word)")
                }
            }
        }
    }
}
