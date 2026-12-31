//
//  CardsRelayPaymentMessageTests.swift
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

/// What the card screen says of a shielded payment: every payment state, order state and sign-in condition.
final class CardsRelayPaymentMessageTests: XCTestCase {
    private typealias Message = CardsRelayCardState.Message
    private typealias Condition = CardsRelayOrderWatch.Condition

    private let checking = ["We're checking your payment",
                            "It's not clear yet whether it went through. Don't buy this card again."]
    private let notSent = ["Your payment didn't go through", "The Dash stayed in your Shielded balance."]
    private let signIn = "Sign in to CardsRelay on the merchant's screen to check this order."
    private let otherAccount =
        "This CardsRelay account doesn't have this order. Sign in with the email you used for it."
    private let coreSignIn = "Sign in to CardsRelay on the merchant's screen to see your card."
    private let coreOtherAccount = ["This account doesn't have this purchase",
                                    "Sign in with the email you bought it with."]

    private func lines(_ payment: CardsRelayPaymentState, _ order: CardsRelayOrderState,
                       takingLonger: Bool = false, _ notice: Condition? = nil) -> [String] {
        let message = CardsRelayPaymentMessage.message(payment: payment, order: order, takingLonger: takingLonger,
                                                       notice: notice)
        return [message.title] + message.lines
    }

    private func core(_ order: CardsRelayOrderState, takingLonger: Bool = false) -> [String] {
        [order.title, order.detail(takingLonger: takingLonger)].compactMap { $0 }
    }

    func testAPaidOrderHasCoresText() {
        for order in CardsRelayOrderState.allCases {
            for longer in [false, true] {
                let text = core(order, takingLonger: longer)
                XCTAssertEqual(lines(.paid, order, takingLonger: longer), text)
                XCTAssertEqual(lines(.paid, order, takingLonger: longer, .signInRequired), text + [coreSignIn])
                XCTAssertEqual(lines(.paid, order, takingLonger: longer, .otherAccount), coreOtherAccount)
            }
        }
    }

    func testAPossiblyPaidOrderIsBeingChecked() {
        let texts: [CardsRelayOrderState: [String]] = [
            .waiting: checking, .rejected: checking + ["Contact Support for help."], .expired: core(.expired),
            .cancelled: core(.cancelled), .underpaid: core(.underpaid), .refundPending: core(.refundPending),
            .refunded: core(.refunded),
        ]
        XCTAssertEqual(texts.count, CardsRelayOrderState.allCases.count)
        for (order, text) in texts {
            for longer in [false, true] {
                XCTAssertEqual(lines(.possiblyPaid, order, takingLonger: longer), text)
                XCTAssertEqual(lines(.possiblyPaid, order, takingLonger: longer, .signInRequired), text + [signIn])
                XCTAssertEqual(lines(.possiblyPaid, order, takingLonger: longer, .otherAccount),
                               checking + [otherAccount], "nothing CardsRelay said")
            }
        }
    }

    func testAPaymentNotSentSaysSoWhateverCardsRelaySays() {
        for order in CardsRelayOrderState.allCases {
            XCTAssertEqual(lines(.notSent, order), notSent)
            XCTAssertEqual(lines(.notSent, order, takingLonger: true, .signInRequired), notSent + [signIn])
            XCTAssertEqual(lines(.notSent, order, .otherAccount), notSent + [otherAccount])
        }
    }

    func testNoTextOfAnOrderThatIsNotPaidPromisesACard() {
        for payment in [CardsRelayPaymentState.possiblyPaid, .notSent] {
            for order in CardsRelayOrderState.allCases {
                for notice in [nil, Condition.signInRequired, .otherAccount] {
                    let text = lines(payment, order, notice).joined(separator: " ")
                    for promise in ["your card", "gift card", "taking longer", "Pay now", "Try again"] {
                        XCTAssertFalse(text.contains(promise), text)
                    }
                }
            }
        }
    }

    func testTheNewTextsAreInUkrainian() throws {
        let path = try XCTUnwrap(Bundle(for: CardsRelayOrderStore.self).path(forResource: "uk", ofType: "lproj"))
        let ukrainian = try XCTUnwrap(Bundle(path: path))
        for text in checking + notSent + [signIn, otherAccount] {
            XCTAssertNotEqual(ukrainian.localizedString(forKey: text, value: nil, table: nil), text)
        }
    }
}
