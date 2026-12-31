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
//

import SQLite
import SQLiteMigrationManager
import XCTest
@testable import dashpay

/// The metadata of a transaction is kept per wallet: two wallets on the device
/// can hold the same transaction and class it differently. Runs on an
/// in-memory store brought up by the app's own migrations.
final class TransactionMetadataPerWalletTests: XCTestCase {
    private let walletA = Data(repeating: 0xA, count: 32)
    private let walletB = Data(repeating: 0xB, count: 32)
    private let txHash = Data(repeating: 1, count: 32)
    private let otherTxHash = Data(repeating: 2, count: 32)

    private static let perWalletVersion: Int64 = 20261225150000

    private func makeManager(_ connection: Connection) throws -> SQLiteMigrationManager {
        let manager = SQLiteMigrationManager(
            db: connection, migrations: DatabaseConnection.migrations(), bundle: DatabaseConnection.migrationsBundle())
        if !manager.hasMigrationsTable() { try manager.createMigrationsTable() }
        return manager
    }

    private func makeConnection() throws -> Connection {
        let connection = try Connection(.inMemory)
        try makeManager(connection).migrateDatabase()
        return connection
    }

    /// A row as the build before this migration wrote it.
    private func insertOldRow(
        _ hash: Data, category: Int?, memo: String? = nil, into connection: Connection
    ) throws {
        try connection.run(
            """
            INSERT OR REPLACE INTO tx_userinfo
                (txHash, taxCategory, rate, rateCurrencyCode, rateMaximumFractionDigits,
                 timestamp, memo, service, customIconId)
            VALUES (?, ?, 4025, 'USD', 2, 1700000000, ?, 'coinbase', ?)
            """,
            [Blob(bytes: [UInt8](hash)), category, memo, Blob(bytes: [9, 9])] as [Binding?])
    }

    private func row(
        _ hash: Data, _ walletId: Data?, _ category: TxMetadataTaxCategory = .unknown
    ) -> TransactionMetadata {
        TransactionMetadata(txHash: hash, walletId: walletId, taxCategory: category)
    }

    // MARK: - The store of the previous build

    func testTheUpgradeKeepsEveryOldRowForEveryWallet() throws {
        let connection = try Connection(.inMemory)
        let manager = try makeManager(connection)
        try manager.migrateDatabase(toVersion: Self.perWalletVersion - 1)
        try insertOldRow(txHash, category: TxMetadataTaxCategory.income.rawValue, memo: "rent", into: connection)
        // The old column allowed no category at all.
        try insertOldRow(otherTxHash, category: nil, into: connection)

        try manager.migrateDatabase()

        XCTAssertFalse(manager.needsMigration())
        let dao = TransactionMetadataDAOImpl(connection: { connection })
        XCTAssertEqual(dao.all().count, 2)
        for walletId in [walletA, walletB, nil] {
            let kept = try XCTUnwrap(dao.get(by: txHash, walletId: walletId))
            XCTAssertNil(kept.walletId)
            XCTAssertEqual(kept.taxCategory, .income)
            XCTAssertEqual(kept.rate, 4025)
            XCTAssertEqual(kept.rateCurrency, "USD")
            XCTAssertEqual(kept.rateMaximumFractionDigits, 2)
            XCTAssertEqual(kept.timestamp, 1_700_000_000)
            XCTAssertEqual(kept.memo, "rent")
            XCTAssertEqual(kept.service, "coinbase")
            XCTAssertEqual(kept.customIconId, Data([9, 9]))
            XCTAssertEqual(dao.get(by: otherTxHash, walletId: walletId)?.taxCategory, .unknown)
        }
    }

    func testAWalletsFirstWriteCopiesTheOldRowAndLeavesIt() throws {
        let connection = try makeConnection()
        try insertOldRow(txHash, category: TxMetadataTaxCategory.income.rawValue, memo: "rent", into: connection)
        let dao = TransactionMetadataDAOImpl(connection: { connection })
        // Both wallets read the old row first, so both have it cached.
        XCTAssertEqual(dao.get(by: txHash, walletId: walletA)?.taxCategory, .income)
        XCTAssertEqual(dao.get(by: txHash, walletId: walletB)?.taxCategory, .income)

        dao.update(dto: row(txHash, walletA, .transferIn))

        let own = try XCTUnwrap(dao.get(by: txHash, walletId: walletA))
        XCTAssertEqual(own.walletId, walletA)
        XCTAssertEqual(own.taxCategory, .transferIn)
        XCTAssertEqual(own.rate, 4025)
        XCTAssertEqual(own.rateCurrency, "USD")
        XCTAssertEqual(own.memo, "rent")
        XCTAssertEqual(own.service, "coinbase")
        XCTAssertEqual(own.customIconId, Data([9, 9]))
        for ignoreCache in [false, true] {
            let others = dao.get(by: txHash, walletId: walletB, ignoreCache: ignoreCache)
            XCTAssertEqual(others?.taxCategory, .income)
            XCTAssertNil(others?.walletId)
        }
    }

    // MARK: - Two wallets, one transaction

