//
//  DashSpendTermsGateTests.swift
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

import Combine
@testable import dashpay
import SwiftDashSDK
import XCTest

/// The terms checkbox: a provider with a terms link asks for it to be opened first; one without ticks at once
/// (AC-01, AC-15).
final class DashSpendTermsGateTests: XCTestCase {
    /// AC-08: CardsRelay has its own terms link, so it is gated like CTX and PiggyCards (replaces MO-1196's
    /// "ticks on the first tap", which held only while CardsRelay had no link).
    func testCardsRelayIsGatedUntilItsTermsLinkIsOpened() {
        XCTAssertNotNil(GiftCardProvider.cardsRelay.termsUrl)
        XCTAssertFalse(GiftCardProvider.cardsRelay.acceptsTermsTick(hasViewedTerms: false))
        XCTAssertTrue(GiftCardProvider.cardsRelay.acceptsTermsTick(hasViewedTerms: true))
    }

    func testPiggyCardsIsGatedUntilItsTermsLinkIsOpened() {
        XCTAssertNotNil(GiftCardProvider.piggyCards.termsUrl)
        XCTAssertFalse(GiftCardProvider.piggyCards.acceptsTermsTick(hasViewedTerms: false))
        XCTAssertTrue(GiftCardProvider.piggyCards.acceptsTermsTick(hasViewedTerms: true))
    }

    /// AC-08: the terms screen shows CardsRelay's logo for CardsRelay only; CTX and PiggyCards keep dashspend.logo.
    func testTermsScreenIconIsCardsRelayLogoForCardsRelayOnly() {
        XCTAssertEqual(DashSpendTermsScreen.iconName(for: .cardsRelay), "cardsrelay.logo")
        XCTAssertEqual(DashSpendTermsScreen.iconName(for: .ctx), "dashspend.logo")
        XCTAssertEqual(DashSpendTermsScreen.iconName(for: .piggyCards), "dashspend.logo")
    }

    func testProviderWithATermsLinkIsGatedUntilItIsOpened() {
        XCTAssertNotNil(GiftCardProvider.ctx.termsUrl)
        XCTAssertFalse(GiftCardProvider.ctx.acceptsTermsTick(hasViewedTerms: false))
        XCTAssertTrue(GiftCardProvider.ctx.acceptsTermsTick(hasViewedTerms: true))
    }

    /// The one signal every CardsRelay sign-in screen (choice sheet, terms, email and code steps) closes on (AC-17).
    func testOnlyCardsRelaySignInScreensCloseOnAWalletOrNetworkSwitch() {
        var cardsRelayCloses = 0
        var ctxCloses = 0
        let watching = [
            GiftCardProvider.cardsRelay.signInClosingSwitches.sink { cardsRelayCloses += 1 },
            GiftCardProvider.ctx.signInClosingSwitches.sink { ctxCloses += 1 },
        ]
        defer { watching.forEach { $0.cancel() } }

        NotificationCenter.default.post(name: SwiftDashSDKWalletState.activeWalletDidChangeNotification, object: nil)
        NotificationCenter.default.post(name: NSNotification.Name.DWCurrentNetworkDidChange, object: nil)

        XCTAssertEqual(cardsRelayCloses, 2)
        XCTAssertEqual(ctxCloses, 0)
    }
}
