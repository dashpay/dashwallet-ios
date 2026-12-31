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
import SwiftDashSDK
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

    /// Made up; not a valid address.
    static let fixtureShieldedAddress = "tdash1fixtureshieldedaddress"

    /// A saved order paid from the shielded balance: never started unless `payment` says so.
    static func shieldedFixture(id: String = "shielded-1", _ payment: CardsRelayShieldedPayment = .fixture(),
                                walletId: Data = Data(repeating: 0xA1, count: 32),
                                network: WalletEnvironment.NetworkKind = .testnet,
                                address: String = fixtureShieldedAddress,
                                createdAt: Date = Date(timeIntervalSince1970: 1_800_000_000),
                                paidAt: Date? = nil) -> CardsRelaySavedOrder {
        CardsRelaySavedOrder(id: id, walletId: walletId, network: network, paymentAddress: address,
                             refundAddress: fixtureRefundAddress, percentDiscount: "5.25", savingsBasisPoints: 525,
                             merchantName: "Mock Number", merchantUrl: "https://mock.example",
                             merchantIconUrl: "https://mock.example/icon.png", price: 25, createdAt: createdAt,
                             txId: nil, paidAt: paidAt, shielded: payment)
    }
}

extension CardsRelayShieldedPayment {
    /// Made-up notes.
    static let fixtureNullifiers: Set<Data> = [Data(repeating: 0x5A, count: 32), Data(repeating: 0x5B, count: 32)]

    /// Never started without `startedAtMs`; a started one spends the fixture's notes unless told otherwise.
    static func fixture(startedAtMs: UInt64? = nil, nullifiers: Set<Data>? = nil,
                        sendResult: CardsRelaySendResult? = nil, state: CardsRelayPaymentState? = nil,
                        source: CardsRelayPaymentState.Source? = nil) -> CardsRelayShieldedPayment {
        CardsRelayShieldedPayment(duffs: 50_000_000, startedAtMs: startedAtMs,
                                  nullifiers: nullifiers ?? (startedAtMs == nil ? [] : fixtureNullifiers),
                                  sendResult: sendResult, state: state, stateSource: source)
    }
}

/// A database of the test's own, made by the app's own migrations.
enum CardsRelayTestDatabase {
    /// - Parameter version: only the migrations below it run, for a database of an earlier version of the app.
    static func migrated(_ location: Connection.Location = .inMemory,
                         below version: Int64 = .max) throws -> Connection {
        let db = try Connection(location)
        let migrations = DatabaseConnection.migrations().filter { $0.version < version }
        let manager = SQLiteMigrationManager(db: db, migrations: migrations,
                                             bundle: DatabaseConnection.migrationsBundle())
        if !manager.hasMigrationsTable() { try manager.createMigrationsTable() }
        if manager.needsMigration() { try manager.migrateDatabase() }
        return db
    }
}

extension ShieldedActivityItem {
    /// The row of a payment that spends the fixture's notes to the raw address `recipient`.
    static func paymentFixture(_ status: Status, recipient: Data, createdAtMs: UInt64, entry: UInt8 = 1,
                               memo: Data = Data(), destinationAddress: String? = nil) -> ShieldedActivityItem {
        ShieldedActivityItem(row: PersistentShieldedActivity(
            walletId: Data(repeating: 0xA1, count: 32), accountIndex: 0, entryId: Data(repeating: entry, count: 32),
            kindTag: Kind.sent.rawValue, direction: Direction.outgoing.rawValue, status: status.rawValue,
            amount: 50_000_000_000, fee: 0, hasFee: false, blockHeight: 0, hasBlockHeight: false,
            createdAtMs: createdAtMs, identityId: Data(), counterparty: recipient, memo: memo, noteCmxs: Data(),
            spentNullifiers: CardsRelayShieldedPayment.fixtureNullifiers.reduce(Data(), +)),
            destinationAddress: destinationAddress, isExternalDestination: destinationAddress != nil)
    }
}
