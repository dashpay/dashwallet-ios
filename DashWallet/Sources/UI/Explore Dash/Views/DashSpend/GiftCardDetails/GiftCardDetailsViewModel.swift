//
//  Created by Andrei Ashikhmin
//  Copyright © 2025 Dash Core Group. All rights reserved.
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
//

import Foundation
import Combine
import UIKit

private let logger = AppLogger(category: "gift-card-details-view-model")

struct GiftCardDetailsCardItem: Identifiable {
    let id: String
    let formattedPrice: String
    let cardNumber: String?
    let cardPin: String?
    let redeemUrlChallenge: String?
    let barcodeImage: UIImage?
    let isClaimLink: Bool

    /// The card has a number to show at the till and no barcode to scan.
    var needsNumberAtCashier: Bool {
        !isClaimLink && barcodeImage == nil
            && cardNumber?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
    }

    /// The link a claim-link card is redeemed at; such a card keeps it in `cardNumber`.
    var redeemLink: String? {
        isClaimLink ? Self.trimmedOrNil(cardNumber) : nil
    }

    var challengeCode: String? {
        Self.trimmedOrNil(redeemUrlChallenge)
    }

    /// Whether the card lacks both a number and a redeem link, so it cannot be used yet.
    var lacksNumberAndLink: Bool {
        Self.nonBlank(cardNumber) == nil && redeemLink == nil
    }

    static func trimmedOrNil(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    /// The value as it is, or nil when it is blank. Rows stored by earlier versions may hold a blank
    /// number or PIN, which is a missing one.
    static func nonBlank(_ value: String?) -> String? {
        trimmedOrNil(value) == nil ? nil : value
    }

    /// Whether a stored row holds anything to show as a card.
    static func hasStoredDetails(number: String?, pin: String?, barcodeValue: String?) -> Bool {
        nonBlank(number) != nil || nonBlank(pin) != nil || nonBlank(barcodeValue) != nil
    }

    /// Whether a stored card number is in fact the card's link. Rows stored by earlier versions
    /// may hold it untrimmed.
    static func isLink(_ storedNumber: String?) -> Bool {
        guard let value = trimmedOrNil(storedNumber)?.lowercased() else { return false }
        return value.hasPrefix("https://") || value.hasPrefix("http://")
    }

    /// The card of an order stored without a per-card payload.
    static func stored(formattedPrice: String,
                       number: String?,
                       pin: String?,
                       redeemUrlChallenge: String?,
                       barcodeImage: UIImage?) -> GiftCardDetailsCardItem {
        GiftCardDetailsCardItem(
            id: "legacy-0",
            formattedPrice: formattedPrice,
            cardNumber: nonBlank(number),
            cardPin: nonBlank(pin),
            redeemUrlChallenge: redeemUrlChallenge,
            barcodeImage: barcodeImage,
            isClaimLink: isLink(number)
        )
    }
}

/// What a fulfilled CTX order delivered. A card number wins over a redeem link; a blank one of either is none.
enum CTXGiftCardDelivery: Equatable {
    case number(String, pin: String?)
    case link(String, challenge: String?)
    case nothingYet

    init(cardNumber: String?, cardPin: String?, redeemUrl: String?, redeemUrlChallenge: String?) {
        if let cardNumber = GiftCardDetailsCardItem.trimmedOrNil(cardNumber) {
            self = .number(cardNumber, pin: GiftCardDetailsCardItem.nonBlank(cardPin))
        } else if let link = GiftCardDetailsCardItem.trimmedOrNil(redeemUrl) {
            self = .link(link, challenge: GiftCardDetailsCardItem.trimmedOrNil(redeemUrlChallenge))
        } else {
            self = .nothingYet
        }
    }

    static let maxFulfilledAnswersWithoutDetails = 60

    /// Whether a stored CTX row still waits for what its order delivers. A row without an order
    /// reference waits only when its number was written blank: that write removed the reference, and
    /// the order is then looked up by transaction id.
    static func isAwaited(storedNumber: String?, hasOrderReference: Bool) -> Bool {
        guard GiftCardDetailsCardItem.nonBlank(storedNumber) == nil else { return false }
        return hasOrderReference || storedNumber != nil
    }

    /// Whether there is an order to ask the provider about. A PiggyCards row needs its order reference.
    /// A CTX row without one is asked for by transaction id only when its number was written blank and
    /// it holds no barcode. A PIN alone redeems nothing, so a row holding only a PIN is still fetched.
    static func hasOrderToFetch(provider: String?,
                                hasOrderReference: Bool,
                                number: String?,
                                pin: String?,
                                barcodeValue: String?) -> Bool {
        if hasOrderReference {
            return true
        }
        return provider != "PiggyCards"
            && number != nil
            && !GiftCardDetailsCardItem.hasStoredDetails(number: number, pin: nil, barcodeValue: barcodeValue)
    }

    /// Whether the order cannot be asked for until the user signs in to the provider.
    static func isSignInRequired(isSignedIn: Bool, hasOrderToFetch: Bool) -> Bool {
        hasOrderToFetch && !isSignedIn
    }

    /// The count of fulfilled answers without a number or a link in a row, after one more answer.
    /// An answer that the order is still pending ends the run. A failed poll is no answer and is not
    /// passed here; the failure streak counts those.
    static func fulfilledAnswersWithoutDetails(after count: Int, isFulfilled: Bool) -> Int {
        isFulfilled ? count + 1 : 0
    }

    /// Whether to stop asking: CTX keeps reporting the order fulfilled without a number or a link.
    static func isUnavailable(afterFulfilledAnswersWithoutDetails count: Int) -> Bool {
        count >= maxFulfilledAnswersWithoutDetails
    }

