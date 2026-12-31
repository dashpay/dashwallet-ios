//
//  CardsRelayGuideSweepTests.swift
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

@testable import dashpay
import XCTest

private struct FixedCallContext: CardsRelayCallContextSource {
    let context: CardsRelayCallContext

    func current() -> CardsRelayCallContext { context }
}

private final class LogRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []

    func append(_ line: String) {
        lock.lock()
        defer { lock.unlock() }
        recorded.append(line)
    }

    var lines: [String] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }
}

/// The first card of an example, reduced to what the 22 December guide shows on it.
private struct CardSummary {
    let number: String
    var barcodeValue: String?
    var barcodeFormat: CardsRelayBarcodeFormat?

    init(_ number: String, barcodeValue: String? = nil, barcodeFormat: CardsRelayBarcodeFormat? = nil) {
        self.number = number
        self.barcodeValue = barcodeValue
        self.barcodeFormat = barcodeFormat
    }
}

/// The order as a screen reads it, reduced to what a guide example is expected to show.
private struct OrderSummary: Equatable {
    var id = "0b8f4a52-0000-4000-8000-000000000001"
    let status: CardsRelayOrderStatus
    var network = CardsRelayOrderNetwork.core
    var reason: CardsRelayOrderReason?
    var cards: Int?
    var hasRefund = false
    var partialStatus: CardsRelayPartialRefundStatus?
    var partialHasDetails = false
    var savings: Int? = 500
    var firstNumber: String?
    var firstBarcodeValue: String?
    var firstBarcodeFormat: CardsRelayBarcodeFormat?

    init(_ order: CardsRelayOrder) {
        id = order.id
        status = order.status
        network = order.network
        reason = order.reason
        cards = order.cards?.count
        hasRefund = order.refund != nil
        partialStatus = order.partialRefund?.status
        partialHasDetails = order.partialRefund?.details != nil
        savings = order.savingsBasisPoints
        firstNumber = order.cards?.first?.number
        firstBarcodeValue = order.cards?.first?.barcodeValue
        firstBarcodeFormat = order.cards?.first?.barcodeFormat
    }

    init(status: CardsRelayOrderStatus, id: String = "0b8f4a52-0000-4000-8000-000000000001",
         network: CardsRelayOrderNetwork = .core,
         reason: CardsRelayOrderReason? = nil, cards: Int? = nil, hasRefund: Bool = false,
         partialStatus: CardsRelayPartialRefundStatus? = nil, partialHasDetails: Bool = false,
         savings: Int? = 500, first: CardSummary? = nil) {
        self.savings = savings
        firstNumber = first?.number
        firstBarcodeValue = first?.barcodeValue
        firstBarcodeFormat = first?.barcodeFormat
        self.id = id
        self.status = status
        self.network = network
        self.reason = reason
        self.cards = cards
        self.hasRefund = hasRefund
        self.partialStatus = partialStatus
        self.partialHasDetails = partialHasDetails
    }
}

private enum SweepOutcome: Equatable {
    case sent(validFor: Int)
    case verified
    case merchant(CardsRelayMerchant)
    case order(OrderSummary)
    case failed(CardsRelayError)
    case notACardsRelayError(String)

    var isSuccess: Bool {
        switch self {
        case .sent, .verified, .merchant, .order: return true
        case .failed, .notACardsRelayError: return false
        }
    }
}

private enum SweepCall: CaseIterable {
    case sendLoginCode, verifyLoginCode, merchant, placeOrder, placeShieldedOrder, orderById, orderByTransaction

    var logName: String {
        switch self {
        case .sendLoginCode: return "sendLoginCode"
        case .verifyLoginCode: return "verifyLoginCode"
        case .merchant: return "merchant"
        case .placeOrder, .placeShieldedOrder: return "placeOrder"
        case .orderById: return "order"
        case .orderByTransaction: return "orderByTransaction"
        }
    }

    var needsSession: Bool {
        switch self {
        case .sendLoginCode, .verifyLoginCode, .merchant: return false
        case .placeOrder, .placeShieldedOrder, .orderById, .orderByTransaction: return true
        }
    }

    /// The payment network a placement asks for.
    var paymentNetwork: CardsRelayPaymentNetwork? {
        switch self {
        case .placeOrder: return .core
        case .placeShieldedOrder: return .shielded
        case .sendLoginCode, .verifyLoginCode, .merchant, .orderById, .orderByTransaction: return nil
        }
    }
}

private struct Example {
    let name: String
    let status: Int
    let body: String
    let expected: SweepOutcome
    var failure: URLError.Code?

    init(_ name: String, _ status: Int, _ body: String, _ expected: SweepOutcome) {
        self.name = name
        self.status = status
        self.body = body
        self.expected = expected
    }

    static let connectionFailure: Example = {
        var example = Example("connection failure", 0, "", .failed(.connectionFailed))
        example.failure = .timedOut
        return example
    }()
}

