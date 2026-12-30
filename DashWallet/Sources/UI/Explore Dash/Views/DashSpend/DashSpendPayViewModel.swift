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
#if canImport(UIKit)
import UIKit
#endif

private let logger = AppLogger(category: "dash-spend-pay-view-model")

private struct GiftCardOrderMetadata: Codable {
    let orderId: String
    let cardAmounts: [String]?
}

/// What the Confirm sheet showed, captured when Pay is tapped. The purchase uses these
/// values, not the view model's current state, which a merchant refresh can change while the
/// sheet is open.
struct GiftCardPurchaseSnapshot: Equatable {
    /// The card value.
    let price: Decimal
    /// The currency `price` is in: the card's.
    let currency: String
    /// The discount fraction.
    let discount: Decimal
    /// Cards per denomination for a multi-card order; empty for a single card.
    let quantities: [Decimal: Int]
    /// The price the buyer pays, in fiat and in Dash at the wallet's rate.
    let approval: GiftCardPaymentGuard.Approval
    /// The card as CardsRelay is asked for it; `nil` for the other providers.
    var cardsRelayCard: CardsRelayPurchase.Card?
}

/// Where the live CardsRelay merchant details stand. It is kept apart from `error`, which the wallet checks rewrite on
/// every edit, so only a successful read can turn Pay on; the one exception is `kept`.
enum CardsRelayLoadState {
    /// A read is in flight; `previous` is the offer of the last successful read, if any.
    case loading(previous: CardsRelayOffer?)
    /// The read answered, or there was no card id to read. The offer says whether the card can be ordered.
    case loaded(CardsRelayOffer)
    /// The read failed.
    case failed(CardsRelayErrorKind)
    /// A read after a purchase failed: the form and the choice of the last offer stay on screen. Pay is off, except to
    /// repeat the card whose order is unknown while this offer still has its amount.
    case kept(CardsRelayOffer)
}

/// What the CardsRelay body of the Enter amount screen says instead of the denomination list and the keyboard, while
/// the card cannot be chosen from.
/// A CardsRelay outcome for VoiceOver: its message and the count of announcements so far.
struct CardsRelayAnnouncement: Equatable {
    let message: String
    let sequence: Int
}

enum CardsRelayNotice: Equatable {
    /// The live merchant details have not answered yet.
    case loading
    /// The read failed, first or on a re-read.
    case couldNotLoad
    /// The card cannot be ordered now, or the answer is unusable.
    case unavailable
    /// A fixed card with no denomination in stock.
    case soldOut

    /// The text the screen shows for this notice.
    var message: String {
        switch self {
        case .loading:
            return String(localized: "Loading gift card options...",
                          comment: "DashSpend › Buy gift card screen: text shown while the store's gift card amounts load.")
        case .couldNotLoad:
            return String(localized: "Unable to load merchant details. Please try again.",
                          comment: "DashSpend › Buy gift card screen: error message when the store's gift card options could not be loaded.")
        case .unavailable:
            return DashSpendError.merchantUnavailable.errorDescription ?? ""
        case .soldOut:
            return String(
                localized: "This gift card is sold out. Please try again later or choose a different merchant.",
                comment: "DashSpend › Buy gift card screen: error shown when every amount of the gift card is sold out.")
        }
    }

    /// The notice a loaded offer gives; nil when the card can be ordered.
    fileprivate init?(outcome: CardsRelayOffer.Outcome) {
        switch outcome {
        case .orderableFixed, .orderableRange: return nil
        case .unavailable, .unsupported: self = .unavailable
        case .soldOut: self = .soldOut
        }
    }
}

/// Decides when VoiceOver hears a CardsRelay outcome: at once while nothing covers the form, or, when it arrived under
/// a sheet or a dialog, once after the last of them closes, if the screen shows an outcome by then.
struct CardsRelayOutcomeSpeech {
    private var isOwed = false

    /// What to say when `announcement` arrives; nil for nothing. `notice` is the one on screen.
    mutating func arrived(_ announcement: CardsRelayAnnouncement, notice: CardsRelayNotice?,
                          isCovered: Bool) -> String? {
        isOwed = isCovered
        guard !isCovered, announcement.message == notice?.message else { return nil }
        return announcement.message
    }

    /// What to say when the last cover has closed; nil for nothing. An outcome that is gone by then is not said.
    mutating func uncovered(notice: CardsRelayNotice?) -> String? {
        guard isOwed else { return nil }
        isOwed = false
        switch notice {
        case .couldNotLoad?, .unavailable?, .soldOut?: return notice?.message
        case .loading?, nil: return nil
        }
    }
}

/// The purchase sheet's content.
enum GiftCardPurchaseSheet: Equatable {
    /// The buyer is reading the price.
    case confirm(GiftCardPurchaseSnapshot)
    /// The buyer confirmed; the provider has not answered yet.
    case waitingForProvider(GiftCardPurchaseSnapshot)
    /// The provider asks for more Dash than the buyer confirmed.
    case priceUpdated(GiftCardPaymentGuard.PriceChange)
}

@MainActor
class DashSpendPayViewModel: NSObject, ObservableObject, NetworkReachabilityHandling {
    private var cancellableBag = Set<AnyCancellable>()
    /// Starts a CardsRelay read when the app returns to the foreground; `unsubscribeFromAll()` clears it.
    private var foregroundObserver: AnyCancellable?
    private let provider: GiftCardProvider
    var denominationIconName: String { provider.denominationIconName }
    private let dependencies: Dependencies
    private let exchangeRate: (String) -> GiftCardPaymentGuard.ExchangeRate
    private let ratesAreFetching: () -> Bool
    private var reconnectRetries: Task<Void, Never>?
    private var isReconnectRetryPending = false
    private let now: () -> Date

    /// What a purchase goes through: the provider repositories, the send service and the
    /// stores the purchase is written to.
    struct Dependencies {
        var ctx: any CTXGiftCardOrdering
        #if PIGGYCARDS_ENABLED
        var piggyCards: any PiggyCardsGiftCardOrdering
        #endif
        var cardsRelay: any GiftCardProviderSession
        var cardsRelayCatalogue: any CardsRelayCatalogueReading
        var payments: any GiftCardPaying
        var purchases: any GiftCardPurchaseRecording
        /// Makes the CardsRelay purchase of one screen; called when the first Confirm sheet opens for CardsRelay.
        var makeCardsRelayPurchase: @MainActor () -> CardsRelayPurchase
        /// The email the wallet user signed in to CardsRelay with; `nil` when it is not known.
        var cardsRelayEmail: @MainActor () -> String? = { nil }
        /// Opens a link in another app; `false` when no app can.
        var openURL: @MainActor (URL) async -> Bool = { await UIApplication.shared.open($0) }
        /// Why the wallet cannot start sending this many duffs now; `nil` when it can. Asked before a CTX or
        /// PiggyCards order is created. `live()` passes the wallet's check; the default refuses nothing.
        var walletRefusal: @MainActor (UInt64) -> SendAmountError? = { _ in nil }

        /// The app's shared repositories, a send service of its own and the app's stores.
        @MainActor
        static func live() -> Dependencies {
            #if PIGGYCARDS_ENABLED
            return Dependencies(ctx: CTXSpendRepository.shared, piggyCards: PiggyCardsRepository.shared,
                                cardsRelay: DashSpendRepositoryFactory.shared.cardsRelayRepository,
                                cardsRelayCatalogue: DashSpendRepositoryFactory.shared.cardsRelayAPI,
                                payments: SendCoinsService(), purchases: GiftCardPurchaseStore(),
                                makeCardsRelayPurchase: DashSpendRepositoryFactory.shared.makeCardsRelayPurchase,
                                cardsRelayEmail: { DashSpendRepositoryFactory.shared.cardsRelayRepository.signInEmail },
                                walletRefusal: { DashSpendPayViewModel.walletRefusal(sending: $0) })
            #else
            return Dependencies(ctx: CTXSpendRepository.shared,
                                cardsRelay: DashSpendRepositoryFactory.shared.cardsRelayRepository,
                                cardsRelayCatalogue: DashSpendRepositoryFactory.shared.cardsRelayAPI,
                                payments: SendCoinsService(), purchases: GiftCardPurchaseStore(),
                                makeCardsRelayPurchase: DashSpendRepositoryFactory.shared.makeCardsRelayPurchase,
                                cardsRelayEmail: { DashSpendRepositoryFactory.shared.cardsRelayRepository.signInEmail },
                                walletRefusal: { DashSpendPayViewModel.walletRefusal(sending: $0) })
            #endif
        }
    }

    /// The sign-in state of the provider this screen buys from.
    private var session: any GiftCardProviderSession {
        switch provider {
        case .ctx:
            return dependencies.ctx
        #if PIGGYCARDS_ENABLED
        case .piggyCards:
            return dependencies.piggyCards
        #endif
        case .cardsRelay:
            return dependencies.cardsRelay
        }
    }

    // Network monitoring properties
    var networkStatusDidChange: ((NetworkStatus) -> ())?
    var reachabilityObserver: Any!

    private var merchantId: String = ""
    private var merchantUrl: String? = nil
    private(set) var sourceId: String?
    private let providerConfiguredIsFixed: Bool?
    private(set) var amount: Decimal = 0 {
        didSet {
            // While the purchase runs its amount stays held: the form can go back to it before the payment ends.
            if !isProcessingPayment, let held = heldAmount, held != amount { heldAmount = nil }
        }
    }
    /// The amount of the purchase that is running, or that paid while the form still holds it: its funds are not
    /// judged, as the payment lowers the balance (CTX may broadcast an unacknowledged payment later). Only that amount:
    /// another one on the form is judged. Dropped when the form holds another amount after the purchase, when the
    /// purchase paid nothing, or when Confirm is tapped again.
    private var heldAmount: Decimal?
    private(set) var savingsFraction: Decimal = 0.0
    @Published private(set) var isLoading = false
    @Published private(set) var isProcessingPayment = false
    /// The purchase sheet to show; nil when there is none.
    @Published private(set) var purchaseSheet: GiftCardPurchaseSheet?
    /// The seconds until Confirm turns on, less than 10 seconds after the last new CardsRelay order; `nil` when it is
    /// on, for a repeat of an unknown order too, and always for CTX and PiggyCards.
    @Published private(set) var confirmSecondsLeft: Int?
    private var orderWait: AnyCancellable?
    /// The CardsRelay purchase of this screen. It keeps an order whose placing is unknown for as long as the screen.
    private lazy var cardsRelayPurchase = dependencies.makeCardsRelayPurchase()
    /// Resumed with the buyer's answer to a price change.
    private var priceDecision: CheckedContinuation<Bool, Never>?
    /// Resumed once the purchase sheet has left the screen.
    private var sheetDismissal: CheckedContinuation<Void, Never>?
    /// The longest the purchase waits for the sheet to report that it left the screen.
    var sheetDismissalWait: TimeInterval = 1
    /// `true` from the screen's `unsubscribeFromAll()` until its next `subscribeToUpdates()`:
    /// no purchase sheet can be shown then, so nobody could answer a price change.
    private var isScreenGone = false
    /// The last definite (`.online` / `.offline`) network status `handleNetworkStatusChange` saw; nil until the first
    /// one after monitoring starts or stops. The one holder that tells a network return from a repeated `.online`.
    private var lastNetworkStatus: NetworkStatus?
    /// Set when the network came back (offline -> online) while a CardsRelay read was in flight; that read, if it then
    /// fails, is read again once. Cleared when a read starts and when the screen goes.
    private var networkReturnedDuringCardsRelayRead = false
    /// CardsRelay only; nil for the other providers. `.loading(previous: nil)` from init until the first read answers.
    @Published private(set) var cardsRelayLoadState: CardsRelayLoadState? {
        didSet {
            cardsRelayLoadChanges += 1
            announceCardsRelayOutcome(from: oldValue)
            followUnknownOrder()
        }
    }
    /// The last CardsRelay outcome for VoiceOver to announce, with a sequence that counts every announcement, so the
    /// same outcome twice in a row is announced twice. Nil until the first one.
    @Published private(set) var cardsRelayAnnouncement: CardsRelayAnnouncement?
    /// Counts changes of `cardsRelayLoadState`; the screen watches it to prune its cart when the offer changes.
    @Published private(set) var cardsRelayLoadChanges = 0
    /// Counts CardsRelay reads; only the answer of the latest read is applied. `unsubscribeFromAll()` bumps it too.
    private var cardsRelayGeneration = 0
    /// The offer of the last successful CardsRelay read; cleared when a read fails, unless the form is kept.
    private var lastCardsRelayOffer: CardsRelayOffer?
    /// A read asked for while a purchase ran; it starts when the purchase is over.
    private var rereadsAfterPurchase = false
    /// Whether a failed read leaves the form and the choice on screen (`.kept`): from the opening of the Confirm sheet
    /// until a read succeeds after it has left the screen, whatever closed it and whatever started the reads.
    private var keepsForm = false
    /// The Confirm sheet was opened and the screen has not reported it gone yet.
    private var isSheetOnScreen = false
    /// Waits for the end of the unknown order while the form is kept.
    private var unknownOrderEnd: Task<Void, Never>?
    /// The purchase closes the screen with the reason, so the sign-out must not close it a second time.
    private var endsWithSession = false
    @Published private(set) var isUserSignedIn = false

