//
//  GiftCardCurrencyTests.swift
//  DashWalletTests
//
//  A CTX gift card is priced in its merchant's currency and paid in Dash. These tests pin the
//  money rules of that currency: which codes are usable, how amounts are written for display
//  and for an order, which merchant load names the currency, and what a CTX order may be.
//

import XCTest
@testable import dashpay

final class GiftCardCurrencyTests: XCTestCase {

    private let enUS = Locale(identifier: "en_US")
    private let enGB = Locale(identifier: "en_GB")
    private let deDE = Locale(identifier: "de_DE")
    private let arSA = Locale(identifier: "ar_SA")

    private func decimal(_ string: String) -> Decimal {
        Decimal(string: string, locale: Locale(identifier: "en_US_POSIX"))!
    }

    // MARK: - The currency code

    func testACodeInUseIsNormalizedToUpperCase() {
        XCTAssertEqual(GiftCardCurrency.normalize("USD"), "USD")
        XCTAssertEqual(GiftCardCurrency.normalize(" gbp\n"), "GBP")
        for code in ["EUR", "CAD", "AED", "INR", "JPY", "KWD", "MXN", "SAR", "AUD", "TRY", "QAR", "HUF"] {
            XCTAssertEqual(GiftCardCurrency.normalize(code), code)
        }
    }

    func testAnAbsentBlankOrUnknownCodeIsNoCurrency() {
        for code in [nil, "", "   ", "US", "USDX", "ZZZ", "XXX", "XAU", "DEM", "$", "U S D"] {
            XCTAssertNil(GiftCardCurrency.normalize(code), code ?? "nil")
        }
    }

    func testFractionDigitsAreTheCurrencysOwn() {
        XCTAssertEqual(GiftCardCurrency.fractionDigits("USD"), 2)
        XCTAssertEqual(GiftCardCurrency.fractionDigits("GBP"), 2)
        XCTAssertEqual(GiftCardCurrency.fractionDigits("JPY"), 0)
        XCTAssertEqual(GiftCardCurrency.fractionDigits("KRW"), 0)
        XCTAssertEqual(GiftCardCurrency.fractionDigits("KWD"), 3)
        XCTAssertEqual(GiftCardCurrency.fractionDigits("BHD"), 3)
        // ISO 4217, not the cash rounding `NumberFormatter` uses for these.
        XCTAssertEqual(GiftCardCurrency.fractionDigits("HUF"), 2)
        XCTAssertEqual(GiftCardCurrency.fractionDigits("IDR"), 2)
        XCTAssertEqual(GiftCardCurrency.fractionDigits("IQD"), 3)
    }

    // MARK: - Amounts a provider writes

    func testOnlyAPlainDecimalNumberIsRead() {
        XCTAssertEqual(GiftCardCurrency.plainDecimal("25"), 25)
        XCTAssertEqual(GiftCardCurrency.plainDecimal("10.50"), decimal("10.5"))
        XCTAssertEqual(GiftCardCurrency.plainDecimal("0.001"), decimal("0.001"))
        for text in ["", " 25", "25 ", "1,000", "10,50", "1e3", "-5", "+5", "5.", ".5", "5.0.0", "٢٥", "25USD"] {
            XCTAssertNil(GiftCardCurrency.plainDecimal(text), text)
        }
    }

    // MARK: - The amount in an order

    func testOrderAmountHasExactlyTheCurrencysDecimals() {
        XCTAssertEqual(GiftCardCurrency.orderAmount(25, currency: "USD"), "25.00")
        XCTAssertEqual(GiftCardCurrency.orderAmount(decimal("10.5"), currency: "GBP"), "10.50")
        XCTAssertEqual(GiftCardCurrency.orderAmount(decimal("0.05"), currency: "EUR"), "0.05")
        XCTAssertEqual(GiftCardCurrency.orderAmount(1000, currency: "JPY"), "1000")
        XCTAssertEqual(GiftCardCurrency.orderAmount(decimal("1.5"), currency: "KWD"), "1.500")
        XCTAssertEqual(GiftCardCurrency.orderAmount(decimal("0.001"), currency: "KWD"), "0.001")
    }

    func testOrderAmountIsNeverGrouped() {
        XCTAssertEqual(GiftCardCurrency.orderAmount(1000, currency: "USD"), "1000.00")
        XCTAssertEqual(GiftCardCurrency.orderAmount(decimal("1234567.89"), currency: "USD"), "1234567.89")
        XCTAssertEqual(GiftCardCurrency.orderAmount(25000, currency: "JPY"), "25000")
    }

    func testAnAmountTheCurrencyCannotHoldIsRefusedNotRounded() {
        XCTAssertNil(GiftCardCurrency.orderAmount(decimal("1000.5"), currency: "JPY"))
        XCTAssertNil(GiftCardCurrency.orderAmount(decimal("10.505"), currency: "USD"))
        XCTAssertNil(GiftCardCurrency.orderAmount(decimal("10.999"), currency: "GBP"))
        XCTAssertNil(GiftCardCurrency.orderAmount(decimal("1.0005"), currency: "KWD"))
        XCTAssertFalse(GiftCardCurrency.isRepresentable(decimal("1000.5"), in: "JPY"))
        XCTAssertTrue(GiftCardCurrency.isRepresentable(decimal("1000.50"), in: "USD"))
    }

