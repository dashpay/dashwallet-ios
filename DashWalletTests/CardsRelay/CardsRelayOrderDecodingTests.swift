//
//  CardsRelayOrderDecodingTests.swift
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

/// Decoding of the order body of `POST /gift-cards`, `GET /gift-cards/{id}` and `GET /gift-cards?txid=` (guide
/// §4/§5) into exact-text amounts and open enums. The JSON is hand-written with made-up values (see
/// `CardsRelayGuideFixtures`).
final class CardsRelayOrderDecodingTests: XCTestCase {
    private let refundTxId = "3f2a00000000000000000000000000000000000000000000000000000000c9d1"
    private let refundAddress = "yFakeRefundAddress0000000000000000000"

    private func decode(_ json: String) throws -> CardsRelayOrder {
        try JSONDecoder().decode(CardsRelayOrder.self, from: Data(json.utf8))
    }

    private func date(_ text: String) -> Date? {
        ISO8601DateFormatter().date(from: text)
    }

    private func cards(_ order: CardsRelayOrder,
                       file: StaticString = #filePath,
                       line: UInt = #line) -> [CardsRelayCard] {
        guard let cards = order.cards else {
            XCTFail("expected cards to be present", file: file, line: line)
            return []
        }
        return cards
    }

    // MARK: - The refund id on its own

    func testARefundIdWithoutTheRestOfTheRefundIsKept() throws {
        let order = try decode(CardsRelayGuideFixtures.rejectedRefundedWithThreeRefundFields)
        XCTAssertNil(order.refund)
        XCTAssertEqual(order.givenRefundTxId, "3f2a00000000000000000000000000000000000000000000000000000000c9d1")
    }

    func testARefundFieldOfTheWrongTypeIsMissingAndTheOrderStillReads() throws {
        let json = CardsRelayGuideFixtures.rejectedRefundedWithThreeRefundFields
            .replacingOccurrences(of: "\"cryptoAmount\": \"0.4999\"", with: "\"cryptoAmount\": 0.4999")
        let order = try decode(json)
        XCTAssertNil(order.refund)
        XCTAssertEqual(order.givenRefundTxId, "3f2a00000000000000000000000000000000000000000000000000000000c9d1")
        XCTAssertEqual(order.status, .rejected)
    }

    // MARK: - Guide §4 create response

    func testCreateResponseExample() throws {
        let order = try decode(CardsRelayGuideFixtures.createdOrder)
        XCTAssertEqual(order.id, "0b8f4a52-0000-4000-8000-000000000001")
        XCTAssertEqual(order.status, .unpaid)
        XCTAssertNil(order.reason)
        XCTAssertEqual(order.progress, .awaitingPayment)
        XCTAssertEqual(order.paymentCryptoAmount.text, "1.2345")
        XCTAssertEqual(order.paymentCryptoCurrency, "DASH")
        XCTAssertEqual(order.paymentFiatAmount.text, "47.50")
        XCTAssertEqual(order.paymentFiatCurrency, "USD")
        XCTAssertEqual(order.rate.text, "38.4615")
        XCTAssertEqual(order.percentDiscount.text, "5.0")
        XCTAssertEqual(order.savingsBasisPoints, 500)
        XCTAssertEqual(order.paymentURI, "dash:yFakeAddressFixture000000000000000000?amount=1.2345")
        XCTAssertEqual(order.expiresAt, date(CardsRelayGuideFixtures.orderExpiresAtText))
        XCTAssertNotNil(date(CardsRelayGuideFixtures.orderExpiresAtText))
        XCTAssertEqual(order.refundAddress, "yFakeAddressFixture000000000000000000")
        XCTAssertNil(order.cards)
        XCTAssertNil(order.refund)
        XCTAssertNil(order.partialRefund)
    }

    func testPremiumOrderKeepsNegativeDiscountAndReadsWithoutPaymentURI() throws {
        let order = try decode(CardsRelayGuideFixtures.premiumOrder)
        XCTAssertEqual(order.percentDiscount.text, "-1.5")
        XCTAssertEqual(order.savingsBasisPoints, -150)
        XCTAssertEqual(order.paymentCryptoAmount.text, "0.1499")
        XCTAssertEqual(order.rate.text, "133.4223")
        XCTAssertNil(order.paymentURI)
    }

    func testOrderWithoutRefundAddressReadsNil() throws {
        let order = try decode(CardsRelayGuideFixtures.orderWithoutRefundAddress)
        XCTAssertNil(order.refundAddress)
        XCTAssertEqual(order.status, .unpaid)
    }

    func testAmountsKeepExactText() throws {
        let created = try decode(CardsRelayGuideFixtures.createdOrder)
        XCTAssertEqual(created.paymentCryptoAmount.text, "1.2345")
        XCTAssertEqual(created.paymentCryptoAmount.decimal, Decimal(string: "1.2345"))

        let refunded = try decode(CardsRelayGuideFixtures.partialRefundRefunded)
        XCTAssertEqual(refunded.partialRefund?.details?.cryptoAmount.text, "0.1499")
    }

    // MARK: - Guide §4 fulfilled orders and cards

