//
//  SwapConvertOverBalanceMessageTests.swift
//  DashWalletTests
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
//

import Combine
import DashUIKit
import XCTest
@testable import dashpay

/// The Dash DEX amount screen's message for an amount above the spendable balance.
@MainActor
final class SwapConvertOverBalanceMessageTests: XCTestCase {

    func testNothingToSpendGivesTheReason() {
        var askedForMaximum = false
        let message = SwapConvertViewModel.overBalanceMessage(
            availableDuffs: 0,
            zeroReason: { "Your Core balance is empty." },
            confirming: { nil },
            maximum: {
                askedForMaximum = true
                return "Max 0 DASH"
            })
        XCTAssertEqual(message, "Your Core balance is empty.")
        XCTAssertFalse(askedForMaximum)
    }

    func testABalanceKeepsTheShortMaximum() {
        let message = SwapConvertViewModel.overBalanceMessage(
            availableDuffs: 1_000,
            zeroReason: { XCTFail("A balance has no zero reason"); return "" },
            confirming: { nil },
            maximum: { "Max 0.00001 DASH" })
        XCTAssertEqual(message, "Max 0.00001 DASH")
    }

    /// A dust balance below the field's 0.00001 DASH is nothing to spend, as for Max.
    func testADustBalanceGivesTheReason() {
        let message = SwapConvertViewModel.overBalanceMessage(
            availableDuffs: 999,
            zeroReason: { "The fee is more than the balance." },
            confirming: { nil },
            maximum: { XCTFail("Dust has no maximum"); return "Max 0.00000999 DASH" })
        XCTAssertEqual(message, "The fee is more than the balance.")
    }

    /// At any ceiling, zero or dust included, an amount that fits once incoming funds confirm
    /// says so, as the Send screen's gate does for a typed amount.
    func testAnyCeilingKeepsTheConfirmingVerdict() {
        for ceiling: UInt64 in [0, 999] {
            let message = SwapConvertViewModel.overBalanceMessage(
                availableDuffs: ceiling,
                zeroReason: { XCTFail("A confirming amount has no zero reason"); return "" },
                confirming: { "1 DASH is still confirming." },
                maximum: { XCTFail("No maximum"); return "" })
            XCTAssertEqual(message, "1 DASH is still confirming.", "ceiling \(ceiling)")
        }
    }

    /// The field holds 0.00001 DASH and more; below that the still-confirming message counts
    /// nothing as usable now.
    func testTheFieldHoldsFromOneThousandDuffs() {
        for (duffs, holds) in [(UInt64(0), false), (545, false), (546, false), (999, false), (1_000, true)] {
            XCTAssertEqual(SwapConvertViewModel.fieldCanHold(duffs: duffs), holds, "\(duffs)")
            XCTAssertEqual(SwapConvertViewModel.usableCeiling(duffs), holds ? duffs : 0, "\(duffs)")
        }
    }

    /// An amount above a non-zero ceiling that fits once incoming funds confirm says so, as the
    /// Send screen's gate does, rather than "Max …".
    func testAnAmountThatFitsOnceFundsConfirmSaysSo() {
        let message = SwapConvertViewModel.overBalanceMessage(
            availableDuffs: 10_000_000,
            zeroReason: { XCTFail("A balance has no zero reason"); return "" },
            confirming: { "5 DASH is still confirming." },
            maximum: { XCTFail("A confirming amount has no maximum"); return "Max 0.1 DASH" })
        XCTAssertEqual(message, "5 DASH is still confirming.")
    }

    /// A fiat or coin maximum written as zero is replaced by the DASH maximum.
    func testAnAmountWrittenAsZeroShowsNoAmount() {
        for text in ["0", "0.00000", "$0.00", "0,00 UAH", "UAH 0.00", "Fetching rates…", "٠٫٠٠"] {
            XCTAssertTrue(SwapConvertViewModel.showsNoAmount(text), text)
        }
        for text in ["0.00001", "$0.01", "1", "0,10 UAH", "٠٫١"] {
            XCTAssertFalse(SwapConvertViewModel.showsNoAmount(text), text)
        }
    }