    func testAnAmountThatIsNotAboveZeroIsRefused() {
        XCTAssertNil(GiftCardCurrency.orderAmount(0, currency: "USD"))
        XCTAssertNil(GiftCardCurrency.orderAmount(-25, currency: "USD"))
        XCTAssertNil(GiftCardCurrency.orderAmount(Decimal.nan, currency: "USD"))
    }

    /// The order string uses no locale. The display string of the same amount does, which
    /// is how the two differ on a device set to German or Arabic.
    func testOrderAmountIsAsciiWhateverTheDisplayLocaleWrites() {
        let amount = decimal("1234.5")
        let order = GiftCardCurrency.orderAmount(amount, currency: "USD")
        XCTAssertEqual(order, "1234.50")

        let german = GiftCardCurrency.string(amount, currency: "USD", locale: deDE)
        XCTAssertTrue(german.contains("1.234,50"), german)
        let arabic = GiftCardCurrency.string(amount, currency: "USD", locale: arSA)
        XCTAssertNotEqual(arabic, GiftCardCurrency.string(amount, currency: "USD", locale: enUS))

        let allowed = Set("0123456789.".utf8)
        XCTAssertTrue(order?.utf8.allSatisfy { allowed.contains($0) } ?? false)
    }

    // MARK: - Amounts on screen

    func testDisplayUsesTheCardCurrencyAndItsDecimals() {
        XCTAssertEqual(GiftCardCurrency.string(25, currency: "USD", locale: enUS), "$25.00")
        XCTAssertEqual(GiftCardCurrency.string(25, currency: "GBP", locale: enGB), "£25.00")
        XCTAssertEqual(GiftCardCurrency.string(decimal("10.5"), currency: "GBP", locale: enUS), "£10.50")

        let yen = GiftCardCurrency.string(1000, currency: "JPY", locale: enUS)
        XCTAssertTrue(yen.contains("1,000"), yen)
        XCTAssertFalse(yen.contains("."), yen)

        let dinar = GiftCardCurrency.string(decimal("1.5"), currency: "KWD", locale: enUS)
        XCTAssertTrue(dinar.contains("1.500"), dinar)

        let forint = GiftCardCurrency.string(5000, currency: "HUF", locale: enUS)
        XCTAssertTrue(forint.contains("5,000.00"), forint)
    }

    func testDisplayFollowsTheLocale() {
        let german = GiftCardCurrency.string(decimal("1234.5"), currency: "GBP", locale: deDE)
        XCTAssertTrue(german.contains("1.234,50"), german)
        XCTAssertTrue(german.contains("£"), german)
    }

    func testAWholeAmountCanBeWrittenWithoutDecimals() {
        XCTAssertEqual(GiftCardCurrency.string(25, currency: "USD", locale: enUS, trimsWholeAmounts: true), "$25")
        XCTAssertEqual(GiftCardCurrency.string(decimal("25.5"), currency: "USD", locale: enUS, trimsWholeAmounts: true),
                       "$25.50")
        XCTAssertEqual(GiftCardCurrency.string(decimal("1.5"), currency: "KWD", locale: enUS, trimsWholeAmounts: true)
            .contains("1.500"), true)
    }

    func testPlainAmountHasNoSymbolOrGrouping() {
        XCTAssertEqual(GiftCardCurrency.plainString(1500, currency: "USD", locale: enUS), "1500")
        XCTAssertEqual(GiftCardCurrency.plainString(decimal("12.5"), currency: "USD", locale: enUS), "12.5")
        XCTAssertEqual(GiftCardCurrency.plainString(decimal("12.5"), currency: "USD", locale: deDE), "12,5")
        XCTAssertEqual(GiftCardCurrency.plainString(decimal("1.125"), currency: "KWD", locale: enUS), "1.125")
        XCTAssertEqual(GiftCardCurrency.plainString(3000, currency: "JPY", locale: enUS), "3000")
    }

    func testSymbolIsTheCardCurrencys() {
        XCTAssertEqual(GiftCardCurrency.symbol(for: "USD", locale: enUS), "$")
        XCTAssertEqual(GiftCardCurrency.symbol(for: "GBP", locale: enUS), "£")
        XCTAssertEqual(GiftCardCurrency.symbol(for: "EUR", locale: enUS), "€")
    }

    // MARK: - What a merchant sells

    func testARangeMerchantsLimitsAreReadInItsCurrency() {
        let terms = CTXMerchantTerms(currency: "GBP", denominationsType: "min-max", denominations: ["5", "250.50"])
        XCTAssertEqual(terms?.currency, "GBP")
        XCTAssertEqual(terms?.isFixed, false)
        XCTAssertEqual(terms?.minimum, 5)
        XCTAssertEqual(terms?.maximum, decimal("250.5"))
        XCTAssertEqual(terms?.denominations, [])
    }

    func testAFixedMerchantKeepsFractionalCardValues() {
        let terms = CTXMerchantTerms(currency: "eur", denominationsType: "fixed", denominations: ["10", "12.50", " 25 "])
        XCTAssertEqual(terms?.currency, "EUR")
        XCTAssertEqual(terms?.isFixed, true)
        XCTAssertEqual(terms?.denominations, [10, decimal("12.5"), 25])
        XCTAssertNil(terms?.minimum)
        XCTAssertNil(terms?.maximum)
    }