    func testACategorySetInOneWalletDoesNotChangeTheOther() throws {
        let connection = try makeConnection()
        let dao = TransactionMetadataDAOImpl(connection: { connection })
        dao.update(dto: row(txHash, walletA, .expense))
        dao.update(dto: row(txHash, walletB, .income))
        dao.update(dto: row(txHash, walletA, .transferOut))

        for ignoreCache in [false, true] {
            XCTAssertEqual(dao.get(by: txHash, walletId: walletA, ignoreCache: ignoreCache)?.taxCategory, .transferOut)
            XCTAssertEqual(dao.get(by: txHash, walletId: walletB, ignoreCache: ignoreCache)?.taxCategory, .income)
        }
        XCTAssertNil(dao.get(by: txHash, walletId: nil))
        XCTAssertEqual(dao.rows(by: txHash).count, 2)
    }

    /// What the details, the lists and the CSV report all read.
    func testTheCategoryOfATransactionIsItsWalletsOwn() throws {
        let taxes = Taxes()
        let connection = try makeConnection()
        taxes.txUserInfos = TransactionMetadataDAOImpl(connection: { connection })
        taxes.txUserInfos.update(dto: row(txHash, walletA, .expense))

        func sent(from walletId: Data) -> Transaction {
            Transaction(
                syntheticTxid: txHash, directionRaw: 1, netAmount: -5, fee: 1, contextRaw: 2,
                date: Date(), sendingWalletId: walletId)
        }
        XCTAssertEqual(taxes.taxCategory(for: sent(from: walletA)), .expense)
        XCTAssertEqual(taxes.taxCategory(for: sent(from: walletB)), .transferOut, "the direction's default")
    }

    func testDeletingAWalletsRowLeavesTheOthers() throws {
        let connection = try makeConnection()
        try insertOldRow(txHash, category: TxMetadataTaxCategory.income.rawValue, into: connection)
        let dao = TransactionMetadataDAOImpl(connection: { connection })
        dao.update(dto: row(txHash, walletA, .transferIn))
        dao.update(dto: row(txHash, walletB, .transferIn))

        dao.delete(dto: row(txHash, walletA))

        XCTAssertEqual(dao.get(by: txHash, walletId: walletA)?.taxCategory, .income)
        XCTAssertEqual(dao.get(by: txHash, walletId: walletB)?.taxCategory, .transferIn)
    }

    /// The icon and the label on Home belong to the transaction: they go only
    /// with its last row.
    func testATransactionIsPublishedAsDeletedOnlyWithItsLastRow() throws {
        let connection = try makeConnection()
        let dao = TransactionMetadataDAOImpl(connection: { connection })
        var withIcon = row(txHash, walletB, .income)
        withIcon.customIconId = Data([9, 9])
        dao.update(dto: row(txHash, walletA, .expense))
        dao.update(dto: withIcon)

        func change(deletingRowOf walletId: Data) -> TransactionMetadataChange? {
            let published = expectation(description: "published")
            var result: TransactionMetadataChange?
            let subscription = dao.$lastChange.dropFirst().sink { change in
                if case .created = change { return }
                result = change
                published.fulfill()
            }
            dao.delete(dto: row(txHash, walletId))
            wait(for: [published], timeout: 5)
            subscription.cancel()
            return result
        }

        guard case .updated(let left, _) = change(deletingRowOf: walletA) else {
            return XCTFail("the other wallet still has a row")
        }
        XCTAssertEqual(left.walletId, walletB)
        XCTAssertEqual(left.customIconId, Data([9, 9]))
        guard case .deleted(let gone) = change(deletingRowOf: walletB) else {
            return XCTFail("no row is left")
        }
        XCTAssertEqual(gone.txHash, txHash)
    }

    // MARK: - The rate

    private func rated(_ hash: Data, _ walletId: Data?, _ rate: Int) -> TransactionMetadata {
        var dto = row(hash, walletId)
        dto.update(rate: rate, currency: "EUR", maximumFractionDigits: 2)
        return dto
    }

    /// The wallet that receives a transfer may list it days later. It takes the
    /// rate the sending wallet recorded, not the one of that day.
    func testASecondWalletTakesTheRateAlreadyRecorded() throws {
        let connection = try makeConnection()
        let dao = TransactionMetadataDAOImpl(connection: { connection })
        XCTAssertFalse(dao.copyRecordedRate(of: txHash, to: walletB), "nobody recorded one")
        dao.update(dto: rated(txHash, walletA, 4025))
        dao.update(dto: row(txHash, walletA, .expense))
        dao.update(dto: row(txHash, walletB, .income))

        XCTAssertTrue(dao.copyRecordedRate(of: txHash, to: walletB))

        let own = try XCTUnwrap(dao.get(by: txHash, walletId: walletB, ignoreCache: true))
        XCTAssertEqual(own.walletId, walletB)
        XCTAssertEqual(own.rate, 4025)
        XCTAssertEqual(own.rateCurrency, "EUR")
        XCTAssertEqual(own.rateMaximumFractionDigits, 2)
        XCTAssertEqual(own.taxCategory, .income, "the category stays the wallet's own")
        XCTAssertFalse(dao.copyRecordedRate(of: otherTxHash, to: walletB))
    }

