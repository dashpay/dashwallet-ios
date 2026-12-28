//
//  Created by Roman Chornyi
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
//

import Combine
import DashUIKit
import Foundation

private let logger = AppLogger(category: "swap-convert-view-model")

@MainActor
final class SwapConvertViewModel: ObservableObject {
    let coin: SwapCryptoCurrency
    let address: String

    @Published var inputValue: String = ""
    @Published var selectedCurrency: CurrencyOption
    @Published private(set) var currentFiatCurrency: String
    @Published var receiveAmount: String?
    @Published var isLoading: Bool = false
    @Published var errorMessage: String?

    // MARK: - Private Types

    private enum RateError: Error {
        case unavailable
    }

    private enum ValidationResult {
        case empty
        case insufficientBalance(available: UInt64, reserve: UInt64)
        case exchangeRateUnavailable
        case valid(dashSatoshis: Int64)
    }

    private struct QuoteRequestSnapshot {
        let id: Int
        let dashSatoshis: Int64
        let selectedCurrency: CurrencyOption
        let enteredCoinAmount: Decimal?
        let isMaxFromBalance: Bool
    }

    // MARK: - Private State

    private let swapProvider: SwapProvider
    private let networkStatus: NetworkStatusProviding
    @Published private(set) var isOnline: Bool
    private var amount = SwapConvertAmount()
    private var latestQuote: SwapQuoteResult?
    private var effectiveSellSatoshis: Int64?
    private var isMaxFromBalance = false
    // The amount is above what the wallet can spend: a change of the wallet's spendable funds
    // can lift that, so it re-checks the amount.
    private var isOverBalance = false
    // Monotonically increasing; stale responses are discarded when their snapshot id no longer matches.
    private var quoteRequestID = 0
    // Suppresses input observation while the field is written programmatically: a currency switch,
    // the pool rate landing, Max filling or emptying the field.
    private var isSwitchingCurrency = false
    // Suppresses amount-model writes while we programmatically update the visible coin input from a quote.
    private var isSyncingQuotedInput = false
    // Prevents a programmatic input sync from immediately triggering another debounced quote request.
    private var suppressNextDebouncedQuoteFetch = false
    // An input change whose debounced quote request has not run yet and will run: that request
    // judges the amount against the funds of its own moment, so a change of funds does not request
    // another. A synced quote input, whose debounce is suppressed, leaves it false.
    private var isInputQuotePending = false
    // Max found nothing to fill in and its reason is on screen, the amount field empty or not. The
    // user's next input, a Max that fills, funds that give Max something to fill in and an amount
    // found to fit clear it; while Max still has nothing to fill in the funds observer rewrites it. A programmatic write of the
    // field (a currency switch, the pool rate landing) and the other verdicts leave the reason.
    @Published private(set) var isShowingMaxUnavailable = false
    private var exchangerObserver: CurrencyExchangerObserver?
    private var cancellables = Set<AnyCancellable>()

    // MARK: - Computed Properties

    /// Max Dash (duffs) available to convert: SDK spendable balance minus the send fee reserve.
    /// The frozen DashSync account balance reads stale/zero post-migration, so all balance reads
    /// in this flow go through SwiftDashSDK.
    private var availableDashDuffs: UInt64 {
        SwiftDashSDKWalletState.shared.feeAwareMaxSendable()
    }

    var dashBalance: Int64 {
        Int64(availableDashDuffs)
    }

    /// Symbol-free formatted Dash balance (e.g. "1.5") for the convert source row.
    var dashBalanceFormatted: String {
        availableDashDuffs.formattedDashAmountWithoutCurrencySymbol
    }

    var dashBalanceFiat: String {
        fiatText(forDuffs: availableDashDuffs)
    }

    /// `duffs` in the current fiat currency, or the reason it cannot be shown yet.
    private func fiatText(forDuffs duffs: UInt64) -> String {
        do {
            let balance = duffs.dashAmount
            let amount = try CurrencyExchanger.shared.convertDash(amount: balance, to: currentFiatCurrency)
            return NumberFormatter.fiatDisplayFormatter(currencyCode: currentFiatCurrency)
                .string(from: amount as NSNumber) ?? "\(amount)"
        } catch CurrencyExchanger.Error.ratesAreFetching {
            return String(localized: "Fetching rates…", comment: "Shown in place of a money amount in the local currency while the exchange rates are still loading.")
        } catch CurrencyExchanger.Error.ratesNotAvailable {
            return String(localized: "Fetching rates…", comment: "Shown in place of a money amount in the local currency while the exchange rates are still loading.")
        } catch {
            return String(localized: "Invalid amount", comment: "Shown in place of a money amount in the local currency when it cannot be calculated.")
        }
    }

    /// Symbol-free Dash amount the user has entered (the amount being converted), shown on the
    /// source row instead of the wallet balance.
    var enteredDashFormatted: String {
        Self.dashRoundedDown(displayDashAmount).formattedDashAmountWithoutCurrencySymbol
    }

