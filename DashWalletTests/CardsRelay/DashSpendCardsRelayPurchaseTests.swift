//
//  DashSpendCardsRelayPurchaseTests.swift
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
import XCTest

@MainActor
private final class SignedInSession: CTXGiftCardOrdering, PiggyCardsGiftCardOrdering {
    @Published var isUserSignedIn = true
    var isUserSignedInPublisher: AnyPublisher<Bool, Never> { $isUserSignedIn.eraseToAnyPublisher() }

    func getMerchant(merchantId: String) async throws -> MerchantResponse { throw DashSpendError.networkError }

    func purchaseGiftCard(merchantId: String, fiatAmount: String, fiatCurrency: String,
                          cryptoCurrency: String) async throws -> GiftCardResponse {
        throw DashSpendError.networkError
    }

    func getGiftCards(country: String, sourceId: String, merchantId: String) async throws -> [PiggyCardsGiftcard] {
        throw DashSpendError.networkError
    }

    func orderGiftCards(merchantId: String, lineItems: [PiggyCardsRepository.OrderLineItem], fiatCurrency: String,
                        cryptoCurrency: String) async throws -> GiftCardInfo {
        throw DashSpendError.networkError
    }
}

/// Answers on the main actor: once `answered` equals `reads`, the view model has applied what it was answered.
@MainActor
private final class CountingCatalogue: CardsRelayCatalogueReading {
    var merchant: CardsRelayMerchant
    private(set) var reads = 0
    private(set) var answered = 0
    /// Thrown by every read from now on.
    var failure: CardsRelayError?
    /// Holds the answer of every read back until it is set to `false`.
    var isHeld = false
    /// Holds back only the reads up to this number.
    var heldThrough = 0

    init(_ merchant: CardsRelayMerchant) { self.merchant = merchant }

    func merchant(id: String) async throws -> CardsRelayMerchant {
        reads += 1
        let number = reads
        while isHeld || number <= heldThrough { try? await Task.sleep(nanoseconds: 1_000_000) }
        answered += 1
        if let failure { throw failure }
        return merchant
    }
}

@MainActor
private final class NoOtherPurchases: GiftCardPurchaseRecording {
    func record(_ purchase: GiftCardPurchaseRecord) { XCTFail("the purchase records itself") }
}

/// Confirm on a CardsRelay card goes to `CardsRelayPurchase`, and each of its results to what the screen shows.
@MainActor
final class DashSpendCardsRelayPurchaseTests: XCTestCase {
    private typealias World = CardsRelayPurchaseWorld

    /// $25 at $40 per Dash.
    private static let priceDuffs: UInt64 = 62_500_000
    private static let notSent = "The transaction wasn't sent, so nothing left your wallet. You can try again."

    private static let nothingOrdered =
        "Merchant details couldn't be loaded, so nothing was ordered. Please try again."

    private let walletState = SwiftDashSDKWalletState.shared
    private var session = SignedInSession()
    private var catalogue = CountingCatalogue(CardsRelayMerchant(
        id: "mock-number-fixed", isEnabled: true, redeemType: .number, lowestSavingsBasisPoints: 0,
        denominations: .fixed([])))
    private var created: [DashSpendPayViewModel] = []
    private var openedURLs: [URL] = []
    private var opensDrafts = true

    override func setUpWithError() throws {
        try super.setUpWithError()
        try XCTSkipIf(SwiftDashSDKHost.shared.wallet != nil, "the host app has a wallet bound")
        session = SignedInSession()
        openedURLs = []
        opensDrafts = true
        // Registered after the skip: a skipped test leaves the host's wallet state as it is.
        addTeardownBlock { @MainActor [walletState] in walletState.clearAllState() }
        walletState.clearAllState()
        walletState.applyBalanceOnMainActor(WalletBalance(confirmed: 1_000_000_000_000))
    }

    override func tearDown() async throws {
        created.forEach { $0.unsubscribeFromAll() }
        created = []
        try await super.tearDown()
    }

    private func makeWorld() throws -> World {
        let world = try World()
        world.time = Date()
        world.orders.answers = [.success(try World.order(duffs: Self.priceDuffs, expiresAt: "2099-01-01T00:00:00Z"))]
        return world
    }

    private func fixedCard(_ texts: [String]) -> CardsRelayMerchant {
        CardsRelayMerchant(id: "mock-number-fixed", isEnabled: true, redeemType: .number, lowestSavingsBasisPoints: 0,
                           denominations: .fixed(texts.map {
                               CardsRelayFixedDenomination(amount: CardsRelayAmount(text: $0), stock: 5,
                                                           savingsBasisPoints: 0)
                           }))
    }

    private var rangeCard: CardsRelayMerchant {
        CardsRelayMerchant(id: "mock-url-range", isEnabled: true, redeemType: .url, lowestSavingsBasisPoints: 0,
                           denominations: .range(min: CardsRelayAmount(text: "5"), max: CardsRelayAmount(text: "200"),
                                                 bands: []))
    }

    private func viewModel(_ world: World, _ merchant: CardsRelayMerchant? = nil,
                           provider: GiftCardProvider = .cardsRelay,
                           clock: @escaping () -> Date = { Date() }) async -> DashSpendPayViewModel {
        catalogue = CountingCatalogue(merchant ?? fixedCard(["10", "25", "50"]))
        let rate = GiftCardPaymentGuard.ExchangeRate(price: 40, retrievedAt: Int(Date().timeIntervalSince1970))
        let dependencies = DashSpendPayViewModel.Dependencies(
            ctx: session, piggyCards: session, cardsRelay: session, cardsRelayCatalogue: catalogue,
            payments: SendCoinsService(sendToAddress: { _, _, _, _ in throw DashSpendError.networkError }),
            purchases: NoOtherPurchases(),
            makeCardsRelayPurchase: { world.makePurchase() },
            cardsRelayEmail: { "reader@example.com" },
            openURL: { [unowned self] url in
                openedURLs.append(url)
                return opensDrafts
            })
        let id = provider == .cardsRelay ? "cardsrelay" : "ctx"
        let explore = ExplorePointOfUse(
            id: 0, name: "Mock & Number",
            category: .merchant(ExplorePointOfUse.Merchant(
                merchantId: "merchant-1", paymentMethod: .giftCard, type: .online, deeplink: nil, savingsBasisPoints: 0,
                denominationsType: "fixed", denominations: [], redeemType: "online",
                giftCardProviders: [.init(providerId: id, savingsPercentage: 0, denominationsType: "fixed",
                                          sourceId: catalogue.merchant.id)])),
            active: true, city: nil, territory: nil, address1: nil, address2: nil, address3: nil, address4: nil,
            latitude: nil, longitude: nil, website: "https://mock.example", phone: nil, logoLocation: nil,
            coverImage: nil, source: nil)
        let viewModel = DashSpendPayViewModel(merchant: explore, provider: provider,
                                              confirmedTerms: CTXMerchantTerms(currency: "USD", denominationsType: "min-max", denominations: ["1", "1000"]),
                                              exchangeRate: { _ in rate }, now: clock,
                                              dependencies: dependencies)
        viewModel.sheetDismissalWait = 0.01
        created.append(viewModel)
        if provider == .cardsRelay {
            viewModel.subscribeToUpdates()
            await waitUntil { if case .loaded? = viewModel.cardsRelayLoadState { true } else { false } }
        }
        // The host app clears the balance once while it launches, which can be after `setUp` of the first test.
        walletState.applyBalanceOnMainActor(WalletBalance(confirmed: 1_000_000_000_000))
        return viewModel
    }

