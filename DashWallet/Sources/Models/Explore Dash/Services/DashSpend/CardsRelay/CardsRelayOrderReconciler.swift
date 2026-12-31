//
//  CardsRelayOrderReconciler.swift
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
import Foundation

private let logger = AppLogger(category: "cardsrelay-orders")

/// The wallets whose wipe has begun and whose saved orders may still be there. Written before the first deletion, so
/// a wipe that was cut off is finished later, while a wallet that is only missing (a new phone, a backup) keeps its
/// orders. Never part of a backup: on another phone every wallet is missing, and a record would delete its orders.
@MainActor
final class CardsRelayWipeRecord {
    /// Holds one empty file per wallet, named by its id, so that no change can touch the record of another wallet.
    private let folder: URL
    /// Wallets whose file could not be written: this run still finishes their wipe.
    private var unsaved: Set<Data> = []

    nonisolated init(folder: URL = .applicationSupportDirectory.appending(path: "CardsRelayWipes")) {
        self.folder = folder
    }

    /// A folder that cannot be listed now is listed again at the next use.
    var walletIds: Set<Data> {
        do {
            return try unsaved.union(FileManager.default.contentsOfDirectory(atPath: folder.path)
                .compactMap { Data(hexString: $0) })
        } catch CocoaError.fileReadNoSuchFile {
            return unsaved
        } catch {
            logger.warning("\(CardsRelayLog.prefix, privacy: .public)reading the wallet wipes failed: \(error)")
            return unsaved
        }
    }

    func add(_ walletIds: Set<Data>) {
        guard !walletIds.isEmpty else { return }
        unsaved.formUnion(walletIds)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            var folder = folder
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try folder.setResourceValues(values)
            for walletId in walletIds {
                try Data().write(to: file(of: walletId))
                unsaved.remove(walletId)
            }
        } catch {
            logger.warning("\(CardsRelayLog.prefix, privacy: .public)recording a wallet wipe failed: \(error)")
        }
    }

    /// A file that cannot be removed only has the deletion of orders that are gone repeated.
    func remove(_ walletIds: Set<Data>) {
        unsaved.subtract(walletIds)
        for file in walletIds.map(file(of:)) where FileManager.default.fileExists(atPath: file.path) {
            do {
                try FileManager.default.removeItem(at: file)
            } catch {
                logger.warning("\(CardsRelayLog.prefix, privacy: .public)clearing a wallet wipe failed: \(error)")
            }
        }
    }

    private func file(of walletId: Data) -> URL { folder.appending(path: walletId.hexEncodedString()) }
}

/// Sets saved CardsRelay orders right after a purchase was cut off: links an order to its payment once the wallet knows
/// the transaction, writes a purchase row, metadata or icon that is missing, removes an old order that no payment was
/// handed over for, and finishes the deletion of a wiped wallet's orders. Of the orders paid from the shielded balance
/// it only removes those never started. Every pass can be repeated; one that finds nothing to do writes nothing.
@MainActor
final class CardsRelayOrderReconciler {
    enum Trigger: Equatable {
        case launch
        case walletOrNetworkChanged
        /// The active wallet has fully synced.
        case syncDone
        /// The wallet stored something new while an order waits for its transaction.
        case newTransactions
    }

    struct Dependencies {
        /// The active wallet and network.
        var context: () -> CardsRelayCallContext
        var store: () -> CardsRelayOrderStore
        /// Writes the purchase the history shows.
        /// - Returns: whether its row is there now.
        var record: (GiftCardPurchaseRecord) async -> Bool
        /// Whether the wallet has this transaction (wire-order txid); `nil` when that cannot be told now.
        var knowsTransaction: (_ txId: Data, _ walletId: Data) async -> Bool?
        /// Writes the metadata and the icon of a purchase whose row is there, as far as they are missing.
        var repairMetadata: (GiftCardPurchaseRecord) async -> Void
        var wipes = CardsRelayWipeRecord()
        /// The ids of every wallet on the device. Throws when the list cannot be read.
        var walletsOnDevice: () throws -> Set<Data>
        var newTransactions: () -> AnyPublisher<Void, Never>
        var now: () -> Date = { Date() }
        var log: (CardsRelayPurchaseLog.Step) -> Void = { CardsRelayPurchaseLog.write($0) }
        var logShielded: (CardsRelayLog.ShieldedStep) -> Void = {
            DWLogger.log(CardsRelayLog.prefix + CardsRelayLog.shieldedLine($0))
        }
    }

