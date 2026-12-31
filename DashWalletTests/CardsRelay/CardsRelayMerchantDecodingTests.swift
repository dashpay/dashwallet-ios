//
//  CardsRelayMerchantDecodingTests.swift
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

@testable import dashpay
import XCTest

/// Decoding of `GET /merchants/{id}` (guide §3) into exact-text amounts and open enums.
/// The JSON is hand-written with made-up values (see `CardsRelayGuideFixtures`).
final class CardsRelayMerchantDecodingTests: XCTestCase {
    private func decode(_ json: String) throws -> CardsRelayMerchant {
        try JSONDecoder().decode(CardsRelayMerchant.self, from: Data(json.utf8))
    }

    private func fixedList(_ merchant: CardsRelayMerchant,
                           file: StaticString = #filePath,
                           line: UInt = #line) -> [CardsRelayFixedDenomination] {
        guard case .fixed(let list) = merchant.denominations else {
            XCTFail("expected .fixed denominations", file: file, line: line)
            return []
        }
        return list
    }

    // MARK: - Guide §3 examples

    func testFixedMerchantExample() throws {
        let merchant = try decode(CardsRelayGuideFixtures.fixedMerchant)
        XCTAssertEqual(merchant.id, "demo-product-fixed")
        XCTAssertTrue(merchant.isEnabled)
        XCTAssertEqual(merchant.redeemType, .pin)
        XCTAssertEqual(merchant.lowestSavingsBasisPoints, 350)

        let list = fixedList(merchant)
        XCTAssertEqual(list.map { $0.amount.text }, ["10", "25", "50"])
        XCTAssertEqual(list.map { $0.stock }, [4, 12, 0])
        XCTAssertEqual(list.map { $0.savingsBasisPoints }, [300, 350, nil])
    }

    func testRangeMerchantExample() throws {
        let merchant = try decode(CardsRelayGuideFixtures.rangeMerchant)
        XCTAssertEqual(merchant.id, "demo-product-range")
        XCTAssertTrue(merchant.isEnabled)
        XCTAssertEqual(merchant.redeemType, .url)
        XCTAssertEqual(merchant.lowestSavingsBasisPoints, 200)

        guard case .range(let min, let max, let bands) = merchant.denominations else {
            return XCTFail("expected .range denominations")
        }
        XCTAssertEqual(min.text, "5")
        XCTAssertEqual(max.text, "500.50")
        XCTAssertEqual(bands.count, 2)
        XCTAssertEqual(bands[0].min.text, "5")
        XCTAssertEqual(bands[0].max.text, "99.99")
        XCTAssertEqual(bands[0].basisPoints, 200)
        XCTAssertEqual(bands[1].min.text, "100")
        XCTAssertEqual(bands[1].max.text, "500.50")
        XCTAssertEqual(bands[1].basisPoints, 450)
    }

    // MARK: - Edge cases

    func testSoldOutDenominationIsListedWithZeroStockAndNoSavings() throws {
        let merchant = try decode(CardsRelayGuideFixtures.soldOutDenominationMerchant)
        let list = fixedList(merchant)
        XCTAssertEqual(list.map { $0.amount.text }, ["25", "50"])
        XCTAssertEqual(list[1].stock, 0)
        XCTAssertNil(list[1].savingsBasisPoints)
        XCTAssertEqual(list[0].stock, 3)
        XCTAssertEqual(list[0].savingsBasisPoints, 100)
    }

    func testPremiumFixedCardKeepsNegativeSavings() throws {
        let merchant = try decode(CardsRelayGuideFixtures.premiumFixedMerchant)
        XCTAssertEqual(merchant.lowestSavingsBasisPoints, -150)
        XCTAssertEqual(fixedList(merchant).map { $0.savingsBasisPoints }, [-150, -100])
    }

    func testPremiumRangeCardKeepsNegativeBandSavings() throws {
        let merchant = try decode(CardsRelayGuideFixtures.premiumRangeMerchant)
        XCTAssertEqual(merchant.lowestSavingsBasisPoints, -150)
        guard case .range(_, _, let bands) = merchant.denominations else {
            return XCTFail("expected .range denominations")
        }
        XCTAssertEqual(bands.map { $0.basisPoints }, [-150])
    }