    /// A delivered PIN, or else the stored one, so an answer without a PIN does not erase it.
    static func pinToStore(delivered: String?, stored: String?) -> String? {
        GiftCardDetailsCardItem.nonBlank(delivered) ?? GiftCardDetailsCardItem.nonBlank(stored)
    }
}

struct GiftCardDetailsUIState {
    var merchantName: String = ""
    var merchantUrl: String? = nil
    var formattedPrice: String = "$0.00"
    var cardNumber: String? = nil
    var cardPin: String? = nil
    var redeemUrlChallenge: String? = nil
    var barcodeImage: UIImage? = nil
    var merchantIcon: UIImage? = nil
    /// Of a shielded purchase, whose icon is not stored on the device.
    var merchantIconUrl: String? = nil
    var purchaseDate: Date? = nil
    var isLoadingCardDetails: Bool = false
    var loadingError: Error? = nil
    /// Why the order will not produce a card (rejected, expired). Written by the app, never by
    /// the provider, so the sheets show it as is; nil leaves them on their generic failure text.
    var orderEndedMessage: String? = nil
    var transaction: Transaction? = nil
    var isClaimLink: Bool = false
    var hasBeenPollingForLongTime: Bool = false
    /// The poller stopped on a run of failures and the sheet may offer to start it again.
    var canRetryLoading: Bool = false
    /// The poller stopped because the user is signed out of the provider.
    var needsSignIn: Bool = false
    var provider: String? = nil
    var cards: [GiftCardDetailsCardItem] = []
    /// A CardsRelay purchase with no card yet: the sheet says that it is on its way and asks no provider for it.
    var isOnItsWay: Bool = false
    /// The order state and the card of a CardsRelay purchase; `nil` for the other providers.
    var cardsRelay: CardsRelayCardState?
    /// Known from the purchase key, before anything is read.
    var isPaidFromShieldedBalance = false
    /// The payment of a shielded purchase as the history has it now; `nil` while there is none to show.
    var shieldedPayment: ShieldedActivityItem? { cardsRelay?.shielded?.paymentRow }
    /// `false` while the order of a shielded purchase is not read: only it knows the merchant and the price.
    var showsMerchant: Bool { !isPaidFromShieldedBalance || cardsRelay?.shielded != nil }
    var shownPrice: String? { showsMerchant ? formattedPrice : nil }
    /// The support address dialog, shown by the sheet over its whole height, header included.
    var showsSupportAddress = false
    /// Every state of a CardsRelay purchase offers support, with or without a card.
    var showsContactSupport: Bool { cardsRelay != nil }
}

/// The provider a stored purchase was made with, read from its `provider` text.
private enum GiftCardSource {
    case ctx, piggyCards, cardsRelay

    init(_ provider: String?) {
        switch provider {
        case "PiggyCards": self = .piggyCards
        case GiftCardProvider.cardsRelay.displayName: self = .cardsRelay
        default: self = .ctx // also a purchase stored before the provider was
        }
    }
}

private struct GiftCardOrderMetadata: Codable {
    let orderId: String
    let cardAmounts: [String]?
    let cards: [GiftCardPayloadEntry]?
}

private struct GiftCardPayloadEntry: Codable {
    let formattedPrice: String
    let cardNumber: String?
    let cardPin: String?
    let redeemUrlChallenge: String?
    let barcodeValue: String?
    let barcodeFormat: String?
    let isClaimLink: Bool
}

@MainActor
class GiftCardDetailsViewModel: ObservableObject {
    private var cancellableBag = Set<AnyCancellable>()
    private lazy var ctxSpendRepository = CTXSpendRepository.shared
    private lazy var piggyCardsRepository = PiggyCardsRepository.shared
    private let giftCardsDAO: GiftCardsDAO
    private lazy var customIconDAO = IconBitmapDAOImpl.shared
    private lazy var txMetadataDAO = TransactionMetadataDAOImpl.shared
    private var tickerTimer: Timer?
    /// These details open right after a CardsRelay payment: its transaction is looked for again, once.
    private var mayWaitForTransaction: Bool
    /// Polls served since the ticker started, successful or not — drives the "still working on
    /// it" copy. Counting failures alone (as this once did) never reached the threshold while
    /// CTX was healthily answering "not fulfilled yet", so the hint never appeared.
    private var pollCount = 0
    /// Consecutive failed polls. Reset by any answered poll; drives the backoff and the give-up.
    private var errorStreak = 0
    private var fulfilledAnswersWithoutDetails = 0
    /// Give up after this many consecutive failures. With the backoff below that is ~2 minutes
    /// of a CTX outage before the retry affordance is offered, instead of hammering it.
    private let maxErrorStreak = 8
    private let longPollingThreshold = 27
    private let basePollInterval: TimeInterval = 1.5
    private let maxPollInterval: TimeInterval = 30
    private var pollInterval: TimeInterval = 1.5

    /// The CardsRelay branch: made when the purchase turns out to be CardsRelay's.
    private var cardsRelay: CardsRelayCardScreen?
    private var cardsRelayUpdates: AnyCancellable?
    private let makeCardsRelayScreen: (GiftCardPurchaseKey, CardsRelayCallContext) -> CardsRelayCardScreen
    /// Read when the card screen opens, before anything is loaded.
    private let openedUnder: CardsRelayCallContext
    private var isCardViewShown = false
    /// Kept here too: an event before the CardsRelay branch exists is told to it when it is made.
    private let appIsActive: () -> Bool
    private var isAppActive: Bool
    /// Counts the times the card view was shown, so an answer meant for an earlier visit is told from this one.
    private var cardViewVisits = 0
    private var isOpeningOrderHelp = false
    /// The card value in USD, for the support draft.
    private var purchaseAmount: Decimal = 0

    private let purchase: GiftCardPurchaseKey
    /// The payment of a Core purchase; `nil` for one paid from the shielded balance, which has no transaction, no
    /// `gift_cards` row and no other provider to ask.
    private var txId: Data? {
        switch purchase {
        case .transaction(let txId): return txId
        case .shieldedOrder: return nil
        }
    }
    @Published private(set) var uiState = GiftCardDetailsUIState()