    /// Which load of the CTX merchant names the currency of its cards.
    @Published private var currencyLoads: CardCurrencyLoads
    /// Raised when the amount or the cards chosen on screen no longer apply: the screen
    /// drops its own selection.
    @Published private(set) var selectionResets = 0
    /// The currency of the purchase the sheet is about, set when the Confirm sheet opens.
    private(set) var purchaseCurrency = GiftCardCurrency.usd
    private var rateObserver: CurrencyExchangerObserver?
    /// Whether the screen re-judges the form when the wallet's rates change: only while it is subscribed, and only for
    /// a provider that sells in the card currency.
    var observesRates: Bool { rateObserver != nil }

    /// What the CTX merchant sells, from the answer that confirmed its currency.
    private var ctxTerms: CTXMerchantTerms?

    /// The currency of the cards: for CTX the one CTX confirmed, nil until it has and when
    /// it could not. Amounts are shown without a currency meanwhile. PiggyCards sells in USD.
    var cardCurrency: String? {
        switch provider {
        case .ctx:
            return currencyLoads.confirmed
        case .cardsRelay:
            return GiftCardCurrency.usd
        #if PIGGYCARDS_ENABLED
        case .piggyCards:
            return GiftCardCurrency.usd
        #endif
        }
    }

    var currencySymbol: String {
        cardCurrency.map { GiftCardCurrency.symbol(for: $0) } ?? ""
    }

    /// The decimals an amount typed on this screen can have.
    var amountFractionDigits: Int {
        guard ctxTerms?.wholeAmountsOnly != true else { return 0 }
        return cardCurrency.map { GiftCardCurrency.fractionDigits($0) } ?? 0
    }

    /// `true` when the merchant's currency could not be confirmed and loading it again may help.
    var canRetryMerchantLoad: Bool {
        Self.sellsInCardCurrency(provider) && currencyLoads.state == .unknown && !isLoading
    }

    func retryMerchantLoad() {
        Task { await updateMerchantInfo() }
    }

    private func fiat(_ amount: Decimal) -> String {
        cardCurrency.map { GiftCardCurrency.string(amount, currency: $0) } ?? GiftCardCurrency.number(amount)
    }

    /// A card value as a row of fixed cards shows it: a whole amount without decimals.
    func cardValueLabel(_ amount: Decimal) -> String {
        cardCurrency.map { GiftCardCurrency.string(amount, currency: $0, trimsWholeAmounts: true) }
            ?? GiftCardCurrency.number(amount)
    }

    /// `amount` as the amount field shows it, beside the currency symbol.
    func plainAmount(_ amount: Decimal) -> String {
        cardCurrency.map { GiftCardCurrency.plainString(amount, currency: $0) } ?? GiftCardCurrency.number(amount)
    }

    @Published var merchantTitle: String = ""
    @Published var merchantIconUrl: String = ""
    @Published var walletBalance: UInt64 = 0
    @Published var coinJoinBalance: UInt64 = 0
    @Published var minimumAmount: Decimal = 0
    @Published var maximumAmount: Decimal = 0
    @Published var error: Error? = nil
    @Published var isFixedDenomination: Bool = false
    @Published var denominations: [Decimal] = []
    /// Maps each denomination to its available inventory count
    @Published var denominationInventory: [Int: Int] = [:]
    /// Maps each denomination to its specific discount percentage (after service fee)
    private var denominationDiscounts: [Int: Decimal] = [:]
    @Published private var basketSavingsFraction: Decimal? = nil
    @Published var selectedDenomination: Int? = nil {
        didSet {
            if let denom = selectedDenomination {
                input = String(denom)
                // Update savingsFraction to use the discount specific to this denomination
                if let specificDiscount = denominationDiscounts[denom] {
                    savingsFraction = specificDiscount
                }
            } else {
                input = "0"
            }
        }
    }
    var displaySavingsFraction: Decimal {
        basketSavingsFraction ?? savingsFraction
    }

    func updateTotalAmount(_ total: Decimal, quantities: [Decimal: Int]? = nil) {
        amount = total
        closeConfirmationUnlessItShows(cart: quantities)
        basketSavingsFraction = basketDiscountFraction(from: quantities)
        refreshCardsRelaySavings()
        checkAmountForErrors()
    }

    @Published var input: String = "0" {
        didSet {
            let decimalSeparator = Locale.current.decimalSeparator ?? "."

            // Replace the initial "0" when entering a new digit
            if oldValue == "0" && input.count > 1 && input.first == "0" && String(input[input.index(after: input.startIndex)]) != decimalSeparator {
                input = String(input.dropFirst())
            }
            
            // No more decimals than the card currency has; none at all for one like JPY.
            if let decimalSeparatorCharacter = decimalSeparator.first,
               let decimalSeparatorIndex = input.firstIndex(of: decimalSeparatorCharacter) {
                let decimalPart = input[input.index(after: decimalSeparatorIndex)...]
                if amountFractionDigits == 0 || decimalPart.count > amountFractionDigits {
                    input = oldValue
                }
            }
            
            if input.isEmpty {
                input = "0"
            }
            
            amount = typedAmount
            refreshCardsRelaySavings()
            closeConfirmationUnlessItShows(cart: nil)
            checkAmountForErrors()
        }
    }

    /// The amount typed in Single, or 0 when the input cannot be read. Every reader of the
    /// typed amount goes through this, so none of them falls back to a total from Multiple.
    ///
    /// Only the strict parser: `Decimal(string:)` reads the numeric prefix of malformed input
    /// ("12abc34" is 12).
    var typedAmount: Decimal {
        PastedAmountParser.parse(input, locale: .current)?.decimalValue ?? 0
    }

    /// Closes a confirmation that shows another amount or other cards than the screen now has.
    /// CTX only: CardsRelay and PiggyCards keep their sheet as before.
    private func closeConfirmationUnlessItShows(cart: [Decimal: Int]?) {
        guard Self.sellsInCardCurrency(provider), case .confirm(let shown) = purchaseSheet,
              !CTXGiftCardOrder.confirmationShows(price: shown.price, quantities: shown.quantities,
                                                  amount: amount, cart: cart) else { return }
        purchaseSheet = nil
    }

    func pasteFromClipboard() {
        #if canImport(UIKit)
        guard !locksAmount, let raw = UIPasteboard.general.string else { return }
        let locale = Locale.current
        guard let parsed = PastedAmountParser.parse(raw, locale: locale) else { return }
        let pastedValue = PastedAmountParser.editableString(from: parsed.decimalValue, locale: locale) ?? parsed.normalizedString
        input = pastedValue
        #endif
    }
    
    /// What the CardsRelay body shows instead of the list and the keyboard; nil when the list or input is shown, and
    /// for CTX and PiggyCards. A re-read in flight gives the notice its previous offer would give. While a purchase
    /// runs a failed read is no reason for anything: the next read waits for the purchase, so the screen is loading.
    var cardsRelayNotice: CardsRelayNotice? {
        let notice = Self.notice(for: cardsRelayLoadState)
        return notice == .couldNotLoad && isProcessingPayment ? .loading : notice
    }

    private static func notice(for state: CardsRelayLoadState?) -> CardsRelayNotice? {
        switch state {
        case nil: return nil
        case .loading(let previous)?:
            guard let previous else { return .loading }
            return CardsRelayNotice(outcome: previous.outcome)
        case .loaded(let offer)?, .kept(let offer)?: return CardsRelayNotice(outcome: offer.outcome)
        case .failed?: return .couldNotLoad
        }
    }

    /// Announces the notice the load state now shows when it is an outcome (could not load, unavailable, sold out)
    /// that replaces another notice, the loading message or the form; the loading message itself is not announced.
    /// Each load-state change is checked, so loading and an outcome set in one main-actor job still announce.
    private func announceCardsRelayOutcome(from oldState: CardsRelayLoadState?) {
        let notice = Self.notice(for: cardsRelayLoadState)
        guard notice != Self.notice(for: oldState) else { return }
        switch notice {
        case .couldNotLoad?, .unavailable?, .soldOut?:
            let sequence = (cardsRelayAnnouncement?.sequence ?? 0) + 1
            cardsRelayAnnouncement = CardsRelayAnnouncement(message: notice?.message ?? "", sequence: sequence)
        case .loading?, nil:
            return
        }
    }

    /// The cart the screen keeps once the latest offer is known: what the loaded offer still lets be chosen, all of it
    /// while a re-read with a known offer is in flight, and unchanged while no offer is loaded (a failed read, or a
    /// read in flight after one: the choice waits for the next loaded offer). A loaded offer that is not orderable
    /// empties it. CTX and PiggyCards: unchanged.
    func prunedCart(_ quantities: [Decimal: Int]) -> [Decimal: Int] {
        switch cardsRelayLoadState {
        case nil: return quantities
        case .loading(previous: _?)?, .loading(previous: nil)?, .failed?, .kept?: return quantities
        case .loaded(let offer)?: return cardsRelayNotice == nil ? offer.keepingChoosable(quantities) : [:]
        }
    }

    /// CardsRelay: returns the cart to keep once the latest offer is known (`prunedCart`). When that differs from
    /// `quantities`, sets the amount, savings and amount errors to the kept cart's total (the fixed-amount content
    /// is not mounted while a notice shows, so it cannot do it). CTX and PiggyCards: returns `quantities` and
    /// changes nothing.
    func applyPrunedCart(_ quantities: [Decimal: Int]) -> [Decimal: Int] {
        guard cardsRelayLoadState != nil else { return quantities }
        let kept = prunedCart(quantities)
        guard kept != quantities else { return quantities }
        let total = kept.reduce(Decimal(0)) { $0 + $1.key * Decimal($1.value) }
        updateTotalAmount(total, quantities: kept)
        return kept
    }

    /// The price the buyer pays for `amount`. CardsRelay: the loaded offer's price, nil until it is loaded or
    /// when the amount cannot be chosen. CTX and PiggyCards: `amount` less the savings on screen.
    var payablePrice: Decimal? { payablePrice(for: amount) }

    /// `payablePrice` for a face value `faceValue`, which `beginPurchase` passes as the total it was given.
    private func payablePrice(for faceValue: Decimal) -> Decimal? {
        switch provider {
        case .cardsRelay:
            switch cardsRelayLoadState {
            case .loaded(let offer)?, .kept(let offer)?, .loading(previous: let offer?)?:
                return offer.price(for: faceValue)
            case .loading(previous: nil)?, .failed?, nil: return nil
            }
        case .ctx:
            // What CTX charges: its rounding of the discount in the card currency. A premium is added as it is.
            guard let cardCurrency, displaySavingsFraction > 0 else { return faceValue * (1 - displaySavingsFraction) }
            return GiftCardCurrency.discounted(faceValue, by: displaySavingsFraction, currency: cardCurrency)
        #if PIGGYCARDS_ENABLED
        case .piggyCards:
            return faceValue * (1 - displaySavingsFraction)
        #endif
        }
    }

    /// Whether `savings` read as a premium on the cost line and the Confirm sheet: a negative CardsRelay saving. A
    /// negative CTX or PiggyCards saving reads as a negative discount, as before CardsRelay (AC-17).
    func readsAsPremium(_ savings: Decimal) -> Bool {
        switch provider {
        case .cardsRelay:
            return savings < 0
        case .ctx:
            return false
        #if PIGGYCARDS_ENABLED
        case .piggyCards:
            return false
        #endif
        }
    }