/// Every response and error example of the guide (§2 to §4, §8) through each public call with a stubbed
/// transport: the expected model or `CardsRelayError`, exactly one log line per call, and none of the values the
/// fixtures or the request carry as secrets in that line. The scan list is read from the fixture JSON, so a secret
/// field added to a fixture later is scanned too.
final class CardsRelayGuideSweepTests: XCTestCase {
    private typealias Fixtures = CardsRelayGuideFixtures

    private let wallet = Data(repeating: 0xA1, count: 32)
    private let email = "reader@example.invalid"
    private let loginCode = "654321"
    /// A testnet address (public test fixture of the payment tests): the order checks it before sending.
    private let neverLoggedAddress = "ybt3gVM6cM9WprG7bRTMst1YR2GnAbWGLr"
    private let neverLoggedAttempt = "attempt-HIDDEN-7342"
    private let orderId = "0b8f4a52-0000-4000-8000-000000000001"
    private let paidTxId = String(repeating: "ab", count: 32)
    private let sessionPair = CardsRelaySessionPair(accessToken: "test-access-1", refreshToken: "test-refresh-1")
    private let merchantId = "demo-product-fixed"

    override func setUp() {
        super.setUp()
        CardsRelayStubURLProtocol.reset()
    }

    override func tearDown() {
        CardsRelayStubURLProtocol.reset()
        super.tearDown()
    }

    // MARK: - Sweeps, one per public call

    func testSendLoginCodeSweep() async {
        let success = [Example("login code sent (202)", 202, Fixtures.loginCodeSent, .sent(validFor: 600))]
        await sweep(.sendLoginCode, success + errorExamples(signedIn: false))
    }

    func testVerifyLoginCodeSweep() async {
        let success = [Example("session pair (200)", 200, Fixtures.issuedSessionPair, .verified)]
        await sweep(.verifyLoginCode, success + errorExamples(signedIn: false))
    }

    func testMerchantSweep() async {
        func amount(_ text: String) -> CardsRelayAmount { CardsRelayAmount(text: text) }
        func fixed(_ text: String, stock: Int?, bps: Int?) -> CardsRelayFixedDenomination {
            CardsRelayFixedDenomination(amount: amount(text), stock: stock, savingsBasisPoints: bps)
        }
        func band(_ min: String, _ max: String, _ bps: Int) -> CardsRelaySavingsBand {
            CardsRelaySavingsBand(min: amount(min), max: amount(max), basisPoints: bps)
        }
        struct Case {
            let name: String
            let body: String
            let expected: CardsRelayMerchant

            init(_ name: String, _ body: String, _ expected: CardsRelayMerchant) {
                self.name = name
                self.body = body
                self.expected = expected
            }
        }
        let sweepable: [Case] = [
            Case("fixed card", Fixtures.fixedMerchant,
                 CardsRelayMerchant(id: "demo-product-fixed", isEnabled: true, redeemType: .pin,
                                    lowestSavingsBasisPoints: 350,
                                    denominations: .fixed([fixed("10", stock: 4, bps: 300),
                                                           fixed("25", stock: 12, bps: 350),
                                                           fixed("50", stock: 0, bps: nil)]))),
            Case("range card", Fixtures.rangeMerchant,
                 CardsRelayMerchant(id: "demo-product-range", isEnabled: true, redeemType: .url,
                                    lowestSavingsBasisPoints: 200,
                                    denominations: .range(min: amount("5"), max: amount("500.50"),
                                                          bands: [band("5", "99.99", 200),
                                                                  band("100", "500.50", 450)]))),
            Case("sold-out denomination", Fixtures.soldOutDenominationMerchant,
                 CardsRelayMerchant(id: "demo-soldout-fixed", isEnabled: true, redeemType: .number,
                                    lowestSavingsBasisPoints: 100,
                                    denominations: .fixed([fixed("25", stock: 3, bps: 100),
                                                           fixed("50", stock: 0, bps: nil)]))),
            Case("premium fixed card", Fixtures.premiumFixedMerchant,
                 CardsRelayMerchant(id: "demo-premium-fixed", isEnabled: true, redeemType: .barcode,
                                    lowestSavingsBasisPoints: -150,
                                    denominations: .fixed([fixed("20", stock: 1, bps: -150),
                                                           fixed("40", stock: 2, bps: -100)]))),
            Case("premium range card", Fixtures.premiumRangeMerchant,
                 CardsRelayMerchant(id: "demo-premium-range", isEnabled: true, redeemType: .pin,
                                    lowestSavingsBasisPoints: -150,
                                    denominations: .range(min: amount("10"), max: amount("100"),
                                                          bands: [band("10", "100", -150)]))),
            Case("unknown denominationsType", Fixtures.unknownDenominationsTypeMerchant,
                 CardsRelayMerchant(id: "demo-giftbox", isEnabled: true, redeemType: .pin,
                                    lowestSavingsBasisPoints: 0,
                                    denominations: .unrecognised("giftbox"))),
            Case("redeemType null", Fixtures.nullRedeemTypeMerchant,
                 CardsRelayMerchant(id: "demo-null-redeem-fixed", isEnabled: false, redeemType: nil,
                                    lowestSavingsBasisPoints: 100,
                                    denominations: .fixed([fixed("10", stock: 1, bps: 100)]))),
            Case("unknown redeemType", Fixtures.unknownRedeemTypeMerchant,
                 CardsRelayMerchant(id: "demo-qr-fixed", isEnabled: true, redeemType: .unrecognised("qr"),
                                    lowestSavingsBasisPoints: 100,
                                    denominations: .fixed([fixed("10", stock: 1, bps: 100)]))),
            Case("unreadable amounts", Fixtures.fractionalAmountMerchant,
                 CardsRelayMerchant(id: "demo-fraction-range", isEnabled: true, redeemType: .pin,
                                    lowestSavingsBasisPoints: 0,
                                    denominations: .range(min: amount("52.5"), max: amount("not-a-number"),
                                                          bands: [band("52.5", "not-a-number", 0)]))),
            Case("unknown fields", Fixtures.unknownFieldsMerchant,
                 CardsRelayMerchant(id: "demo-extra-fixed", isEnabled: true, redeemType: .pin,
                                    lowestSavingsBasisPoints: 100,
                                    denominations: .fixed([fixed("10", stock: 2, bps: 100)])))
        ]
        let examples = sweepable.map { Example("merchant: \($0.name)", 200, $0.body, .merchant($0.expected)) }
        await sweep(.merchant, examples + errorExamples(signedIn: false))
    }

