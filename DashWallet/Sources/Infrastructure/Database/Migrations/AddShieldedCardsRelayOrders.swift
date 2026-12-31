//
//  AddShieldedCardsRelayOrders.swift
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

extension CardsRelayOrderSchema {
    // The columns below are missing while `AddShieldedCardsRelayOrders` has not succeeded, and `row[column]` stops the
    // app then: read them with `row.get`, and name none of them in a statement about Core orders.

    /// `CardsRelayPaymentNetwork`.
    static let paymentNetwork = SQLite.Expression<String>("paymentNetwork")
    static let paymentDuffs = SQLite.Expression<Int64?>("paymentDuffs")
    /// Milliseconds, the unit of the time of a row in the shielded history.
    static let paymentStartedAtMs = SQLite.Expression<Int64?>("paymentStartedAtMs")
    /// 32 bytes each, one after another.
    static let paymentNullifiers = SQLite.Expression<Data?>("paymentNullifiers")
    /// `CardsRelaySendResult`.
    static let sendResult = SQLite.Expression<String?>("sendResult")
    /// `CardsRelayPaymentState`.
    static let paymentState = SQLite.Expression<String?>("paymentState")
    /// `CardsRelayPaymentState.Source`.
    static let paymentStateSource = SQLite.Expression<String?>("paymentStateSource")
}

extension CardsRelayOrderReadSchema {
    /// The column `txId` as it is now: NULL in the answer about a shielded order, where `row[txId]` stops the app.
    static let payment = SQLite.Expression<Data?>("txId")
}

/// Makes room for orders paid from the shielded balance: an answer may have no transaction id, and an order gets the
/// columns of its payment. SQLite cannot drop NOT NULL or a primary key, so the table of the answers is rebuilt and
/// every row is copied as it is. Core orders, answers, cards and refund labels do not change.
///
/// `SQLiteMigrationManager` runs it in one transaction: if a step fails, the old tables stand.
struct AddShieldedCardsRelayOrders: Migration {
    var version: Int64 = 20261231120000

    func migrateDatabase(_ db: Connection) throws {
        try db.execute("""
        CREATE TABLE cardsrelay_order_reads_new (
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

        INSERT INTO cardsrelay_order_reads_new (
            txId, orderId, walletId, network, status, reason, stateReadAt, cards, cardsReceivedAt,
            refundTxId, refundAmount, refundSentAt, refundLabelTxId, refundLabelBasis
        )
        SELECT
            txId, orderId, walletId, network, status, reason, stateReadAt, cards, cardsReceivedAt,
            refundTxId, refundAmount, refundSentAt, refundLabelTxId, refundLabelBasis
        FROM cardsrelay_order_reads;

        -- Drops its indexes too, so their names are free below.
        DROP TABLE cardsrelay_order_reads;
        ALTER TABLE cardsrelay_order_reads_new RENAME TO cardsrelay_order_reads;

        CREATE UNIQUE INDEX index_cardsrelay_order_reads_on_refundLabelTxId ON cardsrelay_order_reads (refundLabelTxId);
        CREATE INDEX index_cardsrelay_order_reads_on_walletId ON cardsrelay_order_reads (walletId);
        -- One answer per shielded order.
        CREATE UNIQUE INDEX index_cardsrelay_order_reads_on_orderId ON cardsrelay_order_reads (orderId)
            WHERE txId IS NULL;

        -- Every order saved so far is a Core order.
        ALTER TABLE cardsrelay_orders ADD COLUMN paymentNetwork TEXT NOT NULL DEFAULT 'core';
        ALTER TABLE cardsrelay_orders ADD COLUMN paymentDuffs INTEGER;
        ALTER TABLE cardsrelay_orders ADD COLUMN paymentStartedAtMs INTEGER;
        ALTER TABLE cardsrelay_orders ADD COLUMN paymentNullifiers BLOB;
        ALTER TABLE cardsrelay_orders ADD COLUMN sendResult TEXT;
        ALTER TABLE cardsrelay_orders ADD COLUMN paymentState TEXT;
        ALTER TABLE cardsrelay_orders ADD COLUMN paymentStateSource TEXT;
        """)
    }
}