    private let currencyFormatter: NumberFormatter = {
        let formatter = NumberFormatter()
        formatter.numberStyle = .currency
        formatter.currencyCode = "USD"
        return formatter
    }()

    init(purchase: GiftCardPurchaseKey, shouldLoadTransaction: Bool = true, giftCardsDAO: GiftCardsDAO = GiftCardsDAOImpl.shared,
         cardsRelayScreen: ((GiftCardPurchaseKey, CardsRelayCallContext) -> CardsRelayCardScreen)? = nil,
         callContext: CardsRelayCallContextSource = LiveCardsRelayCallContextSource(),
         appIsActive: @escaping () -> Bool = { UIApplication.shared.applicationState == .active }) {
        self.purchase = purchase
        openedUnder = callContext.current()
        self.appIsActive = appIsActive
        isAppActive = appIsActive()
        makeCardsRelayScreen = cardsRelayScreen ?? {
            DashSpendRepositoryFactory.shared.cardsRelayCardScreen(purchase: $0, openedUnder: $1)
        }
        self.giftCardsDAO = giftCardsDAO
        mayWaitForTransaction = shouldLoadTransaction
        switch purchase {
        case .transaction:
            if shouldLoadTransaction { loadTransaction() }
        case .shieldedOrder:
            uiState.isPaidFromShieldedBalance = true
            uiState.provider = GiftCardProvider.cardsRelay.displayName
            uiState.isOnItsWay = true
            uiState.cardsRelay = CardsRelayCardState()
        }
    }

    func startObserving() {
        switch purchase {
        case .transaction: observeStoredGiftCard()
        case .shieldedOrder: observeCardsRelay()
        }
    }

    private func observeStoredGiftCard() {
        loadExistingMetadata()

        Task {
            await loadGiftCard()
        }

        giftCardsDAO.giftCardTxIdPublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] publishedTxId in
                guard let self = self,
                      let publishedTxId = publishedTxId,
                      publishedTxId == self.txId else { return }

                Task {
                    await self.loadGiftCard()
                }
            }
            .store(in: &cancellableBag)