    func testPlaceOrderSweep() async {
        await sweep(.placeOrder, placeOrderExamples)
    }

    /// The same answers to a shielded request: two of the refusals mean «shielded payments unavailable».
    func testPlaceShieldedOrderSweep() async {
        XCTAssertEqual(DashAddressClassifier.decodeBech32m(Fixtures.shieldedAddress)?.form,
                       .shielded(raw43: Data(repeating: 0x42, count: 43)))
        let unavailable: [CardsRelayError.ShieldedUnavailableCause: CardsRelayError] = [
            .notForThisApp: .invalidInput(inputs: ["network"]), .noDashPayment: .cryptoUnavailable,
        ]
        var replaced = 0
        let examples = placeOrderExamples.map { example in
            guard let cause = unavailable.first(where: { example.expected == .failed($0.value) })?.key else {
                return example
            }
            replaced += 1
            return Example(example.name, example.status, example.body, .failed(.shieldedPaymentsUnavailable(cause)))
        }
        XCTAssertEqual(replaced, 2)
        await sweep(.placeShieldedOrder, examples)
    }

    private var placeOrderExamples: [Example] {
        let inProgress = [
            Example("REQUEST_IN_PROGRESS repeated", 409, Fixtures.errorRequestInProgress, .failed(.stillProcessing)),
            Example("REQUEST_IN_PROGRESS without retryAfter", 409, Fixtures.errorRequestInProgressWithoutRetryAfter,
                    .failed(.stillProcessing)),
        ]
        // An order send whose outcome is unknown reports that the order may exist (AC-16).
        return (orderExamples + inProgress + errorExamples(signedIn: true)).map { example in
            guard case .failed(let error) = example.expected, CardsRelayAPI.leavesOrderUnknown(error) else {
                return example
            }
            var marked = Example(example.name, example.status, example.body, .failed(.orderMayExist(after: error)))
            marked.failure = example.failure
            return marked
        }
    }

    func testOrderByIdSweep() async {
        await sweep(.orderById, orderExamples + errorExamples(signedIn: true))
    }

    func testOrderByTransactionSweep() async {
        await sweep(.orderByTransaction, orderExamples + errorExamples(signedIn: true))
    }

    // MARK: - Local refusals still write one line

    func testLocalRefusalsWriteOneLineWithoutSecrets() async {
        for call in SweepCall.allCases {
            let (outcome, lines) = await runLocal(call, network: .devnet, walletId: wallet, code: loginCode)
            assertLocal(call, "devnet", outcome, .failed(.notAvailableOnNetwork), lines)
        }
        for (name, code) in [("short code", "12345"), ("letters", "12a456"), ("long code", "1234567")] {
            let (outcome, lines) = await runLocal(.verifyLoginCode, network: .testnet, walletId: wallet, code: code)
            assertLocal(.verifyLoginCode, name, outcome, .failed(.invalidInput(inputs: ["code"])), lines,
                        extraHidden: [code])
        }
        for call in [SweepCall.verifyLoginCode, .placeOrder, .placeShieldedOrder, .orderById, .orderByTransaction] {
            let (outcome, lines) = await runLocal(call, network: .testnet, walletId: nil, code: loginCode)
            assertLocal(call, "no active wallet", outcome, .failed(.noSession), lines)
        }
        let (outcome, lines) = await runLocal(.orderByTransaction, network: .testnet, walletId: wallet,
                                              code: loginCode, txid: "not-a-txid")
        assertLocal(.orderByTransaction, "malformed txid", outcome, .failed(.invalidInput(inputs: ["txid"])), lines)
    }