    /// Fiat value of the entered amount, in the active fiat currency.
    var enteredFiatFormatted: String {
        MayaAmountFormatter.fiat(displayFiatAmount, currencyCode: currentFiatCurrency)
    }

    /// True when nothing meaningful has been entered yet (used to hide the fiat sub-line).
    var enteredAmountIsZero: Bool {
        displayDashAmount.isZero
    }

    var currencyOptions: [CurrencyOption] {
        [.fiat(currentFiatCurrency), .dash, .coin(coin.code)]
    }

    var isActionEnabled: Bool {
        guard parseInput(inputValue) != nil else { return false }
        return errorMessage == nil
    }

    var canOpenOrderPreview: Bool {
        guard isActionEnabled && !isLoading && isOnline else { return false }
        return latestQuote != nil
    }

    // MARK: - Init

    init(coin: SwapCryptoCurrency, address: String, swapProvider: SwapProvider = MayaSwapProvider(), networkStatus: NetworkStatusProviding = NetworkStatusService.shared) {
        self.coin = coin
        self.address = address
        self.swapProvider = swapProvider
        self.networkStatus = networkStatus
        self.isOnline = networkStatus.isOnline
        let initialFiat = App.fiatCurrency
        self.currentFiatCurrency = initialFiat
        self.selectedCurrency = .fiat(initialFiat)
        initializeRates()
        observeInput()
        observeCurrencySwitch()
        observeSpendableFunds()
        observeExchangeRates()
        subscribeToNetworkStatus()
        Task { await fetchCryptoRate() }
    }

    deinit {
        if let exchangerObserver {
            CurrencyExchanger.shared.removeObserver(exchangerObserver)
        }
    }

    // MARK: - Public Actions

    /// Sets the input to the wallet's full balance, preserving the active currency display.
    func setMax() {
        let balance = availableDashDuffs
        // What Max fills in is the balance rounded down to the field's precision: a dust balance
        // that rounds to nothing has nothing to fill in either.
        let fill = Self.dashRoundedDown(balance.dashAmount)
        // `fieldCanHold` is this same rounding, so the guard checks the fill it protects.
        guard fill > 0 else {
            // As Max on the Send screen: nothing to fill in, so it says why instead of leaving
            // an empty field and a disabled Convert. A quote still in flight for a typed amount
            // would replace the reason when it answers, and its spinner would hide it.
            clearQuoteState()
            if isMaxFromBalance {
                // The field holds an earlier Max's fill, which is no longer the maximum (a coin
                // fill is the quote's output, never written to the amount model): Max empties it.
                isMaxFromBalance = false
                isOverBalance = false
                amount.setDash(0)
                isSwitchingCurrency = true
                inputValue = ""
                isSwitchingCurrency = false
            }
            errorMessage = maxUnavailableMessage()
            isShowingMaxUnavailable = true
            return
        }
        isShowingMaxUnavailable = false
        amount.setDash(fill)
        isMaxFromBalance = true
        clearQuoteState()
        errorMessage = nil
        isSwitchingCurrency = true
        syncInputValueForCurrency(selectedCurrency)
        isSwitchingCurrency = false
        // The debounced inputValue subscriber fires next, triggering a fresh quote.
    }

    /// Updates the active fiat currency, recalculates amounts, and re-fetches a quote.
    func selectFiatCurrency(_ code: String) {
        guard code != currentFiatCurrency else { return }
        App.shared.fiatCurrency = code
        currentFiatCurrency = code

        let dashFiatRate = (try? CurrencyExchanger.shared.rate(for: code)) ?? 1
        amount.updateRates(dashFiatRate: dashFiatRate, cryptoFiatRate: amount.cryptoFiatRate)

        clearQuoteState(keepingEffectiveSell: effectiveSellSatoshis != nil)

        // When the picker is already showing fiat, update its identity to the new code so
        // SwiftUI detects the change (fiat(ALL) ≠ fiat(UAH) because CurrencyOption is Hashable).
        if case .fiat = selectedCurrency {
            selectedCurrency = .fiat(code)
        }

        scheduleQuoteFetch()
        Task { await fetchCryptoRate() }
    }

    func setInput(_ raw: String) {
        inputValue = Self.sanitize(raw, currency: selectedCurrency)
    }

    func makeOrderPreviewViewModel() -> OrderPreviewViewModel? {
        guard let quote = latestQuote else { return nil }
        return OrderPreviewViewModel(
            coin: coin,
            address: address,
            dashSatoshis: activeSellSatoshis,
            // Order Preview reflects the real (grossed-up) spend — that's where the fee is shown.
            fromDashAmount: dashAmount(from: activeSellSatoshis).formattedDashAmountWithoutCurrencySymbol,
            fromFiatAmount: MayaAmountFormatter.fiat(dashAmount(from: activeSellSatoshis) * amount.dashFiatRate, currencyCode: currentFiatCurrency),
            cryptoFiatRate: amount.cryptoFiatRate,
            fiatCurrencyCode: currentFiatCurrency,
            targetReceiveAmount: selectedCurrency.isReceiveTargetMode && !isMaxFromBalance ? amount.crypto : nil,
            initialQuote: quote,
            swapProvider: swapProvider
        )
    }

