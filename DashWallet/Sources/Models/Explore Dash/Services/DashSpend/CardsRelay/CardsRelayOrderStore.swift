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
    /// Core: set once the payment was handed over and is not known to have failed. Shielded: when the wallet first
    /// decided that the order is paid.
    let paidAt: Date?
    /// The payment from the shielded balance; `nil` for a Core order. `txId` is `nil` next to it.
    var shielded: CardsRelayShieldedPayment?
}

/// The payment of an order from the shielded balance, as far as the wallet knows it. Its notes and its amount are
/// never logged.
struct CardsRelayShieldedPayment: Equatable, CardsRelaySecretHolder {
    let duffs: UInt64
    /// Milliseconds since 1970; `nil` while the payment was never started.
    var startedAtMs: UInt64?
    /// The notes the payment spends, each named by its nullifier. Empty until the start, and for a payment that was
    /// only reported.
    var nullifiers: Set<Data> = []
    /// `nil` while nothing was reported.
    var sendResult: CardsRelaySendResult?
    /// `nil` while the payment was never started.
    var state: CardsRelayPaymentState?
    var stateSource: CardsRelayPaymentState.Source?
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
        /// The notes a payment will spend are missing or not whole.
        case notesUnknown
        /// The shielded payment of the order was started before, whatever became of it.
        case paymentAlreadyStarted
        /// More duffs than a column can hold.
        case amountTooLarge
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
    private let log: @Sendable (String) -> Void
    /// The shielded orders whose unreadable row was logged.
    private var unreadable: Set<String> = []

    /// - Parameter purchaseRowsDeleted: told the txids whose `gift_cards` and `tx_userinfo` rows were deleted with
    ///   their wallet, after the deletion succeeded, so that the DAOs forget them.
    init(connection: Connection, now: @escaping @Sendable () -> Date = { Date() },
         log: @escaping @Sendable (String) -> Void = { DWLogger.log(CardsRelayLog.prefix + $0) },
         purchaseRowsDeleted: @escaping @Sendable ([Data]) async -> Void) {
        self.connection = connection
        self.now = now
        self.log = log
        self.purchaseRowsDeleted = purchaseRowsDeleted
    }

    /// The store over the app's database.
    static func onSharedDatabase() -> CardsRelayOrderStore {
        CardsRelayOrderStore(connection: DatabaseConnection.shared.db, purchaseRowsDeleted: { txIds in
            for txId in txIds {
                // The rows are gone already; these calls clear the caches and tell the screens.
                await GiftCardsDAOImpl.shared.delete(byTxId: txId)
                TransactionMetadataDAOImpl.shared.delete(dto: TransactionMetadata(txHash: txId))
            }
        })
    }

    // MARK: - Writes

    /// A plain insert: a second save under one id fails, so it can never erase the txid or the start of a payment
    /// already made.
    func save(_ order: CardsRelaySavedOrder) throws {
        var setters = [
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
            Schema.paidAt <- order.paidAt.map(Self.seconds),
        ]
        if let payment = order.shielded {
            guard let duffs = Int64(exactly: payment.duffs) else { throw StoreError.amountTooLarge }
            setters += [
                Schema.paymentNetwork <- CardsRelayPaymentNetwork.shielded.rawValue,
                Schema.paymentDuffs <- duffs,
                Schema.paymentStartedAtMs <- payment.startedAtMs.map(Int64.init),
                Schema.paymentNullifiers <- Self.blob(payment.nullifiers),
                Schema.sendResult <- payment.sendResult?.rawValue,
                Schema.paymentState <- payment.state?.rawValue,
                Schema.paymentStateSource <- payment.stateSource?.rawValue,
            ]
        }
        try connection.run(Schema.table.insert(setters))
        if order.shielded != nil { signalReadsChange() }
    }

    private static func blob(_ nullifiers: Set<Data>) -> Data? {
        nullifiers.isEmpty ? nil : nullifiers.sorted { $0.lexicographicallyPrecedes($1) }.reduce(Data(), +)
    }