    // MARK: - Examples

    private var orderExamples: [Example] {
        let second = "0b8f4a52-0000-4000-8000-000000000002"
        let third = "0b8f4a52-0000-4000-8000-000000000003"
        let shielded = "0b8f4a52-0000-4000-8000-000000000005"
        let unreadable = SweepOutcome.failed(.unexpectedResponse(httpStatus: 200))
        func order(_ name: String, _ body: String, _ summary: OrderSummary) -> Example {
            Example("order: \(name)", 200, body, .order(summary))
        }
        func rejected(_ name: String, _ body: String, _ reason: CardsRelayOrderReason) -> Example {
            order(name, body, OrderSummary(status: .rejected, reason: reason))
        }
        return [
            order("create response", Fixtures.createdOrder, OrderSummary(status: .unpaid)),
            order("shielded, unpaid", Fixtures.shieldedOrder,
                  OrderSummary(status: .unpaid, id: shielded, network: .shielded)),
            order("shielded, unpaid, from staging", Fixtures.stagingShieldedOrder,
                  OrderSummary(status: .unpaid, id: "0b8f4a52-0000-4000-8000-000000000006", network: .shielded,
                               savings: 70)),
            order("shielded, fulfilled", Fixtures.shieldedFulfilledOrder,
                  OrderSummary(status: .fulfilled, id: shielded, network: .shielded, cards: 1,
                               first: CardSummary("TEST-6A3A-36D8-F87E"))),
            order("unknown payment network", Fixtures.orderOnUnknownNetwork,
                  OrderSummary(status: .unpaid, network: .unrecognised)),
            order("without a payment network", Fixtures.orderWithoutNetwork,
                  OrderSummary(status: .unpaid, network: .notNamed)),
            order("premium card", Fixtures.premiumOrder, OrderSummary(status: .unpaid, id: second, savings: -150)),
            order("without refund address", Fixtures.orderWithoutRefundAddress,
                  OrderSummary(status: .unpaid, id: third)),
            order("unknown fields", Fixtures.orderWithUnknownFields, OrderSummary(status: .unpaid)),
            order("fulfilled, two pin cards", Fixtures.fulfilledTwoPinCards,
                  OrderSummary(status: .fulfilled, cards: 2, first: CardSummary("TEST-6A3A-36D8-F87E"))),
            order("fulfilled, number card", Fixtures.fulfilledNumberCard,
                  OrderSummary(status: .fulfilled, cards: 1, first: CardSummary("FAKE-NUM-3333"))),
            order("fulfilled, barcode card with value and format", Fixtures.fulfilledBarcodeCard,
                  OrderSummary(status: .fulfilled, cards: 1,
                               first: CardSummary("TEST-7C2E-5B10-A3F9", barcodeValue: "4000123456789012",
                                                  barcodeFormat: .code128))),
            order("fulfilled, barcode card with value and no format",
                  Fixtures.fulfilledBarcodeValueWithoutFormatCard,
                  OrderSummary(status: .fulfilled, cards: 1,
                               first: CardSummary("TEST-1D4F-8E27-B6C0", barcodeValue: "4000123456780019"))),
            order("fulfilled, url card", Fixtures.fulfilledUrlCard,
                  OrderSummary(status: .fulfilled, cards: 1, first: CardSummary("FAKE-URL-5555"))),
            order("fulfilled, unknown redeemType", Fixtures.fulfilledUnknownRedeemTypeCard,
                  OrderSummary(status: .fulfilled, cards: 1, first: CardSummary("FAKE-NEW-6666"))),
            order("paid, no cards yet", Fixtures.paidOrderWithoutCards, OrderSummary(status: .paid)),
            order("paid, cards issued so far", Fixtures.paidOrderWithIssuedCards,
                  OrderSummary(status: .paid, cards: 1, first: CardSummary("TEST-6A3A-36D8-F87E"))),
            order("paid, empty cards", Fixtures.paidOrderWithEmptyCards, OrderSummary(status: .paid, cards: 0)),
            rejected("QUOTE_EXPIRED", Fixtures.rejectedQuoteExpired, .quoteExpired),
            rejected("UNDERPAID", Fixtures.rejectedUnderpaid, .underpaid),
            rejected("CANCELLED", Fixtures.rejectedCancelled, .cancelled),
            rejected("REFUND_PENDING", Fixtures.rejectedRefundPending, .refundPending),
            rejected("FULFILMENT_FAILED", Fixtures.rejectedFulfilmentFailed, .fulfilmentFailed),
            rejected("unknown reason", Fixtures.rejectedUnknownReason, .unrecognised("SUPPLIER_ON_STRIKE")),
            order("REFUNDED with refund", Fixtures.rejectedRefunded,
                  OrderSummary(status: .rejected, reason: .refunded, hasRefund: true)),
            order("REFUNDED with three refund fields", Fixtures.rejectedRefundedWithThreeRefundFields,
                  OrderSummary(status: .rejected, reason: .refunded)),
            order("REFUNDED without refund", Fixtures.rejectedRefundedWithoutRefund,
                  OrderSummary(status: .rejected, reason: .refunded)),
            order("partial refund pending", Fixtures.partialRefundPending,
                  OrderSummary(status: .fulfilled, cards: 1, partialStatus: .refundPending,
                               first: CardSummary("TEST-6A3A-36D8-F87E"))),
            order("partial refund sent", Fixtures.partialRefundRefunded,
                  OrderSummary(status: .fulfilled, cards: 1, partialStatus: .refunded, partialHasDetails: true,
                               first: CardSummary("TEST-6A3A-36D8-F87E"))),
            order("partial refund sent, three details", Fixtures.partialRefundRefundedWithThreeDetails,
                  OrderSummary(status: .fulfilled, cards: 1, partialStatus: .refunded,
                               first: CardSummary("TEST-6A3A-36D8-F87E"))),
            order("partial refund unknown status", Fixtures.partialRefundUnknownStatus,
                  OrderSummary(status: .fulfilled, cards: 1, partialStatus: .unrecognised("REFUND_STUCK"),
                               first: CardSummary("TEST-6A3A-36D8-F87E"))),
            order("unrecognised status", Fixtures.unrecognisedStatusOrder,
                  OrderSummary(status: .unrecognised("on_hold"))),
            Example("order without expiresAt", 200, Fixtures.orderWithoutExpiresAt, unreadable),
            Example("order without status", 200, Fixtures.orderWithoutStatus, unreadable),
            Example("order without id", 200, Fixtures.orderWithoutId, unreadable),
            Example("order without payment amount", 200, Fixtures.orderWithoutPaymentAmount, unreadable),
            Example("order with unreadable expiresAt", 200, Fixtures.orderWithUnreadableExpiresAt, unreadable),
        ]
    }

