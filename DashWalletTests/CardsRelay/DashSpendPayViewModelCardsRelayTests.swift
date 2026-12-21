//
//  DashSpendPayViewModelCardsRelayTests.swift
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

import Combine
@testable import dashpay
import SwiftUI
import XCTest

// MARK: - Stubs

/// A CardsRelay catalogue the test controls: it answers at once, throws, or holds each read until the test
/// releases it, and it counts the reads and records the id each one asked for.
private final class StubCatalogue: CardsRelayCatalogueReading, @unchecked Sendable {
    enum Reply {
        case answer(CardsRelayMerchant)
        case fail(Error)
        case hold
    }

    private let lock = NSLock()
    private var currentReply: Reply = .hold
    private var askedIds: [String] = []
    private var held: [CheckedContinuation<CardsRelayMerchant, Error>] = []

    var reply: Reply {
        get { locked { currentReply } }
        set { locked { currentReply = newValue } }
    }

    var requestedIds: [String] { locked { askedIds } }
    var callCount: Int { locked { askedIds.count } }
    var heldCount: Int { locked { held.count } }

    func merchant(id: String) async throws -> CardsRelayMerchant {
        let immediate: Reply = locked {
            askedIds.append(id)
            return currentReply
        }
        switch immediate {
        case .answer(let merchant):
            return merchant
        case .fail(let error):
            throw error
        case .hold:
            return try await withCheckedThrowingContinuation { continuation in
                locked { held.append(continuation) }
            }
        }
    }

    /// Releases the `index`-th held read (0 is the first one that was held).
    func release(_ index: Int, with result: Result<CardsRelayMerchant, Error>) {
        let continuation: CheckedContinuation<CardsRelayMerchant, Error>? = locked {
            index < held.count ? held[index] : nil
        }
        continuation?.resume(with: result)
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }
}

@MainActor
private final class StubSession: CTXGiftCardOrdering, PiggyCardsGiftCardOrdering {
    private let signedIn = CurrentValueSubject<Bool, Never>(true)
    var isUserSignedIn: Bool {
        get { signedIn.value }
        set { signedIn.send(newValue) }
    }
    var isUserSignedInPublisher: AnyPublisher<Bool, Never> { signedIn.eraseToAnyPublisher() }

    func getMerchant(merchantId: String) async throws -> MerchantResponse { throw DashSpendError.networkError }

    func purchaseGiftCard(merchantId: String, fiatAmount: String, fiatCurrency: String,
                          cryptoCurrency: String) async throws -> GiftCardResponse {
        throw DashSpendError.networkError
    }

    func getGiftCards(country: String, sourceId: String, merchantId: String) async throws -> [PiggyCardsGiftcard] {
        throw DashSpendError.networkError
    }

    func orderGiftCards(merchantId: String, lineItems: [PiggyCardsRepository.OrderLineItem],
                        fiatCurrency: String, cryptoCurrency: String) async throws -> GiftCardInfo {
        throw DashSpendError.networkError
    }
}

@MainActor
private final class StubPayments: GiftCardPaying {
    private(set) var callCount = 0

    func payWithDashUrl(url paymentUrlString: String, awaitAcceptance: Bool,
                        validate: @escaping (Confirmation) async throws -> Void) async throws -> Data {
        callCount += 1
        throw DashSpendError.networkError
    }

    func payGiftCardOrder(address: String, amount: UInt64,
                          lastCheck: WalletSendService.LastSendCheck?) async throws -> Data {
        callCount += 1
        throw DashSpendError.networkError
    }
}

@MainActor
private final class StubPurchases: GiftCardPurchaseRecording {
    private(set) var records: [GiftCardPurchaseRecord] = []

    func record(_ purchase: GiftCardPurchaseRecord) {
        records.append(purchase)
    }
}

/// Thrown by `openedSnapshot` after it records the failure, so the calling test stops.
private struct ConfirmSheetNotOpen: Error {}

/// An error whose text must never reach the log.
private struct RawTextError: LocalizedError {
    static let text = "Fixture refusal text 7f3a"
    var errorDescription: String? { Self.text }
}

// MARK: - Tests

/// T5: the CardsRelay load state of `DashSpendPayViewModel`, the offer mapped to the screen, the one `canPay`
/// predicate, and the load log line. A load starts where the screen starts it today: `subscribeToUpdates()`.
@MainActor
final class DashSpendPayViewModelCardsRelayTests: XCTestCase {
    private static let mockNumberId = "mock-number"
    private static let mockUrlId = "mock-url"
    private static let mockDualRangeId = "mock-dual-range"

    private var catalogue = StubCatalogue()
    private let payments = StubPayments()
    private let purchases = StubPurchases()
    private var created: [DashSpendPayViewModel] = []
    private let walletState = SwiftDashSDKWalletState.shared
    /// One session per provider, so a test can tell which one a view model follows.
    private let session = StubSession()
    private let ctxSession = StubSession()
    private let piggyCardsSession = StubSession()

    override func setUpWithError() throws {
        try super.setUpWithError()
        try XCTSkipIf(SwiftDashSDKHost.shared.wallet != nil, "the host app has a wallet bound")
        catalogue = StubCatalogue()
        created = []
        // Registered after the skip: a skipped test leaves the host wallet's published state alone.
        addTeardownBlock { @MainActor [self] in
            created.forEach { $0.unsubscribeFromAll() }
            created = []
            walletState.clearAllState()
        }
        walletState.clearAllState()
        walletState.applyBalanceOnMainActor(WalletBalance(confirmed: 1_000_000_000_000))
    }

    // MARK: - Builders

    private func amount(_ text: String) -> CardsRelayAmount { CardsRelayAmount(text: text) }

    private func fixed(_ text: String, stock: Int?, bps: Int? = nil) -> CardsRelayFixedDenomination {
        CardsRelayFixedDenomination(amount: amount(text), stock: stock, savingsBasisPoints: bps)
    }

    private func band(_ min: String, _ max: String, _ bps: Int) -> CardsRelaySavingsBand {
        CardsRelaySavingsBand(min: amount(min), max: amount(max), basisPoints: bps)
    }

    private func fixedMerchant(id: String, _ denominations: [CardsRelayFixedDenomination], lowest: Int = 300,
                               enabled: Bool = true) -> CardsRelayMerchant {
        CardsRelayMerchant(id: id, isEnabled: enabled, redeemType: .number, lowestSavingsBasisPoints: lowest,
                           denominations: .fixed(denominations))
    }

    private func rangeMerchant(id: String, min: String, max: String, bands: [CardsRelaySavingsBand],
                               lowest: Int = 200, enabled: Bool = true) -> CardsRelayMerchant {
        CardsRelayMerchant(id: id, isEnabled: enabled, redeemType: .url, lowestSavingsBasisPoints: lowest,
                           denominations: .range(min: amount(min), max: amount(max), bands: bands))
    }

    /// Mock Number: a fixed card of $10, $25, $50 and $100, in CardsRelay's order.
    private var mockNumber: CardsRelayMerchant {
        fixedMerchant(id: Self.mockNumberId, [fixed("10", stock: 5, bps: 300), fixed("25", stock: 5, bps: 350),
                                              fixed("50", stock: 5, bps: 400), fixed("100", stock: 5, bps: 450)])
    }

    /// Mock Url: a range card from $5.00 to $200.00 with two savings bands.
    private var mockUrl: CardsRelayMerchant {
        rangeMerchant(id: Self.mockUrlId, min: "5", max: "200",
                      bands: [band("5", "99.99", 200), band("100", "200", 450)])
    }

    private var soldOutFixed: CardsRelayMerchant {
        fixedMerchant(id: "mock-soldout", [fixed("10", stock: 0, bps: 300), fixed("25", stock: nil, bps: 300),
                                           fixed("10.50", stock: 7, bps: 300)])
    }

    private var disabledCard: CardsRelayMerchant {
        fixedMerchant(id: "mock-disabled", [fixed("10", stock: 5)], enabled: false)
    }

    private var unknownTypeCard: CardsRelayMerchant {
        get throws {
            try JSONDecoder().decode(CardsRelayMerchant.self,
                                     from: Data(CardsRelayGuideFixtures.unknownDenominationsTypeMerchant.utf8))
        }
    }

    private var invalidRangeCard: CardsRelayMerchant {
        rangeMerchant(id: "mock-invalid", min: "500", max: "5", bands: [])
    }

    private var fullSavingsCard: CardsRelayMerchant {
        fixedMerchant(id: "mock-full-savings", [fixed("10", stock: 5, bps: 10000), fixed("25", stock: 5, bps: 300)])
    }

    private var ninetyPercentFixedCard: CardsRelayMerchant {
        fixedMerchant(id: "mock-ninety-fixed", [fixed("10", stock: 5, bps: 300), fixed("25", stock: 5, bps: 9000)])
    }

    private var ninetyPercentRangeCard: CardsRelayMerchant {
        rangeMerchant(id: "mock-ninety-range", min: "5", max: "200", bands: [band("5", "200", 9000)])
    }

    private func exploreMerchant(providerId: String = "cardsrelay", sourceId: String?,
                                 merchantId: String = "merchant-1", denominationsType: String = "fixed",
                                 seedDenominations: [Int] = [10, 25, 50],
                                 seedSavings: Int = 999) -> ExplorePointOfUse {
        ExplorePointOfUse(
            id: 0, name: "Test Merchant",
            category: .merchant(ExplorePointOfUse.Merchant(
                merchantId: merchantId, paymentMethod: .giftCard, type: .online, deeplink: nil,
                savingsBasisPoints: seedSavings, denominationsType: denominationsType,
                denominations: seedDenominations, redeemType: "online",
                giftCardProviders: [.init(providerId: providerId, savingsPercentage: seedSavings,
                                          denominationsType: denominationsType, sourceId: sourceId)])),
            active: true, city: nil, territory: nil,
            address1: nil, address2: nil, address3: nil, address4: nil, latitude: nil, longitude: nil,
            website: nil, phone: nil, logoLocation: nil, coverImage: nil, source: nil)
    }

    private func makeViewModel(provider: GiftCardProvider = .cardsRelay, sourceId: String? = mockUrlId,
                               merchantId: String = "merchant-1", denominationsType: String = "fixed",
                               seedDenominations: [Int] = [10, 25, 50],
                               rate: GiftCardPaymentGuard.ExchangeRate? = nil) -> DashSpendPayViewModel {
        let rate = rate ?? GiftCardPaymentGuard.ExchangeRate(price: 40, retrievedAt: Int(Date().timeIntervalSince1970))
        let dependencies = DashSpendPayViewModel.Dependencies(
            ctx: ctxSession, piggyCards: piggyCardsSession, cardsRelay: session, cardsRelayCatalogue: catalogue,
            payments: payments, purchases: purchases)
        let providerId: String
        switch provider {
        case .ctx: providerId = "ctx"
        case .piggyCards: providerId = "piggycards"
        case .cardsRelay: providerId = "cardsrelay"
        }
        let viewModel = DashSpendPayViewModel(
            merchant: exploreMerchant(providerId: providerId, sourceId: sourceId, merchantId: merchantId,
                                      denominationsType: denominationsType, seedDenominations: seedDenominations),
            provider: provider, exchangeRate: { rate }, dependencies: dependencies)
        created.append(viewModel)
        return viewModel
    }

    /// A view model whose first read has been answered with `merchant`.
    private func loadedViewModel(_ merchant: CardsRelayMerchant, sourceId: String? = mockUrlId,
                                 rate: GiftCardPaymentGuard.ExchangeRate? = nil) async -> DashSpendPayViewModel {
        catalogue.reply = .answer(merchant)
        let viewModel = makeViewModel(sourceId: sourceId, rate: rate)
        viewModel.subscribeToUpdates()
        await waitUntil { self.label(viewModel) == "loaded" }
        return viewModel
    }

    // MARK: - Helpers

    private func typed(_ text: String) -> String {
        text.replacingOccurrences(of: ".", with: Locale.current.decimalSeparator ?? ".")
    }

    private func dec(_ text: String) -> Decimal {
        Decimal(string: text, locale: Locale(identifier: "en_US_POSIX")) ?? 0
    }

