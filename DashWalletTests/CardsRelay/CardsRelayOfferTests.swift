//
//  CardsRelayOfferTests.swift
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

/// AC-02, AC-02b, AC-05, AC-06, AC-10 (outcome) and AC-15 (summary counts): `CardsRelayOffer` is the one pure value
/// every CardsRelay amount question is answered from.
final class CardsRelayOfferTests: XCTestCase {
    // MARK: - Builders

    private func amount(_ text: String) -> CardsRelayAmount { CardsRelayAmount(text: text) }

    private func fixed(_ text: String, stock: Int?, bps: Int? = nil) -> CardsRelayFixedDenomination {
        CardsRelayFixedDenomination(amount: amount(text), stock: stock, savingsBasisPoints: bps)
    }

    private func band(_ min: String, _ max: String, _ bps: Int) -> CardsRelaySavingsBand {
        CardsRelaySavingsBand(min: amount(min), max: amount(max), basisPoints: bps)
    }

    private func fixedMerchant(_ denominations: [CardsRelayFixedDenomination], lowest: Int = 350,
                               enabled: Bool = true) -> CardsRelayMerchant {
        CardsRelayMerchant(id: "demo-fixed", isEnabled: enabled, redeemType: .pin,
                           lowestSavingsBasisPoints: lowest, denominations: .fixed(denominations))
    }

    private func rangeMerchant(min: String, max: String, bands: [CardsRelaySavingsBand],
                               lowest: Int = 200) -> CardsRelayMerchant {
        CardsRelayMerchant(id: "demo-range", isEnabled: true, redeemType: .url, lowestSavingsBasisPoints: lowest,
                           denominations: .range(min: amount(min), max: amount(max), bands: bands))
    }

    private func decode(_ json: String) throws -> CardsRelayMerchant {
        try JSONDecoder().decode(CardsRelayMerchant.self, from: Data(json.utf8))
    }

    private func states(_ offer: CardsRelayOffer) -> [CardsRelayOffer.DenominationState] {
        offer.denominations.map(\.state)
    }

    private func label(of outcome: CardsRelayOffer.Outcome) -> String {
        switch outcome {
        case .orderableFixed: return "orderableFixed"
        case .orderableRange: return "orderableRange"
        case .unavailable: return "unavailable"
        case .soldOut: return "soldOut"
        case .unsupported(.unknownCardType): return "unsupported.unknownCardType"
        case .unsupported(.invalidRange): return "unsupported.invalidRange"
        case .unsupported(.invalidSavings): return "unsupported.invalidSavings"
        }
    }

    private func dec(_ text: String) -> Decimal { Decimal(string: text, locale: Locale(identifier: "en_US_POSIX"))! }

    // MARK: - Outcome

    func testFixedCardWithStockIsOrderableFixed() {
        let offer = CardsRelayOffer(merchant: fixedMerchant([fixed("10", stock: 4), fixed("25", stock: 12)]))
        XCTAssertEqual(label(of: offer.outcome), "orderableFixed")
        XCTAssertEqual(states(offer), [.choosable, .choosable])
    }

    func testRangeCardWithValidLimitsIsOrderableRange() {
        let offer = CardsRelayOffer(merchant: rangeMerchant(min: "5", max: "500.50", bands: []))
        XCTAssertEqual(label(of: offer.outcome), "orderableRange")
        XCTAssertTrue(offer.denominations.isEmpty)
    }

    func testDisabledCardIsUnavailableWithNothingChoosable() {
        let offer = CardsRelayOffer(merchant: fixedMerchant([fixed("10", stock: 4), fixed("25", stock: 12)],
                                                            enabled: false))
        XCTAssertEqual(label(of: offer.outcome), "unavailable")
        XCTAssertFalse(states(offer).contains(.choosable))
    }

    func testDisabledGuideMerchantIsUnavailable() throws {
        let offer = CardsRelayOffer(merchant: try decode(CardsRelayGuideFixtures.nullRedeemTypeMerchant))
        XCTAssertEqual(label(of: offer.outcome), "unavailable")
    }

    func testUnknownCardTypeIsReportedAsThatWhateverItsSavings() {
        let merchant = CardsRelayMerchant(id: "demo-unknown", isEnabled: true, redeemType: .pin,
                                          lowestSavingsBasisPoints: 9000, denominations: .unrecognised("bundle"))
        XCTAssertEqual(label(of: CardsRelayOffer(merchant: merchant).outcome), "unsupported.unknownCardType")
    }

    func testUnknownCardTypeIsUnsupported() throws {
        let offer = CardsRelayOffer(merchant: try decode(CardsRelayGuideFixtures.unknownDenominationsTypeMerchant))
        XCTAssertEqual(label(of: offer.outcome), "unsupported.unknownCardType")
        XCTAssertNil(offer.rangeMinimum)
        XCTAssertNil(offer.rangeMaximum)
    }

    func testNoCardIdIsUnavailableWithItsReasonAndNothingToChoose() {
        let offer = CardsRelayOffer.noCardId
        XCTAssertEqual(label(of: offer.outcome), "unavailable")
        XCTAssertEqual(offer.unavailableReason, .noCardId)
        XCTAssertTrue(offer.denominations.isEmpty)
    }

    func testDisabledCardReasonIsNotNoCardId() {
        let offer = CardsRelayOffer(merchant: fixedMerchant([fixed("10", stock: 4)], enabled: false))
        XCTAssertEqual(offer.unavailableReason, .disabled)
        XCTAssertNil(CardsRelayOffer(merchant: fixedMerchant([fixed("10", stock: 4)])).unavailableReason)
    }

    // MARK: - Denomination states (AC-02, AC-02b)

