//
//  AddShieldedCardsRelayOrdersTests.swift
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

/// The Swift migration makes exactly the tables and indexes of the reference schema and changes no saved row.
final class AddShieldedCardsRelayOrdersTests: XCTestCase {
    private static let referenceSchema = """
    CREATE TABLE cardsrelay_order_reads (
        txId BLOB UNIQUE,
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
        paidAt INTEGER,
        paymentNetwork TEXT NOT NULL DEFAULT 'core',
        paymentDuffs INTEGER,
        paymentStartedAtMs INTEGER,
        paymentNullifiers BLOB,
        sendResult TEXT,
        paymentState TEXT,
        paymentStateSource TEXT
    );
    """

    private static let answers = "cardsrelay_order_reads"
    private static let orders = "cardsrelay_orders"

    /// Name, type, nullability, default and place in the primary key of every column, in order.
    private func columns(_ db: Connection, _ table: String) throws -> [String] {
        try db.prepare("PRAGMA table_info(\(table))").map { row in
            [row[1], row[2], row[3], row[4], row[5]].map { $0.map { "\($0)" } ?? "nil" }.joined(separator: " ")
        }
    }

    /// Every index the app declares on a table: its name, its columns, `unique` and `partial`.
    private func indexes(_ db: Connection, _ table: String) throws -> Set<String> {
        Set(try db.prepare("""
        SELECT l.name || ' (' || group_concat(i.name) || ')' || CASE l."unique" WHEN 1 THEN ' unique' ELSE '' END
            || CASE l.partial WHEN 1 THEN ' partial' ELSE '' END
        FROM pragma_index_list('\(table)') l, pragma_index_info(l.name) i WHERE l.origin = 'c' GROUP BY l.name
        """).map { "\($0[0] ?? "nil")" })
    }

    /// Every value of the columns the previous version had, row by row, with its storage class.
    private func rows(_ db: Connection, _ table: String, _ columns: [String]) throws -> [[String]] {
        let values = columns.map { "typeof(\($0)) || ' ' || quote(\($0))" }.joined(separator: ", ")
        return try db.prepare("SELECT \(values) FROM \(table) ORDER BY \(columns[0])").map { row in
            row.map { $0.map { "\($0)" } ?? "nil" }
        }
    }

    private func names(_ db: Connection, _ table: String) throws -> [String] {
        try db.prepare("SELECT name FROM pragma_table_info('\(table)')").compactMap { $0[0] as? String }
    }

    /// A database of the previous version with Core orders unpaid, paid and with a card, an answer without a saved
    /// order, and both kinds of refund label.
    private func previousVersion() async throws -> Connection {
        let db = try CardsRelayTestDatabase.migrated(below: AddShieldedCardsRelayOrders().version)
        let paid = Data(repeating: 0x11, count: 32)
        let refundedById = Data(repeating: 0x22, count: 32)
        let refundedByFit = Data(repeating: 0x33, count: 32)
        // Plain SQL: the store writes what today's app knows, and these rows must stay what the previous one wrote.
        func order(_ id: String, _ txId: Data?, paidAt: Int64?) throws {
            try db.run("""
            INSERT INTO cardsrelay_orders VALUES
                (?, ?, 1, 'yPay', 'yRefund', '5.25', 525, 'Mock', NULL, 'https://mock.example/i.png', '25',
                 1800000000, ?, ?)
            """, id, Data(repeating: 0xA1, count: 32).datatypeValue, txId?.datatypeValue, paidAt)
        }
        /// `rest`: status, reason, stateReadAt, cards, cardsReceivedAt, the refund's id, amount and time, the label.
        func answer(_ txId: Data, _ id: String, _ rest: String) throws {
            try db.run("INSERT INTO cardsrelay_order_reads VALUES (?, ?, ?, 1, \(rest))", txId.datatypeValue, id,
                       Data(repeating: 0xA1, count: 32).datatypeValue)
        }
        try order("unpaid", nil, paidAt: nil)
        try order("paid", paid, paidAt: 1_800_000_010)
        try order("refunded", refundedById, paidAt: 1_800_000_020)
        let refund = String(repeating: "ab", count: 32)
        let fit = String(repeating: "cd", count: 32)
        try answer(paid, "paid", """
        'fulfilled', NULL, 1800000100, '[{"number":"1111","pin":"22"}]', 1800000050, NULL, NULL, NULL, NULL, NULL
        """)
        try answer(refundedById, "refunded", """
        'rejected', 'REFUNDED', 1800000100, NULL, NULL, '\(refund)', '0.5', 1800000200, x'\(refund)', 'txid'
        """)
        try answer(refundedByFit, "not-saved", """
        'rejected', 'REFUND_PENDING', 1800000100, NULL, NULL, NULL, NULL, NULL, x'\(fit)', 'fit'
        """)
        return db
    }

    private func upgrade(_ db: Connection) throws {
        let manager = SQLiteMigrationManager(db: db, migrations: DatabaseConnection.migrations(),
                                             bundle: DatabaseConnection.migrationsBundle())
        try manager.migrateDatabase()
    }

