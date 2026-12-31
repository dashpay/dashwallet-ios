//
//  CardsRelayPayableOrderTests.swift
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
import enum SwiftDashSDK.Bech32m
import XCTest

/// What CardsRelay's answer must say before it may be paid (AC-04), one test per reason it may not.
final class CardsRelayPayableOrderTests: XCTestCase {
    private typealias Refusal = CardsRelayPayableOrder.Refusal

    private let paymentAddress = "ybt3gVM6cM9WprG7bRTMst1YR2GnAbWGLr"
    private let refundAddress = "yRefundFixture"

    private func order(status: String = "unpaid", amount: String = "1.2345", currency: String = "DASH",
                       uri: String?? = nil, refund: String?? = nil,
                       id: String = "0b8f4a52-0000-4000-8000-000000000001") throws -> CardsRelayOrder {
        var object: [String: Any] = [
            "id": id, "status": status, "paymentCryptoAmount": amount,
            "paymentCryptoCurrency": currency, "paymentFiatAmount": "47.50", "paymentFiatCurrency": "USD",
            "rate": "38.4615", "percentDiscount": "5.0", "expiresAt": "2026-11-18T15:30:00Z",
        ]
        if let uri = uri ?? "dash:\(paymentAddress)?amount=\(amount)" { object["paymentUrls"] = ["DASH.DASH": uri] }
        if let refund = refund ?? refundAddress { object["refundAddress"] = refund }
        return try JSONDecoder().decode(CardsRelayOrder.self, from: JSONSerialization.data(withJSONObject: object))
    }

    private func check(_ order: CardsRelayOrder,
                       network: WalletEnvironment.NetworkKind = .testnet) -> Result<CardsRelayPayableOrder, Refusal> {
        CardsRelayPayableOrder.check(order, sentRefundAddress: refundAddress, network: network,
                                     paymentNetwork: .core)
    }

    private func assertRefused(_ order: CardsRelayOrder, _ expected: Refusal,
                               network: WalletEnvironment.NetworkKind = .testnet,
                               file: StaticString = #filePath, line: UInt = #line) {
        switch check(order, network: network) {
        case .success: XCTFail("the order can be paid", file: file, line: line)
        case .failure(let refusal): XCTAssertEqual(refusal, expected, file: file, line: line)
        }
    }

    // MARK: - Can be paid

    func testAnUnpaidOrderIsPaidByItsExactAmountToItsAddress() throws {
        let payable = try check(order()).get()
        XCTAssertEqual(payable.id, "0b8f4a52-0000-4000-8000-000000000001")
        XCTAssertEqual(payable.paymentAddress, paymentAddress)
        XCTAssertEqual(payable.amount, 123_450_000)
        XCTAssertEqual(payable.expiresAt, ISO8601DateFormatter().date(from: "2026-11-18T15:30:00Z"))
    }

    func testAMainnetOrderIsPaidToItsMainnetAddressWithAMainnetRefundAddress() throws {
        let address = "Xags3HEXJ4G4Uuf8va2eSxLCw2KCyEhiJ7"
        let refund = "XoJA8qE3N2Y3jMLEtZ3vcN42qseZ8LvFf5"
        let answer = try order(uri: "dash:\(address)?amount=1.2345", refund: refund)
        let payable = try CardsRelayPayableOrder.check(answer, sentRefundAddress: refund, network: .mainnet,
                                                       paymentNetwork: .core).get()
        XCTAssertEqual(payable.paymentAddress, address)
        XCTAssertEqual(payable.amount, 123_450_000)
    }

    func testALinkWithNoAmountIsPaidByTheOrdersAmount() throws {
        let payable = try check(order(uri: "dash:\(paymentAddress)")).get()
        XCTAssertEqual(payable.amount, 123_450_000)
    }

    func testTheSameAmountWrittenWithTrailingZerosIsOneAmount() throws {
        XCTAssertNoThrow(try check(order(uri: "dash:\(paymentAddress)?amount=1.23450000")).get())
    }

    func testAnExpiredOrderIsNotThisChecksToRefuse() throws {
        let payable = try check(order()).get()
        XCTAssertLessThan(payable.expiresAt, Date(), "the fixture is long expired")
    }

    // MARK: - Cannot be paid

    func testOnlyAnOrderAwaitingPaymentIsPaid() throws {
        for status in ["paid", "fulfilled", "rejected", "brand-new-status"] {
            assertRefused(try order(status: status), .notAwaitingPayment)
        }
    }

    func testAnotherCurrencyIsRefused() throws {
        assertRefused(try order(currency: "BTC"), .notInDash)
    }