    /// A change of funds re-checks an amount above the old funds or one the new funds no longer
    /// cover, and leaves it to a debounced input request that is still to come, so one input gets
    /// one quote request.
    func testAChangeOfFundsRequestsAQuoteOnlyWithoutAPendingInputRequest() {
        func requests(over: Bool, pending: Bool, exceeds: Bool) -> Bool {
            SwapConvertViewModel.spendableFundsChangeRequestsQuote(
                isOverBalance: over, isInputQuotePending: pending, exceedsFunds: { exceeds })
        }
        XCTAssertTrue(requests(over: true, pending: false, exceeds: true))
        XCTAssertTrue(requests(over: true, pending: false, exceeds: false))
        XCTAssertTrue(requests(over: false, pending: false, exceeds: true), "funds dropped below a fitting amount")
        XCTAssertFalse(requests(over: false, pending: false, exceeds: false), "a fitting amount keeps its quote")
        XCTAssertFalse(requests(over: true, pending: true, exceeds: true))
        XCTAssertFalse(requests(over: false, pending: true, exceeds: true))
    }
}

/// The view model's wiring: the input and funds observers, Max, and the quote requests they make,
/// driven through an injected quote provider and the wallet state's balance publication.
@MainActor
final class SwapConvertViewModelFundsTests: XCTestCase {

    private let state = SwiftDashSDKWalletState.shared

    /// A wallet bound in the host app publishes its own pooled figure, which caps the funds these
    /// tests set: they run on a host without one, as on CI's fresh simulator. The shared state is
    /// cleared only once the skip check passed: XCTest calls teardown for a skipped test too.
    override func setUpWithError() throws {
        try XCTSkipIf(SwiftDashSDKHost.shared.wallet != nil, "the host app has a wallet bound")
        state.clearAllState()
        addTeardownBlock { @MainActor [state] in state.clearAllState() }
    }

    func testMaxOnAnEmptyWalletGivesTheReasonAndKeepsIt() async {
        state.applyBalanceOnMainActor(WalletBalance())
        let provider = ScriptedQuoteProvider()
        let model = makeModel(provider: provider)

        model.setMax()
        let reason = InternalTransferViewModel.coreZeroMaxMessage(
            totalDuffs: 0, confirmedSpendableDuffs: 0, excludedFromPoolDuffs: state.excludedFromSendPoolDuffs)
        XCTAssertEqual(model.errorMessage, reason)

        // The pool rate landing checks the empty field, and the input debounce passes: neither
        // clears it. The next input does.
        await waitForCoinRate(provider)
        await sleep(milliseconds: 700)
        XCTAssertEqual(model.errorMessage, reason)
        XCTAssertTrue(model.isShowingMaxUnavailable, "the empty field shows it")
        model.setInput("")
        XCTAssertNil(model.errorMessage)
        XCTAssertFalse(model.isShowingMaxUnavailable)
    }

    /// thepastaclaw/CodeRabbit: a programmatic write of the field (a currency switch, the pool rate
    /// landing in coin mode) does not clear Max's reason.
    func testMaxReasonSurvivesACurrencySwitchAndThePoolRateInCoinMode() async {
        state.applyBalanceOnMainActor(WalletBalance())
        let provider = ScriptedQuoteProvider()
        provider.holdPools = true
        let model = makeModel(provider: provider)
        model.selectedCurrency = .coin(model.coin.code)

        model.setMax()
        let reason = model.errorMessage
        XCTAssertNotNil(reason)
        model.selectedCurrency = .dash
        model.selectedCurrency = .coin(model.coin.code)
        provider.holdPools = false
        await waitForCoinRate(provider)
        await sleep(milliseconds: 700)
        XCTAssertEqual(model.errorMessage, reason)
        XCTAssertTrue(model.isShowingMaxUnavailable)
    }