    func testFulfilledOrderWithTwoPinCardsInOrder() throws {
        let order = try decode(CardsRelayGuideFixtures.fulfilledTwoPinCards)
        XCTAssertEqual(order.status, .fulfilled)
        XCTAssertEqual(order.progress, .fulfilled)
        XCTAssertNil(order.reason)
        XCTAssertEqual(order.savingsBasisPoints, 500)
        XCTAssertEqual(order.cards, [
            CardsRelayCard(redeemType: .pin, number: "TEST-6A3A-36D8-F87E", pin: "4821",
                           barcodeValue: nil, barcodeFormat: nil,
                           barcodeURL: nil, redeemURL: nil, redeemURLChallenge: nil),
            CardsRelayCard(redeemType: .pin, number: "TEST-0C51-9B2E-44D7", pin: "9034",
                           barcodeValue: nil, barcodeFormat: nil,
                           barcodeURL: nil, redeemURL: nil, redeemURLChallenge: nil)
        ])
    }

    func testNumberCardCarriesNumberOnly() throws {
        let order = try decode(CardsRelayGuideFixtures.fulfilledNumberCard)
        XCTAssertEqual(cards(order), [
            CardsRelayCard(redeemType: .number, number: "FAKE-NUM-3333", pin: nil,
                           barcodeValue: nil, barcodeFormat: nil,
                           barcodeURL: nil, redeemURL: nil, redeemURLChallenge: nil)
        ])
    }

    func testBarcodeCardCarriesNumberPinBarcodeValueFormatAndSampleImage() throws {
        let order = try decode(CardsRelayGuideFixtures.fulfilledBarcodeCard)
        XCTAssertEqual(cards(order), [
            CardsRelayCard(redeemType: .barcode, number: "TEST-7C2E-5B10-A3F9", pin: "0004",
                           barcodeValue: "4000123456789012", barcodeFormat: .code128,
                           barcodeURL: "https://cards.example.invalid/barcode/fake.png",
                           redeemURL: nil, redeemURLChallenge: nil)
        ])
    }

    func testBarcodeCardWithValueButNoFormatHasNilFormat() throws {
        let order = try decode(CardsRelayGuideFixtures.fulfilledBarcodeValueWithoutFormatCard)
        XCTAssertEqual(cards(order), [
            CardsRelayCard(redeemType: .barcode, number: "TEST-1D4F-8E27-B6C0", pin: nil,
                           barcodeValue: "4000123456780019", barcodeFormat: nil,
                           barcodeURL: nil, redeemURL: nil, redeemURLChallenge: nil)
        ])
    }

    func testUrlCardCarriesNumberRedeemLinkAndChallenge() throws {
        let order = try decode(CardsRelayGuideFixtures.fulfilledUrlCard)
        XCTAssertEqual(cards(order), [
            CardsRelayCard(redeemType: .url, number: "FAKE-URL-5555", pin: nil,
                           barcodeValue: nil, barcodeFormat: nil, barcodeURL: nil,
                           redeemURL: "https://cards.example.invalid/redeem/fake",
                           redeemURLChallenge: "FAKECHAL")
        ])
    }

    func testTopLevelFirstCardCopyIsNotAddedAsACard() throws {
        let order = try decode(CardsRelayGuideFixtures.fulfilledTwoPinCards)
        XCTAssertEqual(cards(order).count, 2)
    }

    func testCardDescriptionNamesNoSecret() {
        let card = CardsRelayCard(redeemType: .url, number: "FAKE-URL-5555", pin: "0004",
                                  barcodeValue: nil, barcodeFormat: nil,
                                  barcodeURL: "https://cards.example.invalid/barcode/fake.png",
                                  redeemURL: "https://cards.example.invalid/redeem/fake",
                                  redeemURLChallenge: "FAKECHAL")
        let secrets = ["FAKE-URL-5555", "0004", "barcode/fake.png", "redeem/fake", "FAKECHAL"]
        let texts = [String(describing: card), String(reflecting: card), card.description, card.debugDescription]
        for text in texts {
            for secret in secrets {
                XCTAssertFalse(text.contains(secret), "a card description leaked \(secret)")
            }
        }
    }

    private func texts(of value: Any) -> [String] {
        var texts = [String(describing: value), String(reflecting: value)]
        if let described = value as? CustomStringConvertible { texts.append(described.description) }
        if let debugged = value as? CustomDebugStringConvertible { texts.append(debugged.debugDescription) }
        return texts
    }

    private func assertNoLeak(_ secrets: [String], in value: Any, _ name: String,
                              file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(secrets.isEmpty, file: file, line: line)
        for text in texts(of: value) {
            for secret in secrets {
                XCTAssertFalse(text.contains(secret), "\(name) description leaked \(secret)", file: file, line: line)
            }
        }
    }

    func testOrderWithPartialRefundDescribesItselfWithoutAddressUriOrCardSecrets() throws {
        let order = try decode(CardsRelayGuideFixtures.partialRefundRefunded)
        let partial = try XCTUnwrap(order.partialRefund)
        let details = try XCTUnwrap(partial.details)
        let card = try XCTUnwrap(order.cards?.first)
        let secrets = [order.refundAddress, order.paymentURI, details.address, card.number].compactMap { $0 }
        XCTAssertEqual(secrets.count, 4)

        assertNoLeak(secrets, in: order, "order")
        assertNoLeak(secrets, in: partial, "partial refund")
        assertNoLeak(secrets, in: details, "refund")
        for text in texts(of: order) {
            XCTAssertTrue(text.contains(order.id), "the order description names its id")
        }
    }