    func testKuwaitiDinarCardValuesKeepThreeDecimals() {
        let terms = CTXMerchantTerms(currency: "KWD", denominationsType: "fixed", denominations: ["1.125", "5"])
        XCTAssertEqual(terms?.denominations, [decimal("1.125"), 5])
    }

    func testAnAnswerWithoutAUsableCurrencyIsUnusable() {
        XCTAssertNil(CTXMerchantTerms(currency: nil, denominationsType: "min-max", denominations: ["5", "100"]))
        XCTAssertNil(CTXMerchantTerms(currency: "", denominationsType: "min-max", denominations: ["5", "100"]))
        XCTAssertNil(CTXMerchantTerms(currency: "  ", denominationsType: "fixed", denominations: ["5"]))
        XCTAssertNil(CTXMerchantTerms(currency: "ZZZ", denominationsType: "fixed", denominations: ["5"]))
    }

    func testAnAnswerWithAnAmountThatIsNotANumberOfTheCurrencyIsUnusable() {
        XCTAssertNil(CTXMerchantTerms(currency: "USD", denominationsType: "fixed", denominations: ["10", "abc"]))
        XCTAssertNil(CTXMerchantTerms(currency: "USD", denominationsType: "fixed", denominations: ["1,000"]))
        XCTAssertNil(CTXMerchantTerms(currency: "JPY", denominationsType: "fixed", denominations: ["1000.5"]))
        XCTAssertNil(CTXMerchantTerms(currency: "USD", denominationsType: "min-max", denominations: ["5", "10.005"]))
    }

    func testARangeWithoutRoomIsUnusable() {
        XCTAssertNil(CTXMerchantTerms(currency: "USD", denominationsType: "min-max", denominations: ["5", "0"]))
        XCTAssertNil(CTXMerchantTerms(currency: "USD", denominationsType: "min-max", denominations: ["0", "0"]))
        XCTAssertNil(CTXMerchantTerms(currency: "USD", denominationsType: "min-max", denominations: ["100", "5"]))
        XCTAssertNotNil(CTXMerchantTerms(currency: "USD", denominationsType: "min-max", denominations: ["5", "5"]))
    }

    func testAmountsThatAreNotFiniteOrAreNegativeAreUnusable() {
        for text in ["NaN", "nan", "inf", "Infinity", "-5", "-0.01", "1e400", String(repeating: "9", count: 60)] {
            XCTAssertNil(CTXMerchantTerms(currency: "USD", denominationsType: "min-max", denominations: ["5", text]), text)
            XCTAssertNil(CTXMerchantTerms(currency: "USD", denominationsType: "fixed", denominations: [text]), text)
        }
    }

    func testZeroCardValuesAreLeftOut() {
        let fixed = CTXMerchantTerms(currency: "USD", denominationsType: "fixed", denominations: ["0", "25"])
        XCTAssertEqual(fixed?.denominations, [25])
    }

    /// Terms are known only when a card can be bought under them. The response model
    /// decodes a list it cannot read, such as `[5, null]`, as an empty one.
    func testAnAnswerWhoseAmountsDoNotMakeItsTermsIsUnusable() {
        XCTAssertNil(CTXMerchantTerms(currency: "USD", denominationsType: "fixed", denominations: []))
        XCTAssertNil(CTXMerchantTerms(currency: "USD", denominationsType: "fixed", denominations: ["0"]))
        XCTAssertNil(CTXMerchantTerms(currency: "USD", denominationsType: "min-max", denominations: []))
        XCTAssertNil(CTXMerchantTerms(currency: "USD", denominationsType: "min-max", denominations: ["5"]))
        XCTAssertNil(CTXMerchantTerms(currency: "USD", denominationsType: "range", denominations: ["5", "500"]))
        XCTAssertNil(CTXMerchantTerms(currency: "USD", denominationsType: "", denominations: ["25"]))
    }

    /// `min-max-major` is a range of whole amounts, its limits the first two values as develop and Android read
    /// them, and no order for an amount with a fraction.
    func testAMajorRangeIsARangeOfWholeAmounts() {
        let dollars = CTXMerchantTerms(currency: "USD", denominationsType: "min-max-major", denominations: ["1", "500"])
        XCTAssertEqual(dollars?.isFixed, false)
        XCTAssertEqual(dollars?.minimum, 1)
        XCTAssertEqual(dollars?.maximum, 500)
        XCTAssertEqual(dollars?.denominations, [])
        XCTAssertEqual(dollars?.wholeAmountsOnly, true)
        XCTAssertEqual(dollars?.allows(1), true)
        XCTAssertEqual(dollars?.allows(25), true)
        XCTAssertEqual(dollars?.allows(500), true)
        XCTAssertEqual(dollars?.allows(decimal("25.5")), false)
        XCTAssertEqual(dollars?.allows(501), false)
        // The server sends whole limits for this type; fractional ones stay valid for `min-max`.
        for limits in [["10.50", "20.50"], ["10", "20.50"], ["10.50", "20"]] {
            XCTAssertNil(CTXMerchantTerms(currency: "USD", denominationsType: "min-max-major", denominations: limits))
            XCTAssertNotNil(CTXMerchantTerms(currency: "USD", denominationsType: "min-max", denominations: limits))
        }
        XCTAssertNotNil(CTXMerchantTerms(currency: "USD", denominationsType: "min-max-major", denominations: ["10.00", "20.0"]))
    }

