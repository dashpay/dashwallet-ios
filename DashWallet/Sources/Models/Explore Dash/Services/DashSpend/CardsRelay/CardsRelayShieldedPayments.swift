//
//  CardsRelayShieldedPayments.swift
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
import Foundation
import os

/// Tells which row of the shielded history is the payment of which saved order, and brings the stored states up to
/// date with those rows. It works for the active wallet and network only.
final class CardsRelayShieldedPayments: Sendable {
    /// The order a row of the history paid.
    struct Purchase: Equatable {
        let orderId: String
        let merchantName: String
        let merchantIconUrl: String?
    }

    /// The payment of one order in the history.
    struct Row {
        let state: CardsRelayPaymentState.Row
        /// `nil` when the history has none, or cannot be read.
        let item: ShieldedActivityItem?

        /// Whether the history was read. When it was not, the row says nothing about the payment.
        var isRead: Bool { item != nil || state == .none }
    }

    private struct Payment: SavedShieldedPayment, Equatable {
        let purchase: Purchase
        let recipientAddress: Data
        let nullifiers: Set<Data>
        let startedAtMs: UInt64

        /// - Returns: `nil` for an order that can match no row: never started, only reported, or saved with an address
        ///   that is no shielded address of its network.
        init?(_ order: CardsRelaySavedOrder) {
            guard let payment = order.shielded, let startedAtMs = payment.startedAtMs, !payment.nullifiers.isEmpty,
                  let address = ShieldedDestination.raw43(order.paymentAddress, onMainnet: order.network == .mainnet)
            else { return nil }
            purchase = Purchase(orderId: order.id, merchantName: order.merchantName,
                                merchantIconUrl: order.merchantIconUrl)
            recipientAddress = address
            nullifiers = payment.nullifiers
            self.startedAtMs = startedAtMs
        }
    }

    private struct Snapshot: Equatable {
        let context: CardsRelayCallContext
        let payments: [Payment]
    }

    private let context: @Sendable () -> CardsRelayCallContext
    private let store: CardsRelayOrderStore
    /// The sent payments of a wallet on a network; `nil` when they cannot be told now.
    private let rows: @Sendable (CardsRelaySessionKey) async -> [ShieldedActivityItem]?
    private let log: @Sendable (String) -> Void
    private let snapshot = OSAllocatedUnfairLock<Snapshot?>(initialState: nil)

    /// `purchase(paidBy:)` answers differently from now on. Sent on the main thread.
    @MainActor let purchasesDidChange = PassthroughSubject<Void, Never>()

    /// A pass that has not started; later requests join it.
    @MainActor private var queued: Task<Void, Never>?
    @MainActor private var last: Task<Void, Never>?
    @MainActor private var isStoreFailureLogged = false
    @MainActor private var triggers: AnyCancellable?
    /// Whether one pass compared every order that needed it with the history.
    @MainActor private let isUpToDate = CurrentValueSubject<Bool, Never>(false)

    init(context: @escaping @Sendable () -> CardsRelayCallContext, store: CardsRelayOrderStore,
         rows: @escaping @Sendable (CardsRelaySessionKey) async -> [ShieldedActivityItem]?,
         log: @escaping @Sendable (String) -> Void = { DWLogger.log(CardsRelayLog.prefix + $0) }) {
        self.context = context
        self.store = store
        self.rows = rows
        self.log = log
    }

    // MARK: - Reading

    /// The order this row of the active wallet's history paid, from the orders read last. Reads nothing; safe from any
    /// thread.
    func purchase(paidBy row: ShieldedPaymentMatch) -> Purchase? {
        guard let snapshot = snapshot.withLock({ $0 }), snapshot.context == context() else { return nil }
        return row.payment(in: snapshot.payments)?.purchase
    }

    /// The payment of this order in the history. What cannot be read is `.unknown`, never `.none`.
    func row(of order: CardsRelaySavedOrder) async -> Row {
        let session = CardsRelaySessionKey(walletId: order.walletId, network: order.network)
        guard let orders = try? await store.shieldedOrders(walletId: order.walletId, network: order.network),
              let items = await rows(session) else { return Row(state: .unknown, item: nil) }
        return Self.row(Self.items(items, of: orders.compactMap(Payment.init))[order.id])
    }

    /// The item of each order's payment.
    private static func items(_ items: [ShieldedActivityItem], of payments: [Payment])
        -> [String: ShieldedActivityItem] {
        payingRows(among: items, match: \.match) { $0.payment(in: payments)?.purchase }.mapValues(\.row)
    }

    /// The row that paid each order, with that order, by its id. Of several that fit the earliest: an order is started
    /// once, so its own is the first, and a later payment with the same notes is another one. `purchase` is asked once
    /// for each row.
    static func payingRows<HistoryRow>(among rows: some Sequence<HistoryRow>,
                                       match: (HistoryRow) -> ShieldedPaymentMatch,
                                       purchase: (ShieldedPaymentMatch) -> Purchase?)
        -> [String: (row: HistoryRow, purchase: Purchase)] {
        var found: [String: (row: HistoryRow, purchase: Purchase, createdAtMs: UInt64)] = [:]
        for row in rows {
            let match = match(row)
            guard let paid = purchase(match) else { continue }
            if let earlier = found[paid.orderId], earlier.createdAtMs <= match.createdAtMs { continue }
            found[paid.orderId] = (row, paid, match.createdAtMs)
        }
        return found.mapValues { ($0.row, $0.purchase) }
    }