        self.txMetadataDAO.$lastChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] change in
                guard let self = self, let change = change else { return }

                Task {
                    switch change {
                    case .created(let metadata), .updated(let metadata, _):
                        guard metadata.txHash == self.txId else { return }
                        await self.loadIcon(metadata: metadata)
                    default:
                        break
                    }
                }
            }
            .store(in: &cancellableBag)
    }

    /// The card view is on screen: only then is a CardsRelay order checked.
    func cardViewAppeared() {
        isCardViewShown = true
        cardViewVisits += 1
        // Read again: an activity event before the view listened for them is not lost.
        isAppActive = appIsActive()
        cardsRelay?.setAppActive(isAppActive)
        cardsRelay?.appear()
    }

    /// The card view is gone or covered by the payment's transaction details.
    func cardViewDisappeared() {
        isCardViewShown = false
        showsSupportAddress = false
        cardsRelay?.disappear()
    }

    func appActivityChanged(isActive: Bool) {
        isAppActive = isActive
        cardsRelay?.setAppActive(isActive)
    }

    var showsSupportAddress: Bool {
        get { uiState.showsSupportAddress }
        set { uiState.showsSupportAddress = newValue }
    }

    /// Opens the email draft to support, or shows the address when the device has no mail app. A card view left
    /// meanwhile shows nothing.
    func contactCardsRelaySupport() async {
        let visit = cardViewVisits
        let isOpened = await cardsRelay?.contactSupport(merchant: uiState.merchantName, amount: purchaseAmount) ?? false
        if !isOpened, isCardViewShown, visit == cardViewVisits { showsSupportAddress = true }
    }

    /// - Returns: the address to hand to the user when the page did not open. A card view left meanwhile gets none.
    func openCardsRelayOrderHelp() async -> URL? {
        // A second tap while the first is on its way opens and says nothing more.
        guard !isOpeningOrderHelp else { return nil }
        isOpeningOrderHelp = true
        defer { isOpeningOrderHelp = false }
        let visit = cardViewVisits
        let unopened = await cardsRelay?.openOrderHelp()
        return isCardViewShown && visit == cardViewVisits ? unopened : nil
    }

    private func observeCardsRelay() {
        guard cardsRelay == nil else { return }
        let screen = makeCardsRelayScreen(purchase, openedUnder)
        cardsRelay = screen
        cardsRelayUpdates = screen.$state.sink { [weak self] state in
            guard let self else { return }
            uiState.cardsRelay = state
            // The card of a shielded order goes away again when its wallet does.
            if !state.cards.isEmpty { uiState.isOnItsWay = false } else if uiState.isPaidFromShieldedBalance {
                uiState.isOnItsWay = true
            }
            if let shielded = state.shielded { show(shielded) }
        }
        screen.setAppActive(isAppActive)
        if isCardViewShown { screen.appear() }
    }

    private func show(_ shielded: CardsRelayCardState.Shielded) {
        uiState.merchantName = shielded.merchantName
        uiState.merchantIconUrl = shielded.merchantIconUrl
        uiState.formattedPrice = currencyFormatter.string(from: shielded.price as NSDecimalNumber) ?? "$0.00"
        uiState.purchaseDate = shielded.startedAt
    }

    func stopObserving() {
        cancellableBag.removeAll()
        stopTicker()
    }

    /// - Parameter attempts: how often to look, a second apart: a payment that has just gone out may not be stored yet.
    private func loadTransaction(attempts: Int = 1) {
        guard let txId else { return }
        Task.detached { [weak self, txId] in
            for attempt in 1 ... attempts {
                if attempt > 1 { try? await Task.sleep(nanoseconds: 1_000_000_000) }
                guard self != nil else { return }
                guard let transaction = SwiftDashSDKWalletSource.fetch(txid: txId) else { continue }
                await MainActor.run { [weak self] in
                    self?.uiState.purchaseDate = transaction.date
                    self?.uiState.transaction = transaction
                }
                return
            }
        }
    }

    private func loadGiftCard() async {
        guard let txId, let card = await giftCardsDAO.get(byTxId: txId) else { return }

        purchaseAmount = card.price
        let formattedPrice = currencyFormatter.string(from: card.price as NSDecimalNumber) ?? "$0.00"
        let displayCards = buildDisplayCards(from: card, fallbackFormattedPrice: formattedPrice)
        let isClaimLink = displayCards.first?.isClaimLink ?? GiftCardDetailsCardItem.isLink(card.number)
        let barcodeImage = displayCards.first?.barcodeImage ?? imageFromBarcode(value: card.barcodeValue, format: card.barcodeFormat)

        await MainActor.run {
            self.uiState.merchantName = card.merchantName
            self.uiState.merchantUrl = card.merchantUrl
            self.uiState.formattedPrice = formattedPrice
            self.uiState.cardNumber = card.number
            self.uiState.cardPin = card.pin
            self.uiState.redeemUrlChallenge = card.redeemUrlChallenge
            self.uiState.provider = card.provider
            self.uiState.isClaimLink = isClaimLink
            self.uiState.barcodeImage = barcodeImage
            self.uiState.cards = displayCards
            let isCardsRelay = GiftCardSource(card.provider) == .cardsRelay
            if isCardsRelay { observeCardsRelay() }
            self.uiState.isOnItsWay = isCardsRelay && displayCards.isEmpty
                && uiState.cardsRelay?.cards.isEmpty != false
            if self.uiState.isOnItsWay, self.uiState.transaction == nil, self.mayWaitForTransaction {
                self.mayWaitForTransaction = false
                self.loadTransaction(attempts: 15)
            }

            if shouldStartPolling(for: card, hasDisplayCards: !displayCards.isEmpty) {
                self.startTicker()
            } else {
                self.stopTicker()
            }
        }
    }

    private func shouldStartPolling(for card: GiftCard, hasDisplayCards: Bool) -> Bool {
        if card.provider == "PiggyCards" {
            guard let note = card.note else { return false }

            if decodeOrderMetadata(from: note).cards?.isEmpty == false {
                return false
            }
            return !hasDisplayCards
        }

        return hasOrderToFetch(card)
            && CTXGiftCardDelivery.isAwaited(storedNumber: card.number, hasOrderReference: card.note != nil)
    }

    /// Whether there is an order to ask the provider about. A CardsRelay row never is: its card is read from
    /// CardsRelay, not from here (`CardsRelayCardState`). One arm per source, no wildcard: a new source must decide.
    private func hasOrderToFetch(_ card: GiftCard) -> Bool {
        switch GiftCardSource(card.provider) {
        case .cardsRelay:
            return false
        case .piggyCards, .ctx:
            return CTXGiftCardDelivery.hasOrderToFetch(
                provider: card.provider,
                hasOrderReference: card.note != nil,
                number: card.number,
                pin: card.pin,
                barcodeValue: card.barcodeValue
            )
        }
    }

    private func startTicker() {
        // `isLoadingCardDetails` is the synchronous claim: the first poll is awaited before a
        // timer exists, so guarding on `tickerTimer` alone would let a second `loadGiftCard`
        // (the DAO publisher fires on every write) start a parallel poller in that window.
        guard tickerTimer == nil, !uiState.isLoadingCardDetails else { return }

        uiState.isLoadingCardDetails = true
        uiState.loadingError = nil
        uiState.orderEndedMessage = nil
        uiState.canRetryLoading = false
        uiState.needsSignIn = false

        Task {
            await fetchGiftCardInfo()
            scheduleNextPoll()
        }
    }

    /// Re-arms a single-shot timer at the current interval. Single-shot rather than repeating so
    /// a failing CTX backs off (doubling up to `maxPollInterval`) instead of being polled every
    /// 1.5 s for as long as the sheet is open.
    private func scheduleNextPoll() {
        guard uiState.isLoadingCardDetails else { return }

        tickerTimer?.invalidate()
        tickerTimer = Timer.scheduledTimer(withTimeInterval: pollInterval, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.fetchGiftCardInfo()
                self?.scheduleNextPoll()
            }
        }
    }

    private func noteSuccessfulPoll() {
        errorStreak = 0
        pollInterval = basePollInterval
    }

    /// Resume polling after the ticker gave up on a run of failures (the "Retry" affordance).
    func retryLoadingCardDetails() {
        guard tickerTimer == nil else { return }

        errorStreak = 0
        pollInterval = basePollInterval
        startTicker()
    }

    /// The provider ended the order without a card. `message` must be app-written: both sheets
    /// show it to the user as is.
    private func endOrder(message: String) {
        uiState.loadingError = DashSpendError.customError(message)
        uiState.orderEndedMessage = message
        stopTicker()
    }

    /// A CTX order status as it may appear in the exported log: an app-owned label for a status
    /// the app knows, `<unrecognized>` for anything else the provider sends.
    nonisolated static func loggableCTXStatus(_ status: String) -> String {
        switch status.lowercased() {
        case "unpaid": return "unpaid"
        case "paid": return "paid"
        case "fulfilled": return "fulfilled"
        case "rejected": return "rejected"
        case "expired": return "expired"
        default: return "<unrecognized>"
        }
    }

    /// A PiggyCards order status as it may appear in the exported log: an app-owned label for a
    /// status the app knows, `<unrecognized>` for anything else the provider sends.
    nonisolated static func loggablePiggyCardsStatus(_ status: String) -> String {
        switch status.lowercased() {
        case "payment pending": return "payment_pending"
        case "paid": return "paid"
        case "processing": return "processing"
        case "complete", "completed": return "complete"
        case "rejected": return "rejected"
        case "cancelled": return "cancelled"
        case "failed": return "failed"
        default: return "<unrecognized>"
        }
    }

    private func stopTicker() {
        tickerTimer?.invalidate()
        tickerTimer = nil
        uiState.isLoadingCardDetails = false
        uiState.hasBeenPollingForLongTime = false
        pollCount = 0
        fulfilledAnswersWithoutDetails = 0
        errorStreak = 0
        pollInterval = basePollInterval
    }

    private func fetchGiftCardInfo() async {
        guard let txId, let giftCard = await giftCardsDAO.get(byTxId: txId),
              hasOrderToFetch(giftCard) else {
            stopTicker()
            return
        }

        pollCount += 1
        if pollCount >= longPollingThreshold {
            await MainActor.run {
                self.uiState.hasBeenPollingForLongTime = true
            }
        }

        let providerName = giftCard.provider ?? "nil (defaulting to CTX)"
        let txIdHex = txId.map { String(format: "%02x", $0) }.joined()
        DWLogger.log("DashSpend: Fetching gift card - Provider: \(providerName), TxId: \(txIdHex)")

        if GiftCardSource(giftCard.provider) == .piggyCards {
            await fetchPiggyCardsGiftCardInfo()
        } else {
            await fetchCTXGiftCardInfo()
        }
    }

    // Internal, so a test can count what is asked of each provider.
    func fetchCTXGiftCardInfo() async {
        guard let txId, let giftCard = await giftCardsDAO.get(byTxId: txId) else {
            stopTicker()
            return
        }

        if CTXGiftCardDelivery.isSignInRequired(isSignedIn: ctxSpendRepository.isUserSignedIn,
                                                hasOrderToFetch: hasOrderToFetch(giftCard)) {
            DWLogger.log("DashSpend: Stopped polling CTX gift card - user is not signed in to CTX")
            uiState.needsSignIn = true
            stopTicker()
            return
        }

        do {
            let base58TxId = ScriptAddressCodec.base58Encode(Data(txId.reversed()))
            let response: GiftCardResponse

            if let orderId = giftCard.note?.trimmingCharacters(in: .whitespacesAndNewlines),
               !orderId.isEmpty {
                DWLogger.log("DashSpend: Calling CTX API - OrderId: \(orderId)")
                response = try await ctxSpendRepository.getGiftCardByOrderId(orderId: orderId)
            } else {
                DWLogger.log("DashSpend: Calling CTX API - Base58TxId: \(base58TxId)")
                response = try await ctxSpendRepository.getGiftCardByTxid(txid: base58TxId)
            }

            // An answered poll — whatever the order status — ends the failure streak and
            // returns the ticker to its base cadence.
            noteSuccessfulPoll()

            DWLogger.log("DashSpend: CTX gift card status: \(Self.loggableCTXStatus(response.status)), "
                + "number: \(response.cardNumber?.isEmpty == false), "
                + "redeemUrl: \(response.redeemUrl?.isEmpty == false), "
                + "barcodeUrl: \(response.barcodeUrl?.isEmpty == false), "
                + "currency: \(AppLogMessage.singleLine(response.cryptoCurrency ?? "", maxLength: 16)), "
                + "created: \(AppLogMessage.singleLine(response.created ?? "nil", maxLength: 40))")

            switch response.status.lowercased() {
            case "fulfilled":
                let delivery = CTXGiftCardDelivery(
                    cardNumber: response.cardNumber,
                    cardPin: response.cardPin,
                    redeemUrl: response.redeemUrl,
                    redeemUrlChallenge: response.redeemUrlChallenge
                )

                switch delivery {
                case .number(let cardNumber, let pin):
                    let cleanNumber = cardNumber.replacingOccurrences(of: " ", with: "")
                        .replacingOccurrences(of: "-", with: "")
                    let barcodeValue = response.barcodeContent.flatMap { $0.isEmpty ? nil : $0 } ?? cleanNumber
                    let barcodeFormat = BarcodeFormat.normalized(response.barcodeType).rawValue
                    do {
                        // One write: the order reference is cleared only together with the
                        // number and the barcode, so a failed save is fetched again next poll.
                        try await giftCardsDAO.updateCardDetails(
                            txId: txId,
                            number: cardNumber,
                            pin: CTXGiftCardDelivery.pinToStore(delivered: pin, stored: giftCard.pin),
                            barcodeValue: barcodeValue,
                            barcodeFormat: barcodeFormat
                        )
                    } catch {
                        logger.error("DashSpend: CTX gift card details not saved, will fetch again: \(error)")
                        return
                    }
                    DWLogger.log("DashSpend: CTX barcode format: \(barcodeFormat), "
                        + "content: \(response.barcodeContent?.isEmpty == false)")
                    stopTicker()
                    DWLogger.log("DashSpend: Gift card details fetched successfully")
                case .link(let redeemUrl, let challenge):
                    await giftCardsDAO.updateRedeemUrl(txId: txId, url: redeemUrl, challenge: challenge)
                    stopTicker()
                    DWLogger.log("DashSpend: Gift card redeem URL fetched successfully")
                case .nothingYet:
                    fulfilledAnswersWithoutDetails = CTXGiftCardDelivery.fulfilledAnswersWithoutDetails(
                        after: fulfilledAnswersWithoutDetails,
                        isFulfilled: true
                    )

                    if CTXGiftCardDelivery.isUnavailable(
                        afterFulfilledAnswersWithoutDetails: fulfilledAnswersWithoutDetails
                    ) {
                        await MainActor.run {
                            self.uiState.loadingError = DashSpendError.customError(
                                String(localized: "Gift card details are unavailable. Please contact support.",
                                    comment: "DashSpend › Gift card details: error message when the provider sent no card details for the order.")
                            )
                            self.uiState.canRetryLoading = true
                        }
                        stopTicker()
                    }
                }

            case "rejected":
                endOrder(message: String(localized: "Gift card purchase was rejected",
                    comment: "DashSpend › Gift card details: message shown when the gift card provider rejected the order."))

            case "expired":
                endOrder(message: String(localized: "Gift card order expired. Please contact support.",
                    comment: "DashSpend › Gift card details: message shown when the gift card order expired before it was paid."))

            default:
                fulfilledAnswersWithoutDetails = CTXGiftCardDelivery.fulfilledAnswersWithoutDetails(
                    after: fulfilledAnswersWithoutDetails,
                    isFulfilled: false
                )
            }
        } catch {
            errorStreak += 1
            // Read before the give-up path: `stopTicker` resets the streak, so logging it
            // afterwards reported the last failure as attempt 0.
            let attempt = errorStreak
            if errorStreak >= maxErrorStreak {
                await MainActor.run {
                    self.uiState.loadingError = error
                    self.uiState.canRetryLoading = true
                }
                stopTicker()
            } else {
                pollInterval = min(pollInterval * 2, maxPollInterval)
            }
            logger.warning("DashSpend: Failed to fetch gift card info (attempt \(attempt)): \(error)")
        }
    }

    func fetchPiggyCardsGiftCardInfo() async {
        guard let txId, let giftCard = await giftCardsDAO.get(byTxId: txId),
              let note = giftCard.note else {
            stopTicker()
            return
        }
        guard piggyCardsRepository.isUserSignedIn else {
            DWLogger.log("DashSpend: Stopped polling PiggyCards gift card - user is not signed in to PiggyCards")
            stopTicker()
            return
        }

        let metadata = decodeOrderMetadata(from: note)

        do {
            DWLogger.log("DashSpend: Calling PiggyCards API - OrderId: \(metadata.orderId)")
            let orderStatus = try await piggyCardsRepository.getOrderStatus(orderId: metadata.orderId)
            noteSuccessfulPoll()

            DWLogger.log("DashSpend: PiggyCards order status: \(Self.loggablePiggyCardsStatus(orderStatus.data.status)), "
                + "cards: \(orderStatus.data.cards.count)")

            switch orderStatus.data.status.lowercased() {
            case "complete", "completed":
                let payload = await buildPayloadEntries(
                    cards: orderStatus.data.cards,
                    fallbackFormattedPrice: uiState.formattedPrice,
                    expectedAmounts: metadata.cardAmounts
                )

                guard !payload.isEmpty else {
                    endOrder(message: String(
                        localized: "Gift card details are unavailable. Please contact support.",
                        comment: "DashSpend › Gift card details: error message when the provider sent no card details for the order."
                    ))
                    return
                }

                let completedMetadata = GiftCardOrderMetadata(
                    orderId: metadata.orderId,
                    cardAmounts: metadata.cardAmounts,
                    cards: payload
                )
                let serializedNote = encodeOrderMetadata(completedMetadata) ?? note
                let firstEntry = payload.first

                let updatedCard = GiftCard(
                    txId: giftCard.txId,
                    merchantName: giftCard.merchantName,
                    merchantUrl: giftCard.merchantUrl,
                    price: giftCard.price,
                    number: firstEntry?.cardNumber,
                    pin: firstEntry?.cardPin,
                    barcodeValue: firstEntry?.barcodeValue,
                    barcodeFormat: firstEntry?.barcodeFormat,
                    note: serializedNote,
                    provider: giftCard.provider,
                    redeemUrlChallenge: giftCard.redeemUrlChallenge
                )

                await giftCardsDAO.update(dto: updatedCard)
                stopTicker()

            case "rejected":
                endOrder(message: String(localized: "Gift card purchase was rejected",
                    comment: "DashSpend › Gift card details: message shown when the gift card provider rejected the order."))

            case "cancelled":
                endOrder(message: String(localized: "Gift card order was cancelled",
                    comment: "DashSpend › Gift card details: message shown when the gift card order was cancelled."))

            case "failed":
                endOrder(message: String(localized: "Gift card order failed. Please contact support.",
                    comment: "DashSpend › Gift card details: message shown when the gift card provider could not complete the order."))

            default:
                break
            }
        } catch {
            errorStreak += 1
            let attempt = errorStreak
            if errorStreak >= maxErrorStreak {
                await MainActor.run {
                    self.uiState.loadingError = error
                    self.uiState.canRetryLoading = true
                }
                stopTicker()
            } else {
                pollInterval = min(pollInterval * 2, maxPollInterval)
            }
            logger.warning("DashSpend: Failed to fetch PiggyCards order status (attempt \(attempt)): \(error)")
        }
    }

    private func buildPayloadEntries(
        cards: [PiggyCardsOrderGiftCard],
        fallbackFormattedPrice: String,
        expectedAmounts: [String]?
    ) async -> [GiftCardPayloadEntry] {
        var entries: [GiftCardPayloadEntry] = []

        for (index, card) in cards.enumerated() {
            let formattedPrice = formattedPriceForCard(
                amountString: expectedAmounts?[safe: index],
                fallbackFormattedPrice: fallbackFormattedPrice
            )

            if let claimCode = card.claimCode, !claimCode.isEmpty {
                let cleanCode = claimCode.replacingOccurrences(of: " ", with: "")
                    .replacingOccurrences(of: "-", with: "")

                var barcodeValue = cleanCode
                var barcodeFormat = BarcodeFormat.code128.rawValue
                var barcodeSource = "card number"

                if let barcodeLink = card.barcodeLink, !barcodeLink.isEmpty {
                    if let parsed = Self.parseBarcodePayload(from: barcodeLink) {
                        barcodeValue = parsed.value
                        barcodeFormat = parsed.format
                        barcodeSource = "link"
                    } else if let result = await BarcodeScanner.downloadAndScan(from: barcodeLink) {
                        // What the image encodes is the value to encode again, separators included.
                        barcodeValue = result.value
                        barcodeFormat = result.format.rawValue
                        barcodeSource = "image"
                    }
                }

                entries.append(
                    GiftCardPayloadEntry(
                        formattedPrice: formattedPrice,
                        cardNumber: claimCode,
                        cardPin: card.claimPin,
                        redeemUrlChallenge: nil,
                        barcodeValue: barcodeValue,
                        barcodeFormat: barcodeFormat,
                        isClaimLink: false
                    )
                )
                DWLogger.log("DashSpend: PiggyCards barcode source: \(barcodeSource), format: \(barcodeFormat)")
            } else if let claimLink = card.claimLink, !claimLink.isEmpty {
                entries.append(
                    GiftCardPayloadEntry(
                        formattedPrice: formattedPrice,
                        cardNumber: claimLink,
                        cardPin: nil,
                        redeemUrlChallenge: nil,
                        barcodeValue: nil,
                        barcodeFormat: nil,
                        isClaimLink: true
                    )
                )
            }
        }

        return entries
    }

    private func decodeOrderMetadata(from note: String) -> GiftCardOrderMetadata {
        guard let data = note.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(GiftCardOrderMetadata.self, from: data) else {
            return GiftCardOrderMetadata(orderId: note, cardAmounts: nil, cards: nil)
        }

        return decoded
    }

    private func encodeOrderMetadata(_ metadata: GiftCardOrderMetadata) -> String? {
        guard let data = try? JSONEncoder().encode(metadata) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private func buildDisplayCards(from card: GiftCard, fallbackFormattedPrice: String) -> [GiftCardDetailsCardItem] {
        if let note = card.note, let payload = decodeOrderMetadata(from: note).cards, !payload.isEmpty {
            return payload.enumerated().map { index, entry in
                GiftCardDetailsCardItem(
                    id: "\(index)-\(entry.cardNumber ?? "")",
                    formattedPrice: entry.formattedPrice,
                    cardNumber: entry.cardNumber,
                    cardPin: entry.cardPin,
                    redeemUrlChallenge: entry.redeemUrlChallenge,
                    barcodeImage: imageFromBarcode(value: entry.barcodeValue, format: entry.barcodeFormat),
                    isClaimLink: entry.isClaimLink
                )
            }
        }

        if GiftCardDetailsCardItem.hasStoredDetails(number: card.number,
                                                    pin: card.pin,
                                                    barcodeValue: card.barcodeValue) {
            return [
                GiftCardDetailsCardItem.stored(
                    formattedPrice: fallbackFormattedPrice,
                    number: card.number,
                    pin: card.pin,
                    redeemUrlChallenge: card.redeemUrlChallenge,
                    barcodeImage: imageFromBarcode(value: card.barcodeValue, format: card.barcodeFormat)
                )
            ]
        }

        return []
    }

    private func formattedPriceForCard(amountString: String?, fallbackFormattedPrice: String) -> String {
        guard let amountString,
              let amount = Decimal(string: amountString) else {
            return fallbackFormattedPrice
        }

        return currencyFormatter.string(from: amount as NSDecimalNumber) ?? fallbackFormattedPrice
    }

    nonisolated static func parseBarcodePayload(from link: String) -> (value: String, format: String)? {
        guard let components = URLComponents(string: link),
              let queryItems = components.queryItems,
              !queryItems.isEmpty else { return nil }

        let loweredItems = queryItems.reduce(into: [String: String]()) { dict, item in
            guard let value = item.value, !value.isEmpty else { return }
            dict[item.name.lowercased()] = value
        }

        let valueKeys = ["text", "data", "code", "barcode"]
        guard let rawValue = valueKeys.compactMap({ loweredItems[$0] }).first, !rawValue.isEmpty else {
            return nil
        }

        // The provider's payload is encoded as delivered: a space or a hyphen in it can be part of
        // the value. Separators are stripped only from a card number used as the fallback barcode.
        return (rawValue, BarcodeFormat.named(inLinkParameters: loweredItems).rawValue)
    }


    private func loadExistingMetadata() {
        Task {
            if let txId, let metadata = txMetadataDAO.get(by: txId) {
                await self.loadIcon(metadata: metadata)
            }
        }
    }

    private func loadIcon(metadata: TransactionMetadata) async {
        if let customIconId = metadata.customIconId,
           let iconBitmap = await self.customIconDAO.getBitmap(id: customIconId) {
            guard let image = UIImage(data: iconBitmap.imageData) else {
                logger.warning("Failed to create image from data for tx icon: \(metadata.txHash.hexEncodedString(), privacy: .public)")
                return
            }

            self.uiState.merchantIcon = image
        }
    }

    /// Internal so tests can check which values draw nothing.
    func imageFromBarcode(value: String?, format: String?) -> UIImage? {
        guard let value = GiftCardDetailsCardItem.nonBlank(value) else { return nil }
        return QRCodeGenerator.barcodeImage(value: value, format: BarcodeFormat.normalized(format))
    }
}

