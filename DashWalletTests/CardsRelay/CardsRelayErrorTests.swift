//
//  CardsRelayErrorTests.swift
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

/// Decoding of CardsRelay error answers (guide §1) into `CardsRelayError` and its kind.
/// The JSON is hand-written with made-up values (see `CardsRelayGuideFixtures`).
final class CardsRelayErrorTests: XCTestCase {
    private typealias Fixtures = CardsRelayGuideFixtures

    private func amount(_ text: String) -> CardsRelayAmount { CardsRelayAmount(text: text) }

    private func decode(_ status: Int, _ body: String?) -> CardsRelayErrorDecoding {
        CardsRelayError.decode(httpStatus: status, body: body.map { Data($0.utf8) })
    }

    private func assertError(_ status: Int,
                             _ body: String?,
                             _ expected: CardsRelayError,
                             _ kind: CardsRelayErrorKind,
                             file: StaticString = #filePath,
                             line: UInt = #line) {
        let result = decode(status, body)
        XCTAssertEqual(result, .error(expected), file: file, line: line)
        XCTAssertEqual(expected.kind, kind, file: file, line: line)
        if case .error(let decoded) = result {
            XCTAssertEqual(decoded.kind, kind, file: file, line: line)
        }
    }

    // MARK: - T38 the wrapper of a possibly existing order keeps the kind of the failure

    func testOrderMayExistHasTheKindOfTheWrappedFailure() {
        let wrapped: [(CardsRelayError, CardsRelayErrorKind)] = [
            (.authInvalid, .signInAgain), (.connectionFailed, .temporary),
            (.rateLimited(retryAfter: 7), .wait(seconds: 7)), (.orderRefused, .refusal),
        ]
        for (inner, kind) in wrapped {
            let error = CardsRelayError.orderMayExist(after: inner)
            XCTAssertEqual(error.kind, kind, "\(inner)")
            XCTAssertEqual(error.kind, inner.kind, "\(inner)")
        }
    }

    func testOrderMayExistIsNotEqualToTheWrappedFailure() {
        XCTAssertNotEqual(CardsRelayError.orderMayExist(after: .orderRefused), CardsRelayError.orderRefused)
    }

    // MARK: - One test per documented code

    func testGuideExampleBodyMapsToInvalidInput() {
        assertError(400, Fixtures.errorGuideExample, .invalidInput(inputs: ["email"]), .refusal)
    }

    func testAuthInvalid() { assertError(401, Fixtures.errorAuthInvalid, .authInvalid, .signInAgain) }

    func testServiceUnavailable() {
        assertError(503, Fixtures.errorServiceUnavailable, .serviceUnavailable, .temporary)
    }

    func testRateLimitedCarriesSecondsAndWaitKind() {
        assertError(429, Fixtures.errorRateLimited, .rateLimited(retryAfter: 30), .wait(seconds: 30))
    }

    func testCodeInvalidCarriesAttemptsLeft() {
        assertError(400, Fixtures.errorCodeInvalid, .codeInvalid(attemptsLeft: 2), .refusal)
    }

    func testCodeInvalidWithoutAttemptsLeftIsNil() {
        assertError(400, Fixtures.errorCodeInvalidWithoutAttempts, .codeInvalid(attemptsLeft: nil), .refusal)
    }

    func testCodeExpired() { assertError(400, Fixtures.errorCodeExpired, .codeExpired, .refusal) }

    func testTooManyAttempts() { assertError(400, Fixtures.errorTooManyAttempts, .tooManyAttempts, .refusal) }

    func testMerchantNotFound() { assertError(404, Fixtures.errorMerchantNotFound, .merchantNotFound, .refusal) }

    func testOrderNotFound() { assertError(404, Fixtures.errorOrderNotFound, .orderNotFound, .refusal) }

    func testNotFoundCodeIsEndpointNotFound() { assertError(404, Fixtures.errorNotFound, .endpointNotFound, .refusal) }

    func testValidationErrorKeepsFieldNamesOnly() {
        assertError(400, Fixtures.errorValidation, .invalidInput(inputs: ["code", "email"]), .refusal)
    }

    func testValidationErrorOn422() {
        assertError(422, Fixtures.errorValidation, .invalidInput(inputs: ["code", "email"]), .refusal)
    }