    private static func row(_ item: ShieldedActivityItem?) -> Row {
        guard let item else { return Row(state: .none, item: nil) }
        switch item.status {
        case .pending: return Row(state: .pending, item: item)
        case .confirmed: return Row(state: .confirmed, item: item)
        case .failed: return Row(state: .failed, item: item)
        case .unknown: return Row(state: .unknown, item: item)
        }
    }

    // MARK: - Bringing states up to date

    /// Refreshes now and then at every trigger.
    @MainActor
    func start(on triggers: AnyPublisher<Void, Never>) {
        self.triggers = triggers.prepend(()).sink { [weak self] in
            Task { @MainActor in await self?.refresh() }
        }
    }

    /// Returns once a pass started by `start` has compared the saved orders with the history. The history cannot be
    /// read before the wallet is opened, so at a launch this waits for that.
    @MainActor
    func broughtUpToDate() async {
        for await isDone in isUpToDate.values where isDone { return }
    }

    /// What `start` follows in the app: a change of the stored orders, the start of the wallet, whose history can be
    /// read from then on, and `historyAndWalletChanges`.
    static func changes(center: NotificationCenter = .default,
                        pace: DispatchQueue.SchedulerTimeType.Stride = .seconds(2)) -> AnyPublisher<Void, Never> {
        center.publisher(for: CardsRelayOrderStore.readsDidChange)
            .merge(with: center.publisher(for: SwiftDashSDKHost.runtimeDidStartNotification))
            .map { _ in () }
            .merge(with: historyAndWalletChanges(center: center, pace: pace))
            .eraseToAnyPublisher()
    }

    /// A change of the wallet, of the network or of the rows of the shielded history.
    static func historyAndWalletChanges(center: NotificationCenter = .default,
                                        pace: DispatchQueue.SchedulerTimeType.Stride = .seconds(2))
        -> AnyPublisher<Void, Never> {
        center.publisher(for: SwiftDashSDKWalletState.activeWalletDidChangeNotification)
            .merge(with: center.publisher(for: NSNotification.Name.DWCurrentNetworkDidChange))
            .map { _ in () }
            .merge(with: rowChanges(center: center, pace: pace))
            .eraseToAnyPublisher()
    }

    /// New or changed rows of the shielded history, whose saves come in bursts while the wallet syncs.
    private static func rowChanges(center: NotificationCenter,
                                   pace: DispatchQueue.SchedulerTimeType.Stride) -> AnyPublisher<Void, Never> {
        center.publisher(for: .NSManagedObjectContextDidSave)
            .filter { HomeViewModel.saveTouches(["PersistentShieldedActivity"], $0) }
            .throttle(for: pace, scheduler: DispatchQueue.main, latest: true)
            .map { _ in () }
            .eraseToAnyPublisher()
    }

    /// Reads the saved orders again and writes what the history proves of those that are started and not paid. Passes
    /// run one after another, so an older one never overwrites a newer one.
    @MainActor
    func refresh() async {
        if let queued { return await queued.value }
        let previous = last
        let task = Task { @MainActor in
            await previous?.value
            queued = nil
            await pass()
        }
        queued = task
        last = task
        await task.value
    }

    @MainActor
    private func pass() async {
        let context = context()
        // The wallet read last may be gone, wiped: nothing of its orders stays, whatever follows.
        let isForgotten = snapshot.withLock { old in
            guard let known = old?.context, known != context else { return false }
            old = nil
            return true
        }
        guard let walletId = context.walletId else {
            if isForgotten { purchasesDidChange.send() }
            return
        }
        let session = CardsRelaySessionKey(walletId: walletId, network: context.network)
        let orders: [CardsRelaySavedOrder]
        do {
            orders = try await store.shieldedOrders(walletId: walletId, network: context.network)
            isStoreFailureLogged = false
        } catch {
            // What was read last of this wallet and network stays.
            if !isStoreFailureLogged { log(CardsRelayLog.shieldedLine(.storageFailed(order: nil, .row))) }
            isStoreFailureLogged = true
            if isForgotten { purchasesDidChange.send() }
            return
        }
        let payments = orders.compactMap(Payment.init)
        let new = Snapshot(context: context, payments: payments)
        let isChanged = snapshot.withLock { old in
            defer { old = new }
            return old != new
        }
        if isChanged { purchasesDidChange.send() }

        let open = orders.filter { $0.shielded?.startedAtMs != nil && $0.shielded?.state != .paid }
        // A history that cannot be read now proves nothing, so the stored states stay.
        guard !open.isEmpty else { return isUpToDate.send(true) }
        guard let items = await rows(session), self.context() == context else { return }
        let found = Self.items(items, of: payments)
        for order in open {
            do {
                try await store.apply(.row(Self.row(found[order.id]).state), order: order.id)
            } catch CardsRelayOrderStore.StoreError.orderNotInExpectedState {
                // Its wallet was wiped meanwhile.
            } catch {
                log(CardsRelayLog.shieldedLine(.storageFailed(order: order.id, .row)))
            }
        }
        isUpToDate.send(true)
    }
}