    func testNoLinkOrALinkWithNoAddressIsRefused() throws {
        for uri in [String?.none, "", "dash:", "dash:?amount=1.2345", "bitcoin:\(paymentAddress)?amount=1.2345"] {
            assertRefused(try order(uri: .some(uri)), .noPaymentAddress)
        }
    }

    func testAnAddressOfAnotherNetworkIsRefused() throws {
        assertRefused(try order(), .addressNotOnNetwork, network: .mainnet)
    }

    func testAShieldedOrUnreadableAddressIsRefused() throws {
        for address in ["tdash1zqqqqqqqqqqqqqqqqqqqqqqqqqqqqqq", "ybt3gVM6cM9WprG7bRTMst1YR2GnAbWGLX"] {
            assertRefused(try order(uri: "dash:\(address)?amount=1.2345"), .addressNotOnNetwork)
        }
    }

    func testAnAmountThatIsNotAPositiveNumberOfDuffsIsRefused() throws {
        for amount in ["0", "0.00000000", "-1", "", "abc", "1e2", "1.2345 DASH", "1.123456789"] {
            assertRefused(try order(amount: amount, uri: "dash:\(paymentAddress)"), .noPositiveAmount)
        }
    }

    func testTwoDifferentAmountsAreRefused() throws {
        for amount in ["1.2346", "0", "9", "1.234500001"] {
            assertRefused(try order(uri: "dash:\(paymentAddress)?amount=\(amount)"), .twoAmounts)
        }
    }

    func testALinkAmountThatCannotBeReadIsNotTakenAsMissing() throws {
        for query in ["?amount=abc", "?amount=", "?amount=-1", "&amount=abc", "?req-amount=x"] {
            assertRefused(try order(uri: "dash:\(paymentAddress)\(query)"), .twoAmounts)
        }
    }

    func testALinkThatNamesItsAmountMoreThanOnceOrAnotherWayIsRefused() throws {
        for query in ["?amount=1.2345&amount=1.2345", "?amount=2&amount=1.2345", "?amount=1.2345&req-amount=1.2345",
                      "?amount=1.2345&%61mount=9", "?Amount=9", "?amount", "?amount=1.23450000000001e0",
                      "?amount=%201.2345"] {
            assertRefused(try order(uri: "dash:\(paymentAddress)\(query)"), .twoAmounts)
        }
    }

    /// A link that asks for a payment request, a requirement the wallet cannot meet, or whose query is broken is not
    /// paid to its plain address, as the Send flow and the scanner refuse it (`BIP70URI.amountSource`).
    func testALinkThatDemandsMoreThanItsAddressIsRefused() throws {
        for query in ["?amount=1.2345&req-r=https://pay.example/request", "?amount=1.2345&req-foo=1",
                      "?amount=1.2345&r=https://pay.example/request", "?r=https://pay.example/request",
                      "?amount=1.2345&r=https://pay.example/a&r=https://pay.example/b",
                      "?amount=1.2345&req-sender=a://x&req-sender=b://y", "?amount=1.2345&req-sender=someapp", "?amount=1.2345&label=a\nb"] {
            assertRefused(try order(uri: "dash:\(paymentAddress)\(query)"), .unpayableLink)
        }
        if case .failure(let refusal) = check(try order(uri: "dash:\(paymentAddress)?amount=1.2345&label=Shop&message=Card"),
                                              network: .testnet) {
            XCTFail("a plain link with a label and a message is refused: \(refusal)")
        }
    }

    func testAnIdThatCannotBeReadBackIsRefused() throws {
        for id in ["", "a/b", "a b", String(repeating: "a", count: 129)] {
            assertRefused(try order(id: id), .unusableId)
        }
    }

    func testAMissingRefundAddressIsRefused() throws {
        assertRefused(try order(refund: .some(nil)), .noRefundAddress)
    }

    func testAnotherRefundAddressIsRefused() throws {
        assertRefused(try order(refund: "ySomeoneElse"), .otherRefundAddress)
    }

    // MARK: - The payment network

    private static let networkKey = "CURRENT_CHAIN_TYPE_KEY"

    /// Runs the block once per Dash network a wallet can be on, and puts the active one back.
    private func underEachActiveNetwork(_ block: (WalletEnvironment.NetworkKind) throws -> Void) rethrows {
        let saved = UserDefaults.standard.object(forKey: Self.networkKey)
        defer {
            if let saved {
                UserDefaults.standard.set(saved, forKey: Self.networkKey)
            } else {
                UserDefaults.standard.removeObject(forKey: Self.networkKey)
            }
        }
        for active in [WalletEnvironment.NetworkKind.mainnet, .testnet, .devnet] {
            UserDefaults.standard.set(active.rawValue, forKey: Self.networkKey)
            try block(active)
        }
    }