    func testStockZeroAndNoStockAreListedButNotChoosable() {
        // Mock Number's $50: listed with stock 0 or no stock figure at all.
        let offer = CardsRelayOffer(merchant: fixedMerchant([fixed("25", stock: 3), fixed("50", stock: 0),
                                                             fixed("100", stock: nil)]))
        XCTAssertEqual(states(offer), [.choosable, .soldOut, .soldOut])
        XCTAssertEqual(label(of: offer.outcome), "orderableFixed")
    }

    func testDenominationsKeepCardsRelaysOrder() {
        let offer = CardsRelayOffer(merchant: fixedMerchant([fixed("50", stock: 1), fixed("10", stock: 1),
                                                             fixed("25", stock: 1)]))
        XCTAssertEqual(offer.denominations.map(\.amount.text), ["50", "10", "25"])
    }

    func testFractionalDenominationIsLeftOutAndTheRestStillChoosable() {
        let offer = CardsRelayOffer(merchant: fixedMerchant([fixed("12.50", stock: 3), fixed("25", stock: 5)]))
        XCTAssertEqual(states(offer), [.leftOut, .choosable])
        XCTAssertEqual(label(of: offer.outcome), "orderableFixed")
        XCTAssertEqual(offer.logSummary.leftOutCount, 1)
    }

    func testOnlySoldOutAfterLeftOutIsSoldOutWithSummaryCounts() {
        // $12.50 (stock 3) is left out, $25 (stock 0) is sold out: nothing to choose.
        let offer = CardsRelayOffer(merchant: fixedMerchant([fixed("12.50", stock: 3), fixed("25", stock: 0)]))
        XCTAssertEqual(states(offer), [.leftOut, .soldOut])
        XCTAssertEqual(label(of: offer.outcome), "soldOut")
        let summary = offer.logSummary
        XCTAssertEqual(summary.listedCount, 2)
        XCTAssertEqual(summary.choosableCount, 0)
        XCTAssertEqual(summary.soldOutCount, 1)
        XCTAssertEqual(summary.leftOutCount, 1)
    }

    func testAllDenominationsSoldOutIsSoldOut() {
        let offer = CardsRelayOffer(merchant: fixedMerchant([fixed("25", stock: 0), fixed("50", stock: nil)]))
        XCTAssertEqual(label(of: offer.outcome), "soldOut")
    }

    func testGuideNumberMerchantKeepsSoldOutFiftyListed() throws {
        let offer = CardsRelayOffer(merchant: try decode(CardsRelayGuideFixtures.soldOutDenominationMerchant))
        XCTAssertEqual(offer.denominations.map(\.amount.text), ["25", "50"])
        XCTAssertEqual(states(offer), [.choosable, .soldOut])
        XCTAssertEqual(label(of: offer.outcome), "orderableFixed")
    }

    // MARK: - Range limits (AC-10)

    func testRangeLimitsAreExposedAsDecimals() {
        let offer = CardsRelayOffer(merchant: rangeMerchant(min: "5", max: "500.50", bands: []))
        XCTAssertEqual(offer.rangeMinimum, dec("5"))
        XCTAssertEqual(offer.rangeMaximum, dec("500.50"))
    }

    func testFixedCardHasNoRangeLimits() {
        let offer = CardsRelayOffer(merchant: fixedMerchant([fixed("10", stock: 1)]))
        XCTAssertNil(offer.rangeMinimum)
        XCTAssertNil(offer.rangeMaximum)
    }

    func testRangeLimitsWithMoreThanTwoDecimalsAreUnsupported() {
        for (min, max) in [("5.001", "100"), ("5", "100.005"), ("5.1234", "100.999")] {
            let offer = CardsRelayOffer(merchant: rangeMerchant(min: min, max: max, bands: []))
            XCTAssertEqual(label(of: offer.outcome), "unsupported.invalidRange", "\(min)–\(max)")
        }
    }

    func testRangeLimitsCountDecimalsByValueNotBySpelling() {
        let offer = CardsRelayOffer(merchant: rangeMerchant(min: "5.000", max: "500.500", bands: []))
        XCTAssertEqual(label(of: offer.outcome), "orderableRange")
        XCTAssertEqual(offer.rangeMinimum, 5)
        XCTAssertEqual(offer.rangeMaximum, dec("500.50"))
    }

    func testRangeAmountWithMoreThanTwoDecimalsHasNoPrice() {
        let offer = CardsRelayOffer(merchant: rangeMerchant(min: "5", max: "200", bands: []))
        XCTAssertNil(offer.price(for: dec("10.001")))
        XCTAssertNotNil(offer.price(for: dec("10.01")))
        XCTAssertNotNil(offer.price(for: dec("10.010")))
    }

    func testRangeWithMinimumAboveMaximumIsUnsupported() {
        let offer = CardsRelayOffer(merchant: rangeMerchant(min: "200", max: "5", bands: []))
        XCTAssertEqual(label(of: offer.outcome), "unsupported.invalidRange")
    }

    func testRangeWithUnreadableLimitIsUnsupported() throws {
        let offer = CardsRelayOffer(merchant: try decode(CardsRelayGuideFixtures.fractionalAmountMerchant))
        XCTAssertEqual(label(of: offer.outcome), "unsupported.invalidRange")
    }

    func testInvalidRangeExposesNoLimits() {
        let offer = CardsRelayOffer(merchant: rangeMerchant(min: "5.001", max: "100", bands: []))
        XCTAssertNil(offer.rangeMinimum)
        XCTAssertNil(offer.rangeMaximum)
    }

    // MARK: - Savings, fixed card (AC-05)

