//
//  CardsRelayRefundMetadataProvider.swift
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
import Combine
import CoreData
import DashUIKit
import Foundation

/// A refund payment the store names, with the purchase it returns.
struct CardsRelayRefundTitle: Equatable {
    /// Wire order.
    let refundTxId: Data
    let purchase: GiftCardPurchaseKey
}

/// Titles the incoming payment CardsRelay returned as the merchant's gift card refund (ADR-0003 of
/// cardsrelay-redemption-details). The title is derived from the stored read; nothing is written into the
/// transaction's metadata, and a row it titles opens the normal transaction details.
final class CardsRelayRefundMetadataProvider: MetadataProvider, @unchecked Sendable {
    /// One instance like the other history title providers, which `HomeViewModel` reads.
    static let shared = CardsRelayRefundMetadataProvider(
        labels: {
            let (store, context) = await MainActor.run {
                let factory = DashSpendRepositoryFactory.shared
                return (factory.cardsRelayOrderStore, factory.cardsRelayAPI.callContext.current())
            }
            guard let reads = try? await store.labelledReads() else { return nil }
            return CardsRelayRefundMetadataProvider.titles(of: reads, in: context)
        },
        merchantName: { purchase in
            let store = await MainActor.run { DashSpendRepositoryFactory.shared.cardsRelayOrderStore }
            return await merchantName(of: purchase, in: store)
        },
        isIncoming: { txId in SwiftDashSDKWalletSource.fetch(txid: txId).map { $0.direction == .received } })

    let metadataUpdated = PassthroughSubject<Data, Never>()

    /// Only the active wallet's history is on screen, so only its labels are worth looking for, and a payment is a
    /// refund only while CardsRelay says its order is refunded.
    static func titles(of reads: [CardsRelayOrderRead], in context: CardsRelayCallContext) -> [CardsRelayRefundTitle] {
        reads.filter {
            $0.walletId == context.walletId && $0.network == context.network
                && CardsRelayOrderState(status: $0.status, reason: $0.reason) == .refunded
        }.compactMap { read in
            read.refundLabel.map { CardsRelayRefundTitle(refundTxId: $0.txId, purchase: read.purchase) }
        }
    }

    /// A shielded order has no `gift_cards` row, so its merchant is the one saved with it.
    static func merchantName(of purchase: GiftCardPurchaseKey, in store: CardsRelayOrderStore) async -> String? {
        switch purchase {
        case .transaction(let txId): return await GiftCardsDAOImpl.shared.get(byTxId: txId)?.merchantName
        case .shieldedOrder(let id): return try? await store.order(id: id)?.merchantName
        }
    }

    var availableMetadata: [Data: TxRowMetadata] {
        lock.lock()
        defer { lock.unlock() }
        return metadata
    }

    /// `nil`: the store cannot be read.
    private let labels: @Sendable () async -> [CardsRelayRefundTitle]?
    private let merchantName: @Sendable (GiftCardPurchaseKey) async -> String?
    /// `nil`: the wallet does not hold the transaction.
    private let isIncoming: @Sendable (Data) async -> Bool?
    private let lock = NSLock()
    private var metadata: [Data: TxRowMetadata] = [:]
    /// A named transaction is not in the wallet yet, so its new transactions are worth a look.
    private var isAwaitingPayment = false
    /// A load is reading; a wallet save that lands meanwhile is told to the next one, which `load` starts itself.
    private var isLoading = false
    private var wasSavedWhileLoading = false
    /// A load that has not started; later requests join it.
    private var queued: Task<Void, Never>?
    private var last: Task<Void, Never>?
    private var cancellableBag = Set<AnyCancellable>()

    init(labels: @escaping @Sendable () async -> [CardsRelayRefundTitle]?,
         merchantName: @escaping @Sendable (GiftCardPurchaseKey) async -> String?,
         isIncoming: @escaping @Sendable (Data) async -> Bool?, center: NotificationCenter = .default) {
        self.labels = labels
        self.merchantName = merchantName
        self.isIncoming = isIncoming

        center.publisher(for: CardsRelayOrderStore.readsDidChange)
            .merge(with: center.publisher(for: SwiftDashSDKWalletState.activeWalletDidChangeNotification),
                   center.publisher(for: NSNotification.Name.DWCurrentNetworkDidChange))
            .sink { [weak self] _ in self?.enqueue() }
            .store(in: &cancellableBag)
        center.publisher(for: .NSManagedObjectContextDidSave)
            .sink { [weak self] _ in
                if self?.shouldLoadAfterSave() == true { self?.enqueue() }
            }
            .store(in: &cancellableBag)
        enqueue()
    }

    /// Reads the labels again and tells the history which rows changed.
    func reload() async {
        await enqueue().value
    }

    /// Whether a wallet save is worth a load now: while one is reading it is kept for after it.
    private func shouldLoadAfterSave() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if isLoading {
            wasSavedWhileLoading = true
            return false
        }
        return isAwaitingPayment
    }

    /// Loads run one after another, so an older one never overwrites a newer one.
    @discardableResult
    private func enqueue() -> Task<Void, Never> {
        lock.lock()
        defer { lock.unlock() }
        if let queued { return queued }
        let previous = last
        let task = Task { [weak self] in
            await previous?.value
            await self?.load()
        }
        queued = task
        last = task
        return task
    }

    private func load() async {
        lock.withLock {
            queued = nil
            isLoading = true
            wasSavedWhileLoading = false
        }
        defer {
            let isSaved = lock.withLock { () -> Bool in
                isLoading = false
                return wasSavedWhileLoading
            }
            if isSaved { enqueue() }
        }
        var loaded: [Data: TxRowMetadata] = [:]
        var isAwaiting = false
        guard let current = await labels() else {
            // What cannot be read says nothing: the titles stay, and the next save of the wallet reads again.
            lock.withLock { isAwaitingPayment = true }
            return
        }
        for label in current {
            // A title already given stays while its payment or its merchant cannot be read.
            let shown = availableMetadata[label.refundTxId]
            guard let isIncoming = await isIncoming(label.refundTxId) else {
                isAwaiting = true
                loaded[label.refundTxId] = shown
                continue
            }
            guard isIncoming else { continue }
            guard let merchant = await merchantName(label.purchase) else {
                loaded[label.refundTxId] = shown
                continue
            }
            loaded[label.refundTxId] = TxRowMetadata(
                title: String(localized: "Gift card refund · \(merchant)", comment: "Transaction list: title of an incoming payment that is the refund of a gift card order. %@ = the merchant's name."),
                secondaryIcon: .custom(DashIcon.Transaction.giftCard.assetName, bundle: .dashUIKit))
        }
        let changed = lock.withLock { () -> Set<Data> in
            let changed = Set(metadata.keys).union(loaded.keys).filter { metadata[$0]?.title != loaded[$0]?.title }
            metadata = loaded
            isAwaitingPayment = isAwaiting
            return changed
        }
        await MainActor.run { changed.forEach(metadataUpdated.send) }
    }
}
