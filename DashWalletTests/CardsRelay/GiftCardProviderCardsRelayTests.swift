//
//  GiftCardProviderCardsRelayTests.swift
//  DashWalletTests
//
//  CardsRelay is a gift card provider the app always compiles and offers on testnet only
//  (AC-14), without changing CTX or PiggyCards (AC-15). These tests pin the explore
//  mapping per network, the provider's facts, the factory's single repository and that a
//  purchase for CardsRelay never succeeds before its ordering exists.
//

import Combine
import SwiftDashSDK
import XCTest
@testable import dashpay

// MARK: - Stubs

@MainActor
private final class UnusedCTXRepository: CTXGiftCardOrdering {
    var isUserSignedIn = true
    var isUserSignedInPublisher: AnyPublisher<Bool, Never> { Just(isUserSignedIn).eraseToAnyPublisher() }

    func getMerchant(merchantId: String) async throws -> MerchantResponse { throw DashSpendError.networkError }

    func purchaseGiftCard(merchantId: String, fiatAmount: String, fiatCurrency: String,
                          cryptoCurrency: String) async throws -> GiftCardResponse {
        throw DashSpendError.networkError
    }
}

@MainActor
private final class UnusedPiggyCardsRepository: PiggyCardsGiftCardOrdering {
    var isUserSignedIn = true
    var isUserSignedInPublisher: AnyPublisher<Bool, Never> { Just(isUserSignedIn).eraseToAnyPublisher() }

    func getGiftCards(country: String, sourceId: String, merchantId: String) async throws -> [PiggyCardsGiftcard] {
        throw DashSpendError.networkError
    }

    func orderGiftCards(merchantId: String, lineItems: [PiggyCardsRepository.OrderLineItem],
                        fiatCurrency: String, cryptoCurrency: String) async throws -> GiftCardInfo {
        throw DashSpendError.networkError
    }
}

/// Records every payment a purchase makes; a CardsRelay purchase must make none.
@MainActor
private final class RecordingPayments: GiftCardPaying {
    private(set) var paymentCount = 0

    func payWithDashUrl(url paymentUrlString: String, awaitAcceptance: Bool,
                        validate: @escaping (Confirmation) async throws -> Void) async throws -> Data {
        paymentCount += 1
        return Data(repeating: 0xAB, count: 32)
    }

    func payGiftCardOrder(address: String, amount: UInt64) async throws -> Data {
        paymentCount += 1
        return Data(repeating: 0xAB, count: 32)
    }
}

@MainActor
private final class RecordingPurchases: GiftCardPurchaseRecording {
    private(set) var records: [GiftCardPurchaseRecord] = []

    func record(_ purchase: GiftCardPurchaseRecord) { records.append(purchase) }
}

// MARK: - Tests

@MainActor
final class GiftCardProviderCardsRelayTests: XCTestCase {

    /// The key `WalletEnvironment.networkKind` reads; a test sets it and tearDown restores it.
    private static let networkKey = "CURRENT_CHAIN_TYPE_KEY"
    private var savedNetwork: Any?

    override func setUp() async throws {
        try await super.setUp()
        savedNetwork = UserDefaults.standard.object(forKey: Self.networkKey)
    }

    override func tearDown() async throws {
        if let savedNetwork {
            UserDefaults.standard.set(savedNetwork, forKey: Self.networkKey)
        } else {
            UserDefaults.standard.removeObject(forKey: Self.networkKey)
        }
        try await super.tearDown()
    }

    private func use(_ network: WalletEnvironment.NetworkKind) {
        UserDefaults.standard.set(network.rawValue, forKey: Self.networkKey)
    }

    /// The providers an explore merchant listing the given provider ids is mapped to.
    private func mappedProviders(_ providerIds: [String]) -> [GiftCardProvider] {
        let infos = providerIds.map { ExplorePointOfUse.Merchant.GiftCardProviderInfo(providerId: $0) }
        return infos.compactMap { $0.provider }
    }

    // MARK: AC-14, explore mapping

    func testCardsRelayProviderIdMapsToCardsRelayOnTestnet() {
        use(.testnet)
        XCTAssertEqual(ExplorePointOfUse.Merchant.GiftCardProviderInfo(providerId: "cardsrelay").provider, .cardsRelay)
    }

    /// The id is compared without case on both sides: the explore data may spell it as Android writes it.
    func testCardsRelayProviderIdInAnyCaseMapsToCardsRelayOnTestnet() {
        use(.testnet)
        for id in ["CardsRelay", "CARDSRELAY", CardsRelayConstants.exploreProviderId.uppercased()] {
            XCTAssertEqual(ExplorePointOfUse.Merchant.GiftCardProviderInfo(providerId: id).provider, .cardsRelay, id)
        }
    }

    func testCardsRelayProviderIdMapsToNoProviderOnMainnet() {
        use(.mainnet)
        XCTAssertNil(ExplorePointOfUse.Merchant.GiftCardProviderInfo(providerId: "cardsrelay").provider)
    }

    func testCardsRelayProviderIdMapsToNoProviderOnDevnet() {
        use(.devnet)
        XCTAssertNil(ExplorePointOfUse.Merchant.GiftCardProviderInfo(providerId: "cardsrelay").provider)
    }

    func testMainnetMerchantListingCardsRelayAndCTXMapsOnlyCTX() {
        use(.mainnet)
        XCTAssertEqual(mappedProviders(["cardsrelay", "ctx"]), [.ctx])
    }

    func testMainnetMerchantListingOnlyCardsRelayMapsNoProvider() {
        use(.mainnet)
        XCTAssertEqual(mappedProviders(["cardsrelay"]), [])
    }