    /// A price the currency cannot hold is not sold, as an order for it would be refused.
    func testTermsAllowOnlyAPriceTheCurrencyCanHold() {
        let dollars = CTXMerchantTerms(currency: "USD", denominationsType: "min-max", denominations: ["10", "100"])
        XCTAssertEqual(dollars?.allows(decimal("25.01")), true)
        XCTAssertEqual(dollars?.allows(decimal("25.001")), false)
        let yen = CTXMerchantTerms(currency: "JPY", denominationsType: "min-max", denominations: ["100", "5000"])
        XCTAssertEqual(yen?.allows(250), true)
        XCTAssertEqual(yen?.allows(decimal("250.5")), false)
        let dinars = CTXMerchantTerms(currency: "KWD", denominationsType: "min-max", denominations: ["1", "50"])
        XCTAssertEqual(dinars?.allows(decimal("1.125")), true)
        XCTAssertEqual(dinars?.allows(decimal("1.1255")), false)
        let major = CTXMerchantTerms(currency: "USD", denominationsType: "min-max-major", denominations: ["5", "500", "1"])
        XCTAssertEqual(major?.minimum, 5)
        XCTAssertEqual(major?.maximum, 500)
        // A value after the two limits is not a term: develop and Android sell such a merchant.
        let ignored: [(String, String, [String], Decimal, Decimal)] = [
            ("USD", "min-max-major", ["5", "500", "1.5"], 5, 500),
            ("USD", "min-max", ["5", "500", "n/a"], 5, 500),
            ("JPY", "min-max", ["500", "5000", "0.5"], 500, 5000),
        ]
        for (currency, type, values, minimum, maximum) in ignored {
            let terms = CTXMerchantTerms(currency: currency, denominationsType: type, denominations: values)
            XCTAssertEqual(terms?.minimum, minimum, "\(values)")
            XCTAssertEqual(terms?.maximum, maximum, "\(values)")
        }
        XCTAssertNil(CTXMerchantTerms(currency: "USD", denominationsType: "min-max", denominations: ["5", "n/a", "500"]))
        XCTAssertEqual(CTXMerchantTerms(currency: "USD", denominationsType: "min-max", denominations: ["5", "50", "500"])?
            .maximum, 50)
        XCTAssertNil(CTXMerchantTerms(currency: "USD", denominationsType: "min-max-major", denominations: ["1"]))
        // A whole amount is ordered with the currency's decimals, which the server accepts.
        XCTAssertEqual(try? CTXGiftCardOrder(price: 25, quantities: [:], currency: "USD").fiatAmount, "25.00")
        XCTAssertEqual(CTXMerchantTerms(currency: "USD", denominationsType: "min-max", denominations: ["10", "100"])?
            .allows(decimal("25.5")), true)
    }

    func testTermsAllowOnlyACardTheMerchantSells() {
        let range = CTXMerchantTerms(currency: "USD", denominationsType: "min-max", denominations: ["5", "500"])
        XCTAssertEqual(range?.allows(5), true)
        XCTAssertEqual(range?.allows(500), true)
        XCTAssertEqual(range?.allows(decimal("4.99")), false)
        XCTAssertEqual(range?.allows(decimal("500.01")), false)
        XCTAssertEqual(range?.allows(0), false)

        let fixed = CTXMerchantTerms(currency: "USD", denominationsType: "fixed", denominations: ["25", "50"])
        XCTAssertEqual(fixed?.allows(25), true)
        XCTAssertEqual(fixed?.allows(50), true)
        XCTAssertEqual(fixed?.allows(30), false)
        XCTAssertEqual(fixed?.allows(0), false)
    }

    // MARK: - Which load names the currency

    /// No currency is confirmed, or shown, until CTX has named one. The first load clears no
    /// selection: nothing on screen was in a currency.
    func testTheFirstAnswerConfirmsTheCurrency() {
        for currency in ["USD", "GBP"] {
            var loads = CardCurrencyLoads()
            XCTAssertEqual(loads.state, .loading)
            XCTAssertNil(loads.confirmed)

            let load = loads.begin()
            XCTAssertNil(loads.confirmed)
            XCTAssertEqual(loads.finish(load, .currency(currency)), .applied(clearsSelection: false))
            XCTAssertEqual(loads.state, .known(currency))
            XCTAssertEqual(loads.confirmed, currency)
        }
    }

    func testAFirstLoadWithoutAnAnswerLeavesTheCurrencyUnknown() {
        var loads = CardCurrencyLoads()
        let load = loads.begin()
        XCTAssertEqual(loads.finish(load, .noAnswer), .applied(clearsSelection: false))
        XCTAssertEqual(loads.state, .unknown)
        XCTAssertNil(loads.confirmed)
    }