    func testFixedSavingsFollowTheDenominationsOwnFigure() {
        // The guide's example: $10 and $25 save 5.00%, $100 saves 4.50%.
        let offer = CardsRelayOffer(merchant: fixedMerchant([fixed("10", stock: 5, bps: 500),
                                                             fixed("25", stock: 5, bps: 500),
                                                             fixed("100", stock: 5, bps: 450)], lowest: 450))
        XCTAssertEqual(offer.savingsBasisPoints(for: 10), 500)
        XCTAssertEqual(offer.savingsBasisPoints(for: 25), 500)
        XCTAssertEqual(offer.savingsBasisPoints(for: 100), 450)
    }

    func testDenominationWithoutOwnFigureUsesTheCardsLowestSavings() {
        let offer = CardsRelayOffer(merchant: fixedMerchant([fixed("10", stock: 5, bps: 500),
                                                             fixed("100", stock: 5, bps: nil)], lowest: 320))
        XCTAssertEqual(offer.savingsBasisPoints(for: 100), 320)
    }

    func testFixedAmountNotListedUsesTheCardsLowestSavings() {
        let offer = CardsRelayOffer(merchant: fixedMerchant([fixed("10", stock: 5, bps: 500)], lowest: 320))
        XCTAssertEqual(offer.savingsBasisPoints(for: 77), 320)
    }

    func testGuideFixedMerchantSavings() throws {
        let offer = CardsRelayOffer(merchant: try decode(CardsRelayGuideFixtures.fixedMerchant))
        XCTAssertEqual(offer.savingsBasisPoints(for: 10), 300)
        XCTAssertEqual(offer.savingsBasisPoints(for: 25), 350)
        // $50 has no figure of its own: the card's lowest savings.
        XCTAssertEqual(offer.savingsBasisPoints(for: 50), 350)
    }

    func testPremiumFixedSavingsAreReturnedNegativeAndNeverClamped() throws {
        let offer = CardsRelayOffer(merchant: try decode(CardsRelayGuideFixtures.premiumFixedMerchant))
        XCTAssertEqual(offer.savingsBasisPoints(for: 20), -150)
        XCTAssertEqual(offer.savingsBasisPoints(for: 40), -100)
    }

    func testZeroSavingsOfADenominationIsAFigureNotUnknown() {
        let offer = CardsRelayOffer(merchant: fixedMerchant([fixed("10", stock: 5, bps: 0)], lowest: 300))
        XCTAssertEqual(offer.savingsBasisPoints(for: 10), 0)
    }

    func testSoldOutDenominationStillAnswersItsSavings() {
        let offer = CardsRelayOffer(merchant: fixedMerchant([fixed("10", stock: 0, bps: 500)], lowest: 300))
        XCTAssertEqual(offer.savingsBasisPoints(for: 10), 500)
    }

    // MARK: - Savings, range card (AC-06)

    private var twoBands: CardsRelayMerchant {
        rangeMerchant(min: "5", max: "200", bands: [band("5", "52.50", 500), band("52.50", "200", 400)], lowest: 400)
    }

    func testRangeSavingsInsideABandUseThatBand() {
        let offer = CardsRelayOffer(merchant: twoBands)
        XCTAssertEqual(offer.savingsBasisPoints(for: 30), 500)
        XCTAssertEqual(offer.savingsBasisPoints(for: 100), 400)
    }

    func testRangeSavingsAtSharedEdgeUseTheLowerFigure() {
        let offer = CardsRelayOffer(merchant: twoBands)
        XCTAssertEqual(offer.savingsBasisPoints(for: dec("52.50")), 400)
    }

    func testSharedEdgeUsesTheLowerFigureWhateverTheBandOrder() {
        let reversed = rangeMerchant(min: "5", max: "200",
                                     bands: [band("52.50", "200", 400), band("5", "52.50", 500)], lowest: 400)
        XCTAssertEqual(CardsRelayOffer(merchant: reversed).savingsBasisPoints(for: dec("52.50")), 400)
        // The lower figure is the lower number, also when the premium is the lower one.
        let premium = rangeMerchant(min: "5", max: "200",
                                    bands: [band("5", "50", 100), band("50", "200", -100)], lowest: -100)
        XCTAssertEqual(CardsRelayOffer(merchant: premium).savingsBasisPoints(for: 50), -100)
    }

    func testRangeBandEdgesAreInclusive() {
        let offer = CardsRelayOffer(merchant: twoBands)
        XCTAssertEqual(offer.savingsBasisPoints(for: 5), 500)
        XCTAssertEqual(offer.savingsBasisPoints(for: 200), 400)
    }

    func testRangeAmountInAGapBetweenBandsUsesTheCardsLowestSavings() {
        let gap = rangeMerchant(min: "5", max: "500.50",
                                bands: [band("5", "99.99", 200), band("100", "500.50", 450)], lowest: 150)
        let offer = CardsRelayOffer(merchant: gap)
        XCTAssertEqual(offer.savingsBasisPoints(for: dec("99.995")), 150)
        XCTAssertEqual(offer.savingsBasisPoints(for: 50), 200)
        XCTAssertEqual(offer.savingsBasisPoints(for: 100), 450)
    }

    func testRangeAmountOutsideEveryBandUsesTheCardsLowestSavings() {
        let offer = CardsRelayOffer(merchant: rangeMerchant(min: "5", max: "200",
                                                            bands: [band("10", "50", 500)], lowest: 120))
        XCTAssertEqual(offer.savingsBasisPoints(for: 7), 120)
    }

    func testRangeWithoutBandsUsesTheCardsLowestSavings() {
        let offer = CardsRelayOffer(merchant: rangeMerchant(min: "5", max: "200", bands: [], lowest: 275))
        XCTAssertEqual(offer.savingsBasisPoints(for: 30), 275)
    }

    func testPremiumRangeSavingsAreNegativeAndNeverClamped() throws {
        let offer = CardsRelayOffer(merchant: try decode(CardsRelayGuideFixtures.premiumRangeMerchant))
        XCTAssertEqual(offer.savingsBasisPoints(for: 50), -150)
    }