    /// A quote in flight for a typed amount when Max finds nothing is dropped: its answer does not
    /// replace the reason, and no spinner hides it.
    func testMaxOnAnEmptyWalletDropsAQuoteInFlight() async {
        state.applyBalanceOnMainActor(WalletBalance(confirmed: 1_000_000_000))
        let provider = ScriptedQuoteProvider()
        let model = makeModel(provider: provider)
        model.selectedCurrency = .dash
        provider.holdQuotes = true
        provider.failQuotes = true
        model.setInput("5")
        await waitUntil { provider.quoteCount == 1 }

        state.applyBalanceOnMainActor(WalletBalance())
        model.setMax()
        let reason = model.errorMessage
        XCTAssertNotNil(reason)
        XCTAssertFalse(model.isLoading)
        provider.holdQuotes = false
        await sleep(milliseconds: 200)
        XCTAssertEqual(model.errorMessage, reason)
    }

    /// UI lane: an edit's debounced request still to come when Max finds nothing does not replace
    /// the reason ("Exchange rate not available" for a coin amount without a pool rate): the quote
    /// checks keep it.
    func testMaxReasonIsNotReplacedByTheDebounceOfAnEditJustBefore() async {
        state.applyBalanceOnMainActor(WalletBalance())
        let provider = ScriptedQuoteProvider()
        provider.priceUSD = "0"
        let model = makeModel(provider: provider)
        await waitForCoinRate(provider)
        model.selectedCurrency = .coin(model.coin.code)
        model.setInput("5")
        model.setMax()
        let reason = model.errorMessage
        XCTAssertNotNil(reason)
        await sleep(milliseconds: 700)
        XCTAssertEqual(model.errorMessage, reason)
    }

    /// Concurrency lane: after Max on a typed amount, a currency switch whose debounce finds no pool
    /// rate keeps the reason.
    func testMaxReasonSurvivesASwitchToAnUnjudgeableCurrency() async {
        state.applyBalanceOnMainActor(WalletBalance())
        let provider = ScriptedQuoteProvider()
        provider.priceUSD = "0"
        let model = makeModel(provider: provider)
        await waitForCoinRate(provider)
        model.selectedCurrency = .dash
        model.setInput("5")
        await sleep(milliseconds: 700)
        model.setMax()
        let reason = model.errorMessage
        model.selectedCurrency = .fiat(model.currentFiatCurrency)
        await sleep(milliseconds: 700)
        XCTAssertEqual(model.errorMessage, reason)
    }

    /// Funds that arrive while Max holds an edit's debounced request quote the edited amount once.
    func testFundsArrivingAfterMaxTookOverAnEditQuoteTheAmount() async {
        state.applyBalanceOnMainActor(WalletBalance())
        let provider = ScriptedQuoteProvider()
        let model = makeModel(provider: provider)
        await waitForCoinRate(provider)
        model.selectedCurrency = .dash
        model.setInput("5")
        model.setMax()
        state.applyBalanceOnMainActor(WalletBalance(confirmed: 1_000_000_000))
        await waitUntil { model.canOpenOrderPreview }
        await sleep(milliseconds: 700)
        XCTAssertTrue(model.canOpenOrderPreview)
        XCTAssertEqual(provider.quoteCount, 1)
    }

    /// Funds arriving in two steps within an edit's debounce after Max: the first (still too
    /// little) takes the debounce over; the second, which covers the amount, is judged and quoted
    /// once rather than left to the swallowed debounce.
    func testFundsArrivingInTwoStepsAfterMaxQuoteTheAmount() async throws {
        state.applyBalanceOnMainActor(WalletBalance())
        let provider = ScriptedQuoteProvider()
        let model = makeModel(provider: provider)
        await waitForCoinRate(provider)
        model.selectedCurrency = .dash
        let start = ContinuousClock.now
        model.setInput("5")
        model.setMax()
        state.applyBalanceOnMainActor(WalletBalance(confirmed: 100_000_000))
        await waitUntil { !model.isShowingMaxUnavailable }
        XCTAssertNotNil(model.errorMessage, "5 DASH is above 1 DASH")
        XCTAssertEqual(provider.quoteCount, 0)
        state.applyBalanceOnMainActor(WalletBalance(confirmed: 1_000_000_000))
        let secondStep = ContinuousClock.now - start
        try XCTSkipIf(secondStep > .milliseconds(400), "the second step missed the debounce window")
        await waitUntil { model.canOpenOrderPreview }
        await sleep(milliseconds: 700)
        XCTAssertNil(model.errorMessage)
        XCTAssertTrue(model.canOpenOrderPreview)
        XCTAssertEqual(provider.quoteCount, 1)
    }