    func testAnUnusableAnswerLeavesTheCurrencyUnknown() {
        var loads = CardCurrencyLoads()
        let load = loads.begin()
        XCTAssertEqual(loads.finish(load, .unusable), .applied(clearsSelection: false))
        XCTAssertEqual(loads.state, .unknown)
    }

    func testARefreshWithoutAnAnswerKeepsAConfirmedCurrency() {
        var loads = CardCurrencyLoads(confirmed: "GBP")
        let load = loads.begin()
        XCTAssertEqual(loads.state, .known("GBP"))
        XCTAssertEqual(loads.finish(load, .noAnswer), .kept)
        XCTAssertEqual(loads.confirmed, "GBP")
    }

    func testARefreshAnsweredWithTheSameCurrencyKeepsTheSelection() {
        var loads = CardCurrencyLoads(confirmed: "GBP")
        let load = loads.begin()
        XCTAssertEqual(loads.finish(load, .currency("GBP")), .applied(clearsSelection: false))
    }

    func testARefreshAnsweredWithAnotherCurrencyChangesItAndClearsTheSelection() {
        var loads = CardCurrencyLoads(confirmed: "GBP")
        let load = loads.begin()
        XCTAssertEqual(loads.finish(load, .currency("EUR")), .applied(clearsSelection: true))
        XCTAssertEqual(loads.confirmed, "EUR")
    }

    func testARefreshAnsweredWithoutAUsableCurrencyUnconfirmsItAndClearsTheSelection() {
        var loads = CardCurrencyLoads(confirmed: "GBP")
        let load = loads.begin()
        XCTAssertEqual(loads.finish(load, .unusable), .applied(clearsSelection: true))
        XCTAssertEqual(loads.state, .unknown)
        XCTAssertNil(loads.confirmed)
    }

    func testASupersededLoadNamesNothing() {
        var loads = CardCurrencyLoads()
        let older = loads.begin()
        let newer = loads.begin()

        XCTAssertEqual(loads.finish(newer, .currency("GBP")), .applied(clearsSelection: false))
        XCTAssertEqual(loads.finish(older, .currency("USD")), .superseded)
        XCTAssertEqual(loads.finish(older, .unusable), .superseded)
        XCTAssertEqual(loads.confirmed, "GBP")
    }

    func testASupersededLoadNamesNothingEvenWhenItEndsFirst() {
        var loads = CardCurrencyLoads()
        let older = loads.begin()
        let newer = loads.begin()

        XCTAssertEqual(loads.finish(older, .currency("USD")), .superseded)
        XCTAssertEqual(loads.state, .loading)
        XCTAssertEqual(loads.finish(newer, .currency("GBP")), .applied(clearsSelection: false))
    }

    /// A retry after an unknown currency confirms none while it runs, and what was selected
    /// meanwhile is cleared when it names one.
    func testTryingAgainAfterAnUnknownCurrencyConfirmsNoneWhileItLoads() {
        var loads = CardCurrencyLoads()
        XCTAssertEqual(loads.finish(loads.begin(), .noAnswer), .applied(clearsSelection: false))

        let retry = loads.begin()
        XCTAssertEqual(loads.state, .unknown)
        XCTAssertNil(loads.confirmed)
        XCTAssertEqual(GiftCardPurchaseBlock.check(currency: loads.confirmed, rate: { _ in 40 }), .currencyUnconfirmed)

        XCTAssertEqual(loads.finish(retry, .currency("USD")), .applied(clearsSelection: true))
        XCTAssertEqual(loads.confirmed, "USD")
    }

    func testARetryWithoutAnAnswerLeavesTheCurrencyUnknown() {
        var loads = CardCurrencyLoads()
        XCTAssertEqual(loads.finish(loads.begin(), .unusable), .applied(clearsSelection: false))

        XCTAssertEqual(loads.finish(loads.begin(), .noAnswer), .applied(clearsSelection: false))
        XCTAssertEqual(loads.state, .unknown)
        XCTAssertNil(loads.confirmed)
    }

    // MARK: - What blocks every purchase

    func testAnUnconfirmedCurrencyBlocks() {
        XCTAssertEqual(GiftCardPurchaseBlock.check(currency: nil, rate: { _ in 40 }), .currencyUnconfirmed)
    }

    func testAMissingRateForTheCardCurrencyBlocks() {
        let rates: [String: Decimal] = ["USD": 40]
        XCTAssertNil(GiftCardPurchaseBlock.check(currency: "USD", rate: { rates[$0] }))
        XCTAssertEqual(GiftCardPurchaseBlock.check(currency: "GBP", rate: { rates[$0] }), .rateMissing)
        XCTAssertEqual(GiftCardPurchaseBlock.check(currency: "USD", rate: { _ in nil }), .rateMissing)
        XCTAssertEqual(GiftCardPurchaseBlock.check(currency: "USD", rate: { _ in 0 }), .rateMissing)
        XCTAssertEqual(GiftCardPurchaseBlock.check(currency: "USD", rate: { _ in -1 }), .rateMissing)
    }