    private func errorExamples(signedIn: Bool) -> [Example] {
        func amount(_ text: String) -> CardsRelayAmount { CardsRelayAmount(text: text) }
        func refused(_ name: String, _ status: Int, _ body: String, _ error: CardsRelayError) -> Example {
            Example("error: \(name)", status, body, .failed(error))
        }
        let unknown = CardsRelayError.unrecognised(code: "BRAND_NEW_REFUSAL", httpStatus: 422, inputs: ["widget"])
        var examples = [
            refused("VALIDATION_ERROR on email (guide)", 400, Fixtures.errorGuideExample,
                    .invalidInput(inputs: ["email"])),
            refused("SERVICE_UNAVAILABLE", 503, Fixtures.errorServiceUnavailable, .serviceUnavailable),
            refused("RATE_LIMITED", 429, Fixtures.errorRateLimited, .rateLimited(retryAfter: 30)),
            refused("CODE_INVALID", 400, Fixtures.errorCodeInvalid, .codeInvalid(attemptsLeft: 2)),
            refused("CODE_INVALID without attemptsLeft", 400, Fixtures.errorCodeInvalidWithoutAttempts,
                    .codeInvalid(attemptsLeft: nil)),
            refused("CODE_EXPIRED", 400, Fixtures.errorCodeExpired, .codeExpired),
            refused("TOO_MANY_ATTEMPTS", 400, Fixtures.errorTooManyAttempts, .tooManyAttempts),
            refused("MERCHANT_NOT_FOUND", 404, Fixtures.errorMerchantNotFound, .merchantNotFound),
            refused("ORDER_NOT_FOUND", 404, Fixtures.errorOrderNotFound, .orderNotFound),
            refused("NOT_FOUND", 404, Fixtures.errorNotFound, .endpointNotFound),
            refused("404 with an HTML page", 404, Fixtures.htmlErrorPage, .endpointNotFound),
            refused("404 without a body", 404, "", .endpointNotFound),
            refused("VALIDATION_ERROR on several fields (400)", 400, Fixtures.errorValidation,
                    .invalidInput(inputs: ["code", "email"])),
            refused("VALIDATION_ERROR on several fields (422)", 422, Fixtures.errorValidation,
                    .invalidInput(inputs: ["code", "email"])),
            refused("VALIDATION_ERROR on code only", 400, Fixtures.errorValidationCodeOnly,
                    .invalidInput(inputs: ["code"])),
            refused("VALIDATION_ERROR on refundAddress", 422, Fixtures.errorValidationRefundAddress,
                    .invalidInput(inputs: ["refundAddress"])),
            refused("VALIDATION_ERROR on network", 422, Fixtures.errorValidationNetwork,
                    .invalidInput(inputs: ["network"])),
            refused("VALIDATION_ERROR on network and refundAddress", 422,
                    Fixtures.errorValidationNetworkAndRefundAddress,
                    .invalidInput(inputs: ["network", "refundAddress"])),
            refused("VALIDATION_ERROR on Idempotency-Key", 400, Fixtures.errorValidationIdempotencyKey,
                    .invalidInput(inputs: ["Idempotency-Key"])),
            refused("AMOUNT_BELOW_LIMIT", 422, Fixtures.errorAmountBelowLimit,
                    .amountBelowLimit(inputs: ["fiatAmount"], min: amount("5.00"), max: amount("200.00"))),
            refused("AMOUNT_BELOW_LIMIT without hints", 422, Fixtures.errorAmountBelowLimitWithoutHints,
                    .amountBelowLimit(inputs: ["fiatAmount"], min: nil, max: nil)),
            refused("AMOUNT_ABOVE_LIMIT", 422, Fixtures.errorAmountAboveLimit,
                    .amountAboveLimit(inputs: ["fiatAmount"], min: amount("5.00"), max: amount("200.00"))),
            refused("DENOMINATION_NOT_OFFERED", 422, Fixtures.errorDenominationNotOffered,
                    .denominationNotOffered(inputs: ["denomination"])),
            refused("OUT_OF_STOCK", 422, Fixtures.errorOutOfStock, .outOfStock(inputs: ["quantity"], available: 1)),
            refused("OUT_OF_STOCK without fields", 422, Fixtures.errorOutOfStockWithoutFields,
                    .outOfStock(inputs: [], available: nil)),
            refused("QUANTITY_ABOVE_LIMIT", 422, Fixtures.errorQuantityAboveLimit,
                    .quantityAboveLimit(inputs: ["quantity"], maxQuantity: 3)),
            refused("MIXED_CART_NOT_SUPPORTED", 422, Fixtures.errorMixedCartNotSupported, .mixedCartNotSupported),
            refused("DAILY_LIMIT_REACHED", 422, Fixtures.errorDailyLimitReached, .dailyLimitReached),
            refused("CRYPTO_UNAVAILABLE", 422, Fixtures.errorCryptoUnavailable, .cryptoUnavailable),
            refused("MERCHANT_DISABLED", 422, Fixtures.errorMerchantDisabled, .merchantDisabled),
            refused("ORDER_REFUSED", 403, Fixtures.errorOrderRefused, .orderRefused),
            refused("UNPAID_ORDERS_BLOCK", 403, Fixtures.errorUnpaidOrdersBlock, .unpaidOrdersPaused(retryAfter: nil)),
            refused("IDEMPOTENCY_CONFLICT", 409, Fixtures.errorIdempotencyConflict, .idempotencyConflict),
            refused("CLIENT_UNKNOWN", 400, Fixtures.errorClientUnknown, .clientUnknown),
            refused("METHOD_NOT_ALLOWED", 405, Fixtures.errorMethodNotAllowed, .methodNotAllowed),
            refused("PAYLOAD_TOO_LARGE", 413, Fixtures.errorPayloadTooLarge, .payloadTooLarge),
            refused("REGION_NOT_ALLOWED", 403, Fixtures.errorRegionNotAllowed, .regionNotAllowed),
            refused("unknown code", 422, Fixtures.errorUnknownCode, unknown),
            refused("unknown code on 503", 503, Fixtures.errorUnknownCode,
                    .unrecognised(code: "BRAND_NEW_REFUSAL", httpStatus: 503, inputs: ["widget"])),
            refused("502 with an HTML page", 502, Fixtures.htmlErrorPage, .unexpectedResponse(httpStatus: 502)),
            refused("400 without a body", 400, "", .unexpectedResponse(httpStatus: 400)),
            Example.connectionFailure,
        ]
        if !signedIn {
            // On a signed-in call a 401 starts a renewal, which other tests cover; here it is one request.
            examples.append(refused("AUTH_INVALID", 401, Fixtures.errorAuthInvalid, .authInvalid))
            examples.append(refused("unknown code on 401", 401, Fixtures.errorUnknownCode,
                                    .unrecognised(code: "BRAND_NEW_REFUSAL", httpStatus: 401, inputs: ["widget"])))
        }
        return examples
    }