    func testUnknownDenominationsTypeIsUnrecognisedAndMerchantStillDecodes() throws {
        let merchant = try decode(CardsRelayGuideFixtures.unknownDenominationsTypeMerchant)
        XCTAssertEqual(merchant.id, "demo-giftbox")
        XCTAssertEqual(merchant.denominations, .unrecognised("giftbox"))
    }

    func testNullRedeemTypeIsNil() throws {
        let merchant = try decode(CardsRelayGuideFixtures.nullRedeemTypeMerchant)
        XCTAssertNil(merchant.redeemType)
        XCTAssertFalse(merchant.isEnabled)
    }

    func testUnknownRedeemTypeKeepsItsText() throws {
        let merchant = try decode(CardsRelayGuideFixtures.unknownRedeemTypeMerchant)
        XCTAssertEqual(merchant.redeemType, .unrecognised("qr"))
    }

    func testKnownRedeemTypes() throws {
        XCTAssertEqual(try decode(CardsRelayGuideFixtures.soldOutDenominationMerchant).redeemType, .number)
        XCTAssertEqual(try decode(CardsRelayGuideFixtures.premiumFixedMerchant).redeemType, .barcode)
    }

    func testAmountTextIsKeptExactAndDecimalIsReadOnDemand() throws {
        let merchant = try decode(CardsRelayGuideFixtures.fractionalAmountMerchant)
        guard case .range(let min, let max, let bands) = merchant.denominations else {
            return XCTFail("expected .range denominations")
        }
        XCTAssertEqual(min.text, "52.5")
        XCTAssertEqual(min.decimal, Decimal(string: "52.5"))
        XCTAssertEqual(max.text, "not-a-number")
        XCTAssertNil(max.decimal)
        XCTAssertEqual(bands[0].min.text, "52.5")
        XCTAssertEqual(bands[0].max.text, "not-a-number")
    }

    func testAmountWithTrailingZerosIsNotRounded() throws {
        let merchant = try decode(CardsRelayGuideFixtures.rangeMerchant)
        guard case .range(_, let max, _) = merchant.denominations else {
            return XCTFail("expected .range denominations")
        }
        XCTAssertEqual(max.text, "500.50")
        XCTAssertEqual(max.decimal, Decimal(string: "500.5"))
    }

    func testUnknownExtraFieldsAreIgnored() throws {
        let merchant = try decode(CardsRelayGuideFixtures.unknownFieldsMerchant)
        XCTAssertEqual(merchant.id, "demo-extra-fixed")
        XCTAssertEqual(fixedList(merchant).map { $0.amount.text }, ["10"])
    }

    // MARK: - Guide of 10 December 2026: nullable redeemType

    func testNullStockOrSavingsOfOneDenominationReadsAsNotKnown() throws {
        let json = """
        {"id": "demo-null-fixed", "enabled": true, "denominationsType": "fixed", "denominations": ["10", "25"],
         "savingsPercentage": 100, "savingsByDenomination": {"10": 100, "25": null}, "stock": {"10": null, "25": 3}}
        """
        let merchant = try decode(json)
        guard case .fixed(let denominations) = merchant.denominations else { return XCTFail("not fixed") }
        XCTAssertEqual(denominations.map(\.stock), [nil, 3])
        XCTAssertEqual(denominations.map(\.savingsBasisPoints), [100, nil])
    }

    private func merchantJSON(redeemType: String? = nil) -> String {
        let lines = [redeemType.map { "\"redeemType\": \($0)," }]
        return """
        {
          "id": "demo-redeem-fixed",
          "enabled": true,
          \(lines.compactMap { $0 }.joined(separator: "\n  "))
          "denominationsType": "fixed",
          "denominations": ["10"],
          "savingsPercentage": 100,
          "savingsByDenomination": {"10": 100},
          "stock": {"10": 1}
        }
        """
    }