    func testAMissingRateWhileRatesAreFetchedIsNotAMissingRate() {
        XCTAssertEqual(GiftCardPurchaseBlock.check(currency: "USD", rate: { _ in nil }, ratesAreFetching: true),
                       .ratesFetching)
        XCTAssertNil(GiftCardPurchaseBlock.check(currency: "USD", rate: { _ in 40 }, ratesAreFetching: true))
        XCTAssertEqual(GiftCardPurchaseBlock.check(currency: nil, rate: { _ in nil }, ratesAreFetching: true),
                       .currencyUnconfirmed)
    }

    func testTheRateIsAskedForTheCardCurrency() {
        var asked: [String] = []
        _ = GiftCardPurchaseBlock.check(currency: "GBP", rate: { asked.append($0); return 30 })
        XCTAssertEqual(asked, ["GBP"])
    }

    // MARK: - A CTX order

    func testATypedAmountIsOrderedAsOneCardInTheCardCurrency() throws {
        let order = try CTXGiftCardOrder(price: decimal("25.5"), quantities: [:], currency: "GBP")
        XCTAssertEqual(order.fiatCurrency, "GBP")
        XCTAssertEqual(order.fiatAmount, "25.50")
    }

    func testOneFixedCardIsOrderedForItsValue() throws {
        let order = try CTXGiftCardOrder(price: 5000, quantities: [5000: 1, 1000: 0], currency: "JPY")
        XCTAssertEqual(order.fiatCurrency, "JPY")
        XCTAssertEqual(order.fiatAmount, "5000")
    }

    func testSeveralCardsAreRefused() {
        XCTAssertThrowsError(try CTXGiftCardOrder(price: 50, quantities: [25: 2], currency: "USD")) {
            XCTAssertEqual($0 as? CTXGiftCardOrder.Refusal, .notOneCard)
        }
        XCTAssertThrowsError(try CTXGiftCardOrder(price: 75, quantities: [25: 1, 50: 1], currency: "USD")) {
            XCTAssertEqual($0 as? CTXGiftCardOrder.Refusal, .notOneCard)
        }
    }

    func testACardThatIsNotTheConfirmedPriceIsRefused() {
        XCTAssertThrowsError(try CTXGiftCardOrder(price: 50, quantities: [25: 1], currency: "USD")) {
            XCTAssertEqual($0 as? CTXGiftCardOrder.Refusal, .notOneCard)
        }
    }

    func testAnAmountOfZeroOrOneTheCurrencyCannotHoldIsRefused() {
        XCTAssertThrowsError(try CTXGiftCardOrder(price: 0, quantities: [:], currency: "USD")) {
            XCTAssertEqual($0 as? CTXGiftCardOrder.Refusal, .amountNotInCurrency)
        }
        XCTAssertThrowsError(try CTXGiftCardOrder(price: decimal("1000.5"), quantities: [:], currency: "JPY")) {
            XCTAssertEqual($0 as? CTXGiftCardOrder.Refusal, .amountNotInCurrency)
        }
    }

    // MARK: - The provider's answer and the saved card

    func testAnAnswerInTheOrderedCurrencyConfirmsTheOrder() {
        XCTAssertTrue(GiftCardCurrency.answerConfirms(ordered: "GBP", payment: "GBP", card: "gbp"))
        XCTAssertTrue(GiftCardCurrency.answerConfirms(ordered: "GBP", payment: nil, card: " GBP "))
        XCTAssertTrue(GiftCardCurrency.answerConfirms(ordered: "USD", payment: "USD", card: "USD"))
    }

    func testAnAnswerThatNamesAnotherCurrencyDoesNotConfirmTheOrder() {
        XCTAssertFalse(GiftCardCurrency.answerConfirms(ordered: "GBP", payment: "USD", card: "GBP"))
        XCTAssertFalse(GiftCardCurrency.answerConfirms(ordered: "GBP", payment: "GBP", card: "EUR"))
        XCTAssertFalse(GiftCardCurrency.answerConfirms(ordered: "GBP", payment: nil, card: "USD"))
        XCTAssertFalse(GiftCardCurrency.answerConfirms(ordered: "USD", payment: "GBP", card: nil))
        XCTAssertFalse(GiftCardCurrency.answerConfirms(ordered: "USD", payment: nil, card: "GBP"))
    }

    /// The answer must be for the card value confirmed, compared as numbers.
    func testAnAnswerIsForTheCardValueConfirmed() {
        for equal in ["25", "25.00", "25.0", "025", "25."] {
            XCTAssertTrue(GiftCardCurrency.answerConfirms(cardValue: 25, answered: equal), equal)
        }
        XCTAssertTrue(GiftCardCurrency.answerConfirms(cardValue: decimal("10.500"), answered: "10.5"))
        XCTAssertTrue(GiftCardCurrency.answerConfirms(cardValue: 5000, answered: "5000"))
        for other in ["24.99", "20", "25.01", "30", "250", "2.5", "0"] {
            XCTAssertFalse(GiftCardCurrency.answerConfirms(cardValue: 25, answered: other), other)
        }
        for unreadable in [nil, "", " ", "25,00", "$25", "25 ", "-25", "+25", "2.5e1", ".", "1.2.3", "twenty", "٢٥",
                           String(repeating: "0", count: 31) + "25"] as [String?] {
            XCTAssertFalse(GiftCardCurrency.answerConfirms(cardValue: 25, answered: unreadable), "\(unreadable ?? "nil")")
        }
    }

