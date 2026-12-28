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
        XCTAssertEqual(mail.to, "support@dash.org")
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
}
