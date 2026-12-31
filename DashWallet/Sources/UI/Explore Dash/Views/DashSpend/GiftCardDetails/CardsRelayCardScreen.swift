//
//  CardsRelayCardScreen.swift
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
import UIKit

/// What the card screen of a CardsRelay purchase shows: the stored read, with what the watch knows only now.
struct CardsRelayCardState: Equatable {
    /// `nil` once a card is stored, and until the stored read was looked at.
    var order: CardsRelayOrderState?
    var isTakingLonger = false
    /// The stored read of this purchase could not be read, and nothing was shown yet: nothing is claimed of the order.
    var isUnreadable = false
    var notice: CardsRelayOrderWatch.Condition?
    var cards: [CardsRelayStoredCard] = []
    /// Given by CardsRelay for a refunded order, else `nil`.
    var refundAmount: String?
    var refundTxId: String?
    /// CardsRelay's id of the order; `nil` while the device holds none.
    var orderId: String?

    /// The help page of this order, offered in every state once its id is known.
    var orderHelpUrl: URL? { orderId.flatMap(CardsRelayConstants.orderHelpUrl) }

    struct Message: Equatable {
        let title: String
        let lines: [String]
    }

    /// What stands in the barcode's place while there is no card; `nil` once there is one. Nothing of it offers to
    /// pay.
    var message: Message? {
        // `order` is `nil` until the stored read was looked at: nothing is said of an order not read yet.
        if isUnreadable, cards.isEmpty, order == nil {
            return Message(title: String(localized: "This purchase can't be shown right now", comment: "DashSpend › Gift card details: heading when the stored purchase cannot be read. The purchase is a bought gift card."),
                           lines: [String(localized: "Contact Support if it stays like this.", comment: "DashSpend › Gift card details: second line under the heading about a purchase that cannot be shown. Contact Support is a verb phrase.")])
        }
        guard cards.isEmpty, let order else { return nil }
        let lines = [order.detail(takingLonger: isTakingLonger)].compactMap { $0 }
        switch notice {
        case .otherAccount:
            return Message(title: String(localized: "This account doesn't have this purchase", comment: "DashSpend › Gift card details: heading shown when the signed-in CardsRelay account is not the one that bought this gift card."),
                           lines: [String(localized: "Sign in with the email you bought it with.",
                                          comment: "DashSpend › Gift card details: second line under the heading about another account. Sign in is a verb phrase; the email is the sign-in address of the account.")])
        case .signInRequired:
            let signIn = String(localized: "Sign in to CardsRelay on the merchant's screen to see your card.",
                                comment: "DashSpend › Gift card details: text shown when the user is signed out of CardsRelay. CardsRelay is a provider name; the merchant's screen is the screen of the store.")
            return Message(title: order.title, lines: lines + [signIn])
        case nil:
            return Message(title: order.title, lines: lines)
        }
    }

    /// In the device's number format; an answer that is not a number shows no amount. Another account is shown nothing
    /// of the order.
    var shownRefundAmount: String? {
        guard notice != .otherAccount, let text = refundAmount, let amount = CardsRelayAmount(text: text).decimal
        else { return nil }
        return amount.formatted(.number.precision(.fractionLength(0 ... 8)))
    }
    var shownRefundTxId: String? { notice == .otherAccount ? nil : refundTxId }
    /// The challenge code of the received card: it goes with the redeem link, as for the other providers.
    var redeemChallenge: String? { cards.first.flatMap { CardsRelayCardContent($0).challenge } }
}

struct CardsRelayCardContent {
    enum Barcode: Equatable {
        case picture(UIImage, isWide: Bool)
        /// The value could not be drawn; it is never drawn in another format.
        case text(String)
    }

    enum Link: Equatable {
        case open(URL)
        case text(String)
    }

    let barcode: Barcode?
    let link: Link?
    let number: String?
    let pin: String?
    let challenge: String?

    /// A redeem link is the way to use the card on its own; otherwise a cashier takes a number or a barcode.
    var showsCashierInstructions: Bool { link == nil && (number != nil || barcode != nil) }

    /// What the cashier is asked for, from what the card carries. `nil` for a number and a PIN: the usual text.
    var cashierInstruction: String? {
        switch (number != nil, pin != nil, barcode != nil) {
        case (true, true, _): return nil
        case (_, true, true):
            return String(localized: """
                          Tell the cashier that you'd like to pay with a gift card and show the barcode and \
                          share the pin.
                          """, comment: "DashSpend › Gift card details: in-store instruction for a card with a barcode and a PIN. Pin = the card's PIN code.")
        case (_, false, true):
            return String(localized: "Tell the cashier that you'd like to pay with a gift card and show the barcode.",
                          comment: "DashSpend › Gift card details: in-store instruction for a card with a barcode and no PIN.")
        case (true, false, false):
            return String(localized: """
                          Tell the cashier that you'd like to pay with a gift card and share the card number.
                          """, comment: "DashSpend › Gift card details: in-store instruction for a card with a number and no barcode.")
        case (false, _, false):
            return nil
        }
    }