    func testRejectedOrderWithRefundDescribesItselfWithoutAddressOrUri() throws {
        let order = try decode(CardsRelayGuideFixtures.rejectedRefunded)
        let refund = try XCTUnwrap(order.refund)
        let secrets = [order.refundAddress, order.paymentURI, refund.address].compactMap { $0 }
        XCTAssertEqual(secrets.count, 3)

        assertNoLeak(secrets, in: order, "order")
        assertNoLeak(secrets, in: refund, "refund")
        for text in texts(of: order) {
            XCTAssertTrue(text.contains(order.id), "the order description names its id")
        }
        for text in texts(of: refund) {
            XCTAssertTrue(text.contains(refund.txId), "the refund description names its txid")
        }
    }

    func testOrderWithCardsDescribesItselfWithoutRedeemSecrets() throws {
        let order = try decode(CardsRelayGuideFixtures.fulfilledUrlCard)
        let card = try XCTUnwrap(order.cards?.first)
        let secrets = [card.number, card.redeemURL, card.redeemURLChallenge].compactMap { $0 }
        XCTAssertEqual(secrets.count, 3)
        assertNoLeak(secrets, in: order, "order")
    }

    // MARK: - Guide §5 status and reason

    func testRejectedReasonsDecodeToKnownCases() throws {
        let expected: [(String, CardsRelayOrderReason)] = [
            (CardsRelayGuideFixtures.rejectedQuoteExpired, .quoteExpired),
            (CardsRelayGuideFixtures.rejectedUnderpaid, .underpaid),
            (CardsRelayGuideFixtures.rejectedCancelled, .cancelled),
            (CardsRelayGuideFixtures.rejectedRefundPending, .refundPending),
            (CardsRelayGuideFixtures.rejectedRefundedWithoutRefund, .refunded)
        ]
        for (json, reason) in expected {
            let order = try decode(json)
            XCTAssertEqual(order.status, .rejected)
            XCTAssertEqual(order.reason, reason)
            XCTAssertEqual(order.progress, .rejected)
        }
    }

    func testPaidOrderIsInProgress() throws {
        let order = try decode(CardsRelayGuideFixtures.paidOrderWithoutCards)
        XCTAssertEqual(order.status, .paid)
        XCTAssertNil(order.reason)
        XCTAssertEqual(order.progress, .inProgress)
    }

    // MARK: - AC-19 forward compatibility

    func testUnrecognisedStatusKeepsTextAndCountsAsInProgress() throws {
        let order = try decode(CardsRelayGuideFixtures.unrecognisedStatusOrder)
        XCTAssertEqual(order.status, .unrecognised("on_hold"))
        XCTAssertEqual(order.progress, .inProgress)
        XCTAssertEqual(order.id, "0b8f4a52-0000-4000-8000-000000000001")
        XCTAssertEqual(order.paymentCryptoAmount.text, "1.2345")
    }

    func testRetiredFulfilmentFailedReasonIsKnown() throws {
        let order = try decode(CardsRelayGuideFixtures.rejectedFulfilmentFailed)
        XCTAssertEqual(order.reason, .fulfilmentFailed)
        XCTAssertEqual(order.progress, .rejected)
    }

    func testUnknownReasonKeepsText() throws {
        let order = try decode(CardsRelayGuideFixtures.rejectedUnknownReason)
        XCTAssertEqual(order.status, .rejected)
        XCTAssertEqual(order.reason, .unrecognised("SUPPLIER_ON_STRIKE"))
    }

    func testUnknownRedeemTypeKeepsTextAndOtherCardFields() throws {
        let order = try decode(CardsRelayGuideFixtures.fulfilledUnknownRedeemTypeCard)
        XCTAssertEqual(cards(order), [
            CardsRelayCard(redeemType: .unrecognised("hologram"), number: "FAKE-NEW-6666", pin: nil,
                           barcodeValue: nil, barcodeFormat: nil,
                           barcodeURL: nil, redeemURL: nil, redeemURLChallenge: nil)
        ])
    }

    func testUnknownPartialRefundStatusKeepsTextAndCount() throws {
        let order = try decode(CardsRelayGuideFixtures.partialRefundUnknownStatus)
        XCTAssertEqual(order.partialRefund?.cardsRefunded, 2)
        XCTAssertEqual(order.partialRefund?.status, .unrecognised("REFUND_STUCK"))
        XCTAssertNil(order.partialRefund?.details)
        XCTAssertEqual(cards(order).count, 1)
    }

    func testUnknownFieldsAreIgnored() throws {
        let order = try decode(CardsRelayGuideFixtures.orderWithUnknownFields)
        XCTAssertEqual(order.status, .unpaid)
        XCTAssertEqual(order.paymentFiatAmount.text, "47.50")
    }

    // MARK: - Refunds

    func testRefundWithAllFourDetails() throws {
        let order = try decode(CardsRelayGuideFixtures.rejectedRefunded)
        XCTAssertEqual(order.reason, .refunded)
        XCTAssertEqual(order.refund?.txId, refundTxId)
        XCTAssertEqual(order.refund?.cryptoAmount.text, "0.4999")
        XCTAssertEqual(order.refund?.address, refundAddress)
        XCTAssertEqual(order.refund?.sentAt, date("2026-12-01T10:00:00Z"))
        XCTAssertNotNil(order.refund?.sentAt)
    }