    /// The cost line: face value, `payablePrice` and the savings as a discount, or as a premium when
    /// `readsAsPremium` says so.
    var costMessage: String {
        let originalPrice = fiat(amount)
        let formattedPayablePrice = fiat(payablePrice ?? amount)

        let savingsPercent = displaySavingsFraction * 100
        let premium = readsAsPremium(displaySavingsFraction)
        let sign = savingsPercent < 0 && !premium ? "-" : ""
        let percentText = sign + PercentageFormatter.formatUpToTwoDecimals(percent: abs(savingsPercent))

        if premium {
            return String(
                localized: "You are buying a \(originalPrice) gift card for \(formattedPayablePrice) (\(percentText)% premium)",
                comment: "DashSpend › Buy gift card: First %@ = the card value (e.g. $50.00), second %@ = the price the user pays (e.g. $50.75), third %@ = the premium number.")
        }
        return String(localized: "You are buying a \(originalPrice) gift card for \(formattedPayablePrice) (\(percentText)% discount)",
            comment: "DashSpend › Buy gift card: First %@ = the card value (e.g. $50.00), second %@ = the discounted price (e.g. $45.00), third %@ = the discount number.")
    }
    /// Whether Pay can be tapped for the amount on screen: no wallet check refuses it, and for CardsRelay the amount
    /// can be chosen on the offer and the live details are loaded or Pay repeats an unknown order. CTX and PiggyCards
    /// also wait for their load.
    var canPay: Bool { canPay(for: amount) }

    /// The error on the form: the wallet checks' own, else why Pay is off over details that could not be read again.
    /// While a purchase runs Pay is off because of that, and the button shows it.
    var formError: (any Error)? {
        if let error { return error }
        guard case .kept? = cardsRelayLoadState, !canPay, !isProcessingPayment else { return nil }
        return DashSpendError.customError(CardsRelayNotice.couldNotLoad.message)
    }

    private func canPay(for price: Decimal) -> Bool {
        guard error == nil else { return false }
        switch provider {
        case .cardsRelay:
            switch cardsRelayLoadState {
            case .loaded(let offer)?:
                return offer.price(for: price) != nil
            case .kept(let offer)?:
                guard offer.price(for: price) != nil else { return false }
                return cardsRelayCard(price: price).map(cardsRelayPurchase.repeatsUnknownOrder) ?? false
            case .loading?, .failed?, nil:
                return false
            }
        case .ctx:
            return !isLoading
        #if PIGGYCARDS_ENABLED
        case .piggyCards:
            return !isLoading
        #endif
        }
    }

    /// Whether a price line can be shown at all: not over an error, and not before the
    /// card currency is confirmed. Every panel's own condition comes on top of this.
    var canShowCost: Bool { error == nil && cardCurrency != nil }

    var showCost: Bool {
        if !canShowCost { return false }

        // For fixed denominations, show cost when a valid denomination is selected
        if isFixedDenomination {
            return selectedDenomination != nil && selectedDenomination != 0
        }

        // For flexible amounts, show cost when within limits
        return amount >= minimumAmount && amount <= maximumAmount && hasValidLimits
    }

    /// Whether a panel shows the cost line. The fixed panel passes its `cart`: shown when the cart is not empty and
    /// there is no error. The single panels pass nil: `showCost`. CardsRelay on either also needs a `payablePrice`, so
    /// the line never falls back to the face value.
    func showsCostLine(cart: [Decimal: Int]?) -> Bool {
        let shown = cart.map { !$0.isEmpty && canShowCost } ?? showCost
        guard shown, formError == nil else { return false }
        switch provider {
        case .cardsRelay: return payablePrice != nil
        case .ctx: return true
        #if PIGGYCARDS_ENABLED
        case .piggyCards: return true
        #endif
        }
    }
    var showLimits: Bool { error == nil && !showCost && hasValidLimits }
    var hasValidLimits: Bool { minimumAmount > 0 || maximumAmount > 0 }
    var minimumLimitMessage: String { String(localized: "Min: \(fiat(minimumAmount))",
        comment: "Explore › DashSpend › gift card amount: the smallest amount the merchant accepts. Min: minimum. %@ = a fiat amount with currency sign (e.g. $5.00).") }
    var maximumLimitMessage: String { String(localized: "Max: \(fiat(maximumAmount))",
        comment: "Explore › DashSpend › gift card amount: the largest amount the merchant accepts. Max: maximum. %@ = a fiat amount with currency sign (e.g. $500.00).") }
    /// Always false: legacy DashSync mixing was removed with `CoinJoinService`
    /// (only the SDK sweep survives), so no mix is ever in progress here.
    var isMixing: Bool { false }

    /// The most cards one order may hold: one for CardsRelay and CTX, no cap for PiggyCards.
    /// A CTX order is one card: two cards of a fixed value were ordered as one card of the total.
    var cartTotalCap: Int? {
        switch provider {
        case .cardsRelay:
            return 1
        case .ctx:
            return 1
        #if PIGGYCARDS_ENABLED
        case .piggyCards:
            return nil
        #endif
        }
    }

    var supportsMultipleMode: Bool {
        #if PIGGYCARDS_ENABLED
        return provider == .piggyCards
        #else
        return false
        #endif
    }

    var maxOrderLimitMessage: String? {
        #if PIGGYCARDS_ENABLED
        if provider == .piggyCards {
            let formatted = fiat(PiggyCardsConstants.maxOrderAmount)
            return String(localized: "You can buy up to \(formatted) in gift cards per order",
                comment: "DashSpend › Buy gift card screen: note about the order limit of the PiggyCards provider. %@ = an amount with its currency (e.g. $2,500.00).")
        }
        #endif
        return nil
    }


    /// - Parameters:
    ///   - confirmedTerms: what CTX has already confirmed this merchant sells; `nil` when
    ///     its details are still to be loaded.
    ///   - ratesAreFetching: whether the wallet has no rates at all yet.
    ///   - exchangeRate: reads the wallet's rate for a currency and when it was retrieved. It
    ///     is read for the card currency when the Confirm sheet opens; the purchase uses
    ///     that value.
    ///   - now: the clock the rate's age is judged by, when the sheet opens and again on Confirm.
    ///   - dependencies: what a purchase goes through; `nil` for `Dependencies.live()`.
    init(merchant: ExplorePointOfUse, provider: GiftCardProvider = .ctx,
         confirmedTerms: CTXMerchantTerms? = nil,
         exchangeRate: @escaping (String) -> GiftCardPaymentGuard.ExchangeRate = DashSpendPayViewModel.walletExchangeRate,
         ratesAreFetching: @escaping () -> Bool = DashSpendPayViewModel.walletRatesAreFetching,
         now: @escaping () -> Date = { Date() },
         dependencies: Dependencies? = nil) {
        self.provider = provider
        self.dependencies = dependencies ?? .live()
        self.exchangeRate = exchangeRate
        self.ratesAreFetching = ratesAreFetching
        self.now = now
        let terms = Self.sellsInCardCurrency(provider) ? confirmedTerms : nil
        ctxTerms = terms
        currencyLoads = CardCurrencyLoads(confirmed: terms?.currency)

        merchantTitle = merchant.name
        merchantIconUrl = merchant.logoLocation ?? ""
        merchantUrl = merchant.website
        if let merchantId = merchant.merchant?.merchantId {
            self.merchantId = merchantId
        }

        // Get the sourceId and denomination type for the current provider from giftCardProviders
        var providerIsFixed: Bool? = nil  // Local variable to store denomination type
        var providerSavingsFraction = Decimal(merchant.merchant?.toSavingsFraction() ?? 0.0)

        // The same entry the details row shows for this provider.
        let providerEntry: ExplorePointOfUse.Merchant.GiftCardProviderInfo?
        switch provider {
        case .ctx:
            providerEntry = merchant.merchant?.entry(for: .ctx)
        #if PIGGYCARDS_ENABLED
        case .piggyCards:
            providerEntry = merchant.merchant?.entry(for: .piggyCards)
        #endif
        case .cardsRelay:
            // Only the kept entry's card id is read; nothing is seeded from the explore data, the live details are
            // the only source of CardsRelay's denominations, limits and savings.
            self.sourceId = merchant.merchant?.entry(for: .cardsRelay)?.sourceId
            providerSavingsFraction = 0
            providerEntry = nil
        }

        if let providerInfo = providerEntry {
            // Set sourceId
            self.sourceId = providerInfo.sourceId
            // Store provider-specific denomination type
            providerIsFixed = providerInfo.denominationsType == DenominationType.Fixed.rawValue
            // Update savings fraction from the provider-specific discount
            providerSavingsFraction = Decimal(providerInfo.savingsPercentage) / Decimal(10000)
        }

        // Store initial savingsFraction
        savingsFraction = providerSavingsFraction
        // Seed initial UI state from local merchant data while remote details are loading.
        if let merchantData = Self.exploreSeed(of: merchant.merchant, for: provider) {
            let localDenominations = merchantData.denominations
            let localDenominationType = merchantData.denominationsType

            if providerIsFixed == true {
                self.denominations = localDenominations.map { Decimal($0) }
            } else if DenominationType.isRange(localDenominationType), localDenominations.count >= 2 {
                self.minimumAmount = Decimal(localDenominations[0])
                self.maximumAmount = Decimal(localDenominations[1])
            }
        }
        self.providerConfiguredIsFixed = providerIsFixed
        self.cardsRelayLoadState = Self.initialLoadState(for: provider)

        super.init()

        // Set the denomination type after super.init()
        self.isFixedDenomination = providerIsFixed ?? false

        // Log debug info after super.init()

        // Set up network status change handler
        networkStatusDidChange = { [weak self] status in
            self?.handleNetworkStatusChange(status)
        }
    }
    
    /// The explore data that seeds the screen while the live details load; none for CardsRelay.
    private static func exploreSeed(of merchant: ExplorePointOfUse.Merchant?,
                                    for provider: GiftCardProvider) -> ExplorePointOfUse.Merchant? {
        switch provider {
        case .cardsRelay:
            return nil
        case .ctx:
            return merchant
        #if PIGGYCARDS_ENABLED
        case .piggyCards:
            return merchant
        #endif
        }
    }

    private static func initialLoadState(for provider: GiftCardProvider) -> CardsRelayLoadState? {
        switch provider {
        case .cardsRelay:
            return .loading(previous: nil)
        case .ctx:
            return nil
        #if PIGGYCARDS_ENABLED
        case .piggyCards:
            return nil
        #endif
        }
    }

    func subscribeToUpdates() {
        isScreenGone = false

        // Start network monitoring; the first status it reports is not a return.
        lastNetworkStatus = nil
        startNetworkMonitoring()
        
        // Source from SwiftDashSDKWalletState. After M6 retired DashSync's
        // SPV, DSWalletBalanceDidChange no longer fires. Function #5 follow-up.
        SwiftDashSDKWalletState.shared.$balance
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.refreshBalance() }
            .store(in: &cancellableBag)

