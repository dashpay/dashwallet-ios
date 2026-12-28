//
//  GiftCardProviderEntryTests.swift
//  DashWalletTests
//
//  The explore data can list one provider twice for a merchant (two CTX rows, or PiggyCards under both of its ids).
//  The details row and the pay screen must read the same entry of the chosen provider (AC-03, AC-11): an enabled
//  entry before a disabled one, then its best savings, a tie going to the earlier explore row.
//

import Combine
@testable import dashpay
import XCTest

@MainActor
final class GiftCardProviderEntryTests: XCTestCase {
    private struct Entry {
        var id: String
        var percent: Int
        var type = "min-max"
        var sourceId: String?
        var enabled: Bool? = true
    }

    private static let fixed = String(localized: "Fixed amounts", comment: "DashSpend")
    private static let flexible = String(localized: "Flexible amounts", comment: "DashSpend")

    private func point(_ entries: [Entry]) -> ExplorePointOfUse {
        let merchantData = ExplorePointOfUse.Merchant(
            merchantId: "merchant-k1", paymentMethod: .giftCard, type: .online, deeplink: "https://example.com/gift",
            savingsBasisPoints: 0, denominationsType: "range", denominations: [], redeemType: "online",
            giftCardProviders: entries.map {
                .init(providerId: $0.id, savingsPercentage: $0.percent, denominationsType: $0.type,
                      sourceId: $0.sourceId, isEnabled: $0.enabled)
            })
        return ExplorePointOfUse(
            id: 0, name: "Test Merchant", category: .merchant(merchantData),
            active: true, city: nil, territory: nil,
            address1: nil, address2: nil, address3: nil, address4: nil, latitude: nil, longitude: nil,
            website: nil, phone: nil, logoLocation: nil, coverImage: nil, source: nil)
    }

    private func payViewModel(_ point: ExplorePointOfUse, provider: GiftCardProvider) -> DashSpendPayViewModel {
        DashSpendPayViewModel(merchant: point, provider: provider)
    }

    private final class StubCTX: DashSpendRepository {
        var isUserSignedIn = false
        var isUserSignedInPublisher: AnyPublisher<Bool, Never> { Just(false).eraseToAnyPublisher() }
        var userEmailPublisher: AnyPublisher<String?, Never> { Just(nil).eraseToAnyPublisher() }
        func signUp(email: String) async throws -> Bool { true }
        func login(email: String) async throws -> Bool { true }
        func verifyEmail(code: String) async throws -> Bool { true }
        func logout() {}
    }

    private final class StubCardsRelay: CardsRelaySessionControl {
        @Published var isUserSignedIn = false
        @Published var email: String?
        @Published var isRemovalPending = false
        var isRemovalPendingPublisher: AnyPublisher<Bool, Never> { $isRemovalPending.eraseToAnyPublisher() }
        var isUserSignedInPublisher: AnyPublisher<Bool, Never> { $isUserSignedIn.eraseToAnyPublisher() }
        var userEmailPublisher: AnyPublisher<String?, Never> { $email.eraseToAnyPublisher() }
        func signUp(email: String) async throws -> Bool { true }
        func login(email: String) async throws -> Bool { true }
        func verifyEmail(code: String) async throws -> Bool { true }
        func logout() {}
        func checkSession() async throws {}
        func signOutTarget() -> CardsRelayCallContext { CardsRelayCallContext(walletId: nil, network: .testnet) }
        func signOut(from target: CardsRelayCallContext) async throws {}
    }

    private func detailsViewModel(_ point: ExplorePointOfUse) -> POIDetailsViewModel {
        let dependencies = POIDetailsViewModel.Dependencies(
            ctx: StubCTX(), cardsRelay: StubCardsRelay(),
            canOpenURL: { _ in true }, ctxMerchantEnabled: nil,
            offered: OfferedGiftCardProviders(network: .testnet, piggyCardsRestricted: false))
        return POIDetailsViewModel(merchant: point, dependencies: dependencies)
    }

    private func merchantData(_ point: ExplorePointOfUse) -> ExplorePointOfUse.Merchant {
        guard case .merchant(let m) = point.category else { fatalError("not a merchant") }
        return m
    }

    // MARK: - The one read: `Merchant.entry(for:)`

