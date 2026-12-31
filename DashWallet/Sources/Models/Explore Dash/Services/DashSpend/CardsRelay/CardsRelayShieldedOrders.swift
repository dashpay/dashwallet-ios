//
//  CardsRelayShieldedOrders.swift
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

/// The only way in for the part that pays from the shielded balance: save the order, start its payment, report how the
/// send ended. It sends nothing and shows nothing. Every call works by the order id, whatever wallet is active.
struct CardsRelayShieldedOrders: Sendable {
    /// Why a payment may not go on. After any of these the caller sends nothing.
    enum Refusal: String, Error, CaseIterable {
        /// Saving failed, or there is no saved shielded order to start.
        case orderNotSaved
        /// The saved order cannot be read, so nobody knows whether its payment was started before.
        case orderNotRead
        /// The notes the payment will spend are not known.
        case notesUnknown
        case startNotWritten
        /// Whatever became of that payment.
        case alreadyStarted

        /// Whether no payment was ever started for this order. Says nothing of an order saved earlier when `save` was
        /// given an order that is not shielded, or two different ids: the store is not read then.
        var nothingWasSent: Bool {
            switch self {
            case .orderNotSaved, .notesUnknown, .startNotWritten: return true
            case .orderNotRead, .alreadyStarted: return false
            }
        }
    }

    /// The result of the send could not be kept. It says nothing about the payment.
    struct ResultNotSaved: Error {}

    private let store: CardsRelayOrderStore
    private let payments: CardsRelayShieldedPayments
    private let now: @Sendable () -> Date
    private let log: @Sendable (String) -> Void

    init(store: CardsRelayOrderStore, payments: CardsRelayShieldedPayments,
         now: @escaping @Sendable () -> Date = { Date() },
         log: @escaping @Sendable (String) -> Void = { DWLogger.log(CardsRelayLog.prefix + $0) }) {
        self.store = store
        self.payments = payments
        self.now = now
        self.log = log
    }

    /// Saves an order before its payment. Nothing is paid by this.
    /// - Parameters:
    ///   - refundAddress: the Core address the order was placed with.
    ///   - session: the wallet and network the order was placed for.
    /// - Throws: `Refusal`. After any refusal the caller sends nothing.
    func save(_ payable: CardsRelayPayableOrder, of order: CardsRelayOrder, card: CardsRelayPurchase.Card,
              refundAddress: String, session: CardsRelaySessionKey) async throws {
        guard payable.paymentNetwork == .shielded, payable.id == order.id else { throw Refusal.orderNotSaved }
        do {
            try await store.save(CardsRelaySavedOrder(
                id: payable.id, walletId: session.walletId, network: session.network,
                paymentAddress: payable.paymentAddress, refundAddress: refundAddress,
                percentDiscount: order.percentDiscount.text, savingsBasisPoints: order.savingsBasisPoints,
                merchantName: card.merchantName, merchantUrl: card.merchantUrl, merchantIconUrl: card.merchantIconUrl,
                price: card.price, createdAt: now(), txId: nil, paidAt: nil,
                shielded: CardsRelayShieldedPayment(duffs: payable.amount)))
        } catch {
            log(CardsRelayLog.shieldedLine(.storageFailed(order: payable.id, .save)))
            throw await refusalOfSave(payable.id)
        }
        log(CardsRelayLog.shieldedLine(.saved(order: payable.id)))
    }

    /// An order saved before may have been paid since.
    private func refusalOfSave(_ id: String) async -> Refusal {
        do {
            let payment = try await store.order(id: id)?.shielded
            return payment?.startedAtMs == nil && payment?.state == nil ? .orderNotSaved : .alreadyStarted
        } catch {
            return .orderNotRead
        }
    }

    /// Marks the payment as started, right before it is handed to the SDK.
    /// - Parameter nullifiers: of the notes in the plan that will be sent.
    /// - Throws: `Refusal`. After any refusal the caller sends nothing.
    func start(order id: String, nullifiers: [Data]) async throws {
        do {
            try await store.start(order: id, nullifiers: nullifiers)
        } catch {
            let refusal = Self.refusal(for: error)
            if refusal == .startNotWritten || refusal == .orderNotRead {
                log(CardsRelayLog.shieldedLine(.storageFailed(order: id, .start)))
            }
            log(CardsRelayLog.shieldedLine(.startRefused(order: id, refusal)))
            throw refusal
        }
    }

    private static func refusal(for error: Error) -> Refusal {
        guard let error = error as? CardsRelayOrderStore.StoreError else { return .startNotWritten }
        switch error {
        case .notesUnknown: return .notesUnknown
        case .orderNotInExpectedState, .amountTooLarge: return .orderNotSaved
        case .paymentAlreadyStarted: return .alreadyStarted
        case .unreadableOrder: return .orderNotRead
        }
    }

    /// Keeps how the send ended.
    /// - Returns: what the wallet now holds about the payment; `nil` when it was never started and was not sent.
    /// - Throws: `ResultNotSaved`. The order, if it is still there, stays possibly paid until its row in the history or
    ///   CardsRelay decides.
    @discardableResult
    func report(_ result: CardsRelaySendResult, order id: String) async throws -> CardsRelayPaymentState? {
        do {
            guard let order = try await store.order(id: id) else { throw ResultNotSaved() }
            let row = await payments.row(of: order).state
            return try await store.apply(.send(result, row), order: id)
        } catch {
            log(CardsRelayLog.shieldedLine(.storageFailed(order: id, .report)))
            throw ResultNotSaved()
        }
    }
}