    init(_ card: CardsRelayStoredCard) {
        func present(_ text: String?) -> String? { text?.isEmpty == false ? text : nil }
        number = present(card.number)
        pin = present(card.pin)
        challenge = present(card.redeemUrlChallenge)
        link = present(card.redeemUrl).map(Self.link)
        barcode = present(card.barcodeValue).map { value in
            let format = card.barcodeFormat.map(CardsRelayBarcodeFormat.init(wire:))
            guard let picture = CardsRelayBarcodeRenderer.image(value: value, format: format) else {
                return .text(value)
            }
            return .picture(picture, isWide: format != .qr)
        }
    }

    /// Only an `https` link that names a site is ever opened.
    private static func link(_ text: String) -> Link {
        guard let url = URL(string: text), url.scheme?.lowercased() == "https", url.host()?.isEmpty == false else {
            return .text(text)
        }
        return .open(url)
    }
}

/// The CardsRelay branch of the card screen: it builds the state from the store and checks the order only while the
/// card view is shown and the app is active.
@MainActor
final class CardsRelayCardScreen: ObservableObject {
    @Published private(set) var state = CardsRelayCardState()

    private let payment: Data
    /// The wallet and network the card screen was opened under; the purchase's own when nothing is stored of it.
    private let openedUnder: CardsRelayCallContext
    private let store: CardsRelayOrderStore
    private let callContext: CardsRelayCallContextSource
    private let transactionDate: (Data) async -> Date?
    private let now: () -> Date
    private let sleep: (TimeInterval) async -> Void
    private let makeWatch: (CardsRelayOrderWatch.Purchase) -> CardsRelayOrderWatch
    private let email: () -> String?
    private let openURL: (URL) async -> Bool
    private let didReadStore: () async -> Void

    private let log: @Sendable (String) -> Void
    private var isShown = false
    private var reloading: Task<Void, Never>?
    private var isAppActive = true
    private var purchase: CardsRelayOrderWatch.Purchase?
    private var watch: CardsRelayOrderWatch?
    private var isResolved = false
    private var resolving: Task<Void, Never>?
    private var slowPoint: Task<Void, Never>?
    private var condition: CardsRelayOrderWatch.Condition?
    private var cancellableBag = Set<AnyCancellable>()

