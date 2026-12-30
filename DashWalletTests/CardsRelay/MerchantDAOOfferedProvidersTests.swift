//
//  MerchantDAOOfferedProvidersTests.swift
//  DashWalletTests
//
//  AC-01, AC-05, AC-10, AC-11: `MerchantDAO` takes one `OfferedGiftCardProviders` snapshot per public call,
//  hides a gift card merchant with provider rows of known providers and no active offered one, attaches only
//  the rows of offered providers (in row-id order, with the enabled mark), and keeps one CardsRelay entry.
//  MO-1183: a provider option matches only an active entry, also beside «Pay with Dash»; the card type filter,
//  the discount sort and the list label read the shown entries of the providers in the filter.
//
//  Builds without `PIGGYCARDS_ENABLED` (the `dashwallet` target) must keep develop's hiding of PiggyCards-only
//  merchants. The test target cannot compile that path (it imports the `dashpay` host app, which defines the
//  flag), so it has no test here: the reviewer checks that path by reading `merchantQueryFilter`.
//

import CoreLocation
import XCTest
@testable import dashpay

final class MerchantDAOOfferedProvidersTests: XCTestCase {
    private typealias Merchant = ExploreFixtureDatabase.MerchantRow
    private typealias Provider = ExploreFixtureDatabase.ProviderRow

    private var fixture: ExploreFixtureDatabase!

    override func setUpWithError() throws {
        try super.setUpWithError()
        fixture = try ExploreFixtureDatabase()
    }

    override func tearDownWithError() throws {
        fixture.remove()
        fixture = nil
        try super.tearDownWithError()
    }

    // MARK: Helpers

    private func dao(_ network: WalletEnvironment.NetworkKind, restricted: Bool = false) -> MerchantDAO {
        MerchantDAO(dbConnection: fixture.connection, offeredProviders: {
            OfferedGiftCardProviders(network: network, piggyCardsRestricted: restricted)
        })
    }

    private func addMerchant(_ id: String, redeemType: String? = nil) throws {
        try fixture.add(Merchant(merchantId: id, name: id, redeemType: redeemType))
    }

    private func add(_ merchantId: String, _ provider: String, savings: Int = 0, denominations: String = "fixed",
                     sourceId: String? = nil, active: Bool = true, activeIsNull: Bool = false) throws {
        try fixture.add(Provider(merchantId: merchantId, provider: provider, savingsBasisPoints: savings,
                                 denominationsType: denominations, sourceId: sourceId, active: active,
                                 activeIsNull: activeIsNull))
    }

    /// The list call the explore screens use; online merchants carry no coordinates.
    private func merchants(_ dao: MerchantDAO, query: String? = nil,
                           paymentMethods: [PointOfUseListFilters.SpendingOptions]? = nil)
        throws -> [String: ExplorePointOfUse.Merchant] {
        let done = expectation(description: "merchant query")
        var result: Swift.Result<PaginationResult<ExplorePointOfUse>, Error>?
        dao.allMerchants(by: query, in: nil, userPoint: nil, paymentMethods: paymentMethods, sortBy: nil, territory: nil,
                         denominationType: nil) {
            result = $0
            done.fulfill()
        }
        wait(for: [done], timeout: 10)
        let page = try XCTUnwrap(result).get()
        var byId: [String: ExplorePointOfUse.Merchant] = [:]
        for merchant in page.items.compactMap({ $0.merchant }) {
            byId[merchant.merchantId] = merchant
        }
        return byId
    }

    private func providerIds(_ merchant: ExplorePointOfUse.Merchant?) -> [String] {
        merchant?.giftCardProviders.map { $0.providerId } ?? []
    }

    // MARK: Visibility (AC-10, AC-01)

    func testMainnetListsCardsRelayOnlyMerchant() throws {
        try addMerchant("cr-only")
        try add("cr-only", "CardsRelay", savings: 400)

        let merchant = try XCTUnwrap(try merchants(dao(.mainnet))["cr-only"])
        XCTAssertEqual(providerIds(merchant), ["CardsRelay"])
    }