    func testRefundWithOnlyThreeOfFourFieldsIsAbsent() throws {
        let order = try decode(CardsRelayGuideFixtures.rejectedRefundedWithThreeRefundFields)
        XCTAssertNil(order.refund)
        XCTAssertEqual(order.reason, .refunded)
        XCTAssertEqual(order.status, .rejected)
    }

    func testRefundedReasonWithoutRefundIsStillRefunded() throws {
        let order = try decode(CardsRelayGuideFixtures.rejectedRefundedWithoutRefund)
        XCTAssertEqual(order.reason, .refunded)
        XCTAssertNil(order.refund)
    }

    // MARK: - Partial refunds on a fulfilled order

    func testPartialRefundPendingOnFulfilledOrder() throws {
        let order = try decode(CardsRelayGuideFixtures.partialRefundPending)
        XCTAssertEqual(order.status, .fulfilled)
        XCTAssertEqual(order.partialRefund?.cardsRefunded, 1)
        XCTAssertEqual(order.partialRefund?.status, .refundPending)
        XCTAssertNil(order.partialRefund?.details)
        XCTAssertNil(order.refund)
        XCTAssertEqual(cards(order).count, 1)
    }

    func testPartialRefundRefundedCarriesAllFourDetails() throws {
        let order = try decode(CardsRelayGuideFixtures.partialRefundRefunded)
        XCTAssertEqual(order.status, .fulfilled)
        XCTAssertEqual(order.partialRefund?.cardsRefunded, 1)
        XCTAssertEqual(order.partialRefund?.status, .refunded)
        XCTAssertEqual(order.partialRefund?.details?.txId, refundTxId)
        XCTAssertEqual(order.partialRefund?.details?.cryptoAmount.text, "0.1499")
        XCTAssertEqual(order.partialRefund?.details?.address, refundAddress)
        XCTAssertEqual(order.partialRefund?.details?.sentAt, date("2026-12-05T10:00:00Z"))
        XCTAssertNotNil(order.partialRefund?.details?.sentAt)
    }

    func testPartialRefundWithThreeOfFourDetailsKeepsCountAndStatus() throws {
        let order = try decode(CardsRelayGuideFixtures.partialRefundRefundedWithThreeDetails)
        XCTAssertEqual(order.partialRefund?.cardsRefunded, 1)
        XCTAssertEqual(order.partialRefund?.status, .refunded)
        XCTAssertNil(order.partialRefund?.details)
    }

    // MARK: - Cards present, missing or empty

    func testPaidOrderWithoutCardsReportsCardsAsNotKnown() throws {
        let order = try decode(CardsRelayGuideFixtures.paidOrderWithoutCards)
        XCTAssertNil(order.cards)
    }

    func testPaidOrderListsIssuedCardsSoFar() throws {
        let order = try decode(CardsRelayGuideFixtures.paidOrderWithIssuedCards)
        XCTAssertEqual(order.status, .paid)
        XCTAssertEqual(order.progress, .inProgress)
        XCTAssertEqual(cards(order).map { $0.number }, ["TEST-6A3A-36D8-F87E"])
    }

    func testEmptyCardsListStaysEmptyNotNil() throws {
        let order = try decode(CardsRelayGuideFixtures.paidOrderWithEmptyCards)
        XCTAssertEqual(order.cards, [])
    }

    // MARK: - Bodies that are not an order

    func testBodyWithoutExpiresAtThrows() {
        XCTAssertThrowsError(try decode(CardsRelayGuideFixtures.orderWithoutExpiresAt))
    }

    func testBodyWithoutStatusThrows() {
        XCTAssertThrowsError(try decode(CardsRelayGuideFixtures.orderWithoutStatus))
    }

    func testBodyWithoutIdThrows() {
        XCTAssertThrowsError(try decode(CardsRelayGuideFixtures.orderWithoutId))
    }

    func testBodyWithoutPaymentAmountThrows() {
        XCTAssertThrowsError(try decode(CardsRelayGuideFixtures.orderWithoutPaymentAmount))
    }

    func testBodyWithUnreadableExpiresAtThrows() {
        XCTAssertThrowsError(try decode(CardsRelayGuideFixtures.orderWithUnreadableExpiresAt))
    }

    // MARK: - Secrets and server text in dump, Mirror and descriptions