    /// After Max filled an amount and funds dropped to zero, Max empties the field: the earlier
    /// fill is no longer the maximum, and funds that come back quote nothing until the next input.
    func testMaxOnAnEmptyWalletEmptiesAnEarlierMaxFill() async {
        state.applyBalanceOnMainActor(WalletBalance(confirmed: 1_000_000_000))
        let provider = ScriptedQuoteProvider()
        let model = makeModel(provider: provider)
        await waitForCoinRate(provider)
        model.selectedCurrency = .coin(model.coin.code)
        model.setMax()
        await waitUntil { model.inputValue == quotedCoinAmount && model.canOpenOrderPreview }
        let quotes = provider.quoteCount

        state.applyBalanceOnMainActor(WalletBalance())
        await waitUntil { model.errorMessage != nil }
        model.setMax()
        XCTAssertEqual(model.inputValue, "")
        XCTAssertTrue(model.enteredAmountIsZero)
        XCTAssertTrue(model.isShowingMaxUnavailable)
        await sleep(milliseconds: 700)
        XCTAssertTrue(model.isShowingMaxUnavailable, "the field's debounce keeps the reason")

        state.applyBalanceOnMainActor(WalletBalance(confirmed: 1_200_000_000))
        await waitUntil { !model.isShowingMaxUnavailable }
        await sleep(milliseconds: 100)
        XCTAssertNil(model.errorMessage)
        XCTAssertFalse(model.canOpenOrderPreview)
        XCTAssertEqual(provider.quoteCount, quotes, "nothing is quoted for an empty field")
    }

    /// A dust balance that rounds to nothing at the field's precision gives Max's reason, not an
    /// empty field without one, and dust that arrives does not clear the reason.
    func testMaxOnADustBalanceGivesTheReason() async {
        state.applyBalanceOnMainActor(WalletBalance())
        let model = makeModel(provider: ScriptedQuoteProvider())
        model.selectedCurrency = .dash
        model.setMax()
        XCTAssertTrue(model.isShowingMaxUnavailable)

        // Above the fee reserve by less than the field's 0.00001 DASH.
        state.applyBalanceOnMainActor(WalletBalance(confirmed: WalletBalance.sendFeeReserveDuffs + 500))
        await sleep(milliseconds: 100)
        let dust = state.feeAwareMaxSendable()
        XCTAssertTrue(dust > 0 && dust < 1_000, "the test needs a dust Max, got \(dust) duffs")
        XCTAssertTrue(model.isShowingMaxUnavailable, "dust does not clear the reason")
        model.setMax()
        XCTAssertEqual(model.inputValue, "")
        XCTAssertTrue(model.isShowingMaxUnavailable)
        XCTAssertNotNil(model.errorMessage)
    }

    /// A typed coin amount (not a Max fill) survives Max with nothing to spend, and an earlier
    /// DASH Max fill is emptied as the coin one is.
    func testMaxOnAnEmptyWalletKeepsATypedAmountAndEmptiesADashFill() async {
        state.applyBalanceOnMainActor(WalletBalance(confirmed: 1_000_000_000))
        let provider = ScriptedQuoteProvider()
        let model = makeModel(provider: provider)
        await waitForCoinRate(provider)
        model.selectedCurrency = .dash
        model.setMax()
        await waitUntil { model.canOpenOrderPreview }
        state.applyBalanceOnMainActor(WalletBalance())
        await waitUntil { model.errorMessage != nil }
        model.setMax()
        XCTAssertEqual(model.inputValue, "", "the DASH Max fill is emptied")

        model.selectedCurrency = .coin(model.coin.code)
        model.setInput("1")
        model.setMax()
        XCTAssertEqual(model.inputValue, "1", "a typed coin amount is kept")
        XCTAssertTrue(model.isShowingMaxUnavailable)
    }

    /// Funds that arrive take Max's reason away: it no longer holds.
    func testMaxReasonGoesWhenFundsArrive() async {
        state.applyBalanceOnMainActor(WalletBalance())
        let model = makeModel(provider: ScriptedQuoteProvider())
        model.setMax()
        XCTAssertTrue(model.isShowingMaxUnavailable)

        state.applyBalanceOnMainActor(WalletBalance(confirmed: 1_000_000_000))
        await waitUntil { !model.isShowingMaxUnavailable }
        XCTAssertFalse(model.isShowingMaxUnavailable)
        XCTAssertNil(model.errorMessage)
    }