    func testDevnetHidesCardsRelayOnlyMerchant() throws {
        try addMerchant("cr-only")
        try add("cr-only", "CardsRelay", savings: 400)

        XCTAssertNil(try merchants(dao(.devnet))["cr-only"])
    }

    func testDevnetWithPiggyCardsAllowedKeepsPiggyCardsAndCardsRelayMerchantWithPiggyCardsEntryOnly() throws {
        try addMerchant("piggy-cr")
        try add("piggy-cr", "PiggyCards", savings: 300)
        try add("piggy-cr", "CardsRelay", savings: 400)

        let merchant = try XCTUnwrap(try merchants(dao(.devnet))["piggy-cr"])
        XCTAssertEqual(providerIds(merchant), ["PiggyCards"])
    }

    func testDevnetWithPiggyCardsRestrictedHidesPiggyCardsAndCardsRelayMerchant() throws {
        try addMerchant("piggy-cr")
        try add("piggy-cr", "PiggyCards", savings: 300)
        try add("piggy-cr", "CardsRelay", savings: 400)

        XCTAssertNil(try merchants(dao(.devnet, restricted: true))["piggy-cr"])
    }

    func testDevnetKeepsCTXAndCardsRelayMerchantWithCTXEntryOnly() throws {
        try addMerchant("ctx-cr")
        try add("ctx-cr", "CTX", savings: 500)
        try add("ctx-cr", "CardsRelay", savings: 400)

        let merchant = try XCTUnwrap(try merchants(dao(.devnet))["ctx-cr"])
        XCTAssertEqual(providerIds(merchant), ["CTX"])
    }

    // MARK: A provider option matches active entries only (MO-1183)

    func testProviderOptionMatchesAnActiveEntryOnlyForEveryProvider() throws {
        for (option, provider) in [(PointOfUseListFilters.SpendingOptions.ctx, "CTX"),
                                   (.piggyCards, "PiggyCards"),
                                   (.cardsRelay, "CardsRelay")] {
            try addMerchant("\(provider)-active")
            try add("\(provider)-active", provider)
            try addMerchant("\(provider)-disabled")
            try add("\(provider)-disabled", provider, active: false)
            try addMerchant("\(provider)-unreadable")
            try add("\(provider)-unreadable", provider, activeIsNull: true)

            let listed = try merchants(dao(.testnet), paymentMethods: [option])
            XCTAssertEqual(Set(listed.keys), ["\(provider)-active"], provider)
        }
    }

    func testDisabledEntryDoesNotMatchBesideAnActiveEntryOfAnotherProvider() throws {
        try addMerchant("ctx-cr")
        try add("ctx-cr", "CTX", savings: 500)
        try add("ctx-cr", "CardsRelay", savings: 400, active: false)

        XCTAssertNil(try merchants(dao(.testnet), paymentMethods: [.cardsRelay])["ctx-cr"])
        XCTAssertNotNil(try merchants(dao(.testnet), paymentMethods: [.ctx])["ctx-cr"])
    }

    func testOneActiveCardsRelayRowAmongDisabledOnesMatches() throws {
        try addMerchant("cr-two")
        try add("cr-two", "CardsRelay", sourceId: "off", active: false)
        try add("cr-two", "CardsRelay", sourceId: "on")

        XCTAssertNotNil(try merchants(dao(.testnet), paymentMethods: [.cardsRelay])["cr-two"])
    }

    // MARK: A gift card merchant with no active entry is not listed (MO-1183)

    func testMerchantWithNoActiveEntryIsNotListedOrFoundBySearch() throws {
        try addMerchant("cr-disabled")
        try add("cr-disabled", "CardsRelay", active: false)
        try addMerchant("ctx-unreadable")
        try add("ctx-unreadable", "CTX", activeIsNull: true)
        try addMerchant("all-disabled")
        try add("all-disabled", "CTX", active: false)
        try add("all-disabled", "CardsRelay", active: false)

        let options: [[PointOfUseListFilters.SpendingOptions]?] = [nil, [.ctx, .piggyCards, .cardsRelay],
                                                                  [.dash, .ctx, .piggyCards, .cardsRelay]]
        for methods in options {
            XCTAssertEqual(Set(try merchants(dao(.testnet), paymentMethods: methods).keys), [], "\(String(describing: methods))")
        }
        XCTAssertNil(try merchants(dao(.testnet), query: "disabled")["cr-disabled"])
    }