    func testZeroSavingsBandIsAFigureNotUnknown() {
        let offer = CardsRelayOffer(merchant: rangeMerchant(min: "5", max: "200",
                                                            bands: [band("5", "200", 0)], lowest: 300))
        XCTAssertEqual(offer.savingsBasisPoints(for: 30), 0)
    }

    func testGuideRangeMerchantSavings() throws {
        let offer = CardsRelayOffer(merchant: try decode(CardsRelayGuideFixtures.rangeMerchant))
        XCTAssertEqual(label(of: offer.outcome), "orderableRange")
        XCTAssertEqual(offer.rangeMinimum, dec("5"))
        XCTAssertEqual(offer.rangeMaximum, dec("500.50"))
        XCTAssertEqual(offer.savingsBasisPoints(for: 50), 200)
        XCTAssertEqual(offer.savingsBasisPoints(for: 250), 450)
    }

    // MARK: - Never above CardsRelay's figure (spec section 6)

    func testSavingsAreNeverAboveAnyFigureCardsRelayGivesForTheAmount() {
        let bands = [band("5", "52.50", 500), band("52.50", "100", 400), band("100", "100", 300),
                     band("100", "200", 450)]
        let offer = CardsRelayOffer(merchant: rangeMerchant(min: "5", max: "200", bands: bands, lowest: 250))
        for cents in stride(from: 500, through: 20_000, by: 25) {
            let value = Decimal(cents) / 100
            let covering = bands.filter { dec($0.min.text) <= value && value <= dec($0.max.text) }.map(\.basisPoints)
            let shown = offer.savingsBasisPoints(for: value)
            if covering.isEmpty {
                XCTAssertEqual(shown, 250, "amount \(value)")
            } else {
                for figure in covering {
                    XCTAssertLessThanOrEqual(shown, figure, "amount \(value)")
                }
            }
        }
    }

    // MARK: - Log summary (AC-15)

    func testFixedSummaryCountsAndOutcome() {
        let offer = CardsRelayOffer(merchant: fixedMerchant([fixed("10", stock: 4), fixed("12.50", stock: 1),
                                                             fixed("25", stock: 0), fixed("50", stock: 2)]))
        let summary = offer.logSummary
        XCTAssertEqual(summary.cardType, .fixed)
        XCTAssertEqual(summary.listedCount, 4)
        XCTAssertEqual(summary.choosableCount, 2)
        XCTAssertEqual(summary.soldOutCount, 1)
        XCTAssertEqual(summary.leftOutCount, 1)
        XCTAssertEqual(summary.bandCount, 0)
        XCTAssertEqual(label(of: summary.outcome), "orderableFixed")
    }

    func testRangeSummaryCountsBandsAndListsNoDenominations() {
        let summary = CardsRelayOffer(merchant: twoBands).logSummary
        XCTAssertEqual(summary.cardType, .range)
        XCTAssertEqual(summary.listedCount, 0)
        XCTAssertEqual(summary.choosableCount, 0)
        XCTAssertEqual(summary.soldOutCount, 0)
        XCTAssertEqual(summary.leftOutCount, 0)
        XCTAssertEqual(summary.bandCount, 2)
        XCTAssertEqual(label(of: summary.outcome), "orderableRange")
    }

    func testSummaryOfUnknownCardTypeHasNoCardTypeAndTheUnsupportedOutcome() throws {
        let summary = CardsRelayOffer(merchant: try decode(CardsRelayGuideFixtures.unknownDenominationsTypeMerchant))
            .logSummary
        XCTAssertNil(summary.cardType)
        XCTAssertEqual(label(of: summary.outcome), "unsupported.unknownCardType")
    }

    func testSummaryOfInvalidRangeNamesTheRangeAndTheReason() {
        let summary = CardsRelayOffer(merchant: rangeMerchant(min: "200", max: "5", bands: [band("5", "50", 100)]))
            .logSummary
        XCTAssertEqual(summary.cardType, .range)
        XCTAssertEqual(label(of: summary.outcome), "unsupported.invalidRange")
    }

    func testSummaryOfSoldOutCard() {
        let summary = CardsRelayOffer(merchant: fixedMerchant([fixed("25", stock: 0)])).logSummary
        XCTAssertEqual(summary.cardType, .fixed)
        XCTAssertEqual(summary.soldOutCount, 1)
        XCTAssertEqual(label(of: summary.outcome), "soldOut")
    }

    /// AC-15: the counts describe CardsRelay's listing whatever the outcome; the outcome says the card cannot be
    /// ordered. A refused fixed card (disabled, invalid savings) logs its rows, not zeros.
    func testSummaryOfRefusedFixedCardsCountsTheListing() {
        let listing = [fixed("10", stock: 4), fixed("12.50", stock: 1), fixed("25", stock: 0), fixed("50", stock: 2)]
        let disabled = CardsRelayOffer(merchant: fixedMerchant(listing, enabled: false)).logSummary
        let invalid = CardsRelayOffer(merchant: fixedMerchant(listing + [fixed("100", stock: 3, bps: 9000)]))
            .logSummary
        XCTAssertEqual(label(of: disabled.outcome), "unavailable")
        XCTAssertEqual(label(of: invalid.outcome), "unsupported.invalidSavings")
        for (summary, name, choosable) in [(disabled, "disabled", 2), (invalid, "invalidSavings", 3)] {
            XCTAssertEqual(summary.cardType, .fixed, name)
            XCTAssertEqual(summary.listedCount, choosable + 2, name)
            XCTAssertEqual(summary.choosableCount, choosable, name)
            XCTAssertEqual(summary.soldOutCount, 1, name)
            XCTAssertEqual(summary.leftOutCount, 1, name)
        }
    }

    func testSummaryOfNoCardIdIsUnavailable() {
        XCTAssertEqual(label(of: CardsRelayOffer.noCardId.logSummary.outcome), "unavailable")
    }

