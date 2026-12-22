//
//  MerchantDAOOfferedProvidersTests.swift
//  DashWalletTests
//
//  AC-01, AC-05, AC-10, AC-11: `MerchantDAO` takes one `OfferedGiftCardProviders` snapshot per public call,
//  hides a gift card merchant whose provider rows all name a known provider that is not offered, attaches only
//  the rows of offered providers (in row-id order, with the enabled mark), and keeps one CardsRelay entry.
//
//  Builds without `PIGGYCARDS_ENABLED` (the `dashwallet` target) must keep develop's hiding of PiggyCards-only
//  merchants. The test target cannot compile that path (it imports the `dashpay` host app, which defines the
//  flag), so it has no test here: the reviewer checks that path by reading `merchantQueryFilter`.
//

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

    func testTestnetListsCardsRelayOnlyMerchantWhoseOnlyEntryIsDisabled() throws {
        try addMerchant("cr-disabled")
        try add("cr-disabled", "CardsRelay", savings: 400, active: false)

        let merchant = try XCTUnwrap(try merchants(dao(.testnet))["cr-disabled"])
        XCTAssertEqual(providerIds(merchant), ["CardsRelay"])
        XCTAssertEqual(merchant.giftCardProviders.first?.isEnabled, false)
    }

    func testCardsRelayFilterFindsAMerchantWhoseOnlyCardsRelayEntryIsDisabled() throws {
        try addMerchant("cr-disabled")
        try add("cr-disabled", "CardsRelay", savings: 400, active: false)
        try addMerchant("ctx-only")
        try add("ctx-only", "CTX", savings: 500)

        let listed = try merchants(dao(.testnet), paymentMethods: [.cardsRelay])
        XCTAssertEqual(listed["cr-disabled"]?.giftCardProviders.first?.isEnabled, false)
        XCTAssertNil(listed["ctx-only"], "a merchant without CardsRelay matched the CardsRelay option")
    }

    func testSearchFindsACardsRelayOnlyMerchantByNameWhereCardsRelayIsOffered() throws {
        try addMerchant("Relay Coffee")
        try add("Relay Coffee", "CardsRelay", savings: 400, active: false)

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

    func testUrlRedeemedMerchantIsHiddenForEveryProvider() throws {
        try addMerchant("url-ctx", redeemType: "url")
        try add("url-ctx", "CTX", savings: 500)
        try addMerchant("url-piggy", redeemType: "url")
        try add("url-piggy", "PiggyCards", savings: 300)
        try addMerchant("url-cr", redeemType: "url")
        try add("url-cr", "CardsRelay", savings: 400)

        for network in [WalletEnvironment.NetworkKind.testnet, .mainnet] {
            let listed = try merchants(dao(network))
            XCTAssertNil(listed["url-ctx"], "\(network)")
            XCTAssertNil(listed["url-piggy"], "\(network)")
            XCTAssertNil(listed["url-cr"], "\(network)")
        }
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