    /// The card's currency is what was ordered, so an order in another currency than USD
    /// is confirmed only by an answer that names it, whatever the payment currency says.
    func testAnOrderInAnotherCurrencyNeedsTheCardCurrencyNamed() {
        for missing in [nil, "", "  "] as [String?] {
            XCTAssertFalse(GiftCardCurrency.answerConfirms(ordered: "GBP", payment: "GBP", card: missing))
            XCTAssertFalse(GiftCardCurrency.answerConfirms(ordered: "GBP", payment: missing, card: missing))
            XCTAssertTrue(GiftCardCurrency.answerConfirms(ordered: "GBP", payment: missing, card: "GBP"))
        }
    }

    /// Answers named no currency while every order was USD, so a USD order keeps that.
    func testAUSDOrderIsConfirmedByAnAnswerThatLeavesCurrenciesOut() {
        for missing in [nil, "", "  "] as [String?] {
            XCTAssertTrue(GiftCardCurrency.answerConfirms(ordered: "USD", payment: missing, card: missing))
            XCTAssertTrue(GiftCardCurrency.answerConfirms(ordered: "USD", payment: "USD", card: missing))
            XCTAssertTrue(GiftCardCurrency.answerConfirms(ordered: "USD", payment: missing, card: "USD"))
        }
    }

    // MARK: - The discounted price

    func testTheDiscountedPriceIsExactInDecimal() {
        XCTAssertEqual(GiftCardCurrency.discounted(decimal("1.1"), by: decimal("0.1"), currency: "KWD"), decimal("0.99"))
        XCTAssertEqual(GiftCardCurrency.string(
            GiftCardCurrency.discounted(decimal("1.1"), by: decimal("0.1"), currency: "KWD"),
            currency: "KWD", locale: enUS).contains("0.990"), true)
        XCTAssertEqual(GiftCardCurrency.discounted(100, by: decimal("0.1"), currency: "USD"), 90)
        XCTAssertEqual(GiftCardCurrency.discounted(25, by: 0, currency: "USD"), 25)
    }

    /// What CTX charged for these cards: the discount is rounded half up to the smallest
    /// unit, where rounding the total up gave 5.47 pounds and 7.66 euros.
    func testTheDiscountedPriceIsWhatCTXCharges() {
        XCTAssertEqual(GiftCardCurrency.discounted(decimal("5.55"), by: decimal("0.016"), currency: "GBP"), decimal("5.46"))
        XCTAssertEqual(GiftCardCurrency.discounted(decimal("7.89"), by: decimal("0.03"), currency: "EUR"), decimal("7.65"))
        // discounts of 0.9375, 24.975 and 0.0160875
        XCTAssertEqual(GiftCardCurrency.discounted(25, by: decimal("0.0375"), currency: "USD"), decimal("24.06"))
        XCTAssertEqual(GiftCardCurrency.discounted(999, by: decimal("0.025"), currency: "JPY"), 974)
        XCTAssertEqual(GiftCardCurrency.discounted(decimal("1.125"), by: decimal("0.0143"), currency: "KWD"),
                       decimal("1.109"))
        XCTAssertEqual(GiftCardCurrency.discounted(1000, by: decimal("0.035"), currency: "JPY"), 965)
        XCTAssertEqual(GiftCardCurrency.discounted(25, by: 1, currency: "USD"), 0)
        XCTAssertEqual(GiftCardCurrency.discounted(25, by: 2, currency: "USD"), 0)
        XCTAssertEqual(GiftCardCurrency.discounted(25, by: -1, currency: "USD"), 25)
    }

    /// spend-api's `Money.Split` and `MultiplyBig`: the card value in major units times the
    /// binary double of the basis points over 10000, back in minor units, plus a half, cut
    /// off. Worked in decimal here, with the double taken apart exactly.
    private func chargedByCTX(minorUnits: UInt64, digits: Int, basisPoints: Int) -> Decimal {
        let fraction = Double(basisPoints) / 10000
        guard fraction > 0 else { return Decimal(minorUnits) }
        let significand = Decimal(fraction.significandBitPattern | (UInt64(1) << 52))
        let share = Decimal(minorUnits) * significand / pow(Decimal(2), 52 - Int(fraction.exponent))
        var withHalf = share + decimal("0.5")
        var discount = Decimal()
        NSDecimalRound(&discount, &withHalf, 0, .down)
        return Decimal(minorUnits) - discount
    }