    /// thepastaclaw, the debounce after a Max quote: an edit within 500 ms of the quote writing
    /// the coin amount gets its own quote.
    func testAnEditJustAfterMaxWritesTheCoinAmountIsQuoted() async {
        state.applyBalanceOnMainActor(WalletBalance(confirmed: 1_000_000_000))
        let provider = ScriptedQuoteProvider()
        let model = makeModel(provider: provider)
        await waitForCoinRate(provider)
        model.selectedCurrency = .coin(model.coin.code)

        model.setMax()
        await waitUntil { provider.quoteCount == 1 && model.canOpenOrderPreview }
        XCTAssertEqual(model.inputValue, quotedCoinAmount, "the Max quote wrote the coin amount")

        // A coin amount is quoted, then re-quoted for the DASH that buys it: more than one request.
        model.setInput("0.5")
        await waitUntil { provider.quoteCount > 1 && model.canOpenOrderPreview }
        XCTAssertGreaterThan(provider.quoteCount, 1, "the edit was quoted")
        XCTAssertNil(model.errorMessage)
        XCTAssertTrue(model.canOpenOrderPreview)
    }

    /// thepastaclaw, the funds recheck: after the Max quote writes the coin amount, funds drop and
    /// come back. Convert opens again without an edit. (A drop while the Max quote is still in
    /// flight is `testAQuoteInFlightWhenFundsDropIsNotApplied`.)
    func testFundsThatRecoverDuringASuppressedDebounceReopenConvert() async {
        state.applyBalanceOnMainActor(WalletBalance(confirmed: 1_000_000_000))
        let provider = ScriptedQuoteProvider()
        let model = makeModel(provider: provider)
        await waitForCoinRate(provider)
        model.selectedCurrency = .coin(model.coin.code)

        model.setMax()
        await waitUntil { model.inputValue == quotedCoinAmount && model.canOpenOrderPreview }
        state.applyBalanceOnMainActor(WalletBalance(confirmed: 500_000_000))
        await waitUntil { model.errorMessage != nil }
        XCTAssertFalse(model.canOpenOrderPreview, "the Max amount is above the lowered funds")

        state.applyBalanceOnMainActor(WalletBalance(confirmed: 1_000_000_000))
        await waitUntil { model.errorMessage == nil && model.canOpenOrderPreview }
        XCTAssertNil(model.errorMessage)
        XCTAssertTrue(model.canOpenOrderPreview)
    }

    /// thepastaclaw/CodeRabbit: a quote request in flight when funds drop below the amount is not
    /// applied when it answers: its failure does not replace the funds message.
    func testAQuoteInFlightWhenFundsDropIsNotApplied() async {
        state.applyBalanceOnMainActor(WalletBalance(confirmed: 1_000_000_000))
        let provider = ScriptedQuoteProvider()
        let model = makeModel(provider: provider)
        model.selectedCurrency = .dash
        provider.holdQuotes = true
        provider.failQuotes = true
        model.setInput("5")
        await waitUntil { provider.quoteCount == 1 }

        state.applyBalanceOnMainActor(WalletBalance(confirmed: 100_000_000))
        await waitUntil { model.errorMessage != nil }
        let fundsMessage = model.errorMessage
        XCTAssertNotNil(fundsMessage)
        provider.holdQuotes = false
        await sleep(milliseconds: 200)
        XCTAssertEqual(model.errorMessage, fundsMessage)
        XCTAssertFalse(model.isLoading)
    }

