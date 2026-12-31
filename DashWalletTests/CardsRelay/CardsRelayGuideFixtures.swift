//
//  CardsRelayGuideFixtures.swift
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

import Foundation

/// JSON written by hand with made-up values. It copies the shapes of the CardsRelay client API
/// guide of 22 December 2026, not a recorded response (`stagingShieldedOrder` is the exception).
/// The card numbers carry the guide's `TEST-` prefix or a `FAKE-` one; no value is a real code, address or
/// credential, except that answer's refund address, a public test address.
enum CardsRelayGuideFixtures {
    // MARK: - Sign in (guide §2)

    /// `POST /login` 202.
    static let loginCodeSent = """
    {"expiresIn": 600}
    """

    /// `POST /verify-email` and `POST /refresh-token` 200.
    static let issuedSessionPair = """
    {"accessToken": "test-access-1", "refreshToken": "test-refresh-1"}
    """

    // MARK: - Merchants (guide §3)

    static let fixedMerchant = """
    {
      "id": "demo-product-fixed",
      "enabled": true,
      "denominationsType": "fixed",
      "denominations": ["10", "25", "50"],
      "savingsPercentage": 350,
      "savingsByDenomination": {"10": 300, "25": 350},
      "redeemType": "pin",
      "stock": {"10": 4, "25": 12, "50": 0},
      "name": "Demo Store"
    }
    """

    static let rangeMerchant = """
    {
      "id": "demo-product-range",
      "enabled": true,
      "denominationsType": "range",
      "denominations": ["5", "500.50"],
      "savingsPercentage": 200,
      "savingsByRange": [
        {"min": "5", "max": "99.99", "bps": 200},
        {"min": "100", "max": "500.50", "bps": 450}
      ],
      "redeemType": "url"
    }
    """

    static let soldOutDenominationMerchant = """
    {
      "id": "demo-soldout-fixed",
      "enabled": true,
      "denominationsType": "fixed",
      "denominations": ["25", "50"],
      "savingsPercentage": 100,
      "savingsByDenomination": {"25": 100},
      "redeemType": "number",
      "stock": {"25": 3, "50": 0}
    }
    """

    static let premiumFixedMerchant = """
    {
      "id": "demo-premium-fixed",
      "enabled": true,
      "denominationsType": "fixed",
      "denominations": ["20", "40"],
      "savingsPercentage": -150,
      "savingsByDenomination": {"20": -150, "40": -100},
      "redeemType": "barcode",
      "stock": {"20": 1, "40": 2}
    }
    """

    static let premiumRangeMerchant = """
    {
      "id": "demo-premium-range",
      "enabled": true,
      "denominationsType": "range",
      "denominations": ["10", "100"],
      "savingsPercentage": -150,
      "savingsByRange": [{"min": "10", "max": "100", "bps": -150}],
      "redeemType": "pin"
    }
    """

    static let unknownDenominationsTypeMerchant = """
    {
      "id": "demo-giftbox",
      "enabled": true,
      "denominationsType": "giftbox",
      "denominations": ["10"],
      "savingsPercentage": 0,
      "redeemType": "pin"
    }
    """

    static let nullRedeemTypeMerchant = """
    {
      "id": "demo-null-redeem-fixed",
      "enabled": false,
      "denominationsType": "fixed",
      "denominations": ["10"],
      "savingsPercentage": 100,
      "savingsByDenomination": {"10": 100},
      "redeemType": null,
      "stock": {"10": 1}
    }
    """

    static let unknownRedeemTypeMerchant = """
    {
      "id": "demo-qr-fixed",
      "enabled": true,
      "denominationsType": "fixed",
      "denominations": ["10"],
      "savingsPercentage": 100,
      "savingsByDenomination": {"10": 100},
      "redeemType": "qr",
      "stock": {"10": 1}
    }
    """

    static let fractionalAmountMerchant = """
    {
      "id": "demo-fraction-range",
      "enabled": true,
      "denominationsType": "range",
      "denominations": ["52.5", "not-a-number"],
      "savingsPercentage": 0,
      "savingsByRange": [{"min": "52.5", "max": "not-a-number", "bps": 0}],
      "redeemType": "pin"
    }
    """

    static let unknownFieldsMerchant = """
    {
      "id": "demo-extra-fixed",
      "enabled": true,
      "denominationsType": "fixed",
      "denominations": ["10"],
      "savingsPercentage": 100,
      "savingsByDenomination": {"10": 100},
      "redeemType": "pin",
      "stock": {"10": 2},
      "futureField": {"nested": [1, 2, 3]},
      "anotherNewKey": "value"
    }
    """