    private func waitUntil(timeout: TimeInterval = 3, _ condition: @MainActor () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    /// Lets work already scheduled run, for a check that something did NOT happen.
    private func settle() async {
        try? await Task.sleep(nanoseconds: 80_000_000)
    }

    private func label(_ viewModel: DashSpendPayViewModel) -> String {
        switch viewModel.cardsRelayLoadState {
        case nil: return "nil"
        case .loading(let previous)?: return previous == nil ? "loading" : "loading+previous"
        case .loaded?: return "loaded"
        case .failed?: return "failed"
        }
    }

    private func loadedOffer(_ viewModel: DashSpendPayViewModel) -> CardsRelayOffer? {
        if case .loaded(let offer)? = viewModel.cardsRelayLoadState { return offer }
        return nil
    }

    private func outcomeLabel(_ viewModel: DashSpendPayViewModel) -> String {
        guard let offer = loadedOffer(viewModel) else { return label(viewModel) }
        switch offer.outcome {
        case .orderableFixed: return "orderableFixed"
        case .orderableRange: return "orderableRange"
        case .unavailable: return "unavailable"
        case .soldOut: return "soldOut"
        case .unsupported(.unknownCardType): return "unsupported.unknownCardType"
        case .unsupported(.invalidRange): return "unsupported.invalidRange"
        case .unsupported(.invalidSavings): return "unsupported.invalidSavings"
        }
    }

    private func failureKind(_ viewModel: DashSpendPayViewModel) -> CardsRelayErrorKind? {
        if case .failed(let kind)? = viewModel.cardsRelayLoadState { return kind }
        return nil
    }

    // MARK: - AC-01 (Mock Number, fixed)

    func testAC01LoadedFixedCardListsDenominationsInCardsRelayOrder() async {
        let viewModel = await loadedViewModel(mockNumber, sourceId: Self.mockNumberId)
        XCTAssertEqual(outcomeLabel(viewModel), "orderableFixed")
        XCTAssertTrue(viewModel.isFixedDenomination)
        XCTAssertEqual(viewModel.denominations, [10, 25, 50, 100])
        XCTAssertEqual(catalogue.requestedIds, [Self.mockNumberId])
    }

    func testSameFaceValueListedTwiceIsOneRowTheScreenCanChoose() async {
        let merchant = fixedMerchant(id: "dup", [fixed("10", stock: 4, bps: 500), fixed("25", stock: 0, bps: 500),
                                                 fixed("25.00", stock: 5, bps: 300), fixed("50", stock: 2, bps: 500)])
        let viewModel = await loadedViewModel(merchant)
        XCTAssertEqual(viewModel.denominations, [10, 25, 50])
        XCTAssertNotEqual(viewModel.denominationInventory[25], 0)
    }

    func testAC01AddingOneTwentyFiveCardPricesItAndEnablesPay() async {
        // Funded inside the test: the host app resets the wallet state after `setUp` on a fresh launch.
        let viewModel = await fundedViewModel(mockNumber, accepting: 1_000_000_000_000)
        XCTAssertFalse(viewModel.canPay, "nothing chosen yet")
        // The fixed panel never sets `selectedDenomination`: its cart reports through `updateTotalAmount`, and it
        // asks `showsCostLine(cart:)` with that cart (a cart on screen, `error` nil and a price), so the cost is
        // asserted through `costMessage` and `payablePrice`, not `showCost` (which reads `selectedDenomination`).
        viewModel.updateTotalAmount(25, quantities: [25: 1])
        XCTAssertEqual(viewModel.amount, 25)
        XCTAssertEqual(viewModel.displaySavingsFraction, dec("0.035"), "the $25 denomination's own savings")
        XCTAssertNil(viewModel.error)
        XCTAssertEqual(viewModel.payablePrice, dec("24.13"))
        XCTAssertEqual(viewModel.costMessage, "You are buying a $25.00 gift card for $24.13 (3.5% discount)")
        XCTAssertTrue(viewModel.canPay)
        viewModel.updateTotalAmount(10, quantities: [10: 1])
        XCTAssertEqual(viewModel.displaySavingsFraction, dec("0.03"))
        XCTAssertTrue(viewModel.canPay)
    }

    /// AC-05 through the panel the screen uses for a fixed card: the cart's total, not `selectedDenomination`.
    func testAC05ACardAddedInThePanelUsesItsOwnSavingsAndEnablesPay() async {
        let viewModel = await loadedViewModel(mockNumber, sourceId: Self.mockNumberId)
        viewModel.updateTotalAmount(25, quantities: [25: 1])
        XCTAssertEqual(viewModel.amount, 25)
        XCTAssertEqual(viewModel.displaySavingsFraction, dec("0.035"), "the $25 denomination's own savings")
        XCTAssertTrue(viewModel.canPay)
        viewModel.updateTotalAmount(10, quantities: [10: 1])
        XCTAssertEqual(viewModel.displaySavingsFraction, dec("0.03"))
        viewModel.updateTotalAmount(0, quantities: [:])
        XCTAssertFalse(viewModel.canPay)
    }

    func testAC02ASoldOutRowIsListedWithZeroInventoryAndCannotBePaid() async {
        let merchant = fixedMerchant(id: Self.mockNumberId, [fixed("10", stock: 5, bps: 300), fixed("25", stock: 5),
                                                             fixed("50", stock: 0), fixed("100", stock: 5)])
        let viewModel = await loadedViewModel(merchant, sourceId: Self.mockNumberId)
        XCTAssertEqual(viewModel.denominations, [10, 25, 50, 100])
        XCTAssertEqual(viewModel.denominationInventory[50], 0)
        XCTAssertNotEqual(viewModel.denominationInventory[25], 0)
        viewModel.updateTotalAmount(50, quantities: [50: 1])
        XCTAssertFalse(viewModel.canPay, "a sold-out denomination is not choosable")
    }

    // MARK: - AC-03, AC-04 (Mock Url, range)

    func testAC03TypedAmountIsPricedFromTheLiveRangeAndEnablesPay() async {
        let viewModel = await loadedViewModel(mockUrl)
        XCTAssertEqual(outcomeLabel(viewModel), "orderableRange")
        XCTAssertFalse(viewModel.isFixedDenomination)
        XCTAssertEqual(viewModel.minimumAmount, 5)
        XCTAssertEqual(viewModel.maximumAmount, 200)
        viewModel.input = typed("52.75")
        XCTAssertEqual(viewModel.amount, dec("52.75"))
        XCTAssertEqual(viewModel.displaySavingsFraction, dec("0.02"))
        XCTAssertTrue(viewModel.showCost)
        XCTAssertTrue(viewModel.canPay)
        viewModel.input = typed("100")
        XCTAssertEqual(viewModel.displaySavingsFraction, dec("0.045"), "the band that covers $100")
    }

    func testAC04BothLimitsAreInclusive() async {
        let viewModel = await loadedViewModel(mockUrl)
        viewModel.input = typed("5.00")
        XCTAssertTrue(viewModel.canPay, "$5.00 can be bought")
        viewModel.input = typed("200.00")
        XCTAssertTrue(viewModel.canPay, "$200.00 can be bought")
    }

    func testAC04AmountsOutsideTheRangeShowLimitsAndDisablePay() async {
        let viewModel = await loadedViewModel(mockUrl)
        for text in ["4.99", "200.01"] {
            viewModel.input = typed(text)
            XCTAssertFalse(viewModel.canPay, text)
            XCTAssertTrue(viewModel.showLimits, text)
            XCTAssertFalse(viewModel.showCost, text)
        }
    }

    func testAC04AThirdDecimalIsNotAccepted() async {
        let viewModel = await loadedViewModel(mockUrl)
        viewModel.input = typed("52.75")
        viewModel.input = typed("52.755")
        XCTAssertEqual(viewModel.input, typed("52.75"))
        XCTAssertTrue(viewModel.canPay)
    }

    func testPremiumRangeCardPricesAboveFaceValue() async {
        let merchant = rangeMerchant(id: "mock-premium", min: "10", max: "100", bands: [band("10", "100", -150)],
                                     lowest: -150)
        let viewModel = await loadedViewModel(merchant, sourceId: "mock-premium")
        viewModel.input = typed("40")
        XCTAssertEqual(viewModel.displaySavingsFraction, dec("-0.015"))
        XCTAssertTrue(viewModel.canPay)
    }

    // MARK: - AC-16 (Mock Dual)

    func testAC16LoadsExactlyTheKeptEntryAndNeverMixesTheOther() async {
        catalogue.reply = .answer(rangeMerchant(id: Self.mockDualRangeId, min: "5", max: "200",
                                                bands: [band("5", "200", 250)]))
        // The explore row still carries the fixed card's seed (a fixed type and denominations).
        let viewModel = makeViewModel(sourceId: Self.mockDualRangeId)
        viewModel.subscribeToUpdates()
        await waitUntil { self.label(viewModel) == "loaded" }
        XCTAssertEqual(catalogue.requestedIds, [Self.mockDualRangeId])
        XCTAssertFalse(viewModel.isFixedDenomination)
        XCTAssertTrue(viewModel.denominations.isEmpty)
        XCTAssertEqual(viewModel.minimumAmount, 5)
        XCTAssertEqual(viewModel.maximumAmount, 200)
        viewModel.input = typed("20")
        XCTAssertEqual(viewModel.displaySavingsFraction, dec("0.025"))
    }

    func testTheLoadKeysOnTheCardIdEvenWhenTheMerchantIdIsEmpty() async {
        catalogue.reply = .answer(mockUrl)
        let viewModel = makeViewModel(sourceId: Self.mockUrlId, merchantId: "")
        viewModel.subscribeToUpdates()
        await waitUntil { self.label(viewModel) == "loaded" }
        XCTAssertEqual(catalogue.requestedIds, [Self.mockUrlId])
    }

    // MARK: - AC-10, edge cases

    func testNothingIsSeededFromExploreDataAndNothingCanBePaidBeforeTheAnswer() async {
        let viewModel = makeViewModel(sourceId: Self.mockUrlId)
        XCTAssertEqual(label(viewModel), "loading", "before the first read starts")
        viewModel.subscribeToUpdates()
        await waitUntil { self.catalogue.heldCount == 1 }
        XCTAssertEqual(label(viewModel), "loading")
        XCTAssertTrue(viewModel.denominations.isEmpty)
        XCTAssertTrue(viewModel.denominationInventory.isEmpty)
        XCTAssertEqual(viewModel.minimumAmount, 0)
        XCTAssertEqual(viewModel.maximumAmount, 0)
        XCTAssertFalse(viewModel.isFixedDenomination)
        XCTAssertEqual(viewModel.displaySavingsFraction, 0)
        viewModel.input = typed("50")
        XCTAssertFalse(viewModel.canPay)
        XCTAssertThrowsError(try viewModel.beginPurchase(mode: .single, cart: [:]))
        XCTAssertNil(viewModel.purchaseSheet)
    }

    func testAnExploreRangeSeedIsNotAppliedBeforeTheAnswer() async {
        let viewModel = makeViewModel(sourceId: Self.mockUrlId, denominationsType: "min-max",
                                      seedDenominations: [5, 200])
        XCTAssertEqual(viewModel.minimumAmount, 0, "the explore range does not seed a CardsRelay card")
        XCTAssertEqual(viewModel.maximumAmount, 0)
        viewModel.subscribeToUpdates()
        await waitUntil { self.catalogue.heldCount == 1 }
        XCTAssertEqual(viewModel.minimumAmount, 0)
        XCTAssertEqual(viewModel.maximumAmount, 0)
    }

    func testDisabledCardIsLoadedAsUnavailableAndPayStaysOff() async {
        let viewModel = await loadedViewModel(disabledCard)
        XCTAssertEqual(outcomeLabel(viewModel), "unavailable")
        viewModel.input = typed("10")
        XCTAssertFalse(viewModel.canPay)
    }

    func testUnknownCardTypeIsLoadedAsUnsupported() async throws {
        let viewModel = await loadedViewModel(try unknownTypeCard)
        XCTAssertEqual(outcomeLabel(viewModel), "unsupported.unknownCardType")
        viewModel.input = typed("10")
        XCTAssertFalse(viewModel.canPay)
    }

    func testInvalidRangeIsLoadedAsUnsupported() async {
        let viewModel = await loadedViewModel(invalidRangeCard)
        XCTAssertEqual(outcomeLabel(viewModel), "unsupported.invalidRange")
        viewModel.input = typed("10")
        XCTAssertFalse(viewModel.canPay)
    }

    func testCardWithAFullSavingsDenominationShowsTheUnsupportedNoticeAndNoList() async {
        let viewModel = await loadedViewModel(fullSavingsCard)
        XCTAssertEqual(outcomeLabel(viewModel), "unsupported.invalidSavings")
        XCTAssertEqual(noticeLabel(viewModel), "unavailable")
        XCTAssertTrue(viewModel.denominations.isEmpty)
        XCTAssertFalse(viewModel.canPay, "nothing chosen")
        viewModel.updateTotalAmount(25, quantities: [25: 1])
        XCTAssertFalse(viewModel.canPay, "the other denomination is not offered either")
        viewModel.input = typed("10")
        XCTAssertNil(viewModel.payablePrice)
        XCTAssertFalse(viewModel.showsCostLine(cart: nil), "no cost line falling back to the face value")
        XCTAssertFalse(viewModel.canPay)
    }

    /// T22: 90% anywhere in the answer (a denomination of a fixed card, a band of a range card) is refused.
    func testACardWithANinetyPercentFigureIsUnsupportedWithNoCostLine() async {
        let fixedModel = await loadedViewModel(ninetyPercentFixedCard)
        XCTAssertEqual(outcomeLabel(fixedModel), "unsupported.invalidSavings")
        XCTAssertTrue(fixedModel.denominations.isEmpty)
        fixedModel.updateTotalAmount(10, quantities: [10: 1])
        XCTAssertFalse(fixedModel.canPay)
        XCTAssertFalse(fixedModel.showsCostLine(cart: [10: 1]), "fixed, unsupported")
        let rangeModel = await loadedViewModel(ninetyPercentRangeCard)
        XCTAssertEqual(outcomeLabel(rangeModel), "unsupported.invalidSavings")
        rangeModel.input = typed("52.75")
        XCTAssertFalse(rangeModel.canPay)
        XCTAssertFalse(rangeModel.showCost)
        XCTAssertFalse(rangeModel.showsCostLine(cart: nil), "range, unsupported")
    }

    func testRangeWithAMinimumOfZeroIsUnsupportedAndCannotBePaidAtZero() async {
        let viewModel = await loadedViewModel(rangeMerchant(id: "mock-zero-min", min: "0", max: "200", bands: []))
        XCTAssertEqual(outcomeLabel(viewModel), "unsupported.invalidRange")
        XCTAssertFalse(viewModel.canPay, "nothing typed")
        viewModel.input = typed("0")
        XCTAssertFalse(viewModel.canPay, "input 0")
        viewModel.input = typed("10")
        XCTAssertFalse(viewModel.canPay)
    }

    func testFixedCardLeftWithOnlySoldOutDenominationsReadsAsSoldOut() async {
        let viewModel = await loadedViewModel(soldOutFixed)
        XCTAssertEqual(outcomeLabel(viewModel), "soldOut")
        viewModel.updateTotalAmount(10, quantities: [10: 1])
        XCTAssertFalse(viewModel.canPay)
    }

    func testAReadThatThrowsIsFailedWithItsKindAndKeepsErrorClear() async {
        catalogue.reply = .fail(CardsRelayError.connectionFailed)
        let viewModel = makeViewModel()
        viewModel.subscribeToUpdates()
        await waitUntil { self.label(viewModel) == "failed" }
        XCTAssertEqual(failureKind(viewModel), .temporary)
        XCTAssertNil(viewModel.error, "the load result never lives in `error`")
        viewModel.input = typed("50")
        XCTAssertNil(viewModel.error)
        XCTAssertFalse(viewModel.canPay)
    }

    func testAnAuthRefusalIsFailedWithTheSignInAgainKind() async {
        catalogue.reply = .fail(CardsRelayError.authInvalid)
        let viewModel = makeViewModel()
        viewModel.subscribeToUpdates()
        await waitUntil { self.label(viewModel) == "failed" }
        XCTAssertEqual(failureKind(viewModel), .signInAgain)
    }

    func testAFailureThatIsNotACardsRelayErrorIsStillFailed() async {
        catalogue.reply = .fail(RawTextError())
        let viewModel = makeViewModel()
        viewModel.subscribeToUpdates()
        await waitUntil { self.label(viewModel) == "failed" }
        XCTAssertEqual(label(viewModel), "failed")
        XCTAssertFalse(viewModel.canPay)
    }

    func testNoUsableCardIdIsLoadedAsNoCardIdWithoutAnyRead() async {
        let unusable: [String?] = [nil, "", "has space", "slash/inside", String(repeating: "a", count: 129)]
        for sourceId in unusable {
            catalogue = StubCatalogue()
            let viewModel = makeViewModel(sourceId: sourceId)
            viewModel.subscribeToUpdates()
            await waitUntil { self.label(viewModel) == "loaded" }
            XCTAssertEqual(outcomeLabel(viewModel), "unavailable", "\(String(describing: sourceId))")
            XCTAssertEqual(loadedOffer(viewModel)?.unavailableReason, .noCardId)
            viewModel.input = typed("10")
            XCTAssertFalse(viewModel.canPay)
            await settle()
            XCTAssertEqual(catalogue.callCount, 0, "no call for \(String(describing: sourceId))")
        }
    }

    func testAnAnswerOfAnOlderGenerationLandingLaterIsIgnored() async {
        let viewModel = makeViewModel(sourceId: Self.mockNumberId)
        viewModel.subscribeToUpdates()
        await waitUntil { self.catalogue.heldCount == 1 }
        viewModel.subscribeToUpdates()
        await waitUntil { self.catalogue.heldCount == 2 }

        catalogue.release(1, with: .success(mockNumber))
        await waitUntil { self.label(viewModel) == "loaded" }
        catalogue.release(0, with: .success(disabledCard))
        await settle()

        XCTAssertEqual(outcomeLabel(viewModel), "orderableFixed", "the older answer replaced the latest one")
        XCTAssertEqual(viewModel.denominations, [10, 25, 50, 100])
    }

    func testAFailureOfAnOlderGenerationLandingLaterIsIgnored() async {
        let viewModel = makeViewModel()
        viewModel.subscribeToUpdates()
        await waitUntil { self.catalogue.heldCount == 1 }
        viewModel.subscribeToUpdates()
        await waitUntil { self.catalogue.heldCount == 2 }

        catalogue.release(1, with: .success(mockUrl))
        await waitUntil { self.label(viewModel) == "loaded" }
        catalogue.release(0, with: .failure(CardsRelayError.connectionFailed))
        await settle()

        XCTAssertEqual(outcomeLabel(viewModel), "orderableRange")
    }

    func testAnAnswerLandingAfterUnsubscribeIsIgnored() async {
        let viewModel = makeViewModel()
        viewModel.subscribeToUpdates()
        await waitUntil { self.catalogue.heldCount == 1 }
        viewModel.unsubscribeFromAll()
        catalogue.release(0, with: .success(mockUrl))
        await settle()
        XCTAssertEqual(label(viewModel), "loading")
        XCTAssertEqual(viewModel.minimumAmount, 0)
        XCTAssertFalse(viewModel.canPay)
    }

    func testAnAnswerFromBeforeTheScreenWentAndCameBackIsIgnored() async {
        let viewModel = makeViewModel()
        viewModel.subscribeToUpdates()
        await waitUntil { self.catalogue.heldCount == 1 }
        viewModel.unsubscribeFromAll()
        viewModel.subscribeToUpdates()
        await waitUntil { self.catalogue.heldCount == 2 }

        catalogue.release(0, with: .success(disabledCard))
        await settle()
        XCTAssertEqual(label(viewModel), "loading")
        catalogue.release(1, with: .success(mockUrl))
        await waitUntil { self.label(viewModel) == "loaded" }
        XCTAssertEqual(outcomeLabel(viewModel), "orderableRange")
    }

    func testARereadKeepsThePreviousOfferWhileInFlightAndDisablesPay() async {
        let viewModel = await loadedViewModel(mockUrl)
        viewModel.input = typed("52.75")
        XCTAssertTrue(viewModel.canPay)

        catalogue.reply = .hold
        viewModel.subscribeToUpdates()
        await waitUntil { self.catalogue.heldCount == 1 }
        XCTAssertEqual(label(viewModel), "loading+previous")
        if case .loading(let previous)? = viewModel.cardsRelayLoadState {
            XCTAssertEqual(previous?.outcome, CardsRelayOffer.Outcome.orderableRange)
        }
        XCTAssertFalse(viewModel.canPay)
        XCTAssertThrowsError(try viewModel.beginPurchase(mode: .single, cart: [:]))
        XCTAssertNil(viewModel.purchaseSheet)
    }

    // MARK: - CTX / PiggyCards

    func testCTXHasNoLoadStateAndNeverReadsTheCardsRelayCatalogue() async {
        let viewModel = makeViewModel(provider: .ctx, sourceId: "ctx-source")
        viewModel.subscribeToUpdates()
        await settle()
        XCTAssertNil(viewModel.cardsRelayLoadState)
        XCTAssertEqual(catalogue.callCount, 0)
    }

    /// AC-09: a CardsRelay order holds one card; CTX and PiggyCards keep today's per-row limits only.
    func testAC09CardsRelayCapsTheCartAtOneCardAndTheOthersHaveNoCap() {
        XCTAssertEqual(makeViewModel(provider: .cardsRelay).cartTotalCap, 1)
        XCTAssertNil(makeViewModel(provider: .ctx, sourceId: "ctx-source").cartTotalCap)
        XCTAssertNil(makeViewModel(provider: .piggyCards, sourceId: "piggy-source").cartTotalCap)
    }

    // MARK: - DashSpendCartLimits (the panel's one-card rule)

    private let stock: [Decimal: Int] = [10: 5, 25: 5, 50: 5]

    func testCartLimitsWithCapAndOneCardInCartBlockEveryOtherRow() {
        let limits = DashSpendCartLimits(quantities: [25: 1], inventoryLimits: stock, totalCap: 1)
        XCTAssertTrue(limits.capReached)
        XCTAssertEqual(limits.addLimit(for: 10), 0)
        XCTAssertEqual(limits.addLimit(for: 25), 1)
        XCTAssertEqual(limits.addLimit(for: 50), 0)
        XCTAssertEqual(limits.warning, String(localized: "One card per order", comment: "DashSpend"))
    }

    func testCartLimitsWithCapAndEmptyCartAllowEveryRowUpToItsStock() {
        let limits = DashSpendCartLimits(quantities: [:], inventoryLimits: stock, totalCap: 1)
        XCTAssertFalse(limits.capReached)
        XCTAssertEqual(limits.addLimit(for: 10), 5)
        XCTAssertEqual(limits.addLimit(for: 25), 5)
        XCTAssertEqual(limits.addLimit(for: 50), 5)
        XCTAssertNil(limits.warning)
    }

    func testCartLimitsCapMessageWinsOverStockMessage() {
        let limits = DashSpendCartLimits(quantities: [25: 1], inventoryLimits: [25: 1], totalCap: 1)
        XCTAssertEqual(limits.warning, String(localized: "One card per order", comment: "DashSpend"))
    }

    func testCartLimitsWithoutCapUseStockOnly() {
        let limits = DashSpendCartLimits(quantities: [25: 3], inventoryLimits: [25: 3], totalCap: nil)
        XCTAssertFalse(limits.capReached)
        XCTAssertEqual(limits.addLimit(for: 25), 3)
        XCTAssertNil(limits.addLimit(for: 100))
        let limit = 3
        XCTAssertEqual(limits.warning, String(localized: "Merchant has only \(limit) cards available", comment: "DashSpend"))
    }

    func testPiggyCardsHasNoLoadStateAndNeverReadsTheCardsRelayCatalogue() async {
        let viewModel = makeViewModel(provider: .piggyCards, sourceId: "piggy-source")
        viewModel.subscribeToUpdates()
        await settle()
        XCTAssertNil(viewModel.cardsRelayLoadState)
        XCTAssertEqual(catalogue.callCount, 0)
    }

    // MARK: - beginPurchase follows canPay

    func testBeginPurchaseOpensTheSheetOnlyWhenPayIsOn() async throws {
        let viewModel = await loadedViewModel(mockUrl)
        viewModel.input = typed("4.99")
        XCTAssertThrowsError(try viewModel.beginPurchase(mode: .single, cart: [:]))
        XCTAssertNil(viewModel.purchaseSheet)

        viewModel.input = typed("52.75")
        XCTAssertTrue(viewModel.canPay)
        try viewModel.beginPurchase(mode: .single, cart: [:])
        guard case .confirm(let snapshot)? = viewModel.purchaseSheet else {
            return XCTFail("the Confirm sheet did not open")
        }
        XCTAssertEqual(snapshot.price, dec("52.75"))
    }

    func testBeginPurchaseWithAPriceIsRefusedWhilePayIsOff() async {
        let viewModel = makeViewModel()
        viewModel.subscribeToUpdates()
        await waitUntil { self.catalogue.heldCount == 1 }
        XCTAssertThrowsError(try viewModel.beginPurchase(price: 25))
        XCTAssertNil(viewModel.purchaseSheet)
    }

    // MARK: - Spec §6: stale data never unblocks Pay

    /// Every refusal or failure state a CardsRelay screen can be in where Pay must stay off.
    private enum Refusal: CaseIterable {
        case disabled, soldOut, unknownType, invalidRange, invalidSavingsFixed, invalidSavingsRange, readFailed, inFlight, rereadInFlight, rereadFailed
    }

    private func viewModel(in refusal: Refusal) async throws -> DashSpendPayViewModel {
        switch refusal {
        case .disabled:
            return await loadedViewModel(disabledCard)
        case .soldOut:
            return await loadedViewModel(soldOutFixed)
        case .unknownType:
            return await loadedViewModel(try unknownTypeCard)
        case .invalidRange:
            return await loadedViewModel(invalidRangeCard)
        case .invalidSavingsFixed:
            return await loadedViewModel(ninetyPercentFixedCard)
        case .invalidSavingsRange:
            return await loadedViewModel(ninetyPercentRangeCard)
        case .readFailed:
            catalogue.reply = .fail(CardsRelayError.serviceUnavailable)
            let viewModel = makeViewModel()
            viewModel.subscribeToUpdates()
            await waitUntil { self.label(viewModel) == "failed" }
            return viewModel
        case .inFlight:
            catalogue.reply = .hold
            let viewModel = makeViewModel()
            viewModel.subscribeToUpdates()
            await waitUntil { self.catalogue.heldCount == 1 }
            return viewModel
        case .rereadInFlight:
            let viewModel = await loadedViewModel(mockUrl)
            viewModel.input = typed("52.75")
            catalogue.reply = .hold
            viewModel.subscribeToUpdates()
            await waitUntil { self.label(viewModel) == "loading+previous" }
            return viewModel
        case .rereadFailed:
            let viewModel = await loadedViewModel(mockUrl)
            viewModel.input = typed("52.75")
            catalogue.reply = .fail(CardsRelayError.connectionFailed)
            viewModel.subscribeToUpdates()
            await waitUntil { self.label(viewModel) == "failed" }
            return viewModel
        }
    }

    private func assertStaysOff(after trigger: (DashSpendPayViewModel) async -> Void, file: StaticString = #filePath,
                                line: UInt = #line) async throws {
        for refusal in Refusal.allCases {
            let viewModel = try await self.viewModel(in: refusal)
            let before = label(viewModel)
            XCTAssertFalse(viewModel.canPay, "\(refusal) before the trigger", file: file, line: line)
            await trigger(viewModel)
            await settle()
            XCTAssertFalse(viewModel.canPay, "\(refusal) after the trigger", file: file, line: line)
            XCTAssertEqual(label(viewModel), before, "\(refusal): the trigger moved the load state",
                           file: file, line: line)
        }
    }

    func testEditingTheAmountNeverEnablesPayAfterARefusalOrFailure() async throws {
        try await assertStaysOff { viewModel in
            viewModel.input = self.typed("25")
            viewModel.input = self.typed("52.75")
        }
    }

    func testAddingADenominationNeverEnablesPayAfterARefusalOrFailure() async throws {
        try await assertStaysOff { viewModel in
            viewModel.updateTotalAmount(25, quantities: [25: 1])
        }
    }

    func testANetworkChangeNeverEnablesPayAfterARefusalOrFailure() async throws {
        try await assertStaysOff { viewModel in
            viewModel.input = self.typed("52.75")
            viewModel.networkStatusDidChange?(.offline)
            viewModel.networkStatusDidChange?(.online)
        }
    }

    func testABalanceChangeNeverEnablesPayAfterARefusalOrFailure() async throws {
        try await assertStaysOff { viewModel in
            viewModel.input = self.typed("52.75")
            self.walletState.applyBalanceOnMainActor(WalletBalance(confirmed: 0))
            await self.settle()
            self.walletState.applyBalanceOnMainActor(WalletBalance(confirmed: 2_000_000_000_000))
            await self.settle()
            viewModel.checkAmountForErrors()
        }
    }

    /// `canPay` reads `error`: whatever the wallet checks write there (here a network refusal, set by hand,
    /// because the network monitor cannot be driven from a unit test) turns Pay off on a loaded offer.
    func testPayIsOffOnALoadedOfferWhileAnErrorIsSetAndBackWhenItClears() async {
        let viewModel = await loadedViewModel(mockUrl)
        viewModel.input = typed("52.75")
        XCTAssertTrue(viewModel.canPay)
        // A refusal the wallet checks write to `error` is read by the same predicate.
        viewModel.error = DashSpendError.networkError
        XCTAssertFalse(viewModel.canPay)
        viewModel.error = nil
        XCTAssertTrue(viewModel.canPay)
    }

    // MARK: - AC-15, the load log line

    /// Every CardsRelay line written while `body` ran and the work it started settled.
    private func capturedLines(_ body: () async -> Void) async -> [String] {
        let capture = CapturingLogger(marker: CardsRelayLog.prefix)
        DDLog.add(capture, with: .all)
        defer { DDLog.remove(capture) }
        await body()
        await settle()
        DDLog.flushLog()
        return capture.texts.map { text in
            text.range(of: CardsRelayLog.prefix).map { String(text[$0.upperBound...]) } ?? text
        }
    }

    private func tokens(of line: String) -> Set<String> {
        Set(line.split(separator: " ").map(String.init))
    }

    private func assertNoLeak(_ lines: [String], file: StaticString = #filePath, line: UInt = #line) {
        for text in lines {
            for secret in [RawTextError.text, "@", "access", "refresh", "weird_code_9"] {
                XCTAssertFalse(text.contains(secret), "a log line leaks \(secret): \(text)", file: file, line: line)
            }
        }
    }

    func testAFixedLoadWritesOneLineWithTheCardsFigures() async {
        let merchant = fixedMerchant(id: Self.mockNumberId,
                                     [fixed("10", stock: 5, bps: 300), fixed("25", stock: 5), fixed("50", stock: 0),
                                      fixed("10.50", stock: 3), fixed("100", stock: 5)])
        var loaded: DashSpendPayViewModel?
        let lines = await capturedLines { loaded = await self.loadedViewModel(merchant, sourceId: Self.mockNumberId) }
        XCTAssertEqual(loaded?.denominations, [10, 25, 50, 100], "the 10.50 row is left out of the list")
        XCTAssertEqual(lines.count, 1, "\(lines)")
        let line = lines.first ?? ""
        let found = tokens(of: line)
        for token in ["card=\(Self.mockNumberId)", "type=fixed", "listed=5", "choosable=3", "soldOut=1", "leftOut=1",
                      "bands=0", "outcome=loaded"] {
            XCTAssertTrue(found.contains(token), "\(token) missing in: \(line)")
        }
        assertNoLeak(lines)
    }

    func testARangeLoadWritesTheBandCount() async {
        let lines = await capturedLines { _ = await self.loadedViewModel(self.mockUrl) }
        XCTAssertEqual(lines.count, 1, "\(lines)")
        let found = tokens(of: lines.first ?? "")
        for token in ["card=\(Self.mockUrlId)", "type=range", "listed=0", "bands=2", "outcome=loaded"] {
            XCTAssertTrue(found.contains(token), "\(token) missing in: \(lines)")
        }
    }

    func testUnavailableSoldOutAndUnsupportedLoadsNameTheirOutcome() async throws {
        let cases: [(CardsRelayMerchant, [String])] = [
            (disabledCard, ["outcome=unavailable", "reason=disabled"]),
            (soldOutFixed, ["outcome=soldOut"]),
            (try unknownTypeCard, ["outcome=unsupported", "reason=unknownCardType"]),
            (invalidRangeCard, ["outcome=unsupported", "reason=invalidRange"]),
            (fullSavingsCard, ["outcome=unsupported", "reason=invalidSavings"])
        ]
        for (merchant, expected) in cases {
            catalogue = StubCatalogue()
            let lines = await capturedLines { _ = await self.loadedViewModel(merchant) }
            XCTAssertEqual(lines.count, 1, "\(lines)")
            let found = tokens(of: lines.first ?? "")
            for token in expected {
                XCTAssertTrue(found.contains(token), "\(token) missing in: \(lines)")
            }
        }
    }

    func testAFailedLoadWritesItsKindAndNeverTheRawText() async {
        let failures: [(Error, String)] = [
            (CardsRelayError.connectionFailed, "temporary"),
            (CardsRelayError.authInvalid, "signInAgain"),
            (CardsRelayError.unrecognised(code: "weird_code_9", httpStatus: 500, inputs: []), "temporary")
        ]
        for (failure, kind) in failures {
            catalogue = StubCatalogue()
            catalogue.reply = .fail(failure)
            let lines = await capturedLines {
                let viewModel = self.makeViewModel()
                viewModel.subscribeToUpdates()
                await self.waitUntil { self.label(viewModel) == "failed" }
            }
            XCTAssertEqual(lines.count, 1, "\(lines)")
            let found = tokens(of: lines.first ?? "")
            XCTAssertTrue(found.contains("outcome=failed"), "\(lines)")
            XCTAssertTrue(found.contains("kind=\(kind)"), "\(lines)")
            assertNoLeak(lines)
        }
    }

    func testAnErrorThatIsNotACardsRelayErrorLogsNoTextOfIt() async {
        catalogue.reply = .fail(RawTextError())
        let lines = await capturedLines {
            let viewModel = self.makeViewModel()
            viewModel.subscribeToUpdates()
            await self.waitUntil { self.label(viewModel) == "failed" }
        }
        XCTAssertEqual(lines.count, 1, "\(lines)")
        XCTAssertTrue(tokens(of: lines.first ?? "").contains("outcome=failed"), "\(lines)")
        assertNoLeak(lines)
    }

    func testNoCardIdWritesOneLineAndNoRead() async {
        let lines = await capturedLines {
            let viewModel = self.makeViewModel(sourceId: nil)
            viewModel.subscribeToUpdates()
            await self.waitUntil { self.label(viewModel) == "loaded" }
        }
        XCTAssertEqual(lines.count, 1, "\(lines)")
        let found = tokens(of: lines.first ?? "")
        XCTAssertTrue(found.contains("outcome=unavailable"), "\(lines)")
        XCTAssertTrue(found.contains("reason=noCardId"), "\(lines)")
        XCTAssertEqual(catalogue.callCount, 0)
    }

    func testARefusedCardIdIsNeverWrittenRaw() async {
        let lines = await capturedLines {
            let viewModel = self.makeViewModel(sourceId: "user@example.invalid/with space")
            viewModel.subscribeToUpdates()
            await self.waitUntil { self.label(viewModel) == "loaded" }
        }
        XCTAssertEqual(lines.count, 1, "\(lines)")
        assertNoLeak(lines)
        XCTAssertFalse((lines.first ?? "").contains("with space"), "\(lines)")
    }

    // MARK: - Re-reads (T6)

    private enum RereadTrigger: CaseIterable {
        case foreground, sheetClosed, networkBack
    }

    private func postForeground() {
        NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
    }

    private func fire(_ trigger: RereadTrigger, on viewModel: DashSpendPayViewModel) {
        switch trigger {
        case .foreground: postForeground()
        case .sheetClosed: viewModel.confirmSheetDidClose()
        case .networkBack: networkReturns(on: viewModel)
        }
    }

    /// A network return as the view model sees it: offline, then online (ADR-0111: a re-read starts on a return).
    private func networkReturns(on viewModel: DashSpendPayViewModel) {
        viewModel.networkStatusDidChange?(.offline)
        viewModel.networkStatusDidChange?(.online)
    }

    /// A view model that loaded `merchant` and then failed a re-read, so its state is `.failed`.
    private func failedViewModel(after merchant: CardsRelayMerchant) async -> DashSpendPayViewModel {
        let viewModel = await loadedViewModel(merchant)
        catalogue.reply = .fail(CardsRelayError.connectionFailed)
        viewModel.subscribeToUpdates()
        await waitUntil { self.label(viewModel) == "failed" }
        return viewModel
    }

    func testForegroundWhileSubscribedStartsExactlyOneRead() async {
        let viewModel = await loadedViewModel(mockUrl)
        XCTAssertEqual(catalogue.callCount, 1)
        catalogue.reply = .hold
        postForeground()
        await waitUntil { self.catalogue.heldCount == 1 }
        await settle()
        XCTAssertEqual(catalogue.callCount, 2)
        XCTAssertEqual(catalogue.requestedIds, [Self.mockUrlId, Self.mockUrlId])
        XCTAssertEqual(label(viewModel), "loading+previous")
    }

    func testForegroundWhileNotSubscribedStartsNoRead() async {
        let never = makeViewModel()
        postForeground()
        await settle()
        XCTAssertEqual(catalogue.callCount, 0)
        XCTAssertEqual(label(never), "loading")

        let viewModel = await loadedViewModel(mockUrl)
        viewModel.unsubscribeFromAll()
        postForeground()
        await settle()
        XCTAssertEqual(catalogue.callCount, 1, "no read after the screen is gone")
        XCTAssertEqual(label(viewModel), "loaded")
    }

    func testForegroundForCTXAndPiggyCardsReadsNoCatalogue() async {
        for provider in [GiftCardProvider.ctx, GiftCardProvider.piggyCards] {
            let viewModel = makeViewModel(provider: provider, sourceId: "other-source")
            viewModel.subscribeToUpdates()
            postForeground()
            await settle()
            XCTAssertNil(viewModel.cardsRelayLoadState)
            XCTAssertEqual(catalogue.callCount, 0)
        }
    }

    func testConfirmSheetClosingStartsExactlyOneRead() async {
        let viewModel = await loadedViewModel(mockUrl)
        catalogue.reply = .hold
        viewModel.confirmSheetDidClose()
        await waitUntil { self.catalogue.heldCount == 1 }
        await settle()
        XCTAssertEqual(catalogue.callCount, 2)
        XCTAssertEqual(label(viewModel), "loading+previous")
        XCTAssertFalse(viewModel.canPay)
    }

    func testThePurchaseSheetDismissalStartsNoRead() async {
        let viewModel = await loadedViewModel(mockUrl)
        catalogue.reply = .hold
        viewModel.purchaseSheetDidDismiss()
        await settle()
        XCTAssertEqual(catalogue.callCount, 1, "the fallback timer only resumes the wait")
        XCTAssertEqual(label(viewModel), "loaded")
    }

    func testConfirmSheetClosingForCTXAndPiggyCardsReadsNoCatalogue() async {
        for provider in [GiftCardProvider.ctx, GiftCardProvider.piggyCards] {
            let viewModel = makeViewModel(provider: provider, sourceId: "other-source")
            viewModel.subscribeToUpdates()
            viewModel.confirmSheetDidClose()
            await settle()
            XCTAssertNil(viewModel.cardsRelayLoadState)
            XCTAssertEqual(catalogue.callCount, 0)
        }
    }

    func testNetworkBackWhileFailedStartsExactlyOneRead() async {
        let viewModel = await failedViewModel(after: mockUrl)
        XCTAssertEqual(catalogue.callCount, 2)
        catalogue.reply = .hold
        networkReturns(on: viewModel)
        await waitUntil { self.catalogue.heldCount == 1 }
        await settle()
        XCTAssertEqual(catalogue.callCount, 3)
        XCTAssertEqual(label(viewModel), "loading", "no previous offer after a failure")
        XCTAssertFalse(viewModel.canPay)
    }

    func testNetworkBackWhileFailedRecoversWhenTheReadAnswers() async {
        let viewModel = await failedViewModel(after: mockUrl)
        catalogue.reply = .answer(mockUrl)
        networkReturns(on: viewModel)
        await waitUntil { self.label(viewModel) == "loaded" }
        XCTAssertEqual(outcomeLabel(viewModel), "orderableRange")
        viewModel.input = typed("52.75")
        XCTAssertTrue(viewModel.canPay)
    }

    /// AC-10 (self-review pass 1): the network came back while a read was in flight, and that read then failed. The
    /// failure is read again once, the screen does not stay on «could not be loaded» with the network up.
    func testAReadThatFailsAfterTheNetworkCameBackIsReadAgain() async {
        let viewModel = makeViewModel()
        viewModel.subscribeToUpdates()
        await waitUntil { self.catalogue.heldCount == 1 }
        networkReturns(on: viewModel)
        await settle()
        XCTAssertEqual(catalogue.callCount, 1, "no second read while the first is in flight")
        catalogue.reply = .answer(mockUrl)
        catalogue.release(0, with: .failure(CardsRelayError.connectionFailed))
        await waitUntil { self.label(viewModel) == "loaded" }
        XCTAssertEqual(catalogue.callCount, 2)
        XCTAssertEqual(outcomeLabel(viewModel), "orderableRange")
    }

    /// The network went away during the read and did not come back: the failure stays, nothing is read again.
    func testAReadThatFailsWhileTheNetworkIsStillGoneIsNotReadAgain() async {
        let viewModel = makeViewModel()
        viewModel.subscribeToUpdates()
        await waitUntil { self.catalogue.heldCount == 1 }
        viewModel.networkStatusDidChange?(.offline)
        catalogue.reply = .answer(mockUrl)
        catalogue.release(0, with: .failure(CardsRelayError.connectionFailed))
        await waitUntil { self.label(viewModel) == "failed" }
        await settle()
        XCTAssertEqual(catalogue.callCount, 1)
    }

    /// A return during a read that then succeeds starts nothing more.
    func testAReadThatSucceedsAfterTheNetworkCameBackIsNotReadAgain() async {
        let viewModel = makeViewModel()
        viewModel.subscribeToUpdates()
        await waitUntil { self.catalogue.heldCount == 1 }
        networkReturns(on: viewModel)
        catalogue.release(0, with: .success(mockUrl))
        await waitUntil { self.label(viewModel) == "loaded" }
        await settle()
        XCTAssertEqual(catalogue.callCount, 1)
    }

    // MARK: - VoiceOver announcement of the outcome (pass 4, Fable consult)

    /// The last announcement and how many have been made: the sequence counts every one.
    private func announced(_ viewModel: DashSpendPayViewModel) -> (message: String?, count: Int) {
        (viewModel.cardsRelayAnnouncement?.message, viewModel.cardsRelayAnnouncement?.sequence ?? 0)
    }

    func testTheFirstLoadAnnouncesEachOutcomeAndNeverLoading() async {
        let cases: [(CardsRelayMerchant?, CardsRelayNotice)] = [
            (nil, .couldNotLoad),
            (fixedMerchant(id: Self.mockUrlId, [fixed("10", stock: 0)]), .soldOut),
            (fixedMerchant(id: Self.mockUrlId, [fixed("10", stock: 5)], enabled: false), .unavailable),
        ]
        for (answer, notice) in cases {
            catalogue = StubCatalogue()
            catalogue.reply = answer.map { .answer($0) } ?? .fail(CardsRelayError.connectionFailed)
            let viewModel = makeViewModel()
            XCTAssertEqual(announced(viewModel).count, 0, "loading is not announced")
            viewModel.subscribeToUpdates()
            await waitUntil { self.label(viewModel) != "loading" }
            XCTAssertEqual(announced(viewModel).message, notice.message, "\(notice)")
            XCTAssertEqual(announced(viewModel).count, 1, "\(notice)")
        }
    }

    func testAnOrderableLoadAnnouncesNothing() async {
        let viewModel = await loadedViewModel(mockUrl)
        XCTAssertEqual(announced(viewModel).count, 0)
    }

    func testAReReadThatReplacesTheFormAnnouncesTheOutcome() async {
        let viewModel = await loadedViewModel(mockUrl)
        catalogue.reply = .fail(CardsRelayError.connectionFailed)
        postForeground()
        await waitUntil { self.label(viewModel) == "failed" }
        XCTAssertEqual(announced(viewModel).message, CardsRelayNotice.couldNotLoad.message)
        XCTAssertEqual(announced(viewModel).count, 1)
    }

    /// The catalogue fails without suspending: loading and failed land in one main-actor job, and the second failure
    /// is still announced.
    func testCouldNotLoadTwiceInARowIsAnnouncedTwice() async {
        let viewModel = await failedViewModel(after: mockUrl)
        XCTAssertEqual(announced(viewModel).count, 1)
        postForeground()
        await waitUntil { self.catalogue.callCount == 3 }
        await settle()
        XCTAssertEqual(announced(viewModel).message, CardsRelayNotice.couldNotLoad.message)
        XCTAssertEqual(announced(viewModel).count, 2)
    }

    /// An unavailable card read again keeps its notice on screen: nothing was replaced, nothing is said.
    func testUnavailableReadAgainAsUnavailableAnnouncesOnce() async {
        let disabled = fixedMerchant(id: Self.mockUrlId, [fixed("10", stock: 5)], enabled: false)
        let viewModel = await loadedViewModel(disabled)
        postForeground()
        await waitUntil { self.catalogue.callCount == 2 }
        await settle()
        XCTAssertEqual(announced(viewModel).message, CardsRelayNotice.unavailable.message)
        XCTAssertEqual(announced(viewModel).count, 1)
    }

    func testAnOutcomeOnAnUncoveredScreenIsSaidAtOnceAndOnlyOnce() {
        var speech = CardsRelayOutcomeSpeech()
        let soldOut = CardsRelayAnnouncement(message: CardsRelayNotice.soldOut.message, sequence: 1)
        XCTAssertEqual(speech.arrived(soldOut, notice: .soldOut, isCovered: false), soldOut.message)
        XCTAssertNil(speech.uncovered(notice: .soldOut), "nothing is owed")
        XCTAssertNil(speech.arrived(soldOut, notice: nil, isCovered: false), "the outcome is no longer on screen")
    }

    func testAnOutcomeUnderASheetOrDialogIsSaidOnceWhenItCloses() {
        for notice in [CardsRelayNotice.couldNotLoad, .unavailable, .soldOut] {
            var speech = CardsRelayOutcomeSpeech()
            let announcement = CardsRelayAnnouncement(message: notice.message, sequence: 1)
            XCTAssertNil(speech.arrived(announcement, notice: notice, isCovered: true))
            XCTAssertEqual(speech.uncovered(notice: notice), notice.message)
            XCTAssertNil(speech.uncovered(notice: notice), "said once")
        }
    }

    func testAnOutcomeGoneBeforeTheCoverClosesIsNotSaid() {
        for notice in [CardsRelayNotice.loading, nil] {
            var speech = CardsRelayOutcomeSpeech()
            let soldOut = CardsRelayAnnouncement(message: CardsRelayNotice.soldOut.message, sequence: 1)
            XCTAssertNil(speech.arrived(soldOut, notice: .soldOut, isCovered: true))
            XCTAssertNil(speech.uncovered(notice: notice))
        }
    }

    func testNoAnnouncementAfterTheScreenIsGone() async {
        let viewModel = makeViewModel()
        viewModel.subscribeToUpdates()
        await waitUntil { self.catalogue.heldCount == 1 }
        viewModel.unsubscribeFromAll()
        catalogue.release(0, with: .failure(CardsRelayError.connectionFailed))
        await settle()
        XCTAssertEqual(announced(viewModel).count, 0)
    }

    func testNetworkBackWhileLoadedStartsNoRead() async {
        let viewModel = await loadedViewModel(mockUrl)
        viewModel.networkStatusDidChange?(.offline)
        viewModel.networkStatusDidChange?(.online)
        await settle()
        XCTAssertEqual(catalogue.callCount, 1)
        XCTAssertEqual(label(viewModel), "loaded")
    }

    func testNetworkBackAfterNoCardIdStartsNoRead() async {
        let viewModel = makeViewModel(sourceId: nil)
        viewModel.subscribeToUpdates()
        await waitUntil { self.label(viewModel) == "loaded" }
        viewModel.networkStatusDidChange?(.offline)
        viewModel.networkStatusDidChange?(.online)
        await settle()
        XCTAssertEqual(catalogue.callCount, 0)
        XCTAssertEqual(loadedOffer(viewModel)?.unavailableReason, .noCardId)
    }

    // MARK: - No read once the screen is gone (T16, ADR-0111)

    func testNoTriggerStartsAReadOrALogLineAfterUnsubscribe() async {
        for trigger in RereadTrigger.allCases {
            catalogue = StubCatalogue()
            let viewModel = await failedViewModel(after: mockUrl)
            viewModel.unsubscribeFromAll()
            let before = catalogue.callCount
            catalogue.reply = .answer(mockUrl)
            let lines = await capturedLines {
                self.fire(trigger, on: viewModel)
                await self.settle()
            }
            XCTAssertEqual(catalogue.callCount, before, "\(trigger): no read after the screen is gone")
            XCTAssertTrue(lines.isEmpty, "\(trigger): no load line after the screen is gone: \(lines)")
            XCTAssertEqual(label(viewModel), "failed", "\(trigger)")
        }
    }

    func testTheSheetClosingWithNoCardIdAfterUnsubscribeWritesNoLineAndKeepsTheState() async {
        let viewModel = makeViewModel(sourceId: nil)
        viewModel.subscribeToUpdates()
        await waitUntil { self.label(viewModel) == "loaded" }
        viewModel.unsubscribeFromAll()
        let lines = await capturedLines {
            viewModel.confirmSheetDidClose()
            await self.settle()
        }
        XCTAssertTrue(lines.isEmpty, "no load line after the screen is gone: \(lines)")
        XCTAssertEqual(label(viewModel), "loaded")
        XCTAssertEqual(loadedOffer(viewModel)?.unavailableReason, .noCardId)
        XCTAssertEqual(catalogue.callCount, 0)
    }

    func testAReadQueuedBeforeUnsubscribeDoesNotStartWhenItsTaskRuns() async {
        let viewModel = await loadedViewModel(mockUrl)
        catalogue.reply = .hold
        let lines = await capturedLines {
            // The test runs on the main actor: the queued task cannot start before the next suspension.
            viewModel.confirmSheetDidClose()
            viewModel.unsubscribeFromAll()
            await self.settle()
        }
        XCTAssertEqual(catalogue.callCount, 1, "the queued read must not start once the screen is gone")
        XCTAssertTrue(lines.isEmpty, "\(lines)")
        XCTAssertEqual(label(viewModel), "loaded")
    }

    func testAfterSubscribingAgainOneTriggerReadsExactlyOnce() async {
        let viewModel = await loadedViewModel(mockUrl)
        viewModel.unsubscribeFromAll()
        catalogue.reply = .answer(mockUrl)
        viewModel.subscribeToUpdates()
        await waitUntil { self.catalogue.callCount == 2 }
        await waitUntil { self.label(viewModel) == "loaded" }
        await settle()
        XCTAssertEqual(catalogue.callCount, 2, "the screen appearing again reads once")
        catalogue.reply = .hold
        viewModel.confirmSheetDidClose()
        await waitUntil { self.catalogue.heldCount == 1 }
        await settle()
        XCTAssertEqual(catalogue.callCount, 3, "one trigger reads exactly once")
    }

    /// T26 (review pass 6, finding 4). Seam: `networkStatusDidChange` is the closure `startNetworkMonitoring()`
    /// fills from `NetworkReachability.shared`, which a unit test cannot set; the tests post statuses straight
    /// into the closure. `subscribeToUpdates()` itself reaches the same closure with the real (undriven) status,
    /// so (a) is exact for any real status: the appearance read is the only read it may start.
    func testSubscribingAgainWhileFailedStartsExactlyOneRead() async {
        let viewModel = await failedViewModel(after: mockUrl)
        XCTAssertEqual(catalogue.callCount, 2)
        catalogue.reply = .hold
        viewModel.subscribeToUpdates()
        await waitUntil { self.catalogue.heldCount >= 1 }
        await settle()
        XCTAssertEqual(catalogue.callCount, 3, "one appearance while failed reads once, not once more for the online status")
    }

    func testOnlineStatusThatDidNotChangeWhileFailedStartsNoRead() async {
        let viewModel = await failedViewModel(after: mockUrl)
        // Settle the previous status on online whatever the real one was; this post may itself be a return.
        viewModel.networkStatusDidChange?(.online)
        await settle()
        await waitUntil { self.label(viewModel) == "failed" }
        let before = catalogue.callCount
        viewModel.networkStatusDidChange?(.online)
        await settle()
        XCTAssertEqual(catalogue.callCount, before, "online after online is not a network return")
        XCTAssertEqual(label(viewModel), "failed")
    }

    func testOfflineThenOnlineWhileFailedStartsExactlyOneRead() async {
        let viewModel = await failedViewModel(after: mockUrl)
        XCTAssertEqual(catalogue.callCount, 2)
        catalogue.reply = .hold
        viewModel.networkStatusDidChange?(.offline)
        viewModel.networkStatusDidChange?(.online)
        await waitUntil { self.catalogue.heldCount == 1 }
        await settle()
        XCTAssertEqual(catalogue.callCount, 3)
        XCTAssertEqual(label(viewModel), "loading")
    }

    func testNetworkGoingOfflineWhileFailedStartsNoRead() async {
        let viewModel = await failedViewModel(after: mockUrl)
        viewModel.networkStatusDidChange?(.offline)
        await settle()
        XCTAssertEqual(catalogue.callCount, 2)
        XCTAssertEqual(label(viewModel), "failed")
    }

    func testTwoTriggersInARowAreTwoGenerationsAndOnlyTheLastAnswerIsApplied() async {
        let viewModel = await loadedViewModel(mockUrl)
        catalogue.reply = .hold
        postForeground()
        await waitUntil { self.catalogue.heldCount == 1 }
        viewModel.confirmSheetDidClose()
        await waitUntil { self.catalogue.heldCount == 2 }
        XCTAssertEqual(catalogue.callCount, 3)

        catalogue.release(1, with: .success(mockNumber))
        await waitUntil { self.outcomeLabel(viewModel) == "orderableFixed" }
        catalogue.release(0, with: .success(disabledCard))
        await settle()
        XCTAssertEqual(outcomeLabel(viewModel), "orderableFixed", "generation 2 landed after generation 3")
        XCTAssertEqual(viewModel.denominations, [10, 25, 50, 100])
    }

    func testAFailureOfAnEarlierReReadLandingAfterTheLatestAnswerIsIgnored() async {
        let viewModel = await loadedViewModel(mockUrl)
        catalogue.reply = .hold
        postForeground()
        await waitUntil { self.catalogue.heldCount == 1 }
        viewModel.confirmSheetDidClose()
        await waitUntil { self.catalogue.heldCount == 2 }

        catalogue.release(1, with: .success(mockNumber))
        await waitUntil { self.outcomeLabel(viewModel) == "orderableFixed" }
        catalogue.release(0, with: .failure(CardsRelayError.connectionFailed))
        await settle()
        XCTAssertEqual(outcomeLabel(viewModel), "orderableFixed")
    }

    func testNothingIsAppliedToAReReadAnswerLandingAfterUnsubscribe() async {
        let viewModel = await loadedViewModel(mockNumber, sourceId: Self.mockNumberId)
        catalogue.reply = .hold
        postForeground()
        await waitUntil { self.catalogue.heldCount == 1 }
        viewModel.unsubscribeFromAll()
        catalogue.release(0, with: .success(disabledCard))
        await settle()
        XCTAssertEqual(label(viewModel), "loading+previous", "the answer of a gone screen was applied")
        XCTAssertEqual(viewModel.denominations, [10, 25, 50, 100])
        XCTAssertFalse(viewModel.canPay)
    }

    func testAFailedReReadIsFailedWithPayOffWhateverWasChosen() async {
        for trigger in RereadTrigger.allCases {
            catalogue = StubCatalogue()
            let viewModel = await loadedViewModel(mockNumber, sourceId: Self.mockNumberId)
            viewModel.updateTotalAmount(25, quantities: [25: 1])
            XCTAssertTrue(viewModel.canPay, "\(trigger)")
            if trigger == .networkBack {
                catalogue.reply = .fail(CardsRelayError.connectionFailed)
                viewModel.subscribeToUpdates()
                await waitUntil { self.label(viewModel) == "failed" }
                catalogue.reply = .fail(CardsRelayError.connectionFailed)
            } else {
                catalogue.reply = .fail(CardsRelayError.connectionFailed)
            }
            fire(trigger, on: viewModel)
            await waitUntil { self.label(viewModel) == "failed" }
            await settle()
            XCTAssertEqual(label(viewModel), "failed", "\(trigger)")
            XCTAssertEqual(failureKind(viewModel), .temporary, "\(trigger)")
            XCTAssertFalse(viewModel.canPay, "\(trigger)")
            XCTAssertThrowsError(try viewModel.beginPurchase(mode: .single, cart: [:]), "\(trigger)")
        }
    }

    func testEveryTriggerShowsPayOffWhileAReReadIsInFlight() async {
        for trigger in RereadTrigger.allCases {
            catalogue = StubCatalogue()
            let viewModel = await loadedViewModel(mockUrl)
            viewModel.input = typed("52.75")
            XCTAssertTrue(viewModel.canPay, "\(trigger)")
            if trigger == .networkBack {
                catalogue.reply = .fail(CardsRelayError.connectionFailed)
                viewModel.subscribeToUpdates()
                await waitUntil { self.label(viewModel) == "failed" }
            }
            catalogue.reply = .hold
            fire(trigger, on: viewModel)
            await waitUntil { self.catalogue.heldCount == 1 }
            // After a failure there is no previous offer to show (screens.md SCR-03: network back → loading).
            let expected = trigger == .networkBack ? "loading" : "loading+previous"
            XCTAssertEqual(label(viewModel), expected, "\(trigger)")
            XCTAssertFalse(viewModel.canPay, "\(trigger) while in flight")
        }
    }

    func testEveryTriggerKeepsPayOffAfterTheReReadFailed() async {
        for trigger in RereadTrigger.allCases {
            catalogue = StubCatalogue()
            let viewModel = await failedViewModel(after: mockUrl)
            viewModel.input = typed("52.75")
            XCTAssertFalse(viewModel.canPay, "\(trigger) before")
            catalogue.reply = .fail(CardsRelayError.connectionFailed)
            fire(trigger, on: viewModel)
            await settle()
            XCTAssertEqual(label(viewModel), "failed", "\(trigger)")
            XCTAssertFalse(viewModel.canPay, "\(trigger) after the failed re-read")
        }
    }

    func testAReReadThatKeepsTheChosenDenominationInStockReAppliesItsSavingsAndPayComesBack() async {
        let viewModel = await loadedViewModel(mockNumber, sourceId: Self.mockNumberId)
        viewModel.updateTotalAmount(25, quantities: [25: 1])
        XCTAssertEqual(viewModel.displaySavingsFraction, dec("0.035"))

        catalogue.reply = .hold
        viewModel.confirmSheetDidClose()
        await waitUntil { self.catalogue.heldCount == 1 }
        XCTAssertFalse(viewModel.canPay)
        XCTAssertEqual(viewModel.applyPrunedCart([25: 1]), [25: 1], "the cart stays while the read is in flight")

        let renewed = fixedMerchant(id: Self.mockNumberId, [fixed("10", stock: 5, bps: 300),
                                                            fixed("25", stock: 2, bps: 500),
                                                            fixed("50", stock: 5, bps: 400)])
        catalogue.release(0, with: .success(renewed))
        await waitUntil { self.label(viewModel) == "loaded" }
        XCTAssertEqual(viewModel.denominations, [10, 25, 50])
        XCTAssertEqual(viewModel.applyPrunedCart([25: 1]), [25: 1])
        XCTAssertEqual(viewModel.amount, 25)
        XCTAssertEqual(viewModel.displaySavingsFraction, dec("0.05"), "the new offer's savings for $25")
        XCTAssertTrue(viewModel.canPay)
    }

    func testAReReadThatSoldOutTheChosenDenominationReturnsTheAmountToZeroAndPayStaysOff() async {
        let viewModel = await loadedViewModel(mockNumber, sourceId: Self.mockNumberId)
        viewModel.updateTotalAmount(25, quantities: [25: 1])
        XCTAssertTrue(viewModel.canPay)

        catalogue.reply = .answer(fixedMerchant(id: Self.mockNumberId, [fixed("10", stock: 5, bps: 300),
                                                                        fixed("25", stock: 0, bps: 350),
                                                                        fixed("50", stock: 5, bps: 400)]))
        postForeground()
        await waitUntil { self.catalogue.callCount == 2 }
        await waitUntil { self.label(viewModel) == "loaded" }
        await settle()
        XCTAssertEqual(viewModel.applyPrunedCart([25: 1]), [:])
        XCTAssertEqual(viewModel.amount, 0)
        XCTAssertEqual(viewModel.denominationInventory[25], 0)
        XCTAssertFalse(viewModel.canPay)
    }

    func testAReReadThatDropsTheChosenDenominationFromTheListReturnsTheAmountToZero() async {
        let viewModel = await loadedViewModel(mockNumber, sourceId: Self.mockNumberId)
        viewModel.updateTotalAmount(25, quantities: [25: 1])
        catalogue.reply = .answer(fixedMerchant(id: Self.mockNumberId, [fixed("10", stock: 5, bps: 300),
                                                                        fixed("50", stock: 5, bps: 400)]))
        viewModel.confirmSheetDidClose()
        await waitUntil { self.catalogue.callCount == 2 }
        await waitUntil { self.label(viewModel) == "loaded" }
        await settle()
        XCTAssertEqual(viewModel.denominations, [10, 50])
        XCTAssertEqual(viewModel.applyPrunedCart([25: 1]), [:])
        XCTAssertEqual(viewModel.amount, 0)
        XCTAssertFalse(viewModel.canPay)
    }

    func testAReReadThatNarrowsTheRangeBelowTheTypedAmountKeepsPayOff() async {
        let viewModel = await loadedViewModel(mockUrl)
        viewModel.input = typed("52.75")
        XCTAssertTrue(viewModel.canPay)
        catalogue.reply = .answer(rangeMerchant(id: Self.mockUrlId, min: "5", max: "40",
                                                bands: [band("5", "40", 200)]))
        postForeground()
        await waitUntil { self.catalogue.callCount == 2 }
        await waitUntil { self.label(viewModel) == "loaded" }
        await settle()
        XCTAssertEqual(viewModel.maximumAmount, 40)
        XCTAssertFalse(viewModel.canPay, "$52.75 is above the new maximum")
    }
}

// MARK: - T7: one payable price (cost line, Confirm snapshot, balance check)

/// AC-07, AC-08, AC-13 and spec §6 QG-2. The wallet's rate is $40 per Dash, so $10.00 is 25_000_000 duffs, $10.05 is
/// 25_125_000, $10.15 is 25_375_000, $24.13 is 60_325_000 and $25.00 is 62_500_000.
extension DashSpendPayViewModelCardsRelayTests {
    /// Puts the $40 rate where the funds check reads it, and takes it away when the test ends.
    private func installRate(_ usd: Decimal) {
        _ = CurrencyExchanger.shared
        RatesProviderFactory.base.updateHandler?([RateObject(code: "USD", name: "USD", price: usd)])
        addTeardownBlock { RatesProviderFactory.base.updateHandler?([]) }
    }