private extension Array {
    subscript(safe index: Index) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}

extension GiftCardDetailsViewModel {
    private struct PreviewCallContext: CardsRelayCallContextSource {
        func current() -> CardsRelayCallContext { CardsRelayCallContext(walletId: nil, network: .testnet) }
    }

    static func previewBarcodeCard() -> GiftCardDetailsViewModel {
        let viewModel = GiftCardDetailsViewModel(purchase: .transaction(Data()), shouldLoadTransaction: false,
                                                 callContext: PreviewCallContext())
        viewModel.uiState = GiftCardDetailsUIState(
            merchantName: "Amazon",
            merchantUrl: "https://www.amazon.com",
            formattedPrice: "$75.00",
            cardNumber: "1234 5678 9012",
            cardPin: "7890",
            redeemUrlChallenge: nil,
            barcodeImage: UIImage(systemName: "barcode.viewfinder"),
            merchantIcon: UIImage(systemName: "cart.fill"),
            purchaseDate: Date(timeIntervalSince1970: 1_713_484_800),
            isLoadingCardDetails: false,
            loadingError: nil,
            transaction: nil,
            isClaimLink: false,
            hasBeenPollingForLongTime: false,
            provider: "CTX",
            cards: [
                GiftCardDetailsCardItem(
                    id: "preview-1",
                    formattedPrice: "$75.00",
                    cardNumber: "1234 5678 9012",
                    cardPin: "7890",
                    redeemUrlChallenge: nil,
                    barcodeImage: UIImage(systemName: "barcode.viewfinder"),
                    isClaimLink: false
                )
            ]
        )
        return viewModel
    }

