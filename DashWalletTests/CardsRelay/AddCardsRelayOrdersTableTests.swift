//
//  AddCardsRelayOrdersTableTests.swift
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
import XCTest

/// The Swift migration creates exactly the table and index of the reference schema below.
final class AddCardsRelayOrdersTableTests: XCTestCase {
    private static let referenceSchema = """
    CREATE TABLE cardsrelay_orders (
        id TEXT PRIMARY KEY NOT NULL,
        walletId BLOB NOT NULL,
        network INTEGER NOT NULL,
        paymentAddress TEXT NOT NULL,
        refundAddress TEXT NOT NULL,
        percentDiscount TEXT NOT NULL,
        savingsBasisPoints INTEGER,
        merchantName TEXT NOT NULL,
        merchantUrl TEXT,
        merchantIconUrl TEXT NOT NULL,
        price TEXT NOT NULL,
        createdAt INTEGER NOT NULL,
        txId BLOB,
        paidAt INTEGER
    );

    CREATE INDEX index_cardsrelay_orders_on_walletid_network
        ON cardsrelay_orders (walletId, network);
    """

    /// Name, type, nullability and place in the primary key of every column, in order.
    private func columns(_ db: Connection) throws -> [String] {
        try db.prepare("PRAGMA table_info(cardsrelay_orders)").map { row in
            [row[1], row[2], row[3], row[5]].map { $0.map { "\($0)" } ?? "nil" }.joined(separator: " ")
        }
    }

    /// The table's own indexes with their columns.
    private func indexes(_ db: Connection) throws -> [String] {
        try db.prepare("""
        SELECT m.name || ' ' || i.name FROM sqlite_master m, pragma_index_info(m.name) i
        WHERE m.type = 'index' AND m.tbl_name = 'cardsrelay_orders' AND m.sql IS NOT NULL ORDER BY m.name, i.seqno
        """).map { "\($0[0] ?? "nil")" }
    }

    func testTheMigrationCreatesTheReferenceSchema() throws {
        let migrated = try Connection(.inMemory)
        try AddCardsRelayOrdersTable().migrateDatabase(migrated)
        let reference = try Connection(.inMemory)
        try reference.execute(Self.referenceSchema)

        XCTAssertEqual(try columns(migrated), try columns(reference))
        XCTAssertEqual(try columns(migrated).count, 14)
        XCTAssertEqual(try indexes(migrated), try indexes(reference))
        XCTAssertEqual(try indexes(migrated), ["index_cardsrelay_orders_on_walletid_network walletId",
                                               "index_cardsrelay_orders_on_walletid_network network"])
    }

    func testRunningTheMigrationTwiceChangesNothing() throws {
        let db = try Connection(.inMemory)
        try AddCardsRelayOrdersTable().migrateDatabase(db)
        let before = try columns(db)
        XCTAssertNoThrow(try AddCardsRelayOrdersTable().migrateDatabase(db))
        XCTAssertEqual(try columns(db), before)
    }

    func testExistingPurchasesAreUntouched() throws {
        let db = try Connection(.inMemory)
        try AddGiftCardsTable().migrateDatabase(db)
        try db.run(GiftCard.table.insert(GiftCard.txId <- Data([1]), GiftCard.merchantName <- "Kept",
                                         GiftCard.price <- "25"))
        try AddCardsRelayOrdersTable().migrateDatabase(db)
        XCTAssertEqual(try db.scalar(GiftCard.table.filter(GiftCard.merchantName == "Kept").count), 1)
    }

    func testTheAppRunsTheMigrationAndEveryVersionIsUnique() {
        let migrations = DatabaseConnection.migrations()
        XCTAssertTrue(migrations.contains { $0 is AddCardsRelayOrdersTable })
        XCTAssertTrue(migrations.contains { $0 is AddCreditSendActivityTable }, "develop's migration stays in the list")
        let versions = migrations.map(\.version)
        XCTAssertEqual(Set(versions).count, versions.count)
        XCTAssertGreaterThan(AddCardsRelayOrdersTable().version, 20261127120000, "#1542 and #1544 use that version")
    }
}