    // MARK: - Running one example

    private func orderRequest(_ paymentNetwork: CardsRelayPaymentNetwork) -> CardsRelayOrderRequest {
        CardsRelayOrderRequest(merchantId: "4f1c-fixed", amount: .denomination(CardsRelayAmount(text: "25")),
                               refundAddress: neverLoggedAddress, attemptKey: neverLoggedAttempt,
                               paymentNetwork: paymentNetwork)
    }

    private func stubPath(for call: SweepCall, cardId: String) -> String {
        switch call {
        case .sendLoginCode: return "/login"
        case .verifyLoginCode: return "/verify-email"
        case .merchant: return "/merchants/\(cardId)"
        case .placeOrder, .placeShieldedOrder, .orderByTransaction: return "/gift-cards"
        case .orderById: return "/gift-cards/\(orderId)"
        }
    }

    private func perform(_ call: SweepCall, api: CardsRelayAPI, code: String, txid: String,
                         cardId: String) async -> SweepOutcome {
        do {
            switch call {
            case .sendLoginCode:
                return .sent(validFor: try await api.sendLoginCode(email: email).validFor)
            case .verifyLoginCode:
                let expected = CardsRelaySessionKey(walletId: wallet, network: .testnet)
                try await api.verifyLoginCode(code, email: email, expecting: expected)
                return .verified
            case .merchant:
                return .merchant(try await api.merchant(id: cardId))
            case .placeOrder:
                return .order(OrderSummary(try await place(.core, api: api)))
            case .placeShieldedOrder:
                return .order(OrderSummary(try await place(.shielded, api: api)))
            case .orderById:
                return .order(OrderSummary(try await api.order(id: orderId)))
            case .orderByTransaction:
                return .order(OrderSummary(try await api.order(paidByTransaction: txid)))
            }
        } catch let error as CardsRelayError {
            return .failed(error)
        } catch {
            return .notACardsRelayError("\(error)")
        }
    }