    func testDisabledEntryStaysOnAMerchantThatHasAnActiveOne() throws {
        try addMerchant("ctx-cr")
        try add("ctx-cr", "CTX", savings: 500)
        try add("ctx-cr", "CardsRelay", savings: 400, active: false)

        let merchant = try XCTUnwrap(try merchants(dao(.testnet))["ctx-cr"])
        XCTAssertEqual(providerIds(merchant), ["CTX", "CardsRelay"])
        XCTAssertEqual(merchant.giftCardProviders.last?.isEnabled, false)
    }

    func testAnActiveEntryOfAProviderNotOfferedDoesNotKeepTheMerchant() throws {
        try addMerchant("ctx-off-cr-on")
        try add("ctx-off-cr-on", "CTX", active: false)
        try add("ctx-off-cr-on", "CardsRelay")

        XCTAssertNotNil(try merchants(dao(.testnet))["ctx-off-cr-on"])
        XCTAssertNil(try merchants(dao(.devnet))["ctx-off-cr-on"])
    }

    // MARK: Dash with a provider subset (MO-1183)

    func testDashWithAProviderSubsetListsDashMerchantsAndThatProvidersMerchantsOnly() throws {
        try fixture.add(Merchant(merchantId: "dash", name: "dash", paymentMethod: "dash"))
        try addMerchant("ctx-only")
        try add("ctx-only", "CTX")
        try addMerchant("piggy-only")
        try add("piggy-only", "PiggyCards")
        try addMerchant("cr-only")
        try add("cr-only", "CardsRelay")
        try addMerchant("no-provider")

        XCTAssertEqual(Set(try merchants(dao(.testnet), paymentMethods: [.dash, .ctx]).keys), ["dash", "ctx-only"])
        XCTAssertEqual(Set(try merchants(dao(.testnet), paymentMethods: [.dash, .piggyCards, .cardsRelay]).keys),
                       ["dash", "piggy-only", "cr-only"])
        XCTAssertEqual(Set(try merchants(dao(.testnet),
                                         paymentMethods: [.dash, .ctx, .piggyCards, .cardsRelay]).keys),
                       ["dash", "ctx-only", "piggy-only", "cr-only", "no-provider"])
    }

    // MARK: Card type and discount follow the providers in the filter (MO-1183)

    private func listed(_ methods: [PointOfUseListFilters.SpendingOptions]?,
                        sortBy: PointOfUseListFilters.SortBy? = nil,
                        type: PointOfUseListFilters.DenominationType? = nil,
                        userPoint: CLLocationCoordinate2D? = nil) throws -> [ExplorePointOfUse.Merchant] {
        let done = expectation(description: "merchant query")
        var result: Swift.Result<PaginationResult<ExplorePointOfUse>, Error>?
        // Held until the wait ends: the query keeps only a weak reference to its DAO.
        let listDAO = dao(.testnet)
        listDAO.allMerchants(by: nil, in: nil, userPoint: userPoint, paymentMethods: methods, sortBy: sortBy,
                         territory: nil, denominationType: type) {
            result = $0
            done.fulfill()
        }
        wait(for: [done], timeout: 10)
        return try XCTUnwrap(result).get().items.compactMap { $0.merchant }
    }