    /// The app opens a store whose migration failed. Reading it must not stop
    /// the app.
    func testAStoreThatWasNotMigratedReadsAsEmpty() throws {
        let connection = try Connection(.inMemory)
        try makeManager(connection).migrateDatabase(toVersion: Self.perWalletVersion - 1)
        try insertOldRow(txHash, category: TxMetadataTaxCategory.income.rawValue, into: connection)
        let dao = TransactionMetadataDAOImpl(connection: { connection })

        XCTAssertEqual(dao.all().count, 0)
        XCTAssertEqual(dao.getCustomIcons().count, 0)
        XCTAssertNil(dao.get(by: txHash, walletId: walletA))
        dao.update(dto: row(txHash, walletA, .expense))
    }

    // MARK: - Removing a wallet

    private struct SDKFailure: Error {}

    @MainActor
    private func remove(
        _ walletId: Data, metadata: TransactionMetadataDAOImpl, connection: Connection,
        keepsWalletOnAnotherScope: Bool = false, failing: Bool = false
    ) throws {
        try SwiftDashSDKWalletWiper.deleteWalletFromSDK(
            walletId,
            deleteWallet: { _ in if failing { throw SDKFailure() } },
            clearAppState: { _ in },
            keepsWalletOnAnotherScope: keepsWalletOnAnotherScope,
            scope: "testnet",
            platformActivity: PlatformAddressActivityDAO(connection: connection),
            transactionMetadata: metadata)
    }

    @MainActor
    func testRemovingAWalletDeletesOnlyItsRows() throws {
        let connection = try makeConnection()
        try insertOldRow(otherTxHash, category: TxMetadataTaxCategory.income.rawValue, into: connection)
        let dao = TransactionMetadataDAOImpl(connection: { connection })
        dao.update(dto: row(txHash, walletA, .expense))
        dao.update(dto: row(txHash, walletB, .income))

        try remove(walletA, metadata: dao, connection: connection)

        XCTAssertNil(dao.get(by: txHash, walletId: walletA))
        XCTAssertEqual(dao.get(by: txHash, walletId: walletB)?.taxCategory, .income)
        XCTAssertEqual(dao.get(by: otherTxHash, walletId: walletB)?.taxCategory, .income)
    }

    /// A restored wallet has the same id. Its own category and memo are gone,
    /// but the rate of the day, the icon and the service are still there.
    @MainActor
    func testARestoredWalletFindsTheRateAndTheIconButNotTheCategory() throws {
        let connection = try makeConnection()
        let dao = TransactionMetadataDAOImpl(connection: { connection })
        var bought = rated(txHash, walletA, 4025)
        bought.taxCategory = .expense
        bought.memo = "gift"
        bought.service = "coinbase"
        bought.customIconId = Data([9, 9])
        dao.update(dto: bought)
        dao.update(dto: row(otherTxHash, walletA, .income))

        try remove(walletA, metadata: dao, connection: connection)

        let kept = try XCTUnwrap(dao.get(by: txHash, walletId: walletA))
        XCTAssertNil(kept.walletId)
        XCTAssertEqual(kept.taxCategory, .unknown)
        XCTAssertNil(kept.memo)
        XCTAssertEqual(kept.rate, 4025)
        XCTAssertEqual(kept.rateCurrency, "EUR")
        XCTAssertEqual(kept.rateMaximumFractionDigits, 2)
        XCTAssertEqual(kept.service, "coinbase")
        XCTAssertEqual(kept.customIconId, Data([9, 9]))
        XCTAssertNil(dao.get(by: otherTxHash, walletId: walletA), "only a category: nothing to keep")
        XCTAssertEqual(dao.all().count, 1)
    }

    /// A row from before the upgrade already serves every wallet.
    @MainActor
    func testRemovingAWalletLeavesTheOldRowAsItIs() throws {
        let connection = try makeConnection()
        try insertOldRow(txHash, category: TxMetadataTaxCategory.income.rawValue, memo: "rent", into: connection)
        let dao = TransactionMetadataDAOImpl(connection: { connection })
        dao.update(dto: row(txHash, walletA, .expense))

        try remove(walletA, metadata: dao, connection: connection)

        XCTAssertEqual(dao.rows(by: txHash).count, 1)
        let old = try XCTUnwrap(dao.get(by: txHash, walletId: walletA))
        XCTAssertEqual(old.taxCategory, .income)
        XCTAssertEqual(old.memo, "rent")
    }

    @MainActor
    func testAWalletThatStaysKeepsItsRows() throws {
        let connection = try makeConnection()
        let dao = TransactionMetadataDAOImpl(connection: { connection })
        dao.update(dto: row(txHash, walletA, .expense))

        XCTAssertThrowsError(try remove(walletA, metadata: dao, connection: connection, failing: true))
        XCTAssertEqual(dao.get(by: txHash, walletId: walletA)?.taxCategory, .expense)

        try remove(walletA, metadata: dao, connection: connection, keepsWalletOnAnotherScope: true)
        XCTAssertEqual(dao.get(by: txHash, walletId: walletA)?.taxCategory, .expense)
    }
}