    private func place(_ paymentNetwork: CardsRelayPaymentNetwork, api: CardsRelayAPI) async throws -> CardsRelayOrder {
        try await api.placeOrder(orderRequest(paymentNetwork),
                                 expecting: CardsRelaySessionKey(walletId: wallet, network: .testnet))
    }

    private func makeAPI(network: WalletEnvironment.NetworkKind, walletId: Data?, store: InMemoryCardsRelaySessionStore,
                         recorder: LogRecorder) -> CardsRelayAPI {
        let transport = CardsRelayTransport(configuration: CardsRelayStubURLProtocol.makeConfiguration())
        let coordinators = CardsRelaySessionCoordinators(store: store, transport: transport)
        let context = CardsRelayCallContext(walletId: walletId, network: network)
        return CardsRelayAPI(callContext: FixedCallContext(context: context), coordinators: coordinators,
                             transport: transport, log: { recorder.append($0) }, sleep: { _ in })
    }

    private func sweep(_ call: SweepCall, _ examples: [Example], file: StaticString = #filePath,
                       line: UInt = #line) async {
        XCTAssertFalse(examples.isEmpty, file: file, line: line)
        for example in examples {
            CardsRelayStubURLProtocol.reset()
            let store = InMemoryCardsRelaySessionStore()
            let recorder = LogRecorder()
            let label = "\(call.logName) / \(example.name)"
            if call.needsSession {
                try? await store.save(sessionPair, for: CardsRelaySessionKey(walletId: wallet, network: .testnet))
            }
            // A merchant example is asked for by its own id: an answer for another card is refused.
            var cardId = merchantId
            if case .merchant(let merchant) = example.expected { cardId = merchant.id }
            let path = stubPath(for: call, cardId: cardId)
            if let failure = example.failure {
                CardsRelayStubURLProtocol.stub(path: path, answer: .failure(failure))
            } else {
                CardsRelayStubURLProtocol.stub(path: path, status: example.status, body: example.body)
            }
            let api = makeAPI(network: .testnet, walletId: wallet, store: store, recorder: recorder)
            let outcome = await perform(call, api: api, code: loginCode, txid: paidTxId, cardId: cardId)
            XCTAssertEqual(outcome, example.expected, "[\(label)] wrong result", file: file, line: line)
            // No automatic repeat (AC-04): one send per example; a placeOrder that is still in progress is the one
            // call that sends again, 3 times at most.
            let stillProcessing = call.paymentNetwork != nil
                && example.expected == .failed(.orderMayExist(after: .stillProcessing))
            XCTAssertEqual(CardsRelayStubURLProtocol.requests.count, stillProcessing ? 4 : 1,
                           "[\(label)] wrong number of sends", file: file, line: line)
            assertLog(recorder.lines, LogCheck(label: label, call: call, outcome: example.expected,
                                               hidden: hiddenValues(fromJSON: example.body)), file: file, line: line)
        }
    }

    private func runLocal(_ call: SweepCall, network: WalletEnvironment.NetworkKind, walletId: Data?, code: String,
                          txid: String? = nil) async -> (SweepOutcome, [String]) {
        CardsRelayStubURLProtocol.reset()
        let store = InMemoryCardsRelaySessionStore()
        let recorder = LogRecorder()
        if call.needsSession, let walletId = walletId {
            try? await store.save(sessionPair, for: CardsRelaySessionKey(walletId: walletId, network: network))
        }
        let api = makeAPI(network: network, walletId: walletId, store: store, recorder: recorder)
        let outcome = await perform(call, api: api, code: code, txid: txid ?? paidTxId, cardId: merchantId)
        XCTAssertEqual(CardsRelayStubURLProtocol.requests.count, 0, "\(call.logName): a local refusal sent a request")
        return (outcome, recorder.lines)
    }