    // MARK: - Private: Network Status

    private func subscribeToNetworkStatus() {
        networkStatus.statusPublisher
            .sink { [weak self] status in
                self?.isOnline = status == .online
            }
            .store(in: &cancellables)
    }

    // MARK: - Private: Rate Initialisation

    private func initializeRates() {
        let dashFiatRate = (try? CurrencyExchanger.shared.rate(for: currentFiatCurrency)) ?? 1
        amount.dashFiatRate = dashFiatRate
    }

    private func fetchCryptoRate() async {
        do {
            let pools = try await swapProvider.fetchPools()
            guard let pool = pools.first(where: { $0.asset.uppercased() == coin.swapAsset.uppercased() }),
                  let cryptoUsdPrice = pool.priceUSD,
                  cryptoUsdPrice > 0 else {
                throw RateError.unavailable
            }

            let fiatCurrency = currentFiatCurrency
            let freshDashFiatRate = (try? CurrencyExchanger.shared.rate(for: fiatCurrency)) ?? amount.dashFiatRate
            let dashUsdRate = (try? CurrencyExchanger.shared.rate(for: "USD")) ?? freshDashFiatRate
            let cryptoFiatRate = Decimal(cryptoUsdPrice) * freshDashFiatRate / dashUsdRate
            amount.updateRates(dashFiatRate: freshDashFiatRate, cryptoFiatRate: cryptoFiatRate)

            if case .coin = selectedCurrency {
                isSwitchingCurrency = true
                syncInputValueForCurrency(selectedCurrency)
                isSwitchingCurrency = false
            }

            scheduleQuoteFetch()
        } catch {
            logger.warning("Swap: rate not loaded on the amount screen for \(coin.code, privacy: .public): \(error)")
            // Crypto input mode remains unavailable until rates can be fetched.
        }
    }

    // MARK: - Private: Validation

    /// `input` is the field's text; the input observer passes the new value, which `@Published`
    /// delivers before `inputValue` holds it.
    private func validate(input: String? = nil) -> ValidationResult {
        guard parseInput(input ?? inputValue) != nil else { return .empty }

        if selectedCurrency.isReceiveTargetMode, amount.cryptoFiatRate == 0 {
            return .exchangeRateUnavailable
        }

        let satoshis = activeSellSatoshis
        guard satoshis > 0 else { return .empty }

        let (available, reserve) = SwiftDashSDKWalletState.shared.feeAwareMaxSendableAndReserve()
        if satoshis > Int64(available) { return .insufficientBalance(available: available, reserve: reserve) }

        return .valid(dashSatoshis: satoshis)
    }

    /// The funds verdict on the amount, without requesting a quote. It is `validate()`'s, so an
    /// amount that cannot be judged yet (no pool rate for a coin amount) shows no funds message.
    private func checkBalance(input: String? = nil) {
        switch validate(input: input) {
        case .insufficientBalance(let available, let reserve):
            isOverBalance = true
            errorMessage = maximumTransactionAmountMessage(
                requested: UInt64(activeSellSatoshis), available: available, reserve: reserve)
        case .empty:
            isOverBalance = false
            if !isShowingMaxUnavailable { errorMessage = nil }
        case .exchangeRateUnavailable:
            isOverBalance = false
            if !isShowingMaxUnavailable { errorMessage = nil }
        case .valid:
            isOverBalance = false
            isShowingMaxUnavailable = false
            errorMessage = nil
        }
    }

    // MARK: - Private: Quote State

    /// Drops the quote and the request still in flight: a response requested before the amount or
    /// its verdict changed is not applied, success or failure.
    private func clearQuoteState(keepingEffectiveSell: Bool = false) {
        quoteRequestID += 1
        isLoading = false
        latestQuote = nil
        receiveAmount = nil
        if !keepingEffectiveSell {
            effectiveSellSatoshis = nil
        }
    }

    private func applySuccessfulQuote(_ quote: SwapQuoteResult) {
        guard let raw = quote.expectedAmountOut, let expectedOut = decimalFromBaseUnits(raw) else {
            logger.warning("Swap: quote without an output amount on the amount screen for \(coin.code, privacy: .public)")
            latestQuote = nil
            errorMessage = nil
            receiveAmount = selectedCurrency.isReceiveTargetMode && !isMaxFromBalance ? fixedTargetReceiveAmount : nil
            return
        }
        latestQuote = quote
        receiveAmount = selectedCurrency.isReceiveTargetMode && !isMaxFromBalance
            ? fixedTargetReceiveAmount
            : "\(MayaAmountFormatter.coinDisplayString(expectedOut)) \(coin.code)"
        checkBalance()
        syncCoinInputToQuotedReceiveIfNeeded(quote)
    }

