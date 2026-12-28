//
//  CardsRelayPurchase.swift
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

private let logger = AppLogger(category: "cardsrelay-purchase")

/// Places one CardsRelay order under one attempt key, and says which sign-in the wallet has.
protocol CardsRelayOrdering {
    func placeOrder(_ request: CardsRelayOrderRequest, expecting: CardsRelaySessionKey) async throws -> CardsRelayOrder
    /// A number that stays the same while one sign-in lasts. Throws `noSession` when there is none.
    func signIn(for session: CardsRelaySessionKey) async throws -> Int
}

extension CardsRelayAPI: CardsRelayOrdering {}

/// Runs a CardsRelay purchase from Confirm to the paid card: one order, its quote checked against what the wallet user
/// confirmed, the order saved, the PIN, one payment. It shows nothing itself: the screen gives it the price question
/// and presents its result.
///
/// One instance belongs to one purchase screen. It keeps an attempt only while it is unknown whether CardsRelay placed
/// its order; the next Confirm of the same card then repeats the attempt under its key instead of ordering a second
/// time. The caller runs one `buy` at a time.
@MainActor
final class CardsRelayPurchase {
    /// The card on the Confirm sheet.
    struct Card: Equatable {
        /// The catalogue id of the card at CardsRelay.
        let merchantId: String
        let amount: CardsRelayOrderAmount
        /// The card value the history shows.
        let price: Decimal
        let merchantName: String
        let merchantUrl: String?
        let merchantIconUrl: String
    }

    enum PriceAnswer {
        /// The quote is as confirmed, or the wallet user accepted a higher one.
        case goOn
        case declined
        case screenClosed
    }

    /// How a purchase ended; one case per outcome the screens tell apart. Nothing was sent unless it says «paid».
    enum Result: Equatable {
        case paid(txId: Data)
        /// Handed to the network with no known outcome: kept as paid and never offered to be paid again.
        case paidOutcomeUnknown(txId: Data)
        /// Offline, restoring, or too little Dash for the confirmed price; nothing was ordered.
        case cannotStart(SendAmountError)
        case sessionEnded
        /// The wallet has no address for a refund; nothing was ordered.
        case couldNotStart
        /// The merchant details could not be read again, and this card has no attempt to repeat; nothing was ordered.
        case detailsNotRead
        case refused(CardsRelayError, CardsRelayRefusalMessage)
        /// CardsRelay may have placed the order; confirming the same card again repeats the attempt.
        case orderUnknown
        case failed
        case quoteExpired
        /// The Dash does not cover the quote with the network fee.
        case quoteNotCovered
        /// The wallet user's own choice, or the screen is gone: nothing is shown.
        case cancelled
    }

    /// What a purchase goes through.
    struct Dependencies {
        /// The active wallet and network.
        var context: () -> CardsRelayCallContext
        var orders: any CardsRelayOrdering
        /// Why the wallet cannot send this many duffs and the network fee now; `nil` when it can.
        var startRefusal: (UInt64) -> SendAmountError?
        /// Whether the wallet's Dash covers this many duffs and the network fee.
        var coversQuote: (UInt64) -> Bool
        /// The next unused regular address of the active wallet, with that wallet's id.
        var receiveDestination: () -> (address: String, walletId: Data)?
        var wait: CardsRelayOrderWait
        var store: CardsRelayOrderStore
        var payments: any GiftCardPaying
        /// Writes the purchase the history shows.
        /// - Returns: whether its row is there now.
        var record: (GiftCardPurchaseRecord) async -> Bool
        /// The device's clock, which the order's expiry is compared with.
        var now: () -> Date = { Date() }
        var makeKey: () -> String = { UUID().uuidString }
        var log: (CardsRelayPurchaseLog.Step) -> Void = { CardsRelayPurchaseLog.write($0) }
    }

    /// One confirmation to buy a card. Every send of it carries the same request.
    private struct Attempt {
        let request: CardsRelayOrderRequest
        let session: CardsRelaySessionKey
        let firstSentAt: Date
        /// How often CardsRelay said that the key was used for a different order.
        var keyConflicts = 0
    }