    func testTestnetMerchantListingCardsRelayAndCTXMapsBoth() {
        use(.testnet)
        XCTAssertEqual(mappedProviders(["cardsrelay", "ctx"]), [.cardsRelay, .ctx])
    }

    // MARK: AC-15, the other providers are mapped as before

    func testCTXIsMappedOnEveryNetwork() {
        for network in WalletEnvironment.NetworkKind.allCases {
            use(network)
            XCTAssertEqual(ExplorePointOfUse.Merchant.GiftCardProviderInfo(providerId: "ctx").provider, .ctx)
        }
    }

    // MARK: Provider facts

    func testCardsRelayFacts() {
        XCTAssertEqual(GiftCardProvider.cardsRelay.displayName, "CardsRelay")
        XCTAssertEqual(GiftCardProvider.cardsRelay.logoName, "dashspend.logo")
        XCTAssertNil(GiftCardProvider.cardsRelay.termsUrl)
        XCTAssertNil(GiftCardProvider.cardsRelay.supportEmail)
    }

    // MARK: Factory

    func testFactoryReturnsOneCardsRelayRepository() throws {
        let first = DashSpendRepositoryFactory.shared.create(provider: .cardsRelay)
        let second = DashSpendRepositoryFactory.shared.create(provider: .cardsRelay)
        let firstRepository = try XCTUnwrap(first as? CardsRelayRepository)
        let secondRepository = try XCTUnwrap(second as? CardsRelayRepository)
        XCTAssertTrue(firstRepository === secondRepository)
    }

    // MARK: Purchase seam

    private var testnetCardsRelayMerchant: ExplorePointOfUse {
        ExplorePointOfUse(
            id: 0, name: "Test Merchant",
            category: .merchant(ExplorePointOfUse.Merchant(
                merchantId: "merchant-1", paymentMethod: .giftCard, type: .online, deeplink: nil,
                savingsBasisPoints: 0, denominationsType: "range", denominations: [], redeemType: "online",
                giftCardProviders: [.init(providerId: "cardsrelay", savingsPercentage: 0, denominationsType: "range", sourceId: nil)])),
            active: true, city: nil, territory: nil,
            address1: nil, address2: nil, address3: nil, address4: nil, latitude: nil, longitude: nil,
            website: nil, phone: nil, logoLocation: nil, coverImage: nil, source: nil)
    }

    /// A purchase for CardsRelay ends in an error and pays nothing: ordering is not built yet.
    func testPurchaseForCardsRelayThrowsAndPaysNothing() async throws {
        use(.testnet)
        let payments = RecordingPayments()
        let purchases = RecordingPurchases()
        let rate = GiftCardPaymentGuard.ExchangeRate(price: 40, retrievedAt: Int(Date().timeIntervalSince1970))
        let dependencies = DashSpendPayViewModel.Dependencies(
            ctx: UnusedCTXRepository(), piggyCards: UnusedPiggyCardsRepository(), cardsRelay: UnusedCTXRepository(),
            payments: payments, purchases: purchases)
        let viewModel = DashSpendPayViewModel(
            merchant: testnetCardsRelayMerchant, provider: .cardsRelay, exchangeRate: { rate }, dependencies: dependencies)
        viewModel.sheetDismissalWait = 0.01

        do {
            try viewModel.beginPurchase(price: 25)
            guard case .confirm(let snapshot)? = viewModel.purchaseSheet else {
                XCTFail("the Confirm sheet did not open")
                return
            }
            _ = try await viewModel.purchaseGiftCardAndPay(snapshot)
            XCTFail("a CardsRelay purchase succeeded")
        } catch {
            // Refusing at either step is the required outcome; what must not happen is success.
        }
        XCTAssertEqual(payments.paymentCount, 0)
        XCTAssertTrue(purchases.records.isEmpty)
    }

    private func payViewModel(provider: GiftCardProvider, cardsRelay: any GiftCardProviderSession) -> DashSpendPayViewModel {
        let rate = GiftCardPaymentGuard.ExchangeRate(price: 40, retrievedAt: Int(Date().timeIntervalSince1970))
        let dependencies = DashSpendPayViewModel.Dependencies(
            ctx: UnusedCTXRepository(), piggyCards: UnusedPiggyCardsRepository(), cardsRelay: cardsRelay,
            payments: RecordingPayments(), purchases: RecordingPurchases())
        return DashSpendPayViewModel(merchant: testnetCardsRelayMerchant, provider: provider, exchangeRate: { rate },
                                     dependencies: dependencies)
    }

    /// The CardsRelay sign-in state comes from the session the view model was given (PR #1650 review).
    func testTheCardsRelaySignInStateComesFromTheGivenSession() async {
        use(.testnet)
        let session = UnusedCTXRepository()
        session.isUserSignedIn = true
        let viewModel = payViewModel(provider: .cardsRelay, cardsRelay: session)
        viewModel.subscribeToUpdates()
        for _ in 0..<200 where !viewModel.isUserSignedIn {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertTrue(viewModel.isUserSignedIn, "the view model read another session")
    }

    /// A provider with no support channel offers no support action on an error (PR #1650 review).
    func testOnlyAProviderWithASupportEmailOffersTheSupportAction() {
        use(.testnet)
        XCTAssertNil(payViewModel(provider: .cardsRelay, cardsRelay: UnusedCTXRepository()).contactSupportButtonText)
        XCTAssertNotNil(payViewModel(provider: .ctx, cardsRelay: UnusedCTXRepository()).contactSupportButtonText)
    }
}