    private func applyQuoteError(_ apiError: String) {
        // Same reason as `OrderPreviewViewModel.setFailure`: the branches below rewrite the raw
        // error into user-facing copy, so record it first or the amount screen's failures leave
        // no trace in an exported log.
        logger.warning(
            "Swap: quote error on the amount screen for \(coin.code, privacy: .public) — code: \(SwapKitErrorCopy.logCode(of: apiError), privacy: .public)")
        latestQuote = nil
        receiveAmount = nil
        if apiError.contains(SwapKitErrorCopy.mayaNotEnoughForFeesPhrase) {
            errorMessage = String(
                localized: "This amount can't be swapped right now. Routes can be briefly unavailable — try again shortly, or try a different amount.",
                comment: "Dash DEX: error message when no swap service can swap this amount now. Route = a way to swap one coin into another."
            )
        } else if apiError.localizedCaseInsensitiveContains("noRoutesFound") {
            errorMessage = String(
                localized: "This amount can't be swapped right now. Routes can be briefly unavailable — try again shortly, or try a different amount.",
                comment: "Dash DEX: error message when no swap service can swap this amount now. Route = a way to swap one coin into another."
            )
        } else if apiError.localizedCaseInsensitiveContains("invalidDestinationAddress") {
            // Keeps the chain-specific wording this screen already had: the address was entered a
            // step earlier, so the user needs to be told which chain it has to belong to.
            let chainLabel = SwapCryptoCurrency.chainDisplayName(coin.chain)
            errorMessage = String(localized: "The destination address isn’t valid for \(coin.name) (\(chainLabel)). Go back and enter a \(chainLabel) address.",
                comment: "Dash DEX › Enter amount: error when the swap service refuses the entered address. First %@ = the coin's name (e.g. Bitcoin), second %@ = its network (e.g. Ethereum), third %@ = the same network.")
        } else {
            errorMessage = SwapKitErrorCopy.message(for: apiError, coin: coin, origin: .refresh)
        }
    }

    // MARK: - Private: Combine Subscriptions

    private func observeInput() {
        $inputValue
            .sink { [weak self] value in
                guard let self else { return }
                // A synced quote input suppresses its debounce, which then requests nothing. Any
                // other write takes the debounce over from it, so its own request is not suppressed.
                if self.isSyncingQuotedInput {
                    self.isInputQuotePending = false
                    return
                }
                self.suppressNextDebouncedQuoteFetch = false
                self.isInputQuotePending = true
                guard !self.isSwitchingCurrency else { return }

                self.isShowingMaxUnavailable = false
                self.isMaxFromBalance = false
                self.clearQuoteState()
                guard self.parseInput(value) != nil else {
                    // The deleted amount does not outlive the field: the source row, the funds
                    // checks and a later currency switch read the model.
                    self.updateAmountModel(input: value, currency: self.selectedCurrency)
                    self.isOverBalance = false
                    self.errorMessage = nil
                    return
                }
                self.updateAmountModel(input: value, currency: self.selectedCurrency)
                self.checkBalance(input: value)
            }
            .store(in: &cancellables)

        $inputValue
            .debounce(for: .milliseconds(500), scheduler: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.isInputQuotePending = false
                if self.suppressNextDebouncedQuoteFetch {
                    self.suppressNextDebouncedQuoteFetch = false
                    return
                }
                self.scheduleQuoteFetch()
            }
            .store(in: &cancellables)
    }