    func testAFreshDatabaseHasTheReferenceSchema() throws {
        let migrated = try CardsRelayTestDatabase.migrated()
        let reference = try Connection(.inMemory)
        try reference.execute(Self.referenceSchema)

        for table in [Self.answers, Self.orders] {
            XCTAssertEqual(try columns(migrated, table), try columns(reference, table))
        }
        XCTAssertEqual(try columns(migrated, Self.answers).count, 14)
        XCTAssertEqual(try columns(migrated, Self.orders).count, 21)
        XCTAssertEqual(try indexes(migrated, Self.answers), [
            "index_cardsrelay_order_reads_on_refundLabelTxId (refundLabelTxId) unique",
            "index_cardsrelay_order_reads_on_walletId (walletId)",
            "index_cardsrelay_order_reads_on_orderId (orderId) unique partial",
        ])
    }

    func testAnUpgradeKeepsEveryRowColumnByColumn() async throws {
        let db = try await previousVersion()
        let answerColumns = try names(db, Self.answers)
        let orderColumns = try names(db, Self.orders)
        let answers = try rows(db, Self.answers, answerColumns)
        let orders = try rows(db, Self.orders, orderColumns)
        XCTAssertEqual(answers.count, 3)
        XCTAssertEqual(orders.count, 3)
        let orderIndexes = try indexes(db, Self.orders)

        try upgrade(db)

        XCTAssertEqual(try rows(db, Self.answers, answerColumns), answers)
        XCTAssertEqual(try rows(db, Self.orders, orderColumns), orders)
        XCTAssertEqual(try indexes(db, Self.orders), orderIndexes)
        let added = try rows(db, Self.orders, ["paymentNetwork", "paymentDuffs", "paymentStartedAtMs",
                                               "paymentNullifiers", "sendResult", "paymentState", "paymentStateSource"])
        XCTAssertEqual(added, Array(repeating: ["text 'core'"] + Array(repeating: "null NULL", count: 6), count: 3))
    }

    func testAnUpgradedDatabaseIsReadByTheStore() async throws {
        let db = try await previousVersion()
        try upgrade(db)
        let store = CardsRelayOrderStore(connection: db, purchaseRowsDeleted: { _ in })

        let answer = try await store.read(purchase: .transaction(Data(repeating: 0x11, count: 32)))
        let labels = try await store.labelledReads().compactMap { $0.refundLabel?.basis.rawValue }
        let paid = try await store.order(payment: Data(repeating: 0x11, count: 32))
        XCTAssertEqual(answer?.cards.first?.number, "1111")
        XCTAssertEqual(Set(labels), ["txid", "fit"])
        XCTAssertEqual(paid?.id, "paid")
    }

    func testAnAnswerIsUniqueByItsPaymentOrWithoutOneByItsOrder() throws {
        let db = try CardsRelayTestDatabase.migrated()
        func insert(_ txId: Data?, _ orderId: String) throws {
            try db.run("""
            INSERT INTO cardsrelay_order_reads (txId, orderId, walletId, network, status, stateReadAt)
            VALUES (?, ?, x'A1', 1, 'paid', 1)
            """, txId?.datatypeValue, orderId)
        }
        try insert(nil, "shielded-1")
        try insert(nil, "shielded-2")
        XCTAssertThrowsError(try insert(nil, "shielded-1"), "a second answer of one shielded order")
        try insert(Data([1]), "core")
        XCTAssertNoThrow(try insert(Data([2]), "core"), "two Core payments may name one order, as before")
        XCTAssertThrowsError(try insert(Data([1]), "other"), "a second answer of one payment")
    }

    func testAFailingStepLeavesTheOldTablesAsTheyWere() async throws {
        let db = try await previousVersion()
        // The last step meets a column that is there already, after the answers were rebuilt.
        try db.run("ALTER TABLE cardsrelay_orders ADD COLUMN paymentStateSource TEXT")
        let answerColumns = try names(db, Self.answers)
        let before = try (columns(db, Self.answers), columns(db, Self.orders), indexes(db, Self.answers),
                          rows(db, Self.answers, answerColumns))

        XCTAssertThrowsError(try upgrade(db))

        XCTAssertEqual(try columns(db, Self.answers), before.0)
        XCTAssertEqual(try columns(db, Self.orders), before.1)
        XCTAssertEqual(try indexes(db, Self.answers), before.2)
        XCTAssertEqual(try rows(db, Self.answers, answerColumns), before.3)
        let manager = SQLiteMigrationManager(db: db, migrations: DatabaseConnection.migrations(),
                                             bundle: DatabaseConnection.migrationsBundle())
        XCTAssertTrue(manager.needsMigration(), "it is tried again at the next start")
    }

    func testTheAppRunsItLast() {
        let versions = DatabaseConnection.migrations().map(\.version)
        XCTAssertEqual(versions.last, AddShieldedCardsRelayOrders().version)
        XCTAssertEqual(versions.max(), AddShieldedCardsRelayOrders().version)
        XCTAssertEqual(Set(versions).count, versions.count)
    }
}