    func testCardTypeIsReadFromTheActiveEntryOfAProviderInTheFilter() throws {
        // The fixture's merchant-level type is left as it is: the entries decide.
        try addMerchant("mixed")
        try add("mixed", "CTX", denominations: "fixed")
        try add("mixed", "PiggyCards", denominations: "min-max")
        try add("mixed", "CardsRelay", denominations: "min-max", active: false)

        XCTAssertEqual(try listed([.ctx], type: .fixed).map { $0.merchantId }, ["mixed"])
        XCTAssertEqual(try listed([.ctx], type: .flexible).map { $0.merchantId }, [])
        XCTAssertEqual(try listed([.piggyCards], type: .flexible).map { $0.merchantId }, ["mixed"])
        XCTAssertEqual(try listed([.piggyCards], type: .fixed).map { $0.merchantId }, [])
        XCTAssertEqual(try listed([.cardsRelay], type: .flexible).map { $0.merchantId }, [])
        XCTAssertEqual(try listed(nil, type: .flexible).map { $0.merchantId }, ["mixed"])
    }

    func testMajorRangeEntryIsFlexible() throws {
        try addMerchant("major")
        try add("major", "CTX", denominations: "min-max-major")

        XCTAssertEqual(try listed([.ctx], type: .flexible).map { $0.merchantId }, ["major"])
        XCTAssertEqual(try listed([.ctx], type: .fixed).map { $0.merchantId }, [])
    }

    /// The sort and the label fall back alike when the merchant has no shown entry: here a disabled known row
    /// beside one of a provider the app does not know.
    func testListLabelFallsBackToTheMerchantDiscountWithoutAShownEntry() throws {
        try fixture.add(Merchant(merchantId: "unknown", name: "unknown", savingsBasisPoints: 700))
        try add("unknown", "SomeoneElse", savings: 100)
        try add("unknown", "CTX", savings: 500, active: false)

        XCTAssertEqual(try listed(nil).map { MerchantListSavings.text(for: $0) },
                       [MerchantListSavings.text(basisPoints: 700)])
    }

    func testCardsRelayMajorRangeEntryIsShownBeforeAFixedOne() throws {
        try addMerchant("cr")
        try add("cr", "CardsRelay", savings: 100, denominations: "fixed")
        try add("cr", "CardsRelay", savings: 900, denominations: "min-max-major")

        XCTAssertEqual(try listed([.cardsRelay], type: .flexible).map { MerchantListSavings.text(for: $0) },
                       [MerchantListSavings.text(basisPoints: 900)])
        XCTAssertEqual(try listed([.cardsRelay], type: .fixed).map { $0.merchantId }, [])
    }

    /// A row tied to no merchant changes nothing for the others: neither their visibility nor their card type.
    func testProviderRowWithoutAMerchantChangesNoOtherMerchant() throws {
        try addMerchant("no-provider")
        try fixture.add(Provider(merchantId: nil, provider: "CTX", savingsBasisPoints: 100,
                                 denominationsType: "fixed", sourceId: nil, active: true, activeIsNull: false))

        XCTAssertEqual(try listed(nil).map { $0.merchantId }, ["no-provider"])
        XCTAssertEqual(try listed(nil, type: .fixed).map { $0.merchantId }, ["no-provider"])
    }

    /// With the user's position the query groups a merchant's locations; the sort and the card type still read
    /// its entries.
    func testDiscountSortAndCardTypeOfAMerchantWithSeveralLocations() throws {
        for latitude in [40.0, 41.0] {
            try fixture.add(Merchant(merchantId: "chain", name: "chain", type: "physical",
                                     latitude: latitude, longitude: -74.0))
        }
        try add("chain", "CTX", savings: 100, denominations: "min-max")
        try addMerchant("web")
        try add("web", "CTX", savings: 500, denominations: "fixed")
        let here = CLLocationCoordinate2D(latitude: 41.0, longitude: -74.0)

        XCTAssertEqual(try listed([.ctx], sortBy: .discount, userPoint: here).map { $0.merchantId }, ["web", "chain"])
        XCTAssertEqual(try listed([.ctx], type: .flexible, userPoint: here).map { $0.merchantId }, ["chain"])
        XCTAssertEqual(try listed([.ctx], type: .fixed, userPoint: here).map { $0.merchantId }, ["web"])
    }

