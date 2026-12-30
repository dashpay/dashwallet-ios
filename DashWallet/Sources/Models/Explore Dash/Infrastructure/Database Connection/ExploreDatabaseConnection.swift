//
//  Created by Pavel Tikhonenko
//  Copyright © 2022 Dash Core Group. All rights reserved.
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

import Foundation
import SQLite

private let logger = AppLogger(category: "explore-database-connection")

// MARK: - ExploreDatabaseConnectionError

enum ExploreDatabaseConnectionError: Error {
    case fileNotFound
}

// MARK: - ExploreDatabaseConnection

let kExploreDashDatabaseName = "explore.db"

// MARK: - ExploreDatabaseConnection

class ExploreDatabaseConnection {
    var db: Connection!
    /// Set while `db` is the in-memory stand-in: it has no tables, so every
    /// query on it fails.
    private var isInMemory = false

    #if DEBUG || Testflight
    /// Guards the test-merchant seeding so it runs at most once per session.
    /// Seeding drops and recreates the FTS sync triggers; doing that repeatedly
    /// (on every connect + every sync notification) transiently invalidates the
    /// schema, making merchant SELECTs fail with
    /// "malformed database schema ... trigger ... already exists" → "No Results Found".
    private var didInsertTestMerchants = false
    #endif

    init() {
        // Release the file before the sync manager overwrites it — SQLite corrupts a database that
        // is replaced on disk underneath a live connection. Queries return [] while db is nil.
        NotificationCenter.default.addObserver(forName: ExploreDatabaseSyncManager.databaseWillBeUpdatedNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            self?.db = nil
        }

        NotificationCenter.default.addObserver(forName: ExploreDatabaseSyncManager.databaseHasBeenUpdatedNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            try? self?.connect()

            // Add test merchant after database sync for TestFlight builds
            #if DEBUG || Testflight
            // The database was just replaced on disk (a version update, or a re-download
            // forced by a mainnet/testnet switch), so the file may no longer contain the
            // test merchants even though they were seeded earlier this session. Clear the
            // once-per-session guard so seeding re-evaluates against the new file; the
            // count check inside `addPiggyCardsTestMerchants` still avoids redundant
            // trigger churn when they are already present.
            self?.didInsertTestMerchants = false
            self?.addTestMerchantAfterSync()
            #endif
        }
    }
    
    /// The `gift_card_providers` columns `MerchantDAO` selects or filters on, lower case (SQLite names are
    /// case-insensitive).
    private static let providerColumns: Set<String> = [
        "merchantid", "provider", "savingspercentage", "denominationstype", "sourceid", "active",
    ]

    /// Whether the file at `url` lacks something the app reads: no `merchant` table, `merchant.merchantId`
    /// INTEGER (the old schema; the current one is TEXT), or no `gift_card_providers` table with every column
    /// `MerchantDAO` reads (`active` is the enabled mark of each provider entry). A file that cannot be read
    /// counts as outdated.
    static func hasOutdatedSchema(at url: URL) -> Bool {
        do {
            // Read-only: the file may be the live one, and a check must not write to it.
            let db = try Connection(url.path, readonly: true)
            let query = "SELECT sql FROM sqlite_master WHERE type='table' AND name='merchant'"

            guard let row = try db.prepare(query).failableNext(), let sql = row[0] as? String else { return true }
            if sql.contains("merchantId` INTEGER") || sql.contains("merchantId INTEGER") { return true }

            // `failableNext()` throws a read error instead of trapping on it, as the iterator would.
            var found: Set<String> = []
            let columns = try db.prepare("PRAGMA table_info(gift_card_providers)")
            while let column = try columns.failableNext() {
                if let name = column[1] as? String { found.insert(name.lowercased()) }
            }
            return !providerColumns.isSubset(of: found)
        } catch {
            logger.warning("ExploreDatabaseConnection: schema not read: \(error)")
            // If we can't check, assume it might be old to be safe
            return true
        }
    }