    /// A change of spendable funds judges the amount again: funds that confirm, or a refreshed send
    /// pool, can make an amount above the old funds fit, and funds that drop (coins spent
    /// elsewhere, a pooled figure below the wallet-wide one) can leave an amount that fitted above
    /// them, with a quote Convert must not use.
    private func observeSpendableFunds() {
        SwiftDashSDKWalletState.shared.sendVerdictInputsPublisher
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                if self.isShowingMaxUnavailable {
                    // Max has something to fill in now (the same rounding as `setMax`): its reason
                    // no longer holds. Otherwise the reason can change (funds now confirming).
                    if Self.fieldCanHold(duffs: self.availableDashDuffs) {
                        self.isShowingMaxUnavailable = false
                    } else {
                        self.errorMessage = self.maxUnavailableMessage()
                        // An empty field has nothing to judge, and each judgement scans the coins.
                        if self.parseInput(self.inputValue) == nil {
                            self.isOverBalance = false
                            return
                        }
                    }
                    // Either way the amount in the field is judged now: one that fits clears the
                    // reason and is quoted, whatever the timing. This request takes over a
                    // debounced one still to come.
                    if self.isInputQuotePending {
                        self.suppressNextDebouncedQuoteFetch = true
                        self.isInputQuotePending = false
                    }
                    self.scheduleQuoteFetch()
                    return
                }
                if self.isInputQuotePending {
                    // The debounced request still to come judges the amount. Until then a quote the
                    // new funds do not cover is not usable.
                    if self.amountExceedsFunds {
                        self.checkBalance()
                        if self.isOverBalance {
                            self.clearQuoteState(keepingEffectiveSell: self.effectiveSellSatoshis != nil)
                        }
                    }
                    return
                }
                guard Self.spendableFundsChangeRequestsQuote(
                    isOverBalance: self.isOverBalance,
                    isInputQuotePending: self.isInputQuotePending,
                    exceedsFunds: { self.amountExceedsFunds })
                else { return }
                self.scheduleQuoteFetch()
            }
            .store(in: &cancellables)
    }

    /// A change of spendable funds requests a quote for an amount above the old funds, or for one
    /// the new funds no longer cover, and only when no debounced input request is still to come,
    /// which would request it a second time. An amount that fitted and still fits keeps its quote.
    static func spendableFundsChangeRequestsQuote(
        isOverBalance: Bool,
        isInputQuotePending: Bool,
        exceedsFunds: () -> Bool
    ) -> Bool {
        guard !isInputQuotePending else { return false }
        return isOverBalance || exceedsFunds()
    }

    /// An amount is entered and the spendable funds no longer cover it.
    private var amountExceedsFunds: Bool {
        let satoshis = activeSellSatoshis
        return satoshis > 0 && satoshis > Int64(availableDashDuffs)
    }

    /// Rates can land after an amount was found above the funds: a fiat maximum written in DASH
    /// while rates were fetching is written again in fiat. The amount is judged again through the
    /// quote path, so one that fits now is quoted; a debounced input request still to come judges
    /// it itself.
    /// TODO(#1639): an amount judged at the fallback rate is not worked out again when rates land.
    private func observeExchangeRates() {
        exchangerObserver = CurrencyExchanger.shared.addObserver { [weak self] _ in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.exchangeRatesChanged()
                }
            }
        }
    }

    /// Internal for the tests, which cannot make the shared exchanger publish rates.
    func exchangeRatesChanged() {
        guard isOverBalance, !isInputQuotePending else { return }
        scheduleQuoteFetch()
    }

    private func observeCurrencySwitch() {
        $selectedCurrency
            .dropFirst()
            .sink { [weak self] newCurrency in
                guard let self else { return }
                self.isSwitchingCurrency = true
                self.syncInputValueForCurrency(newCurrency)
                self.isSwitchingCurrency = false
                // The inputValue change above triggers the debounced quote refresh automatically.
            }
            .store(in: &cancellables)
    }

    // MARK: - Private: Quote Fetching

    private func scheduleQuoteFetch() {
        let result = validate()
        if case .insufficientBalance = result { isOverBalance = true } else { isOverBalance = false }
        switch result {
        case .empty:
            isLoading = false
            clearQuoteState()
            if !isShowingMaxUnavailable { errorMessage = nil }
        case .exchangeRateUnavailable:
            isLoading = false
            clearQuoteState()
            // Max's reason stays until it is cleared (see `isShowingMaxUnavailable`).
            if !isShowingMaxUnavailable {
                errorMessage = String(localized: "Exchange rate not available",
                    comment: "Dash DEX › Enter amount: error under the amount when no exchange rate is known for the chosen coin.")
            }
        case .insufficientBalance(let available, let reserve):
            isLoading = false
            clearQuoteState(keepingEffectiveSell: effectiveSellSatoshis != nil)
            if !isShowingMaxUnavailable {
                errorMessage = maximumTransactionAmountMessage(
                    requested: UInt64(activeSellSatoshis), available: available, reserve: reserve)
            }
        case .valid(let satoshis):
            isShowingMaxUnavailable = false
            errorMessage = nil
            isLoading = true
            quoteRequestID += 1
            let snapshot = QuoteRequestSnapshot(
                id: quoteRequestID,
                dashSatoshis: satoshis,
                selectedCurrency: selectedCurrency,
                enteredCoinAmount: selectedCurrency.isReceiveTargetMode ? amount.crypto : nil,
                isMaxFromBalance: isMaxFromBalance
            )
            Task { await fetchQuote(snapshot: snapshot) }
        }
    }

    private func fetchQuote(snapshot: QuoteRequestSnapshot) async {
        defer {
            if quoteRequestID == snapshot.id { isLoading = false }
        }
        do {
            let firstQuote = try await swapProvider.fetchIndicativeQuote(
                dashSatoshis: snapshot.dashSatoshis,
                toAsset: coin.swapAsset,
                destination: address
            )
            guard quoteRequestID == snapshot.id else { return }
            if let apiError = firstQuote.error {
                applyQuoteError(apiError)
            } else {
                let resolution = try await resolveQuote(firstQuote, snapshot: snapshot)
                guard quoteRequestID == snapshot.id else { return }
                effectiveSellSatoshis = resolution.effectiveSellSatoshis
                applySuccessfulQuote(resolution.quote)
            }
        } catch {
            guard quoteRequestID == snapshot.id else { return }
            latestQuote = nil
            effectiveSellSatoshis = nil
            receiveAmount = snapshot.selectedCurrency.isReceiveTargetMode && !snapshot.isMaxFromBalance
                ? fixedTargetReceiveAmount
                : nil
            logger.warning("Swap: quote request failed on the amount screen for \(coin.code, privacy: .public): \(error)")
            errorMessage = String(localized: "Amount too small to cover fees",
                comment: "Dash DEX › Enter amount: error message under the amount when no price offer could be got for it, because the swap fees would take more than the amount.")
        }
    }

    // MARK: - Private: Amount Model

    private func updateAmountModel(input: String, currency: CurrencyOption) {
        guard let d = parseInput(input) else {
            // Empty / zero input: reset the model to 0 so the Dash row and receive reflect 0.
            // Otherwise the previous non-zero amount lingers after the user deletes everything.
            amount.setDash(0)
            return
        }
        let decimal = Decimal(d)

        switch currency {
        case .dash:
            amount.setDash(decimal)
        case .fiat:
            amount.setFiat(decimal)
        case .coin:
            guard amount.cryptoFiatRate > 0 else { return }
            amount.setCrypto(decimal)
        }
    }

    private func resolveQuote(_ quote: SwapQuoteResult, snapshot: QuoteRequestSnapshot) async throws -> (quote: SwapQuoteResult, effectiveSellSatoshis: Int64?) {
        if snapshot.isMaxFromBalance {
            return (quote, nil)
        }

        guard snapshot.selectedCurrency.isReceiveTargetMode,
              let enteredCoinAmount = snapshot.enteredCoinAmount,
              enteredCoinAmount > 0,
              let expectedOut = decimalFromBaseUnits(quote.expectedAmountOut),
              expectedOut > 0 else {
            return (quote, nil)
        }

        let firstGuessDash = dashAmount(from: snapshot.dashSatoshis)
        guard firstGuessDash > 0 else {
            return (quote, nil)
        }

        let fee = decimalFromBaseUnits(quote.fees?.total ?? quote.fees?.outbound) ?? 0
        let grossOut = expectedOut + fee
        guard grossOut > 0 else {
            return (quoteWithFixedReceive(quote, enteredCoinAmount: enteredCoinAmount), nil)
        }

        let requiredDash = firstGuessDash * (enteredCoinAmount + fee) / grossOut
        let requiredSellSatoshis = max(1, satoshisRoundedUp(fromDash: requiredDash))
        guard requiredSellSatoshis > 0 else {
            return (quoteWithFixedReceive(quote, enteredCoinAmount: enteredCoinAmount), nil)
        }
        let cappedSellSatoshis = min(requiredSellSatoshis, dashBalance)

        let resolvedQuote: SwapQuoteResult
        if cappedSellSatoshis != snapshot.dashSatoshis {
            let requote = try await swapProvider.fetchIndicativeQuote(
                dashSatoshis: cappedSellSatoshis,
                toAsset: coin.swapAsset,
                destination: address
            )
            if requote.error == nil {
                resolvedQuote = requote
            } else {
                resolvedQuote = quote
            }
        } else {
            resolvedQuote = quote
        }

        return (
            quoteWithFixedReceive(resolvedQuote, enteredCoinAmount: enteredCoinAmount),
            requiredSellSatoshis
        )
    }

    private func quoteWithFixedReceive(_ quote: SwapQuoteResult, enteredCoinAmount: Decimal) -> SwapQuoteResult {
        SwapQuoteResult(
            error: quote.error,
            expectedAmountOut: baseUnitsString(fromHumanAmount: enteredCoinAmount),
            fees: quote.fees,
            inboundAddress: quote.inboundAddress,
            memo: quote.memo,
            executionNetwork: quote.executionNetwork
        )
    }

    private func syncInputValueForCurrency(_ currency: CurrencyOption) {
        switch currency {
        case .dash:
            let dash5 = Self.dashRoundedDown(displayDashAmount)
            inputValue = dash5.isZero ? "" : dash5.formattedDashAmountWithoutCurrencySymbol
        case .fiat:
            guard !amount.fiat.isZero else { inputValue = ""; return }
            let d = (amount.fiat as NSDecimalNumber).doubleValue
            inputValue = String(format: "%.2f", d)
        case .coin:
            if let quotedReceiveInputValue {
                inputValue = quotedReceiveInputValue
                return
            }
            guard !amount.crypto.isZero, amount.cryptoFiatRate > 0 else { inputValue = ""; return }
            inputValue = MayaAmountFormatter.coinDisplayString(amount.crypto)
        }
    }

    private func parseInput(_ value: String) -> Double? {
        let normalized = value.replacingOccurrences(of: ",", with: ".")
        guard let d = Double(normalized), d > 0 else { return nil }
        return d
    }

    private var activeSellSatoshis: Int64 {
        if !isMaxFromBalance, let effectiveSellSatoshis, effectiveSellSatoshis > 0 {
            return effectiveSellSatoshis
        }
        return amount.dashSatoshis
    }

    private var displayDashAmount: Decimal {
        // Enter Amount's "Dash Wallet" row shows the *entered* amount (e.g. $2), not the grossed-up
        // cost — the fee / real spend appear only on the Order Preview. The grossed-up
        // `activeSellSatoshis` still drives the actual swap, balance validation, and the preview.
        dashAmount(from: amount.dashSatoshis)
    }

    private var displayFiatAmount: Decimal {
        displayDashAmount * amount.dashFiatRate
    }

    private var fixedTargetReceiveAmount: String? {
        guard selectedCurrency.isReceiveTargetMode, amount.crypto > 0 else { return nil }
        return "\(MayaAmountFormatter.coinDisplayString(amount.crypto)) \(coin.code)"
    }

    private var quotedReceiveInputValue: String? {
        guard isMaxFromBalance,
              selectedCurrency.isCoinInput,
              let latestQuote,
              let expectedOut = decimalFromBaseUnits(latestQuote.expectedAmountOut),
              expectedOut > 0 else {
            return nil
        }
        return MayaAmountFormatter.coinDisplayString(expectedOut)
    }

    private func dashAmount(from satoshis: Int64) -> Decimal {
        Decimal(satoshis) / Decimal(100_000_000)
    }

    private func satoshisRoundedUp(fromDash dash: Decimal) -> Int64 {
        guard dash > 0 else { return 0 }
        var scaled = dash * Decimal(100_000_000)
        var rounded = Decimal()
        NSDecimalRound(&rounded, &scaled, 0, .up)
        return NSDecimalNumber(decimal: rounded).int64Value
    }

    private func decimalFromBaseUnits(_ raw: String?) -> Decimal? {
        guard let raw,
              let decimal = Decimal(string: raw) else {
            return nil
        }
        return decimal / Decimal(100_000_000)
    }

    private func baseUnitsString(fromHumanAmount amount: Decimal) -> String {
        var scaled = amount * Decimal(100_000_000)
        var rounded = Decimal()
        NSDecimalRound(&rounded, &scaled, 0, .plain)
        return NSDecimalNumber(decimal: rounded).stringValue
    }

    private func syncCoinInputToQuotedReceiveIfNeeded(_ quote: SwapQuoteResult) {
        guard isMaxFromBalance,
              selectedCurrency.isCoinInput,
              let expectedOut = decimalFromBaseUnits(quote.expectedAmountOut),
              expectedOut > 0 else {
            return
        }

        let displayValue = MayaAmountFormatter.coinDisplayString(expectedOut)
        guard inputValue != displayValue else { return }

        isSyncingQuotedInput = true
        suppressNextDebouncedQuoteFetch = true
        inputValue = displayValue
        isSyncingQuotedInput = false
    }

    // MARK: - Private: Input Sanitization

    /// Normalizes a raw keyboard string before it reaches the amount model.
    /// Rules:
    ///   - Leading zeros stripped from the integer part: "01" → "1", but "0." and "0.12" stay.
    ///   - Decimal precision capped: fiat → 2 places, dash/crypto → 5 places.
    ///   - Empty string and in-progress decimals (e.g. "0.") pass through unchanged.
    /// Dash on the convert screen is shown to at most 5 decimals. Rounds DOWN so a displayed or
    /// Max value never exceeds the real wallet amount.
    static func dashRoundedDown(_ value: Decimal) -> Decimal {
        var input = value
        var result = Decimal()
        NSDecimalRound(&result, &input, 5, .down)
        return result
    }

    private static func sanitize(_ raw: String, currency: CurrencyOption) -> String {
        guard !raw.isEmpty else { return raw }

        let s = raw.replacingOccurrences(of: ",", with: ".")
        let maxDecimals: Int
        switch currency {
        case .fiat: maxDecimals = 2
        case .dash: maxDecimals = 5
        case .coin: maxDecimals = 5
        }

        if let dotRange = s.range(of: ".") {
            let intPart = String(s[s.startIndex..<dotRange.lowerBound])
            let decPart = String(s[dotRange.upperBound...].prefix(maxDecimals))
            return normalizeLeadingZeros(intPart) + "." + decPart
        }
        return normalizeLeadingZeros(s)
    }

    private static func normalizeLeadingZeros(_ s: String) -> String {
        if s.isEmpty { return "0" }
        var result = s
        while result.count > 1, result.hasPrefix("0") { result.removeFirst() }
        return result
    }
}