    /// With one card type checked, the label and the «Discount» sort read only the cards of that type.
    func testDiscountFollowsTheCheckedCardType() throws {
        try addMerchant("mixed")
        try add("mixed", "CTX", savings: 500, denominations: "fixed")
        try add("mixed", "PiggyCards", savings: 100, denominations: "min-max")
        try addMerchant("range")
        try add("range", "CTX", savings: 300, denominations: "min-max-major")
        let label = MerchantListSavings.text(basisPoints:)

        let flexible = try listed(nil, sortBy: .discount, type: .flexible)
        XCTAssertEqual(flexible.map { $0.merchantId }, ["range", "mixed"])
        XCTAssertEqual(flexible.map { MerchantListSavings.text(for: $0) }, [label(300), label(100)])

        let fixed = try listed(nil, sortBy: .discount, type: .fixed)
        XCTAssertEqual(fixed.map { MerchantListSavings.text(for: $0) }, [label(500)])

        let both = try listed(nil, sortBy: .discount)
        XCTAssertEqual(both.map { $0.merchantId }, ["mixed", "range"])
    }

    /// A provider's card is the one its details row shows; its other rows do not speak for it under a card type.
    func testCheckedCardTypeDoesNotReachAProvidersOtherRows() throws {
        try addMerchant("two-rows")
        try add("two-rows", "CTX", savings: 500, denominations: "fixed")
        try add("two-rows", "CTX", savings: 100, denominations: "min-max")
        try add("two-rows", "PiggyCards", savings: 200, denominations: "min-max")

        XCTAssertEqual(try listed(nil, type: .flexible).map { MerchantListSavings.text(for: $0) },
                       [MerchantListSavings.text(basisPoints: 200)])
    }

    /// Dash payment needs no provider, so disabled rows do not hide a Dash merchant.
    func testDashMerchantWithOnlyDisabledRowsStaysListed() throws {
        try fixture.add(Merchant(merchantId: "dash", name: "dash", paymentMethod: "dash"))
        try add("dash", "CTX", active: false)

        XCTAssertEqual(try listed(nil).map { $0.merchantId }, ["dash"])
    }

    func testDiscountSortAndListLabelFollowTheProvidersInTheFilter() throws {
        try addMerchant("a")
        try add("a", "CTX", savings: 100)
        try add("a", "PiggyCards", savings: 900)
        try add("a", "CardsRelay", savings: 2000, active: false)
        try addMerchant("b")
        try add("b", "CTX", savings: 500)
        try add("b", "PiggyCards", savings: 200)

        let ctx = try listed([.ctx], sortBy: .discount)
        XCTAssertEqual(ctx.map { $0.merchantId }, ["b", "a"])
        XCTAssertEqual(ctx.map { MerchantListSavings.text(for: $0) },
                       [500, 100].map { MerchantListSavings.text(basisPoints: $0) })
        let all = try listed(nil, sortBy: .discount)
        XCTAssertEqual(all.map { $0.merchantId }, ["a", "b"])
        XCTAssertEqual(all.map { MerchantListSavings.text(for: $0) },
                       [900, 500].map { MerchantListSavings.text(basisPoints: $0) })
    }

    func testCardTypeAndDiscountSortReadTheShownEntryOfSeveral() throws {
        // CardsRelay is shown by its `min-max` entry with the lowest savings, CTX by its best one.
        try addMerchant("cr")
        try add("cr", "CardsRelay", savings: 900, denominations: "fixed")
        try add("cr", "CardsRelay", savings: 800, denominations: "min-max")
        try add("cr", "CardsRelay", savings: 200, denominations: "min-max")
        try addMerchant("other")
        try add("other", "CardsRelay", savings: 500)
        try addMerchant("ctx")
        try add("ctx", "CTX", savings: 100, denominations: "min-max")
        try add("ctx", "CTX", savings: 300, denominations: "fixed")

        XCTAssertEqual(try listed([.cardsRelay], sortBy: .discount).map { $0.merchantId }, ["other", "cr"])
        XCTAssertEqual(try listed([.cardsRelay], type: .fixed).map { $0.merchantId }, ["other"])
        XCTAssertEqual(try listed([.cardsRelay], type: .flexible).map { $0.merchantId }, ["cr"])
        XCTAssertEqual(try listed([.ctx], type: .fixed).map { $0.merchantId }, ["ctx"])
        XCTAssertEqual(try listed([.ctx], type: .flexible).map { $0.merchantId }, [])
    }