    /// An edit while a quote is in flight drops that request: its answer is not shown for the
    /// new amount.
    func testAQuoteInFlightForAnEarlierAmountIsNotApplied() async {
        state.applyBalanceOnMainActor(WalletBalance(confirmed: 1_000_000_000))
        let provider = ScriptedQuoteProvider()
        let model = makeModel(provider: provider)
        await waitForCoinRate(provider)
        model.selectedCurrency = .dash
        provider.holdQuotes = true
        model.setInput("5")
        await waitUntil { provider.quoteCount == 1 }

        model.setInput("4")
        provider.holdQuotes = false
        await sleep(milliseconds: 100)
        XCTAssertNil(model.receiveAmount, "the answer for 5 DASH is not shown under 4")
        XCTAssertFalse(model.canOpenOrderPreview)
        await waitUntil { model.canOpenOrderPreview }
        XCTAssertEqual(provider.quoteCount, 2, "4 DASH got its own quote")
    }

    /// thepastaclaw/CodeRabbit: rates that land for an amount found above the funds judge it again
    /// through the quote path, so an amount that fits now is quoted once, not left without a quote.
    func testRatesLandingForAnAmountThatNowFitsRequestOneQuote() async {
        state.applyBalanceOnMainActor(WalletBalance(confirmed: 100_000_000))
        let provider = ScriptedQuoteProvider()
        let model = makeModel(provider: provider)
        await waitForCoinRate(provider)
        model.selectedCurrency = .dash
        model.setInput("5")
        await sleep(milliseconds: 700)
        XCTAssertNotNil(model.errorMessage)
        XCTAssertEqual(provider.quoteCount, 0)

        state.applyBalanceOnMainActor(WalletBalance(confirmed: 1_000_000_000))
        model.exchangeRatesChanged()
        await waitUntil { model.canOpenOrderPreview }
        await sleep(milliseconds: 100)
        XCTAssertTrue(model.canOpenOrderPreview)
        XCTAssertEqual(provider.quoteCount, 1, "the funds observer does not request it a second time")
    }

    /// CodeRabbit: an over-limit amount that is deleted leaves nothing behind: no message comes
    /// back with a rate or funds update, and the model no longer holds the amount.
    func testADeletedOverLimitAmountLeavesNothingBehind() async {
        state.applyBalanceOnMainActor(WalletBalance(confirmed: 100_000_000))
        let provider = ScriptedQuoteProvider()
        let model = makeModel(provider: provider)
        await waitForCoinRate(provider)
        model.selectedCurrency = .dash
        model.setInput("5")
        await sleep(milliseconds: 700)
        XCTAssertNotNil(model.errorMessage)
        model.setInput("")
        XCTAssertTrue(model.enteredAmountIsZero, "the source row does not keep the deleted 5 DASH")
        await sleep(milliseconds: 700)
        model.exchangeRatesChanged()
        state.applyBalanceOnMainActor(WalletBalance(confirmed: 50_000_000))
        await sleep(milliseconds: 100)
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(provider.quoteCount, 0)
        model.selectedCurrency = .fiat(model.currentFiatCurrency)
        XCTAssertEqual(model.inputValue, "", "a currency switch does not write the deleted amount back")
    }

    /// Funds that drop below an amount that fitted take its quote away and say so.
    func testFundsThatDropBelowAFittingAmountCloseConvert() async {
        state.applyBalanceOnMainActor(WalletBalance(confirmed: 1_000_000_000))
        let provider = ScriptedQuoteProvider()
        let model = makeModel(provider: provider)
        model.selectedCurrency = .dash
        model.setInput("5")
        await waitUntil { model.canOpenOrderPreview }

        state.applyBalanceOnMainActor(WalletBalance(confirmed: 100_000_000))
        await waitUntil { model.errorMessage != nil }
        XCTAssertNotNil(model.errorMessage)
        XCTAssertFalse(model.canOpenOrderPreview)
    }

    /// thepastaclaw: coin input without a pool rate cannot be judged, so the previous DASH amount
    /// gives no funds message; the missing rate is named instead.
    func testACoinAmountWithoutARateGetsNoFundsVerdict() async {
        state.applyBalanceOnMainActor(WalletBalance(confirmed: 100_000_000))
        let provider = ScriptedQuoteProvider()
        provider.priceUSD = "0"
        let model = makeModel(provider: provider)
        model.selectedCurrency = .dash
        model.setInput("50")
        XCTAssertNotNil(model.errorMessage)

        model.selectedCurrency = .coin(model.coin.code)
        model.setInput("5")
        XCTAssertNil(model.errorMessage, "the 50 DASH from before is not judged as the coin amount")
        await waitUntil { model.errorMessage != nil }
        XCTAssertEqual(model.errorMessage, String(localized: "Exchange rate not available", comment: "Dash DEX"))
    }