    /// A wallet whose gate, after the fee reserve it keeps, accepts `duffs` and not one duff more.
    private func fundedViewModel(_ merchant: CardsRelayMerchant,
                                 accepting duffs: UInt64) async -> DashSpendPayViewModel {
        installRate(40)
        let reserve = walletState.feeAwareMaxSendableAndReserve().reserve
        walletState.applyBalanceOnMainActor(WalletBalance(confirmed: duffs + reserve))
        return await loadedViewModel(merchant, sourceId: merchant.id)
    }

    private var premiumCard: CardsRelayMerchant {
        rangeMerchant(id: "mock-premium", min: "10", max: "100", bands: [band("10", "100", -150)], lowest: -150)
    }

    private var zeroSavingsCard: CardsRelayMerchant {
        rangeMerchant(id: "mock-zero", min: "5", max: "200", bands: [band("5", "200", 0)], lowest: 0)
    }

    /// $25.00 at 3.5%: 24.125 exactly, which CardsRelay rounds half a cent up to $24.13.
    private var halfCentCard: CardsRelayMerchant {
        rangeMerchant(id: "mock-half-cent", min: "5", max: "200", bands: [band("5", "200", 350)], lowest: 350)
    }

    private func openedSnapshot(_ viewModel: DashSpendPayViewModel) throws -> GiftCardPurchaseSnapshot {
        try viewModel.beginPurchase(mode: .single, cart: [:])
        guard case .confirm(let snapshot)? = viewModel.purchaseSheet else {
            XCTFail("the Confirm sheet did not open")
            throw ConfirmSheetNotOpen()
        }
        return snapshot
    }