    init(payment: Data, store: CardsRelayOrderStore, callContext: CardsRelayCallContextSource,
         openedUnder: CardsRelayCallContext? = nil,
         transactionDate: @escaping (Data) async -> Date? = { payment in
             await Task.detached { SwiftDashSDKWalletSource.fetch(txid: payment)?.date }.value
         },
         now: @escaping () -> Date = { Date() },
         email: @escaping () -> String? = { nil }, openURL: @escaping (URL) async -> Bool = { _ in false },
         didReadStore: @escaping () async -> Void = {},
         sleep: @escaping (TimeInterval) async -> Void = {
             try? await Task.sleep(for: .seconds($0), clock: .continuous)
         },
         log: @escaping @Sendable (String) -> Void = { DWLogger.log(CardsRelayLog.prefix + $0) },
         makeWatch: @escaping (CardsRelayOrderWatch.Purchase) -> CardsRelayOrderWatch) {
        self.payment = payment
        self.store = store
        self.callContext = callContext
        self.openedUnder = openedUnder ?? callContext.current()
        self.transactionDate = transactionDate
        self.now = now
        self.email = email
        self.openURL = openURL
        self.didReadStore = didReadStore
        self.sleep = sleep
        self.log = log
        self.makeWatch = makeWatch

        NotificationCenter.default.publisher(for: CardsRelayOrderStore.readsDidChange)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in await self?.reload() }
            }
            .store(in: &cancellableBag)
        resolving = Task { [weak self, sleep, log] in
            var isSaid = false
            // Held only for one attempt, so that a store that stays unreadable does not keep the screen alive.
            while await self?.resolve() == false {
                if !isSaid {
                    log(CardsRelayLog.watchLine(.storeNotRead, orderId: nil, purchase: .transaction(payment)))
                }
                isSaid = true
                await sleep(Self.resolveRetry)
            }
        }
    }

    deinit {
        slowPoint?.cancel()
    }

    /// Opens the email draft to support, describing the order with what the device holds; nothing is sent without
    /// the wallet user.
    /// - Returns: `false` when the device has no app for it.
    func contactSupport(merchant: String, amount: Decimal) async -> Bool {
        let saved = try? await store.order(payment: payment)
        let read = try? await store.read(purchase: .transaction(payment))
        // Another account is told nothing of the order's state.
        let isOtherAccount = condition == .otherAccount
        let reason = isOtherAccount ? nil : read?.reason
        let order = CardsRelaySupportDraft.Order(id: saved?.id ?? read?.orderId,
                                                 paymentTxId: CardsRelayTransactionId.text(of: payment),
                                                 status: isOtherAccount ? nil : read?.status)
        let draft = CardsRelaySupportDraft(merchant: merchant, amount: amount,
                                           code: reason ?? watch?.lastFailure?.wireCode, order: order)
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown"
        // The signed-in email is the active wallet's, which may no longer be the purchase's.
        let isPurchaseActive = purchase.map {
            callContext.current() == CardsRelayCallContext(walletId: $0.walletId, network: $0.network)
        } ?? false
        guard let url = draft.url(email: isPurchaseActive ? email() : nil, appVersion: version) else { return false }
        return await openURL(url)
    }

    /// Opens CardsRelay's help page of this order in the browser.
    /// - Returns: the page's address when the device could not open it.
    func openOrderHelp() async -> URL? {
        guard let url = state.orderHelpUrl else { return nil }
        let isOpened = await openURL(url)
        log("order help opened=\(isOpened)")
        return isOpened ? nil : url
    }

    /// The card view is on screen.
    func appear() {
        isShown = true
        update()
    }

    /// The card view is gone or covered, by the payment's transaction details for one.
    func disappear() {
        isShown = false
        update()
    }

    func setAppActive(_ isActive: Bool) {
        isAppActive = isActive
        update()
    }

    private var isOpen: Bool { isShown && isAppActive }

    private static let resolveRetry: TimeInterval = 2

    /// The wallet, network and time of the payment: from the saved order, else from the stored read, else the wallet
    /// the screen was opened from.
    /// - Returns: `false` when the store could not be read, which decides nothing.
    private func resolve() async -> Bool {
        // What is stored is shown at once; the lookups below only say how long it has been waited for.
        await reload()
        let saved: CardsRelaySavedOrder?
        let read: CardsRelayOrderRead?
        do {
            saved = try await store.order(payment: payment)
            read = try await store.read(purchase: .transaction(payment))
        } catch {
            return false
        }
        var paidAt = saved?.paidAt
        if paidAt == nil { paidAt = await transactionDate(payment) }
        if let walletId = saved?.walletId ?? read?.walletId ?? openedUnder.walletId {
            purchase = CardsRelayOrderWatch.Purchase(
                key: .transaction(payment), walletId: walletId,
                network: saved?.network ?? read?.network ?? openedUnder.network, paidAt: paidAt ?? now())
        }
        await reload()
        isResolved = true
        update()
        return true
    }

    private func update() {
        guard isOpen else {
            watch?.stop()
            slowPoint?.cancel()
            slowPoint = nil
            return
        }
        guard isResolved, let purchase else { return }
        if watch == nil {
            let watch = makeWatch(purchase)
            watch.$condition
                .dropFirst()
                .sink { [weak self] condition in
                    Task { @MainActor [weak self] in
                        self?.condition = condition
                        await self?.reload()
                    }
                }
                .store(in: &cancellableBag)
            self.watch = watch
        }
        // The watch itself stops on a stored card and on a refund that needs no more asking.
        watch?.start()
        awaitSlowPoint(purchase)
    }

    /// A waiting order starts to take longer without any answer changing.
    private func awaitSlowPoint(_ purchase: CardsRelayOrderWatch.Purchase) {
        guard let paidAt = purchase.paidAt else { return }
        let left = CardsRelayOrderState.slowPoint - now().timeIntervalSince(paidAt)
        guard slowPoint == nil, left > 0 else {
            if left <= 0 { Task { await reload() } }
            return
        }
        slowPoint = Task { [weak self, sleep] in
            await sleep(left)
            guard !Task.isCancelled else { return }
            await self?.reload()
        }
    }

    /// Reloads run one after another, so that one started earlier, before a wipe for one, never puts back what a
    /// later one took away.
    private func reload() async {
        let previous = reloading
        let next = Task { [weak self] in
            await previous?.value
            await self?.readAndShow()
        }
        reloading = next
        await next.value
    }

    private func readAndShow() async {
        // Saved at the purchase, so it is known before CardsRelay was asked, and whatever the read says.
        var savedOrderId = state.orderId
        do {
            savedOrderId = try await store.order(payment: payment)?.id
        } catch {}
        do {
            let read = try await store.read(purchase: .transaction(payment))
            await didReadStore()
            show(read, savedOrderId: savedOrderId)
        } catch {
            state.orderId = savedOrderId ?? state.orderId
            // A read that fails keeps what the screen shows; with nothing shown yet, nothing is said of the order.
            if state.order == nil, state.cards.isEmpty { state.isUnreadable = true }
        }
    }

    private func show(_ read: CardsRelayOrderRead?, savedOrderId: String?) {
        var next = CardsRelayCardState(notice: condition, cards: read?.cards ?? [])
        next.orderId = read?.orderId ?? savedOrderId
        if next.cards.isEmpty {
            let order = CardsRelayOrderState(status: read?.status, reason: read?.reason)
            next.order = order
            next.isTakingLonger = order == .waiting && purchase?.paidAt.map {
                CardsRelayOrderState.isTakingLonger(paidAt: $0, now: now())
            } == true
            if order == .refunded {
                next.refundAmount = read?.refundAmount
                next.refundTxId = read?.refundTxId
            }
        } else {
            next.notice = nil
        }
        if state != next { state = next }
    }
}
