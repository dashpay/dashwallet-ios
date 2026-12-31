//
//  CardsRelayOrderStore.swift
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

/// A CardsRelay order the wallet is about to pay or has paid, with everything the history and MO-1191 need.
struct CardsRelaySavedOrder: Equatable {
    let id: String
    /// The wallet and network the order was placed for; it is never paid from another one.
    let walletId: Data
    let network: WalletEnvironment.NetworkKind
    let paymentAddress: String
    let refundAddress: String
    /// The order's savings as CardsRelay wrote them, rounded by it («0.7» for 0.72%); negative for a premium card.
    let percentDiscount: String
    /// The exact savings in basis points, signed the same way; `nil` when CardsRelay did not send them.
    let savingsBasisPoints: Int?
    let merchantName: String
    let merchantUrl: String?
    let merchantIconUrl: String
    /// The card value in USD.
    let price: Decimal
    /// Kept to whole seconds.
    let createdAt: Date
    /// Wire-order txid of the payment: `nil` until it is about to be handed to the network.
    let txId: Data?
    /// Set once the payment was handed over and is not known to have failed.
    let paidAt: Date?
}

/// Both addresses are never logged.
extension CardsRelaySavedOrder: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    var description: String { "CardsRelaySavedOrder(id: \(CardsRelayLog.clean(id)), addresses hidden)" }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: ["id": CardsRelayLog.clean(id)]) }
}

