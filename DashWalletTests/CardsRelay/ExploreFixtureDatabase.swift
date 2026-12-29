//
//  ExploreFixtureDatabase.swift
//  DashWalletTests
//

import Foundation
import SQLite
@testable import dashpay

/// A throwaway explore database in a temp directory, holding the `merchant` and `gift_card_providers`
/// tables with the columns `MerchantDAO` reads. Tests add rows, build a `MerchantDAO` over `connection`
/// and call `remove()` in tearDown.
final class ExploreFixtureDatabase {
    struct MerchantRow {
        var merchantId: String
        var name: String
        var paymentMethod = "gift card"
        var type = "online"
        var active = true
        var redeemType: String?
        var denominationsType: String? = "fixed"
        var savingsBasisPoints = 0
        var territory = "NY"
        var latitude: Double?
        var longitude: Double?
    }

    struct ProviderRow {
        /// Nil for a row the explore data ties to no merchant; the column is nullable.
        var merchantId: String?
        var provider: String
        var savingsBasisPoints = 0
        var denominationsType = "fixed"
        var sourceId: String?
        var active = true
        /// Stores NULL in `active` (an unreadable mark); wins over `active`.
        var activeIsNull = false
    }

    let url: URL
    let connection = ExploreDatabaseConnection()
    private let db: Connection
    private var nextMerchantRowId: Int64 = 1

    init() throws {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("explore-fixture-\(UUID().uuidString).sqlite")
        db = try Connection(url.path)
        try db.execute("""
            CREATE TABLE merchant (
                id INTEGER PRIMARY KEY,
                merchantId TEXT,
                name TEXT,
                active INTEGER DEFAULT 1,
                city TEXT,
                territory TEXT,
                address1 TEXT,
                address2 TEXT,
                address3 TEXT,
                address4 TEXT,
                latitude REAL,
                longitude REAL,
                website TEXT,
                phone TEXT,
                logoLocation TEXT,
                coverImage TEXT,
                type TEXT,
                source TEXT,
                paymentMethod TEXT,
                deeplink TEXT,
                savingsPercentage INTEGER,
                denominationsType TEXT,
                redeemType TEXT
            );
            CREATE TABLE gift_card_providers (
                id INTEGER PRIMARY KEY,
                merchantId TEXT,
                provider TEXT,
                savingsPercentage INTEGER,
                denominationsType TEXT,
                sourceId TEXT,
                active INTEGER DEFAULT 1
            );
            """)
        connection.db = db
    }

    func add(_ merchant: MerchantRow) throws {
        try db.run("""
            INSERT INTO merchant (id, merchantId, name, active, territory, latitude, longitude, logoLocation,
                                  type, source, paymentMethod, savingsPercentage, denominationsType, redeemType)
            VALUES (?, ?, ?, ?, ?, ?, ?, '', ?, 'fixture', ?, ?, ?, ?)
            """,
            nextMerchantRowId, merchant.merchantId, merchant.name, merchant.active ? 1 : 0, merchant.territory,
            merchant.latitude, merchant.longitude, merchant.type, merchant.paymentMethod,
            merchant.savingsBasisPoints, merchant.denominationsType, merchant.redeemType)
        nextMerchantRowId += 1
    }

    func add(_ provider: ProviderRow) throws {
        try db.run("""
            INSERT INTO gift_card_providers
                (merchantId, provider, savingsPercentage, denominationsType, sourceId, active)
            VALUES (?, ?, ?, ?, ?, ?)
            """,
            provider.merchantId, provider.provider, provider.savingsBasisPoints, provider.denominationsType,
            provider.sourceId, provider.activeIsNull ? nil : (provider.active ? 1 : 0))
    }

    func remove() {
        connection.db = nil
        try? FileManager.default.removeItem(at: url)
    }
}