    // MARK: - Helpers

    private func makeModel(provider: ScriptedQuoteProvider) -> SwapConvertViewModel {
        let model = SwapConvertViewModel(
            coin: SwapCryptoCurrency.supportedCoins[0], address: "x", swapProvider: provider, networkStatus: AlwaysOnline())
        addTeardownBlock { withExtendedLifetime(model) {} }
        return model
    }

    /// What the scripted quote's 1 coin reads as in the coin input.
    private var quotedCoinAmount: String {
        MayaAmountFormatter.coinDisplayString(1)
    }

    private func waitForCoinRate(_ provider: ScriptedQuoteProvider) async {
        await waitUntil { provider.poolsFetched }
        await sleep(milliseconds: 50)
    }

    private func waitUntil(timeout: Int = 3000, _ condition: () -> Bool) async {
        var waited = 0
        while !condition(), waited < timeout {
            await sleep(milliseconds: 20)
            waited += 20
        }
    }

    private func sleep(milliseconds: Int) async {
        try? await _Concurrency.Task.sleep(for: .milliseconds(milliseconds))
    }
}

/// Quotes 1 coin for any amount; `holdQuotes` keeps a request in flight until it is cleared.
private final class ScriptedQuoteProvider: SwapProvider, @unchecked Sendable {
    // The provider's calls run off the main actor while the test sets and polls these.
    private let lock = NSLock()
    private var _quoteCount = 0
    private var _poolsFetched = false
    private var _holdQuotes = false
    private var _holdPools = false
    private var _failQuotes = false
    private var _priceUSD = "2"
    private func locked<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }

    var quoteCount: Int { locked { _quoteCount } }
    var poolsFetched: Bool { locked { _poolsFetched } }
    var holdQuotes: Bool { get { locked { _holdQuotes } } set { locked { _holdQuotes = newValue } } }
    var holdPools: Bool { get { locked { _holdPools } } set { locked { _holdPools = newValue } } }
    var failQuotes: Bool { get { locked { _failQuotes } } set { locked { _failQuotes = newValue } } }
    var priceUSD: String { get { locked { _priceUSD } } set { locked { _priceUSD = newValue } } }

    var displayName: String { "Scripted" }
    var routeAvailabilityChanges: AnyPublisher<SwapDirection, Never> { Empty().eraseToAnyPublisher() }

    func fetchPools() async throws -> [SwapPool] {
        while holdPools {
            try await _Concurrency.Task.sleep(for: .milliseconds(10))
        }
        defer { locked { _poolsFetched = true } }
        return SwapCryptoCurrency.supportedCoins.map { SwapPool(asset: $0.swapAsset, status: "available", assetPriceUSD: priceUSD) }
    }
    func fetchInboundAddresses() async throws -> [SwapInboundAddress] { [] }
    func validateAddress(destination: String, toAsset: String) async -> String? { nil }
    func fetchQuote(
        dashSatoshis: Int64, toAsset: String, destination: String, origin: SwapActionOrigin
    ) async throws -> SwapQuoteResult {
        locked { _quoteCount += 1 }
        while holdQuotes {
            try await _Concurrency.Task.sleep(for: .milliseconds(10))
        }
        if failQuotes { throw SwapProviderError.unsupportedBuyOrder }
        return SwapQuoteResult(
            error: nil, expectedAmountOut: "100000000", fees: nil, inboundAddress: nil, memo: nil, executionNetwork: nil)
    }
    func validateBuyOrder(sellAsset: String, sellAmount: String, refundAddress: String) async throws {}
    func fetchSwapStatus(txid: String, depositAddress: String?) async throws -> SwapStatusResult {
        throw SwapProviderError.unsupportedBuyOrder
    }
}

private final class AlwaysOnline: NetworkStatusProviding {
    var currentStatus: NetworkStatus { .online }
    var isOnline: Bool { true }
    var statusPublisher: AnyPublisher<NetworkStatus, Never> { Empty().eraseToAnyPublisher() }
}
