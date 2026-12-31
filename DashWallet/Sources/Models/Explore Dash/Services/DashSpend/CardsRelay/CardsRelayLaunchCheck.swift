//
//  CardsRelayLaunchCheck.swift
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

/// Asks CardsRelay once per app run about each order whose shielded payment may have gone through while the app was
/// closed. It works for the wallet and network active at the launch; whatever it does not ask about now is asked about
/// only on its card screen.
@MainActor
final class CardsRelayLaunchCheck {
    /// The age of a payment up to which it is asked about.
    private static let longestAge: TimeInterval = 7 * 24 * 60 * 60

    private let context: CardsRelayCallContextSource
    private let store: CardsRelayOrderStore
    private let orders: CardsRelayOrderReading
    private let wait: CardsRelayCheckWait
    private let isWalletWiped: (_ walletId: Data) -> Bool
    private let now: () -> Date
    private let log: @Sendable (String) -> Void
    private var hasRun = false

    init(context: CardsRelayCallContextSource, store: CardsRelayOrderStore, orders: CardsRelayOrderReading,
         wait: CardsRelayCheckWait, isWalletWiped: @escaping (_ walletId: Data) -> Bool,
         now: @escaping () -> Date = { Date() },
         log: @escaping @Sendable (String) -> Void = { DWLogger.log(CardsRelayLog.prefix + $0) }) {
        self.context = context
        self.store = store
        self.orders = orders
        self.wait = wait
        self.isWalletWiped = isWalletWiped
        self.now = now
        self.log = log
    }

    /// - Parameter update: brings the stored states up to date, so that an order the history proves paid is not asked
    ///   about.
    func run(after update: () async -> Void) async {
        guard !hasRun else { return }
        hasRun = true
        let atLaunch = context.current()
        guard let walletId = atLaunch.walletId else { return }
        let session = CardsRelaySessionKey(walletId: walletId, network: atLaunch.network)
        // Said before the wait, which has no end in a run that never opens the wallet.
        for order in await possiblyPaidOrders(of: session) {
            log(CardsRelayLog.shieldedLine(.checkWaiting(order: order.id)))
        }
        await update()
        var isSignedOut = false
        for order in await possiblyPaidOrders(of: session) {
            if isTooOld(order) {
                skip(order.id, .startedLongAgo)
            } else if !isActive(session) {
                await skipNotActive(order.id, session)
            } else if isSignedOut {
                skip(order.id, .signInRequired)
            } else if wait.remaining != nil {
                skip(order.id, .askedToWait)
            } else {
                isSignedOut = await !ask(order.id, session)
            }
        }
    }

    private func possiblyPaidOrders(of session: CardsRelaySessionKey) async -> [CardsRelaySavedOrder] {
        do {
            return try await store.shieldedOrders(walletId: session.walletId, network: session.network)
                .filter { $0.shielded?.state == .possiblyPaid }
        } catch {
            log(CardsRelayLog.shieldedLine(.storageFailed(order: nil, .row)))
            return []
        }
    }

    private func isTooOld(_ order: CardsRelaySavedOrder) -> Bool {
        guard let startedAtMs = order.shielded?.startedAtMs else { return false }
        return now().timeIntervalSince1970 - TimeInterval(startedAtMs) / 1000 > Self.longestAge
    }

    private func isActive(_ session: CardsRelaySessionKey) -> Bool {
        context.current() == CardsRelayCallContext(walletId: session.walletId, network: session.network)
            && !isWalletWiped(session.walletId)
    }

    private func skip(_ id: String, _ reason: CardsRelayLog.ShieldedSkip) {
        log(CardsRelayLog.shieldedLine(.checkSkipped(order: id, reason)))
    }

    /// Another wallet or network is active. A wipe is no switch and writes nothing: it is recorded until its orders are
    /// deleted, and after that the order is gone.
    private func skipNotActive(_ id: String, _ session: CardsRelaySessionKey) async {
        if isWalletWiped(session.walletId) { return }
        do {
            if try await store.order(id: id) == nil { return }
        } catch {
            // An order that cannot be read is not known to be wiped.
        }
        skip(id, .walletNotActive)
    }

    private func note(_ note: CardsRelayLog.WatchNote, _ id: String) {
        log(CardsRelayLog.watchLine(note, orderId: id, purchase: .shieldedOrder(id)))
    }

    /// Whether the refund of this answer was named, as the card screen says it; `nil` when there is none.
    private func refundNote(_ read: CardsRelayOrderRead) async -> CardsRelayLog.WatchNote? {
        guard CardsRelayOrderState(status: read.status, reason: read.reason) == .refunded else { return nil }
        guard let id = read.refundTxId else { return .refundNotNamed }
        guard let given = CardsRelayTransactionId.wire(of: id) else { return .refundIdUnreadable }
        do {
            // Changes nothing when the answer was kept with its name. Else it tells a name that could not be written
            // from an id that another order holds.
            let isNamed = try await store.label(given, asRefundOf: read.purchase, basis: .txid)
            if isNamed { return .refundNamedById }
            // The answer is gone when its wallet was wiped meanwhile.
            return try await store.read(purchase: read.purchase) == nil ? nil : .refundIdHeld
        } catch {
            return .storeNotWritten
        }
    }

    /// - Returns: `false` when there is no usable session.
    private func ask(_ id: String, _ session: CardsRelaySessionKey) async -> Bool {
        do {
            let answer = try await orders.order(id: id, expecting: session)
            // An answer that arrives under another wallet or network is dropped.
            guard isActive(session) else {
                await skipNotActive(id, session)
                return true
            }
            // Another order's answer is never kept for this one.
            guard answer.id == id else {
                note(.notAnswered, id)
                return true
            }
            let read = try await store.record(answer, purchase: .shieldedOrder(id), walletId: session.walletId,
                                              network: session.network)
            if let named = await refundNote(read) { note(named, id) }
        } catch let error as CardsRelayError {
            if case .wait(let seconds) = error.kind { wait.ask(seconds: seconds) }
            guard isActive(session) else {
                await skipNotActive(id, session)
                return true
            }
            if error.kind == .signInAgain {
                skip(id, .signInRequired)
                return false
            }
            note(error == .orderNotFound ? .otherAccount : .notAnswered, id)
        } catch CardsRelayOrderStore.StoreError.orderNotInExpectedState {
            // Its wallet was wiped meanwhile.
        } catch {
            log(CardsRelayLog.shieldedLine(.storageFailed(order: id, .answer)))
        }
        return true
    }
}