    // MARK: AC-07

    func testAC07PremiumCostLineReadsAPremiumAndNeverADiscount() async {
        let viewModel = await fundedViewModel(premiumCard, accepting: 100_000_000)
        viewModel.input = typed("10")
        XCTAssertEqual(viewModel.payablePrice, dec("10.15"))
        XCTAssertEqual(viewModel.costMessage, "You are buying a $10.00 gift card for $10.15 (1.5% premium)")
        XCTAssertFalse(viewModel.costMessage.contains("discount"))
        XCTAssertTrue(viewModel.readsAsPremium(Decimal(string: "-0.015") ?? 0))
        XCTAssertTrue(viewModel.showCost)
        XCTAssertTrue(viewModel.canPay)
    }

    func testAC07PremiumConfirmSnapshotCarriesThePremiumPrice() async throws {
        let viewModel = await fundedViewModel(premiumCard, accepting: 100_000_000)
        viewModel.input = typed("10")
        let snapshot = try openedSnapshot(viewModel)
        XCTAssertEqual(snapshot.price, 10, "the face value is unchanged")
        XCTAssertEqual(snapshot.approval.fiatAmount, dec("10.15"))
        XCTAssertEqual(snapshot.approval.amount, 25_375_000, "$10.15 at $40 per Dash")
    }