    // MARK: - Error bodies (guide §1/§2/§4/§8/§9)

    /// The message text every error fixture carries; no decoded error may contain it.
    static let errorMessageText = "Fixture refusal text 7f3a"

    static let errorGuideExample = """
    {"code": "VALIDATION_ERROR", "message": "Fixture refusal text 7f3a", "fields": {"email": "not-an-email-value"}}
    """

    static let errorAuthInvalid = """
    {"code": "AUTH_INVALID", "message": "Fixture refusal text 7f3a"}
    """

    static let errorServiceUnavailable = """
    {"code": "SERVICE_UNAVAILABLE", "message": "Fixture refusal text 7f3a"}
    """

    static let errorRateLimited = """
    {"code": "RATE_LIMITED", "message": "Fixture refusal text 7f3a", "retryAfter": 30}
    """

    static let errorCodeInvalid = """
    {"code": "CODE_INVALID", "message": "Fixture refusal text 7f3a", "attemptsLeft": 2}
    """

    static let errorCodeInvalidWithoutAttempts = """
    {"code": "CODE_INVALID", "message": "Fixture refusal text 7f3a"}
    """

    static let errorCodeExpired = """
    {"code": "CODE_EXPIRED", "message": "Fixture refusal text 7f3a"}
    """

    static let errorTooManyAttempts = """
    {"code": "TOO_MANY_ATTEMPTS", "message": "Fixture refusal text 7f3a"}
    """

    static let errorMerchantNotFound = """
    {"code": "MERCHANT_NOT_FOUND", "message": "Fixture refusal text 7f3a"}
    """

    static let errorOrderNotFound = """
    {"code": "ORDER_NOT_FOUND", "message": "Fixture refusal text 7f3a"}
    """

    /// The answer for an order that belongs to another CardsRelay account: the same code, with the message and the
    /// echoed field of a read that found a row (AC-20).
    static let errorOrderNotFoundOfAnotherAccount = """
    {"code": "ORDER_NOT_FOUND", "message": "Fixture refusal text for another account 51bd", \
    "fields": {"id": "0b8f4a52-0000-4000-8000-000000000001"}}
    """

    static let errorNotFound = """
    {"code": "NOT_FOUND", "message": "Fixture refusal text 7f3a"}
    """

    static let errorValidation = """
    {"code": "VALIDATION_ERROR", "message": "Fixture refusal text 7f3a", "fields": {"email": "not-an-email-value", \
    "code": "12"}}
    """

    static let errorValidationCodeOnly = """
    {"code": "VALIDATION_ERROR", "message": "Fixture refusal text 7f3a", "fields": {"code": "12"}}
    """

    static let errorValidationRefundAddress = """
    {"code": "VALIDATION_ERROR", "message": "Fixture refusal text 7f3a", "fields": {"refundAddress": \
    "yFakeBadChecksum00000000000000000000"}}
    """

    static let errorValidationNetwork = """
    {"code": "VALIDATION_ERROR", "message": "Fixture refusal text 7f3a", "fields": {"network": "not-available"}}
    """

    static let errorValidationNetworkAndRefundAddress = """
    {"code": "VALIDATION_ERROR", "message": "Fixture refusal text 7f3a", "fields": {"network": "not-available", \
    "refundAddress": "yFakeBadChecksum00000000000000000000"}}
    """

    static let errorValidationIdempotencyKey = """
    {"code": "VALIDATION_ERROR", "message": "Fixture refusal text 7f3a", "fields": {"Idempotency-Key": "missing"}}
    """

    static let errorAmountBelowLimit = """
    {"code": "AMOUNT_BELOW_LIMIT", "message": "Fixture refusal text 7f3a", "fields": {"fiatAmount": "1.00", \
    "min": "5.00", "max": "200.00"}}
    """

    static let errorAmountBelowLimitWithoutHints = """
    {"code": "AMOUNT_BELOW_LIMIT", "message": "Fixture refusal text 7f3a", "fields": {"fiatAmount": "1.00"}}
    """

    static let errorAmountAboveLimit = """
    {"code": "AMOUNT_ABOVE_LIMIT", "message": "Fixture refusal text 7f3a", "fields": {"fiatAmount": "900.00", \
    "min": "5.00", "max": "200.00"}}
    """

    static let errorDenominationNotOffered = """
    {"code": "DENOMINATION_NOT_OFFERED", "message": "Fixture refusal text 7f3a", "fields": {"denomination": "17"}}
    """