    /// An order placed for the captured wallet that passed the check.
    private struct Quote {
        let order: CardsRelayOrder
        let payable: CardsRelayPayableOrder
        let attempt: Attempt
        /// The sign-in the order was placed under.
        let signIn: Int
    }

    /// Ends a purchase from inside a step.
    private struct Stop: Error {
        let result: Result
        let step: CardsRelayPurchaseLog.Step
    }

    /// CardsRelay's orders expire after this long, so an attempt older than it has no order left to repeat.
    private static let attemptLifetime: TimeInterval = 30 * 60

    private let dependencies: Dependencies
    /// The attempt whose order may or may not exist.
    private var unknownAttempt: Attempt?

    init(_ dependencies: Dependencies) {
        self.dependencies = dependencies
    }

    // MARK: - May Confirm be on

    /// Whether Confirm may be tapped now: at once to repeat an attempt with an unknown outcome, else when the order
    /// wait is over.
    func mayConfirm(_ card: Card) -> Bool {
        repeatable(card) != nil || !dependencies.wait.isRunning
    }

    /// The seconds until Confirm may be tapped for `card`, now and on every change; 0 when it may.
    func secondsUntilConfirm(_ card: Card) -> AnyPublisher<Int, Never> {
        dependencies.wait.$secondsLeft
            .map { [weak self] left in self?.repeatable(card) == nil ? left : 0 }
            .eraseToAnyPublisher()
    }

    /// Whether an order may exist that confirming its card again would repeat.
    var hasUnknownOrder: Bool { liveUnknownAttempt != nil }

    /// How long the unknown order can still be repeated; `nil` when none is. Nothing is published when it runs out.
    var unknownOrderTimeLeft: TimeInterval? {
        liveUnknownAttempt.map { Self.attemptLifetime - dependencies.now().timeIntervalSince($0.firstSentAt) }
    }

    /// Whether confirming `card` repeats the attempt with the unknown order, not a new one.
    func repeatsUnknownOrder(_ card: Card) -> Bool { repeatable(card) != nil }

    private var liveUnknownAttempt: Attempt? {
        guard let attempt = unknownAttempt, attempt.session == currentSession,
              dependencies.now().timeIntervalSince(attempt.firstSentAt) < Self.attemptLifetime else { return nil }
        return attempt
    }

    private func repeatable(_ card: Card) -> Attempt? {
        guard let attempt = liveUnknownAttempt, attempt.request.merchantId == card.merchantId,
              attempt.request.amount.asksFor(card.amount) else { return nil }
        return attempt
    }

    private var currentSession: CardsRelaySessionKey? {
        let context = dependencies.context()
        return context.walletId.map { CardsRelaySessionKey(walletId: $0, network: context.network) }
    }

    // MARK: - Buying

    /// - Parameters:
    ///   - approval: the price the wallet user confirmed.
    ///   - onlyRepeats: only the attempt with the unknown order may be sent again; when it is over, nothing is ordered.
    ///   - isScreenGone: whether the purchase screen has closed: no PIN is asked for a purchase nobody looks at.
    ///   - askPrice: given the quoted duffs, asks about a price more than 0.5% above `approval`, and returns once the
    ///     sheet is gone, so that the PIN prompt can follow.
    func buy(_ card: Card, approval: GiftCardPaymentGuard.Approval, onlyRepeats: Bool = false,
             isScreenGone: @escaping () -> Bool, askPrice: (UInt64) async -> PriceAnswer) async -> Result {
        dependencies.log(.confirmTapped)
        do {
            let quote = try await order(card, approval: approval, onlyRepeats: onlyRepeats)
            try await agree(on: quote, approval: approval, askPrice: askPrice)
            try await save(quote, card)
            // The screen can be left while the sign-in is read and the order is saved.
            if isScreenGone() { throw stop(.cancelled, .screenClosed, order: quote.order.id) }
            return try await pay(quote, card, isScreenGone: isScreenGone)
        } catch let stop as Stop {
            dependencies.log(stop.step)
            return stop.result
        } catch {
            // Every step throws `Stop`; nothing was sent if another error ever gets here.
            dependencies.log(.stopped(.orderNotSent, order: nil))
            return .failed
        }
    }