    // MARK: AC-08

    func testAC08ZeroSavingsReadsZeroPercentDiscountAtFaceValue() async throws {
        let viewModel = await fundedViewModel(zeroSavingsCard, accepting: 100_000_000)
        viewModel.input = typed("10")
        XCTAssertEqual(viewModel.payablePrice, 10)
        XCTAssertEqual(viewModel.costMessage, "You are buying a $10.00 gift card for $10.00 (0% discount)")
        let snapshot = try openedSnapshot(viewModel)
        XCTAssertEqual(snapshot.approval.fiatAmount, 10)
    }

    func testAC08PriceIsRoundedHalfACentUpAndShownWithTheUpToTwoDecimalsPercentage() async {
        let viewModel = await fundedViewModel(halfCentCard, accepting: 100_000_000)
        viewModel.input = typed("25")
        XCTAssertEqual(viewModel.payablePrice, dec("24.13"), "24.125 rounds up, not to the even 24.12")
        XCTAssertEqual(viewModel.costMessage, "You are buying a $25.00 gift card for $24.13 (3.5% discount)")
    }

    // MARK: AC-13

    /// AC-13's network, sync and confirming-funds legs give the outcome they gave before; for CardsRelay the funds
    /// leg counts the price (`requestedDashDuffs`).
    /// - Network: `NWPathMonitor` cannot be driven from a unit test; `testPayIsOffOnALoadedOfferWhileAnErrorIsSetAndBackWhenItClears`
    ///   covers only that `canPay` reads `error`.
    /// - Sync: driven through `DWGlobalOptions.initialRestoreSyncGate` and `SyncingActivityMonitor.shared.state`.
    /// - Confirming funds (`.fundsStillConfirming`): NOT drivable here. The verdict needs `pooledSpendableDuffs`
    ///   (`private(set)`, filled by an SDK read) and `SendPoolConfirmationSnapshot` (read from the live wallet
    ///   manager); with no wallet bound the first is nil and the verdict is always `.insufficient`. What is pinned
    ///   instead: with the pooled figure unknown, unconfirmed coins never turn the refusal into "confirming", and
    ///   the gate still counts the confirmed coins against the price.