    private func assertLocal(_ call: SweepCall, _ name: String, _ outcome: SweepOutcome, _ expected: SweepOutcome,
                             _ lines: [String], extraHidden: [String] = [], file: StaticString = #filePath,
                             line: UInt = #line) {
        let label = "\(call.logName) / local refusal: \(name)"
        XCTAssertEqual(outcome, expected, "[\(label)] wrong result", file: file, line: line)
        assertLog(lines, LogCheck(label: label, call: call, outcome: expected, hidden: extraHidden),
                  file: file, line: line)
    }

    // MARK: - Log scan

    private struct LogCheck {
        let label: String
        let call: SweepCall
        let outcome: SweepOutcome
        let hidden: [String]

        /// An order names its payment network, and so does a failed shielded placement.
        var paymentNetworks: [String] {
            switch outcome {
            case .order(let order): return ["paymentNetwork=\(order.network)"]
            case .failed: return call.paymentNetwork == .shielded ? ["paymentNetwork=shielded"] : []
            case .sent, .verified, .merchant, .notACardsRelayError: return []
            }
        }
    }

    private func assertLog(_ lines: [String], _ check: LogCheck, file: StaticString, line: UInt) {
        let (label, call, success, hidden) = (check.label, check.call, check.outcome.isSuccess, check.hidden)
        XCTAssertEqual(lines.count, 1, "[\(label)] one log line per call, got \(lines)", file: file, line: line)
        guard let text = lines.first else { return }
        XCTAssertTrue(text.contains("call=\(call.logName) "), "[\(label)] call missing in: \(text)",
                      file: file, line: line)
        XCTAssertTrue(text.contains("network="), "[\(label)] network missing in: \(text)", file: file, line: line)
        XCTAssertEqual(text.contains("outcome=success"), success, "[\(label)] outcome wrong in: \(text)",
                       file: file, line: line)
        XCTAssertEqual(text.components(separatedBy: " ").filter { $0.hasPrefix("paymentNetwork=") },
                       check.paymentNetworks, "[\(label)] payment network wrong in: \(text)", file: file, line: line)
        let scanList = hidden + [Fixtures.shieldedAddress, email, loginCode, neverLoggedAddress,
                                 sessionPair.accessToken, sessionPair.refreshToken, Fixtures.errorMessageText]
        for value in Set(scanList) where !value.isEmpty && carries(text, value) {
            XCTFail("[\(label)] the log line carries \(value): \(text)", file: file, line: line)
        }
    }

    /// Short values (a PIN) match only as a whole token: they would otherwise be found inside an order id.
    private func carries(_ text: String, _ value: String) -> Bool {
        if value.count >= 6 { return text.contains(value) }
        var rest = text.startIndex..<text.endIndex
        while let found = text.range(of: value, range: rest) {
            let before = found.lowerBound > text.startIndex ? text[text.index(before: found.lowerBound)] : nil
            let after = found.upperBound < text.endIndex ? text[found.upperBound] : nil
            let attached = (before.map { $0.isLetter || $0.isNumber } ?? false)
                || (after.map { $0.isLetter || $0.isNumber } ?? false)
            if !attached { return true }
            rest = found.upperBound..<text.endIndex
        }
        return false
    }

    /// The values of the secret-bearing keys of one fixture, read from its JSON.
    private func hiddenValues(fromJSON body: String) -> [String] {
        let secretKeys: Set<String> = ["accessToken", "refreshToken", "number", "pin", "barcodeValue", "barcodeUrl",
                                       "redeemUrl", "redeemUrlChallenge", "refundAddress", "message"]
        guard let root = try? JSONSerialization.jsonObject(with: Data(body.utf8)) else { return [] }
        var found: [String] = []
        func walk(_ node: Any, parentKey: String?) {
            if let object = node as? [String: Any] {
                for (key, value) in object {
                    if let text = value as? String {
                        let isRefundAddress = key == "address"
                            && (parentKey == "refund" || parentKey == "partialRefund")
                        let isEchoedField = parentKey == "fields" && text.count >= 8
                        if secretKeys.contains(key) || isRefundAddress || isEchoedField { found.append(text) }
                        if parentKey == "paymentUrls" {
                            found += [text, String(text.dropFirst("dash:".count).prefix { $0 != "?" })]
                        }
                    }
                    walk(value, parentKey: key)
                }
            } else if let array = node as? [Any] {
                for item in array { walk(item, parentKey: parentKey) }
            }
        }
        walk(root, parentKey: nil)
        return found
    }
}
