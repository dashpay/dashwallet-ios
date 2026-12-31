//
//  CardsRelayOrderWatch.swift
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

/// The two order reads the watch makes, each sent only under the wallet and network named.
protocol CardsRelayOrderReading: Sendable {
    func order(id: String, expecting: CardsRelaySessionKey?) async throws -> CardsRelayOrder
    func order(paidByTransaction txid: String, expecting: CardsRelaySessionKey?) async throws -> CardsRelayOrder
}

extension CardsRelayAPI: CardsRelayOrderReading {}

/// The wait CardsRelay asked for between checks. One instance serves every card screen of the app run, so closing and
/// opening a screen does not shorten it; an app restart forgets it.
@MainActor
final class CardsRelayCheckWait {
    private let clock: CardsRelayClock
    private var until: Date?

    init(clock: CardsRelayClock = .system) {
        self.clock = clock
    }

    /// The longest wait taken from an answer: a far larger one would hold every card screen for the app run.
    static let longest = 300

    func ask(seconds: Int) {
        let asked = clock.now().addingTimeInterval(TimeInterval(min(max(seconds, 1), Self.longest)))
        until = max(asked, until ?? asked)
    }

    /// The seconds still to wait; `nil` when nothing is asked.
    var remaining: TimeInterval? {
        guard let until else { return nil }
        let left = until.timeIntervalSince(clock.now())
        return left > 0 ? left : nil
    }
}

/// Checks one order while its card screen is open, and writes what CardsRelay answers to the store the screen
/// reads (ADR-0002 of cardsrelay-redemption-details). It ends on a stored card and on a refunded answer.
@MainActor
final class CardsRelayOrderWatch: ObservableObject {
    /// The purchase the screen shows, with the wallet and network it was made on.
    struct Purchase: Equatable {
        let key: GiftCardPurchaseKey
        let walletId: Data
        let network: WalletEnvironment.NetworkKind
        /// Of a shielded order it is not used: the saved order tells it at each check.
        let paidAt: Date?
    }

    /// What is true of the order only now; it is never written over the stored state.
    enum Condition: Equatable {
        case signInRequired, otherAccount
    }

    enum Next: Equatable {
        case after(TimeInterval)
        case stop
    }

    /// Seconds between checks up to the slow point, and after it.
    private static let quickPace: TimeInterval = 2
    private static let slowPace: TimeInterval = 15

    @Published private(set) var condition: Condition?
    /// The failure of the last check, `nil` after an answer.
    @Published private(set) var lastFailure: CardsRelayError?

    private let purchase: Purchase
    private let orders: CardsRelayOrderReading
    private let store: CardsRelayOrderStore
    private let refundWallet: CardsRelayRefundWallet
    private let wait: CardsRelayCheckWait
    private let callContext: CardsRelayCallContextSource
    private let isWalletWiped: () -> Bool
    private let now: () -> Date
    private let sleep: (TimeInterval) async -> Void
    private let lines: CardsRelayChangedLines
    /// The purchase had a saved order; if it goes, its wallet was wiped. A shielded order always had one.
    private var hadSavedOrder: Bool
    /// `nil` while the order is not known to be paid.
    private var paidAt: Date?

    private enum State {
        case checking
        /// A refunded answer is kept, so nothing more is asked while this card screen lives (AC-11). `unnamed` is
        /// what is still needed to name its payment.
        case refundKept(unnamed: (read: CardsRelayOrderRead, address: String?)?)
        /// The wallet was wiped: the watch asks and writes nothing any more.
        case wiped
    }

    private var state = State.checking
    /// The write of an answer and the naming of its payment. Stopping the checks does not cancel it, and there is
    /// only one at a time.
    private var committing: Task<Next, Never>?
    private var task: Task<Void, Never>?
    /// The latest wait for the next check.
    private var pause: Task<Void, Never>?