    // MARK: - Price (AC-08)

    private var priceRange: CardsRelayOffer {
        CardsRelayOffer(merchant: rangeMerchant(min: "5", max: "200",
                                                bands: [band("5", "52.50", 500), band("52.50", "200", 400)],
                                                lowest: 400))
    }

    func testExactHalfCentRoundsUp() {
        // 10.30 at 5.00% is 9.785 exactly.
        XCTAssertEqual(priceRange.price(for: dec("10.30")), dec("9.79"))
        // 10.50 at 5.00% is 9.975 exactly.
        XCTAssertEqual(priceRange.price(for: dec("10.50")), dec("9.98"))
    }

    func testFixedHalfCentRoundsUpNotToEven() {
        // $25 at 3.50% is 24.125: half up gives 24.13, half to even would give 24.12.
        let offer = CardsRelayOffer(merchant: fixedMerchant([fixed("25", stock: 3, bps: 350)]))
        XCTAssertEqual(offer.price(for: 25), dec("24.13"))
    }

    func testPremiumPriceIsAboveTheFaceValue() throws {
        let offer = CardsRelayOffer(merchant: try decode(CardsRelayGuideFixtures.premiumFixedMerchant))
        XCTAssertEqual(offer.price(for: 20), dec("20.30"))
        let ten = CardsRelayOffer(merchant: fixedMerchant([fixed("10", stock: 2, bps: -150)]))
        XCTAssertEqual(ten.price(for: 10), dec("10.15"))
    }

    func testZeroBasisPointsPriceIsTheFaceValue() {
        let offer = CardsRelayOffer(merchant: fixedMerchant([fixed("10", stock: 5, bps: 0)], lowest: 300))
        XCTAssertEqual(offer.price(for: 10), dec("10"))
    }

    func testFixedPriceUsesTheDenominationsOwnFigure() {
        let offer = CardsRelayOffer(merchant: fixedMerchant([fixed("10", stock: 5, bps: 500),
                                                             fixed("100", stock: 5, bps: 450),
                                                             fixed("50", stock: 5, bps: nil)], lowest: 320))
        XCTAssertEqual(offer.price(for: 10), dec("9.50"))
        XCTAssertEqual(offer.price(for: 100), dec("95.50"))
        // No figure of its own: the card's lowest savings.
        XCTAssertEqual(offer.price(for: 50), dec("48.40"))
    }

    func testRangePriceUsesTheBandFigure() {
        XCTAssertEqual(priceRange.price(for: 30), dec("28.50"))
        XCTAssertEqual(priceRange.price(for: 100), dec("96"))
    }

    func testRangePriceAtTheSharedEdgeUsesTheLowerFigure() {
        // 52.50 at 4.00% (the lower of 5.00% and 4.00%) is 50.40.
        XCTAssertEqual(priceRange.price(for: dec("52.50")), dec("50.40"))
    }

    func testRangePriceAtTheInclusiveLimits() {
        XCTAssertEqual(priceRange.price(for: 5), dec("4.75"))
        XCTAssertEqual(priceRange.price(for: 200), dec("192"))
    }

    func testRangePriceInAGapUsesTheCardsLowestSavings() {
        let gap = rangeMerchant(min: "5", max: "500.50",
                                bands: [band("5", "99", 200), band("100", "500.50", 450)], lowest: 150)
        // 99.50 at 1.50% is 98.0075.
        XCTAssertEqual(CardsRelayOffer(merchant: gap).price(for: dec("99.50")), dec("98.01"))
    }

    func testPriceIsNilForSoldOutLeftOutAndUnlistedDenominations() {
        let offer = CardsRelayOffer(merchant: fixedMerchant([fixed("10", stock: 4, bps: 500),
                                                             fixed("25", stock: 0, bps: 500),
                                                             fixed("50", stock: nil, bps: 500),
                                                             fixed("12.50", stock: 3, bps: 500)]))
        XCTAssertNotNil(offer.price(for: 10))
        XCTAssertNil(offer.price(for: 25))
        XCTAssertNil(offer.price(for: 50))
        XCTAssertNil(offer.price(for: dec("12.50")))
        XCTAssertNil(offer.price(for: 77))
    }

    func testPriceIsNilOutsideTheRange() {
        XCTAssertNil(priceRange.price(for: dec("4.99")))
        XCTAssertNil(priceRange.price(for: dec("200.01")))
        XCTAssertNil(priceRange.price(for: 0))
    }

    func testPriceIsNilWhenTheOfferIsNotOrderable() throws {
        let disabled = CardsRelayOffer(merchant: fixedMerchant([fixed("10", stock: 4, bps: 500)], enabled: false))
        let soldOut = CardsRelayOffer(merchant: fixedMerchant([fixed("10", stock: 0, bps: 500)]))
        let invalidRange = CardsRelayOffer(merchant: rangeMerchant(min: "200", max: "5", bands: []))
        let unknownType = CardsRelayOffer(
            merchant: try decode(CardsRelayGuideFixtures.unknownDenominationsTypeMerchant))
        let invalidSavingsFixed = CardsRelayOffer(merchant: fixedMerchant([fixed("10", stock: 4, bps: 9000)]))
        let invalidSavingsRange = CardsRelayOffer(
            merchant: rangeMerchant(min: "5", max: "200", bands: [band("5", "200", 9000)]))
        for offer in [disabled, soldOut, invalidRange, unknownType, invalidSavingsFixed, invalidSavingsRange,
                      CardsRelayOffer.noCardId] {
            XCTAssertNil(offer.price(for: 10), label(of: offer.outcome))
        }
    }

    // MARK: - Amount and price above zero (AC-04, AC-10)