    func testAC13PremiumRefusesWhenSpendableCoversTheFaceValueButNotThePrice() async {
        // A gate of 25_200_000 duffs is $10.08: more than $10.05 and than the $10 face value, less than $10.15.
        let viewModel = await fundedViewModel(premiumCard, accepting: 25_200_000)
        viewModel.input = typed("10")
        XCTAssertEqual(viewModel.error as? SendAmountError, .insufficientFunds)
        XCTAssertFalse(viewModel.canPay)
    }

    func testAC13PremiumIsAcceptedWhenSpendableCoversThePrice() async {
        let viewModel = await fundedViewModel(premiumCard, accepting: 26_000_000)
        viewModel.input = typed("10")
        XCTAssertNil(viewModel.error)
        XCTAssertTrue(viewModel.canPay)
    }

    func testAC13ARefusedPremiumDoesNotOpenTheConfirmSheet() async {
        let viewModel = await fundedViewModel(premiumCard, accepting: 25_200_000)
        viewModel.input = typed("10")
        XCTAssertThrowsError(try viewModel.beginPurchase(mode: .single, cart: [:]))
        XCTAssertNil(viewModel.purchaseSheet)
    }

    func testAC13UnconfirmedCoinsDoNotCoverThePriceWhileThePooledFigureIsUnknown() async {
        installRate(40)
        let reserve = walletState.feeAwareMaxSendableAndReserve().reserve
        // Confirmed 25_200_000 covers the face value (25_000_000) and not the price (25_375_000); the
        // unconfirmed coins would cover the price once confirmed.
        walletState.applyBalanceOnMainActor(WalletBalance(confirmed: 25_200_000 + reserve, unconfirmed: 10_000_000))
        let viewModel = await loadedViewModel(premiumCard, sourceId: premiumCard.id)
        viewModel.input = typed("10")
        XCTAssertEqual(viewModel.error as? SendAmountError, .insufficientFunds)
        XCTAssertFalse(viewModel.canPay)

        // Confirmed coins that cover the price: no error.
        walletState.applyBalanceOnMainActor(WalletBalance(confirmed: 25_400_000 + reserve, unconfirmed: 10_000_000))
        viewModel.checkAmountForErrors()
        XCTAssertNil(viewModel.error)
        XCTAssertTrue(viewModel.canPay)
    }

    func testAC13WhileTheWalletIsSyncingARangeAmountRefusesWithTheSyncingNoticeAndPayIsOff() async {
        let options = DWGlobalOptions.sharedInstance()
        let monitor = SyncingActivityMonitor.shared
        let previousGate = options.initialRestoreSyncGate
        let previousState = monitor.state
        addTeardownBlock {
            options.initialRestoreSyncGate = previousGate
            monitor.state = previousState
        }
        let viewModel = await fundedViewModel(premiumCard, accepting: 26_000_000)
        viewModel.input = typed("10")
        XCTAssertTrue(viewModel.canPay)

        options.initialRestoreSyncGate = .everyNetwork
        monitor.state = .syncing
        viewModel.checkAmountForErrors()
        XCTAssertEqual(viewModel.error as? SendAmountError, .syncingChain)
        XCTAssertFalse(viewModel.canPay)

        options.initialRestoreSyncGate = .disarmed
        viewModel.checkAmountForErrors()
        XCTAssertNil(viewModel.error)
        XCTAssertTrue(viewModel.canPay)
    }

    // MARK: Spec §6 QG-2

    /// The cost line, the Confirm snapshot and the balance check count one price: $24.13, not the $25.00 face value.
    func testQG2CostLineSnapshotAndBalanceCheckReadTheSameCardsRelayPrice() async throws {
        // A gate of 61_000_000 duffs covers $24.13 (60_325_000) and not the $25.00 face value (62_500_000).
        let viewModel = await fundedViewModel(halfCentCard, accepting: 61_000_000)
        viewModel.input = typed("25")
        let price = try XCTUnwrap(viewModel.payablePrice)
        XCTAssertEqual(price, dec("24.13"))
        XCTAssertTrue(viewModel.costMessage.contains("for $24.13 ("), viewModel.costMessage)
        XCTAssertNil(viewModel.error, "the balance check counts the price, so it passes")
        XCTAssertTrue(viewModel.canPay)
        let snapshot = try openedSnapshot(viewModel)
        XCTAssertEqual(snapshot.approval.fiatAmount, price)
        XCTAssertEqual(snapshot.approval.amount, 60_325_000)

        // A gate of 60_000_000 duffs is below the price: the same price refuses.
        let poorer = await fundedViewModel(halfCentCard, accepting: 60_000_000)
        poorer.input = typed("25")
        XCTAssertEqual(poorer.error as? SendAmountError, .insufficientFunds)
        XCTAssertFalse(poorer.canPay)
    }

    // MARK: Edge cases

    func testAnAmountThatCannotBeChosenHasNoPriceNoCostLineAndPayIsOff() async {
        let viewModel = await fundedViewModel(mockUrl, accepting: 100_000_000)
        viewModel.input = typed("4.99")
        XCTAssertNil(viewModel.payablePrice)
        XCTAssertFalse(viewModel.showCost)
        XCTAssertFalse(viewModel.canPay)
    }

    func testBeforeTheAnswerThereIsNoPayablePrice() async {
        installRate(40)
        let viewModel = makeViewModel()
        viewModel.subscribeToUpdates()
        await waitUntil { self.catalogue.heldCount == 1 }
        XCTAssertNil(viewModel.payablePrice)
        XCTAssertFalse(viewModel.showCost)
        XCTAssertFalse(viewModel.canPay)
    }

    // MARK: T22, no cost line without a price (one property for the fixed panel and the range screen)

    func testTheFixedPanelShowsItsCostLineForAPricedCartOnly() async {
        let viewModel = await fundedViewModel(mockNumber, accepting: 100_000_000)
        XCTAssertFalse(viewModel.showsCostLine(cart: [:]), "empty cart")
        viewModel.updateTotalAmount(25, quantities: [25: 1])
        XCTAssertNotNil(viewModel.payablePrice)
        XCTAssertTrue(viewModel.showsCostLine(cart: [25: 1]), "a priced cart")
        viewModel.updateTotalAmount(0, quantities: [:])
        XCTAssertFalse(viewModel.showsCostLine(cart: [:]), "cart emptied again")
        viewModel.updateTotalAmount(25, quantities: [25: 1])
        viewModel.error = DashSpendError.networkError
        XCTAssertFalse(viewModel.showsCostLine(cart: [25: 1]), "an error hides the line")
    }

    /// The backstop: a cart entry the offer no longer prices (here a sold-out $50 still on screen) has a non-empty
    /// cart and no error, which is what the panel read before; with no `payablePrice` the line must stay off, so
    /// `costMessage` never falls back to the face value.
    func testTheFixedPanelShowsNoCostLineForACartEntryWithoutAPrice() async {
        let merchant = fixedMerchant(id: Self.mockNumberId, [fixed("10", stock: 5, bps: 300), fixed("25", stock: 5),
                                                             fixed("50", stock: 0)])
        let viewModel = await loadedViewModel(merchant, sourceId: Self.mockNumberId)
        viewModel.updateTotalAmount(50, quantities: [50: 1])
        XCTAssertNil(viewModel.error)
        XCTAssertNil(viewModel.payablePrice)
        XCTAssertFalse(viewModel.canPay)
        XCTAssertFalse(viewModel.showsCostLine(cart: [50: 1]))
    }

    func testTheFixedPanelShowsNoCostLineWhileTheFirstReadIsInFlight() async {
        catalogue.reply = .hold
        let viewModel = makeViewModel(sourceId: Self.mockNumberId)
        viewModel.subscribeToUpdates()
        await waitUntil { self.catalogue.heldCount == 1 }
        viewModel.updateTotalAmount(25, quantities: [25: 1])
        XCTAssertNil(viewModel.payablePrice)
        XCTAssertFalse(viewModel.showsCostLine(cart: [25: 1]))
    }

    func testTheRangeScreenShowsItsCostLineForAPricedAmountOnly() async {
        let viewModel = await fundedViewModel(mockUrl, accepting: 1_000_000_000_000)
        viewModel.input = typed("52.75")
        XCTAssertTrue(viewModel.showCost)
        XCTAssertTrue(viewModel.showsCostLine(cart: nil), "as showCost")
        viewModel.input = typed("4.99")
        XCTAssertFalse(viewModel.showsCostLine(cart: nil), "below the minimum")
    }

    func testAFixedPanelPricedAmountStillShowsItsCostLineAfterARefreshKeepsThePreviousOffer() async {
        let viewModel = await loadedViewModel(mockNumber, sourceId: Self.mockNumberId)
        viewModel.updateTotalAmount(25, quantities: [25: 1])
        catalogue.reply = .hold
        viewModel.subscribeToUpdates()
        await waitUntil { self.label(viewModel) == "loading+previous" }
        XCTAssertNotNil(viewModel.payablePrice, "the previous offer still prices the choice")
        XCTAssertTrue(viewModel.showsCostLine(cart: [25: 1]))
    }