    private func shieldedAddress(mainnet: Bool = false) throws -> String {
        try XCTUnwrap(Bech32m.encode(hrp: Bech32m.platformHrp(mainnet: mainnet),
                                     data: Data([0x10] + Array(repeating: 0x42, count: 43))))
    }

    private func platformAddress() throws -> String {
        try XCTUnwrap(Bech32m.encode(hrp: Bech32m.platformHrp(mainnet: false),
                                     data: Data([0xb0] + Array(repeating: 0x42, count: 20))))
    }

    /// An answer with these payment links; `nil` leaves the payment network out.
    private func answer(network: String?, links: [String: String],
                        refund: String? = "yRefundFixture") throws -> CardsRelayOrder {
        var object: [String: Any] = [
            "id": "0b8f4a52-0000-4000-8000-000000000002", "status": "unpaid", "paymentCryptoAmount": "0.61728395",
            "paymentCryptoCurrency": "DASH", "paymentFiatAmount": "23.75", "paymentFiatCurrency": "USD",
            "rate": "38.4615", "percentDiscount": "5.0", "expiresAt": "2026-12-30T15:30:00Z", "paymentUrls": links,
        ]
        object["network"] = network
        object["refundAddress"] = refund
        return try JSONDecoder().decode(CardsRelayOrder.self, from: JSONSerialization.data(withJSONObject: object))
    }

    private func shieldedAnswer(network: String? = "shielded", to address: String? = nil,
                                query: String = "?amount=0.61728395",
                                refund: String? = "yRefundFixture") throws -> CardsRelayOrder {
        try answer(network: network, links: ["DASH.SHIELDED": "dash:\(address ?? shieldedAddress())\(query)"],
                   refund: refund)
    }

    private func checkShielded(_ order: CardsRelayOrder, network: WalletEnvironment.NetworkKind = .testnet)
        -> Result<CardsRelayPayableOrder, Refusal> {
        CardsRelayPayableOrder.check(order, sentRefundAddress: refundAddress, network: network,
                                     paymentNetwork: .shielded)
    }

    func testAShieldedOrderIsPaidByItsExactAmountToItsShieldedAddress() throws {
        let both = ["DASH.SHIELDED": "dash:\(try shieldedAddress())?amount=0.61728395",
                    "DASH.DASH": "dash:\(paymentAddress)?amount=9"]
        let orders = [try shieldedAnswer(), try shieldedAnswer(query: ""), try answer(network: "shielded", links: both)]
        try underEachActiveNetwork { active in
            for order in orders {
                let payable = try checkShielded(order).get()
                XCTAssertEqual(payable.paymentNetwork, .shielded, "\(active)")
                XCTAssertEqual(payable.paymentAddress, try shieldedAddress(), "\(active)")
                XCTAssertEqual(payable.amount, 61_728_395, "\(active)")
                XCTAssertEqual(payable.expiresAt, order.expiresAt, "\(active)")
            }
            let mainnet = try shieldedAddress(mainnet: true)
            let payable = try checkShielded(shieldedAnswer(to: mainnet), network: .mainnet).get()
            XCTAssertEqual(payable.paymentAddress, mainnet, "\(active)")
        }
    }

    func testTheStagingAnswerToAShieldedOrderIsPayable() throws {
        let order = try JSONDecoder().decode(CardsRelayOrder.self,
                                             from: Data(CardsRelayGuideFixtures.stagingShieldedOrder.utf8))
        let sentRefundAddress = "ybt3gVM6cM9WprG7bRTMst1YR2GnAbWGLr"
        XCTAssertTrue(CardsRelayAPI.isRefundAddress(sentRefundAddress, on: .testnet), "placeOrder would not send it")
        let payable = try CardsRelayPayableOrder.check(
            order, sentRefundAddress: sentRefundAddress, network: .testnet, paymentNetwork: .shielded).get()
        XCTAssertEqual(payable.paymentNetwork, .shielded)
        XCTAssertEqual(payable.paymentAddress, CardsRelayGuideFixtures.shieldedAddress)
        XCTAssertEqual(payable.amount, 28_746_800)
    }