    func testRangeWithAMinimumOfZeroOrBelowIsUnsupported() {
        for min in ["0", "0.00", "-5"] {
            let offer = CardsRelayOffer(merchant: rangeMerchant(min: min, max: "200", bands: []))
            XCTAssertEqual(label(of: offer.outcome), "unsupported.invalidRange", "min \(min)")
            XCTAssertNil(offer.rangeMinimum, "min \(min)")
            XCTAssertNil(offer.price(for: 10), "min \(min)")
        }
    }

    func testRangeWithAMaximumOfZeroOrBelowIsUnsupported() {
        for max in ["0", "-1"] {
            let offer = CardsRelayOffer(merchant: rangeMerchant(min: "-5", max: max, bands: []))
            XCTAssertEqual(label(of: offer.outcome), "unsupported.invalidRange", "max \(max)")
        }
    }

    func testDenominationOfZeroWithStockIsLeftOut() {
        let offer = CardsRelayOffer(merchant: fixedMerchant([fixed("0", stock: 5), fixed("25", stock: 5)]))
        XCTAssertEqual(states(offer), [.leftOut, .choosable])
        XCTAssertNil(offer.price(for: 0))
    }

    func testNegativeDenominationWithStockIsLeftOut() {
        let offer = CardsRelayOffer(merchant: fixedMerchant([fixed("-10", stock: 5, bps: 500)]))
        XCTAssertEqual(states(offer), [.leftOut])
        XCTAssertNil(offer.price(for: -10), "a negative face value never gets a positive price")
    }

    func testOfferOfOnlyAZeroDenominationIsNotOrderable() {
        let offer = CardsRelayOffer(merchant: fixedMerchant([fixed("0", stock: 5)]))
        XCTAssertEqual(states(offer), [.leftOut])
        XCTAssertEqual(label(of: offer.outcome), "soldOut")
        XCTAssertNil(offer.price(for: 0))
    }

    func testBandAtOrAboveNinetyPercentSavingsMakesTheCardUnsupported() {
        for bps in [9000, 10000, 12000] {
            let offer = CardsRelayOffer(merchant: rangeMerchant(min: "5", max: "200",
                                                                bands: [band("5", "200", bps)], lowest: 200))
            XCTAssertEqual(label(of: offer.outcome), "unsupported.invalidSavings", "band \(bps) bps")
            XCTAssertNil(offer.rangeMinimum, "band \(bps) bps")
            XCTAssertNil(offer.price(for: 10), "band \(bps) bps")
            XCTAssertNil(offer.price(for: 100), "band \(bps) bps")
            XCTAssertEqual(label(of: offer.logSummary.outcome), "unsupported.invalidSavings", "band \(bps) bps")
        }
    }

    func testOneBandAtNinetyPercentAmongSaneBandsMakesTheWholeRangeUnsupported() {
        let offer = CardsRelayOffer(merchant: rangeMerchant(min: "5", max: "200",
                                                            bands: [band("5", "50", 500), band("50", "200", 9000)],
                                                            lowest: 200))
        XCTAssertEqual(label(of: offer.outcome), "unsupported.invalidSavings")
        XCTAssertNil(offer.price(for: 10))
    }

    func testDenominationAtOrAboveNinetyPercentSavingsMakesTheWholeCardUnsupported() {
        for bps in [9000, 10000, 12000] {
            let offer = CardsRelayOffer(merchant: fixedMerchant([fixed("10", stock: 4, bps: bps),
                                                                 fixed("25", stock: 4, bps: 500)]))
            XCTAssertEqual(label(of: offer.outcome), "unsupported.invalidSavings", "denomination \(bps) bps")
            XCTAssertNil(offer.price(for: 10), "denomination \(bps) bps")
            XCTAssertNil(offer.price(for: 25), "an unsupported card prices nothing, denomination \(bps) bps")
            XCTAssertEqual(label(of: offer.logSummary.outcome), "unsupported.invalidSavings", "denomination \(bps) bps")
        }
    }

    func testCardLevelLowestSavingsAtOrAboveNinetyPercentMakesTheCardUnsupported() {
        for bps in [9000, 10000, 12000] {
            let range = CardsRelayOffer(merchant: rangeMerchant(min: "5", max: "200", bands: [], lowest: bps))
            XCTAssertEqual(label(of: range.outcome), "unsupported.invalidSavings", "range, lowest \(bps) bps")
            XCTAssertNil(range.price(for: 10), "range, lowest \(bps) bps")
            let fixedOffer = CardsRelayOffer(merchant: fixedMerchant([fixed("10", stock: 4)], lowest: bps))
            XCTAssertEqual(label(of: fixedOffer.outcome), "unsupported.invalidSavings", "fixed, lowest \(bps) bps")
            XCTAssertNil(fixedOffer.price(for: 10), "fixed, lowest \(bps) bps")
        }
    }

    func testDisabledCardWithFullSavingsStaysUnavailable() {
        let offer = CardsRelayOffer(merchant: fixedMerchant([fixed("10", stock: 4, bps: 10000)], enabled: false))
        XCTAssertEqual(label(of: offer.outcome), "unavailable")
        XCTAssertEqual(offer.unavailableReason, .disabled)
    }