    /// T24: a range card with a typed $25 that a re-read turns fixed (with $25 choosable) leaves `amount` at 25 and
    /// the cart empty; the fixed panel shows a cost line for a cart on screen only.
    func testAReReadThatTurnsARangeCardFixedShowsNoCostLineForAnEmptyCart() async {
        let viewModel = await fundedViewModel(mockUrl, accepting: 1_000_000_000_000)
        viewModel.input = typed("25")
        XCTAssertEqual(viewModel.amount, 25)
        XCTAssertFalse(viewModel.isFixedDenomination)

        catalogue.reply = .answer(fixedMerchant(id: Self.mockUrlId, [fixed("10", stock: 5, bps: 300),
                                                                     fixed("25", stock: 5, bps: 350),
                                                                     fixed("50", stock: 5, bps: 400)]))
        postForeground()
        await waitUntil { self.catalogue.callCount == 2 }
        await waitUntil { self.label(viewModel) == "loaded" && viewModel.isFixedDenomination }
        await settle()
        XCTAssertTrue(viewModel.isFixedDenomination, "the re-read turned the card fixed")
        XCTAssertEqual(viewModel.amount, 0, "AC-11: the typed range amount is not a choice of the fixed card")
        XCTAssertEqual(viewModel.input, "0")
        XCTAssertNil(viewModel.error)
        XCTAssertFalse(viewModel.showsCostLine(cart: [:]), "no cart on screen")
        viewModel.updateTotalAmount(25, quantities: [25: 1])
        XCTAssertTrue(viewModel.showsCostLine(cart: [25: 1]), "a priced cart chosen on the fixed card")
    }

    /// Confirmation pass: with a balance below the typed amount, a re-read that turns the range card fixed leaves no
    /// funds error over the empty cart: the typed amount went back to $0 with the type change.
    func testAReReadThatTurnsARangeCardFixedLeavesNoFundsErrorForTheTypedAmount() async {
        let viewModel = await fundedViewModel(mockUrl, accepting: 1_000_000)
        viewModel.input = typed("25")
        XCTAssertNotNil(viewModel.error, "the typed $25 is above the balance")

        catalogue.reply = .answer(fixedMerchant(id: Self.mockUrlId, [fixed("10", stock: 5, bps: 300),
                                                                     fixed("25", stock: 5, bps: 350)]))
        postForeground()
        await waitUntil { self.label(viewModel) == "loaded" && viewModel.isFixedDenomination }
        await settle()
        XCTAssertEqual(viewModel.amount, 0)
        XCTAssertNil(viewModel.error, "no funds error over an empty cart")
        XCTAssertFalse(viewModel.canPay)
    }

    /// A re-read that keeps the range type keeps the typed amount (AC-11: a typed range amount stays).
    func testAReReadThatKeepsTheRangeTypeKeepsTheTypedAmount() async {
        let viewModel = await fundedViewModel(mockUrl, accepting: 1_000_000_000_000)
        viewModel.input = typed("52.75")
        postForeground()
        await waitUntil { self.catalogue.callCount == 2 }
        await waitUntil { self.label(viewModel) == "loaded" }
        await settle()
        XCTAssertEqual(viewModel.amount, dec("52.75"))
        XCTAssertTrue(viewModel.canPay)
    }

    func testAFixedDenominationIsPricedFromItsOwnSavings() async {
        let viewModel = await fundedViewModel(mockNumber, accepting: 100_000_000)
        viewModel.updateTotalAmount(25, quantities: [25: 1])
        XCTAssertEqual(viewModel.payablePrice, dec("24.13"), "$25 at 3.5%")
        XCTAssertEqual(viewModel.costMessage, "You are buying a $25.00 gift card for $24.13 (3.5% discount)")
    }
}

// MARK: - Screen states (T9)

/// AC-10, AC-11: what the CardsRelay body shows instead of the list, its message, and the cart the screen keeps when
/// a new offer lands. The screen only renders these.
extension DashSpendPayViewModelCardsRelayTests {
    private func noticeLabel(_ viewModel: DashSpendPayViewModel) -> String {
        guard let notice = viewModel.cardsRelayNotice else { return "nil" }
        switch notice {
        case .loading: return "loading"
        case .couldNotLoad: return "couldNotLoad"
        case .unavailable: return "unavailable"
        case .soldOut: return "soldOut"
        }
    }

    /// $25 chosen in the one-card cart, as the screen reports it.
    private func choose25(on viewModel: DashSpendPayViewModel) {
        viewModel.updateTotalAmount(25, quantities: [25: 1])
    }

    // MARK: Notice per load state

    func testNoticeIsLoadingWithNoOfferYetAndNothingElse() async {
        catalogue.reply = .hold
        let viewModel = makeViewModel()
        viewModel.subscribeToUpdates()
        await waitUntil { self.catalogue.heldCount == 1 }
        XCTAssertEqual(noticeLabel(viewModel), "loading")
        XCTAssertFalse(viewModel.canPay)
    }

    func testNoticeIsNilForALoadedOrderableOfferFixedAndRange() async {
        let fixedModel = await loadedViewModel(mockNumber, sourceId: Self.mockNumberId)
        XCTAssertEqual(noticeLabel(fixedModel), "nil")
        let rangeModel = await loadedViewModel(mockUrl)
        XCTAssertEqual(noticeLabel(rangeModel), "nil")
    }

    func testNoticeIsCouldNotLoadWhenTheReadFailed() async {
        catalogue.reply = .fail(CardsRelayError.connectionFailed)
        let viewModel = makeViewModel()
        viewModel.subscribeToUpdates()
        await waitUntil { self.label(viewModel) == "failed" }
        XCTAssertEqual(noticeLabel(viewModel), "couldNotLoad")
        XCTAssertFalse(viewModel.canPay)
    }

    func testNoticeIsUnavailableForADisabledUnknownTypeInvalidRangeAndNoCardId() async throws {
        let disabled = await loadedViewModel(disabledCard)
        XCTAssertEqual(noticeLabel(disabled), "unavailable")
        let unknown = await loadedViewModel(try unknownTypeCard)
        XCTAssertEqual(noticeLabel(unknown), "unavailable")
        let invalid = await loadedViewModel(invalidRangeCard)
        XCTAssertEqual(noticeLabel(invalid), "unavailable")

        let noCard = makeViewModel(sourceId: nil)
        noCard.subscribeToUpdates()
        await waitUntil { self.label(noCard) == "loaded" }
        XCTAssertEqual(outcomeLabel(noCard), "unavailable")
        XCTAssertEqual(noticeLabel(noCard), "unavailable")
    }

    func testNoticeIsSoldOutForAFixedCardWithNothingInStock() async {
        let viewModel = await loadedViewModel(soldOutFixed)
        XCTAssertEqual(noticeLabel(viewModel), "soldOut")
        XCTAssertFalse(viewModel.canPay)
    }

    func testNoticeIsNilWhileAReReadIsInFlightWithAPreviousOrderableOffer() async {
        let viewModel = await loadedViewModel(mockNumber, sourceId: Self.mockNumberId)
        catalogue.reply = .hold
        viewModel.confirmSheetDidClose()
        await waitUntil { self.catalogue.heldCount == 1 }
        XCTAssertEqual(label(viewModel), "loading+previous")
        XCTAssertEqual(noticeLabel(viewModel), "nil")
    }

    func testNoticeIsCouldNotLoadOnAFailedReReadWhateverWasChosen() async {
        let viewModel = await loadedViewModel(mockNumber, sourceId: Self.mockNumberId)
        choose25(on: viewModel)
        catalogue.reply = .fail(CardsRelayError.connectionFailed)
        viewModel.confirmSheetDidClose()
        await waitUntil { self.label(viewModel) == "failed" }
        XCTAssertEqual(noticeLabel(viewModel), "couldNotLoad")
        XCTAssertFalse(viewModel.canPay)
    }

    func testCTXAndPiggyCardsNeverHaveANotice() async {
        let ctx = makeViewModel(provider: .ctx, sourceId: nil)
        ctx.subscribeToUpdates()
        await settle()
        XCTAssertNil(ctx.cardsRelayNotice)
        #if PIGGYCARDS_ENABLED
        let piggy = makeViewModel(provider: .piggyCards, sourceId: nil)
        piggy.subscribeToUpdates()
        await settle()
        XCTAssertNil(piggy.cardsRelayNotice)
        #endif
    }

    // MARK: Messages (screens.md SCR-03)

    func testEachNoticeCarriesItsExactMessage() {
        XCTAssertEqual(CardsRelayNotice.loading.message, "Loading gift card options...")
        XCTAssertEqual(CardsRelayNotice.couldNotLoad.message, "Unable to load merchant details. Please try again.")
        XCTAssertEqual(CardsRelayNotice.unavailable.message,
                       "This merchant is currently unavailable. Please try again later or choose a different "
                           + "merchant.")
        XCTAssertEqual(CardsRelayNotice.soldOut.message,
                       "This gift card is sold out. Please try again later or choose a different merchant.")
    }

    func testUnavailableMessageIsTheExistingMerchantUnavailableText() {
        XCTAssertEqual(CardsRelayNotice.unavailable.message, DashSpendError.merchantUnavailable.errorDescription)
    }

    // MARK: Edge cases: the notice stays, Pay stays off

    func testANetworkOrBalanceChangeKeepsTheNoticeAndPayOff() async throws {
        let wanted: [(Refusal, String)] = [(.disabled, "unavailable"), (.soldOut, "soldOut"),
                                           (.readFailed, "couldNotLoad")]
        for (refusal, expected) in wanted {
            let viewModel = try await self.viewModel(in: refusal)
            XCTAssertEqual(noticeLabel(viewModel), expected, "\(refusal) before")
            viewModel.networkStatusDidChange?(.offline)
            walletState.applyBalanceOnMainActor(WalletBalance(confirmed: 5_000_000_000_000))
            await settle()
            if refusal != .readFailed { XCTAssertEqual(noticeLabel(viewModel), expected, "\(refusal) after") }
            XCTAssertFalse(viewModel.canPay, "\(refusal) after")
        }
    }

    // MARK: Cart pruning (AC-11)

    func testApplyPrunedCartKeepsTheAmountWhenTheReReadKeepsTwentyFive() async {
        let viewModel = await loadedViewModel(mockNumber, sourceId: Self.mockNumberId)
        choose25(on: viewModel)
        XCTAssertEqual(viewModel.applyPrunedCart([25: 1]), [25: 1])
        XCTAssertEqual(viewModel.amount, 25)
    }

    func testApplyPrunedCartReturnsAnEmptyCartAndZeroAmountWhenTwentyFiveSoldOut() async {
        let viewModel = await loadedViewModel(mockNumber, sourceId: Self.mockNumberId)
        choose25(on: viewModel)
        catalogue.reply = .answer(fixedMerchant(id: Self.mockNumberId, [fixed("10", stock: 5, bps: 300),
                                                                        fixed("25", stock: 0, bps: 350)]))
        viewModel.confirmSheetDidClose()
        await waitUntil { self.catalogue.callCount == 2 }
        await waitUntil { self.label(viewModel) == "loaded" }
        XCTAssertEqual(viewModel.applyPrunedCart([25: 1]), [:])
        XCTAssertEqual(viewModel.amount, 0)
    }

    func testApplyPrunedCartLeavesCTXAndPiggyCardsCartAndAmountUntouched() {
        for provider in [GiftCardProvider.ctx, GiftCardProvider.piggyCards] {
            let viewModel = makeViewModel(provider: provider, sourceId: "source")
            viewModel.updateTotalAmount(25, quantities: [25: 1])
            XCTAssertEqual(viewModel.applyPrunedCart([25: 1]), [25: 1], "\(provider)")
            XCTAssertEqual(viewModel.amount, 25, "\(provider)")
        }
    }

    func testPrunedCartKeepsTheCartAsIsWhileAReReadIsInFlight() async {
        let viewModel = await loadedViewModel(mockNumber, sourceId: Self.mockNumberId)
        catalogue.reply = .hold
        viewModel.confirmSheetDidClose()
        await waitUntil { self.catalogue.heldCount == 1 }
        XCTAssertEqual(viewModel.prunedCart([25: 1]), [25: 1])
    }

    func testPrunedCartKeepsTheChoiceOnAFailedReadAndIsEmptyOnEveryNonOrderableOffer() async throws {
        let failed = try await viewModel(in: .readFailed)
        XCTAssertEqual(failed.prunedCart([25: 1]), [25: 1], "no loaded offer: the choice is not touched")
        let failedAfterLoad = await failedViewModel(after: mockNumber)
        XCTAssertEqual(failedAfterLoad.prunedCart([25: 1]), [25: 1])
        let unavailable = await loadedViewModel(disabledCard)
        XCTAssertEqual(unavailable.prunedCart([25: 1]), [:])
        let soldOut = await loadedViewModel(soldOutFixed)
        XCTAssertEqual(soldOut.prunedCart([25: 1]), [:])
    }

    func testPrunedCartDropsASoldOutDenominationAndKeepsAnInStockOne() async {
        let viewModel = await loadedViewModel(mockNumber, sourceId: Self.mockNumberId)
        XCTAssertEqual(viewModel.prunedCart([25: 1]), [25: 1])
        XCTAssertEqual(viewModel.prunedCart([25: 1, 999: 1]), [25: 1])
    }

    func testReReadInFlightWithTwentyFiveChosenKeepsItsAmountAndPriceAndPayIsOff() async {
        let viewModel = await loadedViewModel(mockNumber, sourceId: Self.mockNumberId)
        choose25(on: viewModel)
        XCTAssertTrue(viewModel.canPay)
        catalogue.reply = .hold
        viewModel.confirmSheetDidClose()
        await waitUntil { self.catalogue.heldCount == 1 }
        _ = viewModel.applyPrunedCart([25: 1])
        XCTAssertNil(viewModel.cardsRelayNotice)
        XCTAssertEqual(viewModel.amount, 25)
        XCTAssertEqual(viewModel.payablePrice, dec("24.13"), "the previous offer still prices the choice")
        XCTAssertFalse(viewModel.canPay)
    }

    func testReReadThatSoldOutTwentyFiveEmptiesTheCartAndReturnsTheAmountToZero() async {
        let viewModel = await loadedViewModel(mockNumber, sourceId: Self.mockNumberId)
        choose25(on: viewModel)
        catalogue.reply = .answer(fixedMerchant(id: Self.mockNumberId, [fixed("10", stock: 5, bps: 300),
                                                                        fixed("25", stock: 0, bps: 350)]))
        viewModel.confirmSheetDidClose()
        await waitUntil { self.catalogue.callCount == 2 }
        await waitUntil { self.label(viewModel) == "loaded" }
        XCTAssertEqual(viewModel.prunedCart([25: 1]), [:])
        _ = viewModel.applyPrunedCart([25: 1])
        XCTAssertEqual(viewModel.amount, 0)
        XCTAssertNil(viewModel.cardsRelayNotice, "the card itself is still orderable")
        XCTAssertFalse(viewModel.canPay)
    }