    init(purchase: Purchase, orders: CardsRelayOrderReading, store: CardsRelayOrderStore,
         refundWallet: CardsRelayRefundWallet = LiveCardsRelayRefundWallet(), wait: CardsRelayCheckWait,
         callContext: CardsRelayCallContextSource, isWalletWiped: @escaping () -> Bool = { false },
         now: @escaping () -> Date = { Date() },
         sleep: @escaping (TimeInterval) async -> Void = {
             try? await Task.sleep(for: .seconds($0), clock: .continuous)
         },
         log: @escaping @Sendable (String) -> Void = { DWLogger.log(CardsRelayLog.prefix + $0) }) {
        self.purchase = purchase
        switch purchase.key {
        case .transaction:
            hadSavedOrder = false
            paidAt = purchase.paidAt
        case .shieldedOrder:
            hadSavedOrder = true
            paidAt = nil
        }
        self.orders = orders
        self.store = store
        self.refundWallet = refundWallet
        self.wait = wait
        self.callContext = callContext
        self.isWalletWiped = isWalletWiped
        self.now = now
        self.sleep = sleep
        lines = CardsRelayChangedLines(sink: log)
    }

    deinit {
        task?.cancel()
    }

    /// Checks at once, unless a wait is still running, and goes on until `stop()` or a stop rule.
    func start() {
        guard task == nil else { return }
        task = Task { [weak self, sleep] in
            while !Task.isCancelled {
                guard let next = await self?.checkOnce(), !Task.isCancelled else { break }
                switch next {
                case .after(let seconds):
                    let pause = Task { await sleep(seconds) }
                    self?.pause = pause
                    await withTaskCancellationHandler { await pause.value } onCancel: { pause.cancel() }
                case .stop: return
                }
            }
        }
    }

    /// The wallet decided between two checks that a shielded order is paid: the long wait of an order that is not
    /// ends, and the pace of a paid one begins.
    func orderIsPaid(at date: Date?) {
        guard paidAt == nil, let date else { return }
        paidAt = date
        pause?.cancel()
    }

    /// The screen is closed or the app is in the background: nothing more is asked.
    func stop() {
        task?.cancel()
        task = nil
    }

    /// Returns when the running checks have ended.
    func finished() async {
        await task?.value
    }

    /// One check, and when the next one is due.
    func checkOnce() async -> Next {
        while let committing { _ = await committing.value }
        guard !Task.isCancelled else { return .stop }
        switch state {
        case .checking: break
        case .refundKept(nil): return .stop
        case .refundKept(let unnamed?): return await commit { await $0.finishNaming(unnamed.read, unnamed.address) }
        case .wiped: return .stop
        }
        let read: CardsRelayOrderRead?
        let saved: CardsRelaySavedOrder?
        do {
            read = try await store.read(purchase: purchase.key)
            saved = try await savedOrder()
        } catch {
            note(.storeNotRead, orderId: nil)
            return .after(pace)
        }
        let orderId = saved?.id ?? read?.orderId
        if isWalletWiped() || (hadSavedOrder && saved == nil) { return wiped(orderId) }
        hadSavedOrder = saved != nil
        followPaymentTime(of: saved)

        let wasRefunded = read.map(Self.isRefunded) ?? false
        if let read, !read.cards.isEmpty || (wasRefunded && read.refundLabel?.basis == .txid) { return .stop }
        // A switch of wallet or network only pauses the checks until the purchase's own are active again.
        guard isPurchaseActive else {
            note(.walletNotActive, orderId: orderId)
            return .after(pace)
        }
        // A refund id kept without its name needs no answer: it is named by the one path that names a kept refund, and
        // that decides before anything is asked.
        if wasRefunded, let read, read.refundTxId != nil, read.refundLabel?.basis != .txid {
            state = .refundKept(unnamed: (read, nil))
            return await commit { await $0.finishNaming(read, nil) }
        }
        if let left = wait.remaining {
            note(.askedToWait, orderId: orderId)
            return .after(left)
        }

        let answer: Swift.Result<CardsRelayOrder, CardsRelayError>
        guard !Task.isCancelled else { return .stop }
        let own = CardsRelaySessionKey(walletId: purchase.walletId, network: purchase.network)
        do {
            answer = .success(try await ask(orderId, expecting: own))
        } catch let error as CardsRelayError {
            answer = .failure(error)
        } catch {
            return .stop
        }
        // A check that was stopped writes and publishes nothing: a newer one may have answered already. The wait
        // CardsRelay asks for holds all the same.
        if case .failure(let error) = answer, case .wait(let seconds) = error.kind { wait.ask(seconds: seconds) }
        guard !Task.isCancelled else { return .stop }
        // An answer that arrives under another wallet or network is dropped.
        guard isPurchaseActive else {
            note(.walletNotActive, orderId: orderId)
            return .after(pace)
        }
        if isWalletWiped() { return wiped(orderId) }

        switch answer {
        case .success(let order):
            // Another order's card and refund are never kept for this payment.
            if let orderId, order.id != orderId {
                return failed(.unexpectedResponse(httpStatus: 200), orderId: orderId)
            }
            return await commit { await $0.keep(order, saved: saved, previous: read) }
        case .failure(let error): return failed(error, orderId: orderId)
        }
    }