    /// Confirm was tapped after the confirmed rate went stale: nothing is ordered, and the log says why.
    func stopForStaleRate() {
        dependencies.log(.confirmTapped)
        dependencies.log(.stopped(.staleRate, order: nil))
    }

    // MARK: - The order

    private func order(_ card: Card, approval: GiftCardPaymentGuard.Approval,
                       onlyRepeats: Bool) async throws -> Quote {
        guard mayConfirm(card) else { throw stop(.cancelled, .orderWait) }
        guard let session = currentSession else { throw stop(.failed, .walletChanged) }
        let kept = repeatable(card)
        let mayOrder = kept != nil || !onlyRepeats
        if mayOrder { unknownAttempt = kept } // anything else than this very card starts a new attempt

        if let refusal = dependencies.startRefusal(approval.amount) {
            throw stop(.cannotStart(refusal), Self.reason(refusal))
        }
        let signIn = try await readSignIn(session, order: nil)
        guard mayOrder else { throw stop(.detailsNotRead, .merchantNotRead) }

        let attempt: Attempt
        if let kept {
            dependencies.log(.repeated)
            attempt = kept
        } else {
            attempt = try startAttempt(card, session: session)
        }
        let order = try await place(attempt, isRepeat: kept != nil)
        // The outcome is known from here on: a purchase that stops later starts over with a new order.
        unknownAttempt = nil

        dependencies.log(.orderPlaced(order: order.id, CardsRelayPurchaseLog.Prices(
            quotedFiat: order.paymentFiatAmount, shownFiat: approval.fiatAmount,
            quotedDuffs: GiftCardPaymentGuard.dashAmount(fromQuotedString: order.paymentCryptoAmount.text)
                .flatMap(GiftCardPaymentGuard.duffs(fromDashAmount:)),
            shownDuffs: approval.amount)))
        switch CardsRelayPayableOrder.check(order, sentRefundAddress: attempt.request.refundAddress,
                                            network: session.network) {
        case .success(let payable):
            return Quote(order: order, payable: payable, attempt: attempt, signIn: signIn)
        case .failure(let refusal):
            throw stop(.failed, .notPayable(refusal), order: order.id)
        }
    }

    /// Nothing is awaited between reading the address and starting the wait; a switch after that is refused by
    /// `placeOrder(_:expecting:)`.
    private func startAttempt(_ card: Card, session: CardsRelaySessionKey) throws -> Attempt {
        guard let destination = dependencies.receiveDestination() else {
            throw stop(.couldNotStart, .noRefundAddress)
        }
        guard destination.walletId == session.walletId, currentSession == session else {
            throw stop(.failed, .walletChanged)
        }
        dependencies.wait.start()
        return Attempt(request: CardsRelayOrderRequest(merchantId: card.merchantId, amount: card.amount,
                                                       refundAddress: destination.address,
                                                       attemptKey: dependencies.makeKey()),
                       session: session, firstSentAt: dependencies.now())
    }

    private func place(_ attempt: Attempt, isRepeat: Bool) async throws -> CardsRelayOrder {
        unknownAttempt = attempt
        // CardsRelay counts from when the order reached it: a renewed session or a repeat puts that long after the tap.
        defer { dependencies.wait.start() }
        do {
            return try await dependencies.orders.placeOrder(attempt.request, expecting: attempt.session)
        } catch let error as CardsRelayError {
            throw stop(for: error, attempt: attempt, isRepeat: isRepeat)
        } catch {
            throw stop(for: .orderMayExist(after: .connectionFailed), attempt: attempt, isRepeat: isRepeat)
        }
    }