    func testReReadThatKeepsTwentyFiveInStockKeepsItWithTheCurrentSavingsAndPrice() async {
        let viewModel = await loadedViewModel(mockNumber, sourceId: Self.mockNumberId)
        choose25(on: viewModel)
        catalogue.reply = .answer(fixedMerchant(id: Self.mockNumberId, [fixed("10", stock: 5, bps: 300),
                                                                        fixed("25", stock: 2, bps: 500)]))
        viewModel.confirmSheetDidClose()
        await waitUntil { self.catalogue.callCount == 2 }
        await waitUntil { self.label(viewModel) == "loaded" }
        _ = viewModel.applyPrunedCart([25: 1])
        XCTAssertEqual(viewModel.amount, 25)
        XCTAssertEqual(viewModel.displaySavingsFraction, dec("0.05"), "the new offer's savings")
        XCTAssertEqual(viewModel.payablePrice, dec("23.75"))
        XCTAssertTrue(viewModel.canPay)
    }

    /// $25 chosen, then the read fails: the choice stays, Pay is off. Returns the view model in that state.
    private func failedWithTwentyFiveChosen() async -> DashSpendPayViewModel {
        let viewModel = await loadedViewModel(mockNumber, sourceId: Self.mockNumberId)
        choose25(on: viewModel)
        catalogue.reply = .fail(CardsRelayError.connectionFailed)
        viewModel.confirmSheetDidClose()
        await waitUntil { self.label(viewModel) == "failed" }
        return viewModel
    }

    func testReReadThatFailsWithTwentyFiveChosenKeepsTheChoiceAndPayIsOff() async {
        let viewModel = await failedWithTwentyFiveChosen()
        XCTAssertEqual(viewModel.prunedCart([25: 1]), [25: 1])
        _ = viewModel.applyPrunedCart([25: 1])
        XCTAssertEqual(viewModel.amount, 25)
        XCTAssertEqual(noticeLabel(viewModel), "couldNotLoad")
        XCTAssertFalse(viewModel.canPay)
    }

    func testTheReadAfterAFailureShowsLoadingKeepsTheChoiceAndPricesNothing() async {
        let viewModel = await failedWithTwentyFiveChosen()
        catalogue.reply = .hold
        networkReturns(on: viewModel)
        await waitUntil { self.catalogue.heldCount == 1 }
        XCTAssertEqual(label(viewModel), "loading", "no list from an offer older than the failure")
        XCTAssertEqual(noticeLabel(viewModel), "loading")
        XCTAssertEqual(viewModel.prunedCart([25: 1]), [25: 1])
        XCTAssertNil(viewModel.payablePrice, "nothing is priced from the stale offer")
        XCTAssertFalse(viewModel.canPay)
    }

    func testAfterTheNetworkReturnsAChoiceStillInStockComesBackAndPayIsOn() async {
        let viewModel = await failedWithTwentyFiveChosen()
        catalogue.reply = .answer(fixedMerchant(id: Self.mockNumberId, [fixed("10", stock: 5, bps: 300),
                                                                        fixed("25", stock: 2, bps: 500)]))
        networkReturns(on: viewModel)
        await waitUntil { self.label(viewModel) == "loaded" }
        XCTAssertEqual(viewModel.prunedCart([25: 1]), [25: 1])
        _ = viewModel.applyPrunedCart([25: 1])
        XCTAssertEqual(viewModel.amount, 25)
        XCTAssertEqual(viewModel.payablePrice, dec("23.75"))
        XCTAssertTrue(viewModel.canPay)
    }

    func testAfterTheNetworkReturnsAChoiceSoldOutIsPrunedToNothing() async {
        let viewModel = await failedWithTwentyFiveChosen()
        catalogue.reply = .answer(fixedMerchant(id: Self.mockNumberId, [fixed("10", stock: 5, bps: 300),
                                                                        fixed("25", stock: 0, bps: 350)]))
        networkReturns(on: viewModel)
        await waitUntil { self.label(viewModel) == "loaded" }
        XCTAssertEqual(viewModel.prunedCart([25: 1]), [:])
        _ = viewModel.applyPrunedCart([25: 1])
        XCTAssertEqual(viewModel.amount, 0)
        XCTAssertFalse(viewModel.canPay)
    }

    func testATypedRangeAmountIsKeptAcrossAFailedReadAndPricedAgainOnTheNextLoad() async {
        let viewModel = await loadedViewModel(mockUrl)
        viewModel.input = typed("52.75")
        XCTAssertEqual(viewModel.displaySavingsFraction, dec("0.02"))
        catalogue.reply = .fail(CardsRelayError.connectionFailed)
        viewModel.confirmSheetDidClose()
        await waitUntil { self.label(viewModel) == "failed" }
        XCTAssertEqual(viewModel.input, typed("52.75"))
        XCTAssertEqual(viewModel.amount, dec("52.75"))
        XCTAssertFalse(viewModel.canPay)

        catalogue.reply = .hold
        networkReturns(on: viewModel)
        await waitUntil { self.catalogue.heldCount == 1 }
        XCTAssertEqual(label(viewModel), "loading")
        XCTAssertEqual(noticeLabel(viewModel), "loading")
        XCTAssertEqual(viewModel.amount, dec("52.75"))
        XCTAssertNil(viewModel.payablePrice)
        XCTAssertEqual(viewModel.displaySavingsFraction, 0, "nothing is priced while no offer is loaded")
        XCTAssertFalse(viewModel.canPay)

        catalogue.release(0, with: .success(rangeMerchant(id: Self.mockUrlId, min: "5", max: "200",
                                                          bands: [band("5", "99.99", 300), band("100", "200", 450)])))
        await waitUntil { self.label(viewModel) == "loaded" }
        XCTAssertEqual(viewModel.amount, dec("52.75"))
        XCTAssertEqual(viewModel.displaySavingsFraction, dec("0.03"), "the new offer's band")
        XCTAssertTrue(viewModel.canPay)
    }
}

// MARK: - One card and the Confirm refusal (T12)

extension DashSpendPayViewModelCardsRelayTests {
    /// 10 DASH, $400 at $40: every amount in these tests fits, so only the one-card rule can refuse.
    private static let tenDash: UInt64 = 1_000_000_000

    /// Mock Number with $25 and $50 in stock: a cart of two $25 cards adds up to a choosable $50.
    private var twoInStock: CardsRelayMerchant {
        fixedMerchant(id: "mock-two", [fixed("25", stock: 5, bps: 350), fixed("50", stock: 5, bps: 400)])
    }

    func testAC09AFixedCardOpensASnapshotOfOneCard() async throws {
        let viewModel = await fundedViewModel(twoInStock, accepting: Self.tenDash)
        try viewModel.beginPurchase(mode: .multiple, cart: [25: 1])
        guard case .confirm(let snapshot)? = viewModel.purchaseSheet else {
            return XCTFail("the Confirm sheet did not open")
        }
        XCTAssertEqual(snapshot.quantities, [25: 1])
    }

    func testAC09ARangeCardOpensASnapshotOfOneAmount() async throws {
        let viewModel = await fundedViewModel(halfCentCard, accepting: Self.tenDash)
        viewModel.input = typed("30")
        let snapshot = try openedSnapshot(viewModel)
        XCTAssertEqual(snapshot.price, 30)
        XCTAssertTrue(snapshot.quantities.isEmpty)
    }

    /// A cart of two cards that adds up to a choosable denomination is still refused: one card per order.
    func testAC09ACartOfTwoCardsIsRefusedEvenWhenItsTotalIsADenomination() async {
        let viewModel = await fundedViewModel(twoInStock, accepting: Self.tenDash)
        viewModel.updateTotalAmount(50, quantities: [25: 2])
        XCTAssertNil(viewModel.error, "the funds check accepts $50")
        XCTAssertThrowsError(try viewModel.beginPurchase(mode: .multiple, cart: [25: 2]))
        XCTAssertNil(viewModel.purchaseSheet)
        XCTAssertThrowsError(try viewModel.beginPurchase(price: 50, quantities: [25: 2]))
        XCTAssertNil(viewModel.purchaseSheet)
    }

    func testAC12ConfirmOnAFixedCardIsRefusedAndNothingIsSentOrRecorded() async throws {
        let viewModel = await fundedViewModel(twoInStock, accepting: Self.tenDash)
        try viewModel.beginPurchase(mode: .multiple, cart: [25: 1])
        guard case .confirm(let snapshot)? = viewModel.purchaseSheet else {
            return XCTFail("the Confirm sheet did not open")
        }
        await assertConfirmIsRefused(snapshot, on: viewModel)
    }

    func testAC12ConfirmOnARangeCardIsRefusedAndNothingIsSentOrRecorded() async throws {
        let viewModel = await fundedViewModel(halfCentCard, accepting: Self.tenDash)
        viewModel.input = typed("30")
        let snapshot = try openedSnapshot(viewModel)
        await assertConfirmIsRefused(snapshot, on: viewModel)
    }

    private func assertConfirmIsRefused(_ snapshot: GiftCardPurchaseSnapshot,
                                        on viewModel: DashSpendPayViewModel) async {
        do {
            _ = try await viewModel.purchaseGiftCardAndPay(snapshot)
            XCTFail("a CardsRelay purchase went through")
        } catch {
            XCTAssertEqual(error.localizedDescription, "Buying gift cards from CardsRelay is not available yet.")
        }
        XCTAssertEqual(payments.callCount, 0)
        XCTAssertTrue(purchases.records.isEmpty)
    }
}

// MARK: - The rate check behind a loaded offer

extension DashSpendPayViewModelCardsRelayTests {
    /// With CardsRelay's offer loaded and Pay on, an unusable rate still refuses the Confirm sheet with the rate error.
    func testALoadedOfferWithAnUnusableRateRefusesWithTheRateError() async {
        let stale = GiftCardPaymentGuard.ExchangeRate(price: 40, retrievedAt: 0)
        let viewModel = await loadedViewModel(mockNumber, sourceId: Self.mockNumberId, rate: stale)
        XCTAssertThrowsError(try viewModel.beginPurchase(mode: .multiple, cart: [25: 1])) { error in
            XCTAssertEqual((error as? DashSpendError)?.errorDescription,
                           GiftCardPaymentGuard.rateUnavailableError.errorDescription)
        }
        XCTAssertNil(viewModel.purchaseSheet)
    }

    // MARK: AC-14

    /// AC-14: signing out of CardsRelay turns `isUserSignedIn` off, which the screen's `onChange` dismisses on. The
    /// CTX and PiggyCards sessions stay signed in, so only the CardsRelay session can have caused it.
    func testSigningOutOfCardsRelayTurnsTheViewModelSignedOut() async {
        session.isUserSignedIn = true
        ctxSession.isUserSignedIn = true
        piggyCardsSession.isUserSignedIn = true
        let viewModel = makeViewModel()
        viewModel.subscribeToUpdates()
        await waitUntil { viewModel.isUserSignedIn }
        XCTAssertTrue(viewModel.isUserSignedIn)

        session.isUserSignedIn = false
        await waitUntil { !viewModel.isUserSignedIn }
        XCTAssertFalse(viewModel.isUserSignedIn, "the view model did not follow the CardsRelay session to signed-out")
    }

    /// AC-14: signing out of CTX or PiggyCards leaves a CardsRelay view model signed in.
    func testSigningOutOfAnotherProviderLeavesTheCardsRelayViewModelSignedIn() async {
        session.isUserSignedIn = true
        let viewModel = makeViewModel()
        viewModel.subscribeToUpdates()
        await waitUntil { viewModel.isUserSignedIn }
        XCTAssertTrue(viewModel.isUserSignedIn)

        ctxSession.isUserSignedIn = false
        piggyCardsSession.isUserSignedIn = false
        // A session's change reaches the view model on the main queue; let it run before judging.
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertTrue(viewModel.isUserSignedIn, "a CTX or PiggyCards sign-out signed the CardsRelay view model out")
    }

    // MARK: - Layout on the smallest iPhone

    /// The space the screen's content gets on an iPhone SE: 375×667 less the status bar and the navigation bar.
    private static let smallestContentSize = CGSize(width: 375, height: 573)

    private func host(_ content: some View, typeSize: DynamicTypeSize = .large) throws -> UIView {
        let host = UIHostingController(rootView: content.environment(\.dynamicTypeSize, typeSize))
        host.safeAreaRegions = []
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: Self.smallestContentSize)
        window.rootViewController = host
        window.isHidden = false
        addTeardownBlock { @MainActor in window.isHidden = true }
        return host.view
    }

    private func scrollView(in view: UIView) -> UIScrollView? {
        (view as? UIScrollView) ?? view.subviews.lazy.compactMap { self.scrollView(in: $0) }.first
    }

    func testALongDenominationListScrollsAboveTheCostAndContinue() async throws {
        let values = [5, 10, 15, 20, 25, 30, 40, 50, 75, 100, 150, 200, 250, 500]
        let viewModel = await loadedViewModel(fixedMerchant(id: Self.mockUrlId, values.map { fixed("\($0)", stock: 5) }))
        for typeSize in [DynamicTypeSize.large, .accessibility5] {
            let view = try host(DashSpendFixedContent(viewModel: viewModel, quantities: .constant([25: 1]), onAction: {}),
                                typeSize: typeSize)
            await waitUntil { (self.scrollView(in: view)?.bounds.height ?? 0) > 0 }
            let list = try XCTUnwrap(scrollView(in: view), "\(typeSize)")
            let frame = list.convert(list.bounds, to: view)
            XCTAssertGreaterThan(list.contentSize.height, frame.height, "the list scrolls at \(typeSize)")
            XCTAssertGreaterThan(frame.height, 52, "a whole row shows at \(typeSize)")
            XCTAssertLessThanOrEqual(frame.maxY, view.bounds.height - 72, "Continue fits below at \(typeSize)")
        }
    }

    func testTheEndOfTheListScrollsClearOfTheWarningInLargeType() async throws {
        let viewModel = await loadedViewModel(fixedMerchant(id: Self.mockUrlId, [10, 25, 50, 100].map { fixed("\($0)", stock: 5) }))
        var insets: [CGFloat] = []
        for quantities in [[:], [25: 1]] as [[Decimal: Int]] {
            let view = try host(DashSpendFixedContent(viewModel: viewModel, quantities: .constant(quantities), onAction: {}),
                                typeSize: .accessibility5)
            await waitUntil { (self.scrollView(in: view)?.bounds.height ?? 0) > 0 }
            await settle()
            insets.append(try XCTUnwrap(scrollView(in: view)).adjustedContentInset.bottom)
        }
        XCTAssertEqual(insets[0], 0, "no warning, no extra room")
        XCTAssertGreaterThan(insets[1], 0, "«One card per order» leaves room below Reset")
    }

    func testAShortDenominationListTakesItsNaturalHeight() async throws {
        let viewModel = await loadedViewModel(fixedMerchant(id: Self.mockUrlId, [fixed("10", stock: 5), fixed("25", stock: 5)]))
        let view = try host(DashSpendFixedContent(viewModel: viewModel, quantities: .constant([:]), onAction: {}))
        await waitUntil { (self.scrollView(in: view)?.bounds.height ?? 0) > 0 }
        let list = try XCTUnwrap(scrollView(in: view))
        XCTAssertEqual(list.contentSize.height, list.bounds.height, accuracy: 0.5)
    }
}
