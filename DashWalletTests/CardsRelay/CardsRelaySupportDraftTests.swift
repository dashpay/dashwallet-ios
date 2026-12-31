//
//  CardsRelaySupportDraftTests.swift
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

/// The email a wallet user can send to support after a refusal (AC-16): the five fields, readable, nothing else.
final class CardsRelaySupportDraftTests: XCTestCase {
    private func fields(_ draft: CardsRelaySupportDraft,
                        email: String?) throws -> (to: String, subject: String?, body: String?) {
        let url = try XCTUnwrap(draft.url(email: email, appVersion: "9.2.0"))
        let parts = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        XCTAssertEqual(parts.scheme, "mailto")
        func item(_ name: String) -> String? { parts.queryItems?.first { $0.name == name }?.value }
        XCTAssertEqual(parts.queryItems?.count, 2)
        return (parts.path, item("subject"), item("body"))
    }

    func testTheDraftHoldsTheFiveFields() throws {
        let draft = CardsRelaySupportDraft(merchant: "Mock Number", amount: Decimal(string: "52.75") ?? 0,
                                           code: "ORDER_REFUSED")
        let mail = try fields(draft, email: "reader@example.com")
        XCTAssertEqual(mail.to, "dash@support.cardsrelay.com,support@dash.org")
        XCTAssertEqual(mail.subject, "CardsRelay Issue: Order Refused")
        XCTAssertEqual(mail.body, """
        Merchant: Mock Number
        Amount: 52.75 USD
        Refusal code: ORDER_REFUSED
        App version: 9.2.0
        CardsRelay sign-in email: reader@example.com
        """)
    }

    func testSpecialCharactersStayReadable() throws {
        let name = "Ben & Jerry's + 50% #1 🍦\nsecond line = ?"
        let draft = CardsRelaySupportDraft(merchant: name, amount: 25, code: "ORDER_REFUSED")
        let url = try XCTUnwrap(draft.url(email: "a+b@example.com", appVersion: "9.2.0")).absoluteString
        XCTAssertFalse(url.contains("+"), "a mail app may read a plus as a space")
        let mail = try fields(draft, email: "a+b@example.com")
        XCTAssertEqual(mail.body?.contains(name), true)
        XCTAssertEqual(mail.body?.contains("a+b@example.com"), true)
    }

    func testAnUnknownEmailOrCodeIsSaidSo() throws {
        let mail = try fields(CardsRelaySupportDraft(merchant: "Mock", amount: 25, code: nil), email: nil)
        XCTAssertEqual(mail.body?.contains("CardsRelay sign-in email: unknown"), true)
        XCTAssertEqual(mail.body?.contains("Refusal code: unknown"), true)
    }

    func testBothAddressesAreOfferedToAWalletUserWithoutAMailApp() {
        XCTAssertEqual(CardsRelaySupportDraft.supportAddresses, "dash@support.cardsrelay.com, support@dash.org")
    }

    // MARK: - The card screen

    private let payment = String(repeating: "ab", count: 32)

    private func cardDraft(orderId: String? = "order-1", status: String? = "rejected",
                           code: String? = "UNDERPAID",
                           way: CardsRelaySupportDraft.Order.Payment? = nil) -> CardsRelaySupportDraft {
        CardsRelaySupportDraft(merchant: "Mock Fail", amount: 25, code: code,
                               order: .init(id: orderId, payment: way ?? .transaction(payment), status: status))
    }

    func testTheCardScreensDraftNamesTheOrderAndItsPayment() throws {
        let mail = try fields(cardDraft(), email: "reader@example.com")
        XCTAssertEqual(mail.to, "dash@support.cardsrelay.com,support@dash.org")
        XCTAssertEqual(mail.subject, "CardsRelay Issue: Gift Card Order")
        XCTAssertEqual(mail.body, """
        Merchant: Mock Fail
        Amount: 25 USD
        Order id: order-1
        Payment transaction: \(payment)
        Order state: rejected
        Error code: UNDERPAID
        App version: 9.2.0
        CardsRelay sign-in email: reader@example.com
        """)
    }

    func testWhatIsNotKnownIsSaidSo() throws {
        let mail = try fields(cardDraft(orderId: nil, status: nil, code: nil), email: nil)
        for line in ["Order id: unknown", "Order state: unknown", "Error code: none",
                     "CardsRelay sign-in email: unknown", "Payment transaction: \(payment)"] {
            XCTAssertEqual(mail.body?.contains(line), true, line)
        }
    }

    func testAShieldedOrdersDraftNamesTheShieldedBalanceInPlaceOfTheTransaction() throws {
        let mail = try fields(cardDraft(way: .shieldedBalance), email: "reader@example.com")
        XCTAssertEqual(mail.subject, "CardsRelay Issue: Gift Card Order")
        XCTAssertEqual(mail.body, """
        Merchant: Mock Fail
        Amount: 25 USD
        Order id: order-1
        Payment method: shielded balance
        Order state: rejected
        Error code: UNDERPAID
        App version: 9.2.0
        CardsRelay sign-in email: reader@example.com
        """)
    }

    func testAShieldedOrderCardsRelayNeverAnsweredAboutKeepsItsPaymentLine() throws {
        let mail = try fields(cardDraft(status: nil, code: nil, way: .shieldedBalance), email: nil)
        XCTAssertEqual(mail.body, """
        Merchant: Mock Fail
        Amount: 25 USD
        Order id: order-1
        Payment method: shielded balance
        Order state: unknown
        Error code: none
        App version: 9.2.0
        CardsRelay sign-in email: unknown
        """)
    }

    func testNoFieldOfTheDraftCanHoldACardSecretOrAnAddress() throws {
        let order = CardsRelaySavedOrder.fixture(txId: Data(repeating: 0x11, count: 32))
        let body = try XCTUnwrap(fields(cardDraft(), email: nil).body)
        for secret in [order.paymentAddress, order.refundAddress, "1111-2222", "1111222233334444"] {
            XCTAssertFalse(body.contains(secret), secret)
        }
        let names = Mirror(reflecting: cardDraft()).children.compactMap(\.label)
            + Mirror(reflecting: try XCTUnwrap(cardDraft().order)).children.compactMap(\.label)
        XCTAssertEqual(names, ["merchant", "amount", "code", "order", "id", "payment", "status"])
    }
}