    /// AC-10, T22: 9000 bps (90%) is refused, 8999 is the highest figure still orderable.
    func testSavingsJustBelowNinetyPercentStaysOrderableOnEveryShape() {
        let fixedOffer = CardsRelayOffer(merchant: fixedMerchant([fixed("100", stock: 4, bps: 8999)]))
        XCTAssertEqual(label(of: fixedOffer.outcome), "orderableFixed", "denomination 8999")
        XCTAssertEqual(fixedOffer.price(for: 100), dec("10.01"))
        let lowestOffer = CardsRelayOffer(merchant: fixedMerchant([fixed("100", stock: 4)], lowest: 8999))
        XCTAssertEqual(label(of: lowestOffer.outcome), "orderableFixed", "card lowest 8999")
        XCTAssertEqual(lowestOffer.price(for: 100), dec("10.01"))
        let bandOffer = CardsRelayOffer(merchant: rangeMerchant(min: "5", max: "200",
                                                                bands: [band("5", "200", 8999)], lowest: 200))
        XCTAssertEqual(label(of: bandOffer.outcome), "orderableRange", "band 8999")
        XCTAssertEqual(bandOffer.price(for: 100), dec("10.01"))
        let rangeLowest = CardsRelayOffer(merchant: rangeMerchant(min: "5", max: "200", bands: [], lowest: 8999))
        XCTAssertEqual(label(of: rangeLowest.outcome), "orderableRange", "range lowest 8999")
    }

    /// T22: a row CardsRelay lists but the app never offers (not a whole dollar) still counts: 90% anywhere in the
    /// answer makes the card unsupported.
    func testALeftOutRowAtNinetyPercentMakesTheWholeCardUnsupported() {
        let offer = CardsRelayOffer(merchant: fixedMerchant([fixed("10", stock: 4, bps: 500),
                                                             fixed("12.50", stock: 3, bps: 9000)]))
        XCTAssertEqual(label(of: offer.outcome), "unsupported.invalidSavings")
        XCTAssertNil(offer.price(for: 10), "an unsupported card prices nothing")
        XCTAssertEqual(label(of: offer.logSummary.outcome), "unsupported.invalidSavings")
    }

    func testALeftOutRowBelowNinetyPercentStaysLeftOut() {
        let offer = CardsRelayOffer(merchant: fixedMerchant([fixed("10", stock: 4, bps: 500),
                                                             fixed("12.50", stock: 3, bps: 8999)]))
        XCTAssertEqual(label(of: offer.outcome), "orderableFixed")
        XCTAssertEqual(states(offer), [.choosable, .leftOut])
    }

    /// T22: under the 90% ceiling a whole-dollar denomination always prices at $0.10 or more, so the T19 cases
    /// "a denomination whose price rounds to $0.00 is left out" (9960 bps rows, and the card-lowest variant) can no
    /// longer be reached; those tests and the check in `state(of:)` were removed.
    func testTheCheapestWholeDollarDenominationStillHasAPriceUnderTheCeiling() {
        let offer = CardsRelayOffer(merchant: fixedMerchant([fixed("1", stock: 4, bps: 8999),
                                                             fixed("10", stock: 4, bps: 500)]))
        XCTAssertEqual(states(offer), [.choosable, .choosable])
        XCTAssertEqual(offer.price(for: 1), dec("0.10"))
        XCTAssertEqual(offer.price(for: 10), dec("9.50"))
    }

    func testRangeWhoseMinimumPriceRoundsToZeroIsUnsupportedAsInvalidRange() {
        // 0.01 at 60.00% is 0.004, which rounds to 0.00.
        let offer = CardsRelayOffer(merchant: rangeMerchant(min: "0.01", max: "100",
                                                            bands: [band("0.01", "100", 6000)], lowest: 6000))
        XCTAssertEqual(label(of: offer.outcome), "unsupported.invalidRange")
        XCTAssertNil(offer.rangeMinimum)
        XCTAssertNil(offer.price(for: dec("0.01")))
        XCTAssertNil(offer.price(for: 10), "an unsupported range prices nothing")
    }

    func testRangeWhoseMinimumPriceRoundsToZeroJustUnderTheCeilingIsInvalidRange() {
        // 0.04 at 89.99% is 0.004004, which rounds to 0.00.
        let offer = CardsRelayOffer(merchant: rangeMerchant(min: "0.04", max: "100",
                                                            bands: [band("0.04", "100", 8999)], lowest: 8999))
        XCTAssertEqual(label(of: offer.outcome), "unsupported.invalidRange")
        XCTAssertNil(offer.rangeMinimum)
        XCTAssertNil(offer.price(for: 10))
    }

    func testRangeWhoseMinimumStillHasAPriceKeepsItsPrices() {
        let offer = CardsRelayOffer(merchant: rangeMerchant(min: "0.10", max: "200",
                                                            bands: [band("0.10", "200", 6000)], lowest: 6000))
        XCTAssertEqual(label(of: offer.outcome), "orderableRange")
        XCTAssertEqual(offer.price(for: dec("0.10")), dec("0.04"))
        XCTAssertEqual(offer.price(for: 10), dec("4.00"), "a price above zero is still given")
    }

    func testPriceOfZeroIsNilOnARangeStartingAtOne() {
        let offer = CardsRelayOffer(merchant: rangeMerchant(min: "1", max: "200", bands: [], lowest: 0))
        XCTAssertNil(offer.price(for: 0))
        XCTAssertNotNil(offer.price(for: 1))
    }

    // MARK: - Cart pruning (AC-11)

    private var stockedFixed: CardsRelayOffer {
        CardsRelayOffer(merchant: fixedMerchant([fixed("10", stock: 4), fixed("25", stock: 0),
                                                 fixed("50", stock: 2), fixed("12.50", stock: 3)]))
    }

    func testPruningDropsADenominationNowSoldOut() {
        XCTAssertEqual(stockedFixed.keepingChoosable([25: 2, 10: 1]), [10: 1])
    }

    func testPruningDropsADenominationNoLongerListed() {
        XCTAssertEqual(stockedFixed.keepingChoosable([100: 1, 50: 3]), [50: 3])
    }

    func testPruningDropsALeftOutDenomination() {
        XCTAssertEqual(stockedFixed.keepingChoosable([dec("12.50"): 1]), [:])
    }

    func testPruningKeepsADenominationStillInStockWithItsCount() {
        XCTAssertEqual(stockedFixed.keepingChoosable([10: 3, 50: 1]), [10: 3, 50: 1])
    }