    static let errorOutOfStock = """
    {"code": "OUT_OF_STOCK", "message": "Fixture refusal text 7f3a", "fields": {"quantity": 3, "available": 1}}
    """

    static let errorOutOfStockWithoutFields = """
    {"code": "OUT_OF_STOCK", "message": "Fixture refusal text 7f3a"}
    """

    static let errorQuantityAboveLimit = """
    {"code": "QUANTITY_ABOVE_LIMIT", "message": "Fixture refusal text 7f3a", "fields": {"quantity": 9, \
    "max_quantity": 3}}
    """

    static let errorMixedCartNotSupported = """
    {"code": "MIXED_CART_NOT_SUPPORTED", "message": "Fixture refusal text 7f3a"}
    """

    static let errorDailyLimitReached = """
    {"code": "DAILY_LIMIT_REACHED", "message": "Fixture refusal text 7f3a"}
    """

    static let errorCryptoUnavailable = """
    {"code": "CRYPTO_UNAVAILABLE", "message": "Fixture refusal text 7f3a"}
    """

    static let errorMerchantDisabled = """
    {"code": "MERCHANT_DISABLED", "message": "Fixture refusal text 7f3a"}
    """

    static let errorOrderRefused = """
    {"code": "ORDER_REFUSED", "message": "Fixture refusal text 7f3a"}
    """

    /// Not in the guide of 10 December 2026; read by the Android wallet.
    static let errorUnpaidOrdersBlock = """
    {"code": "UNPAID_ORDERS_BLOCK", "message": "Fixture refusal text 7f3a"}
    """

    static let errorIdempotencyConflict = """
    {"code": "IDEMPOTENCY_CONFLICT", "message": "Fixture refusal text 7f3a"}
    """

    static let errorClientUnknown = """
    {"code": "CLIENT_UNKNOWN", "message": "Fixture refusal text 7f3a"}
    """

    static let errorMethodNotAllowed = """
    {"code": "METHOD_NOT_ALLOWED", "message": "Fixture refusal text 7f3a"}
    """

    static let errorPayloadTooLarge = """
    {"code": "PAYLOAD_TOO_LARGE", "message": "Fixture refusal text 7f3a"}
    """

    static let errorRegionNotAllowed = """
    {"code": "REGION_NOT_ALLOWED", "message": "Fixture refusal text 7f3a"}
    """

    static let errorRequestInProgress = """
    {"code": "REQUEST_IN_PROGRESS", "message": "Fixture refusal text 7f3a", "retryAfter": 2}
    """

    static let errorRequestInProgressWithoutRetryAfter = """
    {"code": "REQUEST_IN_PROGRESS", "message": "Fixture refusal text 7f3a"}
    """

    static let errorUnknownCode = """
    {"code": "BRAND_NEW_REFUSAL", "message": "Fixture refusal text 7f3a", "fields": {"widget": "echoed-user-value"}}
    """

    static let htmlErrorPage = """
    <html><body><h1>Bad Gateway</h1></body></html>
    """

    // MARK: - Orders (guide §4/§5)

    /// Shared order fields. The status and `expiresAt` are added by each fixture so the missing-field cases can
    /// leave them out.
    private static let orderCommon = """
    "id": "0b8f4a52-0000-4000-8000-000000000001",
    "paymentCryptoAmount": "1.2345",
    "paymentCryptoCurrency": "DASH",
    "paymentFiatAmount": "47.50",
    "paymentFiatCurrency": "USD",
    "rate": "38.4615",
    "percentDiscount": "5.0",
    "savings": 500,
    "network": "core",
    "paymentUrls": {"DASH.DASH": "dash:yFakeAddressFixture000000000000000000?amount=1.2345"},
    "refundAddress": "yFakeAddressFixture000000000000000000",
    "merchantId": "demo-product-fixed",
    "createdAt": "2026-11-18T15:00:00Z"
    """

    static let orderExpiresAtText = "2026-11-18T15:30:00Z"

    /// Guide §4 create response.
    static let createdOrder = """
    {
      "id": "0b8f4a52-0000-4000-8000-000000000001",
      "status": "unpaid",
      "paymentCryptoAmount": "1.2345",
      "paymentCryptoCurrency": "DASH",
      "paymentFiatAmount": "47.50",
      "paymentFiatCurrency": "USD",
      "rate": "38.4615",
      "percentDiscount": "5.0",
      "savings": 500,
      "network": "core",
      "paymentUrls": {"DASH.DASH": "dash:yFakeAddressFixture000000000000000000?amount=1.2345"},
      "expiresAt": "2026-11-18T15:30:00Z",
      "refundAddress": "yFakeAddressFixture000000000000000000",
      "merchantId": "demo-product-fixed",
      "createdAt": "2026-11-18T15:00:00Z"
    }
    """