    func testEntryIsTheProvidersBestSavings() {
        let m = merchantData(point([Entry(id: "ctx", percent: 300, sourceId: "a"),
                                    Entry(id: "cardsrelay", percent: 900),
                                    Entry(id: "ctx", percent: 500, type: "fixed", sourceId: "b")]))
        XCTAssertEqual(m.entry(for: .ctx)?.sourceId, "b")
        XCTAssertEqual(m.entry(for: .cardsRelay)?.savingsPercentage, 900)
    }

    func testEntryTieGoesToTheEarlierExploreRow() {
        let m = merchantData(point([Entry(id: "ctx", percent: 500, sourceId: "first"),
                                    Entry(id: "ctx", percent: 500, sourceId: "second")]))
        XCTAssertEqual(m.entry(for: .ctx)?.sourceId, "first")
    }

    /// A disabled CTX entry with the higher savings loses to an enabled one, as the list label counts enabled entries
    /// only (AC-01); an entry with no enabled mark counts as disabled there too.
    func testEntryPrefersAnEnabledEntryOverABetterDisabledOne() {
        let m = merchantData(point([Entry(id: "ctx", percent: 1000, sourceId: "disabled", enabled: false),
                                    Entry(id: "ctx", percent: 500, sourceId: "enabled"),
                                    Entry(id: "ctx", percent: 900, sourceId: "unknown", enabled: nil)]))
        XCTAssertEqual(m.entry(for: .ctx)?.sourceId, "enabled")
    }

    /// With no enabled entry, the best of the disabled ones, a tie to the earlier row.
    func testEntryAmongDisabledEntriesIsTheBestSavings() {
        let m = merchantData(point([Entry(id: "piggycards", percent: 200, sourceId: "low", enabled: false),
                                    Entry(id: "piggy cards", percent: 800, sourceId: "high", enabled: false),
                                    Entry(id: "piggycards", percent: 800, sourceId: "later", enabled: false)]))
        XCTAssertEqual(m.entry(for: .piggyCards)?.sourceId, "high")
    }

    func testEntryIsNilForAProviderWithNoEntry() {
        let m = merchantData(point([Entry(id: "ctx", percent: 500)]))
        XCTAssertNil(m.entry(for: .cardsRelay))
        XCTAssertNil(m.entry(for: .piggyCards))
    }

    func testEntryReadsPiggyCardsUnderBothIds() {
        let m = merchantData(point([Entry(id: "piggycards", percent: 200, sourceId: "low"),
                                    Entry(id: "piggy cards", percent: 800, sourceId: "high")]))
        XCTAssertEqual(m.entry(for: .piggyCards)?.sourceId, "high")
    }

    // MARK: - The details screen reads the same entry

    /// Every shown row carries the values of `entry(for:)`, whatever the row order of the explore data.
    func testDetailsRowsCarryTheEntryOfEachProvider() async {
        let merchant = point([Entry(id: "piggy cards", percent: 200), Entry(id: "ctx", percent: 300),
                              Entry(id: "cardsrelay", percent: 1000, type: "fixed"),
                              Entry(id: "ctx", percent: 500, type: "fixed"), Entry(id: "piggycards", percent: 800)])
        let vm = detailsViewModel(merchant)
        await Task.yield()
        let m = merchantData(merchant)
        for provider in vm.sortedProviders {
            let entry = m.entry(for: provider)
            XCTAssertEqual(vm.supportedProviders[provider]?.discount, entry?.savingsPercentage, "\(provider)")
            XCTAssertEqual(vm.supportedProviders[provider]?.isFixed,
                           entry?.denominationsType == DenominationType.Fixed.rawValue, "\(provider)")
        }
        XCTAssertEqual(vm.sortedProviders, [.piggyCards, .ctx, .cardsRelay])
        XCTAssertEqual(vm.providerRowState(for: .ctx)?.statusText, Self.fixed)
    }

