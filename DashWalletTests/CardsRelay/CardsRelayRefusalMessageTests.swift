//
//  CardsRelayRefusalMessageTests.swift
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

/// What a wallet user reads when CardsRelay refuses the order, one test per row of AC-15.
final class CardsRelayRefusalMessageTests: XCTestCase {
    private func amount(_ text: String) -> CardsRelayAmount { CardsRelayAmount(text: text) }

    private func assertMessage(_ error: CardsRelayError, _ text: String, support: Bool = false,
                               readsAgain: Bool = false, file: StaticString = #filePath, line: UInt = #line) {
        let message = CardsRelayRefusalMessage(error)
        XCTAssertEqual(message?.text, text, file: file, line: line)
        XCTAssertEqual(message?.offersSupport, support, file: file, line: line)
        XCTAssertEqual(message?.readsMerchantAgain, readsAgain, file: file, line: line)
    }

    func testDeclined() {
        assertMessage(.orderRefused, "CardsRelay declined this order. Nothing was sent. Please contact support.",
                      support: true)
    }

    func testUnpaidOrdersPause() {
        assertMessage(.unpaidOrdersPaused(retryAfter: nil),
                      "New CardsRelay orders are paused because earlier ones were not paid. Please contact support.",
                      support: true)
    }

    func testUnpaidOrdersPauseSaysTheTimeLeftWhenCardsRelayGivesIt() {
        assertMessage(.unpaidOrdersPaused(retryAfter: 86_399),
                      "New CardsRelay orders are paused because earlier ones were not paid. Try again in 23:59:59 or contact support.",
                      support: true)
        assertMessage(.unpaidOrdersPaused(retryAfter: 7_730_941_132_800),
                      "New CardsRelay orders are paused because earlier ones were not paid. Please contact support.",
                      support: true)
        assertMessage(.unpaidOrdersPaused(retryAfter: 0),
                      "New CardsRelay orders are paused because earlier ones were not paid. Please contact support.",
                      support: true)
    }

    func testDailyLimit() {
        assertMessage(.dailyLimitReached, "You've reached today's limit. Please try again tomorrow.", support: true)
    }

    func testSoldOut() {
        assertMessage(.outOfStock(inputs: [], available: 0),
                      "This amount is sold out. Please choose another amount or provider.", readsAgain: true)
    }

    func testOutsideTheLimitsNamesTheLimitsCardsRelayNames() {
        let cases: [(CardsRelayAmount?, CardsRelayAmount?, String)] = [
            (amount("5.00"), amount("200"), "Please choose an amount from $5 to $200."),
            (amount("5.50"), nil, "The minimum is $5.50."),
            (nil, amount("200.00"), "The maximum is $200."),
            (nil, nil, "Please choose another amount."),
            (amount("abc"), amount("0"), "Please choose another amount."),
        ]
        for (min, max, end) in cases {
            let text = "This amount can't be bought right now. " + end
            assertMessage(.amountBelowLimit(inputs: [], min: min, max: max), text, readsAgain: true)
            assertMessage(.amountAboveLimit(inputs: [], min: min, max: max), text, readsAgain: true)
        }
    }

    func testDenominationNotSold() {
        assertMessage(.denominationNotOffered(inputs: []),
                      "This amount can't be bought right now. Please choose another amount.", readsAgain: true)
    }

    func testMerchantUnavailable() {
        for error in [CardsRelayError.merchantDisabled, .merchantNotFound] {
            assertMessage(error, "This merchant can't be bought from right now. Please choose another provider.")
        }
    }

    func testDashPaymentsUnavailable() {
        assertMessage(.cryptoUnavailable, "Dash payments are temporarily unavailable. Please try again later.")
    }

    func testTooManyRequests() {
        assertMessage(.rateLimited(retryAfter: 30), "Too many requests. Try again in 0:30.")
        assertMessage(.rateLimited(retryAfter: 90), "Too many requests. Try again in 1:30.")
    }

    func testAnyOtherDefiniteRefusal() {
        let others: [CardsRelayError] = [
            .invalidInput(inputs: ["refundAddress"]), .invalidInput(inputs: []), .mixedCartNotSupported,
            .quantityAboveLimit(inputs: [], maxQuantity: 1), .clientUnknown, .methodNotAllowed, .payloadTooLarge,
            .regionNotAllowed, .endpointNotFound, .orderNotFound,
            .unrecognised(code: "NEW", httpStatus: 422, inputs: []),
            .shieldedPaymentsUnavailable(.notForThisApp), .shieldedPaymentsUnavailable(.noDashPayment),
        ]
        for error in others {
            assertMessage(error, "The transaction wasn't sent, so nothing left your wallet. You can try again.",
                          support: true)
        }
    }

    /// The purchase handles these before it asks for a refusal's text.
    func testWhatIsNoRefusalHasNoMessage() {
        let others: [CardsRelayError] = [
            .orderMayExist(after: .orderRefused), .authInvalid, .noSession, .renewalAbandoned, .connectionFailed,
            .serviceUnavailable, .stillProcessing, .sessionStoreFailed, .idempotencyConflict, .notAvailableOnNetwork,
            .unrecognised(code: "NEW", httpStatus: 401, inputs: []), .unexpectedResponse(httpStatus: 401),
        ]
        for error in others { XCTAssertNil(CardsRelayRefusalMessage(error), "\(error)") }
    }
}