    /// A testnet shielded address made of the type byte and 43 equal bytes; nobody holds its key.
    static let shieldedAddress = "tdash1zppyysjzgfpyysjzgfpyysjzgfpyysjzgfpyysjzgfpyysjzgfpyysjzgfpyysjzgfpyysszg553c"

    /// The guide describes a shielded answer in words and gives no example of one.
    private static let shieldedOrderCommon = """
    "id": "0b8f4a52-0000-4000-8000-000000000005",
    "paymentCryptoAmount": "0.6172",
    "paymentCryptoCurrency": "DASH",
    "paymentFiatAmount": "23.75",
    "paymentFiatCurrency": "USD",
    "rate": "38.4615",
    "percentDiscount": "5.0",
    "savings": 500,
    "network": "shielded",
    "paymentUrls": {"DASH.SHIELDED": "dash:\(shieldedAddress)?amount=0.6172"},
    "expiresAt": "2026-12-30T15:30:00Z",
    "refundAddress": "yFakeAddressFixture000000000000000000",
    "merchantId": "demo-product-fixed",
    "createdAt": "2026-12-30T15:00:00Z"
    """

    static let shieldedOrder = """
    {
      \(shieldedOrderCommon),
      "status": "unpaid"
    }
    """

    static let shieldedFulfilledOrder = """
    {
      \(shieldedOrderCommon),
      "status": "fulfilled",
      "cards": [{"redeemType": "pin", "number": "TEST-6A3A-36D8-F87E", "pin": "4821"}]
    }
    """

    /// Staging's answer to a shielded order of 31 December 2026, every field and its form kept; the id, the shielded
    /// address, the card and the dates are made up. The refund address is the public testnet one of the payment tests.
    static let stagingShieldedOrder = """
    {
      "id": "0b8f4a52-0000-4000-8000-000000000006",
      "status": "unpaid",
      "paymentCryptoAmount": "0.287468",
      "paymentCryptoCurrency": "DASH",
      "paymentFiatAmount": "9.93",
      "paymentFiatCurrency": "USD",
      "rate": "34.543",
      "percentDiscount": "0.7",
      "savings": 70,
      "network": "shielded",
      "paymentUrls": {"DASH.SHIELDED": "dash:\(shieldedAddress)?amount=0.287468"},
      "expiresAt": "2026-12-30T15:30:00Z",
      "refundAddress": "ybt3gVM6cM9WprG7bRTMst1YR2GnAbWGLr",
      "merchantId": "demo-product-fixed",
      "createdAt": "2026-12-30T15:00:00Z"
    }
    """

    static let orderOnUnknownNetwork = createdOrder
        .replacingOccurrences(of: "\"network\": \"core\"", with: "\"network\": \"lightning\"")

    /// An answer from before the payment networks.
    static let orderWithoutNetwork = createdOrder.replacingOccurrences(of: "\"network\": \"core\",", with: "")

    /// Guide §4: fulfilled `pin` order with two cards and the first card copied to the top level.
    static let fulfilledTwoPinCards = """
    {
      \(orderCommon),
      "status": "fulfilled",
      "expiresAt": "2026-11-18T15:30:00Z",
      "cards": [
        {"redeemType": "pin", "number": "TEST-6A3A-36D8-F87E", "pin": "4821"},
        {"redeemType": "pin", "number": "TEST-0C51-9B2E-44D7", "pin": "9034"}
      ],
      "redeemType": "pin",
      "number": "TEST-6A3A-36D8-F87E",
      "pin": "4821"
    }
    """

    static let fulfilledNumberCard = """
    {
      \(orderCommon),
      "status": "fulfilled",
      "expiresAt": "2026-11-18T15:30:00Z",
      "cards": [{"redeemType": "number", "number": "FAKE-NUM-3333"}]
    }
    """

    static let fulfilledBarcodeCard = """
    {
      \(orderCommon),
      "status": "fulfilled",
      "expiresAt": "2026-11-18T15:30:00Z",
      "cards": [{"redeemType": "barcode", "number": "TEST-7C2E-5B10-A3F9", "pin": "0004", \
    "barcodeValue": "4000123456789012", "barcodeFormat": "code128", \
    "barcodeUrl": "https://cards.example.invalid/barcode/fake.png"}]
    }
    """

