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

import Combine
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
    private final class Context: CardsRelayCallContextSource, @unchecked Sendable {
        var value = CardsRelayCallContext(walletId: Data(repeating: 0xA1, count: 32), network: .testnet)

        func current() -> CardsRelayCallContext { value }
    }

    private let context = Context()
    private let changes = PassthroughSubject<Void, Never>()

    private let txId = Data(repeating: 0x5A, count: 32)

    private func details(provider: String, note: String?, number: String? = nil) async throws -> CountingDetails {
        let db = try CardsRelayTestDatabase.migrated()
        let dao = GiftCardsDAOImpl(connection: { db })
        await dao.create(dto: GiftCard(txId: txId, merchantName: "Mock Number", merchantUrl: nil, price: 25,
                                       number: number, note: note, provider: provider))
        let details = CountingDetails(purchase: .transaction(txId), shouldLoadTransaction: false, giftCardsDAO: dao)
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

    // MARK: - Paid from the shielded balance

    /// The details of a shielded order over a real store, with `row` as its payment in the history.
    private func shieldedDetails(_ order: CardsRelaySavedOrder?, card: CardsRelayCard? = nil,
                                 row: @escaping () -> CardsRelayShieldedPayments.Row = { .init(state: .none, item: nil) })
        async throws -> CountingDetails {
        let db = try CardsRelayTestDatabase.migrated()
        let store = CardsRelayOrderStore(connection: db, purchaseRowsDeleted: { _ in })
        if let order { try await store.save(order) }
        if let card {
            try await store.record(.fixture(id: "shielded-1", status: .fulfilled, cards: [card]), purchase: key,
                                   walletId: Data(repeating: 0xA1, count: 32), network: .testnet)
        }
        let context = context, changes = changes
        return CountingDetails(
            purchase: key, giftCardsDAO: GiftCardsDAOImpl(connection: { db }),
            cardsRelayScreen: { key, _ in
                CardsRelayCardScreen(key: key, store: store, callContext: context,
                                     paymentRow: { _ in row() }, changes: changes.eraseToAnyPublisher(),
                                     log: { _ in },
                                     makeWatch: { _ in fatalError("the card view is not shown") })
            })
    }

    private let key = GiftCardPurchaseKey.shieldedOrder("shielded-1")
    private let startedAtMs: UInt64 = 1_799_999_000_000

    private func wait(_ details: GiftCardDetailsViewModel, line: UInt = #line,
                      until condition: (GiftCardDetailsUIState) -> Bool) async throws {
        for _ in 0 ..< 400 where !condition(details.uiState) { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertTrue(condition(details.uiState), "\(details.uiState)", line: line)
    }

    func testAShieldedPurchaseNeedsNoGiftCardRowAndAsksNoOtherProvider() async throws {
        let details = try await shieldedDetails(.shieldedFixture(.fixture(startedAtMs: startedAtMs, state: .paid)))
        details.startObserving()
        try await wait(details) { $0.cardsRelay?.shielded != nil }
        let state = details.uiState
        XCTAssertEqual(state.merchantName, "Mock Number")
        XCTAssertEqual(state.merchantIconUrl, "https://mock.example/icon.png")
        XCTAssertTrue(try XCTUnwrap(state.shownPrice).contains("25"))
        XCTAssertEqual(state.purchaseDate, Date(timeIntervalSince1970: 1_799_999_000))
        XCTAssertEqual(state.provider, "CardsRelay")
        XCTAssertTrue(state.isPaidFromShieldedBalance)
        XCTAssertTrue(state.isOnItsWay)
        XCTAssertTrue(state.showsContactSupport)
        XCTAssertNil(state.transaction)
        XCTAssertNil(state.cardsRelay?.shielded?.paymentRow, "nothing to open")
        details.retryLoadingCardDetails()
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(details.asked, [])
        details.stopObserving()
    }

    func testThePaymentDetailsAreOfferedOnlyWithARow() async throws {
        let item = ShieldedActivityItem.paymentFixture(.pending, recipient: Data(repeating: 9, count: 43),
                                                       createdAtMs: startedAtMs + 5)
        let details = try await shieldedDetails(
            .shieldedFixture(.fixture(startedAtMs: startedAtMs, state: .possiblyPaid)),
            row: { .init(state: .pending, item: item) })
        details.startObserving()
        try await wait(details) { $0.cardsRelay?.shielded?.paymentRow == item }
        details.stopObserving()
    }

    func testTheOpenPaymentDetailsFollowTheHistoryAndTheWallet() async throws {
        func item(_ status: ShieldedActivityItem.Status) -> ShieldedActivityItem {
            .paymentFixture(status, recipient: Data(repeating: 9, count: 43), createdAtMs: startedAtMs + 5)
        }
        var row = CardsRelayShieldedPayments.Row(state: .pending, item: item(.pending))
        let details = try await shieldedDetails(
            .shieldedFixture(.fixture(startedAtMs: startedAtMs, state: .possiblyPaid)), row: { row })
        details.startObserving()
        details.cardViewDisappeared()
        try await wait(details) { $0.shieldedPayment == item(.pending) }

        row = .init(state: .confirmed, item: item(.confirmed))
        changes.send()
        try await wait(details) { $0.shieldedPayment == item(.confirmed) }

        context.value = .init(walletId: Data(repeating: 0xB2, count: 32), network: .testnet)
        changes.send()
        try await wait(details) { $0.shieldedPayment == nil }
        details.stopObserving()
    }

    func testAShieldedPurchaseNotReadShowsNoMerchantAndNoPrice() async throws {
        let details = try await shieldedDetails(nil)
        func assertShowsNothing(line: UInt = #line) {
            XCTAssertNil(details.uiState.shownPrice, line: line)
            XCTAssertFalse(details.uiState.showsMerchant, line: line)
            XCTAssertTrue(details.uiState.isPaidFromShieldedBalance, line: line)
            XCTAssertNotNil(details.uiState.cardsRelay, "its own sheet from the first moment", line: line)
        }
        assertShowsNothing()
        details.startObserving()
        try await wait(details) { $0.cardsRelay?.isUnreadable == true }
        assertShowsNothing()
        details.stopObserving()
    }

    func testAShieldedCardEndsTheWait() async throws {
        let details = try await shieldedDetails(.shieldedFixture(.fixture(startedAtMs: startedAtMs, state: .paid)),
                                                card: .fixture())
        details.startObserving()
        try await wait(details) { $0.cardsRelay?.cards.count == 1 }
        XCTAssertFalse(details.uiState.isOnItsWay)
        XCTAssertNil(details.uiState.cardsRelay?.message)

        context.value = .init(walletId: Data(repeating: 0xB2, count: 32), network: .testnet)
        changes.send()
        try await wait(details) { $0.cardsRelay?.cards.isEmpty == true }
        XCTAssertTrue(details.uiState.isOnItsWay, "no rows of a card that is not shown")
        XCTAssertNil(details.uiState.shownPrice)
        details.stopObserving()
    }

    func testTheGiftCardBadgeIsShownOnlyOnAnIcon() {
        func header(_ image: UIImage?, _ url: String?) -> GiftCardDetailsMerchantHeader {
            GiftCardDetailsMerchantHeader(merchantIcon: image, merchantIconUrl: url, merchantName: "Mock Number",
                                          purchaseDateText: nil)
        }
        XCTAssertTrue(header(UIImage(), nil).showsBadge)
        XCTAssertTrue(header(nil, "https://mock.example/icon.png").showsBadge)
        XCTAssertFalse(header(nil, "").showsBadge)
        XCTAssertFalse(header(nil, nil).showsBadge)
    }

    func testACorePurchaseIsNotPaidFromTheShieldedBalance() async throws {
        let details = try await details(provider: "CardsRelay", note: nil)
        XCTAssertFalse(details.uiState.isPaidFromShieldedBalance)
        XCTAssertTrue(details.uiState.showsMerchant)
        XCTAssertEqual(details.uiState.shownPrice, details.uiState.formattedPrice)
    }

    func testTheProvidersLogo() {
        XCTAssertEqual(GiftCardDetailsPoweredBySection(provider: "CardsRelay").logo.name, "cardsrelay.logo")
        XCTAssertEqual(GiftCardDetailsPoweredBySection(provider: "PiggyCards").logo.name, "piggycards.logo")
        XCTAssertEqual(GiftCardDetailsPoweredBySection(provider: "CTX").logo.name, "ctx.logo")
        XCTAssertEqual(GiftCardDetailsPoweredBySection(provider: nil).logo.name, "ctx.logo")
    }
}