private extension CurrencyOption {
    var isReceiveTargetMode: Bool {
        isCoinInput || isFiat
    }
}

extension SwapConvertViewModel {
    /// The message for an amount above what the wallet can spend: when the amount fits once
    /// incoming funds confirm, that, at any ceiling, as the Send screen's typed-amount gate says it
    /// (Max asks for 0, which always fits, so it never gets it); else when the ceiling rounds to
    /// nothing Max could fill in, the reason, where "Max 0 DASH" would read as a limit on the swap
    /// rather than as why Convert is disabled; else the short "Max …" form.
    static func overBalanceMessage(
        availableDuffs: UInt64,
        zeroReason: () -> String,
        confirming: () -> String?,
        maximum: () -> String?
    ) -> String? {
        if let confirming = confirming() { return confirming }
        // The same rounding as Max: a maximum the field cannot hold is nothing to spend.
        guard fieldCanHold(duffs: availableDuffs) else { return zeroReason() }
        return maximum()
    }

    /// Whether the DASH field can hold any of `duffs`: Max fills the balance rounded down to its
    /// 5 decimals, so less than 0.00001 DASH is nothing Max can fill in, and the over-limit and
    /// still-confirming messages count such a ceiling as nothing to spend.
    /// TODO(#1639): a typed coin or fiat amount below 0.00001 DASH is still judged and quoted.
    static func fieldCanHold(duffs: UInt64) -> Bool {
        dashRoundedDown(duffs.dashAmount) > 0
    }