    /// Names the payment about to be handed to the network. Refused for an order that has one or is paid, and for a
    /// shielded one.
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

    /// Repeating it keeps the first time. Refused for an order with no txid, and for a shielded one.
    func markPaid(order id: String) throws {
        let order = Schema.table.filter(Schema.id == id && Schema.txId != nil)
        try connection.transaction {
            guard try isOneCoreOrder(order) else { throw StoreError.orderNotInExpectedState }
            try connection.run(order.filter(Schema.paidAt == nil).update(Schema.paidAt <- Self.seconds(now())))
        }
    }

    /// Removes the order unless a payment was, or is about to be, handed over for it.
    /// - Returns: whether it was removed.
    func removeUnpaid(order id: String) throws -> Bool {
        var removed: CardsRelaySavedOrder?
        try connection.transaction {
            guard let order = try order(id: id), order.txId == nil, order.paidAt == nil,
                  order.shielded.map({ $0.startedAtMs == nil && $0.state == nil }) ?? true else { return }
            try connection.run(Schema.table.filter(Schema.id == id).delete())
            removed = order
        }
        if removed?.shielded != nil { signalReadsChange() }
        return removed != nil
    }

    // MARK: - The payment from the shielded balance

    /// Marks the payment of a shielded order as started, before it is handed to the network. It succeeds once per
    /// order.
    /// - Parameter nullifiers: of every note the payment will spend, 32 bytes each.
    /// - Throws: `unreadableOrder` when it cannot be told whether the payment was started before; any other error is
    ///   of an order that never was, except for `paymentAlreadyStarted`.
    func start(order id: String, nullifiers: [Data]) throws {
        try connection.transaction {
            guard let payment = try orderToPay(id)?.shielded else { throw StoreError.orderNotInExpectedState }
            guard payment.startedAtMs == nil, payment.state == nil else { throw StoreError.paymentAlreadyStarted }
            guard !nullifiers.isEmpty, nullifiers.allSatisfy({ $0.count == 32 }) else {
                throw StoreError.notesUnknown
            }
            try connection.run(Schema.table.filter(Schema.id == id).update(
                Schema.paymentStartedAtMs <- Self.milliseconds(now()),
                Schema.paymentNullifiers <- Self.blob(Set(nullifiers)),
                Schema.paymentState <- CardsRelayPaymentState.possiblyPaid.rawValue,
                Schema.paymentStateSource <- CardsRelayPaymentState.Source.start.rawValue))
        }
        log(CardsRelayLog.shieldedLine(.stateChanged(order: id, from: nil, to: .possiblyPaid, source: .start)))
        signalReadsChange()
    }

    /// A read that fails for any reason tells as little of an earlier start as a row that cannot be read.
    private func orderToPay(_ id: String) throws -> CardsRelaySavedOrder? {
        do {
            return try order(id: id)
        } catch {
            throw StoreError.unreadableOrder
        }
    }

    /// Decides again whether a shielded order is paid, and keeps a result of the send. Refused for an order that is
    /// gone and for a Core one.
    /// - Returns: the state now; `nil` while the payment was never started.
    @discardableResult
    func apply(_ evidence: CardsRelayPaymentState.Evidence, order id: String) throws -> CardsRelayPaymentState? {
        var written = StateWrite()
        try connection.transaction { written = try writeState(evidence, order: id) }
        written.lines.forEach { log(CardsRelayLog.shieldedLine($0)) }
        if written.isChanged { signalReadsChange() }
        return written.state
    }

    /// What `writeState` did, to be logged and announced once its transaction is committed.
    private struct StateWrite {
        var state: CardsRelayPaymentState?
        var isChanged = false
        var lines: [CardsRelayLog.ShieldedStep] = []
    }