/// The table `cardsrelay_orders`. Every call throws when it fails: before the payment an error stops the purchase,
/// after it `CardsRelayOrderReconciler` repairs what is missing. An order moves only from saved, to having a txid,
/// to paid; a change that finds its order in another state throws and changes nothing.
actor CardsRelayOrderStore {
    enum StoreError: Error {
        /// No order with this id is in the state the change starts from.
        case orderNotInExpectedState
        /// A row holds a value this app did not write.
        case unreadableOrder
    }

    /// An order that is not marked paid, or whose purchase lacks its `gift_cards` row, its metadata or its icon.
    struct Unlinked: Equatable {
        let order: CardsRelaySavedOrder
        let hasPurchaseRow: Bool
        let hasMetadataAndIcon: Bool
    }

    private typealias Schema = CardsRelayOrderSchema
    private typealias Reads = CardsRelayOrderReadSchema

    private let connection: Connection
    private let now: @Sendable () -> Date
    private let purchaseRowsDeleted: @Sendable ([Data]) async -> Void

    /// - Parameter purchaseRowsDeleted: told the txids whose `gift_cards` and `tx_userinfo` rows were deleted with
    ///   their wallet, after the deletion succeeded, so that the DAOs forget them.
    init(connection: Connection, now: @escaping @Sendable () -> Date = { Date() },
         purchaseRowsDeleted: @escaping @Sendable ([Data]) async -> Void) {
        self.connection = connection
        self.now = now
        self.purchaseRowsDeleted = purchaseRowsDeleted
    }

    /// The store over the app's database.
    static func onSharedDatabase() -> CardsRelayOrderStore {
        CardsRelayOrderStore(connection: DatabaseConnection.shared.db, purchaseRowsDeleted: { txIds in
            for txId in txIds {
                // The rows are gone already; these calls clear the caches and tell the screens.
                await GiftCardsDAOImpl.shared.delete(byTxId: txId)
                TransactionMetadataDAOImpl.shared.delete(dto: TransactionMetadata(txHash: txId, walletId: nil))
            }
        })
    }

    // MARK: - Writes

    /// A plain insert: a second save under one id fails, so it can never erase the txid of a payment already made.
    func save(_ order: CardsRelaySavedOrder) throws {
        try connection.run(Schema.table.insert(
            Schema.id <- order.id,
            Schema.walletId <- order.walletId,
            Schema.network <- Int64(order.network.rawValue),
            Schema.paymentAddress <- order.paymentAddress,
            Schema.refundAddress <- order.refundAddress,
            Schema.percentDiscount <- order.percentDiscount,
            Schema.savingsBasisPoints <- order.savingsBasisPoints.map(Int64.init),
            Schema.merchantName <- order.merchantName,
            Schema.merchantUrl <- order.merchantUrl,
            Schema.merchantIconUrl <- order.merchantIconUrl,
            Schema.price <- order.price.description,
            Schema.createdAt <- Self.seconds(order.createdAt),
            Schema.txId <- order.txId,
            Schema.paidAt <- order.paidAt.map(Self.seconds)))
    }

    /// Names the payment about to be handed to the network. Refused for an order that has one or is paid.
    func writeTxId(_ txId: Data, order id: String) throws {
        try change(Schema.table.filter(Schema.id == id && Schema.txId == nil && Schema.paidAt == nil),
                   [Schema.txId <- txId])
    }

    /// Takes back the txid of a payment that is known not to have been sent. Refused for the txid of another payment
    /// and for a paid order.
    func clearTxId(_ txId: Data, order id: String) throws {
        try change(Schema.table.filter(Schema.id == id && Schema.txId == txId && Schema.paidAt == nil),
                   [Schema.txId <- nil])
    }

    /// Repeating it keeps the first time. Refused for an order with no txid.
    func markPaid(order id: String) throws {
        let order = Schema.table.filter(Schema.id == id && Schema.txId != nil)
        try connection.transaction {
            guard try connection.scalar(order.count) == 1 else { throw StoreError.orderNotInExpectedState }
            try connection.run(order.filter(Schema.paidAt == nil).update(Schema.paidAt <- Self.seconds(now())))
        }
    }

    /// Removes the order unless a payment was, or is about to be, handed over for it.
    /// - Returns: whether it was removed.
    func removeUnpaid(order id: String) throws -> Bool {
        let order = Schema.table.filter(Schema.id == id && Schema.txId == nil && Schema.paidAt == nil)
        var isThere = false
        try connection.transaction {
            isThere = try connection.scalar(order.count) > 0
            try connection.run(order.delete())
        }
        return isThere
    }

    // MARK: - What CardsRelay answered

    /// Posted after a change of what is stored about a payment; a repeated answer posts nothing.
    static let readsDidChange = Notification.Name("CardsRelayOrderReadsDidChange")

    /// Keeps CardsRelay's answer about a payment. Cards and refund facts it does not carry stay as stored.
    /// - Parameter requiringSavedOrder: the payment had a saved order when it was asked about; if that order is gone
    ///   (its wallet was wiped), nothing is written and the call throws.
    @discardableResult
    func record(_ order: CardsRelayOrder, payment: Data, walletId: Data, network: WalletEnvironment.NetworkKind,
                requiringSavedOrder: Bool = false) throws -> CardsRelayOrderRead {
        var previous: CardsRelayOrderRead?
        var current: CardsRelayOrderRead?
        var isLabelChanged = false
        try connection.transaction {
            if requiringSavedOrder, try connection.scalar(Schema.table.filter(Schema.txId == payment).count) == 0 {
                throw StoreError.orderNotInExpectedState
            }
            previous = try read(payment: payment)
            let sent = (order.cards ?? []).map(CardsRelayStoredCard.init).filter(\.hasSomethingToRedeem)
            let cards = sent.isEmpty ? previous?.cards ?? [] : sent
            let receivedAt = previous?.cardsReceivedAt ?? (cards.isEmpty ? nil : now())
            let sentAt = order.refund?.sentAt ?? previous?.refundSentAt
            let cardsJSON = cards.isEmpty ? nil : String(bytes: try JSONEncoder().encode(cards), encoding: .utf8)
            try connection.run(Reads.table.insert(
                or: .replace,
                Reads.txId <- payment,
                Reads.orderId <- order.id,
                Reads.walletId <- walletId,
                Reads.network <- Int64(network.rawValue),
                Reads.status <- order.status.wire,
                Reads.reason <- order.reason?.wire,
                Reads.stateReadAt <- Self.seconds(now()),
                Reads.cards <- cardsJSON,
                Reads.cardsReceivedAt <- receivedAt.map(Self.seconds),
                Reads.refundTxId <- order.givenRefundTxId ?? previous?.refundTxId,
                Reads.refundAmount <- order.refund?.cryptoAmount.text ?? previous?.refundAmount,
                Reads.refundSentAt <- sentAt.map(Self.seconds),
                Reads.refundLabelTxId <- previous?.refundLabel?.txId,
                Reads.refundLabelBasis <- previous?.refundLabel?.basis.rawValue))
            // The id CardsRelay gives takes the label at once, in this transaction: no reader sees it next to a label
            // by fit, and an app that ends here has lost nothing.
            if CardsRelayOrderState(status: order.status.wire, reason: order.reason?.wire) == .refunded,
               let text = order.givenRefundTxId {
                // All or nothing, and never the answer with it: a name that cannot be written leaves the answer kept
                // and is written later from what is kept.
                do {
                    try connection.savepoint("refund_label") {
                        if let given = CardsRelayTransactionId.wire(of: text) {
                            isLabelChanged = try applyLabel(given, of: payment, basis: .txid).isChanged
                        } else if try read(payment: payment)?.refundLabel?.basis == .fit {
                            try setLabel(nil, of: payment)
                            isLabelChanged = true
                        }
                    }
                } catch {
                    isLabelChanged = false
                    // Said once per answer, with no id: the name is written later from what is kept.
                    DWLogger.log(CardsRelayLog.prefix + "store reason=labelNotWritten")
                }
            }
            current = try read(payment: payment)
        }
        guard let current else { throw StoreError.unreadableOrder }
        var unchanged = previous
        unchanged?.stateReadAt = current.stateReadAt
        // A label that moved from another order changes that order's title too.
        if unchanged != current || isLabelChanged { signalReadsChange() }
        return current
    }

    /// Names `refundTx` as the refund of the order paid by `payment`, as far as the write rules allow: CardsRelay's
    /// id takes the name from another order's fit, a fit takes nothing.
    /// - Returns: whether that payment's order now carries this transaction.
    @discardableResult
    func label(_ refundTx: Data, asRefundOf payment: Data, basis: CardsRelayRefundLabel.Basis) throws -> Bool {
        var result = (isNamed: false, isChanged: false)
        try connection.transaction {
            result = try applyLabel(refundTx, of: payment, basis: basis)
        }
        if result.isChanged { signalReadsChange() }
        return result.isNamed
    }

    /// The write rules of `label`, inside a transaction of the caller.
    private func applyLabel(_ refundTx: Data, of payment: Data,
                            basis: CardsRelayRefundLabel.Basis) throws -> (isNamed: Bool, isChanged: Bool) {
        guard let own = try read(payment: payment) else { return (false, false) }
        let holder = try reads(Reads.table.filter(Reads.refundLabelTxId == refundTx && Reads.txId != payment)).first
        let label = CardsRelayRefundLabel(txId: refundTx, basis: basis)
        var isChanged = false
        switch basis {
        case .txid:
            if holder?.refundLabel?.basis == .txid {
                // The first order keeps it; this one's fit is not the transaction CardsRelay gave.
                if own.refundLabel?.basis == .fit {
                    try setLabel(nil, of: payment)
                    isChanged = true
                }
                return (false, isChanged)
            }
            if let holder { try setLabel(nil, of: holder.txId) }
        case .fit:
            let isFree = try holder == nil && !refundTransactionsTaken(from: payment).contains(refundTx)
            guard own.refundLabel == nil, isFree else { return (false, false) }
        }
        guard own.refundLabel != label else { return (true, false) }
        try setLabel(label, of: payment)
        return (true, true)
    }

    /// Takes back a name given by fit; a name by CardsRelay's id stays.
    func dropFitLabel(of payment: Data) throws {
        var isDropped = false
        try connection.transaction {
            guard try read(payment: payment)?.refundLabel?.basis == .fit else { return }
            try setLabel(nil, of: payment)
            isDropped = true
        }
        if isDropped { signalReadsChange() }
    }

    private func setLabel(_ label: CardsRelayRefundLabel?, of payment: Data) throws {
        try connection.run(Reads.table.filter(Reads.txId == payment).update(
            Reads.refundLabelTxId <- label?.txId, Reads.refundLabelBasis <- label?.basis.rawValue))
    }

    func read(payment: Data) throws -> CardsRelayOrderRead? {
        try reads(Reads.table.filter(Reads.txId == payment)).first
    }

    /// The transactions another order holds: named as its refund, or given by CardsRelay as its refund.
    func refundTransactionsTaken(from payment: Data) throws -> Set<Data> {
        try Set(reads(Reads.table.filter(Reads.txId != payment)).flatMap { other in
            [other.refundLabel?.txId, other.refundTxId.flatMap(CardsRelayTransactionId.wire)].compactMap { $0 }
        })
    }

    func labelledReads() throws -> [CardsRelayOrderRead] {
        try reads(Reads.table.filter(Reads.refundLabelTxId != nil))
    }

    private func reads(_ query: Table) throws -> [CardsRelayOrderRead] {
        try Array(connection.prepareRowIterator(query)).map(Self.read)
    }

    private static func read(_ row: Row) throws -> CardsRelayOrderRead {
        guard let network = WalletEnvironment.NetworkKind(rawValue: Int(row[Reads.network])) else {
            throw StoreError.unreadableOrder
        }
        let cards = try row[Reads.cards].map {
            try JSONDecoder().decode([CardsRelayStoredCard].self, from: Data($0.utf8))
        }
        var label: CardsRelayRefundLabel?
        if let txId = row[Reads.refundLabelTxId],
           let basis = row[Reads.refundLabelBasis].flatMap(CardsRelayRefundLabel.Basis.init) {
            label = CardsRelayRefundLabel(txId: txId, basis: basis)
        }
        return CardsRelayOrderRead(
            txId: row[Reads.txId], orderId: row[Reads.orderId], walletId: row[Reads.walletId], network: network,
            status: row[Reads.status], reason: row[Reads.reason], stateReadAt: date(row[Reads.stateReadAt]),
            cards: cards ?? [], cardsReceivedAt: row[Reads.cardsReceivedAt].map(date),
            refundTxId: row[Reads.refundTxId], refundAmount: row[Reads.refundAmount],
            refundSentAt: row[Reads.refundSentAt].map(date), refundLabel: label)
    }

    private nonisolated func signalReadsChange() {
        NotificationCenter.default.post(name: Self.readsDidChange, object: nil)
    }

    /// Deletes the wallet's orders on every network, paid or not, with the purchase row, the metadata and the stored
    /// answer of each payment, and every answer read under the wallet, all or nothing.
    func deleteOrders(ofWallet walletId: Data) async throws {
        let orders = Schema.table.filter(Schema.walletId == walletId)
        let ofWallet = Reads.table.filter(Reads.walletId == walletId)
        var txIds: [Data] = []
        var deletedReads = false
        try connection.transaction {
            // Also the payments that were read and have no saved order: their purchase rows and caches go too.
            let read = try connection.prepareRowIterator(ofWallet.select(Reads.txId)).map { $0[Reads.txId] }
            let ordered = try connection.prepareRowIterator(orders.select(Schema.txId)).compactMap { $0[Schema.txId] }
            txIds = Array(Set(ordered + read))
            deletedReads = try connection.scalar(ofWallet.count) > 0
            for txId in txIds where try deletePurchaseRows(txId) { deletedReads = true }
            try connection.run(ofWallet.delete())
            try connection.run(orders.delete())
        }
        // A card screen also holds the id of a saved order nobody read yet, so deleting one is a change too.
        if deletedReads || !txIds.isEmpty { signalReadsChange() }
        if !txIds.isEmpty { await purchaseRowsDeleted(txIds) }
    }

    /// Deletes the purchase row, the metadata and the stored answer of a payment whose order was deleted while they
    /// were written.
    func deletePurchase(txId: Data, ifOrderIsGone id: String) async throws {
        var isGone = false
        var deletedRead = false
        try connection.transaction {
            isGone = try connection.scalar(Schema.table.filter(Schema.id == id).count) == 0
            if isGone { deletedRead = try deletePurchaseRows(txId) }
        }
        if deletedRead { signalReadsChange() }
        if isGone { await purchaseRowsDeleted([txId]) }
    }

    /// - Returns: whether a stored answer was among them.
    private func deletePurchaseRows(_ txId: Data) throws -> Bool {
        try connection.run(GiftCard.table.filter(GiftCard.txId == txId).delete())
        try connection.run(TransactionMetadata.table.filter(TransactionMetadata.txHashColumn == txId).delete())
        let read = Reads.table.filter(Reads.txId == txId)
        let hadRead = try connection.scalar(read.count) > 0
        try connection.run(read.delete())
        return hadRead
    }

    /// Checked and written in one transaction: `Connection.changes` is shared by the whole app, so the row count of
    /// the update itself could be another write's.
    private func change(_ order: Table, _ setters: [Setter]) throws {
        try connection.transaction {
            guard try connection.scalar(order.count) == 1 else { throw StoreError.orderNotInExpectedState }
            try connection.run(order.update(setters))
        }
    }

    // MARK: - Reads

    func order(id: String) throws -> CardsRelaySavedOrder? {
        try orders(Schema.table.filter(Schema.id == id)).first
    }

    /// The order that this transaction paid.
    func order(payment txId: Data) throws -> CardsRelaySavedOrder? {
        try orders(Schema.table.filter(Schema.txId == txId)).first
    }

    /// The orders of one wallet on one network that are not marked paid or whose purchase lacks something.
    func unlinkedOrders(walletId: Data, network: WalletEnvironment.NetworkKind) throws -> [Unlinked] {
        let own = Schema.table.filter(Schema.walletId == walletId && Schema.network == Int64(network.rawValue))
        return try orders(own).compactMap { order in
            let rows = try order.txId.map { try connection.scalar(GiftCard.table.filter(GiftCard.txId == $0).count) }
            let hasRow = (rows ?? 0) > 0
            let isDescribed = try hasMetadataAndIcon(order)
            return order.paidAt != nil && hasRow && isDescribed ? nil
                : Unlinked(order: order, hasPurchaseRow: hasRow, hasMetadataAndIcon: isDescribed)
        }
    }

    private func hasMetadataAndIcon(_ order: CardsRelaySavedOrder) throws -> Bool {
        guard let txId = order.txId, let metadata = try connection.pluck(
            TransactionMetadataDAOImpl.rows(of: txId, readBy: order.walletId)) else { return false }
        return metadata[TransactionMetadata.service] != nil
            && metadata[TransactionMetadata.txCategoryColumn] != TxMetadataTaxCategory.unknown.rawValue
            && (metadata[TransactionMetadata.customIconId] != nil || order.merchantIconUrl.isEmpty)
    }

    /// The wallets that have orders or stored answers, for a wipe to finish.
    func walletsWithOrders() throws -> Set<Data> {
        let orders = Schema.table.select(distinct: Schema.walletId)
        let reads = Reads.table.select(distinct: Reads.walletId)
        return try Set(connection.prepareRowIterator(orders).map { $0[Schema.walletId] })
            .union(connection.prepareRowIterator(reads).map { $0[Reads.walletId] })
    }

    private func orders(_ query: Table) throws -> [CardsRelaySavedOrder] {
        try Array(connection.prepareRowIterator(query)).map(Self.order)
    }

    private static func order(_ row: Row) throws -> CardsRelaySavedOrder {
        guard let network = WalletEnvironment.NetworkKind(rawValue: Int(row[Schema.network])),
              let price = Decimal(string: row[Schema.price], locale: Locale(identifier: "en_US_POSIX")) else {
            throw StoreError.unreadableOrder
        }
        return CardsRelaySavedOrder(
            id: row[Schema.id], walletId: row[Schema.walletId], network: network,
            paymentAddress: row[Schema.paymentAddress], refundAddress: row[Schema.refundAddress],
            percentDiscount: row[Schema.percentDiscount],
            savingsBasisPoints: row[Schema.savingsBasisPoints].map(Int.init), merchantName: row[Schema.merchantName],
            merchantUrl: row[Schema.merchantUrl], merchantIconUrl: row[Schema.merchantIconUrl], price: price,
            createdAt: Date(timeIntervalSince1970: TimeInterval(row[Schema.createdAt])), txId: row[Schema.txId],
            paidAt: row[Schema.paidAt].map { Date(timeIntervalSince1970: TimeInterval($0)) })
    }

    private static func seconds(_ date: Date) -> Int64 { Int64(date.timeIntervalSince1970) }

    private static func date(_ seconds: Int64) -> Date { Date(timeIntervalSince1970: TimeInterval(seconds)) }
}