    /// The ceiling the still-confirming message counts as usable now: one the field cannot hold is
    /// nothing usable yet.
    static func usableCeiling(_ duffs: UInt64) -> UInt64 {
        fieldCanHold(duffs: duffs) ? duffs : 0
    }

    /// Whether a written amount has no non-zero digit: a maximum that rounds to "0" or "$0.00",
    /// or a status text such as "Fetching rates…" in place of an amount.
    static func showsNoAmount(_ text: String) -> Bool {
        !text.contains { ($0.wholeNumberValue ?? 0) > 0 }
    }
}

private extension SwapConvertViewModel {
    /// Why Max has nothing to fill in: the Send screen's reasons; a dust balance that rounds to
    /// nothing counts as one the fee reserve leaves nothing of.
    func maxUnavailableMessage() -> String? {
        maximumTransactionAmountMessage(requested: 0, available: 0, reserve: 0)
    }

    /// `available` and `reserve` are the spendable ceiling and the fee reserve it held back, which
    /// the caller already read: each read scans the wallet's coins.
    func maximumTransactionAmountMessage(requested: UInt64, available: UInt64, reserve: UInt64) -> String? {
        Self.overBalanceMessage(
            availableDuffs: available,
            zeroReason: {
                // The same reasons, in the same words, as Max on the Send screen: an empty
                // balance, funds still confirming, only mixed coins, or a balance under the fee.
                // Without a balance snapshot none of them is known.
                let state = SwiftDashSDKWalletState.shared
                guard let balance = state.balance else {
                    return String(localized: "Balance unavailable",
                        comment: "Dash DEX › Sell Dash › Enter amount: shown when Max cannot fill in an amount because the wallet balance is not known yet.")
                }
                return InternalTransferViewModel.coreZeroMaxMessage(
                    totalDuffs: balance.total,
                    confirmedSpendableDuffs: balance.spendable,
                    excludedFromPoolDuffs: state.excludedFromSendPoolDuffs)
            },
            confirming: {
                // The Send screen's gate on a typed amount: above the ceiling, but covered once
                // the send pool's incoming coins confirm.
                guard case .confirming(let duffs) = SwiftDashSDKWalletState.shared.sendVerdict(
                    requestedDuffs: requested,
                    ceilingDuffs: available,
                    reserveDuffs: reserve)
                else { return nil }
                return SendAmountError.stillConfirming(
                    duffs, ceilingDuffs: Self.usableCeiling(available)).errorDescription
            },
            maximum: { shortMaximumMessage(available: available) })
    }