    private var secretOrderJSON: String {
        """
    {
      "id": "0b8f4a52-0000-4000-8000-000000000001",
      "status": "fulfilled",
      "expiresAt": "2026-11-18T15:30:00Z",
      "paymentCryptoAmount": "1.2345",
      "paymentCryptoCurrency": "DASH",
      "paymentFiatAmount": "47.50",
      "paymentFiatCurrency": "USD",
      "rate": "38.4615",
      "percentDiscount": "5.0",
      "paymentUrls": {"DASH.DASH": "dash:yFakePaymentUriSecret0000000?amount=1.2345"},
      "refundAddress": "yFakeRefundAddressSecret000000000",
      "cards": [{"redeemType": "pin", "number": "FAKE-NUM-SECRET-1", "pin": "PINSECRET9",
                 "barcodeUrl": "https://cards.example.invalid/barcode/secret.png",
                 "redeemUrl": "https://cards.example.invalid/redeem/secret",
                 "redeemUrlChallenge": "CHALLENGESECRET"}],
      "refund": {"txId": "\(refundTxId)", "cryptoAmount": "0.5", "address": "yFakeRefundDetailAddrSecret00000",
                 "sentAt": "2026-12-05T10:00:00Z"},
      "partialRefund": {"cardsRefunded": 1, "status": "REFUNDED", "txId": "\(refundTxId)",
                        "cryptoAmount": "0.1499", "address": "yFakePartialRefundAddrSecret0000",
                        "sentAt": "2026-12-05T10:00:00Z"}
    }
    """
    }

    private let secretValues = [
        "yFakePaymentUriSecret0000000", "yFakeRefundAddressSecret000000000", "FAKE-NUM-SECRET-1", "PINSECRET9",
        "cards.example.invalid/barcode/secret.png", "cards.example.invalid/redeem/secret", "CHALLENGESECRET",
        "yFakeRefundDetailAddrSecret00000", "yFakePartialRefundAddrSecret0000"
    ]

    private func assertNoSecrets(_ text: String, _ what: String, line: UInt = #line) {
        for secret in secretValues {
            XCTAssertFalse(text.contains(secret), "\(what) shows \(secret): \(text)", line: line)
        }
    }

    private func dumped(_ value: Any) -> String {
        var text = ""
        dump(value, to: &text)
        return text
    }

    private func mirrored(_ value: Any) -> String {
        String(describing: Array(Mirror(reflecting: value).children))
    }

    func testDumpAndMirrorOfOrderShowNoSecret() throws {
        let order = try decode(secretOrderJSON)
        XCTAssertNotNil(order.paymentURI)
        assertNoSecrets(dumped(order), "dump(order)")
        assertNoSecrets(mirrored(order), "Mirror(order)")
    }

    func testDumpAndMirrorOfCardShowNoSecret() throws {
        let card: CardsRelayCard = try XCTUnwrap(cards(decode(secretOrderJSON)).first)
        XCTAssertEqual(card.pin, "PINSECRET9")
        assertNoSecrets(dumped(card), "dump(card)")
        assertNoSecrets(mirrored(card), "Mirror(card)")
    }

    func testDumpAndMirrorOfRefundShowNoSecret() throws {
        let refund = try XCTUnwrap(decode(secretOrderJSON).refund)
        assertNoSecrets(dumped(refund), "dump(refund)")
        assertNoSecrets(mirrored(refund), "Mirror(refund)")
    }

    func testDumpAndMirrorOfPartialRefundWithDetailsShowNoSecret() throws {
        let partial = try XCTUnwrap(decode(secretOrderJSON).partialRefund)
        XCTAssertNotNil(partial.details)
        assertNoSecrets(dumped(partial), "dump(partialRefund)")
        assertNoSecrets(mirrored(partial), "Mirror(partialRefund)")
    }

    // MARK: - Guide of 10 December 2026: savings, barcode value and format

    private func barcodeOrderJSON(savings: String? = nil, card: String) -> String {
        let savingsLine = savings.map { "\"savings\": \($0)," } ?? ""
        return """
        {
          "id": "0b8f4a52-0000-4000-8000-000000000002",
          "status": "fulfilled",
          "expiresAt": "2026-11-18T15:30:00Z",
          "paymentCryptoAmount": "1.2345",
          "paymentCryptoCurrency": "DASH",
          "paymentFiatAmount": "47.50",
          "paymentFiatCurrency": "USD",
          "rate": "38.4615",
          \(savingsLine)
          "percentDiscount": "5.0",
          "cards": [\(card)]
        }
        """
    }

    private func onlyCard(_ card: String, file: StaticString = #filePath, line: UInt = #line) throws -> CardsRelayCard {
        let order = try decode(barcodeOrderJSON(card: card))
        return try XCTUnwrap(cards(order, file: file, line: line).first, file: file, line: line)
    }

    func testSavingsPositiveIsReadAsBasisPoints() throws {
        XCTAssertEqual(try decode(barcodeOrderJSON(savings: "500", card: "")).savingsBasisPoints, 500)
    }

    func testSavingsNegativeIsKeptSigned() throws {
        XCTAssertEqual(try decode(barcodeOrderJSON(savings: "-120", card: "")).savingsBasisPoints, -120)
    }

    func testMissingSavingsIsNilNotZero() throws {
        XCTAssertNil(try decode(barcodeOrderJSON(card: "")).savingsBasisPoints)
        let withoutSavings = CardsRelayGuideFixtures.createdOrder.replacingOccurrences(
            of: "\"savings\": 500,", with: "")
        XCTAssertFalse(withoutSavings.contains("savings"))
        XCTAssertNil(try decode(withoutSavings).savingsBasisPoints)
    }

    func testCardReadsBarcodeValueAndFormat() throws {
        let card = try onlyCard("""
        {"redeemType": "barcode", "number": "FAKE-BAR-1", "barcodeValue": "FAKEBARVALUE1",
         "barcodeFormat": "code128", "barcodeUrl": "https://cards.example.invalid/barcode/fake.png"}
        """)
        XCTAssertEqual(card.barcodeValue, "FAKEBARVALUE1")
        XCTAssertEqual(card.barcodeFormat, .code128)
        XCTAssertEqual(card.barcodeURL, "https://cards.example.invalid/barcode/fake.png")
    }