    /// Guide §4 "Barcodes": `barcodeFormat` is left out when the format is unknown; a real card has no `barcodeUrl`.
    static let fulfilledBarcodeValueWithoutFormatCard = """
    {
      \(orderCommon),
      "status": "fulfilled",
      "expiresAt": "2026-11-18T15:30:00Z",
      "cards": [{"redeemType": "barcode", "number": "TEST-1D4F-8E27-B6C0", "barcodeValue": "4000123456780019"}]
    }
    """

    static let fulfilledUrlCard = """
    {
      \(orderCommon),
      "status": "fulfilled",
      "expiresAt": "2026-11-18T15:30:00Z",
      "cards": [{"redeemType": "url", "number": "FAKE-URL-5555", \
    "redeemUrl": "https://cards.example.invalid/redeem/fake", "redeemUrlChallenge": "FAKECHAL"}]
    }
    """

    static let fulfilledUnknownRedeemTypeCard = """
    {
      \(orderCommon),
      "status": "fulfilled",
      "expiresAt": "2026-11-18T15:30:00Z",
      "cards": [{"redeemType": "hologram", "number": "FAKE-NEW-6666"}]
    }
    """

    static let paidOrderWithoutCards = """
    {
      \(orderCommon),
      "status": "paid",
      "expiresAt": "2026-11-18T15:30:00Z"
    }
    """

    static let paidOrderWithIssuedCards = """
    {
      \(orderCommon),
      "status": "paid",
      "expiresAt": "2026-11-18T15:30:00Z",
      "cards": [{"redeemType": "pin", "number": "TEST-6A3A-36D8-F87E", "pin": "4821"}]
    }
    """

    static let paidOrderWithEmptyCards = """
    {
      \(orderCommon),
      "status": "paid",
      "expiresAt": "2026-11-18T15:30:00Z",
      "cards": []
    }
    """

    static let rejectedQuoteExpired = rejectedOrder(reason: "QUOTE_EXPIRED")
    static let rejectedUnderpaid = rejectedOrder(reason: "UNDERPAID")
    static let rejectedCancelled = rejectedOrder(reason: "CANCELLED")
    static let rejectedRefundPending = rejectedOrder(reason: "REFUND_PENDING")
    static let rejectedFulfilmentFailed = rejectedOrder(reason: "FULFILMENT_FAILED")
    static let rejectedUnknownReason = rejectedOrder(reason: "SUPPLIER_ON_STRIKE")

    private static func rejectedOrder(reason: String) -> String {
        """
        {
          \(orderCommon),
          "status": "rejected",
          "reason": "\(reason)",
          "expiresAt": "2026-11-18T15:30:00Z"
        }
        """
    }

    /// Guide §4: reason REFUNDED with all four refund details.
    static let rejectedRefunded = """
    {
      \(orderCommon),
      "status": "rejected",
      "reason": "REFUNDED",
      "expiresAt": "2026-11-18T15:30:00Z",
      "refund": {
        "txId": "3f2a00000000000000000000000000000000000000000000000000000000c9d1",
        "cryptoAmount": "0.4999",
        "address": "yFakeRefundAddress0000000000000000000",
        "sentAt": "2026-12-01T10:00:00Z"
      }
    }
    """

    static let rejectedRefundedWithThreeRefundFields = """
    {
      \(orderCommon),
      "status": "rejected",
      "reason": "REFUNDED",
      "expiresAt": "2026-11-18T15:30:00Z",
      "refund": {
        "txId": "3f2a00000000000000000000000000000000000000000000000000000000c9d1",
        "cryptoAmount": "0.4999",
        "address": "yFakeRefundAddress0000000000000000000"
      }
    }
    """

    static let rejectedRefundedWithoutRefund = rejectedOrder(reason: "REFUNDED")

    static let partialRefundPending = """
    {
      \(orderCommon),
      "status": "fulfilled",
      "expiresAt": "2026-11-18T15:30:00Z",
      "cards": [{"redeemType": "pin", "number": "TEST-6A3A-36D8-F87E", "pin": "4821"}],
      "partialRefund": {"cardsRefunded": 1, "status": "REFUND_PENDING"}
    }
    """