    static func previewClaimLinkCard() -> GiftCardDetailsViewModel {
        let viewModel = GiftCardDetailsViewModel(purchase: .transaction(Data()), shouldLoadTransaction: false,
                                                 callContext: PreviewCallContext())
        viewModel.uiState = GiftCardDetailsUIState(
            merchantName: "Steam",
            merchantUrl: "https://store.steampowered.com",
            formattedPrice: "$50.00",
            cardNumber: "https://giftcards.example.com/claim/ABC123",
            cardPin: nil,
            redeemUrlChallenge: "ABC1-2345",
            barcodeImage: nil,
            merchantIcon: UIImage(systemName: "gamecontroller.fill"),
            purchaseDate: Date(timeIntervalSince1970: 1_713_571_200),
            isLoadingCardDetails: false,
            loadingError: nil,
            transaction: nil,
            isClaimLink: true,
            hasBeenPollingForLongTime: false,
            provider: "PiggyCards",
            cards: [
                GiftCardDetailsCardItem(
                    id: "preview-claim-1",
                    formattedPrice: "$50.00",
                    cardNumber: "https://giftcards.example.com/claim/ABC123",
                    cardPin: nil,
                    redeemUrlChallenge: "ABC1-2345",
                    barcodeImage: nil,
                    isClaimLink: true
                )
            ]
        )
        return viewModel
    }