    func testSearchFindsACardsRelayOnlyMerchantByNameWhereCardsRelayIsOffered() throws {
        try addMerchant("Relay Coffee")
        try add("Relay Coffee", "CardsRelay", savings: 400)

        XCTAssertNotNil(try merchants(dao(.testnet), query: "Coffee")["Relay Coffee"])
        XCTAssertNotNil(try merchants(dao(.mainnet), query: "Coffee")["Relay Coffee"])
        XCTAssertNil(try merchants(dao(.devnet), query: "Coffee")["Relay Coffee"])
    }

    func testMerchantWithNoProviderRowsIsListedOnEveryNetwork() throws {
        try addMerchant("no-provider")

        for network in WalletEnvironment.NetworkKind.allCases {
            let merchant = try XCTUnwrap(try merchants(dao(network))["no-provider"], "\(network)")
            XCTAssertEqual(providerIds(merchant), [], "\(network)")
        }
    }

    func testMerchantWithUnknownProviderTextOnlyIsListedAndTheRowIgnored() throws {
        try addMerchant("unknown-provider")
        try add("unknown-provider", "SomeoneElse", savings: 100)

        for network in WalletEnvironment.NetworkKind.allCases {
            let merchant = try XCTUnwrap(try merchants(dao(network))["unknown-provider"], "\(network)")
            XCTAssertEqual(providerIds(merchant), [], "\(network)")
        }
    }

    func testUnknownProviderRowIsIgnoredBesideAKnownOne() throws {
        try addMerchant("ctx-unknown")
        try add("ctx-unknown", "SomeoneElse", savings: 100)
        try add("ctx-unknown", "CTX", savings: 500)

        let merchant = try XCTUnwrap(try merchants(dao(.devnet))["ctx-unknown"])
        XCTAssertEqual(providerIds(merchant), ["CTX"])
    }

    /// develop shows url-redeemed merchants (they open in an in-app browser, #1541), so only the
    /// offered-provider rule hides one.
    func testUrlRedeemedMerchantIsNotHiddenForItsRedeemType() throws {
        try addMerchant("url-ctx", redeemType: "url")
        try add("url-ctx", "CTX", savings: 500)
        try addMerchant("url-piggy", redeemType: "url")
        try add("url-piggy", "PiggyCards", savings: 300)
        try addMerchant("url-cr", redeemType: "url")
        try add("url-cr", "CardsRelay", savings: 400)

        let testnet = try merchants(dao(.testnet))
        XCTAssertNotNil(testnet["url-ctx"])
        XCTAssertNotNil(testnet["url-piggy"])
        XCTAssertNotNil(testnet["url-cr"])

        XCTAssertNotNil(try merchants(dao(.mainnet))["url-cr"])

        let devnet = try merchants(dao(.devnet))
        XCTAssertNotNil(devnet["url-ctx"])
        XCTAssertNil(devnet["url-cr"], "CardsRelay is not offered on devnet")
    }

    // MARK: Enrichment (enabled mark, row-id order)

    func testEnabledMarkComesFromTheRowsActiveColumn() throws {
        try addMerchant("marks")
        try add("marks", "CTX", savings: 500, active: true)
        try add("marks", "PiggyCards", savings: 300, active: false)
        try add("marks", "CardsRelay", savings: 400, activeIsNull: true)

        let merchant = try XCTUnwrap(try merchants(dao(.testnet))["marks"])
        let marks = Dictionary(uniqueKeysWithValues: merchant.giftCardProviders.map { ($0.providerId, $0.isEnabled) })
        XCTAssertEqual(marks["CTX"], .some(true))
        XCTAssertEqual(marks["PiggyCards"], .some(false))
        // `.some(nil)`: the entry is present and its mark is unreadable, never defaulted to enabled or disabled.
        XCTAssertEqual(marks["CardsRelay"], .some(nil))
        XCTAssertEqual(merchant.giftCardProviders.count, 3)
    }