    func testAmountBelowLimitCarriesInputsAndExactLimits() {
        assertError(422, Fixtures.errorAmountBelowLimit,
                    .amountBelowLimit(inputs: ["fiatAmount"], min: amount("5.00"), max: amount("200.00")), .refusal)
    }

    func testAmountBelowLimitWithoutHintsHasNilLimits() {
        assertError(422, Fixtures.errorAmountBelowLimitWithoutHints,
                    .amountBelowLimit(inputs: ["fiatAmount"], min: nil, max: nil), .refusal)
    }

    func testAmountAboveLimitCarriesInputsAndExactLimits() {
        assertError(422, Fixtures.errorAmountAboveLimit,
                    .amountAboveLimit(inputs: ["fiatAmount"], min: amount("5.00"), max: amount("200.00")), .refusal)
    }

    func testDenominationNotOffered() {
        assertError(422, Fixtures.errorDenominationNotOffered,
                    .denominationNotOffered(inputs: ["denomination"]), .refusal)
    }

    func testOutOfStockKeepsQuantityInInputsAndAvailableTyped() {
        assertError(422, Fixtures.errorOutOfStock, .outOfStock(inputs: ["quantity"], available: 1), .refusal)
    }

    func testQuantityAboveLimitKeepsQuantityInInputsAndMaxQuantityTyped() {
        assertError(422, Fixtures.errorQuantityAboveLimit,
                    .quantityAboveLimit(inputs: ["quantity"], maxQuantity: 3), .refusal)
    }

    func testMixedCartNotSupported() {
        assertError(422, Fixtures.errorMixedCartNotSupported, .mixedCartNotSupported, .refusal)
    }

    func testDailyLimitReached() { assertError(422, Fixtures.errorDailyLimitReached, .dailyLimitReached, .refusal) }

    func testCryptoUnavailable() { assertError(422, Fixtures.errorCryptoUnavailable, .cryptoUnavailable, .refusal) }

    func testMerchantDisabled() { assertError(422, Fixtures.errorMerchantDisabled, .merchantDisabled, .refusal) }

    func testOrderRefused() { assertError(403, Fixtures.errorOrderRefused, .orderRefused, .refusal) }

    func testUnpaidOrdersBlock() {
        assertError(403, Fixtures.errorUnpaidOrdersBlock, .unpaidOrdersPaused(retryAfter: nil), .refusal)
        assertError(403, #"{"code": "UNPAID_ORDERS_BLOCK", "retryAfter": 3600}"#,
                    .unpaidOrdersPaused(retryAfter: 3600), .refusal)
    }

    func testIdempotencyConflict() {
        assertError(409, Fixtures.errorIdempotencyConflict, .idempotencyConflict, .refusal)
    }

    func testClientUnknown() { assertError(400, Fixtures.errorClientUnknown, .clientUnknown, .refusal) }

    func testMethodNotAllowed() { assertError(405, Fixtures.errorMethodNotAllowed, .methodNotAllowed, .refusal) }

    func testPayloadTooLarge() { assertError(413, Fixtures.errorPayloadTooLarge, .payloadTooLarge, .refusal) }

    func testRegionNotAllowed() { assertError(403, Fixtures.errorRegionNotAllowed, .regionNotAllowed, .refusal) }

    // MARK: - The wire code of an error

    /// Every code the client knows is given back by the error it was read into.
    func testWireCodeIsTheCodeTheErrorWasReadFrom() {
        let codes = [
            "AUTH_INVALID", "SERVICE_UNAVAILABLE", "RATE_LIMITED", "CODE_INVALID", "CODE_EXPIRED", "TOO_MANY_ATTEMPTS",
            "MERCHANT_NOT_FOUND", "ORDER_NOT_FOUND", "NOT_FOUND", "VALIDATION_ERROR", "AMOUNT_BELOW_LIMIT",
            "AMOUNT_ABOVE_LIMIT", "DENOMINATION_NOT_OFFERED", "OUT_OF_STOCK", "QUANTITY_ABOVE_LIMIT",
            "MIXED_CART_NOT_SUPPORTED", "DAILY_LIMIT_REACHED", "CRYPTO_UNAVAILABLE", "MERCHANT_DISABLED",
            "ORDER_REFUSED", "UNPAID_ORDERS_BLOCK", "IDEMPOTENCY_CONFLICT", "CLIENT_UNKNOWN", "METHOD_NOT_ALLOWED",
            "PAYLOAD_TOO_LARGE", "REGION_NOT_ALLOWED", "BRAND_NEW_REFUSAL",
        ]
        for code in codes {
            guard case .error(let error) = decode(422, "{\"code\": \"\(code)\"}") else {
                XCTFail("\(code) does not read as an error")
                continue
            }
            XCTAssertEqual(error.wireCode, code)
            XCTAssertEqual(CardsRelayError.orderMayExist(after: error).wireCode, code)
        }
    }

