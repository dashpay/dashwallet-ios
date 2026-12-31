//
//  AddCardsRelayOrderReadsTableTests.swift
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

@testable import dashpay
import SQLite
import SQLiteMigrationManager
import XCTest

/// The Swift migration creates exactly the table and indexes of the reference schema below.
final class AddCardsRelayOrderReadsTableTests: XCTestCase {
    private static let referenceSchema = """
    CREATE TABLE cardsrelay_order_reads (
        txId BLOB PRIMARY KEY NOT NULL,
        orderId TEXT NOT NULL,
        walletId BLOB NOT NULL,
        network INTEGER NOT NULL,
        status TEXT NOT NULL,
        reason TEXT,
        stateReadAt INTEGER NOT NULL,
        cards TEXT,
        cardsReceivedAt INTEGER,
        refundTxId TEXT,
        refundAmount TEXT,
        refundSentAt INTEGER,
        refundLabelTxId BLOB,
        refundLabelBasis TEXT
    );
    """

    /// Name, type, nullability and place in the primary key of every column, in order.
    private func columns(_ db: Connection) throws -> [String] {
        try db.prepare("PRAGMA table_info(cardsrelay_order_reads)").map { row in
            [row[1], row[2], row[3], row[5]].map { $0.map { "\($0)" } ?? "nil" }.joined(separator: " ")
        }
    }

    /// The columns of every index the schema declares on a table, with `unique` for a unique one.
    private func indexes(_ db: Connection, table: String) throws -> Set<String> {
        Set(try db.prepare("""
        SELECT i.name || CASE l."unique" WHEN 1 THEN ' unique' ELSE '' END
        FROM pragma_index_list('\(table)') l, pragma_index_info(l.name) i WHERE l.origin = 'c'
        """).map { "\($0[0] ?? "nil")" })
    }

    /// A database migrated as far as the version before this migration.
    private func previousVersion() throws -> Connection {
        let db = try Connection(.inMemory)
        let older = DatabaseConnection.migrations().filter { !($0 is AddCardsRelayOrderReadsTable) }
        let manager = SQLiteMigrationManager(db: db, migrations: older, bundle: DatabaseConnection.migrationsBundle())
        try manager.createMigrationsTable()
        try manager.migrateDatabase()
        return db
    }

    func testAFreshDatabaseHasTheReferenceSchema() throws {
        let migrated = try CardsRelayTestDatabase.migrated()
        let reference = try Connection(.inMemory)
        try reference.execute(Self.referenceSchema)

        XCTAssertEqual(try columns(migrated), try columns(reference))
        XCTAssertEqual(try columns(migrated).count, 14)
        XCTAssertEqual(try indexes(migrated, table: "cardsrelay_order_reads"),
                       ["refundLabelTxId unique", "walletId"])
        XCTAssertTrue(try indexes(migrated, table: "cardsrelay_orders").contains("txId"))
    }

    func testAnUpgradedDatabaseKeepsItsOrdersAndGetsAnEmptyTable() async throws {
        let db = try previousVersion()
        let store = CardsRelayOrderStore(connection: db, purchaseRowsDeleted: { _ in })
        try await store.save(.fixture())

        try AddCardsRelayOrderReadsTable().migrateDatabase(db)

        let order = try await store.order(id: "order-1")
        XCTAssertEqual(order, .fixture())
        XCTAssertEqual(try db.scalar("SELECT count(*) FROM cardsrelay_order_reads") as? Int64, 0)
    }

    func testADatabaseWithLaterMigrationsStillGetsTheTable() throws {
        let db = try previousVersion()
        let manager = SQLiteMigrationManager(db: db, migrations: DatabaseConnection.migrations(),
                                             bundle: DatabaseConnection.migrationsBundle())
        XCTAssertGreaterThan(manager.currentVersion(), AddCardsRelayOrderReadsTable().version)
        XCTAssertEqual(manager.pendingMigrations().map(\.version), [AddCardsRelayOrderReadsTable().version])

        try manager.migrateDatabase()

        XCTAssertEqual(try columns(db).count, 14)
        XCTAssertFalse(manager.needsMigration())
    }

    func testRunningTheMigrationTwiceChangesNothing() throws {
        let db = try CardsRelayTestDatabase.migrated()
        let before = try columns(db)
        XCTAssertNoThrow(try AddCardsRelayOrderReadsTable().migrateDatabase(db))
        XCTAssertEqual(try columns(db), before)
    }

    func testTheAppRunsItAfterTheOrdersMigration() throws {
        let versions = DatabaseConnection.migrations().map(\.version)
        XCTAssertTrue(versions.contains(AddCardsRelayOrderReadsTable().version))
        XCTAssertEqual(Set(versions).count, versions.count)
        XCTAssertGreaterThan(AddCardsRelayOrderReadsTable().version, AddCardsRelayOrdersTable().version)
    }
}