    static let partialRefundRefunded = """
    {
      \(orderCommon),
      "status": "fulfilled",
      "expiresAt": "2026-11-18T15:30:00Z",
      "cards": [{"redeemType": "pin", "number": "TEST-6A3A-36D8-F87E", "pin": "4821"}],
      "partialRefund": {
        "cardsRefunded": 1,
        "status": "REFUNDED",
        "txId": "3f2a00000000000000000000000000000000000000000000000000000000c9d1",
        "cryptoAmount": "0.1499",
        "address": "yFakeRefundAddress0000000000000000000",
        "sentAt": "2026-12-05T10:00:00Z"
      }
    }
    """

    static let partialRefundRefundedWithThreeDetails = """
    {
      \(orderCommon),
      "status": "fulfilled",
      "expiresAt": "2026-11-18T15:30:00Z",
      "cards": [{"redeemType": "pin", "number": "TEST-6A3A-36D8-F87E", "pin": "4821"}],
      "partialRefund": {
        "cardsRefunded": 1,
        "status": "REFUNDED",
        "txId": "3f2a00000000000000000000000000000000000000000000000000000000c9d1",
        "cryptoAmount": "0.1499",
        "sentAt": "2026-12-05T10:00:00Z"
      }
    }
    """

    static let partialRefundUnknownStatus = """
    {
      \(orderCommon),
      "status": "fulfilled",
      "expiresAt": "2026-11-18T15:30:00Z",
      "cards": [{"redeemType": "pin", "number": "TEST-6A3A-36D8-F87E", "pin": "4821"}],
      "partialRefund": {"cardsRefunded": 2, "status": "REFUND_STUCK"}
    }
    """

    static let unrecognisedStatusOrder = """
    {
      \(orderCommon),
      "status": "on_hold",
      "expiresAt": "2026-11-18T15:30:00Z"
    }
    """

    static let premiumOrder = """
    {
      "id": "0b8f4a52-0000-4000-8000-000000000002",
      "status": "unpaid",
      "paymentCryptoAmount": "0.1499",
      "paymentCryptoCurrency": "DASH",
      "paymentFiatAmount": "20.00",
      "paymentFiatCurrency": "USD",
      "rate": "133.4223",
      "percentDiscount": "-1.5",
      "savings": -150,
      "network": "core",
      "expiresAt": "2026-11-18T15:30:00Z",
      "merchantId": "demo-product-fixed",
      "createdAt": "2026-11-18T15:00:00Z"
    }
    """

    static let orderWithoutRefundAddress = """
    {
      "id": "0b8f4a52-0000-4000-8000-000000000003",
      "status": "unpaid",
      "paymentCryptoAmount": "1.2345",
      "paymentCryptoCurrency": "DASH",
      "paymentFiatAmount": "47.50",
      "paymentFiatCurrency": "USD",
      "rate": "38.4615",
      "percentDiscount": "5.0",
      "savings": 500,
      "network": "core",
      "expiresAt": "2026-11-18T15:30:00Z",
      "merchantId": "demo-product-fixed",
      "createdAt": "2026-11-18T15:00:00Z"
    }
    """

    static let orderWithUnknownFields = """
    {
      \(orderCommon),
      "status": "unpaid",
      "expiresAt": "2026-11-18T15:30:00Z",
      "futureField": {"nested": [1, 2, 3]},
      "anotherNewKey": "value"
    }
    """

    static let orderWithoutExpiresAt = """
    {
      \(orderCommon),
      "status": "unpaid"
    }
    """

    static let orderWithoutStatus = """
    {
      \(orderCommon),
      "expiresAt": "2026-11-18T15:30:00Z"
    }
    """

    static let orderWithoutId = """
    {
      "status": "unpaid",
      "paymentCryptoAmount": "1.2345",
      "paymentCryptoCurrency": "DASH",
      "paymentFiatAmount": "47.50",
      "paymentFiatCurrency": "USD",
      "rate": "38.4615",
      "percentDiscount": "5.0",
      "expiresAt": "2026-11-18T15:30:00Z"
    }
    """

    static let orderWithoutPaymentAmount = """
    {
      "id": "0b8f4a52-0000-4000-8000-000000000004",
      "status": "unpaid",
      "paymentCryptoCurrency": "DASH",
      "paymentFiatAmount": "47.50",
      "paymentFiatCurrency": "USD",
      "rate": "38.4615",
      "percentDiscount": "5.0",
      "expiresAt": "2026-11-18T15:30:00Z"
    }
    """

    static let orderWithUnreadableExpiresAt = """
    {
      \(orderCommon),
      "status": "unpaid",
      "expiresAt": "tomorrow-ish"
    }
    """
}
