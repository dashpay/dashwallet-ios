//
//  AddCardsRelayOrdersTable.swift
//  DashWallet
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

import Foundation
import SQLite
import SQLiteMigrationManager

/// The columns of `cardsrelay_orders`: one row per CardsRelay order the wallet is about to pay or has paid.
enum CardsRelayOrderSchema {
    static let table = Table("cardsrelay_orders")

    static let id = SQLite.Expression<String>("id")
    static let walletId = SQLite.Expression<Data>("walletId")
    static let network = SQLite.Expression<Int64>("network")
    static let paymentAddress = SQLite.Expression<String>("paymentAddress")
    static let refundAddress = SQLite.Expression<String>("refundAddress")
    static let percentDiscount = SQLite.Expression<String>("percentDiscount")
    static let savingsBasisPoints = SQLite.Expression<Int64?>("savingsBasisPoints")
    static let merchantName = SQLite.Expression<String>("merchantName")
    static let merchantUrl = SQLite.Expression<String?>("merchantUrl")
    static let merchantIconUrl = SQLite.Expression<String>("merchantIconUrl")
    static let price = SQLite.Expression<String>("price")
    static let createdAt = SQLite.Expression<Int64>("createdAt")
    /// Wire-order txid of the payment, the key of `gift_cards`; NULL until a payment is about to be handed over.
    static let txId = SQLite.Expression<Data?>("txId")
    static let paidAt = SQLite.Expression<Int64?>("paidAt")
}

struct AddCardsRelayOrdersTable: Migration {
    var version: Int64 = 20261221120000

    func migrateDatabase(_ db: Connection) throws {
        typealias Schema = CardsRelayOrderSchema
        try db.run(Schema.table.create(ifNotExists: true) { t in
            t.column(Schema.id, primaryKey: true)
            t.column(Schema.walletId)
            t.column(Schema.network)
            t.column(Schema.paymentAddress)
            t.column(Schema.refundAddress)
            t.column(Schema.percentDiscount)
            t.column(Schema.savingsBasisPoints)
            t.column(Schema.merchantName)
            t.column(Schema.merchantUrl)
            t.column(Schema.merchantIconUrl)
            t.column(Schema.price)
            t.column(Schema.createdAt)
            t.column(Schema.txId)
            t.column(Schema.paidAt)
        })
        try db.run(Schema.table.createIndex(Schema.walletId, Schema.network, ifNotExists: true))
    }
}