    func testCardBarcodeValueWithoutFormatHasNilFormat() throws {
        let card = try onlyCard(#"{"redeemType": "barcode", "number": "FAKE-BAR-2", "barcodeValue": "FAKEBARVALUE2"}"#)
        XCTAssertEqual(card.barcodeValue, "FAKEBARVALUE2")
        XCTAssertNil(card.barcodeFormat)
    }

    func testCardWithoutBarcodeFieldsHasNilValueAndFormat() throws {
        let card = try onlyCard(#"{"redeemType": "pin", "number": "FAKE-PIN-1", "pin": "0001"}"#)
        XCTAssertNil(card.barcodeValue)
        XCTAssertNil(card.barcodeFormat)
    }

    func testNumberCardCanCarryABarcodeValue() throws {
        let card = try onlyCard("""
        {"redeemType": "number", "number": "FAKE-NUM-7", "barcodeValue": "FAKEBARVALUE3", "barcodeFormat": "qr"}
        """)
        XCTAssertEqual(card.redeemType, .number)
        XCTAssertEqual(card.number, "FAKE-NUM-7")
        XCTAssertEqual(card.barcodeValue, "FAKEBARVALUE3")
        XCTAssertEqual(card.barcodeFormat, .qr)
    }

    func testEachBarcodeFormatIsItsCase() throws {
        let expected: [(String, CardsRelayBarcodeFormat)] = [
            ("code128", .code128), ("code128a", .code128a), ("itf", .itf), ("code39", .code39),
            ("pdf417", .pdf417), ("ean13", .ean13), ("upca", .upca), ("qr", .qr)
        ]
        for (wire, format) in expected {
            let card = try onlyCard("""
            {"redeemType": "barcode", "barcodeValue": "FAKEBARVALUE4", "barcodeFormat": "\(wire)"}
            """)
            XCTAssertEqual(card.barcodeFormat, format, "format \(wire)")
        }
    }

    func testUnknownBarcodeFormatKeepsItsText() throws {
        let card = try onlyCard("""
        {"redeemType": "barcode", "barcodeValue": "FAKEBARVALUE5", "barcodeFormat": "aztec"}
        """)
        XCTAssertEqual(card.barcodeFormat, .unrecognised("aztec"))
        XCTAssertEqual(card.barcodeValue, "FAKEBARVALUE5")
    }

    // MARK: - AC-18/AC-19 a card field of an unexpected JSON type drops only that field

    func testBarcodeValueSentAsNumberIsDroppedAndTheOrderStillDecodes() throws {
        let order = try decode(barcodeOrderJSON(savings: "500", card: """
        {"redeemType": "barcode", "number": "FAKE-BAR-9", "pin": "0009",
         "barcodeValue": 1234567890123456, "barcodeFormat": "code128"}
        """))
        let card = try XCTUnwrap(cards(order).first)
        XCTAssertNil(card.barcodeValue)
        XCTAssertEqual(card.number, "FAKE-BAR-9")
        XCTAssertEqual(card.pin, "0009")
        XCTAssertEqual(card.barcodeFormat, .code128)
        XCTAssertEqual(card.redeemType, .barcode)
        XCTAssertEqual(order.id, "0b8f4a52-0000-4000-8000-000000000002")
        XCTAssertEqual(order.status, .fulfilled)
        XCTAssertEqual(order.savingsBasisPoints, 500)
        XCTAssertEqual(order.paymentCryptoAmount.text, "1.2345")
    }

    func testBarcodeFormatSentAsNumberIsDroppedAndTheValueKept() throws {
        let order = try decode(barcodeOrderJSON(savings: "500", card: """
        {"redeemType": "barcode", "number": "FAKE-BAR-10", "pin": "0010",
         "barcodeValue": "FAKEBARVALUE10", "barcodeFormat": 128}
        """))
        let card = try XCTUnwrap(cards(order).first)
        XCTAssertNil(card.barcodeFormat)
        XCTAssertEqual(card.barcodeValue, "FAKEBARVALUE10")
        XCTAssertEqual(card.number, "FAKE-BAR-10")
        XCTAssertEqual(card.pin, "0010")
        XCTAssertEqual(card.redeemType, .barcode)
        XCTAssertEqual(order.status, .fulfilled)
        XCTAssertEqual(order.savingsBasisPoints, 500)
    }

    func testRedeemChallengeSentAsNumberIsDroppedAndTheOrderStillDecodes() throws {
        let order = try decode(barcodeOrderJSON(savings: "500", card: """
        {"redeemType": "url", "redeemUrl": "https://example.invalid/redeem/FAKE-15",
         "redeemUrlChallenge": 482113}
        """))
        let card = try XCTUnwrap(cards(order).first)
        XCTAssertNil(card.redeemURLChallenge)
        XCTAssertEqual(card.redeemURL, "https://example.invalid/redeem/FAKE-15")
        XCTAssertEqual(card.redeemType, .url)
        XCTAssertEqual(order.status, .fulfilled)
        XCTAssertEqual(order.savingsBasisPoints, 500)
    }

    func testEachLenientCardFieldOfAnyOtherJSONTypeIsDroppedAndTheOrderStillDecodes() throws {
        let kept = #""redeemType": "barcode", "number": "FAKE-NUM-16", "redeemUrl": "https://example.invalid/r/16""#
        let lenient: [(key: String, read: (CardsRelayCard) -> Any?)] = [
            ("barcodeValue", { $0.barcodeValue }),
            ("barcodeFormat", { $0.barcodeFormat }),
            ("redeemUrlChallenge", { $0.redeemURLChallenge })
        ]
        for field in lenient {
            for value in ["true", "{}", "[]", "null"] {
                let what = "\(field.key): \(value)"
                let card = try onlyCard("{\(kept), \"\(field.key)\": \(value)}")
                XCTAssertNil(field.read(card), what)
                XCTAssertEqual(card.number, "FAKE-NUM-16", what)
                XCTAssertEqual(card.redeemURL, "https://example.invalid/r/16", what)
                XCTAssertEqual(card.redeemType, .barcode, what)
            }
        }
    }

    func testCardWithoutRedeemTypeOrWithNullReportsItAsNotKnown() throws {
        let absent = try onlyCard(#"{"number": "FAKE-NUM-11"}"#)
        XCTAssertNil(absent.redeemType)
        XCTAssertEqual(absent.number, "FAKE-NUM-11")

        let null = try onlyCard(#"{"redeemType": null, "number": "FAKE-NUM-12"}"#)
        XCTAssertNil(null.redeemType)
        XCTAssertEqual(null.number, "FAKE-NUM-12")
    }

    func testCardRedeemTypeTextStillReadsKnownAndUnrecognisedCases() throws {
        XCTAssertEqual(try onlyCard(#"{"redeemType": "pin", "number": "FAKE-PIN-13"}"#).redeemType, .pin)
        XCTAssertEqual(try onlyCard(#"{"redeemType": "aztec-card", "number": "FAKE-NEW-14"}"#).redeemType,
                       .unrecognised("aztec-card"))
    }

    func testBarcodeValueIsNotShownByDescriptionDumpOrMirror() throws {
        let cardJSON = """
        {"redeemType": "barcode", "number": "FAKE-NUM-8", "barcodeValue": "BARVALUESECRET7",
         "barcodeFormat": "code128"}
        """
        let order = try decode(barcodeOrderJSON(savings: "500", card: cardJSON))
        let card = try XCTUnwrap(cards(order).first)
        XCTAssertEqual(card.barcodeValue, "BARVALUESECRET7")
        let views: [(String, String)] = texts(of: card).map { ("text(card)", $0) }
            + texts(of: order).map { ("text(order)", $0) }
            + [("dump(card)", dumped(card)), ("Mirror(card)", mirrored(card)),
               ("dump(order)", dumped(order)), ("Mirror(order)", mirrored(order))]
        for (what, text) in views {
            XCTAssertFalse(text.contains("BARVALUESECRET7"), "\(what) shows the barcode value: \(text)")
        }
    }

    func testPaymentUrlsWithANullOrOddValueOfAnotherCurrencyStillDecodes() throws {
        let discount = "\"percentDiscount\": \"5.0\""
        let base = orderJSON(status: "unpaid", reason: nil)
            .replacingOccurrences(of: discount, with: discount + ", PAYMENT")
        let withNull = base.replacingOccurrences(
            of: "PAYMENT", with: "\"paymentUrls\": {\"DASH.DASH\": \"dash:yAddr?amount=1.2345\", \"BTC.BTC\": null}")
        XCTAssertEqual(try decode(withNull).paymentURI, "dash:yAddr?amount=1.2345")
        let withNumber = base.replacingOccurrences(
            of: "PAYMENT", with: "\"paymentUrls\": {\"DASH.DASH\": \"dash:yAddr\", \"BTC.BTC\": 7}")
        XCTAssertEqual(try decode(withNumber).paymentURI, "dash:yAddr", "an odd value of another currency hid the URI")
    }

    private func orderJSON(status: String, reason: String?) -> String {
        let reasonLine = reason.map { "\"reason\": \"\($0)\"," } ?? ""
        return """
        {
          "id": "0b8f4a52-0000-4000-8000-000000000001", "status": "\(status)", \(reasonLine)
          "expiresAt": "2026-11-18T15:30:00Z", "paymentCryptoAmount": "1.2345",
          "paymentCryptoCurrency": "DASH", "paymentFiatAmount": "47.50", "paymentFiatCurrency": "USD",
          "rate": "38.4615", "percentDiscount": "5.0"
        }
        """
    }

    private func assertDescriptionsClean(_ order: CardsRelayOrder, raw: String, line: UInt = #line) {
        // ADR-0082: an unrecognised status or reason is described by its class, never by its text.
        for text in [order.description, order.debugDescription, "\(order)"] {
            XCTAssertTrue(text.contains("unrecognised"), "description lacks the class: \(text)", line: line)
            XCTAssertFalse(text.contains(raw), "description carries the raw server text: \(text)", line: line)
            XCTAssertFalse(text.unicodeScalars.contains { $0.value < 0x20 }, "control character: \(text)", line: line)
        }
    }

    func testUnrecognisedStatusWithControlCharacterIsCleanedInDescription() throws {
        let order = try decode(orderJSON(status: "\\u0007bell", reason: nil))
        XCTAssertEqual(order.status, .unrecognised("\u{7}bell"))
        assertDescriptionsClean(order, raw: "\u{7}bell")
    }

    func testUnrecognisedStatusOfLongTextIsCleanedInDescription() throws {
        let long = String(repeating: "a", count: 129)
        let order = try decode(orderJSON(status: long, reason: nil))
        assertDescriptionsClean(order, raw: long)
    }

    func testUnrecognisedReasonWithControlCharacterIsCleanedInDescription() throws {
        let order = try decode(orderJSON(status: "rejected", reason: "\\u0007bell"))
        XCTAssertEqual(order.reason, .unrecognised("\u{7}bell"))
        assertDescriptionsClean(order, raw: "\u{7}bell")
    }

    func testUnrecognisedReasonOfLongTextIsCleanedInDescription() throws {
        let long = String(repeating: "b", count: 129)
        let order = try decode(orderJSON(status: "rejected", reason: long))
        assertDescriptionsClean(order, raw: long)
    }

    // MARK: - Payment network

    /// A created order with this raw JSON as its `network`; `nil` leaves the field out.
    private func orderJSON(network: String?) -> String {
        json(CardsRelayGuideFixtures.createdOrder, network: network)
    }

    private func json(_ fixture: String, network: String?) -> String {
        let field = "\"network\": \"core\","
        XCTAssertTrue(fixture.contains(field), fixture)
        return fixture.replacingOccurrences(of: field, with: network.map { "\"network\": \($0)," } ?? "")
    }

    func testEachPaymentNetworkValueReadsAsItsOwnCaseAndNeverFailsTheOrder() throws {
        let rows: [(json: String?, expected: CardsRelayOrderNetwork)] = [
            ("\"core\"", .core), ("\"shielded\"", .shielded), (nil, .notNamed), ("null", .notNamed),
            ("\"Core\"", .unrecognised), ("\"\"", .unrecognised), ("\"platform\"", .unrecognised),
            ("7", .unrecognised), ("true", .unrecognised), ("{}", .unrecognised), ("[]", .unrecognised),
        ]
        for row in rows {
            let order = try decode(orderJSON(network: row.json))
            XCTAssertEqual(order.network, row.expected, "network: \(row.json ?? "missing")")
            XCTAssertEqual(order.status, .unpaid)
            XCTAssertEqual(order.paymentURI, "dash:yFakeAddressFixture000000000000000000?amount=1.2345")
        }
    }

    func testAnOrderWithoutAReadablePaymentNetworkStillGivesItsCardsAndRefund() throws {
        for (network, expected) in [(nil, .notNamed), ("7", .unrecognised)] as [(String?, CardsRelayOrderNetwork)] {
            let fulfilled = try decode(json(CardsRelayGuideFixtures.fulfilledTwoPinCards, network: network))
            XCTAssertEqual(fulfilled.network, expected)
            XCTAssertEqual(fulfilled.status, .fulfilled)
            XCTAssertEqual(cards(fulfilled).count, 2)

            let refunded = try decode(json(CardsRelayGuideFixtures.partialRefundRefunded, network: network))
            XCTAssertEqual(refunded.network, expected)
            XCTAssertEqual(refunded.partialRefund?.details?.cryptoAmount.text, "0.1499")
        }
    }

    func testOnlyTheNamedPaymentNetworkMatchesAndAnUnnamedOneCountsAsCore() {
        let matching: [(read: CardsRelayOrderNetwork, asked: [CardsRelayPaymentNetwork])] = [
            (.core, [.core]), (.shielded, [.shielded]), (.notNamed, [.core]), (.unrecognised, []),
        ]
        for (read, asked) in matching {
            for paymentNetwork in [CardsRelayPaymentNetwork.core, .shielded] {
                XCTAssertEqual(read.matches(paymentNetwork), asked.contains(paymentNetwork), "\(read)")
            }
        }
    }

    func testTheShieldedLinkIsReadApartFromTheCoreOne() throws {
        let core = "dash:yFakeAddressFixture000000000000000000?amount=1.2345"
        let shielded = "dash:tdash1fakeshieldedaddress?amount=1.2345"
        let coreEntry = "\"DASH.DASH\": \"\(core)\""
        func order(_ entries: String) throws -> CardsRelayOrder {
            try decode(CardsRelayGuideFixtures.createdOrder.replacingOccurrences(of: coreEntry, with: entries))
        }
        let alone = try order("\"DASH.SHIELDED\": \"\(shielded)\"")
        XCTAssertNil(alone.paymentURI)
        XCTAssertEqual(alone.shieldedPaymentURI, shielded)

        let besideCore = [("", nil), (", \"DASH.SHIELDED\": \"\(shielded)\"", shielded),
                          (", \"DASH.SHIELDED\": null", nil), (", \"DASH.SHIELDED\": 7", nil)]
        for (entry, expected) in besideCore {
            let read = try order(coreEntry + entry)
            XCTAssertEqual(read.paymentURI, core, entry)
            XCTAssertEqual(read.shieldedPaymentURI, expected, entry)
        }
    }
}