    /// An order that holds no txid is kept this long. One that holds a txid may be paid, however old it is: «synced»
    /// does not prove that the wallet has stored its transactions.
    private static let unpaidOrderLifetime: TimeInterval = 24 * 60 * 60

    private let dependencies: Dependencies
    /// The paid orders whose metadata or icon this run has tried to repair.
    private var repaired: Set<String> = []
    private var isRunning = false
    private var runsAgain = false
    private var triggers: AnyCancellable?
    private var newTransactions: AnyCancellable?

    init(_ dependencies: Dependencies) {
        self.dependencies = dependencies
    }

    /// Runs a pass for the launch, then one per trigger.
    func start(on triggers: AnyPublisher<Trigger, Never>) {
        self.triggers = triggers.prepend(.launch).sink { [weak self] trigger in
            Task { @MainActor in await self?.run(trigger) }
        }
    }

    /// Runs one pass. While one is running, any number of calls make it one more after that.
    func run(_ trigger: Trigger) async {
        if trigger == .launch { forgetWipesThatDidNotHappen() }
        guard !isRunning else {
            runsAgain = true
            return
        }
        isRunning = true
        repeat {
            runsAgain = false
            await pass()
        } while runsAgain
        isRunning = false
    }

    private var currentSession: CardsRelaySessionKey? {
        let context = dependencies.context()
        return context.walletId.map { CardsRelaySessionKey(walletId: $0, network: context.network) }
    }

    // MARK: - One pass

    /// Finishes for the wallet it started with; a switch meanwhile starts another pass.
    private func pass() async {
        let store = dependencies.store()
        do {
            let wallets = try await store.walletsWithOrders()
            await finishWipes()
            guard let session = currentSession, wallets.contains(session.walletId) else { return follow(false) }

            var isWaiting = false
            for unlinked in try await store.unlinkedOrders(walletId: session.walletId, network: session.network) {
                let isLeftWaiting = await settle(unlinked, store)
                isWaiting = isWaiting || isLeftWaiting
            }
            follow(isWaiting)
            for order in try await store.shieldedOrders(walletId: session.walletId, network: session.network)
                where order.shielded?.startedAtMs == nil {
                await removeIfOld(order, store)
            }
        } catch {
            dependencies.log(.storageFailed(order: nil, .read, .background))
        }
    }

    /// - Returns: whether the order still waits for its transaction.
    private func settle(_ unlinked: CardsRelayOrderStore.Unlinked, _ store: CardsRelayOrderStore) async -> Bool {
        let order = unlinked.order
        guard let txId = order.txId else {
            await removeIfOld(order, store)
            return false
        }
        if order.paidAt == nil {
            // Only a payment that was handed over has a purchase row, so the row alone proves it.
            let isKnown = unlinked.hasPurchaseRow ? true : await dependencies.knowsTransaction(txId, order.walletId)
            guard isKnown == true else { return true }
            do {
                try await store.markPaid(order: order.id)
            } catch {
                dependencies.log(.storageFailed(order: order.id, .markPaid, .background))
                return true
            }
        }
        await link(order, txId: txId, unlinked)
        // The wallet can be wiped while its purchase is written: what came back after the deletion goes again.
        do {
            try await store.deletePurchase(txId: txId, ifOrderIsGone: order.id)
        } catch {
            dependencies.log(.storageFailed(order: order.id, .deleteWallet, .background))
        }
        return false
    }