    /// Reads a failed order and decides whether its attempt is kept. `orderMayExist` comes first: it wraps the failure
    /// that left the order unknown.
    private func stop(for error: CardsRelayError, attempt: Attempt, isRepeat: Bool) -> Stop {
        if currentSession != attempt.session {
            unknownAttempt = nil
            return stop(.failed, .walletChanged)
        }
        if error.kind == .signInAgain {
            // The screen closes, and the attempt goes with it.
            return stop(.sessionEnded, .sessionEnded)
        }
        if case .orderMayExist(let cause) = error {
            if cause == .idempotencyConflict {
                unknownAttempt?.keyConflicts += 1
                if attempt.keyConflicts > 0 {
                    unknownAttempt = nil
                    return Stop(result: .failed, step: .orderUnknown(error))
                }
            }
            return Stop(result: .orderUnknown, step: .orderUnknown(error))
        }
        if isRepeat && !error.isRefusalOfTheOrder {
            // This send placed nothing, the earlier one is as unknown as before.
            return Stop(result: .orderUnknown, step: .orderUnknown(error))
        }
        unknownAttempt = nil
        guard let message = CardsRelayRefusalMessage(error) else { return stop(.failed, .orderNotSent) }
        return Stop(result: .refused(error, message), step: .refused(error))
    }

    // MARK: - The price

    private func agree(on quote: Quote, approval: GiftCardPaymentGuard.Approval,
                       askPrice: (UInt64) async -> PriceAnswer) async throws {
        let id = quote.order.id
        let amount = quote.payable.amount
        try refuseIfSwitched(quote) // the funds are those of the wallet that is active now
        guard dependencies.coversQuote(amount) else { throw stop(.quoteNotCovered, .quoteNotCovered, order: id) }

        let answer = await askPrice(amount)
        try refuseIfSwitched(quote) // wins over the answer
        switch answer {
        case .goOn:
            if case .higher? = try? approval.assess(requested: amount) {
                dependencies.log(.priceAccepted(order: id))
            }
        case .declined:
            throw Stop(result: .cancelled, step: .priceDeclined(order: id))
        case .screenClosed:
            throw stop(.cancelled, .screenClosed, order: id)
        }

        try refuseIfExpired(quote)
        let signIn = try await readSignIn(quote.attempt.session, order: id)
        guard signIn == quote.signIn else { throw stop(.sessionEnded, .sessionEnded, order: id) }
    }

    private func refuseIfExpired(_ quote: Quote) throws {
        guard dependencies.now() < quote.payable.expiresAt else {
            throw stop(.quoteExpired, .quoteExpired, order: quote.order.id)
        }
    }

    private func refuseIfSwitched(_ quote: Quote) throws {
        guard currentSession == quote.attempt.session else {
            throw stop(.failed, .walletChanged, order: quote.order.id)
        }
    }

    private func readSignIn(_ session: CardsRelaySessionKey, order id: String?) async throws -> Int {
        let signIn: Swift.Result<Int, Error>
        do {
            signIn = .success(try await dependencies.orders.signIn(for: session))
        } catch {
            signIn = .failure(error)
        }
        guard currentSession == session else { throw stop(.failed, .walletChanged, order: id) }
        do {
            return try signIn.get()
        } catch let error as CardsRelayError where error.kind == .signInAgain {
            throw stop(.sessionEnded, .sessionEnded, order: id)
        } catch {
            throw stop(.failed, .sessionNotRead, order: id)
        }
    }

    // MARK: - The payment

    private func save(_ quote: Quote, _ card: Card) async throws {
        do {
            try await dependencies.store.save(CardsRelaySavedOrder(
                id: quote.order.id, walletId: quote.attempt.session.walletId, network: quote.attempt.session.network,
                paymentAddress: quote.payable.paymentAddress, refundAddress: quote.attempt.request.refundAddress,
                percentDiscount: quote.order.percentDiscount.text,
                savingsBasisPoints: quote.order.savingsBasisPoints, merchantName: card.merchantName,
                merchantUrl: card.merchantUrl, merchantIconUrl: card.merchantIconUrl, price: card.price,
                createdAt: dependencies.now(), txId: nil, paidAt: nil))
        } catch {
            throw stop(.failed, .notSaved, order: quote.order.id)
        }
        dependencies.log(.saved(order: quote.order.id))
        try refuseIfSwitched(quote) // before the PIN
    }