    private func waitUntil(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0 ..< 400 where !condition() { try? await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertTrue(condition(), file: file, line: line)
    }

    /// Opens the Confirm sheet for one $25 card.
    private func confirm(_ viewModel: DashSpendPayViewModel, price: Decimal = 25) throws -> GiftCardPurchaseSnapshot {
        viewModel.updateTotalAmount(price, quantities: viewModel.isFixedDenomination ? [price: 1] : [:])
        try viewModel.beginPurchase(price: price)
        guard case .confirm(let snapshot)? = viewModel.purchaseSheet else {
            throw DashSpendError.unknown
        }
        return snapshot
    }

    private func failure(_ viewModel: DashSpendPayViewModel,
                         _ snapshot: GiftCardPurchaseSnapshot) async -> DashSpendError? {
        do {
            _ = try await viewModel.purchaseGiftCardAndPay(snapshot)
            XCTFail("the purchase was paid")
            return nil
        } catch {
            XCTAssertNil(viewModel.purchaseSheet, "the sheet is closed")
            XCTAssertFalse(viewModel.isProcessingPayment)
            return error as? DashSpendError
        }
    }

    private func dialog(_ error: DashSpendError?) -> CardsRelayPurchaseDialog? {
        if case .cardsRelayPurchaseFailed(let dialog)? = error { return dialog }
        return nil
    }

    // MARK: - What is ordered

    func testAFixedCardIsOrderedByCardsRelaysOwnTextOfItsValue() async throws {
        let world = try makeWorld()
        let viewModel = await viewModel(world, fixedCard(["10.00", "25.00"]))
        let snapshot = try confirm(viewModel)
        let txId = try await viewModel.purchaseGiftCardAndPay(snapshot)
        XCTAssertEqual(txId, Data(repeating: 1, count: 32))
        XCTAssertEqual(world.orders.sent.map(\.request.merchantId), ["mock-number-fixed"])
        XCTAssertEqual(world.orders.sent.map(\.request.amount), [.denomination(CardsRelayAmount(text: "25.00"))])
        XCTAssertEqual(world.records.map(\.merchantName), ["Mock & Number"])
        XCTAssertEqual(world.records.map(\.merchantUrl), ["https://mock.example"])
        XCTAssertEqual(world.records.map(\.price), [25])
    }

    func testARangeCardIsOrderedByItsExactAmount() async throws {
        let world = try makeWorld()
        let viewModel = await viewModel(world, rangeCard)
        let price = try XCTUnwrap(Decimal(string: "52.75"))
        let snapshot = try confirm(viewModel, price: price)
        world.orders.answers = [.success(try World.order(duffs: snapshot.approval.amount,
                                                         expiresAt: "2099-01-01T00:00:00Z"))]
        _ = try await viewModel.purchaseGiftCardAndPay(snapshot)
        XCTAssertEqual(world.orders.sent.map(\.request.amount), [.range(CardsRelayAmount(text: "52.75"))])
        XCTAssertEqual(world.records.map(\.price), [price])
    }

    func testASecondTapOnConfirmBuysNothing() async throws {
        let world = try makeWorld()
        let viewModel = await viewModel(world)
        let snapshot = try confirm(viewModel)
        let first = Task { try await viewModel.purchaseGiftCardAndPay(snapshot) }
        while !viewModel.isProcessingPayment { await Task.yield() }
        do {
            _ = try await viewModel.purchaseGiftCardAndPay(snapshot)
            XCTFail("a second purchase ran")
        } catch DashSpendError.purchaseCancelled {}
        _ = try await first.value
        XCTAssertEqual(world.orders.sent.count, 1)
    }

    // MARK: - The price question

    func testAHigherQuoteIsPutToTheWalletUser() async throws {
        let world = try makeWorld()
        world.orders.answers = [.success(try World.order(duffs: Self.priceDuffs * 2,
                                                         expiresAt: "2099-01-01T00:00:00Z"))]
        let viewModel = await viewModel(world)
        let snapshot = try confirm(viewModel)
        let purchase = Task { try await viewModel.purchaseGiftCardAndPay(snapshot) }
        await waitUntil { if case .priceUpdated? = viewModel.purchaseSheet { true } else { false } }
        XCTAssertEqual(world.debitsAsked, [])
        viewModel.resolvePriceChange(pay: false)
        do {
            _ = try await purchase.value
            XCTFail("a declined price was paid")
        } catch DashSpendError.purchaseCancelled {}
        XCTAssertEqual(world.steps.last, .priceDeclined(order: "order-1"))
        XCTAssertEqual(viewModel.amount, 25, "the choice is kept")
    }

    func testAScreenThatIsGoneEndsThePurchaseBeforeThePIN() async throws {
        let world = try makeWorld()
        let viewModel = await viewModel(world)
        world.orders.whilePlacing = { viewModel.unsubscribeFromAll() }
        let error = await failure(viewModel, try confirm(viewModel))
        guard case .purchaseCancelled? = error else { return XCTFail("\(String(describing: error))") }
        XCTAssertEqual(world.debitsAsked, [])
        XCTAssertEqual(world.steps.last, .stopped(.screenClosed, order: "order-1"))
    }

    // MARK: - Each result

    func testAnUnknownPaymentShowsThePendingNotice() async throws {
        let world = try makeWorld()
        world.broadcast = .unknown
        let viewModel = await viewModel(world)
        let error = await failure(viewModel, try confirm(viewModel))
        guard case .paymentStatusUnknown(let txId, _)? = error else { return XCTFail("\(String(describing: error))") }
        XCTAssertEqual(txId, Data(repeating: 1, count: 32))
        XCTAssertEqual(viewModel.unknownOutcomeNotice, WalletSendService.unknownBroadcastOutcomeNotice)
    }

    /// The screen was left while the payment was going out: the details open with no notice.
    func testAnUnknownPaymentOfAScreenThatWasLeftHasNoNotice() async throws {
        let world = try makeWorld()
        world.broadcast = .unknown
        let viewModel = await viewModel(world)
        world.whilePINIsOpen = { viewModel.unsubscribeFromAll() }
        let error = await failure(viewModel, try confirm(viewModel))
        guard case .paymentStatusUnknown? = error else { return XCTFail("\(String(describing: error))") }
        XCTAssertNil(viewModel.unknownOutcomeNotice)
    }

    func testACancelledPINIsSilentAndKeepsTheChoice() async throws {
        let world = try makeWorld()
        world.pin = .cancelled
        let viewModel = await viewModel(world)
        let error = await failure(viewModel, try confirm(viewModel))
        guard case .purchaseCancelled? = error else { return XCTFail("\(String(describing: error))") }
        XCTAssertNil(viewModel.error)
        XCTAssertEqual(viewModel.amount, 25)
    }

    func testAWalletThatCannotStartShowsItsCaption() async throws {
        for refusal in [SendAmountError.networkUnavailable, .syncingChain, .insufficientFunds] {
            let world = try makeWorld()
            world.startRefusal = refusal
            let viewModel = await viewModel(world)
            let error = await failure(viewModel, try confirm(viewModel))
            guard case .purchaseCancelled? = error else { return XCTFail("\(String(describing: error))") }
            XCTAssertEqual(viewModel.error as? SendAmountError, refusal)
            XCTAssertEqual(world.orders.sent.count, 0)
        }
    }

    func testAnEndedSessionClosesTheScreenWithItsReason() async throws {
        let world = try makeWorld()
        world.orders.signIn = nil
        let viewModel = await viewModel(world)
        let error = await failure(viewModel, try confirm(viewModel))
        guard case .cardsRelaySessionEnded? = error else { return XCTFail("\(String(describing: error))") }
        XCTAssertFalse(viewModel.closesOnSignOut, "the screen is closed once, with the reason")
    }

    /// The session ends while the purchase runs: the purchase closes the screen with the reason, not the sign-out.
    func testASignOutDuringAPurchaseDoesNotCloseTheScreenByItself() async throws {
        let world = try makeWorld()
        let viewModel = await viewModel(world)
        XCTAssertTrue(viewModel.closesOnSignOut)
        var duringPurchase: Bool?
        world.orders.whilePlacing = { duringPurchase = viewModel.closesOnSignOut }
        _ = try await viewModel.purchaseGiftCardAndPay(try confirm(viewModel))
        XCTAssertFalse(try XCTUnwrap(duringPurchase))
        XCTAssertTrue(viewModel.closesOnSignOut)
    }

    /// The sign-out came while another stop was being told: the screen closes after its dialog.
    func testASignOutDuringAStoppedPurchaseClosesTheScreenAfterwards() async throws {
        let world = try makeWorld()
        world.orders.answers = [.failure(CardsRelayError.orderRefused)]
        let viewModel = await viewModel(world)
        world.orders.whilePlacing = { [unowned self] in session.isUserSignedIn = false }
        _ = await failure(viewModel, try confirm(viewModel))
        await waitUntil { viewModel.closesAfterStoppedPurchase }
        let other = await self.viewModel(try makeWorld(), provider: .ctx)
        XCTAssertFalse(other.closesAfterStoppedPurchase)
    }

    func testEveryOtherStopHasItsDialogWithCloseOnly() async throws {
        let cases: [(String, (World) throws -> Void)] = [
            ("We couldn't confirm your order. Nothing was paid. Please try again.", {
                $0.orders.answers = [.failure(CardsRelayError.orderMayExist(after: .connectionFailed))]
            }),
            ("The purchase couldn't start and nothing was ordered. Please try again.", { $0.destination = nil }),
            ("This quote expired. Please go back and try again.", { world in
                world.whilePINIsOpen = { world.time = .distantFuture }
            }),
            ("You do not have sufficient funds to complete this transaction", { $0.coversQuote = false }),
            (Self.notSent, { $0.broadcast = .rejected }),
            (Self.notSent, { $0.orders.answers = [.success(try World.order(status: "paid"))] }),
        ]
        for (text, script) in cases {
            let world = try makeWorld()
            try script(world)
            let viewModel = await viewModel(world)
            let shown = dialog(await failure(viewModel, try confirm(viewModel)))
            XCTAssertEqual(shown, CardsRelayPurchaseDialog(text: text), text)
        }
    }

    func testARefusalWithSupportCarriesItsDraft() async throws {
        let world = try makeWorld()
        world.orders.answers = [.failure(CardsRelayError.orderRefused)]
        let viewModel = await viewModel(world)
        let ended = await failure(viewModel, try confirm(viewModel))
        let shown = try XCTUnwrap(dialog(ended))
        XCTAssertEqual(shown.text, "CardsRelay declined this order. Nothing was sent. Please contact support.")
        XCTAssertEqual(shown.support, CardsRelaySupportDraft(merchant: "Mock & Number", amount: 25,
                                                             code: "ORDER_REFUSED"))

        let opened = await viewModel.contactCardsRelaySupport(try XCTUnwrap(shown.support))
        XCTAssertTrue(opened)
        let body = try XCTUnwrap(URLComponents(url: try XCTUnwrap(openedURLs.first), resolvingAgainstBaseURL: false)?
            .queryItems?.first { $0.name == "body" }?.value)
        XCTAssertTrue(body.contains("reader@example.com"), body)
        for secret in [World.refundAddress, World.paymentAddress, "key-1"] { XCTAssertFalse(body.contains(secret)) }

        opensDrafts = false
        let openedWithNoMailApp = await viewModel.contactCardsRelaySupport(try XCTUnwrap(shown.support))
        XCTAssertFalse(openedWithNoMailApp)
    }

    func testCloseReadsTheLiveDetailsAgainOnlyAfterSoldOutOrALimit() async throws {
        for (error, rereads) in [(CardsRelayError.outOfStock(inputs: [], available: 0), true),
                                 (.denominationNotOffered(inputs: []), true), (.orderRefused, false)] {
            let world = try makeWorld()
            world.orders.answers = [.failure(error)]
            let viewModel = await viewModel(world)
            let ended = await failure(viewModel, try confirm(viewModel))
            let shown = try XCTUnwrap(dialog(ended))
            let before = catalogue.reads
            viewModel.purchaseDialogDidClose(shown)
            if rereads { await waitUntil { catalogue.reads > before } }
            await readsSettle()
            XCTAssertEqual(catalogue.reads, before + (rereads ? 1 : 0), "\(error)")
        }
    }

    func testARateThatWentStaleKeepsItsTextAndOrdersNothing() async throws {
        let world = try makeWorld()
        var clock = Date()
        let viewModel = await viewModel(world, clock: { clock })
        let snapshot = try confirm(viewModel)
        clock = clock.addingTimeInterval(24 * 60 * 60)
        let error = await failure(viewModel, snapshot)
        XCTAssertEqual(error?.errorDescription, GiftCardPaymentGuard.rateUnavailableError.errorDescription)
        XCTAssertNil(viewModel.contactSupportButtonText, "CardsRelay: Close only")
        XCTAssertEqual(world.steps, [.confirmTapped, .stopped(.staleRate, order: nil)])
        XCTAssertEqual(world.orders.sent.count, 0)
    }

    // MARK: - Reading the merchant again

    /// Does what the screen does when the sheet has left it.
    private func followSheet(of viewModel: DashSpendPayViewModel) -> AnyCancellable {
        viewModel.$purchaseSheet.map { $0 != nil }.removeDuplicates().scan((false, false)) { ($0.1, $1) }
            .filter { $0.0 && !$0.1 }.receive(on: DispatchQueue.main)
            .sink { [weak viewModel] _ in
                viewModel?.purchaseSheetDidDismiss()
                viewModel?.confirmSheetDidClose()
            }
    }

    /// Waits until every read that was started has been applied, or, while answers are held, until they are under
    /// way. The first pause lets a read that is only scheduled start.
    private func readsSettle() async {
        try? await Task.sleep(nanoseconds: 80_000_000)
        await waitUntil { catalogue.isHeld || catalogue.answered == catalogue.reads }
    }

    /// CardsRelay is down: neither the order nor the merchant is answered. The same attempt can still be repeated.
    func testAnUnknownOrderCanBeRepeatedWhenTheMerchantCannotBeReadAgain() async throws {
        let world = try makeWorld()
        world.orders.answers = [.failure(CardsRelayError.orderMayExist(after: .serviceUnavailable)),
                                .success(try World.order(duffs: Self.priceDuffs, expiresAt: "2099-01-01T00:00:00Z"))]
        let viewModel = await viewModel(world)
        let screen = followSheet(of: viewModel)
        defer { screen.cancel() }
        catalogue.failure = .serviceUnavailable
        _ = await failure(viewModel, try confirm(viewModel))
        await readsSettle()
        XCTAssertNil(viewModel.cardsRelayNotice, "the form stays")
        XCTAssertTrue(viewModel.canPay)

        // The app comes back to the front while CardsRelay is still down.
        NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        await readsSettle()
        XCTAssertNil(viewModel.cardsRelayNotice)

        _ = try await viewModel.purchaseGiftCardAndPay(try confirm(viewModel))
        XCTAssertEqual(world.orders.sent.map(\.request.attemptKey), ["key-1", "key-1"])
        XCTAssertEqual(world.broadcasts.count, 1)
    }

    func testAnOfflineConfirmLeavesItsCaptionOnTheForm() async throws {
        let world = try makeWorld()
        world.startRefusal = .networkUnavailable
        let viewModel = await viewModel(world)
        let screen = followSheet(of: viewModel)
        defer { screen.cancel() }
        catalogue.failure = .connectionFailed
        _ = await failure(viewModel, try confirm(viewModel))
        await readsSettle()
        XCTAssertNil(viewModel.cardsRelayNotice)
        XCTAssertEqual(viewModel.error as? SendAmountError, .networkUnavailable)
    }

    /// The sheet can leave the screen only after the purchase has ended. Cancel closes the sheet, not the choice.
    func testAReadAfterTheSheetClosedKeepsTheFormWhoeverClosedIt() async throws {
        for rateIsStale in [true, false] {
            let world = try makeWorld()
            world.pin = .cancelled
            var clock = Date()
            let viewModel = await viewModel(world, clock: { clock })
            catalogue.failure = .connectionFailed
            let snapshot = try confirm(viewModel)
            if rateIsStale { clock = clock.addingTimeInterval(24 * 60 * 60) }
            _ = await failure(viewModel, snapshot)
            viewModel.confirmSheetDidClose()
            await readsSettle()
            XCTAssertNil(viewModel.cardsRelayNotice)

            clock = Date()
            world.passOrderWait()
            catalogue.failure = nil
            NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
            await waitUntil { viewModel.canPay }
            catalogue.failure = .connectionFailed
            _ = try confirm(viewModel)
            viewModel.dismissPurchaseSheet()
            viewModel.confirmSheetDidClose()
            await readsSettle()
            assertKept(viewModel)
        }
    }

    /// The form and the choice are there, Continue is off and the form says why.
    private func assertKept(_ viewModel: DashSpendPayViewModel, line: UInt = #line) {
        XCTAssertNil(viewModel.cardsRelayNotice, "the form stays", line: line)
        XCTAssertEqual(viewModel.amount, 25, "and the choice", line: line)
        XCTAssertFalse(viewModel.canPay, line: line)
        XCTAssertEqual(viewModel.formError?.localizedDescription, CardsRelayNotice.couldNotLoad.message, line: line)
    }

    private func assertToldNothingWasOrdered(_ error: DashSpendError?, _ world: World, orders: Int = 0,
                                             line: UInt = #line) {
        XCTAssertEqual(dialog(error)?.text, Self.nothingOrdered, line: line)
        XCTAssertNil(dialog(error)?.support, line: line)
        XCTAssertEqual(world.orders.sent.count, orders, line: line)
        XCTAssertEqual(world.steps.last, .stopped(.merchantNotRead, order: nil), line: line)
    }

    /// «Sold out» and «unavailable» have no form to keep: a read that fails after such an answer is told as itself.
    func testAReadThatFailsAfterAnAnswerWithoutAFormSaysThatItCouldNotLoad() async throws {
        let soldOut = CardsRelayMerchant(
            id: "mock-number-fixed", isEnabled: true, redeemType: .number, lowestSavingsBasisPoints: 0,
            denominations: .fixed([CardsRelayFixedDenomination(amount: CardsRelayAmount(text: "25"), stock: 0,
                                                               savingsBasisPoints: 0)]))
        let switchedOff = CardsRelayMerchant(
            id: "mock-number-fixed", isEnabled: false, redeemType: .number, lowestSavingsBasisPoints: 0,
            denominations: fixedCard(["25"]).denominations)
        for (merchant, notice) in [(soldOut, CardsRelayNotice.soldOut), (switchedOff, .unavailable)] {
            for refused in [false, true] {
                let world = try makeWorld()
                world.orders.answers = [.failure(CardsRelayError.outOfStock(inputs: [], available: 0))]
                let viewModel = await viewModel(world)
                let snapshot = try confirm(viewModel)
                catalogue.merchant = merchant
                if refused {
                    let ended = await failure(viewModel, snapshot)
                    let shown = try XCTUnwrap(dialog(ended))
                    viewModel.confirmSheetDidClose()
                    await readsSettle()
                    XCTAssertEqual(viewModel.cardsRelayNotice, notice)
                    catalogue.failure = .connectionFailed
                    viewModel.purchaseDialogDidClose(shown)
                } else {
                    await comeToTheFront()
                    XCTAssertEqual(viewModel.cardsRelayNotice, notice)
                    catalogue.failure = .connectionFailed
                    viewModel.dismissPurchaseSheet()
                    viewModel.confirmSheetDidClose()
                }
                await readsSettle()
                XCTAssertEqual(viewModel.cardsRelayNotice, .couldNotLoad)
                XCTAssertFalse(viewModel.canPay)

                catalogue.failure = nil
                catalogue.merchant = fixedCard(["25"])
                await comeToTheFront()
                XCTAssertNil(viewModel.cardsRelayNotice, "the form is back")
                viewModel.unsubscribeFromAll()
            }
        }
    }

    /// The read of the closed sheet succeeded and ended the hold; Close of the refusal's dialog starts it again.
    func testCloseOfARefusalKeepsTheFormAfterAReadThatSucceeded() async throws {
        let world = try makeWorld()
        world.orders.answers = [.failure(CardsRelayError.outOfStock(inputs: [], available: 0))]
        let viewModel = await viewModel(world)
        let ended = await failure(viewModel, try confirm(viewModel))
        let shown = try XCTUnwrap(dialog(ended))
        viewModel.confirmSheetDidClose()
        await readsSettle()
        catalogue.failure = .connectionFailed
        viewModel.purchaseDialogDidClose(shown)
        await readsSettle()
        assertKept(viewModel)
    }

    /// The network comes back a day later, while the read of the foreground is still under way, and that read fails.
    func testAReadUnderWayAtAStaleRateKeepsTheFormWhenItFails() async throws {
        var clock = Date()
        let viewModel = await viewModel(try makeWorld(), clock: { clock })
        let snapshot = try confirm(viewModel)
        catalogue.isHeld = true
        catalogue.failure = .connectionFailed
        await startingARead { foreground() }
        clock = clock.addingTimeInterval(24 * 60 * 60)
        _ = await failure(viewModel, snapshot)
        catalogue.isHeld = false // it fails before the sheet has left the screen
        await readsSettle()
        assertKept(viewModel)
        viewModel.confirmSheetDidClose()
        await readsSettle()
        assertKept(viewModel)
    }

    /// A read that succeeds with the sheet open does not end the hold: the purchase that stops next keeps the form.
    func testAReadThatSucceedsWhileTheSheetIsOpenDoesNotLetALaterOneTakeTheForm() async throws {
        var clock = Date()
        let viewModel = await viewModel(try makeWorld(), clock: { clock })
        let snapshot = try confirm(viewModel)
        await comeToTheFront()
        clock = clock.addingTimeInterval(24 * 60 * 60)
        _ = await failure(viewModel, snapshot)
        catalogue.failure = .connectionFailed
        await comeToTheFront()
        assertKept(viewModel)
    }

    /// The sheet leaves the screen only after a read that followed the stop has succeeded.
    func testTheReadOfALateCloseKeepsTheFormAfterOneThatSucceeded() async throws {
        var clock = Date()
        let viewModel = await viewModel(try makeWorld(), clock: { clock })
        let snapshot = try confirm(viewModel)
        clock = clock.addingTimeInterval(24 * 60 * 60)
        _ = await failure(viewModel, snapshot)
        await comeToTheFront()
        catalogue.failure = .connectionFailed
        viewModel.confirmSheetDidClose()
        await readsSettle()
        assertKept(viewModel)
    }

    /// The form was kept for the unknown order alone: it stays after that order ran out too.
    func testAFormKeptForAnUnknownOrderStaysWhenTheOrderRanOut() async throws {
        let world = try makeWorld()
        let viewModel = try await keptForm(world)
        catalogue.failure = nil
        await comeToTheFront()
        catalogue.failure = .connectionFailed
        await comeToTheFront()
        XCTAssertTrue(viewModel.canPay, "the unknown order can be repeated")
        world.time += 30 * 60
        await comeToTheFront()
        assertKept(viewModel)
    }

    /// Confirm waits for the merchant when a read is under way, and orders only if that succeeds.
    func testConfirmDuringAReadWaitsForItsOutcome() async throws {
        for readFails in [false, true] {
            let world = try makeWorld()
            let viewModel = await viewModel(world)
            let snapshot = try confirm(viewModel)
            catalogue.isHeld = true
            await startingARead { foreground() }
            let purchase = Task { try await viewModel.purchaseGiftCardAndPay(snapshot) }
            await waitUntil { viewModel.isProcessingPayment }
            await readsSettle()
            XCTAssertEqual(world.orders.sent.count, 0, "nothing is ordered before the merchant answered")
            // Another trigger while Confirm waits does not take the read's place.
            let reads = catalogue.reads
            await comeToTheFront()
            XCTAssertEqual(catalogue.reads, reads)
            if readFails { catalogue.failure = .connectionFailed }
            catalogue.isHeld = false
            let outcome = await purchase.result
            XCTAssertEqual(world.orders.sent.count, readFails ? 0 : 1)
            XCTAssertEqual((try? outcome.get()) != nil, !readFails)
        }
    }

    func testNoMerchantIsReadWhileThePINIsOpen() async throws {
        let world = try makeWorld()
        world.pin = .cancelled
        let viewModel = await viewModel(world)
        let screen = followSheet(of: viewModel)
        defer { screen.cancel() }
        catalogue.failure = .connectionFailed
        let before = catalogue.reads
        var duringPIN: (reads: Int, notice: CardsRelayNotice?)?
        world.whilePINIsOpen = { [unowned self] in
            NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
            duringPIN = (catalogue.reads, viewModel.cardsRelayNotice)
        }
        _ = await failure(viewModel, try confirm(viewModel))
        XCTAssertEqual(duringPIN?.reads, before)
        XCTAssertNil(duringPIN?.notice)
        await readsSettle()
        XCTAssertEqual(catalogue.reads, before + 1, "read once, when the purchase is over")
        XCTAssertNil(viewModel.cardsRelayNotice)
    }

    private func comeToTheFront() async {
        foreground()
        await readsSettle()
    }

    private func foreground() {
        NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
    }

    /// Runs `trigger`, which starts a read, and waits until that read is under way: the time `readsSettle()` gives
    /// does not prove that it started.
    private func startingARead(_ trigger: () -> Void) async {
        let before = catalogue.reads
        trigger()
        await waitUntil { catalogue.reads > before }
        await readsSettle()
    }

    /// The repeat stopped before it was sent, so the order is as unknown as before.
    func testAnUnknownOrderCanStillBeRepeatedAfterARepeatThatCouldNotStart() async throws {
        let world = try makeWorld()
        world.orders.answers = [.failure(CardsRelayError.orderMayExist(after: .serviceUnavailable)),
                                .success(try World.order(duffs: Self.priceDuffs, expiresAt: "2099-01-01T00:00:00Z"))]
        let viewModel = await viewModel(world)
        let screen = followSheet(of: viewModel)
        defer { screen.cancel() }
        catalogue.failure = .serviceUnavailable
        _ = await failure(viewModel, try confirm(viewModel))
        await readsSettle()
        world.startRefusal = .networkUnavailable
        _ = await failure(viewModel, try confirm(viewModel))
        world.startRefusal = nil
        await comeToTheFront()
        XCTAssertNil(viewModel.cardsRelayNotice, "the form stays")
        _ = try await viewModel.purchaseGiftCardAndPay(try confirm(viewModel))
        XCTAssertEqual(world.orders.sent.map(\.request.attemptKey), ["key-1", "key-1"])
    }

    /// Over details that could not be read again, only the card of the unknown order can be confirmed.
    func testAKeptFormHasContinueOnOnlyForTheCardOfAnUnknownOrder() async throws {
        let couldNotLoad = CardsRelayNotice.couldNotLoad.message
        for (answer, repeats) in [(CardsRelayError.orderMayExist(after: .serviceUnavailable), true),
                                  (.outOfStock(inputs: [], available: 0), false)] {
            let world = try makeWorld()
            world.orders.answers = [.failure(answer)]
            let viewModel = await viewModel(world)
            catalogue.failure = .serviceUnavailable
            _ = await failure(viewModel, try confirm(viewModel))
            viewModel.confirmSheetDidClose()
            await readsSettle()
            XCTAssertNil(viewModel.cardsRelayNotice, "the form stays")
            XCTAssertEqual(viewModel.amount, 25, "and the choice")
            XCTAssertEqual(viewModel.canPay, repeats)
            XCTAssertEqual(viewModel.formError?.localizedDescription, repeats ? nil : couldNotLoad)

            viewModel.updateTotalAmount(50, quantities: [50: 1])
            XCTAssertFalse(viewModel.canPay)
            XCTAssertEqual(viewModel.formError?.localizedDescription, couldNotLoad)
            XCTAssertThrowsError(try viewModel.beginPurchase(price: 50))
            XCTAssertEqual(world.orders.sent.count, 1)
        }
    }

    /// Every read that fails after a stopped purchase leaves the form, whatever asked for it, until one succeeds.
    func testAKeptFormStaysUntilAReadSucceedsWhateverStartsTheRead() async throws {
        let world = try makeWorld()
        world.pin = .cancelled
        let viewModel = await viewModel(world)
        catalogue.failure = .connectionFailed
        _ = await failure(viewModel, try confirm(viewModel))
        catalogue.isHeld = true
        await startingARead { viewModel.confirmSheetDidClose() }
        await startingARead { foreground() }
        catalogue.isHeld = false // the read of the foreground replaced the one of the sheet
        await readsSettle()
        assertKept(viewModel)
        await startingARead { foreground() }
        assertKept(viewModel)
        viewModel.unsubscribeFromAll() // the screen goes away and comes back
        await startingARead { viewModel.subscribeToUpdates() }
        assertKept(viewModel)
        await startingARead { viewModel.confirmSheetDidClose() }
        assertKept(viewModel)

        catalogue.failure = nil
        await comeToTheFront()
        XCTAssertTrue(viewModel.canPay)
        catalogue.failure = .connectionFailed
        await comeToTheFront()
        XCTAssertEqual(viewModel.cardsRelayNotice, .couldNotLoad, "no purchase since that read")
    }

    /// A form whose order is unknown, over details that could not be read again.
    private func keptForm(_ world: World, _ merchant: CardsRelayMerchant? = nil, price: Decimal = 25,
                          sentAgo: TimeInterval = 0) async throws -> DashSpendPayViewModel {
        world.orders.answers = [.failure(CardsRelayError.orderMayExist(after: .serviceUnavailable))]
        let viewModel = await viewModel(world, merchant)
        catalogue.failure = .serviceUnavailable
        _ = await failure(viewModel, try confirm(viewModel, price: price))
        world.time += sentAgo
        viewModel.confirmSheetDidClose()
        await readsSettle()
        XCTAssertTrue(viewModel.canPay, "the unknown order can be repeated")
        return viewModel
    }

    func testAnAttemptThatRanOutWhileTheSheetWasOpenPlacesNoNewOrder() async throws {
        for comesToTheFront in [false, true] {
            let world = try makeWorld()
            let viewModel = try await keptForm(world)
            let snapshot = try confirm(viewModel)
            world.time += 30 * 60
            world.passOrderWait()
            if comesToTheFront {
                catalogue.isHeld = true // the read is still under way at Confirm
                await startingARead { foreground() }
            }
            let error = await failure(viewModel, snapshot)
            catalogue.isHeld = false
            assertToldNothingWasOrdered(error, world, orders: 1)
            viewModel.confirmSheetDidClose()
            await readsSettle()
            assertKept(viewModel)
        }
    }

    func testAReadThatFailsWhileTheSheetIsOpenLetsConfirmOrderNothing() async throws {
        for nextReadSucceeds in [false, true] {
            let world = try makeWorld()
            let viewModel = await viewModel(world)
            let snapshot = try confirm(viewModel)
            catalogue.failure = .connectionFailed
            await comeToTheFront()
            assertKept(viewModel)
            if nextReadSucceeds { catalogue.failure = nil }
            assertToldNothingWasOrdered(await failure(viewModel, snapshot), world)
            viewModel.confirmSheetDidClose()
            await readsSettle()
            if nextReadSucceeds {
                XCTAssertTrue(viewModel.canPay)
            } else {
                assertKept(viewModel)
            }
        }
    }

    /// Offline is said as itself, not as details that could not be loaded.
    func testAWalletThatCannotStartIsToldBeforeDetailsThatWereNotRead() async throws {
        let world = try makeWorld()
        world.startRefusal = .networkUnavailable
        let viewModel = await viewModel(world)
        let snapshot = try confirm(viewModel)
        catalogue.failure = .connectionFailed
        await comeToTheFront()
        let error = await failure(viewModel, snapshot)
        guard case .purchaseCancelled? = error else { return XCTFail("\(String(describing: error))") }
        XCTAssertEqual(viewModel.error as? SendAmountError, .networkUnavailable)
        XCTAssertEqual(world.steps.last, .stopped(.offline, order: nil))
    }

    func testCancelAfterAReadFailedWithTheSheetOpenKeepsTheFormUntilAReadSucceeds() async throws {
        let viewModel = await viewModel(try makeWorld())
        _ = try confirm(viewModel)
        catalogue.failure = .connectionFailed
        await comeToTheFront()
        viewModel.dismissPurchaseSheet()
        viewModel.confirmSheetDidClose()
        await readsSettle()
        assertKept(viewModel)
        catalogue.failure = nil
        await comeToTheFront()
        XCTAssertTrue(viewModel.canPay)
        catalogue.failure = .connectionFailed
        await comeToTheFront()
        XCTAssertEqual(viewModel.cardsRelayNotice, .couldNotLoad)
    }

    func testAKeptFormIsDrawnAgainWhenTheUnknownOrderRunsOut() async throws {
        let world = try makeWorld()
        let viewModel = try await keptForm(world, sentAgo: 30 * 60 - 0.01)
        var redraws = 0
        let changes = viewModel.objectWillChange.sink { redraws += 1 }
        defer { changes.cancel() }
        await readsSettle()
        XCTAssertEqual(redraws, 0, "nothing else redraws the form")
        world.time += 1
        await waitUntil { redraws > 0 }
        XCTAssertFalse(viewModel.canPay)
        XCTAssertThrowsError(try viewModel.beginPurchase(price: 25)) {
            XCTAssertEqual($0.localizedDescription, CardsRelayNotice.couldNotLoad.message, "not «merchant unavailable»")
        }
    }

    func testAKeptRangeCardShowsTheCaptionWithoutTheCostLine() async throws {
        let world = try makeWorld()
        let viewModel = try await keptForm(world, rangeCard)
        viewModel.input = "25"
        XCTAssertNil(viewModel.formError)
        XCTAssertTrue(viewModel.showsCostLine(cart: nil))
        viewModel.input = "30"
        XCTAssertNotNil(viewModel.formError)
        XCTAssertFalse(viewModel.showsCostLine(cart: nil))
    }

    /// A typed amount stays when the limits change. Outside them Continue is off, also for the card of an unknown
    /// order, and after a failed read the form gives that read as the reason, not the limits of the answer before it.
    func testAKeptRangeCardWhoseUnknownOrderIsOutsideTheNewLimitsSaysThatItCouldNotLoad() async throws {
        for (low, high) in [("5", "20"), ("30", "200")] {
            let world = try makeWorld()
            let viewModel = try await keptForm(world, rangeCard)
            viewModel.input = "25"
            catalogue.failure = nil
            catalogue.merchant = CardsRelayMerchant(
                id: "mock-url-range", isEnabled: true, redeemType: .url, lowestSavingsBasisPoints: 0,
                denominations: .range(min: CardsRelayAmount(text: low), max: CardsRelayAmount(text: high), bands: []))
            await comeToTheFront()
            XCTAssertTrue(viewModel.showLimits, "the new limits were read")
            XCTAssertNil(viewModel.formError)

            catalogue.failure = .connectionFailed
            await comeToTheFront()
            assertKept(viewModel)
            XCTAssertThrowsError(try viewModel.beginPurchase(price: 25))

            catalogue.failure = nil
            catalogue.merchant = rangeCard
            await comeToTheFront()
            catalogue.failure = .connectionFailed
            await comeToTheFront()
            XCTAssertTrue(viewModel.canPay, "inside the limits the order can be repeated again")
            XCTAssertNil(viewModel.formError)
        }
    }

    /// Over a kept form an unknown order is repeated and paid: Continue is off because the payment runs. The failed
    /// read is the reason again once the purchase has stopped.
    func testAKeptFormDoesNotBlameTheFailedReadWhileThePurchaseRuns() async throws {
        let world = try makeWorld()
        let viewModel = try await keptForm(world, rangeCard)
        world.orders.answers = [.success(try World.order(duffs: Self.priceDuffs, expiresAt: "2099-01-01T00:00:00Z"))]
        world.pin = .cancelled
        var seen: [String] = []
        let look = {
            seen.append(viewModel.formError?.localizedDescription ?? "no error")
            XCTAssertTrue(viewModel.isProcessingPayment)
            XCTAssertNil(viewModel.cardsRelayNotice, "the form stays")
        }
        world.orders.whilePlacing = look
        world.whilePINIsOpen = look
        _ = await failure(viewModel, try confirm(viewModel))
        XCTAssertEqual(seen, ["no error", "no error"], "while the order is placed, and at the PIN")
        await readsSettle()
        assertKept(viewModel)
    }

    /// The limits last read decide on Continue, not on a Confirm sheet that is already open: it repeats the order.
    func testAnOpenConfirmRepeatsAnUnknownOrderOutsideTheNewLimits() async throws {
        let world = try makeWorld()
        let viewModel = try await keptForm(world, rangeCard)
        world.orders.answers = [.success(try World.order(duffs: Self.priceDuffs, expiresAt: "2099-01-01T00:00:00Z"))]
        let snapshot = try confirm(viewModel)
        catalogue.failure = nil
        catalogue.merchant = CardsRelayMerchant(
            id: "mock-url-range", isEnabled: true, redeemType: .url, lowestSavingsBasisPoints: 0,
            denominations: .range(min: CardsRelayAmount(text: "30"), max: CardsRelayAmount(text: "200"), bands: []))
        await comeToTheFront()
        catalogue.failure = .connectionFailed
        await comeToTheFront()
        XCTAssertFalse(viewModel.canPay)

        var atThePIN: String? = "no PIN"
        world.whilePINIsOpen = { atThePIN = viewModel.formError?.localizedDescription }
        _ = try await viewModel.purchaseGiftCardAndPay(snapshot)
        XCTAssertNil(atThePIN)
        XCTAssertEqual(world.orders.sent.map(\.request.attemptKey), ["key-1", "key-1"])
        XCTAssertEqual(world.broadcasts.count, 1)
    }

    /// The card is sold out by the time the order is repeated from an open sheet, and the read after that fails: there
    /// is no form. The next read waits for the purchase, so the screen is loading until then.
    func testAScreenWithoutAFormDoesNotBlameTheFailedReadWhileThePurchaseRuns() async throws {
        let world = try makeWorld()
        let viewModel = try await keptForm(world)
        world.orders.answers = [.success(try World.order(duffs: Self.priceDuffs, expiresAt: "2099-01-01T00:00:00Z"))]
        world.pin = .cancelled
        let snapshot = try confirm(viewModel)
        catalogue.failure = nil
        catalogue.merchant = fixedCard([])
        await comeToTheFront()
        catalogue.failure = .connectionFailed
        await comeToTheFront()
        XCTAssertEqual(viewModel.cardsRelayNotice, .couldNotLoad)

        var atThePIN: CardsRelayNotice?
        world.whilePINIsOpen = { atThePIN = viewModel.cardsRelayNotice }
        _ = await failure(viewModel, snapshot)
        XCTAssertEqual(atThePIN, .loading)
        XCTAssertEqual(viewModel.cardsRelayNotice, .couldNotLoad, "the reason again")
    }

    /// Closing the refusal's dialog reads the merchant again; that read fails, a later one answers.
    func testARefusedCardIsOffAfterAFailedReadAndGoneAfterTheNextOne() async throws {
        let world = try makeWorld()
        world.orders.answers = [.failure(CardsRelayError.outOfStock(inputs: [], available: 0))]
        let viewModel = await viewModel(world)
        let ended = await failure(viewModel, try confirm(viewModel))
        let shown = try XCTUnwrap(dialog(ended))
        catalogue.failure = .connectionFailed
        viewModel.purchaseDialogDidClose(shown)
        await readsSettle()
        XCTAssertNil(viewModel.cardsRelayNotice)
        XCTAssertFalse(viewModel.canPay)

        catalogue.failure = nil
        catalogue.merchant = fixedCard(["10", "50"])
        viewModel.networkStatusDidChange?(.offline)
        viewModel.networkStatusDidChange?(.online)
        await waitUntil { viewModel.denominations == [10, 50] }
        XCTAssertNil(viewModel.formError as? DashSpendError)
        XCTAssertFalse(viewModel.canPay, "25 is not sold any more")
    }

    /// A read was under way when Confirm was tapped: neither its failure nor its answer changes the form at the PIN.
    /// A read from before Confirm is still under way: Confirm makes its own, and the old answer lands nowhere.
    func testNoAnswerOfTheMerchantLandsWhileThePINIsOpen() async throws {
        for failure in [CardsRelayError.connectionFailed, nil] {
            let world = try makeWorld()
            let viewModel = await viewModel(world)
            let snapshot = try confirm(viewModel)
            let before = catalogue.reads
            catalogue.heldThrough = before + 1
            NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
            await waitUntil { catalogue.reads == before + 1 }
            var atPIN: (notice: CardsRelayNotice?, denominations: [Decimal])?
            world.orders.whilePlacing = { [unowned self] in
                catalogue.failure = failure
                catalogue.merchant = fixedCard(["10"])
                catalogue.heldThrough = 0
            }
            world.orders.answerDelay = 50_000_000
            world.whilePINIsOpen = { atPIN = (viewModel.cardsRelayNotice, viewModel.denominations) }
            _ = try await viewModel.purchaseGiftCardAndPay(snapshot)
            XCTAssertNil(try XCTUnwrap(atPIN).notice)
            XCTAssertEqual(atPIN?.denominations, [10, 25, 50])
            XCTAssertEqual(catalogue.reads, before + 2, "the old read, and the one made before the order")
        }
    }

    // MARK: - The order wait

    func testConfirmIsOffWithTheSecondsLeftAndTurnsOnByItself() async throws {
        let world = try makeWorld()
        world.pin = .cancelled
        let viewModel = await viewModel(world)
        let first = try confirm(viewModel)
        XCTAssertNil(viewModel.confirmSecondsLeft, "no order yet")
        _ = await failure(viewModel, first)

        let second = try confirm(viewModel)
        XCTAssertEqual(viewModel.confirmSecondsLeft, 10)
        do {
            _ = try await viewModel.purchaseGiftCardAndPay(second)
            XCTFail("ordered during the wait")
        } catch DashSpendError.purchaseCancelled {}
        XCTAssertEqual(viewModel.purchaseSheet, .confirm(second), "the sheet stays")
        XCTAssertEqual(world.orders.sent.count, 1)

        world.uptime += .milliseconds(9_500)
        world.wait.refresh()
        XCTAssertEqual(viewModel.confirmSecondsLeft, 1)
        world.uptime += .milliseconds(500)
        world.wait.refresh()
        XCTAssertNil(viewModel.confirmSecondsLeft)
    }

    func testAnotherScreenWaitsTooAndCancelDoesNotEndTheWait() async throws {
        let world = try makeWorld()
        world.pin = .cancelled
        let firstScreen = await viewModel(world)
        _ = await failure(firstScreen, try confirm(firstScreen))
        let secondScreen = await viewModel(world, rangeCard)
        _ = try confirm(secondScreen, price: 50)
        XCTAssertEqual(secondScreen.confirmSecondsLeft, 10)
        secondScreen.dismissPurchaseSheet()
        XCTAssertNil(secondScreen.purchaseSheet)
        XCTAssertTrue(world.wait.isRunning)
    }

    func testARepeatOfAnUnknownOrderIsOnAtOnce() async throws {
        let world = try makeWorld()
        world.orders.answers = [.failure(CardsRelayError.orderMayExist(after: .connectionFailed))]
        let viewModel = await viewModel(world)
        _ = await failure(viewModel, try confirm(viewModel))
        _ = try confirm(viewModel)
        XCTAssertNil(viewModel.confirmSecondsLeft)
        _ = try confirm(viewModel, price: 50)
        XCTAssertEqual(viewModel.confirmSecondsLeft, 10, "another amount is a new order")
    }

    func testCTXAndPiggyCardsNeverWait() async throws {
        for provider in [GiftCardProvider.ctx, .piggyCards] {
            let world = try makeWorld()
            world.wait.start()
            let viewModel = await viewModel(world, provider: provider)
            try viewModel.beginPurchase(price: 25)
            XCTAssertNil(viewModel.confirmSecondsLeft)
        }
    }
}
