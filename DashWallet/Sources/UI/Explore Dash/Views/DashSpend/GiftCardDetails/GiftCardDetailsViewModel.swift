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
    var provider: String? = nil
    var cards: [GiftCardDetailsCardItem] = []
    /// A CardsRelay purchase with no card yet: the sheet says that it is on its way and asks no provider for it.
    var isOnItsWay: Bool = false
    /// The order state and the card of a CardsRelay purchase; `nil` for the other providers.
    var cardsRelay: CardsRelayCardState?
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
    private let makeCardsRelayScreen: (Data, CardsRelayCallContext) -> CardsRelayCardScreen
    /// Read when the card screen opens, before anything is loaded.
    private let openedUnder: CardsRelayCallContext
    private var isCardViewShown = false
    /// Kept here too: an event before the CardsRelay branch exists is told to it when it is made.
    private let appIsActive: () -> Bool
    private var isAppActive: Bool
    /// Counts the times the card view was shown, so an answer meant for an earlier visit is told from this one.
    private var cardViewVisits = 0
    /// The card value in USD, for the support draft.
    private var purchaseAmount: Decimal = 0

    let txId: Data
    @Published private(set) var uiState = GiftCardDetailsUIState()

    private let currencyFormatter: NumberFormatter = {
        let formatter = NumberFormatter()
        formatter.numberStyle = .currency
        formatter.currencyCode = "USD"
        return formatter
    }()

    init(txId: Data, shouldLoadTransaction: Bool = true, giftCardsDAO: GiftCardsDAO = GiftCardsDAOImpl.shared,
         cardsRelayScreen: ((Data, CardsRelayCallContext) -> CardsRelayCardScreen)? = nil,
         callContext: CardsRelayCallContextSource = LiveCardsRelayCallContextSource(),
         appIsActive: @escaping () -> Bool = { UIApplication.shared.applicationState == .active }) {
        self.txId = txId
        openedUnder = callContext.current()
        self.appIsActive = appIsActive
        isAppActive = appIsActive()
        makeCardsRelayScreen = cardsRelayScreen ?? {
            DashSpendRepositoryFactory.shared.cardsRelayCardScreen(payment: $0, openedUnder: $1)
        }
        self.giftCardsDAO = giftCardsDAO
        mayWaitForTransaction = shouldLoadTransaction
        if shouldLoadTransaction {
            loadTransaction()
        }
    }

    func startObserving() {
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

    private func observeCardsRelay() {
        guard cardsRelay == nil else { return }
        let screen = makeCardsRelayScreen(txId, openedUnder)
        cardsRelay = screen
        cardsRelayUpdates = screen.$state.sink { [weak self] state in
            guard let self else { return }
            uiState.cardsRelay = state
            if !state.cards.isEmpty { uiState.isOnItsWay = false }
        }
        screen.setAppActive(isAppActive)
        if isCardViewShown { screen.appear() }
    }

    func stopObserving() {
        cancellableBag.removeAll()
        stopTicker()
    }

    /// - Parameter attempts: how often to look, a second apart: a payment that has just gone out may not be stored yet.
    private func loadTransaction(attempts: Int = 1) {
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
        guard let card = await giftCardsDAO.get(byTxId: txId) else { return }

        purchaseAmount = card.price
        let formattedPrice = currencyFormatter.string(from: card.price as NSDecimalNumber) ?? "$0.00"
        let displayCards = buildDisplayCards(from: card, fallbackFormattedPrice: formattedPrice)
        let isClaimLink = displayCards.first?.isClaimLink ?? (card.number?.starts(with: "http") ?? false)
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
        guard card.note != nil else { return false }

        switch GiftCardSource(card.provider) {
        case .cardsRelay:
            return false // `CardsRelayCardScreen` reads it
        case .piggyCards:
            if let note = card.note, decodeOrderMetadata(from: note).cards?.isEmpty == false {
                return false
            }
            return !hasDisplayCards
        case .ctx:
            return card.number == nil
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
        errorStreak = 0
        pollInterval = basePollInterval
    }

    private func fetchGiftCardInfo() async {
        guard let giftCard = await giftCardsDAO.get(byTxId: txId),
              giftCard.note != nil, GiftCardSource(giftCard.provider) != .cardsRelay else {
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
        guard let giftCard = await giftCardsDAO.get(byTxId: txId) else {
            stopTicker()
            return
        }
        guard ctxSpendRepository.isUserSignedIn else {
            DWLogger.log("DashSpend: Stopped polling CTX gift card - user is not signed in to CTX")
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
                + "barcodeUrl: \(response.barcodeUrl?.isEmpty == false)")

            switch response.status.lowercased() {
            case "fulfilled":
                if let cardNumber = response.cardNumber, !cardNumber.isEmpty {
                    await giftCardsDAO.updateCardDetails(
                        txId: txId,
                        number: cardNumber,
                        pin: response.cardPin
                    )

                    if !cardNumber.isEmpty {
                        let cleanNumber = cardNumber.replacingOccurrences(of: " ", with: "")
                            .replacingOccurrences(of: "-", with: "")
                        await giftCardsDAO.updateBarcode(
                            txId: txId,
                            value: cleanNumber,
                            format: "CODE128"
                        )
                    }
                    stopTicker()
                    DWLogger.log("DashSpend: Gift card details fetched successfully")
                } else if let redeemUrl = response.redeemUrl, !redeemUrl.isEmpty {
                    await giftCardsDAO.updateRedeemUrl(
                        txId: txId,
                        url: redeemUrl,
                        challenge: response.redeemUrlChallenge
                    )
                    stopTicker()
                    DWLogger.log("DashSpend: Gift card redeem URL fetched successfully")
                }

            case "rejected":
                endOrder(message: String(localized: "Gift card purchase was rejected", comment: ""))

            case "expired":
                endOrder(message: String(localized: "Gift card order expired. Please contact support.", comment: "DashSpend"))

            default:
                break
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
        guard let giftCard = await giftCardsDAO.get(byTxId: txId),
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
                        comment: ""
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
                endOrder(message: String(localized: "Gift card purchase was rejected", comment: ""))

            case "cancelled":
                endOrder(message: String(localized: "Gift card order was cancelled", comment: "DashSpend"))

            case "failed":
                endOrder(message: String(localized: "Gift card order failed. Please contact support.", comment: "DashSpend"))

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
                var barcodeFormat = "CODE_128"

                if let barcodeLink = card.barcodeLink, !barcodeLink.isEmpty {
                    if let parsed = parseBarcodePayload(from: barcodeLink) {
                        barcodeValue = parsed.value
                        barcodeFormat = parsed.format
                    } else if let result = await BarcodeScanner.downloadAndScan(from: barcodeLink) {
                        barcodeValue = result.value.replacingOccurrences(of: " ", with: "")
                            .replacingOccurrences(of: "-", with: "")
                        barcodeFormat = result.format.rawValue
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

        if card.number != nil || card.pin != nil || card.barcodeValue != nil {
            return [
                GiftCardDetailsCardItem(
                    id: "legacy-0",
                    formattedPrice: fallbackFormattedPrice,
                    cardNumber: card.number,
                    cardPin: card.pin,
                    redeemUrlChallenge: card.redeemUrlChallenge,
                    barcodeImage: imageFromBarcode(value: card.barcodeValue, format: card.barcodeFormat),
                    isClaimLink: card.number?.starts(with: "http") ?? false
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

    private func parseBarcodePayload(from link: String) -> (value: String, format: String)? {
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

        let formatCandidate = loweredItems["format"] ?? loweredItems["type"] ?? loweredItems["symbology"]
        let normalizedValue = rawValue
            .replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: "-", with: "")
        return (normalizedValue, normalizeBarcodeFormat(formatCandidate))
    }

    private func normalizeBarcodeFormat(_ rawFormat: String?) -> String {
        let normalized = (rawFormat ?? "CODE_128")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .uppercased()
            .replacingOccurrences(of: "-", with: "_")

        switch normalized {
        case "CODE128", "CODE_128": return "CODE_128"
        case "QRCODE", "QR_CODE", "QR": return "QR_CODE"
        case "PDF417", "PDF_417": return "PDF_417"
        case "AZTEC", "AZTEC_CODE": return "AZTEC"
        case "DATAMATRIX", "DATA_MATRIX": return "DATA_MATRIX"
        default: return "CODE_128"
        }
    }

    private func loadExistingMetadata() {
        Task {
            if let metadata = txMetadataDAO.get(by: txId) {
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

    private func imageFromBarcode(value: String?, format: String?) -> UIImage? {
        guard let value, !value.isEmpty else { return nil }
        let normalizedFormat = normalizeBarcodeFormat(format)

        let filterName: String
        let transform: CGAffineTransform
        switch normalizedFormat {
        case "QR_CODE":
            filterName = "CIQRCodeGenerator"
            transform = CGAffineTransform(scaleX: 6.0, y: 6.0)
        case "PDF_417":
            filterName = "CIPDF417BarcodeGenerator"
            transform = CGAffineTransform(scaleX: 3.0, y: 3.0)
        case "AZTEC":
            filterName = "CIAztecCodeGenerator"
            transform = CGAffineTransform(scaleX: 6.0, y: 6.0)
        case "DATA_MATRIX":
            filterName = "CIDataMatrixCodeGenerator"
            transform = CGAffineTransform(scaleX: 8.0, y: 8.0)
        default:
            filterName = "CICode128BarcodeGenerator"
            transform = CGAffineTransform(scaleX: 3.0, y: 5.0)
        }

        guard let filter = CIFilter(name: filterName) else { return nil }
        filter.setValue(value.data(using: .utf8), forKey: "inputMessage")
        if normalizedFormat == "QR_CODE" {
            filter.setValue("M", forKey: "inputCorrectionLevel")
        }

        guard let outputImage = filter.outputImage else { return nil }
        let transformedImage = outputImage.transformed(by: transform)
        let context = CIContext()
        guard let cgImage = context.createCGImage(transformedImage, from: transformedImage.extent) else { return nil }

        return UIImage(cgImage: cgImage)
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
        let viewModel = GiftCardDetailsViewModel(txId: Data(), shouldLoadTransaction: false,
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
        let viewModel = GiftCardDetailsViewModel(txId: Data(), shouldLoadTransaction: false,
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
        let viewModel = GiftCardDetailsViewModel(txId: Data(), shouldLoadTransaction: false,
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
        let viewModel = GiftCardDetailsViewModel(txId: Data(), shouldLoadTransaction: false,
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

    static func previewMultipleCards() -> GiftCardDetailsViewModel {
        let viewModel = GiftCardDetailsViewModel(txId: Data(), shouldLoadTransaction: false,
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