    private func savedOrder() async throws -> CardsRelaySavedOrder? {
        switch purchase.key {
        case .transaction(let txId): return try await store.order(payment: txId)
        case .shieldedOrder(let id): return try await store.order(id: id)
        }
    }

    /// The wallet can decide that a shielded order is paid between two checks, and by an answer.
    private func followPaymentTime(of saved: CardsRelaySavedOrder?) {
        switch purchase.key {
        case .transaction: break
        case .shieldedOrder: paidAt = saved?.paidAt
        }
    }

    /// By the order's id as soon as it is known; only a Core order can be looked for by its payment.
    private func ask(_ orderId: String?, expecting own: CardsRelaySessionKey) async throws -> CardsRelayOrder {
        switch purchase.key {
        case .shieldedOrder(let id):
            return try await orders.order(id: id, expecting: own)
        case .transaction(let txId):
            if let orderId { return try await orders.order(id: orderId, expecting: own) }
            return try await orders.order(paidByTransaction: CardsRelayTransactionId.text(of: txId), expecting: own)
        }
    }

    /// Runs `work` to its end whatever happens to the check that started it; a check already stopped starts none.
    private func commit(_ work: @escaping @MainActor (CardsRelayOrderWatch) async -> Next) async -> Next {
        while let committing { _ = await committing.value }
        guard !Task.isCancelled else { return .stop }
        let task = Task { () -> Next in
            let next = await work(self)
            committing = nil
            return next
        }
        committing = task
        return await task.value
    }

    private var isPurchaseActive: Bool {
        callContext.current() == CardsRelayCallContext(walletId: purchase.walletId, network: purchase.network)
    }

    private func wiped(_ orderId: String?) -> Next {
        state = .wiped
        note(.walletWiped, orderId: orderId)
        return .stop
    }

    private func keep(_ order: CardsRelayOrder, saved: CardsRelaySavedOrder?,
                      previous: CardsRelayOrderRead?) async -> Next {
        condition = nil
        lastFailure = nil
        let read: CardsRelayOrderRead
        do {
            read = try await store.record(order, purchase: purchase.key,
                                          walletId: purchase.walletId, network: purchase.network,
                                          requiringSavedOrder: hadSavedOrder)
        } catch CardsRelayOrderStore.StoreError.orderNotInExpectedState {
            return wiped(order.id)
        } catch {
            note(.storeNotWritten, orderId: order.id)
            return .after(pace)
        }
        if let saved = try? await savedOrder() { followPaymentTime(of: saved) }
        let isNew = previous?.status != read.status || previous?.reason != read.reason
            || previous?.cards.count != read.cards.count
        if isNew { lines.write(CardsRelayLog.watchLine(read)) }
        // A stored refund stays one, so it is asked about until one answer, whatever that answer says.
        if Self.isRefunded(read) {
            return await name(read, address: order.refundAddress ?? saved?.refundAddress)
        }
        return !read.cards.isEmpty ? .stop : .after(pace)
    }

    /// Names the payment of an answer kept earlier, without asking CardsRelay again.
    private func finishNaming(_ read: CardsRelayOrderRead, _ address: String?) async -> Next {
        if isWalletWiped() { return wiped(read.orderId) }
        guard isPurchaseActive else {
            note(.walletNotActive, orderId: read.orderId)
            return .after(pace)
        }
        // The name may be there already.
        let kept = try? await store.read(purchase: purchase.key)
        return await name(kept ?? read, address: address)
    }