    /// The only writer of the payment state after the start, inside a transaction of the caller.
    private func writeState(_ evidence: CardsRelayPaymentState.Evidence, order id: String) throws -> StateWrite {
        guard let payment = try order(id: id)?.shielded else { throw StoreError.orderNotInExpectedState }
        let isStarted = payment.startedAtMs != nil
        var written = StateWrite(state: payment.state)
        var setters: [Setter] = []
        switch evidence {
        case .row:
            // An order never started has no notes to find a row by.
            guard isStarted else { return written }
        case .send(let result, _):
            if !isStarted {
                written.lines.append(.startMissing(order: id, result))
                if result == .notSent { return written }
                setters.append(Schema.paymentStartedAtMs <- Self.milliseconds(now()))
            }
            setters.append(Schema.sendResult <- result.rawValue)
        case .answer:
            break
        }
        if let new = CardsRelayPaymentState.decide(evidence, current: payment.state, sendResult: payment.sendResult),
           new.state != payment.state {
            setters += [Schema.paymentState <- new.state.rawValue, Schema.paymentStateSource <- new.source.rawValue]
            if new.state == .paid { setters.append(Schema.paidAt <- Self.seconds(now())) }
            written.lines.append(.stateChanged(order: id, from: payment.state, to: new.state, source: new.source))
            written.state = new.state
            written.isChanged = true
        }
        if !setters.isEmpty { try connection.run(Schema.table.filter(Schema.id == id).update(setters)) }
        return written
    }

    // MARK: - What CardsRelay answered

    /// Posted after a change of what is stored about a payment; a repeated answer posts nothing.
    static let readsDidChange = Notification.Name("CardsRelayOrderReadsDidChange")

