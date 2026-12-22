//
//  GiftCardDetailsViewModelCardsRelayTests.swift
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
import SQLite
import XCTest

/// Counts what the details would ask of a provider.
private final class CountingDetails: GiftCardDetailsViewModel {
    private(set) var asked: [String] = []

    override func fetchCTXGiftCardInfo() async { asked.append("ctx") }
    override func fetchPiggyCardsGiftCardInfo() async { asked.append("piggycards") }
}

/// The gift card details of a CardsRelay purchase: on its way, and nothing asked of CTX or PiggyCards (AC-14).
@MainActor
final class GiftCardDetailsViewModelCardsRelayTests: XCTestCase {
    private let txId = Data(repeating: 0x5A, count: 32)

    private func details(provider: String, note: String?, number: String? = nil) async throws -> CountingDetails {
        let db = try CardsRelayTestDatabase.migrated()
        let dao = GiftCardsDAOImpl(connection: { db })
        await dao.create(dto: GiftCard(txId: txId, merchantName: "Mock Number", merchantUrl: nil, price: 25,
                                       number: number, note: note, provider: provider))
        let details = CountingDetails(txId: txId, shouldLoadTransaction: false, giftCardsDAO: dao)
        details.startObserving()
        // A CardsRelay row asks nobody; any other is waited for until it asked, however long the poll takes.
        let asks = provider != "CardsRelay"
        for _ in 0 ..< 400 where details.uiState.merchantName.isEmpty || (asks && details.asked.isEmpty) {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        try await Task.sleep(nanoseconds: 50_000_000)
        details.stopObserving()
        return details
    }

    func testACardsRelayPurchaseIsOnItsWay() async throws {
        let details = try await details(provider: "CardsRelay", note: nil)
        XCTAssertTrue(details.uiState.isOnItsWay)
        XCTAssertEqual(details.uiState.merchantName, "Mock Number")
        XCTAssertTrue(details.uiState.formattedPrice.contains("25"))
        XCTAssertNil(details.uiState.loadingError)
        XCTAssertFalse(details.uiState.canRetryLoading)
        XCTAssertFalse(details.uiState.isLoadingCardDetails)
        XCTAssertEqual(details.asked, [])
    }

    func testARowWithANoteByMistakeStillAsksNobody() async throws {
        let details = try await details(provider: "CardsRelay", note: "order-1")
        XCTAssertTrue(details.uiState.isOnItsWay)
        details.retryLoadingCardDetails()
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(details.asked, [])
    }

    func testAStoredCardEndsTheWait() async throws {
        let details = try await details(provider: "CardsRelay", note: nil, number: "1234")
        XCTAssertFalse(details.uiState.isOnItsWay)
        XCTAssertEqual(details.uiState.cardNumber, "1234")
    }

    func testCTXAndPiggyCardsAreAskedAsBefore() async throws {
        let ctx = try await details(provider: "CTX", note: "ctx-order")
        XCTAssertEqual(ctx.asked, ["ctx"])
        XCTAssertFalse(ctx.uiState.isOnItsWay)
        let piggy = try await details(provider: "PiggyCards", note: #"{"orderId":"piggy-order"}"#)
        XCTAssertEqual(piggy.asked, ["piggycards"])
        XCTAssertFalse(piggy.uiState.isOnItsWay)
    }

    func testTheProvidersLogo() {
        XCTAssertEqual(GiftCardDetailsPoweredBySection(provider: "CardsRelay").logo.name, "cardsrelay.logo")
        XCTAssertEqual(GiftCardDetailsPoweredBySection(provider: "PiggyCards").logo.name, "piggycards.logo")
        XCTAssertEqual(GiftCardDetailsPoweredBySection(provider: "CTX").logo.name, "ctx.logo")
        XCTAssertEqual(GiftCardDetailsPoweredBySection(provider: nil).logo.name, "ctx.logo")
    }
}
