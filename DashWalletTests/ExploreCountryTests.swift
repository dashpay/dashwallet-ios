//
//  Created for Dash Wallet.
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

import SQLite
import XCTest
@testable import dashpay

final class ExploreCountryTests: XCTestCase {
    private let savedCountryKey = "kExploreSelectedCountryKey"

    override func setUp() {
        super.setUp()
        UserDefaults.standard.removeObject(forKey: savedCountryKey)
    }

    override func tearDown() {
        UserDefaults.standard.removeObject(forKey: savedCountryKey)
        super.tearDown()
    }

    // MARK: - Codes

    func testCodeAcceptsOnlyTwoLetters() {
        XCTAssertEqual(ExploreCountry.code(" gb "), "GB")
        XCTAssertEqual(ExploreCountry.code("US"), "US")
        XCTAssertNil(ExploreCountry.code(nil))
        XCTAssertNil(ExploreCountry.code(""))
        XCTAssertNil(ExploreCountry.code("USA"))
        XCTAssertNil(ExploreCountry.code("U1"))
        XCTAssertNil(ExploreCountry.code("U'"))
        XCTAssertNil(ExploreCountry.code("ÅÄ"))
    }

    func testFilterSQLIsBuiltOnlyFromAValidCode() {
        XCTAssertEqual(ExploreCountry.filterSQL(for: "gb"),
                       "(country IS NULL OR TRIM(country) = '' OR UPPER(TRIM(country)) = 'GB')")
        XCTAssertNil(ExploreCountry.filterSQL(for: "GB' OR '1'='1"))
        XCTAssertNil(ExploreCountry.filterSQL(for: ""))
    }

    func testSavedCountryRoundTripsAndRejectsGarbage() {
        XCTAssertNil(ExploreCountry.saved)

        ExploreCountry.saved = "ca"
        XCTAssertEqual(ExploreCountry.saved, "CA")

        ExploreCountry.saved = "not a country"
        XCTAssertNil(ExploreCountry.saved)
    }

    // MARK: - PiggyCards

    func testPiggyCardsIsOfferedOnlyForUSDollarCards() {
        XCTAssertTrue(merchant(country: nil, currency: nil).allowsPiggyCards)
        XCTAssertTrue(merchant(country: "US", currency: "USD").allowsPiggyCards)
        XCTAssertTrue(merchant(country: "us", currency: " usd ").allowsPiggyCards)
        XCTAssertFalse(merchant(country: "GB", currency: "GBP").allowsPiggyCards)
        XCTAssertFalse(merchant(country: "US", currency: "CAD").allowsPiggyCards)
        XCTAssertFalse(merchant(country: "CA", currency: "USD").allowsPiggyCards)
        XCTAssertTrue(merchant(country: "  ", currency: "USD").allowsPiggyCards)
        XCTAssertFalse(merchant(country: "GBR", currency: "USD").allowsPiggyCards)
        XCTAssertFalse(merchant(country: "GB!", currency: nil).allowsPiggyCards)
    }

    func testProvidersCopyKeepsCountryAndCurrency() {
        let copy = merchant(country: "GB", currency: "GBP").with(giftCardProviders: [])

        XCTAssertEqual(copy.country, "GB")
        XCTAssertEqual(copy.currency, "GBP")
    }

    // MARK: - Details note

    func testDetailsNoteKeepsTheUSSentenceForUSAndUnlabelledCards() {
        let usText = POIDetailsView.countryRestrictionText(for: "US")

        XCTAssertEqual(POIDetailsView.countryRestrictionText(for: nil), usText)
        XCTAssertEqual(POIDetailsView.countryRestrictionText(for: ""), usText)
        XCTAssertNotEqual(POIDetailsView.countryRestrictionText(for: "GB"), usText)
        XCTAssertEqual(POIDetailsView.countryRestrictionText(for: "GB")?
            .contains(ExploreCountry.displayName(for: "GB")), true)
        XCTAssertNil(POIDetailsView.countryRestrictionText(for: "GBR"))
    }

    // MARK: - Queries on a schema 5 file