        // Purchase stays disabled while `error` is set, so an amount refused
        // while funds were confirming must be re-checked when they land —
        // otherwise the user waits as told and nothing changes. Only a funds
        // verdict already on screen is re-checked: `checkAmountForErrors` ends
        // in `error = nil`, which would clear an error it does not own
        // (merchant details that failed to load), and with no error up the
        // balance drop that follows a successful purchase would flag the
        // amount just paid. Not during a resync either: the verdict would turn
        // into the syncing notice.
        SwiftDashSDKWalletState.shared.sendVerdictInputsPublisher
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self, !Self.isResyncingWallet, self.canRecheck(fundsVerdictOnly: true) else { return }
                self.checkAmountForErrors()
            }
            .store(in: &cancellableBag)

        // The syncing notice (set by an edit, a merchant load or a network
        // change during a resync) is cleared when the sync is done, and a
        // funds verdict skipped meanwhile is judged. A sync that finished while
        // this screen was not subscribed is caught by the check
        // `startNetworkMonitoring` makes on every subscription.
        NotificationCenter.default.publisher(for: .syncStateChangedNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self, SyncingActivityMonitor.shared.state == .syncDone,
                      self.canRecheck(fundsVerdictOnly: false)
                else { return }
                self.checkAmountForErrors()
            }
            .store(in: &cancellableBag)

        session.isUserSignedInPublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] isSignedIn in
                self?.isUserSignedIn = isSignedIn
            }
            .store(in: &cancellableBag)
        
        foregroundObserver = NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)
            .sink { [weak self] _ in self?.startCardsRelayReread() }
        stopObservingRates()
        if Self.sellsInCardCurrency(provider) {
            rateObserver = CurrencyExchanger.shared.addObserver { [weak self] _ in
                Task { @MainActor in self?.exchangeRatesDidChange() }
            }
        }

        self.refreshBalance()
        
        // Get updated merchant info from CTX API if user is signed in
        Task {
            await refreshLiveDetails()
        }
    }
    
    /// Opens the Confirm sheet for what `mode` buys: the typed amount in Single, the cart in
    /// Multiple. A cart left from Multiple is kept for a buyer who goes back to it, but Single
    /// never buys it.
    ///
    /// Throws what `beginPurchase(price:quantities:)` throws.
    func beginPurchase(mode: DashSpendMode, cart: [Decimal: Int]) throws {
        switch mode {
        case .single:
            // An input that cannot be read is 0, which `beginPurchase(price:)` refuses.
            let price = typedAmount
            // Keep `amount` in step before the sheet opens, so the screen does not lag behind it.
            updateTotalAmount(price)
            try beginPurchase(price: price)
        case .multiple:
            let quantities = cart.filter { $0.value > 0 }
            let total = quantities.reduce(Decimal(0)) { $0 + $1.key * Decimal($1.value) }
            updateTotalAmount(total, quantities: quantities)
            try beginPurchase(price: total, quantities: quantities)
        }
    }

    /// Judges again what depends on the card currency's rate: the block for a missing rate,
    /// and a funds verdict on screen. An error it does not own stays. With no error up only
    /// the block is raised: a funds verdict then would flag the amount just paid.
    func exchangeRatesDidChange() {
        guard Self.sellsInCardCurrency(provider) else { return }
        let ownsError = error == nil || error is GiftCardPurchaseBlock
            || (error as? SendAmountError)?.isFundsVerdict == true
        // Not once the screen is gone: nobody reads the form. During a purchase the funds stage is held for the
        // purchase's own amount (`checkAmountForErrors`), so a second tick cannot flag the amount being paid.
        guard ownsError, !Self.isResyncingWallet, !isScreenGone else { return }
        if error == nil {
            error = purchaseBlock
        } else {
            checkAmountForErrors()
        }
    }

    /// Opens the Confirm sheet for `price`, with the discount on screen and the Dash amount
    /// the price comes to at the wallet's rate.
    ///
    /// Throws `GiftCardPaymentGuard.rateUnavailableError` when the wallet has no usable rate:
    /// the sheet could not show a Dash amount, and a provider's quote could not be compared.
    ///
    /// Throws `DashSpendError.merchantUnavailable` for CardsRelay unless Pay is on for `price` and `quantities`
    /// hold no more cards than `cartTotalCap`; over a kept form, the error the form shows.
    ///
    /// Also throws when the card currency is not confirmed, and for CTX when the selection is
    /// not one card of an amount the currency can hold.
    func beginPurchase(price: Decimal, quantities: [Decimal: Int] = [:]) throws {
        if provider == .cardsRelay, !canPay(for: price) {
            DWLogger.log("\(CardsRelayLog.prefix)purchase not opened: Pay is off")
            if case .kept? = cardsRelayLoadState, let formError { throw formError }
            throw DashSpendError.merchantUnavailable
        }
        if let cap = cartTotalCap, quantities.values.reduce(0, +) > cap {
            DWLogger.log("\(provider == .cardsRelay ? CardsRelayLog.prefix : "")purchase not opened: more cards than one order holds")
            throw DashSpendError.merchantUnavailable
        }
        let discount = displaySavingsFraction
        let currency: String
        let approval: GiftCardPaymentGuard.Approval
        do {
            guard let cardCurrency else { throw Self.currencyUnconfirmedError }
            currency = cardCurrency
            if provider == .ctx {
                _ = try ctxOrder(price: price, quantities: quantities, currency: currency)
            }
            approval = try GiftCardPaymentGuard.approve(
                payablePrice: payablePrice(for: price) ?? 0, rate: exchangeRate(currency), now: now())
        } catch {
            logger.error("Gift card purchase not opened: \(error)")
            throw error
        }
        // Pay was tapped on the screen, so the screen is there, whatever was last reported.
        isScreenGone = false
        keepsForm = true
        isSheetOnScreen = true
        purchaseCurrency = currency
        let card = cardsRelayCard(price: price)
        followOrderWait(for: card)
        purchaseSheet = .confirm(GiftCardPurchaseSnapshot(
            price: price, currency: currency, discount: discount, quantities: quantities, approval: approval,
            cardsRelayCard: card))
    }

    /// The card of the choice on screen as CardsRelay is asked for it: a fixed card by CardsRelay's own text of its
    /// value, a range card by the exact amount. `nil` for the other providers.
    private func cardsRelayCard(price: Decimal) -> CardsRelayPurchase.Card? {
        guard provider == .cardsRelay, let sourceId else { return nil }
        let typed = CardsRelayAmount(text: "\(price)")
        let listed = lastCardsRelayOffer?.denominations.first { $0.state == .choosable && $0.amount.decimal == price }
        return CardsRelayPurchase.Card(
            merchantId: sourceId, amount: isFixedDenomination ? .denomination(listed?.amount ?? typed) : .range(typed),
            price: price, merchantName: merchantTitle, merchantUrl: merchantUrl, merchantIconUrl: merchantIconUrl)
    }

    /// Keeps `confirmSecondsLeft` in step with the wait between CardsRelay orders while `card` is on the sheet.
    private func followOrderWait(for card: CardsRelayPurchase.Card?) {
        confirmSecondsLeft = nil
        orderWait = card.map { card in
            cardsRelayPurchase.secondsUntilConfirm(card).sink { [weak self] seconds in
                self?.confirmSecondsLeft = seconds > 0 ? seconds : nil
            }
        }
    }

    /// The one-card order CTX is asked for. Throws `invalidAmount` when the selection is not one card of `price`,
    /// the price is not an amount above zero that the currency can hold (it is never rounded to fit), or the
    /// merchant's confirmed terms do not sell a card of that price. A cart of several cards is refused before
    /// this by `cartTotalCap`.
    private func ctxOrder(price: Decimal, quantities: [Decimal: Int], currency: String) throws -> CTXGiftCardOrder {
        let order: CTXGiftCardOrder
        do {
            order = try CTXGiftCardOrder(price: price, quantities: quantities, currency: currency)
        } catch {
            throw DashSpendError.invalidAmount
        }
        guard let ctxTerms, ctxTerms.currency == currency, ctxTerms.allows(price) else {
            throw DashSpendError.invalidAmount
        }
        return order
    }

    static var currencyUnconfirmedError: DashSpendError {
        .customError(GiftCardPurchaseBlock.currencyUnconfirmed.localizedDescription)
    }

    /// The provider's answer names another currency than the one ordered.
    static var currencyMismatchError: DashSpendError {
        .customError(String(
            localized: "The gift card provider answered in a different currency than the one ordered. Nothing was sent. Please try again or contact support.",
            comment: "DashSpend › Buy gift card screen: error when the gift card provider's order is in another currency than the one ordered. Nothing was paid."))
    }

    static var cardValueMismatchError: DashSpendError {
        .customError(String(
            localized: "The gift card provider answered for a different card value than the one ordered. Nothing was sent. Please try again or contact support.",
            comment: "DashSpend › Buy gift card screen: error when the gift card provider's order is for another card value than the one ordered. Nothing was paid."))
    }

    /// Closes the purchase sheet on the buyer's Cancel or swipe. A price change is declined.
    /// The sheet is not closed while the provider's answer is awaited.
    func dismissPurchaseSheet() {
        switch purchaseSheet {
        case .confirm:
            purchaseSheet = nil
        case .priceUpdated:
            resolvePriceChange(pay: false)
        case .waitingForProvider, nil:
            break
        }
    }

    /// The buyer's answer on the "Price updated" sheet.
    func resolvePriceChange(pay: Bool) {
        guard case .priceUpdated = purchaseSheet else { return }
        if pay {
            DWLogger.log("Gift card price change accepted")
        }
        purchaseSheet = nil
        priceDecision?.resume(returning: pay)
        priceDecision = nil
    }

    /// Called by the screen when the purchase sheet has left the screen.
    func purchaseSheetDidDismiss() {
        sheetDismissal?.resume()
        sheetDismissal = nil
    }

    /// Called by the screen when the Confirm sheet has closed: starts a CardsRelay read; CTX and PiggyCards: none.
    func confirmSheetDidClose() {
        isSheetOnScreen = false
        startCardsRelayReread()
    }

    /// Compares a provider's quote with what the buyer confirmed, before anything is signed.
    ///
    /// A quote at or below the confirmed amount, or above it by a margin too small to ask
    /// about, closes the sheet and returns. A higher quote is shown on the "Price updated"
    /// sheet; this returns when the buyer chooses to pay it and throws
    /// `DashSpendError.purchaseCancelled` when they decline. When it returns, the sheet has
    /// left the screen, so the PIN prompt that follows is not presented over a sheet that is
    /// still closing.
    ///
    /// It also throws `DashSpendError.purchaseCancelled` when the purchase screen has gone
    /// away (a sign-out closes it), whatever the quote: checked when the quote arrives and
    /// again once the sheet has left, so no PIN prompt follows a screen that is gone.
    ///
    /// - Parameter answerWithin: how long the buyer has to accept a higher price, counted
    ///   from the moment the sheet is put up; `nil` for no limit. A higher price accepted
    ///   later than that throws `GiftCardPaymentGuard.quoteExpiredError` once the sheet has
    ///   left the screen. For an order that carries no expiry the payment could be checked
    ///   against.
    func confirmQuote(requested: UInt64, approval: GiftCardPaymentGuard.Approval,
                      answerWithin: TimeInterval? = nil) async throws {
        let assessment = try approval.assess(requested: requested)
        try endPurchaseIfScreenIsGone()

        var answeredLate = false
        switch assessment {
        case .asConfirmed:
            guard purchaseSheet != nil else { return }
            purchaseSheet = nil
        case .higher(let change):
            DWLogger.log("Gift card price changed: the provider asks more than the confirmed amount")
            purchaseSheet = .priceUpdated(change)
            let shownAt = now()
            let pay = await withCheckedContinuation { priceDecision = $0 }
            guard pay else { throw DashSpendError.purchaseCancelled }
            if let answerWithin {
                answeredLate = now().timeIntervalSince(shownAt) > answerWithin
            }
        }

        await waitForSheetDismissal()
        try endPurchaseIfScreenIsGone()

        if answeredLate {
            logger.error("Gift card purchase ended: the higher price was accepted after the time allowed for it. Nothing was sent")
            throw GiftCardPaymentGuard.quoteExpiredError
        }
    }

    private func endPurchaseIfScreenIsGone() throws {
        guard isScreenGone else { return }
        DWLogger.log("Gift card purchase ended: the purchase screen is gone. Nothing was sent")
        throw DashSpendError.purchaseCancelled
    }

    /// Suspends until the screen reports the sheet gone, or `sheetDismissalWait` has passed.
    private func waitForSheetDismissal() async {
        let wait = sheetDismissalWait
        let fallback = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.purchaseSheetDidDismiss()
        }
        await withCheckedContinuation { sheetDismissal = $0 }
        fallback.cancel()
    }

    /// Orders the gift card the buyer confirmed and pays for it.
    ///
    /// Starts only for the snapshot the Confirm sheet is showing, and only once: a call for
    /// any other snapshot, after the sheet was cancelled, or while a purchase is already
    /// running throws `DashSpendError.purchaseCancelled` with nothing ordered. The sheet's
    /// Confirm button can be tapped again before the sheet has redrawn or left the screen.
    ///
    /// - Parameter snapshot: what the Confirm sheet showed. A provider's quote is compared
    ///   with its `approval` through `confirmQuote` before the payment is authorized.
    func purchaseGiftCardAndPay(_ snapshot: GiftCardPurchaseSnapshot) async throws -> Data {
        guard !isProcessingPayment, case .confirm(let shown) = purchaseSheet, shown == snapshot else {
            DWLogger.log("Gift card purchase not started: not the confirmation on screen, or one is already running")
            throw DashSpendError.purchaseCancelled
        }
        // A new purchase is judged on the balance as it is: an earlier one of the same amount no longer holds it.
        heldAmount = nil
        guard confirmSecondsLeft == nil else {
            DWLogger.log("\(CardsRelayLog.prefix)purchase not started: the wait between orders is not over")
            throw DashSpendError.purchaseCancelled
        }

        // Another payment is waiting for the network: refused before any provider order is
        // created or any price question asked. The sheet closes first, or it would cover the
        // refusal.
        do {
            try SendInFlight.refuseIfActive()
        } catch {
            purchaseSheet = nil
            throw error
        }

        let approval = snapshot.approval
        let confirmedPrice = snapshot.price

        // Read again here: the sheet can stay open past the stale-rate limit, and a quote
        // cannot be compared with a Dash amount computed from a rate that old.
        guard approval.isRateFresh(now: now()) else {
            logger.error("Gift card purchase stopped: the confirmed rate went stale while the sheet was open")
            if snapshot.cardsRelayCard != nil { cardsRelayPurchase.stopForStaleRate() }
            purchaseSheet = nil
            throw GiftCardPaymentGuard.rateUnavailableError
        }

        // The Dash that the provider quotes is paid as it stands, so the order must be in
        // the currency the sheet showed.
        guard cardCurrency == snapshot.currency else {
            DWLogger.log("Gift card purchase stopped: the card currency is no longer the one confirmed")
            purchaseSheet = nil
            throw Self.currencyUnconfirmedError
        }

        // The wallet must be able to pay before a provider holds an order for it: an order the
        // wallet then cannot pay is left unpaid at the provider. The rate may have dropped, or
        // the balance changed, since the amount was typed. CardsRelay asks the same inside its
        // own purchase, before reading the sign-in.
        if provider != .cardsRelay, let refusal = dependencies.walletRefusal(approval.amount) {
            logger.error("Gift card purchase not started: \(refusal, privacy: .public)")
            purchaseSheet = nil
            error = refusal
            throw DashSpendError.purchaseCancelled
        }

        heldAmount = snapshot.price
        isProcessingPayment = true
        purchaseSheet = .waitingForProvider(snapshot)
        let outcome: Result<Data, Error>
        do {
            outcome = .success(try await payAfterStart(snapshot, approval: approval, confirmedPrice: confirmedPrice))
        } catch {
            outcome = .failure(error)
        }
        // Decided before the purchase ends, so no event judges the paid amount in between. An amount edited during
        // the purchase was not paid, so the hold stays only while the form still holds the purchase's amount.
        heldAmount = Self.paid(outcome) && amount == snapshot.price ? snapshot.price : nil
        isProcessingPayment = false
        purchaseSheet = nil
        if rereadsAfterPurchase {
            rereadsAfterPurchase = false
            startCardsRelayReread()
        }
        return try outcome.get()
    }

    /// Whether a purchase's outcome paid: a transaction left the wallet. Every other outcome left the balance as it was.
    private static func paid(_ outcome: Result<Data, Error>) -> Bool {
        guard case .failure(let error) = outcome else { return true }
        guard let spendError = error as? DashSpendError else { return false }
        switch spendError {
        case .paymentStatusUnknown, .paymentNotAcknowledged:
            return true
        case .networkError, .parsingError, .invalidCode, .invalidCredentials, .unauthorized, .tokenRefreshFailed,
             .insufficientFunds, .invalidMerchant, .invalidAmount, .merchantUnavailable, .transactionRejected,
             .purchaseLimitExceeded, .serverError, .customError, .unknown, .paymentProcessingError,
             .previousSwapPending, .swapAwaitingInstantLock, .authenticationCancelled, .purchaseCancelled,
             .cardsRelaySessionEnded, .cardsRelayPurchaseFailed, .purchaseAllowanceExceeded, .discountChanged,
             .tooManyRequests:
            return false
        }
    }

    /// The purchase from the provider's order to the payment, once it has started.
    private func payAfterStart(_ snapshot: GiftCardPurchaseSnapshot, approval: GiftCardPaymentGuard.Approval,
                               confirmedPrice: Decimal) async throws -> Data {
        // Wire-order txid (`Transaction.txHashData` convention) — the gift-card
        // metadata key.
        let txidWire: Data
        let giftCardNote: String

        switch provider {
        case .cardsRelay:
            // The purchase saves its order and records itself.
            return try await buyFromCardsRelay(snapshot)
        case .ctx:
            let order = try ctxOrder(price: confirmedPrice, quantities: snapshot.quantities, currency: snapshot.currency)
            let response = try await purchaseGiftCardAPI(order)

            guard GiftCardCurrency.answerConfirms(ordered: order.fiatCurrency, payment: response.fiatCurrency,
                                                  card: response.cardFiatCurrency) else {
                DWLogger.log("Gift card order stopped: the provider did not answer in the currency ordered. Nothing was sent")
                throw Self.currencyMismatchError
            }
            guard GiftCardCurrency.answerConfirms(cardValue: confirmedPrice, answered: response.cardFiatAmount) else {
                DWLogger.log("Gift card order stopped: the provider did not answer for the card value ordered. Nothing was sent")
                throw Self.cardValueMismatchError
            }

            // Process the payment using the payment URL
            guard let url = response.paymentUrls?.first?.value else {
                throw DashSpendError.paymentProcessingError(String(localized: "No payment URL received",
                    comment: "DashSpend: error reason when the CTX gift card provider sent no payment link for the order."))
            }

            giftCardNote = response.id

            // CTX uses BIP70 payment request URLs. The acceptance verdict is not awaited: CTX
            // acknowledges the signed transaction and starts fulfilling the order from it, so
            // blocking the buyer for the SDK's 30 s acceptance window only delays the card that
            // is already being issued (the email routinely arrived before the screen moved on).
            do {
                txidWire = try await dependencies.payments.payWithDashUrl(
                    url: url, awaitAcceptance: false,
                    validate: { confirmation in
                        // A quote that pays nothing toward the card is refused, whatever its fee.
                        guard confirmation.amount > 0 else { throw GiftCardPaymentGuard.invalidAmountError }
                        // The buyer pays the network fee on top of the provider's quote.
                        try await self.confirmQuote(
                            requested: confirmation.estimatedTotal, approval: approval,
                            answerWithin: GiftCardPaymentGuard.priceAnswerLimit(
                                requestExpires: confirmation.request.details.expires))
                    })
            } catch DashSpendError.paymentNotAcknowledged(let unacknowledgedTxIdWire, let reason) {
                // Same loss, one step earlier: the network dropped between posting the payment
                // and reading the acknowledgement. Record the order — CTX may be fulfilling it
                // already — but keep the error, since we genuinely cannot say it was received.
                logger.error("Gift card payment unacknowledged, recording the order anyway: \(reason, privacy: .public)")
                recordPurchase(txidWire: unacknowledgedTxIdWire, giftCardNote: giftCardNote, price: confirmedPrice,
                               currency: snapshot.currency)
                throw DashSpendError.paymentNotAcknowledged(
                    txIdWire: unacknowledgedTxIdWire, reason: reason)
            } catch DashSpendError.paymentStatusUnknown(let unconfirmedTxIdWire, let reason) {
                // The payment left the device and CTX holds the signed bytes; only the
                // network's acceptance verdict is missing. Record the purchase against the
                // txid we do have so the order survives — without this the customer pays,
                // CTX fulfils the order, and the app keeps no trace of the card at all.
                logger.error("Gift card payment status unknown, recording the order anyway: \(reason, privacy: .public)")
                recordPurchase(txidWire: unconfirmedTxIdWire, giftCardNote: giftCardNote, price: confirmedPrice,
                               currency: snapshot.currency)
                throw DashSpendError.paymentStatusUnknown(txIdWire: unconfirmedTxIdWire, reason: reason)
            }

        #if PIGGYCARDS_ENABLED
        case .piggyCards:

            // PiggyCards uses orderGiftCard which returns GiftCardInfo
            let lineItems = buildPiggyOrderLineItems(
                selectedQuantities: snapshot.quantities, cardValue: confirmedPrice)
            let giftCardInfo = try await dependencies.piggyCards.orderGiftCards(
                merchantId: merchantId,
                lineItems: lineItems,
                fiatCurrency: GiftCardCurrency.usd,
                cryptoCurrency: "DASH"
            )


            // PiggyCards returns a simple address and amount, not a BIP70 URL
            // Convert DASH amount to satoshis (1 DASH = 100,000,000 satoshis)
            guard let dashAmountInSatoshis = GiftCardPaymentGuard.duffs(fromDashAmount: giftCardInfo.amount) else {
                throw GiftCardPaymentGuard.invalidAmountError
            }

            // Compared here, before the payment asks for the PIN: a declined quote shows no
            // prompt. The payment address was validated when the order response was parsed.
            // The order states no expiry, so a higher price has to be accepted in limited time.
            try await confirmQuote(requested: dashAmountInSatoshis, approval: approval,
                                   answerWithin: GiftCardPaymentGuard.priceAnswerLimit)

            giftCardNote = buildPiggyOrderNote(
                orderId: giftCardInfo.orderId, selectedQuantities: snapshot.quantities, cardValue: confirmedPrice)

            // Paid to the order's address; this is where the PIN is asked.
            do {
                txidWire = try await dependencies.payments.payGiftCardOrder(
                    address: giftCardInfo.paymentAddress, amount: dashAmountInSatoshis, lastCheck: nil)
            } catch DashSpendError.paymentStatusUnknown(let unconfirmedTxIdWire, let reason) {
                // The transaction was handed to the network and no acceptance was seen in
                // time; the wallet keeps trying while it is open. Record the order against
                // the txid, as the CTX branch does: without the record a payment that goes
                // through leaves the buyer with no card, and a second try pays twice.
                logger.error("Gift card payment status unknown, recording the order anyway: \(reason, privacy: .public)")
                recordPurchase(txidWire: unconfirmedTxIdWire, giftCardNote: giftCardNote, price: confirmedPrice,
                               currency: snapshot.currency)
                throw DashSpendError.paymentStatusUnknown(txIdWire: unconfirmedTxIdWire, reason: reason)
            }
        #endif
        }

        // Payment successful - save gift card information
        recordPurchase(txidWire: txidWire, giftCardNote: giftCardNote, price: confirmedPrice, currency: snapshot.currency)

        return txidWire
    }

    /// Whether the last read of the merchant succeeded; one still under way has not.
    private var hasReadDetails: Bool {
        switch cardsRelayLoadState {
        case .loaded?: return true
        case .loading?, .kept?, .failed?, nil: return false
        }
    }

    /// A read under way when Confirm is tapped may still fail, and nothing is ordered over details not read: it is
    /// made again here, ahead of the order, since a purchase otherwise puts every read off.
    private func finishReadBeforeOrder() async {
        guard case .loading? = cardsRelayLoadState else { return }
        await loadCardsRelayOffer(beforeOrder: true)
    }

    /// Draws the form again when the unknown order can no longer be repeated: Pay goes off with nothing else changing.
    private func followUnknownOrder() {
        unknownOrderEnd?.cancel()
        guard case .kept? = cardsRelayLoadState, cardsRelayPurchase.hasUnknownOrder else { return }
        unknownOrderEnd = Task { [weak self] in
            while let left = self?.cardsRelayPurchase.unknownOrderTimeLeft {
                try? await Task.sleep(for: .seconds(max(left, 0.1)))
                guard !Task.isCancelled else { return }
            }
            self?.objectWillChange.send()
        }
    }

    /// Runs the CardsRelay purchase and turns its result into what the screen does.
    /// - Returns: the wire-order txid of an accepted payment.
    private func buyFromCardsRelay( // swiftlint:disable:this cyclomatic_complexity - one arm per result
        _ snapshot: GiftCardPurchaseSnapshot
    ) async throws -> Data {
        guard let card = snapshot.cardsRelayCard else { throw DashSpendError.merchantUnavailable }
        await finishReadBeforeOrder()
        let result = await cardsRelayPurchase.buy(card, approval: snapshot.approval, onlyRepeats: !hasReadDetails,
                                                  isScreenGone: { self.isScreenGone }, askPrice: { quoted in
            do {
                // The order's own expiry is checked by the purchase.
                try await self.confirmQuote(requested: quoted, approval: snapshot.approval)
                return .goOn
            } catch {
                return self.isScreenGone ? .screenClosed : .declined
            }
        })
        endsWithSession = result == .sessionEnded
        // A purchase that stopped before the price was settled leaves the sheet up, and a declined price leaves it
        // closing. It goes first, so that a dialog or the merchant details do not come up over it.
        if purchaseSheet != nil || (isSheetOnScreen && !isScreenGone) {
            purchaseSheet = nil
            await waitForSheetDismissal()
        }

        switch result {
        case .paid(let txId):
            return txId
        case .paidOutcomeUnknown(let txId):
            throw DashSpendError.paymentStatusUnknown(txIdWire: txId, reason: "no acceptance seen")
        case .cannotStart(let refusal):
            error = refusal
            throw DashSpendError.purchaseCancelled
        case .cancelled:
            throw DashSpendError.purchaseCancelled
        case .sessionEnded:
            throw DashSpendError.cardsRelaySessionEnded
        case let .refused(refusal, message):
            let draft = CardsRelaySupportDraft(merchant: card.merchantName, amount: card.price, code: refusal.wireCode)
            throw DashSpendError.cardsRelayPurchaseFailed(CardsRelayPurchaseDialog(
                text: message.text, support: message.offersSupport ? draft : nil,
                readsMerchantAgain: message.readsMerchantAgain))
        case .couldNotStart:
            throw Self.cardsRelayFailure(String(
                localized: "The purchase couldn't start and nothing was ordered. Please try again.",
                comment: "DashSpend › Buy gift card screen: error text when the purchase could not start. Nothing was ordered."))
        case .detailsNotRead:
            throw Self.cardsRelayFailure(String(
                localized: "Merchant details couldn't be loaded, so nothing was ordered. Please try again.",
                comment: "DashSpend › Buy gift card screen: error text when the merchant's details could not be read before ordering. Nothing was ordered."))
        case .orderUnknown:
            throw Self.cardsRelayFailure(String(
                localized: "We couldn't confirm your order. Nothing was paid. Please try again.", comment: "DashSpend › Buy gift card screen: error text when the order could not be confirmed. Nothing was paid."))
        case .quoteExpired:
            throw Self.cardsRelayFailure(GiftCardPaymentGuard.quoteExpiredError.errorDescription)
        case .quoteNotCovered:
            throw Self.cardsRelayFailure(DashSpendError.insufficientFunds.errorDescription)
        case .failed:
            throw Self.cardsRelayFailure(WalletSendService.notSentNotice)
        }
    }

    private static func cardsRelayFailure(_ text: String?) -> DashSpendError {
        .cardsRelayPurchaseFailed(CardsRelayPurchaseDialog(text: text ?? WalletSendService.notSentNotice))
    }

    /// The dialog of a failed CardsRelay purchase was closed.
    func purchaseDialogDidClose(_ dialog: CardsRelayPurchaseDialog) {
        guard dialog.readsMerchantAgain else { return }
        keepsForm = true
        startCardsRelayReread()
    }

    /// Opens the email draft to support.
    /// - Returns: `false` when the device has no app for it.
    func contactCardsRelaySupport(_ draft: CardsRelaySupportDraft) async -> Bool {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown"
        guard let url = draft.url(email: dependencies.cardsRelayEmail(), appVersion: version) else { return false }
        return await dependencies.openURL(url)
    }

    /// Whether the screen closes by itself when the provider's session ends. Not while a CardsRelay purchase runs: it
    /// finds the session gone before it pays, and closes the screen with the reason.
    var closesOnSignOut: Bool { provider != .cardsRelay || !(isProcessingPayment || endsWithSession) }

    /// Whether the amount is locked: while a CardsRelay purchase runs. CTX and PiggyCards leave their list open.
    var locksAmount: Bool { provider == .cardsRelay && isProcessingPayment }

    /// Whether the screen closes after a stopped purchase: a CardsRelay session that ended meanwhile did not close it.
    var closesAfterStoppedPurchase: Bool { provider == .cardsRelay && !isUserSignedIn }

    /// The wallet's current rate for `currency` and the time it was retrieved.
    nonisolated static func walletExchangeRate(_ currency: String) -> GiftCardPaymentGuard.ExchangeRate {
        GiftCardPaymentGuard.ExchangeRate(
            price: try? CurrencyExchanger.shared.rate(for: currency),
            retrievedAt: BaseRatesProvider.shared.lastUpdated)
    }

    /// Whether the wallet has no rates yet, as just after launch.
    nonisolated static func walletRatesAreFetching() -> Bool {
        CurrencyExchanger.shared.currencies.isEmpty
    }

    /// Persist everything that ties a paid order to its transaction: the tax/service metadata,
    /// the merchant icon, and the `gift_cards` row whose `note` carries the order id the
    /// details poller needs. Shared by the confirmed and the unconfirmed-broadcast paths.
    ///
    /// - Parameters:
    ///   - price: the card value the buyer confirmed, stored as the card's price.
    ///   - currency: the currency the order was made in, not the one on screen by now.
    private func recordPurchase(txidWire: Data, giftCardNote: String, price: Decimal, currency: String) {
        dependencies.purchases.record(GiftCardPurchaseRecord(
            txidWire: txidWire, provider: provider, merchantName: merchantTitle, merchantUrl: merchantUrl,
            merchantIconUrl: merchantIconUrl, price: price, note: giftCardNote, currency: currency))
    }

    /// What the buyer is told, before the gift card details, when the payment was handed to
    /// the network and its outcome is unknown; `nil` when nothing is shown.
    ///
    /// For PiggyCards and CardsRelay this wallet is the only one that can broadcast the
    /// payment, and it keeps trying only while the app is open, so the buyer is told what
    /// every other send with this outcome tells them. CTX holds the signed transaction itself.
    var unknownOutcomeNotice: String? {
        switch provider {
        case .cardsRelay:
            // A screen that was left has nowhere to show it: the gift card details open at once.
            return isScreenGone ? nil : WalletSendService.unknownBroadcastOutcomeNotice
        #if PIGGYCARDS_ENABLED
        case .piggyCards:
            return WalletSendService.unknownBroadcastOutcomeNotice
        #endif
        case .ctx:
            return nil
        }
    }

    /// `nil` when the provider has no support channel: the error dialog then offers no support action.
    var contactSupportButtonText: String? {
        guard provider.supportEmail != nil else { return nil }
        return String(localized: "Contact \(provider.displayName) Support",
            comment: "DashSpend: button that opens the gift card provider's support. %@ = the provider's name (e.g. CTX, PiggyCards).")
    }

    func contactSupport() {
        let subject = "\(provider.displayName) Issue: Spending Limit Problem"
        
        var body = "Merchant details\n"
        body += "name: \(merchantTitle)\n"
        body += "id: \(merchantId)\n"
        body += "currency: \(cardCurrency ?? "unknown")\n"
        body += "min: \(minimumAmount)\n"
        body += "max: \(maximumAmount)\n"
        body += "discount: \(savingsFraction)\n"
        body += "fixed denomination: \(isFixedDenomination)\n"
        body += "denominations: \(denominations)\n"
        body += "\n"

        body += "Purchase Details\n"
        body += "amount: \(input)\n"
        body += "\n"
        
        // Add device information
        body += "Platform: iOS\n"
        body += "App version: \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown")\n"
        
        guard let supportEmail = provider.supportEmail else { return }
        if let emailURL = URL(string: "mailto:\(supportEmail)?subject=\(subject.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "")&body=\(body.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "")") {
            UIApplication.shared.open(emailURL)
        }
    }
    
    func unsubscribeFromAll() {
        cancellableBag.removeAll()
        foregroundObserver = nil
        stopNetworkMonitoring()
        lastNetworkStatus = nil
        networkReturnedDuringCardsRelayRead = false
        stopObservingRates()

        // A price change waiting for the buyer's answer has nobody left to answer it, and a
        // quote that arrives from here on has no screen to go on from: `confirmQuote` ends
        // the purchase for both.
        isScreenGone = true
        cardsRelayGeneration += 1
        isReconnectRetryPending = false
        reconnectRetries?.cancel()
        reconnectRetries = nil
        unknownOrderEnd?.cancel()
        resolvePriceChange(pay: false)
    }
    
    private func stopObservingRates() {
        if let rateObserver {
            CurrencyExchanger.shared.removeObserver(rateObserver)
        }
        rateObserver = nil
    }

    private func refreshBalance() {
        walletBalance = SwiftDashSDKWalletState.shared.balance?.total ?? 0
        coinJoinBalance = SwiftDashSDKWalletState.shared.coinJoinBalanceDuffs
    }
    
    var isNetworkAvailable: Bool { networkStatus == .online }

    func checkAmountForErrors() {
        guard isNetworkAvailable else {
            error = SendAmountError.networkUnavailable
            return
        }
        
        guard !Self.isResyncingWallet else {
            error = SendAmountError.syncingChain
            return
        }

        // Before the funds check: without a rate the amount converts to no Dash, which
        // would pass it.
        if let block = purchaseBlock {
            if (error as? GiftCardPurchaseBlock) != block { error = block }
            return
        }

        #if PIGGYCARDS_ENABLED
        if provider == .piggyCards && amount > 0 {
            guard amount <= PiggyCardsConstants.maxOrderAmount else {
                error = DashSpendError.purchaseLimitExceeded
                return
            }
        }
        #endif

        // The amount a purchase is paying, or paid, is not judged against the balance its payment lowers.
        let holdsFunds = heldAmount == amount
        if !holdsFunds, let refusal = fundsRefusal(requestedDuffs: requestedDashDuffs) {
            // Re-checked on every balance event while it is up: re-setting the
            // same refusal would only re-render both panels.
            if (error as? SendAmountError) != refusal { error = refusal }
            return
        }

        error = nil
    }

    /// Why the wallet cannot send `requestedDuffs` now, for the amount on the form; `nil` when it can.
    /// Tests override it to set what the wallet can send.
    func fundsRefusal(requestedDuffs: UInt64) -> SendAmountError? {
        Self.fundsRefusal(sending: requestedDuffs)
    }

    /// Whether the provider sells its cards in the merchant's own currency: CTX. Every card-currency behaviour
    /// (the rate observer and block, the self-closing confirmation, the confirmed terms) is for these providers
    /// only; PiggyCards and CardsRelay sell in US dollars and keep develop's path.
    nonisolated static func sellsInCardCurrency(_ provider: GiftCardProvider) -> Bool {
        switch provider {
        case .ctx:
            return true
        case .cardsRelay:
            return false
        #if PIGGYCARDS_ENABLED
        case .piggyCards:
            return false
        #endif
        }
    }

    /// What blocks every purchase now. Nothing while the first load of a CTX merchant runs:
    /// the screen is loading then, and nothing can be bought before it ends.
    /// CTX only: PiggyCards and CardsRelay are in US dollars, and their Confirm checks the rate as before.
    private var purchaseBlock: GiftCardPurchaseBlock? {
        switch provider {
        case .ctx:
            if currencyLoads.state == .loading { return nil }
            return GiftCardPurchaseBlock.check(currency: cardCurrency, rate: { exchangeRate($0).price },
                                               ratesAreFetching: ratesAreFetching())
        case .cardsRelay:
            return nil
        #if PIGGYCARDS_ENABLED
        case .piggyCards:
            return nil
        #endif
        }
    }


    /// Whether a wallet or sync event may re-check the error on screen: a purchase block,
    /// which a rate change during a resync leaves up, the
    /// syncing notice when `fundsVerdictOnly` is false — re-checked like an
    /// edit would — or a funds verdict, unless an amount was entered that does
    /// not convert to DASH: it reads as 0, which would clear the verdict.
    private func canRecheck(fundsVerdictOnly: Bool) -> Bool {
        if error is GiftCardPurchaseBlock { return true }
        guard let shown = error as? SendAmountError else { return false }
        if shown == .syncingChain { return !fundsVerdictOnly }
        return shown.isFundsVerdict && (amount == 0 || requestedDashDuffs > 0)
    }

    private static var isResyncingWallet: Bool {
        WalletSendService.isBlockedByInitialRestoreSync(
            isResyncingWallet: DWGlobalOptions.sharedInstance().isResyncingCurrentNetworkWallet,
            isChainSynced: SyncingActivityMonitor.shared.state == .syncDone)
    }

    /// Why the wallet cannot send `duffs` with the network fee; `nil` when it can.
    static func fundsRefusal(sending duffs: UInt64) -> SendAmountError? {
        let state = SwiftDashSDKWalletState.shared
        let (ceilingDuffs, reserveDuffs) = state.feeAwareMaxSendableAndReserve()
        // The screen shows the whole balance, the gate counts confirmed coins
        // only — so right after a receive the shortfall is often just time,
        // and must not read as "Insufficient funds".
        return fundsRefusal(state.sendVerdict(
            requestedDuffs: duffs, ceilingDuffs: ceilingDuffs, reserveDuffs: reserveDuffs))
    }

    /// Why the wallet cannot start sending `duffs` now: offline, restoring, or too little Dash; `nil` when it can.
    static func walletRefusal(sending duffs: UInt64) -> SendAmountError? {
        let reachability = NetworkReachability.shared
        if reachability.isMonitoring, !reachability.isReachable { return .networkUnavailable }
        if isResyncingWallet { return .syncingChain }
        return fundsRefusal(sending: duffs)
    }

    /// The refusal a wallet verdict gives here. It never says nothing can be
    /// sent yet: whether a card can be bought also turns on stock, merchant
    /// limits and the amount, which confirmation does not change.
    nonisolated static func fundsRefusal(_ verdict: SendFundsVerdict) -> SendAmountError? {
        SendAmountError(refusing: verdict, ceilingDuffs: nil)
    }

    /// The Dash amount the balance check counts: CardsRelay's `payablePrice`, the face value for CTX and PiggyCards.
    private var requestedDashDuffs: UInt64 {
        // In the card's currency: CardsRelay's price to pay, the face value for CTX and PiggyCards.
        let fiat: Decimal
        switch provider {
        case .cardsRelay:
            fiat = payablePrice ?? 0
        case .ctx:
            fiat = amount
        #if PIGGYCARDS_ENABLED
        case .piggyCards:
            fiat = amount
        #endif
        }
        guard let currency = cardCurrency, let rate = exchangeRate(currency).price, rate > 0 else { return 0 }
        return (fiat / rate).plainDashAmount
    }
    
    // MARK: - CardsRelay live merchant details

    /// Reads the live merchant details of the kept entry's card and applies the answer if no newer read started and
    /// the screen is still there. A missing or refused card id is `.loaded(.noCardId)` without a read. Writes one
    /// log line per load. Once the screen is gone (`unsubscribeFromAll()`), starts nothing, on every trigger, until
    /// `subscribeToUpdates()` runs again.
    ///
    /// Nothing is read and no answer lands while a purchase runs: the read is made when it is over. A failed read
    /// leaves the offer and the choice on screen (`.kept`) while `keepsForm` is set or an order is unknown; `.kept`
    /// stays, with its reason, until a read succeeds. An offer that shows a notice has no form to leave: `.failed`.
    ///
    /// `beforeOrder` marks the one read a purchase makes itself, ahead of ordering: it alone runs and lands while a
    /// purchase runs, so no other trigger can supersede it.
    private func loadCardsRelayOffer(beforeOrder: Bool = false) async {
        guard !isScreenGone, beforeOrder || !waitsForPurchase() else { return }
        cardsRelayGeneration += 1
        let generation = cardsRelayGeneration
        guard let cardId = sourceId, CardsRelayAPI.isResourceId(cardId) else {
            applyCardsRelayOffer(.noCardId, cardId: sourceId)
            return
        }
        if case .kept? = cardsRelayLoadState {} else {
            cardsRelayLoadState = .loading(previous: lastCardsRelayOffer)
        }
        networkReturnedDuringCardsRelayRead = false
        refreshCardsRelaySavings()
        do {
            let merchant = try await dependencies.cardsRelayCatalogue.merchant(id: cardId)
            guard generation == cardsRelayGeneration, !isScreenGone, beforeOrder || !waitsForPurchase() else { return }
            applyCardsRelayOffer(CardsRelayOffer(merchant: merchant), cardId: cardId)
        } catch {
            guard generation == cardsRelayGeneration, !isScreenGone, beforeOrder || !waitsForPurchase() else { return }
            let kind = (error as? CardsRelayError)?.kind ?? .temporary
            if keepsForm || cardsRelayPurchase.hasUnknownOrder, let kept = lastCardsRelayOffer,
               CardsRelayNotice(outcome: kept.outcome) == nil {
                keepsForm = true
                cardsRelayLoadState = .kept(kept)
            } else {
                lastCardsRelayOffer = nil
                cardsRelayLoadState = .failed(kind)
            }
            refreshCardsRelaySavings()
            DWLogger.log("\(CardsRelayLog.prefix)card=\(CardsRelayLog.clean(cardId)) outcome=failed "
                + "kind=\(Self.logName(of: kind))")
            // The network came back while this read was in flight: the return found it loading, so it is read again
            // now that it failed (AC-10).
            if networkReturnedDuringCardsRelayRead {
                networkReturnedDuringCardsRelayRead = false
                startCardsRelayReread()
            }
        }
    }

    /// Puts a read off until the running purchase is over.
    private func waitsForPurchase() -> Bool {
        if isProcessingPayment { rereadsAfterPurchase = true }
        return isProcessingPayment
    }

    /// Sets the load state to `.loaded(offer)`, maps the offer to what the screen reads, and writes the load line.
    private func applyCardsRelayOffer(_ offer: CardsRelayOffer, cardId: String?) {
        lastCardsRelayOffer = offer
        if !isSheetOnScreen { keepsForm = false }
        cardsRelayLoadState = .loaded(offer)

        let shown = offer.denominations.filter { $0.state != .leftOut }
        let newDenominations = shown.compactMap { $0.amount.decimal.map { Decimal(NSDecimalNumber(decimal: $0).intValue) } }
        var inventory: [Int: Int] = [:]
        for denomination in shown where denomination.state == .soldOut {
            if let value = denomination.amount.decimal { inventory[NSDecimalNumber(decimal: value).intValue] = 0 }
        }

        let isFixed = offer.logSummary.cardType == .fixed
        // A change of card type drops the choice made for the other type (AC-11): a typed range amount is no choice
        // of a fixed card. A fixed cart is pruned by the screen (`applyPrunedCart`); the typed amount is reset here.
        let typeChanged = isFixed != isFixedDenomination
        isFixedDenomination = isFixed
        denominations = newDenominations
        denominationInventory = inventory
        minimumAmount = offer.rangeMinimum ?? 0
        maximumAmount = offer.rangeMaximum ?? 0
        if typeChanged, input != "0" {
            input = "0"
        }
        refreshCardsRelaySavings()
        checkAmountForErrors()
        logCardsRelayLoad(offer, cardId: cardId)
    }

    /// Starts a CardsRelay read in a new task; CTX and PiggyCards start nothing.
    private func startCardsRelayReread() {
        switch provider {
        case .cardsRelay:
            Task { await loadCardsRelayOffer() }
        case .ctx:
            return
        #if PIGGYCARDS_ENABLED
        case .piggyCards:
            return
        #endif
        }
    }

    /// Sets the savings for the amount on screen from the offer in play; 0 without a usable offer.
    private func refreshCardsRelaySavings() {
        guard provider == .cardsRelay else { return }
        let offer: CardsRelayOffer?
        switch cardsRelayLoadState {
        case .loaded(let loaded)?, .kept(let loaded)?: offer = loaded
        case .loading(let previous)?: offer = previous
        case .failed?, nil: offer = nil
        }
        switch offer?.outcome {
        case .orderableFixed?, .orderableRange?:
            savingsFraction = Decimal(offer?.savingsBasisPoints(for: amount) ?? 0) / 10000
        case .unavailable?, .soldOut?, .unsupported?, nil:
            savingsFraction = 0
        }
    }

    private func logCardsRelayLoad(_ offer: CardsRelayOffer, cardId: String?) {
        let summary = offer.logSummary
        let type: String
        switch summary.cardType {
        case .fixed?: type = "fixed"
        case .range?: type = "range"
        case nil: type = "unknown"
        }
        let outcome = Self.logName(of: offer)
        let card = cardId.map(CardsRelayLog.clean) ?? "none"
        DWLogger.log("\(CardsRelayLog.prefix)card=\(card) type=\(type) listed=\(summary.listedCount) "
            + "choosable=\(summary.choosableCount) soldOut=\(summary.soldOutCount) leftOut=\(summary.leftOutCount) "
            + "bands=\(summary.bandCount) outcome=\(outcome)")
    }

    private static func logName(of offer: CardsRelayOffer) -> String {
        switch offer.outcome {
        case .orderableFixed, .orderableRange: return "loaded"
        case .soldOut: return "soldOut"
        case .unavailable:
            switch offer.unavailableReason {
            case .disabled?: return "unavailable reason=disabled"
            case .noCardId?: return "unavailable reason=noCardId"
            case nil: return "unavailable"
            }
        case .unsupported(let reason):
            switch reason {
            case .unknownCardType: return "unsupported reason=unknownCardType"
            case .invalidRange: return "unsupported reason=invalidRange"
            case .invalidSavings: return "unsupported reason=invalidSavings"
            }
        }
    }

    private static func logName(of kind: CardsRelayErrorKind) -> String {
        switch kind {
        case .signInAgain: return "signInAgain"
        case .temporary: return "temporary"
        case .wait: return "wait"
        case .refusal: return "refusal"
        }
    }

    // MARK: - CTX Integration

    /// Reads the provider's live details: CardsRelay's offer, or CTX's / PiggyCards' merchant info.
    private func refreshLiveDetails() async {
        switch provider {
        case .cardsRelay:
            await loadCardsRelayOffer()
        case .ctx:
            await updateMerchantInfo()
        #if PIGGYCARDS_ENABLED
        case .piggyCards:
            await updateMerchantInfo()
        #endif
        }
    }

    func updateMerchantInfo() async {
        guard !merchantId.isEmpty else { return }

        // CTX getMerchant is a public endpoint — fetch limits even when not signed in.
        // PiggyCards requires authentication, so skip if not signed in.
        let requiresAuth: Bool
        #if PIGGYCARDS_ENABLED
        requiresAuth = provider == .piggyCards
        #else
        requiresAuth = false
        #endif
        if requiresAuth && !session.isUserSignedIn { return }


        // Set loading state
        await MainActor.run {
            self.isLoading = true
        }

        do {
            switch provider {
            case .cardsRelay:
                // Read by `loadCardsRelayOffer()`, which `refreshLiveDetails()` calls instead.
                await MainActor.run { self.isLoading = false }
                return
            case .ctx:
                // A load that a later one superseded applies nothing, the loading state included.
                guard try await loadCTXMerchant() else { return }

            #if PIGGYCARDS_ENABLED
            case .piggyCards:
                // For PiggyCards, we need to fetch gift cards for this merchant using the sourceId from the database
                guard let sourceId = sourceId else {
                    await MainActor.run {
                        self.isLoading = false
                    }
                    return
                }

                let giftCards = try await dependencies.piggyCards.getGiftCards(
                    country: "US",
                    sourceId: sourceId,
                    merchantId: merchantId
                )


                // Aggregate denominations from ALL gift cards (like Android does)
                // Each fixed denomination card is a separate entry in the API response
                var allFixedDenominations: Set<Int> = []
                var denomDiscounts: [Int: Decimal] = [:]  // Track discount per denomination
                var denomInventory: [Int: Int] = [:]      // Track inventory per denomination
                var hasRangeCard = false
                var rangeMin: Double = 0
                var rangeMax: Double = 0
                var rangeDiscount: Double = 0
                let serviceFee = Decimal(PiggyCardsConstants.serviceFeePercent)

                for card in giftCards {
                    let normalizedPriceType = card.priceType
                        .trimmingCharacters(in: .whitespaces)
                        .lowercased()

                    // Calculate discount after service fee for this card
                    let cardDiscount = max(0, Decimal(card.discountPercentage) - serviceFee) / 100

                    if normalizedPriceType == PiggyCardsPriceType.fixed.rawValue {
                        // Fixed type: collect the denomination and its specific discount
                        if let fixedValue = parseWholeDollarDenomination(card.denomination) {
                            allFixedDenominations.insert(fixedValue)
                            denomDiscounts[fixedValue] = cardDiscount
                            denomInventory[fixedValue] = card.quantity
                        }
                    } else if normalizedPriceType == PiggyCardsPriceType.option.rawValue {
                        // Option type: parse comma-separated values (all share same discount)
                        let denominationValues = card.denomination.split(separator: ",")
                            .compactMap { parseWholeDollarDenomination(String($0)) }
                        for value in denominationValues {
                            allFixedDenominations.insert(value)
                            denomDiscounts[value] = cardDiscount
                            denomInventory[value] = card.quantity
                        }
                    } else if normalizedPriceType == PiggyCardsPriceType.range.rawValue {
                        // Range type: track min/max for flexible amounts
                        hasRangeCard = true
                        if rangeMin == 0 || card.minDenomination < rangeMin {
                            rangeMin = card.minDenomination
                        }
                        if card.maxDenomination > rangeMax {
                            rangeMax = card.maxDenomination
                        }
                        // Track discount for range cards
                        if card.discountPercentage > rangeDiscount {
                            rangeDiscount = card.discountPercentage
                        }
                    }
                }

                // Compute final state on background, then publish on MainActor.
                // Signed-in API response is the source of truth for PiggyCards denomination mode.
                var finalFixed = false
                var finalMin = Decimal(0)
                var finalMax = Decimal(0)
                var finalDenominations: [Int] = []
                var finalSavings = Decimal(0)

                let hasFixedCards = !allFixedDenominations.isEmpty
                let preferredFixedInMixedSet = providerConfiguredIsFixed

                if hasRangeCard && hasFixedCards {
                    // Some sources (e.g. test data) can return mixed types for the same sourceId.
                    // In that case, honor merchant/provider configuration from the local database.
                    if preferredFixedInMixedSet == true {
                        finalFixed = true
                        finalDenominations = allFixedDenominations.sorted()
                        finalSavings = denomDiscounts.values.max() ?? 0
                    } else {
                        finalFixed = false
                        finalMin = Decimal(rangeMin > 0 ? rangeMin : 10)
                        finalMax = Decimal(rangeMax > 0 ? rangeMax : 500)
                        finalSavings = max(0, Decimal(rangeDiscount) - serviceFee) / 100
                    }
                } else if hasRangeCard {
                    finalFixed = false
                    finalMin = Decimal(rangeMin > 0 ? rangeMin : 10)
                    finalMax = Decimal(rangeMax > 0 ? rangeMax : 500)
                    finalSavings = max(0, Decimal(rangeDiscount) - serviceFee) / 100
                } else if hasFixedCards {
                    finalFixed = true
                    finalDenominations = allFixedDenominations.sorted()
                    finalSavings = denomDiscounts.values.max() ?? 0
                } else if let firstCard = giftCards.first,
                          let fixedValue = parseWholeDollarDenomination(firstCard.denomination) {
                    finalFixed = true
                    finalDenominations = [fixedValue]
                    finalSavings = max(0, Decimal(firstCard.discountPercentage) - serviceFee) / 100
                }

                await MainActor.run {
                    DWLogger.log(
                        "DashSpend: PiggyCards mode=\(finalFixed ? "fixed" : "flexible"), " +
                        "range=[\(finalMin), \(finalMax)], fixedCount=\(finalDenominations.count)"
                    )
                    self.denominationDiscounts = finalFixed ? denomDiscounts : [:]
                    self.denominationInventory = finalFixed ? denomInventory : [:]
                    self.isFixedDenomination = finalFixed
                    self.minimumAmount = finalMin
                    self.maximumAmount = finalMax
                    self.denominations = finalDenominations.map { Decimal($0) }
                    self.savingsFraction = finalSavings
                    self.basketSavingsFraction = nil
                    if finalFixed {
                        if let selected = self.selectedDenomination, !finalDenominations.contains(selected) {
                            self.selectedDenomination = nil
                        }
                    } else {
                        self.selectedDenomination = nil
                    }
                }
            #endif
            }


            // Force UI update on main thread
            await MainActor.run {
                self.isLoading = false
                self.objectWillChange.send()
                self.checkAmountForErrors()
            }
        } catch {
            logger.warning(
                "DashSpend updateMerchantInfo failed for provider \(provider.displayName, privacy: .public): \(error)")

            await MainActor.run {
                self.isLoading = false
                if let dashError = error as? DashSpendError {
                    self.error = dashError
                } else {
                    self.error = DashSpendError.customError(
                        String(localized: "Unable to load merchant details. Please try again.",
                            comment: "DashSpend › Buy gift card screen: error message when the store's gift card options could not be loaded.")
                    )
                }
            }
        }
    }
    
    /// Loads the CTX merchant and applies what it sells: the currency, the limits or card
    /// values and the discount, all from the same answer or none of them.
    ///
    /// Throws when CTX was not reached, or its answer could not be read, for a merchant whose currency is
    /// confirmed: everything stays as it was. A merchant left without a confirmed currency is not an error here;
    /// it blocks the purchase until a load confirms one.
    /// - Returns: `false` for a load that a later one superseded.
    private func loadCTXMerchant() async throws -> Bool {
        let load = currencyLoads.begin()
        var answer: (terms: CTXMerchantTerms, savings: Decimal)?
        var finding = CardCurrencyLoads.Finding.unusable
        var failure: Error = DashSpendError.unknown

        do {
            let merchantInfo = try await dependencies.ctx.getMerchant(merchantId: merchantId)
            if let terms = CTXMerchantTerms(currency: merchantInfo.currency,
                                            denominationsType: merchantInfo.denominationsType,
                                            denominations: merchantInfo.denominations) {
                answer = (terms, Decimal(merchantInfo.discount) / Decimal(10000))
                finding = .currency(terms.currency)
            } else {
                failure = DashSpendError.invalidMerchant
            }
        } catch DashSpendError.invalidMerchant {
            // CTX answered that it has no such merchant.
            failure = DashSpendError.invalidMerchant
        } catch {
            // CTX was not reached, or its body could not be read: a confirmed currency stays.
            finding = .noAnswer
            failure = error
        }

        switch currencyLoads.finish(load, finding) {
        case .superseded:
            return false
        case .kept:
            throw failure
        case .applied(let clearsSelection):
            let wasFixed = isFixedDenomination
            let offeredBefore = denominations
            ctxTerms = answer?.terms
            if let (terms, savings) = answer {
                savingsFraction = savings
                isFixedDenomination = terms.isFixed
                minimumAmount = terms.minimum ?? 0
                maximumAmount = terms.maximum ?? 0
                denominations = terms.denominations
                basketSavingsFraction = nil

                if !terms.isFixed {
                    selectedDenomination = nil
                } else if let selected = selectedDenomination, !terms.denominations.contains(Decimal(selected)) {
                    selectedDenomination = nil
                }
            } else {
                DWLogger.log("DashSpend: the CTX merchant's currency could not be confirmed: \(AppLogMessage.errorSummary(failure))")
                minimumAmount = 0
                maximumAmount = 0
                denominations = []
            }

            // The cards chosen on screen were offered by the list they were chosen from.
            if clearsSelection || isFixedDenomination != wasFixed
                || (isFixedDenomination && denominations != offeredBefore) {
                clearSelection()
            } else if case .confirm(let shown) = purchaseSheet, ctxTerms?.allows(shown.price) != true {
                purchaseSheet = nil
            }
        }
        return true
    }

    /// Drops the amount and the cards chosen on screen, and a confirmation that showed them:
    /// they were chosen in another currency or for another kind of merchant.
    private func clearSelection() {
        selectedDenomination = nil
        basketSavingsFraction = nil
        selectionResets += 1
        if case .confirm = purchaseSheet {
            purchaseSheet = nil
        }
    }

    private func purchaseGiftCardAPI(_ order: CTXGiftCardOrder) async throws -> GiftCardResponse {
        guard !merchantId.isEmpty, session.isUserSignedIn else {
            throw DashSpendError.unauthorized
        }

        DWLogger.log("Attempting to purchase gift card for merchant \(merchantId)")

        return try await dependencies.ctx.purchaseGiftCard(
            merchantId: merchantId,
            fiatAmount: order.fiatAmount,
            fiatCurrency: order.fiatCurrency,
            cryptoCurrency: "DASH"
        )
    }
    
    private func handleNetworkStatusChange(_ status: NetworkStatus) {
        let previous = lastNetworkStatus
        switch status {
        case .online, .offline:
            lastNetworkStatus = status
        case .unknown:
            break
        }

        // Re-check errors on every status.
        checkAmountForErrors()

        // CardsRelay re-reads only on a network return: an offline -> online transition seen while the last read
        // failed and the screen is not gone. A repeated `.online`, or the first status after monitoring starts, is
        // not one. A return seen while a read is in flight is kept, so that read is read again if it then fails.
        if case .offline? = previous, case .online = status, !isScreenGone {
            switch cardsRelayLoadState {
            case .failed?, .kept?:
                startCardsRelayReread()
            case .loading?:
                networkReturnedDuringCardsRelayRead = true
            case .loaded?, nil:
                break
            }
        }

        // Not before the first load has begun: opening the screen online reports the network
        // first, and that load is about to start by itself.
        let hasLoadToFollow = isLoading || currencyLoads.state == .unknown
        if status == .online, !isScreenGone, Self.sellsInCardCurrency(provider), cardCurrency == nil, hasLoadToFollow {
            isReconnectRetryPending = true
            if reconnectRetries == nil {
                reconnectRetries = Task { [weak self] in
                    await self?.runReconnectRetries()
                    // A cancelled task's handle was already dropped, and may now hold a newer task.
                    if !Task.isCancelled { self?.reconnectRetries = nil }
                }
            }
        }
    }

    /// Serves the pending retry, one load at a time: the load now running, which may have
    /// begun without the network, ends first, and the merchant is loaded again only if that
    /// left the currency unconfirmed. The network coming back during any of these loads
    /// leaves one retry pending again, so a load follows a reconnect and nothing else.
    private func runReconnectRetries() async {
        while isReconnectRetryPending {
            for await loading in $isLoading.values where !loading { break }
            guard !Task.isCancelled, !isScreenGone else { return }
            isReconnectRetryPending = false
            guard cardCurrency == nil else { return }
            await updateMerchantInfo()
        }
    }

    private func buildPiggyOrderLineItems(selectedQuantities: [Decimal: Int],
                                          cardValue: Decimal) -> [PiggyCardsRepository.OrderLineItem] {
        let positiveSelections = selectedQuantities
            .filter { $0.value > 0 }
            .map { PiggyCardsRepository.OrderLineItem(denomination: decimalToDouble($0.key), quantity: $0.value) }

        if !positiveSelections.isEmpty {
            return positiveSelections
        }

        return [PiggyCardsRepository.OrderLineItem(denomination: decimalToDouble(cardValue), quantity: 1)]
    }

    private func buildPiggyOrderNote(orderId: String, selectedQuantities: [Decimal: Int],
                                     cardValue: Decimal) -> String {
        var expandedAmounts = selectedQuantities
            .filter { $0.value > 0 }
            .sorted { $0.key < $1.key }
            .flatMap { entry in Array(repeating: entry.key.description, count: entry.value) }

        if expandedAmounts.isEmpty {
            expandedAmounts = [cardValue.description]
        }

        let metadata = GiftCardOrderMetadata(
            orderId: orderId,
            cardAmounts: expandedAmounts
        )

        guard
            let encoded = try? JSONEncoder().encode(metadata),
            let serialized = String(data: encoded, encoding: .utf8)
        else {
            return orderId
        }

        return serialized
    }

    private func decimalToDouble(_ value: Decimal) -> Double {
        Double(truncating: value as NSDecimalNumber)
    }

    private func basketDiscountFraction(from quantities: [Decimal: Int]?) -> Decimal? {
        #if PIGGYCARDS_ENABLED
        guard
            provider == .piggyCards,
            isFixedDenomination,
            let quantities,
            !quantities.isEmpty
        else { return nil }

        var originalTotal = Decimal(0)
        var discountedTotal = Decimal(0)

        for (denomination, quantity) in quantities where quantity > 0 {
            let discount = discountForDenomination(denomination)
            let lineOriginal = denomination * Decimal(quantity)
            let lineDiscounted = lineOriginal * (1 - discount)
            originalTotal += lineOriginal
            discountedTotal += lineDiscounted
        }

        guard originalTotal > 0 else { return nil }
        return 1 - (discountedTotal / originalTotal)
        #else
        return nil
        #endif
    }

    private func discountForDenomination(_ denomination: Decimal) -> Decimal {
        guard let key = wholeDollarDenominationKey(from: denomination),
              let mappedDiscount = denominationDiscounts[key] else {
            return savingsFraction
        }

        return mappedDiscount
    }

    private func wholeDollarDenominationKey(from denomination: Decimal) -> Int? {
        let asDouble = NSDecimalNumber(decimal: denomination).doubleValue
        let rounded = Int(asDouble.rounded())
        guard abs(asDouble - Double(rounded)) < 0.0001 else { return nil }
        return rounded
    }

    private func parseWholeDollarDenomination(_ raw: String) -> Int? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // Accept values like "5", "5.0", "5.00".
        if let intValue = Int(trimmed) {
            return intValue
        }

        if let decimalValue = Decimal(string: trimmed, locale: Locale(identifier: "en_US_POSIX")) {
            let asDouble = NSDecimalNumber(decimal: decimalValue).doubleValue
            let rounded = Int(asDouble.rounded())
            if abs(asDouble - Double(rounded)) < 0.0001 {
                return rounded
            }
        }

        return nil
    }
}

// MARK: - Purchase failure log line

extension DashSpendPayViewModel {
    /// A failed purchase is an error; a PIN the user cancelled is info.
    nonisolated static func logPurchaseFailure(_ error: Error) {
        let line: AppLogMessage = "Gift card purchase failed with error: \(error)"
        if WalletSendService.isUserAuthenticationCancel(error) {
            logger.info(line)
        } else {
            logger.error(line)
        }
    }
}

extension GiftCardPurchaseBlock: LocalizedError {
    var errorDescription: String? {
        switch self {
        case .currencyUnconfirmed:
            return String(
                localized: "The currency of this merchant's gift cards could not be confirmed, so nothing can be bought right now. Please try again.",
                comment: "DashSpend › Buy gift card screen: error when the gift card provider did not confirm which currency the merchant's cards are in. A Try Again button follows.")
        case .ratesFetching:
            return String(localized: "Fetching rates…", comment: "Shown in place of a money amount in the local currency while the exchange rates are still loading.")
        case .rateMissing:
            return String(
                localized: "There is no exchange rate for this gift card's currency right now, so it cannot be bought. Please try again later.",
                comment: "DashSpend › Buy gift card screen: error when the wallet has no exchange rate for the currency of the merchant's gift cards.")
        }
    }
}