    static func previewLoadingCard() -> GiftCardDetailsViewModel {
        let viewModel = GiftCardDetailsViewModel(purchase: .transaction(Data()), shouldLoadTransaction: false,
                                                 callContext: PreviewCallContext())
        viewModel.uiState = GiftCardDetailsUIState(
            merchantName: "Target",
            merchantUrl: "https://www.target.com",
            formattedPrice: "$100.00",
            cardNumber: nil,
            cardPin: nil,
            redeemUrlChallenge: nil,
            barcodeImage: nil,
            merchantIcon: UIImage(systemName: "bag.fill"),
            purchaseDate: Date(timeIntervalSince1970: 1_713_657_600),
            isLoadingCardDetails: true,
            loadingError: nil,
            transaction: nil,
            isClaimLink: false,
            hasBeenPollingForLongTime: true,
            provider: "CTX",
            cards: []
        )
        return viewModel
    }

    static func previewOnItsWayCard() -> GiftCardDetailsViewModel {
        let viewModel = GiftCardDetailsViewModel(purchase: .transaction(Data()), shouldLoadTransaction: false,
                                                 callContext: PreviewCallContext())
        viewModel.uiState = GiftCardDetailsUIState(
            merchantName: "Mock Number",
            formattedPrice: "$25.00",
            merchantIcon: UIImage(systemName: "cart.fill"),
            purchaseDate: Date(timeIntervalSince1970: 1_713_657_600),
            provider: "CardsRelay",
            isOnItsWay: true
        )
        return viewModel
    }