    func testWithNoCountryPickedEveryCountryIsListed() throws {
        let dao = try makeDAO(withCountryColumns: true)

        XCTAssertEqual(names(online(dao, country: nil)).sorted(), ["Bakery", "Books (GB)", "Books (US)", "Coffee"])
    }

    func testSameNamedMerchantsAreOrderedByPreferredCountryThenUS() throws {
        XCTAssertEqual(try booksOrder(preferred: nil), ["books-us", "books-ca", "books-gb"])
        XCTAssertEqual(try booksOrder(preferred: "US"), ["books-us", "books-ca", "books-gb"])
        XCTAssertEqual(try booksOrder(preferred: "gb"), ["books-gb", "books-us", "books-ca"])
        XCTAssertEqual(try booksOrder(preferred: "x'; DROP TABLE merchant; --"), ["books-us", "books-ca", "books-gb"])
    }

    func testPickedCountryListsItsMerchantsAndThoseWithoutACountry() throws {
        let dao = try makeDAO(withCountryColumns: true)

        XCTAssertEqual(names(online(dao, country: "GB")), ["Bakery", "Books (GB)", "Coffee"])
        XCTAssertEqual(names(online(dao, country: "US")), ["Bakery", "Books (US)", "Coffee"])
    }

    func testCountryWithoutMerchantsStillListsRowsWithoutACountry() throws {
        let dao = try makeDAO(withCountryColumns: true)

        XCTAssertEqual(names(online(dao, country: "FR")), ["Bakery", "Coffee"])
    }

    func testAllTabAppliesTheSameCountryFilter() throws {
        let dao = try makeDAO(withCountryColumns: true)
        let done = expectation(description: "all")
        var result: [ExplorePointOfUse] = []

        dao.allMerchants(by: nil, in: nil, userPoint: nil, paymentMethods: nil, sortBy: .name, territory: nil,
                         country: "GB", denominationType: nil) { response in
            result = (try? response.get().items) ?? []
            done.fulfill()
        }
        wait(for: [done], timeout: 5)

        XCTAssertEqual(names(result), ["Bakery", "Books (GB)", "Coffee"])
    }

    func testCountriesListsDistinctCodes() throws {
        let dao = try makeDAO(withCountryColumns: true)

        XCTAssertEqual(countries(dao), ["GB", "US"])
    }

    func testRowsCarryCountryAndCurrency() throws {
        let dao = try makeDAO(withCountryColumns: true)
        let books = online(dao, country: "GB").first { $0.merchant?.merchantId == "books-gb" }

        XCTAssertEqual(books?.merchant?.country, "GB")
        XCTAssertEqual(books?.merchant?.currency, "GBP")
    }

    func testPiggyCardsIsNotOfferedForANonUSRow() throws {
        let dao = try makeDAO(withCountryColumns: true)
        let books = online(dao, country: "GB").first { $0.merchant?.merchantId == "books-gb" }

        XCTAssertEqual(books?.merchant?.giftCardProviders.map(\.providerId), ["CTX"])
    }

    func testNonUSRowSoldOnlyByPiggyCardsIsNotListed() throws {
        let dao = try makeDAO(withCountryColumns: true)

        XCTAssertFalse(names(online(dao, country: nil)).contains("Toys"))
        XCTAssertFalse(names(online(dao, country: "GB")).contains("Toys"))
    }

    func testRowsNameTheirCountryOnlyWhenTheDatabaseHoldsSeveral() throws {
        _ = online(try makeDAO(withCountryColumns: true), country: nil)
        drainMainQueue()
        XCTAssertTrue(ExploreCountry.listsSeveralCountries)

        _ = online(try makeDAO(withCountryColumns: true, onlyUS: true), country: nil)
        drainMainQueue()
        XCTAssertFalse(ExploreCountry.listsSeveralCountries)

        _ = online(try makeDAO(withCountryColumns: true), country: nil)
        _ = online(try makeDAO(withCountryColumns: false), country: nil)
        drainMainQueue()
        XCTAssertFalse(ExploreCountry.listsSeveralCountries)
    }

    private func drainMainQueue() {
        let drained = expectation(description: "main queue")
        DispatchQueue.main.async { drained.fulfill() }
        wait(for: [drained], timeout: 5)
    }

    // MARK: - Country shared between tabs