    func testMissingRedeemTypeIsNil() throws {
        XCTAssertNil(try decode(merchantJSON()).redeemType)
    }

    func testExplicitNullRedeemTypeIsNil() throws {
        XCTAssertNil(try decode(merchantJSON(redeemType: "null")).redeemType)
    }

    func testKnownRedeemTypeStillRead() throws {
        XCTAssertEqual(try decode(merchantJSON(redeemType: "\"pin\"")).redeemType, .pin)
    }

    // MARK: - CardsRelayAmount

    func testAmountTextAndDecimal() {
        let amount = CardsRelayAmount(text: "52.5")
        XCTAssertEqual(amount.text, "52.5")
        XCTAssertEqual(amount.decimal, Decimal(string: "52.5"))
        XCTAssertEqual(amount, CardsRelayAmount(text: "52.5"))
        XCTAssertNotEqual(amount, CardsRelayAmount(text: "52.50"))
    }

    func testAmountNonDecimalTextHasNoDecimal() {
        XCTAssertNil(CardsRelayAmount(text: "abc").decimal)
        XCTAssertNil(CardsRelayAmount(text: "").decimal)
    }

    /// `Decimal(string:)` reads a numeric prefix and ignores the rest; the whole text must be the number.
    func testAmountWithTrailingOrMalformedTextHasNoDecimal() {
        for text in ["52.5junk", "en", "1.2.3", "123e", "1e3", " 52.5", "52.5 ", "52.", ".5", "+5", "5,5",
                     "-", "--5", "-.5", "5-"] {
            XCTAssertNil(CardsRelayAmount(text: text).decimal, text)
        }
        // A premium card's discount is negative.
        XCTAssertEqual(CardsRelayAmount(text: "-1.5").decimal, Decimal(string: "-1.5"))
        XCTAssertEqual(CardsRelayAmount(text: "-5").decimal, Decimal(-5))
        XCTAssertEqual(CardsRelayAmount(text: "0").decimal, Decimal(0))
        XCTAssertEqual(CardsRelayAmount(text: "500.50").decimal, Decimal(string: "500.5"))
    }

    /// `Decimal` rounds a longer text: past 30 bytes after the sign the amount has no decimal (review T3).
    func testAmountLongerThanThirtyBytesHasNoDecimal() {
        let thirty = "1." + String(repeating: "1", count: 28)
        XCTAssertEqual(thirty.utf8.count, 30)
        XCTAssertEqual(CardsRelayAmount(text: thirty).decimal, Decimal(string: thirty))
        XCTAssertEqual(CardsRelayAmount(text: "-" + thirty).decimal, Decimal(string: "-" + thirty))
        for text in [thirty + "1", "-" + thirty + "1", String(repeating: "9", count: 31),
                     "1." + String(repeating: "0", count: 60) + "1"] {
            XCTAssertNil(CardsRelayAmount(text: text).decimal, text)
        }
    }

    // MARK: - Order request

    func testOrderRequestConstruction() {
        let fixed = CardsRelayOrderRequest(merchantId: "demo-product-fixed",
                                           amount: .denomination(CardsRelayAmount(text: "25")),
                                           refundAddress: "XdemoRefundAddress",
                                           attemptKey: "attempt-1", paymentNetwork: .core)
        XCTAssertEqual(fixed.merchantId, "demo-product-fixed")
        XCTAssertEqual(fixed.amount, .denomination(CardsRelayAmount(text: "25")))
        XCTAssertEqual(fixed.refundAddress, "XdemoRefundAddress")
        XCTAssertEqual(fixed.attemptKey, "attempt-1")

        let range = CardsRelayOrderRequest(merchantId: "demo-product-range",
                                           amount: .range(CardsRelayAmount(text: "12.34")),
                                           refundAddress: "XdemoRefundAddress",
                                           attemptKey: "attempt-2", paymentNetwork: .core)
        XCTAssertEqual(range.amount, .range(CardsRelayAmount(text: "12.34")))
        XCTAssertNotEqual(range.amount, .denomination(CardsRelayAmount(text: "12.34")))
        XCTAssertNotEqual(fixed, range)
    }
}