    func testAShieldedOrderThatIsNotWhatWasAskedIsRefusedUnderEveryActiveNetwork() throws {
        let brokenAddress = String(try shieldedAddress().dropLast()) + "b"
        let core = "dash:\(paymentAddress)?amount=0.61728395"
        let refused: [(expected: Refusal, answers: [String: CardsRelayOrder])] = [
            (.otherPaymentNetwork, [
                "a Core order": try answer(network: "core", links: ["DASH.DASH": core]),
                "another network": try shieldedAnswer(network: "platform"),
                "no network": try shieldedAnswer(network: nil),
            ]),
            (.noPaymentAddress, [
                "no link": try answer(network: "shielded", links: [:]),
                "only the Core link": try answer(network: "shielded", links: ["DASH.DASH": core]),
                "no address": try answer(network: "shielded", links: ["DASH.SHIELDED": "dash:?amount=0.61728395"]),
            ]),
            (.notShieldedAddress, [
                "a Core address": try shieldedAnswer(to: paymentAddress),
                "a Platform address": try shieldedAnswer(to: platformAddress()),
                "a mainnet address": try shieldedAnswer(to: shieldedAddress(mainnet: true)),
                "an unreadable address": try shieldedAnswer(to: brokenAddress),
            ]),
            (.twoAmounts, [
                "another amount": try shieldedAnswer(query: "?amount=0.61728396"),
                "two amounts": try shieldedAnswer(query: "?amount=0.61728395&amount=0.61728395"),
            ]),
            (.unpayableLink, [
                "an unknown requirement": try shieldedAnswer(query: "?amount=0.61728395&req-foo=1"),
                "a payment request": try shieldedAnswer(query: "?r=https://pay.example/request"),
                "InstantSend": try shieldedAnswer(query: "?amount=0.61728395&req-IS=1"),
            ]),
            (.noRefundAddress, [
                "no refund address": try shieldedAnswer(refund: nil),
            ]),
            (.otherRefundAddress, [
                "another refund address": try shieldedAnswer(refund: "ySomeoneElse"),
            ]),
        ]
        XCTAssertNil(DashAddressClassifier.decodeBech32m(brokenAddress))
        underEachActiveNetwork { active in
            for (expected, answers) in refused {
                for (name, order) in answers {
                    switch checkShielded(order) {
                    case .success: XCTFail("\(name) can be paid under \(active)")
                    case .failure(let refusal): XCTAssertEqual(refusal, expected, "\(name) under \(active)")
                    }
                }
            }
        }
    }

    func testATestnetShieldedAddressIsNotPaidForAMainnetOrder() throws {
        let order = try shieldedAnswer()
        underEachActiveNetwork { active in
            switch checkShielded(order, network: .mainnet) {
            case .success: XCTFail("can be paid under \(active)")
            case .failure(let refusal): XCTAssertEqual(refusal, .notShieldedAddress, "\(active)")
            }
        }
    }

    func testACoreOrderIsPaidWhenItsNetworkIsCoreOrNotNamedAndNamesCore() throws {
        let links = ["DASH.DASH": "dash:\(paymentAddress)?amount=0.61728395&req-IS=1",
                     "DASH.SHIELDED": "dash:\(try shieldedAddress())?amount=9"]
        for network in ["core", nil] {
            let payable = try check(answer(network: network, links: links)).get()
            XCTAssertEqual(payable.paymentNetwork, .core)
            XCTAssertEqual(payable.paymentAddress, paymentAddress)
        }
        for network in ["shielded", "Core", ""] {
            assertRefused(try answer(network: network, links: links), .otherPaymentNetwork)
        }
        assertRefused(try answer(network: "core", links: ["DASH.SHIELDED": "dash:\(try shieldedAddress())"]),
                      .noPaymentAddress)
    }

    // MARK: - Privacy

    func testNoDescriptionOfAShieldedOrderShowsItsAddress() throws {
        let payable = try checkShielded(shieldedAnswer()).get()
        var dumped = ""
        dump(payable, to: &dumped)
        for text in [dumped, "\(payable)", String(reflecting: payable)] {
            XCTAssertFalse(text.contains(try shieldedAddress()), text)
            XCTAssertTrue(text.contains("shielded"), text)
        }
        let order = try shieldedAnswer()
        dumped = ""
        dump(order, to: &dumped)
        for text in [dumped, "\(order)", String(reflecting: order)] {
            XCTAssertTrue(text.contains("shielded"), text)
            for hidden in ["dash:", try shieldedAddress(), refundAddress] {
                XCTAssertFalse(text.contains(hidden), text)
            }
        }
    }

    func testNoDescriptionShowsAnAddress() throws {
        let payable = try check(order()).get()
        var dumped = ""
        dump(payable, to: &dumped)
        for text in [dumped, "\(payable)", String(reflecting: payable)] {
            XCTAssertFalse(text.contains(paymentAddress), text)
        }
    }
}