    func testPickedCountryIsSavedAndSharedWithTabsThatOfferIt() {
        let online = segment(tag: 0, offersCountry: true)
        let nearby = segment(tag: 1, offersCountry: false)
        let all = segment(tag: 2, offersCountry: true)
        let model = PointOfUseListModel(segments: [online, nearby, all], initialFilters: .defaults(sortBy: .name))
        model.setFilters(.defaults(sortBy: .distance), for: nearby)
        model.setFilters(.defaults(sortBy: .name), for: all)

        var picked = PointOfUseListFilters.defaults(sortBy: .name)
        picked.country = "GB"
        model.apply(filters: picked)

        XCTAssertEqual(ExploreCountry.saved, "GB")
        XCTAssertEqual(model.filters(for: all)?.country, "GB")
        XCTAssertNil(model.filters(for: nearby)?.country)

        model.resetFilters()

        XCTAssertNil(ExploreCountry.saved)
        XCTAssertNil(model.filters(for: all)?.country)
    }

    func testTabWithoutTheCountryFilterNeverSavesOne() {
        ExploreCountry.saved = "CA"
        let nearby = segment(tag: 1, offersCountry: false)
        let model = PointOfUseListModel(segments: [nearby], initialFilters: .defaults(sortBy: .distance))
        XCTAssertNil(model.filters?.country)

        var filters = PointOfUseListFilters.defaults(sortBy: .distance)
        filters.country = "GB"
        model.apply(filters: filters)
        XCTAssertEqual(ExploreCountry.saved, "CA")

        model.resetFilters()
        XCTAssertEqual(ExploreCountry.saved, "CA")
    }

    func testSavedCountryIsRestoredWhenTheListOpens() {
        ExploreCountry.saved = "GB"
        let model = PointOfUseListModel(segments: [segment(tag: 0, offersCountry: true)],
                                        initialFilters: .defaults(sortBy: .name))

        XCTAssertEqual(model.filters?.country, "GB")
    }

    func testFlexibleAmountsFilterKeepsWholeNumberRanges() throws {
        let dao = try makeDAO(withCountryColumns: true)
        let done = expectation(description: "flexible")
        var result: [ExplorePointOfUse] = []

        dao.onlineMerchants(query: nil, onlineOnly: true, userPoint: nil, sortBy: .name, paymentMethods: nil,
                            country: nil, denominationType: .flexible) { response in
            result = (try? response.get().items) ?? []
            done.fulfill()
        }
        wait(for: [done], timeout: 5)

        XCTAssertEqual(names(result).sorted(), ["Bakery", "Coffee"])
    }

    func testInstallingSchema5ForgetsTheSchema4Versions() {
        for key in ExploreDatabaseSyncManager.legacyVersionKeys {
            UserDefaults.standard.set(1_700_000_000.0, forKey: key)
        }

        ExploreDatabaseSyncManager.forgetLegacyDatabaseVersions()

        for key in ExploreDatabaseSyncManager.legacyVersionKeys {
            XCTAssertNil(UserDefaults.standard.object(forKey: key), key)
        }
    }