    func testTheDiscountedPriceFollowsTheServerRuleAtEveryCurrencyPrecision() {
        var generator = SystemRandomNumberGenerator()
        for (currency, digits) in [("JPY", 0), ("GBP", 2), ("KWD", 3)] {
            for _ in 0..<20_000 {
                let minorUnits = UInt64.random(in: 1..<2_000_000, using: &generator)
                let basisPoints = Int.random(in: 0...5000, using: &generator)
                let value = Decimal(sign: .plus, exponent: -digits, significand: Decimal(minorUnits))
                let charged = GiftCardCurrency.discounted(value, by: Decimal(basisPoints) / 10000, currency: currency)
                XCTAssertEqual(charged, Decimal(sign: .plus, exponent: -digits, significand: chargedByCTX(
                    minorUnits: minorUnits, digits: digits, basisPoints: basisPoints)),
                    "\(value) \(currency) at \(basisPoints)")
            }
        }
        // Exact halves: 0.50 at 1%, 3%, 5% and 25%, whose doubles lie on either side of the
        // decimal or on it.
        for basisPoints in [100, 300, 500, 2500] {
            XCTAssertEqual(
                GiftCardCurrency.discounted(decimal("0.5"), by: Decimal(basisPoints) / 10000, currency: "GBP"),
                chargedByCTX(minorUnits: 50, digits: 2, basisPoints: basisPoints) / 100, "at \(basisPoints)")
        }
        XCTAssertEqual(GiftCardCurrency.discounted(decimal("0.5"), by: decimal("0.01"), currency: "GBP"), decimal("0.49"))
        XCTAssertEqual(GiftCardCurrency.discounted(decimal("0.5"), by: decimal("0.25"), currency: "GBP"), decimal("0.37"))
    }

    // MARK: - A confirmation and the selection behind it

    func testAConfirmationShowsTheSelectionItWasOpenedFor() {
        XCTAssertTrue(CTXGiftCardOrder.confirmationShows(price: 25, quantities: [:], amount: 25, cart: nil))
        XCTAssertTrue(CTXGiftCardOrder.confirmationShows(price: 50, quantities: [25: 2], amount: 50, cart: [25: 2]))
        XCTAssertTrue(CTXGiftCardOrder.confirmationShows(price: 25, quantities: [25: 1], amount: 25,
                                                         cart: [25: 1, 50: 0]))
    }

    func testAConfirmationNoLongerShowsAChangedAmountOrCart() {
        XCTAssertFalse(CTXGiftCardOrder.confirmationShows(price: 25, quantities: [:], amount: 30, cart: nil))
        XCTAssertFalse(CTXGiftCardOrder.confirmationShows(price: 25, quantities: [:], amount: 0, cart: nil))
        XCTAssertFalse(CTXGiftCardOrder.confirmationShows(price: 50, quantities: [25: 2], amount: 50, cart: [50: 1]))
        XCTAssertFalse(CTXGiftCardOrder.confirmationShows(price: 50, quantities: [25: 2], amount: 50, cart: [:]))
    }

    func testASavedCardWithoutACurrencyIsInDollars() {
        XCTAssertEqual(GiftCardCurrency.ofSavedCard(nil), "USD")
    }

    /// A stored code is shown as stored, also one this system's currency list lacks.
    func testASavedCardKeepsItsStoredCurrency() {
        XCTAssertEqual(GiftCardCurrency.ofSavedCard("GBP"), "GBP")
        XCTAssertEqual(GiftCardCurrency.ofSavedCard("JPY"), "JPY")
        XCTAssertEqual(GiftCardCurrency.ofSavedCard(" gbp "), "GBP")
        XCTAssertEqual(GiftCardCurrency.ofSavedCard("ZZZ"), "ZZZ")
        XCTAssertNil(GiftCardCurrency.normalize("ZZZ"))
    }

    func testASavedCardWithAMalformedCurrencyHasNoneNotDollars() {
        for stored in ["", "  ", "US", "USDX", "$", "U1D", "ÜSD"] {
            XCTAssertNil(GiftCardCurrency.ofSavedCard(stored), stored)
        }
        XCTAssertEqual(GiftCardCurrency.number(decimal("1234.5"), locale: enUS), "1,234.5")
    }

    /// A polled card saved without a currency gets the card currency CTX names, and nothing else.
    func testAPolledCardGetsOnlyTheCardCurrencyCTXNames() {
        XCTAssertEqual(GiftCardDetailsViewModel.currencyToBackfill(stored: nil, cardCurrency: " gbp "), "GBP")
        XCTAssertNil(GiftCardDetailsViewModel.currencyToBackfill(stored: "EUR", cardCurrency: "GBP"))
        XCTAssertNil(GiftCardDetailsViewModel.currencyToBackfill(stored: nil, cardCurrency: nil))
        XCTAssertNil(GiftCardDetailsViewModel.currencyToBackfill(stored: nil, cardCurrency: "pounds"))
    }

    /// A US dollar amount reads as develop wrote it (`NumberFormatter.fiatFormatter` in the device's locale), so
    /// PiggyCards, CardsRelay and a USD CTX merchant look as before.
    func testUSDIsWrittenAsDevelopWroteItInEveryLocale() {
        let amounts: [Decimal] = [0, decimal("9.7"), 25, decimal("1234.5"), 1_000_000, decimal("0.005"),
                                  decimal("2.675"), decimal("19.995")]
        for identifier in ["en_US", "en_GB", "uk_UA", "de_DE", "fr_FR", "ja_JP", "ar_SA", "hi_IN", "es_MX", "pt_BR"] {
            let locale = Locale(identifier: identifier)
            let develop = NumberFormatter.fiatFormatter(currencyCode: "USD")
            develop.locale = locale
            develop.currencyCode = "USD"
            for amount in amounts {
                XCTAssertEqual(GiftCardCurrency.string(amount, currency: "USD", locale: locale),
                               develop.string(from: NSDecimalNumber(decimal: amount)), "\(identifier) \(amount)")
            }
        }
    }
}