    func shortMaximumMessage(available: UInt64) -> String? {
        let dashText = "\(available.formattedDashAmountWithoutCurrencySymbol) DASH"
        let amountText: String
        // A fiat or coin maximum that rounds to zero, or cannot be written yet, would read as
        // nothing to spend: say it in DASH.
        switch selectedCurrency {
        case .fiat:
            let fiatText = fiatText(forDuffs: available)
            amountText = Self.showsNoAmount(fiatText) ? dashText : fiatText
        case .dash:
            amountText = dashText
        case .coin:
            // No pool rate yet: the maximum can only be said in DASH.
            guard amount.cryptoDashRate > 0 else {
                amountText = dashText
                break
            }

            let dashBalanceDecimal = Decimal(available) / Decimal(100_000_000)
            let maxCoinAmount = dashBalanceDecimal * amount.cryptoDashRate
            let formatted = MayaAmountFormatter.coinDisplayString(maxCoinAmount)
            amountText = Self.showsNoAmount(formatted) ? dashText : "\(formatted) \(coin.code)"
        }

        // Short form per the redesign, e.g. "Max $205.32" — mirrors Android's
        // `maya_max_amount_error` (Figma 24034:44864), which replaced the long
        // "The maximum transaction amount is …" sentence on this screen.
        return String(localized: "Max \(amountText)",
            comment: "Dash DEX › Convert: error under an amount above the maximum. Max = maximum. %@ = the maximum in the entered currency (e.g. $205.32, 1.25 DASH, 0.5 BTC).")
    }
}