    func testAnUnrecognisedCodeWithFreeTextIsUnreadable() {
        let error = CardsRelayError.unrecognised(code: "Dear user,\nyour email", httpStatus: 422, inputs: [])
        XCTAssertEqual(error.wireCode, CardsRelayLog.unreadable)
    }

    func testAnErrorNoAnswerProducedHasNoWireCode() {
        let local: [CardsRelayError] = [.noSession, .renewalAbandoned, .connectionFailed, .sessionStoreFailed,
                                        .notAvailableOnNetwork, .unexpectedResponse(httpStatus: 502)]
        for error in local { XCTAssertNil(error.wireCode, "\(error)") }
    }

    // MARK: - REQUEST_IN_PROGRESS is a decode result of its own

    func testRequestInProgressIsNotAnError() {
        XCTAssertEqual(decode(409, Fixtures.errorRequestInProgress), .requestInProgress(retryAfter: 2))
    }

    func testRequestInProgressWithoutRetryAfterKeepsItNil() {
        XCTAssertEqual(decode(409, Fixtures.errorRequestInProgressWithoutRetryAfter),
                       .requestInProgress(retryAfter: nil))
    }

    // MARK: - Unknown codes and bodies that cannot be read

    func testUnknownCodeOn401IsSignInAgain() {
        assertError(401, Fixtures.errorUnknownCode,
                    .unrecognised(code: "BRAND_NEW_REFUSAL", httpStatus: 401, inputs: ["widget"]), .signInAgain)
    }

    /// Every 401 refuses the session: a known code that is not AUTH_INVALID is read as an unknown code on 401, so
    /// the call renews (review T1).
    func testEveryKnownCodeOn401OtherThanAuthInvalidIsSignInAgain() {
        assertError(401, Fixtures.errorValidation,
                    .unrecognised(code: "VALIDATION_ERROR", httpStatus: 401, inputs: ["code", "email"]), .signInAgain)
        assertError(401, Fixtures.errorRateLimited,
                    .unrecognised(code: "RATE_LIMITED", httpStatus: 401, inputs: [], retryAfter: 30), .signInAgain)
        assertError(401, Fixtures.errorOrderRefused,
                    .unrecognised(code: "ORDER_REFUSED", httpStatus: 401, inputs: []), .signInAgain)
        assertError(401, Fixtures.errorAmountBelowLimit,
                    .unrecognised(code: "AMOUNT_BELOW_LIMIT", httpStatus: 401, inputs: ["fiatAmount"]), .signInAgain)
        XCTAssertEqual(decode(401, Fixtures.errorRequestInProgress),
                       .error(.unrecognised(code: "REQUEST_IN_PROGRESS", httpStatus: 401, inputs: [],
                                            retryAfter: 2)))
        assertError(401, Fixtures.errorAuthInvalid, .authInvalid, .signInAgain)
    }