    /// Kept as unfinished before anything is awaited; what could not be named is tried again at the pace.
    private func name(_ read: CardsRelayOrderRead, address: String?) async -> Next {
        state = .refundKept(unnamed: (read, address))
        guard await labelRefund(read, address: address) else { return .after(pace) }
        state = .refundKept(unnamed: nil)
        return .stop
    }

    /// Names the refund payment: the transaction CardsRelay gave, now or earlier; with none given, the only incoming
    /// payment that fits a Core order, unless a name was given already.
    /// - Returns: `false` when something could not be read or written, so that naming is still to be done.
    @discardableResult
    private func labelRefund(_ read: CardsRelayOrderRead, address: String?) async -> Bool {
        do {
            if let text = read.refundTxId {
                guard let given = CardsRelayTransactionId.wire(of: text) else {
                    // CardsRelay has named a transaction, so no name by fit stands.
                    try await store.dropFitLabel(of: purchase.key)
                    note(.refundIdUnreadable, orderId: read.orderId)
                    return true
                }
                let isNamed = try await store.label(given, asRefundOf: purchase.key, basis: .txid)
                // The answer is gone when its wallet was wiped meanwhile.
                if !isNamed, try await store.read(purchase: purchase.key) == nil {
                    note(.walletWiped, orderId: read.orderId)
                    return true
                }
                note(isNamed ? .refundNamedById : .refundIdHeld, orderId: read.orderId)
            } else if read.refundLabel == nil {
                guard let isNamed = try await fitRefund(address: address) else {
                    note(.refundWalletNotRead, orderId: read.orderId)
                    return false
                }
                note(isNamed ? .refundNamedByFit : .refundNotNamed, orderId: read.orderId)
            }
            return true
        } catch {
            note(.storeNotWritten, orderId: read.orderId)
            return false
        }
    }

    /// - Returns: `nil` when the wallet could not be looked at.
    private func fitRefund(address: String?) async throws -> Bool? {
        let payment: Data
        switch purchase.key {
        case .transaction(let txId): payment = txId
        case .shieldedOrder: return false
        }
        guard let address else { return false }
        guard let payments = await refundWallet.payments(since: payment), isPurchaseActive,
              !isWalletWiped() else { return nil }
        let taken = try await store.refundTransactionsTaken(from: purchase.key)
        guard let fit = CardsRelayRefundFit.refundTxId(refundAddress: address, paidAmount: payments.paidAmount,
                                                       paidAt: payments.paidAt, incoming: payments.incoming,
                                                       taken: taken) else { return false }
        return try await store.label(fit, asRefundOf: purchase.key, basis: .fit)
    }

    private func failed(_ error: CardsRelayError, orderId: String?) -> Next {
        lastFailure = error
        // No session: nothing was asked about the order. The screen starts the checks again when it appears after
        // a sign-in.
        if error.kind == .signInAgain {
            condition = .signInRequired
            note(.signInRequired, orderId: orderId)
            return .stop
        }
        if error == .orderNotFound {
            // By id, CardsRelay says this account does not have it; by the payment, it says nothing yet.
            guard orderId != nil else {
                condition = nil
                note(.notFoundByPayment, orderId: nil)
                return .after(pace)
            }
            condition = .otherAccount
            note(.otherAccount, orderId: orderId)
            return .stop
        }
        // A check that got this far had a session, unless the session itself could not be read; none of these says
        // which account has the order.
        if condition == .signInRequired, error != .sessionStoreFailed { condition = nil }
        switch purchase.key {
        case .transaction: break
        case .shieldedOrder: note(.notAnswered, orderId: orderId)
        }
        if case .wait(let seconds) = error.kind {
            return .after(max(pace, TimeInterval(min(max(seconds, 1), CardsRelayCheckWait.longest))))
        }
        return .after(pace)
    }

    private func note(_ note: CardsRelayLog.WatchNote, orderId: String?) {
        lines.write(CardsRelayLog.watchLine(note, orderId: orderId, purchase: purchase.key))
    }

    private var pace: TimeInterval {
        guard let paidAt else { return Self.slowPace }
        return CardsRelayOrderState.isTakingLonger(paidAt: paidAt, now: now()) ? Self.slowPace : Self.quickPace
    }

    private static func isRefunded(_ read: CardsRelayOrderRead) -> Bool {
        CardsRelayOrderState(status: read.status, reason: read.reason) == .refunded
    }
}