    /// CardsRelay can be chosen exactly when its entry is enabled.
    func testCardsRelayChoosableFollowsItsEntry() {
        func merchant(_ enabled: Bool?) -> ExplorePointOfUse {
            let data = ExplorePointOfUse.Merchant(
                merchantId: "merchant-k1", paymentMethod: .giftCard, type: .online, deeplink: nil,
                savingsBasisPoints: 0, denominationsType: "range", denominations: [], redeemType: "online",
                giftCardProviders: [.init(providerId: "cardsrelay", savingsPercentage: 500,
                                          denominationsType: "min-max", sourceId: nil, isEnabled: enabled)])
            return ExplorePointOfUse(
                id: 0, name: "Test Merchant", category: .merchant(data), active: true, city: nil, territory: nil,
                address1: nil, address2: nil, address3: nil, address4: nil, latitude: nil, longitude: nil,
                website: nil, phone: nil, logoLocation: nil, coverImage: nil, source: nil)
        }
        XCTAssertTrue(detailsViewModel(merchant(true)).isChoosable(.cardsRelay))
        XCTAssertFalse(detailsViewModel(merchant(false)).isChoosable(.cardsRelay))
        XCTAssertFalse(detailsViewModel(merchant(nil)).isChoosable(.cardsRelay))
    }

    // MARK: - The pay screen reads the entry the details row shows

    /// CTX 3% range first, CTX 5% fixed second: the details show «Fixed amounts», «-5%»; the pay screen opens as
    /// fixed at 5% with the second row's card, not with the first row.
    func testPayScreenReadsTheBestCTXEntryNotTheFirst() {
        let merchant = point([Entry(id: "ctx", percent: 300, sourceId: "ctx-range"),
                              Entry(id: "ctx", percent: 500, type: "fixed", sourceId: "ctx-fixed")])
        let pay = payViewModel(merchant, provider: .ctx)
        XCTAssertEqual(pay.sourceId, "ctx-fixed")
        XCTAssertTrue(pay.isFixedDenomination)
        XCTAssertEqual(pay.savingsFraction, Decimal(500) / Decimal(10000))
    }

    /// The details row and the pay screen both take the enabled CTX entry, not a disabled one with higher savings.
    func testDetailsAndPayScreenSkipABetterDisabledEntry() async {
        let merchant = point([Entry(id: "ctx", percent: 1000, type: "fixed", sourceId: "ctx-disabled", enabled: false),
                              Entry(id: "ctx", percent: 500, sourceId: "ctx-enabled")])
        let vm = detailsViewModel(merchant)
        await Task.yield()
        XCTAssertEqual(vm.supportedProviders[.ctx]?.discount, 500)
        XCTAssertEqual(vm.providerRowState(for: .ctx)?.statusText, Self.flexible)

        let pay = payViewModel(merchant, provider: .ctx)
        XCTAssertEqual(pay.sourceId, "ctx-enabled")
        XCTAssertFalse(pay.isFixedDenomination)
        XCTAssertEqual(pay.savingsFraction, Decimal(500) / Decimal(10000))
    }

    /// Equal savings: the earlier explore row, on the pay screen as on the details row.
    func testPayScreenTakesTheEarlierRowOnATie() {
        let fixedFirst = point([Entry(id: "ctx", percent: 500, type: "fixed", sourceId: "ctx-fixed"),
                                Entry(id: "ctx", percent: 500, sourceId: "ctx-range")])
        let fixedPay = payViewModel(fixedFirst, provider: .ctx)
        XCTAssertEqual(fixedPay.sourceId, "ctx-fixed")
        XCTAssertTrue(fixedPay.isFixedDenomination)

        let rangeFirst = point([Entry(id: "ctx", percent: 500, sourceId: "ctx-range"),
                                Entry(id: "ctx", percent: 500, type: "fixed", sourceId: "ctx-fixed")])
        let rangePay = payViewModel(rangeFirst, provider: .ctx)
        XCTAssertEqual(rangePay.sourceId, "ctx-range")
        XCTAssertFalse(rangePay.isFixedDenomination)
    }

    /// PiggyCards under both explore ids: the pay screen reads the better one (its card too), whichever id it carries.
    func testPayScreenReadsTheBestPiggyCardsEntryUnderEitherId() {
        let merchant = point([Entry(id: "piggycards", percent: 200, sourceId: "piggy-a"),
                              Entry(id: "ctx", percent: 300, sourceId: "ctx-a"),
                              Entry(id: "piggy cards", percent: 800, type: "fixed", sourceId: "piggy-b")])
        let pay = payViewModel(merchant, provider: .piggyCards)
        XCTAssertEqual(pay.sourceId, "piggy-b")
        XCTAssertTrue(pay.isFixedDenomination)
        XCTAssertEqual(pay.savingsFraction, Decimal(800) / Decimal(10000))
    }
}