    /// A 429 waits whatever its body: the time asked, at least 1 s (review T2).
    func testA429WithoutTheRateLimitedCodeWaits() {
        assertError(429, nil, .unexpectedResponse(httpStatus: 429), .wait(seconds: 1))
        assertError(429, Fixtures.htmlErrorPage, .unexpectedResponse(httpStatus: 429), .wait(seconds: 1))
        assertError(429, Fixtures.errorUnknownCode,
                    .unrecognised(code: "BRAND_NEW_REFUSAL", httpStatus: 429, inputs: ["widget"]), .wait(seconds: 1))
        let asked = #"{"code": "BRAND_NEW_LIMIT", "retryAfter": 45}"#
        assertError(429, asked, .unrecognised(code: "BRAND_NEW_LIMIT", httpStatus: 429, inputs: [], retryAfter: 45),
                    .wait(seconds: 45))
        let zero = #"{"code": "BRAND_NEW_LIMIT", "retryAfter": 0}"#
        assertError(429, zero, .unrecognised(code: "BRAND_NEW_LIMIT", httpStatus: 429, inputs: [], retryAfter: 0),
                    .wait(seconds: 1))
        // A code that is not RATE_LIMITED is read as an unknown code on 429, whatever it would mean elsewhere.
        let otherCodes = ["SERVICE_UNAVAILABLE", "VALIDATION_ERROR", "REQUEST_IN_PROGRESS", "AUTH_INVALID",
                          "ORDER_REFUSED"]
        for code in otherCodes {
            let body = #"{"code": ""# + code + #"", "retryAfter": 9}"#
            assertError(429, body, .unrecognised(code: code, httpStatus: 429, inputs: [], retryAfter: 9),
                        .wait(seconds: 9))
        }
        assertError(429, Fixtures.errorRateLimited, .rateLimited(retryAfter: 30), .wait(seconds: 30))
        // On another status the wait asked changes nothing.
        XCTAssertEqual(CardsRelayError.unrecognised(code: "X", httpStatus: 422, inputs: [], retryAfter: 45).kind,
                       .refusal)
    }

    func testUnknownCodeOn503IsTemporary() {
        assertError(503, Fixtures.errorUnknownCode,
                    .unrecognised(code: "BRAND_NEW_REFUSAL", httpStatus: 503, inputs: ["widget"]), .temporary)
    }

    func testUnknownCodeOn422IsRefusal() {
        assertError(422, Fixtures.errorUnknownCode,
                    .unrecognised(code: "BRAND_NEW_REFUSAL", httpStatus: 422, inputs: ["widget"]), .refusal)
    }

    func test404WithoutBodyIsEndpointNotFound() {
        assertError(404, nil, .endpointNotFound, .refusal)
    }

    func test404WithHtmlBodyIsEndpointNotFound() {
        assertError(404, Fixtures.htmlErrorPage, .endpointNotFound, .refusal)
    }

    func test502WithHtmlBodyIsUnexpectedResponseAndTemporary() {
        assertError(502, Fixtures.htmlErrorPage, .unexpectedResponse(httpStatus: 502), .temporary)
    }

    /// A gateway's 401 without a readable code still refuses the session, as an unknown code on 401 does.
    func test401WithoutBodyIsUnexpectedResponseAndSignInAgain() {
        assertError(401, nil, .unexpectedResponse(httpStatus: 401), .signInAgain)
    }

    func test400WithoutBodyIsUnexpectedResponseAndRefusal() {
        assertError(400, nil, .unexpectedResponse(httpStatus: 400), .refusal)
    }

    func testSuccessStatusUnexpectedResponseIsRefusal() {
        assertError(200, nil, .unexpectedResponse(httpStatus: 200), .refusal)
    }

    // MARK: - Message text is never kept

    func testMessageTextIsNotStoredInAnyDecodedError() {
        let bodies = [
            Fixtures.errorGuideExample, Fixtures.errorAuthInvalid, Fixtures.errorServiceUnavailable,
            Fixtures.errorRateLimited, Fixtures.errorCodeInvalid, Fixtures.errorCodeExpired,
            Fixtures.errorTooManyAttempts, Fixtures.errorMerchantNotFound, Fixtures.errorOrderNotFound,
            Fixtures.errorNotFound, Fixtures.errorValidation, Fixtures.errorAmountBelowLimit,
            Fixtures.errorAmountAboveLimit, Fixtures.errorDenominationNotOffered, Fixtures.errorOutOfStock,
            Fixtures.errorQuantityAboveLimit, Fixtures.errorMixedCartNotSupported, Fixtures.errorDailyLimitReached,
            Fixtures.errorCryptoUnavailable, Fixtures.errorMerchantDisabled, Fixtures.errorOrderRefused,
            Fixtures.errorIdempotencyConflict, Fixtures.errorClientUnknown, Fixtures.errorMethodNotAllowed,
            Fixtures.errorPayloadTooLarge, Fixtures.errorRegionNotAllowed, Fixtures.errorUnknownCode,
        ]
        for body in bodies {
            let result = decode(422, body)
            guard case .error = result else {
                XCTFail("expected an error result for \(body)")
                continue
            }
            var dumped = ""
            dump(result, to: &dumped)
            XCTAssertFalse(dumped.contains(Fixtures.errorMessageText), "message kept for \(body)")
            XCTAssertFalse(String(describing: result).contains(Fixtures.errorMessageText))
        }
    }

