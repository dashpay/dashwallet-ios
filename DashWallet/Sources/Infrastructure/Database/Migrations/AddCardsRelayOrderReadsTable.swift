//
//  AddCardsRelayOrderReadsTable.swift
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

/// The columns of `cardsrelay_order_reads`: what CardsRelay answered about a payment, one row per payment txid.
enum CardsRelayOrderReadSchema {
    static let table = Table("cardsrelay_order_reads")

    /// Wire-order txid of the payment, the key of `gift_cards`.
    static let txId = SQLite.Expression<Data>("txId")
    static let orderId = SQLite.Expression<String>("orderId")
    static let walletId = SQLite.Expression<Data>("walletId")
    static let network = SQLite.Expression<Int64>("network")
    static let status = SQLite.Expression<String>("status")
    static let reason = SQLite.Expression<String?>("reason")
    static let stateReadAt = SQLite.Expression<Int64>("stateReadAt")
    /// A JSON list of the received cards; NULL until one was received.
    static let cards = SQLite.Expression<String?>("cards")
    static let cardsReceivedAt = SQLite.Expression<Int64?>("cardsReceivedAt")
    static let refundTxId = SQLite.Expression<String?>("refundTxId")
    static let refundAmount = SQLite.Expression<String?>("refundAmount")
    static let refundSentAt = SQLite.Expression<Int64?>("refundSentAt")
    /// Wire-order txid of the wallet transaction named as this order's refund.
    static let refundLabelTxId = SQLite.Expression<Data?>("refundLabelTxId")
    static let refundLabelBasis = SQLite.Expression<String?>("refundLabelBasis")
}

struct AddCardsRelayOrderReadsTable: Migration {
    var version: Int64 = 20261222120000

    func migrateDatabase(_ db: Connection) throws {
        typealias Schema = CardsRelayOrderReadSchema
        try db.run(Schema.table.create(ifNotExists: true) { t in
            t.column(Schema.txId, primaryKey: true)
            t.column(Schema.orderId)
            t.column(Schema.walletId)
            t.column(Schema.network)
            t.column(Schema.status)
            t.column(Schema.reason)
            t.column(Schema.stateReadAt)
            t.column(Schema.cards)
            t.column(Schema.cardsReceivedAt)
            t.column(Schema.refundTxId)
            t.column(Schema.refundAmount)
            t.column(Schema.refundSentAt)
            t.column(Schema.refundLabelTxId)
            t.column(Schema.refundLabelBasis)
        })
        try db.run(Schema.table.createIndex(Schema.refundLabelTxId, unique: true, ifNotExists: true))
        try db.run(Schema.table.createIndex(Schema.walletId, ifNotExists: true))
        try db.run(CardsRelayOrderSchema.table.createIndex(CardsRelayOrderSchema.txId, ifNotExists: true))
    }
}