    func testASchema4FileIsComparedWithTheSchema4Version() {
        let v5Keys = ["kExploreDatabaseLastVersionV5_Mainnet", "kExploreDatabaseLastVersionV5_Testnet"]
        for key in v5Keys {
            UserDefaults.standard.set(2_000_000_000.0, forKey: key)
        }
        UserDefaults.standard.set(1_700_000_000.0, forKey: ExploreDatabaseSyncManager.legacyVersionKey(network: "testnet"))
        defer {
            for key in v5Keys + ExploreDatabaseSyncManager.legacyVersionKeys {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }

        let manager = ExploreDatabaseSyncManager.share
        XCTAssertEqual(manager.installedVersion(network: "testnet", schema: 4), 1_700_000_000.0)
        XCTAssertEqual(manager.installedVersion(network: "testnet", schema: 5), 2_000_000_000.0)
    }

    func testTheSchema5VersionIsReadForTheNetworkAsked() {
        UserDefaults.standard.set(1_800_000_000.0, forKey: "kExploreDatabaseLastVersionV5_Mainnet")
        UserDefaults.standard.set(1_900_000_000.0, forKey: "kExploreDatabaseLastVersionV5_Testnet")
        defer {
            UserDefaults.standard.removeObject(forKey: "kExploreDatabaseLastVersionV5_Mainnet")
            UserDefaults.standard.removeObject(forKey: "kExploreDatabaseLastVersionV5_Testnet")
        }

        let manager = ExploreDatabaseSyncManager.share
        XCTAssertEqual(manager.installedVersion(network: "mainnet", schema: 5), 1_800_000_000.0)
        XCTAssertEqual(manager.installedVersion(network: "testnet", schema: 5), 1_900_000_000.0)
    }

    func testAFallbackFileNeverReplacesANewerSchema() {
        XCTAssertTrue(ExploreDatabaseSyncManager.isDowngrade(incoming: 4, installed: 5))
        XCTAssertFalse(ExploreDatabaseSyncManager.isDowngrade(incoming: 5, installed: 4))
        XCTAssertFalse(ExploreDatabaseSyncManager.isDowngrade(incoming: 5, installed: 5))
    }

    // MARK: - Queries on a schema 4 file

    func testFileWithoutCountryColumnIgnoresThePickedCountry() throws {
        let dao = try makeDAO(withCountryColumns: false)

        XCTAssertEqual(names(online(dao, country: "GB")).filter { $0 != "Toys" }.sorted(),
                       ["Bakery", "Books (GB)", "Books (US)", "Coffee"])
        XCTAssertEqual(countries(dao), [])
        XCTAssertNil(online(dao, country: nil).first?.merchant?.country)
    }

    func testFileWithCountryButNoCurrencyColumnIsReadAsSchema4() throws {
        let dao = try makeDAO(withCountryColumns: false, countryColumnOnly: true)

        XCTAssertEqual(names(online(dao, country: "GB")).filter { $0 != "Toys" }.sorted(),
                       ["Bakery", "Books (GB)", "Books (US)", "Coffee"])
        XCTAssertEqual(countries(dao), [])
    }

    func testOnlyAFileWithBothCountryColumnsIsSchema5() throws {
        for (columns, expected) in [("", false), (", country TEXT", false), (", currency TEXT", false),
                                    (", country TEXT, currency TEXT", true)] {
            let db = try Connection(.inMemory)
            try db.execute("CREATE TABLE merchant (merchantId TEXT\(columns))")
            XCTAssertEqual(ExploreDatabaseConnection.hasSchema5Columns(db), expected, columns)
        }
    }

    func testOnlyAFileWithAMerchantTableIsInstalled() throws {
        let dir = try temporaryDirectory()
        let garbage = dir.appendingPathComponent("garbage.db")
        try Data("not a database".utf8).write(to: garbage)
        let empty = dir.appendingPathComponent("empty.db")
        _ = try Connection(empty.path)
        let catalog = dir.appendingPathComponent("catalog.db")
        try Connection(catalog.path).execute("CREATE TABLE merchant (merchantId TEXT)")

        XCTAssertFalse(ExploreDatabaseConnection.hasMerchantTable(at: dir.appendingPathComponent("missing.db")))
        XCTAssertFalse(ExploreDatabaseConnection.hasMerchantTable(at: garbage))
        XCTAssertFalse(ExploreDatabaseConnection.hasMerchantTable(at: empty))
        XCTAssertTrue(ExploreDatabaseConnection.hasMerchantTable(at: catalog))
    }

    func testAFailedReplacementKeepsTheWorkingDatabase() throws {
        let dir = try temporaryDirectory()
        let live = dir.appendingPathComponent("explore.db")
        try Data("working".utf8).write(to: live)

        XCTAssertThrowsError(try ExploreDatabaseSyncManager.replaceDatabase(
            at: live, with: dir.appendingPathComponent("missing.db")))

        XCTAssertEqual(try Data(contentsOf: live), Data("working".utf8))
    }

    func testReplacementInstallsTheStagedDatabase() throws {
        let dir = try temporaryDirectory()
        let live = dir.appendingPathComponent("explore.db")
        let staged = dir.appendingPathComponent("staged.db")
        try Data("old".utf8).write(to: live)
        try Data("new".utf8).write(to: staged)

        try ExploreDatabaseSyncManager.replaceDatabase(at: live, with: staged)

        XCTAssertEqual(try Data(contentsOf: live), Data("new".utf8))
    }

    private func temporaryDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    // MARK: - Filters screen

    @MainActor
    func testPickerIsHiddenUntilTheDatabaseHoldsTwoCountries() {
        let one = filtersViewModel(countries: ["US"])
        let two = filtersViewModel(countries: ["GB", "US"])
        let loaded = expectation(description: "countries loaded")
        DispatchQueue.main.async { loaded.fulfill() }
        wait(for: [loaded], timeout: 5)

        XCTAssertFalse(one.showCountry)
        XCTAssertTrue(two.showCountry)
    }

    @MainActor
    func testPickedCountryReachesTheBuiltFilters() {
        let viewModel = filtersViewModel(countries: ["GB", "US"])
        XCTAssertNil(viewModel.buildFilters()?.country)

        viewModel.selectedCountry = "GB"
        XCTAssertEqual(viewModel.buildFilters()?.country, "GB")
        XCTAssertTrue(viewModel.canReset)

        viewModel.resetFilters()
        XCTAssertNil(viewModel.buildFilters()?.country)
    }

    @MainActor
    func testTabWithoutTheCountryGroupNeverFiltersByCountry() {
        var filters = PointOfUseListFilters.defaults(sortBy: .distance)
        filters.country = "GB"
        let viewModel = MerchantFiltersViewModel(filters: filters, filterGroups: [.sortBy, .territory])

        XCTAssertFalse(viewModel.showCountry)
        XCTAssertNil(viewModel.buildFilters()?.country)
    }

    func testAppliedFiltersTextNamesTheCountry() {
        var filters = PointOfUseListFilters()
        filters.country = "GB"

        XCTAssertEqual(filters.appliedFiltersLocalizedString, ExploreCountry.displayName(for: "GB"))
    }

    // MARK: - Helpers

    private func merchant(country: String?, currency: String?) -> ExplorePointOfUse.Merchant {
        ExplorePointOfUse.Merchant(merchantId: "m", paymentMethod: .giftCard, type: .online, deeplink: nil,
                                   savingsBasisPoints: 0, denominationsType: "fixed", redeemType: "barcode",
                                   country: country, currency: currency)
    }

    @MainActor
    private func filtersViewModel(countries: [String]) -> MerchantFiltersViewModel {
        MerchantFiltersViewModel(filters: .defaults(sortBy: .name),
                                 filterGroups: [.sortBy, .paymentType, .denominationType, .country],
                                 countriesDataSource: { completion in completion(.success(countries)) },
                                 sortOptions: [.name, .discount])
    }

    private func segment(tag: Int, offersCountry: Bool) -> PointOfUseListSegment {
        PointOfUseListSegment(tag: tag, title: "Segment \(tag)", showMap: false, showLocationServiceSettings: false,
                              showReversedLocation: false, dataProvider: PointOfUseDataProvider(),
                              filterGroups: offersCountry ? [.sortBy, .country] : [.sortBy, .territory],
                              territoriesDataSource: nil, sortOptions: [.name, .distance])
    }

    private func names(_ items: [ExplorePointOfUse]) -> [String] {
        items.map { item in
            switch item.merchant?.merchantId {
            case "books-gb": return "Books (GB)"
            case "books-us": return "Books (US)"
            default: return item.name
            }
        }
    }

    private func booksOrder(preferred: String?) throws -> [String] {
        let db = try Connection(.inMemory)
        try db.execute("""
            CREATE TABLE merchant (merchantId TEXT, country TEXT);
            INSERT INTO merchant VALUES ('books-gb', 'GB'), ('books-ca', ' ca '), ('books-us', 'US');
            """)

        return try db.prepare("SELECT merchantId FROM merchant ORDER BY \(ExploreCountry.orderSQL(preferred: preferred))")
            .compactMap { $0[0] as? String }
    }

    private func online(_ dao: MerchantDAO, country: String?) -> [ExplorePointOfUse] {
        let done = expectation(description: "online")
        var result: [ExplorePointOfUse] = []

        dao.onlineMerchants(query: nil, onlineOnly: true, userPoint: nil, sortBy: .name, paymentMethods: nil,
                            country: country, denominationType: nil) { response in
            result = (try? response.get().items) ?? []
            done.fulfill()
        }
        wait(for: [done], timeout: 5)

        return result
    }

    private func countries(_ dao: MerchantDAO) -> [String] {
        let done = expectation(description: "countries")
        var result: [String] = []

        dao.countries { response in
            result = (try? response.get()) ?? ["failed"]
            done.fulfill()
        }
        wait(for: [done], timeout: 5)

        return result
    }

    private func makeDAO(withCountryColumns: Bool, onlyUS: Bool = false, countryColumnOnly: Bool = false) throws -> MerchantDAO {
        let connection = ExploreDatabaseConnection()
        let db = try Connection(.inMemory)
        let countryColumns = countryColumnOnly ? ", `country` TEXT"
            : withCountryColumns ? ", `country` TEXT, `currency` TEXT" : ""

        try db.execute("""
            CREATE TABLE `merchant` (`deeplink` TEXT, `plusCode` TEXT, `addDate` TEXT, `updateDate` TEXT,
                `paymentMethod` TEXT, `merchantId` TEXT, `redeemType` TEXT, `savingsPercentage` INTEGER,
                `denominationsType` TEXT, `id` INTEGER PRIMARY KEY AUTOINCREMENT NOT NULL, `active` INTEGER DEFAULT 1,
                `name` TEXT, `address1` TEXT, `address2` TEXT, `address3` TEXT, `address4` TEXT, `latitude` REAL,
                `longitude` REAL, `website` TEXT, `phone` TEXT, `territory` TEXT, `city` TEXT, `source` TEXT,
                `sourceId` TEXT, `logoLocation` TEXT, `googleMaps` TEXT, `coverImage` TEXT, `type` TEXT\(countryColumns));
            CREATE TABLE `gift_card_providers` (`id` INTEGER PRIMARY KEY AUTOINCREMENT NOT NULL, `merchantId` TEXT NOT NULL,
                `provider` TEXT NOT NULL, `redeemType` TEXT NOT NULL, `savingsPercentage` INTEGER NOT NULL,
                `active` INTEGER NOT NULL, `denominationsType` TEXT NOT NULL, `sourceId` TEXT NOT NULL);
            """)

        let rows: [(id: String, name: String, payment: String, country: String?, currency: String?)] = [
            ("books-us", "Books", "gift card", "US", "USD"),
            ("books-gb", "Books", "gift card", "GB", "GBP"),
            ("coffee", "Coffee", "dash", nil, nil),
            ("bakery", "Bakery", "gift card", " ", nil),
            ("toys-gb", "Toys", "gift card", "GB", "GBP"),
        ].filter { !onlyUS || $0.country != "GB" }

        for row in rows {
            if withCountryColumns {
                try db.run("""
                    INSERT INTO merchant (merchantId, name, paymentMethod, type, redeemType, savingsPercentage,
                        denominationsType, source, country, currency)
                    VALUES (?, ?, ?, 'online', 'barcode', 100, ?, 'CTX', ?, ?)
                    """, row.id, row.name, row.payment, row.id == "bakery" ? "min-max-major" : "fixed",
                           row.country, row.currency)
            } else {
                try db.run("""
                    INSERT INTO merchant (merchantId, name, paymentMethod, type, redeemType, savingsPercentage,
                        denominationsType, source)
                    VALUES (?, ?, ?, 'online', 'barcode', 100, 'fixed', 'CTX')
                    """, row.id, row.name, row.payment)
            }

            guard row.payment == "gift card" else { continue }

            for provider in row.id == "toys-gb" ? ["PiggyCards"] : ["CTX", "PiggyCards"] {
                try db.run("""
                    INSERT INTO gift_card_providers (merchantId, provider, redeemType, savingsPercentage, active,
                        denominationsType, sourceId)
                    VALUES (?, ?, 'barcode', 100, 1, 'fixed', ?)
                    """, row.id, provider, row.id)
            }
        }

        connection.db = db
        return MerchantDAO(dbConnection: connection)
    }
}