    func testProviderEntriesFollowRowIdOrder() throws {
        try addMerchant("ordered")
        try add("ordered", "PiggyCards", savings: 300)
        try add("ordered", "CTX", savings: 500)

        let merchant = try XCTUnwrap(try merchants(dao(.devnet))["ordered"])
        XCTAssertEqual(providerIds(merchant), ["PiggyCards", "CTX"])
    }

    // MARK: One CardsRelay entry per merchant (AC-05)

    func testTwoCardsRelayRowsGiveOneEntryAndTheDuplicateNote() throws {
        try addMerchant("cr-two")
        try add("cr-two", "CardsRelay", savings: 400, denominations: "fixed", sourceId: "fixed-1")
        try add("cr-two", "CardsRelay", savings: 600, denominations: "min-max", sourceId: "range-1")

        let merchant = try XCTUnwrap(try merchants(dao(.testnet))["cr-two"])
        XCTAssertEqual(merchant.giftCardProviders.count, 1)
        XCTAssertEqual(merchant.giftCardProviders.first?.sourceId, "range-1")
        XCTAssertEqual(merchant.duplicateNote,
                       CardsRelayEntryPicker.DuplicateNote(keptKind: .range, keptIsEnabled: true, droppedCount: 1))
    }

    func testKeptEntryIsTheOneTheEntryPickerKeeps() throws {
        // A disabled range entry loses to an enabled fixed one; of two enabled fixed entries the lower savings
        // wins; a full tie keeps the first row.
        try addMerchant("cr-order")
        try add("cr-order", "CardsRelay", savings: 100, denominations: "min-max", sourceId: "disabled-range",
                active: false)
        try add("cr-order", "CardsRelay", savings: 700, denominations: "fixed", sourceId: "fixed-high")
        try add("cr-order", "CardsRelay", savings: 300, denominations: "fixed", sourceId: "fixed-low-a")
        try add("cr-order", "CardsRelay", savings: 300, denominations: "fixed", sourceId: "fixed-low-b")

        let merchant = try XCTUnwrap(try merchants(dao(.testnet))["cr-order"])
        XCTAssertEqual(merchant.giftCardProviders.map { $0.sourceId }, ["fixed-low-a"])
        XCTAssertEqual(merchant.duplicateNote,
                       CardsRelayEntryPicker.DuplicateNote(keptKind: .fixed, keptIsEnabled: true, droppedCount: 3))
    }

    func testTwoCardsRelayRowsBesideCTXKeepCTXAndOneCardsRelayEntry() throws {
        try addMerchant("ctx-cr-two")
        try add("ctx-cr-two", "CTX", savings: 500, sourceId: "ctx-1")
        try add("ctx-cr-two", "CardsRelay", savings: 400, sourceId: "cr-1")
        try add("ctx-cr-two", "CardsRelay", savings: 200, sourceId: "cr-2")

        let merchant = try XCTUnwrap(try merchants(dao(.testnet))["ctx-cr-two"])
        XCTAssertEqual(providerIds(merchant).filter { $0 == "CardsRelay" }.count, 1)
        XCTAssertEqual(providerIds(merchant).filter { $0 == "CTX" }.count, 1)
        XCTAssertEqual(merchant.giftCardProviders.first { $0.providerId == "CardsRelay" }?.sourceId, "cr-2")
        XCTAssertEqual(merchant.duplicateNote?.droppedCount, 1)
    }

    func testOneCardsRelayRowGivesNoNote() throws {
        try addMerchant("cr-one")
        try add("cr-one", "CardsRelay", savings: 400, sourceId: "cr-1")

        let merchant = try XCTUnwrap(try merchants(dao(.testnet))["cr-one"])
        XCTAssertEqual(merchant.giftCardProviders.count, 1)
        XCTAssertNil(merchant.duplicateNote)
    }
}