    func connect() throws {
        db = nil

        guard let dbPath = dbPath() else {
            // No database found - this is expected if we're waiting for v3 download
            // Create an in-memory database to prevent crashes
            try useInMemoryStandIn()
            return
        }

        do {
            db = try Connection(dbPath)
            isInMemory = false

            // Add test merchant on initial connection for TestFlight builds
            #if DEBUG || Testflight
            // Use a small delay to ensure database is fully connected
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                self?.insertTestMerchant()
            }
            #endif

            // QA build only: not under DEBUG || Testflight, because the TestFlight workflow builds
            // the Release configuration, where that flag is not set.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let db = self?.db else { return }
                self?.addCTXCountryTestMerchants(db: db)
            }
        } catch {
            logger.error("ExploreDatabaseConnection: connect failed: \(error)")
            // Fallback to in-memory database if connection fails
            try useInMemoryStandIn()
        }
    }

    /// Points `db` at an empty in-memory database: the stand-in used while
    /// the downloaded database is missing or cannot be opened.
    func useInMemoryStandIn() throws {
        db = try Connection(.inMemory)
        isInMemory = true
    }

    private func dbPath() -> String? {
        let downloadedPath = FileManager.documentsDirectoryURL.appendingPathComponent(kExploreDashDatabaseName).path

        return FileManager.default.fileExists(atPath: downloadedPath) ? downloadedPath : nil
    }

    /// `operation` names the failed query on the failure line, e.g. "atm items".
    func execute<Item: RowDecodable>(query: QueryType, operation: String) throws -> [Item] {
        guard db != nil else {
            logNoConnection(operation: operation)
            return []
        }
        
        do {
            return try db.prepareRowIterator(query).map { Item(row: $0) }
        } catch {
            // If query fails (e.g., table doesn't exist in in-memory db), return empty array
            logQueryFailure(error, operation: operation)
            return []
        }
    }

    func execute<Item: RowDecodable>(query: String, operation: String) throws -> [Item] {
        guard db != nil else {
            logNoConnection(operation: operation)
            return []
        }

        do {
            return try db.prepareRowIterator(query).map { Item(row: $0) }
        } catch {
            // If query fails (e.g., table doesn't exist in in-memory db), return empty array
            logQueryFailure(error, operation: operation)
            return []
        }
    }

    /// A failure on the in-memory stand-in is Transient (the database swap
    /// ends it), so it is a warning; on the downloaded database it is an error.
    func logQueryFailure(_ error: Error, operation: String) {
        if isInMemory {
            logger.warning(
                "ExploreDatabaseConnection: query failed on the in-memory stand-in (\(operation, privacy: .public)): \(error)")
        } else {
            logger.error("ExploreDatabaseConnection: query failed (\(operation, privacy: .public)): \(error)")
        }
    }

    /// Transient: the database is being opened or replaced.
    func logNoConnection(operation: String) {
        logger.warning("ExploreDatabaseConnection: no connection (\(operation, privacy: .public))")
    }

    #if DEBUG || Testflight
    private func addTestMerchantAfterSync() {
        // Wait a bit to ensure database is fully ready after sync
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            self?.insertTestMerchant()
        }
    }

    private func insertTestMerchant() {
        logger.debug("🎯 ExploreDatabaseConnection: Adding test merchants...")

        guard let db = self.db else {
            logger.debug("🎯 ExploreDatabaseConnection: Database not ready yet")
            return
        }

        addPiggyCardsTestMerchants(db: db)
    }
    #endif

    // QA build only (qa/ctx-gift-cards, MO-1205): CTX staging's test merchants of other countries,
    // from explore-v5-testnet.db, so QA can buy in other currencies before v5 is published.
    // Each row copies the testnet "Mock Sync Variable Url" / "Mock Sync Fixed Url" row with the
    // country's CTX id, so nothing is added where those rows are absent (mainnet).
    private let ctxCountryTestMerchants: [(country: String, variableId: String, fixedId: String)] = [
        ("AU", "fe87f4b0-6b34-4863-9f3e-efa46bee59d9", "c562b183-5f83-4177-bebe-95c2129b3c31"),
        ("BH", "9c2c86e5-232c-4ca1-a532-644f76eda6f3", "97acd2a3-efbc-471d-bd16-73bca76cdafe"),
        ("CA", "d81f4bf6-6387-4c73-89c5-5f10e11c1803", "accec09c-8291-4768-819a-7a8036c8b175"),
        ("CH", "6b525bd9-a6be-4d22-bfc9-ad507cc262d7", "451596fa-e85c-408c-a584-e585c03ba1e5"),
        ("CL", "5db386af-a388-44b9-9777-a0904ebe6ffd", "f9508065-41b0-41de-b5d0-3d9c5be8b1f2"),
        ("DE", "11288683-97f9-4c82-bf07-970e1f0ce5e2", "e49b7e05-51e3-491c-b880-049e846bf4ac"),
        ("GB", "0fb1839f-ba80-4008-96cb-22d25c25a1b1", "7d6edd73-e6e7-4acd-9931-b07f68df04c6"),
        ("IN", "8a32f210-3d27-4773-83ed-152aead6c165", "0e9df1b5-3bb1-49dd-a98d-4bc6814d69fe"),
        ("JO", "7c0b7a25-b6f6-44ca-8043-45bd44615c10", "2d179972-13af-44a9-b0f7-19518af55834"),
        ("KW", "270b7a19-f41d-4f73-a99c-68f2f8d4516f", "fdb0771c-b086-4317-ab70-bb57a784e136"),
    ]

    private func addCTXCountryTestMerchants(db: Connection) {
        guard !WalletEnvironment.isMainnet else { return }

        let seeds = ctxCountryTestMerchants.flatMap { c in
            [(id: c.variableId, name: "Mock \(c.country) Sync Variable Url", template: "Mock Sync Variable Url"),
             (id: c.fixedId, name: "Mock \(c.country) Sync Fixed Url", template: "Mock Sync Fixed Url")]
        }
        let allIds = seeds.map { "'\($0.id)'" }.joined(separator: ", ")

        do {
            if let count = try db.scalar(
                "SELECT COUNT(*) FROM merchant WHERE source = 'CTX' AND merchantId IN (\(allIds))"
            ) as? Int64, count >= Int64(seeds.count) {
                return
            }

            let columns = try db.prepare("PRAGMA table_info(merchant)")
                .compactMap { $0[1] as? String }
                .filter { !["id", "merchantId", "sourceId", "name"].contains($0) }
                .map { "`\($0)`" }
                .joined(separator: ", ")

            // The merchant table's FTS triggers index the inserted names for search.
            try db.transaction {
                try db.run("DELETE FROM gift_card_providers WHERE provider = 'CTX' AND merchantId IN (\(allIds))")
                try db.run("DELETE FROM merchant WHERE source = 'CTX' AND merchantId IN (\(allIds))")

                for row in seeds {
                    let template = "(SELECT merchantId FROM merchant WHERE source = 'CTX' AND name = '\(row.template)' LIMIT 1)"
                    try db.run("""
                        INSERT INTO merchant (merchantId, sourceId, name, \(columns))
                        SELECT '\(row.id)', '\(row.id)', '\(row.name)', \(columns)
                        FROM merchant WHERE merchantId = \(template) LIMIT 1
                    """)
                    try db.run("""
                        INSERT INTO gift_card_providers
                            (merchantId, provider, redeemType, savingsPercentage, active, denominationsType, sourceId)
                        SELECT '\(row.id)', provider, redeemType, savingsPercentage, active, denominationsType, '\(row.id)'
                        FROM gift_card_providers WHERE provider = 'CTX' AND merchantId = \(template) LIMIT 1
                    """)
                }
            }
            logger.debug("CTX country test merchants added")
        } catch {
            logger.warning("Error adding CTX country test merchants: \(error)")
        }
    }

    #if DEBUG || Testflight
    private struct PiggyCardsTestMerchant {
        let merchantId: String
        let name: String
        let sourceId: String
        let merchantSavings: Int
        let merchantDenomType: String
        let providerSavings: Int
        let providerDenomType: String
        let logo: String
        let website: String
        let territory: String?
        let city: String?
    }

    // Matches Android PiggyCardsTestMerchants data
    private let piggyCardsTestMerchants: [PiggyCardsTestMerchant] = [
        PiggyCardsTestMerchant(
            merchantId: "2e393eee-4508-47fe-954d-66209333fc96",
            name: "Piggy Cards Test Merchant",
            sourceId: "177",
            merchantSavings: -250,
            merchantDenomType: "Fixed",
            providerSavings: 100,
            providerDenomType: "fixed",
            logo: "https://piggy.cards/image/catalog/piggycards/logo2023_mobile.png",
            website: "https://piggy.cards",
            territory: "MA",
            city: "Boston"
        ),
        PiggyCardsTestMerchant(
            merchantId: "2e393fff-4508-47fe-954d-66209333fc96",
            name: "Piggy Cards Flexible Test Merchant",
            sourceId: "177",
            merchantSavings: -250,
            merchantDenomType: "min-max",
            providerSavings: -250,
            providerDenomType: "min-max",
            logo: "https://piggy.cards/image/catalog/piggycards/logo2023_mobile.png",
            website: "https://piggy.cards",
            territory: "MA",
            city: "Boston"
        ),
        PiggyCardsTestMerchant(
            merchantId: "2e393aaa-4508-47fe-954d-66209333fc96",
            name: "Home Depot [Flexible]",
            sourceId: "74",
            merchantSavings: 100,
            merchantDenomType: "min-max",
            providerSavings: -50,
            providerDenomType: "min-max",
            logo: "https://piggy.cards/image/catalog/piggycards/Home_Depot_Copy.jpg",
            website: "https://www.homedepot.com",
            territory: nil,
            city: nil
        ),
        PiggyCardsTestMerchant(
            merchantId: "2e393ddd-4508-47fe-954d-66209333fc96",
            name: "Apple [Flexible]",
            sourceId: "13",
            merchantSavings: 100,
            merchantDenomType: "min-max",
            providerSavings: 100,
            providerDenomType: "min-max",
            logo: "https://piggy.cards/image/catalog/incenti/8aaa3d5d-logo.png",
            website: "https://www.apple.com",
            territory: nil,
            city: nil
        ),
        PiggyCardsTestMerchant(
            merchantId: "2e393ccc-4508-47fe-954d-66209333fc96",
            name: "Dominos [Flexible]",
            sourceId: "45",
            merchantSavings: 100,
            merchantDenomType: "min-max",
            providerSavings: 150,
            providerDenomType: "min-max",
            logo: "https://piggy.cards/image/catalog/incenti/68ea431c-logo.png",
            website: "https://www.dominos.com",
            territory: nil,
            city: nil
        ),
    ]

    private func addPiggyCardsTestMerchants(db: Connection) {
        // Run at most once per session: avoid repeatedly dropping/recreating the FTS
        // triggers, which transiently invalidates the schema and breaks merchant queries.
        guard !didInsertTestMerchants else { return }

        do {
            let allIds = piggyCardsTestMerchants.map { "'\($0.merchantId)'" }.joined(separator: ", ")

            // Already seeded (e.g. from a previous launch)? Skip the trigger churn entirely.
            if let count = try? db.scalar(
                "SELECT COUNT(*) FROM merchant WHERE source = 'PiggyCards' AND merchantId IN (\(allIds))"
            ) as? Int64, count >= Int64(piggyCardsTestMerchants.count) {
                didInsertTestMerchants = true
                return
            }

            try db.transaction {
                // Drop FTS triggers to allow merchant table modifications
                try db.run("DROP TRIGGER IF EXISTS room_fts_content_sync_merchant_fts_AFTER_INSERT")
                try db.run("DROP TRIGGER IF EXISTS room_fts_content_sync_merchant_fts_AFTER_UPDATE")
                try db.run("DROP TRIGGER IF EXISTS room_fts_content_sync_merchant_fts_BEFORE_UPDATE")
                try db.run("DROP TRIGGER IF EXISTS room_fts_content_sync_merchant_fts_BEFORE_DELETE")

                // Delete existing test merchants (matches Android delete+re-insert pattern)
                try db.run("""
                    DELETE FROM merchant_fts
                    WHERE docid IN (
                        SELECT rowid
                        FROM merchant
                        WHERE source = 'PiggyCards' AND merchantId IN (\(allIds))
                    )
                """)
                try db.run("""
                    DELETE FROM gift_card_providers
                    WHERE provider = 'PiggyCards' AND merchantId IN (\(allIds))
                """)
                try db.run("""
                    DELETE FROM merchant
                    WHERE source = 'PiggyCards' AND merchantId IN (\(allIds))
                """)

                // Insert all test merchants
                for m in piggyCardsTestMerchants {
                    let territory = "'\(m.territory ?? "")'"
                    let city = "'\(m.city ?? "")'"

                    try db.run("""
                        INSERT INTO merchant (
                            merchantId, name, source, sourceId, logoLocation, active, paymentMethod,
                            savingsPercentage, denominationsType, type, redeemType, territory, city,
                            website, addDate, updateDate
                        ) VALUES (
                            '\(m.merchantId)', '\(m.name)', 'PiggyCards', '\(m.sourceId)',
                            '\(m.logo)', 1, 'gift card', \(m.merchantSavings),
                            '\(m.merchantDenomType)', 'online', 'online',
                            \(territory), \(city), '\(m.website)',
                            datetime('now'), datetime('now')
                        )
                    """)

                    let rowId = db.lastInsertRowid

                    try db.run("""
                        INSERT INTO gift_card_providers (
                            merchantId, provider, sourceId, savingsPercentage,
                            denominationsType, active, redeemType
                        ) VALUES (
                            '\(m.merchantId)', 'PiggyCards', '\(m.sourceId)',
                            \(m.providerSavings), '\(m.providerDenomType)', 1, 'online'
                        )
                    """)

                    try db.run("INSERT INTO merchant_fts(docid, name) VALUES (\(rowId), '\(m.name)')")
                }

                // Recreate FTS triggers
                try db.run("""
                    CREATE TRIGGER IF NOT EXISTS room_fts_content_sync_merchant_fts_BEFORE_UPDATE
                    BEFORE UPDATE ON merchant BEGIN
                        DELETE FROM merchant_fts WHERE docid=OLD.rowid;
                    END
                """)
                try db.run("""
                    CREATE TRIGGER IF NOT EXISTS room_fts_content_sync_merchant_fts_BEFORE_DELETE
                    BEFORE DELETE ON merchant BEGIN
                        DELETE FROM merchant_fts WHERE docid=OLD.rowid;
                    END
                """)
                try db.run("""
                    CREATE TRIGGER IF NOT EXISTS room_fts_content_sync_merchant_fts_AFTER_UPDATE
                    AFTER UPDATE ON merchant BEGIN
                        INSERT INTO merchant_fts(docid, name) VALUES (NEW.rowid, NEW.name);
                    END
                """)
                try db.run("""
                    CREATE TRIGGER IF NOT EXISTS room_fts_content_sync_merchant_fts_AFTER_INSERT
                    AFTER INSERT ON merchant BEGIN
                        INSERT INTO merchant_fts(docid, name) VALUES (NEW.rowid, NEW.name);
                    END
                """)
            }

            didInsertTestMerchants = true
            logger.debug(
                "✅ PiggyCards test merchants added successfully (\(piggyCardsTestMerchants.count) merchants)")
        } catch {
            logger.warning("🎯 Error adding PiggyCards test merchants: \(error)")
        }
    }
    #endif
}