    func testFieldValuesOtherThanTypedHintsAreNotStored() {
        var dumped = ""
        dump(decode(400, Fixtures.errorValidation), to: &dumped)
        dump(decode(422, Fixtures.errorUnknownCode), to: &dumped)
        XCTAssertFalse(dumped.contains("not-an-email-value"))
        XCTAssertFalse(dumped.contains("echoed-user-value"))
    }

    // MARK: - Kind of the cases that no wire body produces

    func testKindOfLocalAndTransportCases() {
        let signInAgain: [CardsRelayError] = [.authInvalid, .noSession, .renewalAbandoned]
        let temporary: [CardsRelayError] = [
            .serviceUnavailable, .connectionFailed, .stillProcessing, .sessionStoreFailed,
        ]
        let refusal: [CardsRelayError] = [
            .codeInvalid(attemptsLeft: 1), .codeExpired, .tooManyAttempts, .merchantNotFound, .orderNotFound,
            .endpointNotFound, .invalidInput(inputs: []), .amountBelowLimit(inputs: [], min: nil, max: nil),
            .amountAboveLimit(inputs: [], min: nil, max: nil), .denominationNotOffered(inputs: []),
            .outOfStock(inputs: [], available: nil), .quantityAboveLimit(inputs: [], maxQuantity: nil),
            .mixedCartNotSupported, .dailyLimitReached, .cryptoUnavailable, .merchantDisabled, .orderRefused,
            .idempotencyConflict, .clientUnknown, .methodNotAllowed, .payloadTooLarge, .regionNotAllowed,
            .notAvailableOnNetwork, .unrecognised(code: "X", httpStatus: 422, inputs: []),
            .shieldedPaymentsUnavailable(.notForThisApp), .shieldedPaymentsUnavailable(.noDashPayment),
            .unrecognised(code: "X", httpStatus: 404, inputs: []), .unexpectedResponse(httpStatus: 404),
        ]
        signInAgain.forEach { XCTAssertEqual($0.kind, .signInAgain, "\($0)") }
        temporary.forEach { XCTAssertEqual($0.kind, .temporary, "\($0)") }
        refusal.forEach { XCTAssertEqual($0.kind, .refusal, "\($0)") }
        XCTAssertEqual(CardsRelayError.rateLimited(retryAfter: 7).kind, .wait(seconds: 7))
        XCTAssertEqual(CardsRelayError.unrecognised(code: "X", httpStatus: 500, inputs: []).kind, .temporary)
        XCTAssertEqual(CardsRelayError.unexpectedResponse(httpStatus: 599).kind, .temporary)
    }

    func testShieldedPaymentsUnavailableKeepsCardsRelaysOwnCodeForItsCause() {
        let codes: [(CardsRelayError.ShieldedUnavailableCause, String)] = [
            (.notForThisApp, "VALIDATION_ERROR"), (.noDashPayment, "CRYPTO_UNAVAILABLE"),
        ]
        for (cause, code) in codes {
            XCTAssertEqual(CardsRelayError.shieldedPaymentsUnavailable(cause).wireCode, code)
        }
    }

    /// The decoder does not know which payment network was asked for.
    func testTheDecoderNeverMakesShieldedPaymentsUnavailable() {
        XCTAssertEqual(CardsRelayError.decode(httpStatus: 422, body: Data(#"{"code": "CRYPTO_UNAVAILABLE"}"#.utf8)),
                       .error(.cryptoUnavailable))
        let network = Data(#"{"code": "VALIDATION_ERROR", "fields": {"network": "x"}}"#.utf8)
        XCTAssertEqual(CardsRelayError.decode(httpStatus: 422, body: network),
                       .error(.invalidInput(inputs: ["network"])))
    }
}