    func testPruningAnEmptyCartStaysEmpty() {
        XCTAssertEqual(stockedFixed.keepingChoosable([:]), [:])
    }

    func testPruningEmptiesTheCartWhenTheOfferIsNotOrderable() throws {
        let cart: [Decimal: Int] = [10: 2, 25: 1]
        let unavailable = CardsRelayOffer(merchant: fixedMerchant([fixed("10", stock: 4)], enabled: false))
        let soldOut = CardsRelayOffer(merchant: fixedMerchant([fixed("10", stock: 0)]))
        let unsupported = CardsRelayOffer(
            merchant: try decode(CardsRelayGuideFixtures.unknownDenominationsTypeMerchant))
        let invalidRange = CardsRelayOffer(merchant: rangeMerchant(min: "200", max: "5", bands: []))
        let invalidSavingsFixed = CardsRelayOffer(merchant: fixedMerchant([fixed("10", stock: 4, bps: 9000)]))
        let invalidSavingsRange = CardsRelayOffer(
            merchant: rangeMerchant(min: "5", max: "200", bands: [band("5", "200", 9000)]))
        for offer in [unavailable, soldOut, unsupported, invalidRange, invalidSavingsFixed, invalidSavingsRange,
                      CardsRelayOffer.noCardId] {
            XCTAssertEqual(offer.keepingChoosable(cart), [:], label(of: offer.outcome))
        }
    }

    func testPruningNeverChangesTheInputCart() {
        let cart: [Decimal: Int] = [10: 1, 25: 2]
        _ = stockedFixed.keepingChoosable(cart)
        XCTAssertEqual(cart, [10: 1, 25: 2])
    }

    // MARK: - One row per face value (review pass 6, finding 6)

    private func faceValues(_ offer: CardsRelayOffer) -> [Decimal] {
        offer.denominations.compactMap(\.amount.decimal)
    }

    func testSameFaceValueListedTwiceIsOneChoosableRowAtTheLowestFigure() {
        let offer = CardsRelayOffer(merchant: fixedMerchant([fixed("10", stock: 3, bps: 500),
                                                             fixed("25", stock: 3, bps: 500),
                                                             fixed("25.00", stock: 3, bps: 300)]))
        XCTAssertEqual(faceValues(offer), [10, 25])
        XCTAssertEqual(states(offer), [.choosable, .choosable])
        XCTAssertEqual(offer.savingsBasisPoints(for: 25), 300)
        XCTAssertEqual(offer.price(for: 25), dec("24.25"))
    }

    func testRepeatedFaceValueIsChoosableWhenAnyListingHasStock() {
        let offer = CardsRelayOffer(merchant: fixedMerchant([fixed("25", stock: 0), fixed("25", stock: 5)]))
        XCTAssertEqual(faceValues(offer), [25])
        XCTAssertEqual(states(offer), [.choosable])
        XCTAssertEqual(label(of: offer.outcome), "orderableFixed")
    }

    func testChoosableRowCarriesTheTextOfAListingInStock() {
        let laterInStock = CardsRelayOffer(merchant: fixedMerchant([fixed("25", stock: 0), fixed("50", stock: 1),
                                                                    fixed("25.00", stock: 5)]))
        XCTAssertEqual(laterInStock.denominations.map(\.amount.text), ["25.00", "50"])
        XCTAssertEqual(states(laterInStock), [.choosable, .choosable])
        let bothInStock = CardsRelayOffer(merchant: fixedMerchant([fixed("25", stock: 1), fixed("25.00", stock: 5)]))
        XCTAssertEqual(bothInStock.denominations.map(\.amount.text), ["25"])
    }

    func testRepeatedFaceValueIsSoldOutOnlyWhenEveryListingIsSoldOut() {
        let offer = CardsRelayOffer(merchant: fixedMerchant([fixed("25", stock: 0), fixed("25", stock: 0)]))
        XCTAssertEqual(faceValues(offer), [25])
        XCTAssertEqual(states(offer), [.soldOut])
        XCTAssertEqual(label(of: offer.outcome), "soldOut")
    }

    func testListingWithoutOwnFigureCountsAtTheCardsLowestWhenTakingTheMinimum() {
        let offer = CardsRelayOffer(merchant: fixedMerchant([fixed("25", stock: 2, bps: nil),
                                                             fixed("25.00", stock: 2, bps: 400)], lowest: 200))
        XCTAssertEqual(offer.savingsBasisPoints(for: 25), 200)
        let reversed = CardsRelayOffer(merchant: fixedMerchant([fixed("25", stock: 2, bps: 400),
                                                                fixed("25.00", stock: 2, bps: nil)], lowest: 200))
        XCTAssertEqual(reversed.savingsBasisPoints(for: 25), 200)
    }

    func testMergedRowKeepsTheFirstListingsPosition() {
        let offer = CardsRelayOffer(merchant: fixedMerchant([fixed("10", stock: 1), fixed("25", stock: 1),
                                                             fixed("25.00", stock: 1), fixed("50", stock: 1)]))
        XCTAssertEqual(faceValues(offer), [10, 25, 50])
    }

    func testSummaryListedCountIsTheNumberOfDistinctFaceValues() {
        let offer = CardsRelayOffer(merchant: fixedMerchant([fixed("10", stock: 1), fixed("25", stock: 0),
                                                             fixed("25.00", stock: 5), fixed("50", stock: 0),
                                                             fixed("50", stock: 0)]))
        let summary = offer.logSummary
        XCTAssertEqual(summary.listedCount, 3)
        XCTAssertEqual(summary.choosableCount, 2)
        XCTAssertEqual(summary.soldOutCount, 1)
        XCTAssertEqual(summary.leftOutCount, 0)
    }
}