    /// Writes what the paid order's purchase lacks. A row that is there may hold the card by now: it is never written
    /// again, only its metadata and icon are, once per run.
    private func link(_ order: CardsRelaySavedOrder, txId: Data, _ unlinked: CardsRelayOrderStore.Unlinked) async {
        let purchase = GiftCardPurchaseRecord(
            txidWire: txId, provider: .cardsRelay, merchantName: order.merchantName, merchantUrl: order.merchantUrl,
            merchantIconUrl: order.merchantIconUrl, price: order.price, note: nil)
        if !unlinked.hasPurchaseRow {
            guard await dependencies.record(purchase) else {
                return dependencies.log(.storageFailed(order: order.id, .record, .background))
            }
        } else if !unlinked.hasMetadataAndIcon, repaired.insert(order.id).inserted {
            await dependencies.repairMetadata(purchase)
        }
        if order.paidAt == nil || !unlinked.hasPurchaseRow { dependencies.log(.linked(order: order.id, txId: txId)) }
    }

    private func removeIfOld(_ order: CardsRelaySavedOrder, _ store: CardsRelayOrderStore) async {
        guard dependencies.now().timeIntervalSince(order.createdAt) >= Self.unpaidOrderLifetime else { return }
        do {
            guard try await store.removeUnpaid(order: order.id) else { return }
            if order.shielded == nil {
                dependencies.log(.removed(order: order.id))
            } else {
                dependencies.logShielded(.removed(order: order.id))
            }
        } catch {
            if order.shielded == nil {
                dependencies.log(.storageFailed(order: order.id, .remove, .background))
            } else {
                dependencies.logShielded(.storageFailed(order: order.id, .remove))
            }
        }
    }

    private func follow(_ isWaiting: Bool) {
        guard isWaiting else {
            newTransactions = nil
            return
        }
        guard newTransactions == nil else { return }
        newTransactions = dependencies.newTransactions().sink { [weak self] in
            Task { @MainActor in await self?.run(.newTransactions) }
        }
    }

    // MARK: - Wiped wallets

    /// Called before the first wallet is deleted, with every wallet that is about to be. Only those that are on the
    /// device are recorded: the SDK also loads, and a wipe also deletes, a wallet whose recovery phrase is missing,
    /// as after a move to a new phone, and nobody wiped that one. Records nothing when the list of wallets cannot be
    /// read. A record that cannot be written does not stop the wipe: this run still finishes it.
    func recordWipe(ofWallets walletIds: Set<Data>) {
        guard let onDevice = walletsOnDevice() else { return }
        dependencies.wipes.add(walletIds.intersection(onDevice))
    }

    /// Called once the deletion of these very wallets succeeded. A failure is logged and repeated on a later pass.
    func deleteOrders(ofWallets walletIds: Set<Data>) async {
        dependencies.wipes.add(walletIds)
        let store = dependencies.store()
        for walletId in walletIds {
            do {
                try await store.deleteOrders(ofWallet: walletId)
                dependencies.wipes.remove([walletId])
            } catch {
                dependencies.log(.storageFailed(order: nil, .deleteWallet, .background))
            }
        }
    }

    /// Also called once a wipe of the whole app deleted every wallet. Deletes the orders of the recorded wallets that
    /// are gone; those of a wallet nobody wiped stay, also when it is not on the device. One that is still on the
    /// device is being wiped right now, or its wipe failed: its orders stay. Deletes nothing when the list of wallets
    /// cannot be read.
    func finishWipes() async {
        let wiped = dependencies.wipes.walletIds
        guard !wiped.isEmpty, let onDevice = walletsOnDevice() else { return }
        await deleteOrders(ofWallets: wiped.subtracting(onDevice))
    }

    /// No wipe runs at launch, so a recorded wallet that is on the device was not wiped, or was restored since.
    private func forgetWipesThatDidNotHappen() {
        guard !dependencies.wipes.walletIds.isEmpty, let onDevice = walletsOnDevice() else { return }
        dependencies.wipes.remove(onDevice)
    }

    private func walletsOnDevice() -> Set<Data>? {
        do {
            return try dependencies.walletsOnDevice()
        } catch {
            dependencies.log(.storageFailed(order: nil, .readWallets, .background))
            return nil
        }
    }
}