    static func previewCardsRelayCard(_ state: CardsRelayCardState) -> GiftCardDetailsViewModel {
        let viewModel = previewOnItsWayCard()
        viewModel.uiState.isOnItsWay = false
        viewModel.uiState.cardsRelay = state
        return viewModel
    }

    static func previewShieldedCard(_ state: CardsRelayCardState) -> GiftCardDetailsViewModel {
        let viewModel = GiftCardDetailsViewModel(purchase: .shieldedOrder("ord_preview"),
                                                 callContext: PreviewCallContext())
        viewModel.uiState.cardsRelay = state
        viewModel.uiState.isOnItsWay = state.cards.isEmpty
        if let shielded = state.shielded { viewModel.show(shielded) }
        return viewModel
    }

    static func previewMultipleCards() -> GiftCardDetailsViewModel {
        let viewModel = GiftCardDetailsViewModel(purchase: .transaction(Data()), shouldLoadTransaction: false,
                                                 callContext: PreviewCallContext())
        viewModel.uiState = GiftCardDetailsUIState(
            merchantName: "Amazon",
            merchantUrl: "https://www.amazon.com",
            formattedPrice: "$125.00",
            cardNumber: "1111 2222 3333",
            cardPin: "1234",
            redeemUrlChallenge: nil,
            barcodeImage: UIImage(systemName: "barcode.viewfinder"),
            merchantIcon: UIImage(systemName: "cart.fill"),
            purchaseDate: Date(timeIntervalSince1970: 1_713_484_800),
            isLoadingCardDetails: false,
            loadingError: nil,
            transaction: nil,
            isClaimLink: false,
            hasBeenPollingForLongTime: false,
            provider: "PiggyCards",
            cards: [
                GiftCardDetailsCardItem(
                    id: "preview-multi-1",
                    formattedPrice: "$25.00",
                    cardNumber: "1111 2222 3333",
                    cardPin: "1234",
                    redeemUrlChallenge: nil,
                    barcodeImage: UIImage(systemName: "barcode.viewfinder"),
                    isClaimLink: false
                ),
                GiftCardDetailsCardItem(
                    id: "preview-multi-2",
                    formattedPrice: "$100.00",
                    cardNumber: "4444 5555 6666",
                    cardPin: "9876",
                    redeemUrlChallenge: nil,
                    barcodeImage: UIImage(systemName: "barcode.viewfinder"),
                    isClaimLink: false
                )
            ]
        )
        return viewModel
    }
}