    /// Keeps CardsRelay's answer about a purchase. Cards and refund facts it does not carry stay as stored. A refund is
    /// final, and so is a card unless it is refunded: the card screen and the check at the app start can ask at once,
    /// and an answer that says less is the older one, whichever arrives first. It leaves the stored state. An answer
    /// about a shielded order also decides whether it is paid, in the same transaction, and always needs its saved
    /// order.
    /// - Parameter requiringSavedOrder: a Core payment had a saved order when it was asked about; if that order is gone
    ///   (its wallet was wiped), nothing is written and the call throws.
    @discardableResult
    func record(_ order: CardsRelayOrder, purchase: GiftCardPurchaseKey, walletId: Data,
                network: WalletEnvironment.NetworkKind, requiringSavedOrder: Bool = false) throws
        -> CardsRelayOrderRead {
        var previous: CardsRelayOrderRead?
        var current: CardsRelayOrderRead?
        var isLabelChanged = false
        var written = StateWrite()
        try connection.transaction {
            let payment: Data?
            switch purchase {
            case .transaction(let txId):
                payment = txId
                if requiringSavedOrder, try connection.scalar(Schema.table.filter(Schema.txId == txId).count) == 0 {
                    throw StoreError.orderNotInExpectedState
                }
            case .shieldedOrder(let id):
                payment = nil
                guard order.id == id else { throw StoreError.orderNotInExpectedState }
                written = try writeState(.answer(order.status, order.reason), order: id)
            }
            previous = try read(purchase: purchase)
            let sent = (order.cards ?? []).map(CardsRelayStoredCard.init).filter(\.hasSomethingToRedeem)
            let cards = sent.isEmpty ? previous?.cards ?? [] : sent
            let state = CardsRelayOrderState(status: order.status.wire, reason: order.reason?.wire)
            let final = previous.flatMap { stored in
                let isRefunded = CardsRelayOrderState(status: stored.status, reason: stored.reason) == .refunded
                return state != .refunded && (isRefunded || !stored.cards.isEmpty && sent.isEmpty) ? stored : nil
            }
            let receivedAt = previous?.cardsReceivedAt ?? (cards.isEmpty ? nil : now())
            let sentAt = order.refund?.sentAt ?? previous?.refundSentAt
            let cardsJSON = cards.isEmpty ? nil : String(bytes: try JSONEncoder().encode(cards), encoding: .utf8)
            try connection.run(Reads.table.insert(
                or: .replace,
                Reads.payment <- payment,
                Reads.orderId <- order.id,
                Reads.walletId <- walletId,
                Reads.network <- Int64(network.rawValue),
                Reads.status <- final?.status ?? order.status.wire,
                Reads.reason <- final == nil ? order.reason?.wire : final?.reason,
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
            if state == .refunded, let text = order.givenRefundTxId {
                // All or nothing, and never the answer with it: a name that cannot be written leaves the answer kept
                // and is written later from what is kept.
                do {
                    try connection.savepoint("refund_label") {
                        if let given = CardsRelayTransactionId.wire(of: text) {
                            isLabelChanged = try applyLabel(given, of: purchase, basis: .txid).isChanged
                        } else if try read(purchase: purchase)?.refundLabel?.basis == .fit {
                            try setLabel(nil, of: purchase)
                            isLabelChanged = true
                        }
                    }
                } catch {
                    isLabelChanged = false
                    // Said once per answer, with no id: the name is written later from what is kept.
                    DWLogger.log(CardsRelayLog.prefix + "store reason=labelNotWritten")
                }
            }
            current = try read(purchase: purchase)
        }
        written.lines.forEach { log(CardsRelayLog.shieldedLine($0)) }
        guard let current else { throw StoreError.unreadableOrder }
        var unchanged = previous
        unchanged?.stateReadAt = current.stateReadAt
        // A label that moved from another order changes that order's title too.
        if unchanged != current || isLabelChanged || written.isChanged { signalReadsChange() }
        return current
    }

    /// Names `refundTx` as the refund of `purchase`, as far as the write rules allow: CardsRelay's id takes the name
    /// from another order's fit, a fit takes nothing and never names the refund of a shielded order.
    /// - Returns: whether that purchase now carries this transaction.
    @discardableResult
    func label(_ refundTx: Data, asRefundOf purchase: GiftCardPurchaseKey, basis: CardsRelayRefundLabel.Basis) throws
        -> Bool {
        var result = (isNamed: false, isChanged: false)
        try connection.transaction {
            result = try applyLabel(refundTx, of: purchase, basis: basis)
        }
        if result.isChanged { signalReadsChange() }
        return result.isNamed
    }

    enum RefundNaming {
        case named, heldByAnotherOrder, idUnreadable
        /// Its wallet was wiped meanwhile.
        case answerGone
    }

    /// Names the refund of `purchase` by the transaction id CardsRelay gave. Changes nothing when it carries it already.
    func nameRefund(by text: String, of purchase: GiftCardPurchaseKey) throws -> RefundNaming {
        guard let given = CardsRelayTransactionId.wire(of: text) else { return .idUnreadable }
        if try label(given, asRefundOf: purchase, basis: .txid) { return .named }
        return try read(purchase: purchase) == nil ? .answerGone : .heldByAnotherOrder
    }

    /// The write rules of `label`, inside a transaction of the caller.
    private func applyLabel(_ refundTx: Data, of purchase: GiftCardPurchaseKey,
                            basis: CardsRelayRefundLabel.Basis) throws -> (isNamed: Bool, isChanged: Bool) {
        guard let own = try read(purchase: purchase) else { return (false, false) }
        let holder = try reads(Reads.table.filter(Reads.refundLabelTxId == refundTx)).first { $0.purchase != purchase }
        let label = CardsRelayRefundLabel(txId: refundTx, basis: basis)
        var isChanged = false
        switch basis {
        case .txid:
            if holder?.refundLabel?.basis == .txid {
                // The first order keeps it; this one's fit is not the transaction CardsRelay gave.
                if own.refundLabel?.basis == .fit {
                    try setLabel(nil, of: purchase)
                    isChanged = true
                }
                return (false, isChanged)
            }
            if let holder { try setLabel(nil, of: holder.purchase) }
        case .fit:
            switch purchase {
            case .transaction: break
            case .shieldedOrder: return (false, false)
            }
            let isFree = try holder == nil && !refundTransactionsTaken(from: purchase).contains(refundTx)
            guard own.refundLabel == nil, isFree else { return (false, false) }
        }
        guard own.refundLabel != label else { return (true, false) }
        try setLabel(label, of: purchase)
        return (true, true)
    }

    /// Takes back a name given by fit; a name by CardsRelay's id stays.
    func dropFitLabel(of purchase: GiftCardPurchaseKey) throws {
        var isDropped = false
        try connection.transaction {
            guard try read(purchase: purchase)?.refundLabel?.basis == .fit else { return }
            try setLabel(nil, of: purchase)
            isDropped = true
        }
        if isDropped { signalReadsChange() }
    }

    private func setLabel(_ label: CardsRelayRefundLabel?, of purchase: GiftCardPurchaseKey) throws {
        try connection.run(Self.answer(about: purchase).update(
            Reads.refundLabelTxId <- label?.txId, Reads.refundLabelBasis <- label?.basis.rawValue))
    }

    func read(purchase: GiftCardPurchaseKey) throws -> CardsRelayOrderRead? {
        try reads(Self.answer(about: purchase)).first
    }

    private static func answer(about purchase: GiftCardPurchaseKey) -> Table {
        switch purchase {
        case .transaction(let txId): return Reads.table.filter(Reads.payment == txId)
        case .shieldedOrder(let id): return Reads.table.filter(Reads.payment == nil && Reads.orderId == id)
        }
    }

    /// The transactions another order holds: named as its refund, or given by CardsRelay as its refund.
    func refundTransactionsTaken(from purchase: GiftCardPurchaseKey) throws -> Set<Data> {
        try Set(reads(Reads.table).filter { $0.purchase != purchase }.flatMap { other in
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
            txId: row[Reads.payment], orderId: row[Reads.orderId], walletId: row[Reads.walletId], network: network,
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
        var deletedShielded = false
        try connection.transaction {
            deletedShielded = try connection.prepareRowIterator(orders).map { try !Self.isCore($0) }.contains(true)
            // Also the payments that were read and have no saved order: their purchase rows and caches go too.
            let read = try connection.prepareRowIterator(ofWallet.select(Reads.payment))
                .compactMap { $0[Reads.payment] }
            let ordered = try connection.prepareRowIterator(orders.select(Schema.txId)).compactMap { $0[Schema.txId] }
            txIds = Array(Set(ordered + read))
            deletedReads = try connection.scalar(ofWallet.count) > 0
            for txId in txIds where try deletePurchaseRows(txId) { deletedReads = true }
            try connection.run(ofWallet.delete())
            try connection.run(orders.delete())
        }
        // A card screen also holds the id of a saved order nobody read yet, so deleting one is a change too.
        if deletedReads || deletedShielded || !txIds.isEmpty { signalReadsChange() }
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
            guard try isOneCoreOrder(order) else { throw StoreError.orderNotInExpectedState }
            try connection.run(order.update(setters))
        }
    }

    /// The payment network is read from the row and not asked for in the statement, so Core orders are written in the
    /// tables of the previous version too.
    private func isOneCoreOrder(_ order: Table) throws -> Bool {
        try connection.prepareRowIterator(order).map(Self.isCore) == [true]
    }

    /// Whether the row is known to be a Core order; the tables of the previous version hold no other. One of a payment
    /// network the app does not know is not.
    private static func isCore(_ row: Row) throws -> Bool {
        do {
            return try row.get(Schema.paymentNetwork) == CardsRelayPaymentNetwork.core.rawValue
        } catch QueryError.noSuchColumn {
            return true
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

    /// The shielded orders of one wallet on one network. One that cannot be read is left out and hides no other.
    func shieldedOrders(walletId: Data, network: WalletEnvironment.NetworkKind) throws -> [CardsRelaySavedOrder] {
        let own = Schema.table.filter(Schema.walletId == walletId && Schema.network == Int64(network.rawValue))
        return try connection.prepareRowIterator(own).compactMap { row in
            guard try !Self.isCore(row) else { return nil }
            do {
                return try Self.order(row)
            } catch StoreError.unreadableOrder {
                logUnreadable(row[Schema.id])
                return nil
            }
        }
    }

    /// Once per order: the orders are read again after every change.
    private func logUnreadable(_ id: String) {
        guard unreadable.insert(id).inserted else { return }
        log(CardsRelayLog.shieldedLine(.storageFailed(order: id, .row)))
    }

    /// The Core orders of one wallet on one network that are not marked paid or whose purchase lacks something. A
    /// shielded order never has a purchase row, so it is not among them.
    func unlinkedOrders(walletId: Data, network: WalletEnvironment.NetworkKind) throws -> [Unlinked] {
        let own = Schema.table.filter(Schema.walletId == walletId && Schema.network == Int64(network.rawValue))
        let core = try connection.prepareRowIterator(own).compactMap { try Self.isCore($0) ? Self.order($0) : nil }
        return try core.compactMap { order in
            let rows = try order.txId.map { try connection.scalar(GiftCard.table.filter(GiftCard.txId == $0).count) }
            let hasRow = (rows ?? 0) > 0
            let isDescribed = try hasMetadataAndIcon(order)
            return order.paidAt != nil && hasRow && isDescribed ? nil
                : Unlinked(order: order, hasPurchaseRow: hasRow, hasMetadataAndIcon: isDescribed)
        }
    }

    private func hasMetadataAndIcon(_ order: CardsRelaySavedOrder) throws -> Bool {
        guard let txId = order.txId, let metadata = try connection.pluck(
            TransactionMetadata.table.filter(TransactionMetadata.txHashColumn == txId)) else { return false }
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
        return try CardsRelaySavedOrder(
            id: row[Schema.id], walletId: row[Schema.walletId], network: network,
            paymentAddress: row[Schema.paymentAddress], refundAddress: row[Schema.refundAddress],
            percentDiscount: row[Schema.percentDiscount],
            savingsBasisPoints: row[Schema.savingsBasisPoints].map(Int.init), merchantName: row[Schema.merchantName],
            merchantUrl: row[Schema.merchantUrl], merchantIconUrl: row[Schema.merchantIconUrl], price: price,
            createdAt: Date(timeIntervalSince1970: TimeInterval(row[Schema.createdAt])), txId: row[Schema.txId],
            paidAt: row[Schema.paidAt].map { Date(timeIntervalSince1970: TimeInterval($0)) },
            shielded: isCore(row) ? nil : shieldedPayment(row))
    }

    private static func shieldedPayment(_ row: Row) throws -> CardsRelayShieldedPayment {
        guard try row.get(Schema.paymentNetwork) == CardsRelayPaymentNetwork.shielded.rawValue,
              let duffs = try row.get(Schema.paymentDuffs).flatMap(UInt64.init(exactly:)),
              let nullifiers = try ShieldedPaymentMatch.nullifiers(in: row.get(Schema.paymentNullifiers) ?? Data())
        else {
            throw StoreError.unreadableOrder
        }
        return try CardsRelayShieldedPayment(
            duffs: duffs, startedAtMs: known(row.get(Schema.paymentStartedAtMs), UInt64.init(exactly:)),
            nullifiers: nullifiers, sendResult: known(row.get(Schema.sendResult), CardsRelaySendResult.init),
            state: known(row.get(Schema.paymentState), CardsRelayPaymentState.init),
            stateSource: known(row.get(Schema.paymentStateSource), CardsRelayPaymentState.Source.init))
    }

    /// NULL is `nil`; a value the app does not know is an error, never a missing one.
    private static func known<Stored, Known>(_ value: Stored?, _ make: (Stored) -> Known?) throws -> Known? {
        guard let value else { return nil }
        guard let known = make(value) else { throw StoreError.unreadableOrder }
        return known
    }

    private static func seconds(_ date: Date) -> Int64 { Int64(date.timeIntervalSince1970) }

    private static func milliseconds(_ date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1000).rounded())
    }

    private static func date(_ seconds: Int64) -> Date { Date(timeIntervalSince1970: TimeInterval(seconds)) }
}
