//
//  CardsRelaySavedOrderFixture.swift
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
import Foundation
import SQLite
import SQLiteMigrationManager

extension CardsRelaySavedOrder {
    /// Made-up testnet addresses; no test may find them in a log line or a description.
    static let fixturePaymentAddress = "ybt3gVM6cM9WprG7bRTMst1YR2GnAbWGLr"
    static let fixtureRefundAddress = "yRefundAddressFixture"

    /// A saved order of Mock Number for $25; each test overrides what it is about.
    static func fixture(id: String = "order-1", walletId: Data = Data(repeating: 0xA1, count: 32),
                        network: WalletEnvironment.NetworkKind = .testnet,
                        merchantUrl: String? = "https://mock.example",
                        createdAt: Date = Date(timeIntervalSince1970: 1_800_000_000),
                        txId: Data? = nil, paidAt: Date? = nil) -> CardsRelaySavedOrder {
        CardsRelaySavedOrder(id: id, walletId: walletId, network: network, paymentAddress: fixturePaymentAddress,
                             refundAddress: fixtureRefundAddress, percentDiscount: "5.25", savingsBasisPoints: 525,
                             merchantName: "Mock Number", merchantUrl: merchantUrl,
                             merchantIconUrl: "https://mock.example/icon.png", price: 25,
                             createdAt: createdAt, txId: txId, paidAt: paidAt)
    }
}

/// A database of the test's own, made by the app's own migrations.
enum CardsRelayTestDatabase {
    static func migrated(_ location: Connection.Location = .inMemory) throws -> Connection {
        let db = try Connection(location)
        let manager = SQLiteMigrationManager(db: db, migrations: DatabaseConnection.migrations(),
                                             bundle: DatabaseConnection.migrationsBundle())
        if !manager.hasMigrationsTable() { try manager.createMigrationsTable() }
        if manager.needsMigration() { try manager.migrateDatabase() }
        return db
    }
}