    /// Pays the saved order once. The txid is written to it between the PIN and the broadcast, and taken back when
    /// the payment is known not to have been sent.
    private func pay(_ quote: Quote, _ card: Card,
                     isScreenGone: @escaping () -> Bool) async throws -> Result {
        let id = quote.order.id
        var writtenTxId: Data?
        do {
            let txId = try await dependencies.payments.payGiftCardOrder(
                address: quote.payable.paymentAddress, amount: quote.payable.amount,
                lastCheck: WalletSendService.LastSendCheck(beforePrompt: {
                    // The transaction took time to build: the screen can have closed since.
                    if isScreenGone() { throw self.stop(.cancelled, .screenClosed, order: id) }
                    self.dependencies.log(.pinAsked(order: id))
                }, beforeBroadcast: { txId in
                    try self.refuseIfSwitched(quote)
                    try self.refuseIfExpired(quote)
                    do {
                        try await self.dependencies.store.writeTxId(txId, order: id)
                    } catch {
                        throw self.stop(.failed, .txIdNotWritten, order: id)
                    }
                    writtenTxId = txId
                    // The write took time: both are read again, the expiry last.
                    try self.refuseIfSwitched(quote)
                    try self.refuseIfExpired(quote)
                }))
            await finish(id, card, txId: txId, walletId: quote.attempt.session.walletId)
            dependencies.log(.paid(order: id, txId: txId))
            return .paid(txId: txId)
        } catch DashSpendError.paymentStatusUnknown(let txId, _) {
            await finish(id, card, txId: txId, walletId: quote.attempt.session.walletId)
            dependencies.log(.outcomeUnknown(order: id, txId: txId))
            return .paidOutcomeUnknown(txId: txId)
        } catch {
            if let writtenTxId { await takeBack(writtenTxId, order: id) }
            if let stop = error as? Stop { throw stop }
            try refuseIfSwitched(quote)
            if !WalletSendService.isAuthenticationCancelledError(error as NSError) {
                logger.error("\(CardsRelayLog.prefix, privacy: .public)payment not sent: \(error)")
            }
            throw WalletSendService.isAuthenticationCancelledError(error as NSError)
                ? stop(.cancelled, .pinCancelled, order: id)
                : stop(.failed, .paymentNotSent, order: id)
        }
    }

    /// The payment is out: a write that fails now changes nothing for the wallet user, the reconciler repairs it.
    private func finish(_ id: String, _ card: Card, txId: Data, walletId: Data) async {
        do {
            try await dependencies.store.markPaid(order: id)
        } catch {
            dependencies.log(.storageFailed(order: id, .markPaid, .purchase))
        }
        let isRecorded = await dependencies.record(GiftCardPurchaseRecord(
            txidWire: txId, walletId: walletId, provider: .cardsRelay, merchantName: card.merchantName, merchantUrl: card.merchantUrl,
            merchantIconUrl: card.merchantIconUrl, price: card.price, note: nil))
        if !isRecorded { dependencies.log(.storageFailed(order: id, .record, .purchase)) }
        // The wallet can be removed while the payment is finishing: what came back after the deletion goes again.
        do {
            try await dependencies.store.deletePurchase(txId: txId, ifOrderIsGone: id)
        } catch {
            dependencies.log(.storageFailed(order: id, .deleteWallet, .purchase))
        }
    }

    private func takeBack(_ txId: Data, order id: String) async {
        do {
            try await dependencies.store.clearTxId(txId, order: id)
        } catch {
            dependencies.log(.storageFailed(order: id, .clearTxId, .purchase))
        }
    }

    // MARK: - Stopping

    private func stop(_ result: Result, _ reason: CardsRelayPurchaseLog.StopReason, order: String? = nil) -> Stop {
        Stop(result: result, step: .stopped(reason, order: order))
    }

    private static func reason(_ refusal: SendAmountError) -> CardsRelayPurchaseLog.StopReason {
        switch refusal {
        case .networkUnavailable: return .offline
        case .syncingChain: return .restoring
        case .insufficientFunds, .fundsStillConfirming, .maxUnavailable: return .insufficientFunds
        }
    }
}
