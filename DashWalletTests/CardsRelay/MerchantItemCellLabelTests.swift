//
//  MerchantItemCellLabelTests.swift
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

/// The list label rule (AC-01, AC-04, AC-11): the best positive savings among the enabled entries, in basis points.
final class MerchantItemCellLabelTests: XCTestCase {
    private typealias Info = ExplorePointOfUse.Merchant.GiftCardProviderInfo

    private func entry(_ id: String, _ basisPoints: Int, enabled: Bool?) -> Info {
        Info(providerId: id, savingsPercentage: basisPoints, denominationsType: "Fixed", sourceId: nil, isEnabled: enabled)
    }

    private func label(_ providers: [Info], merchantLevel: Int = 0) -> Int? {
        PointOfUseListViewModel.listSavingsBasisPoints(providers: providers, merchantLevelBasisPoints: merchantLevel)
    }

    func testPremiumOnlyShowsNoLabel() {
        XCTAssertNil(label([entry("CardsRelay", -920, enabled: true)]))
    }

    func testDisabledOnlyShowsNoLabel() {
        XCTAssertNil(label([entry("CardsRelay", 900, enabled: false)]))
    }

    func testUnreadableMarkGivesNoFigureForCardsRelay() {
        XCTAssertNil(label([entry("CardsRelay", 900, enabled: nil)]))
    }

    func testUnreadableMarkGivesNoFigureForCTX() {
        XCTAssertNil(label([entry("ctx", 900, enabled: nil)]))
    }

    func testZeroSavingsShowsNoLabel() {
        XCTAssertNil(label([entry("ctx", 0, enabled: true)]))
    }

    func testBestPositiveAmongEnabledEntriesIgnoresDisabled() {
        let providers = [entry("ctx", 300, enabled: true), entry("CardsRelay", 900, enabled: false), entry("PiggyCards", 500, enabled: true)]
        XCTAssertEqual(label(providers), 500)
    }

    func testEnabledAndDisabledGivesTheEnabledFigure() {
        XCTAssertEqual(label([entry("ctx", 300, enabled: true), entry("CardsRelay", 900, enabled: false)]), 300)
    }

    func testPremiumNextToSavingShowsTheSaving() {
        XCTAssertEqual(label([entry("CardsRelay", -920, enabled: true), entry("ctx", 400, enabled: true)]), 400)
    }

    func testCTXOnlyMerchantKeepsTodaysMaximum() {
        XCTAssertEqual(label([entry("ctx", 1000, enabled: true), entry("ctx", 500, enabled: true)]), 1000)
    }

    func testNoEntriesUsesMerchantLevelFallback() {
        XCTAssertEqual(label([], merchantLevel: 700), 700)
    }

    func testNoEntriesAndNoMerchantSavingsShowsNoLabel() {
        XCTAssertNil(label([], merchantLevel: 0))
    }

    func testEntriesPresentIgnoreMerchantLevelFallback() {
        XCTAssertNil(label([entry("CardsRelay", 900, enabled: false)], merchantLevel: 700))
    }

    private func merchant(savingsBasisPoints: Int, providers: [Info]) -> ExplorePointOfUse.Merchant {
        ExplorePointOfUse.Merchant(merchantId: "m", paymentMethod: .giftCard, type: .online, deeplink: nil,
                                   savingsBasisPoints: savingsBasisPoints, denominationsType: "Fixed",
                                   redeemType: "online", giftCardProviders: providers)
    }

    func testMerchantWithNoEntriesShowsItsMerchantLevelDiscount() {
        XCTAssertEqual(PointOfUseListViewModel.listSavingsText(for: merchant(savingsBasisPoints: 1000, providers: [])), "~10%")
    }

    func testMerchantWithEntriesShowsTheBestEnabledEntry() {
        let merchant = merchant(savingsBasisPoints: 1000, providers: [entry("ctx", 400, enabled: true)])
        XCTAssertEqual(PointOfUseListViewModel.listSavingsText(for: merchant), "~4%")
    }

    func testTextKeepsTodaysRoundedTildeFormat() {
        XCTAssertEqual(PointOfUseListViewModel.listSavingsText(basisPoints: 400), "~4%")
        XCTAssertEqual(PointOfUseListViewModel.listSavingsText(basisPoints: 350), "~4%")
        XCTAssertEqual(PointOfUseListViewModel.listSavingsText(basisPoints: 349), "~3%")
    }
}
