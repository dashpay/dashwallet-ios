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

import Moya
import XCTest
@testable import dashpay

/// CTX answers a refusal with `{"error": "<key>", "message": "<text>"}`. A key the wallet knows
/// names the real reason; anything else falls back to the HTTP status as before.
final class CTXSpendErrorResponseTests: XCTestCase {
    private func error(_ status: Int, _ key: String?, codeCheck: Bool = false) -> DashSpendError? {
        let body = key.map { #"{"error": "\#($0)", "message": "text from CTX"}"# } ?? "{}"
        return CTXSpendAPI.dashSpendError(statusCode: status, body: Data(body.utf8), isCodeCheck: codeCheck)
    }

    private func assertError(_ actual: DashSpendError?, is expected: DashSpendError,
                             file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(actual?.errorDescription, expected.errorDescription, file: file, line: line)
    }

    func testAMerchantThatCannotSellNowIsUnavailable() {
        assertError(error(400, "ErrMerchantDisabled"), is: .merchantUnavailable)
        assertError(error(400, "ErrNoAvailableStock"), is: .merchantUnavailable)
        assertError(error(503, "ErrNoDiscountsAvailable"), is: .merchantUnavailable)
    }

    func testTheBuyersPurchaseAllowanceIsALimit() {
        let refusal = error(400, "ErrPurchaseLimitExceeded")
        assertError(refusal, is: .purchaseAllowanceExceeded)
        XCTAssertNotEqual(refusal?.errorDescription, DashSpendError.purchaseLimitExceeded.errorDescription,
                          "the buyer's own allowance is not a change of the merchant's limits")
        XCTAssertTrue(refusal?.errorDescription?.contains("your remaining purchase limit") == true)
    }

    func testAChangedDiscountAsksToTryAgain() {
        assertError(error(400, "ErrDiscountsExpired"), is: .discountChanged)
        assertError(error(404, "ErrProviderDiscountNotFound"), is: .discountChanged)
    }

    func testTooManyAttemptsAsksToWait() {
        assertError(error(429, "ErrRateLimitReached"), is: .tooManyRequests)
        assertError(error(429, "Err2FATooManyAttempts", codeCheck: true), is: .tooManyRequests)
        assertError(error(429, nil), is: .tooManyRequests)
    }

    func testAmountKeysStayAnInvalidAmount() {
        for errorName in ["ErrAmountBelowMinimum", "ErrAmountAboveMaximum", "ErrAmountDenominationInvalid", "ErrAmountFractional"] {
            assertError(error(400, errorName), is: .invalidAmount)
        }
    }

    func testAnUnknownOrMissingKeyFallsBackToTheStatus() {
        assertError(error(400, "ErrSomethingNew"), is: .invalidAmount)
        assertError(error(400, "ErrInvalidCode", codeCheck: true), is: .invalidCode)
        assertError(error(400, nil, codeCheck: true), is: .invalidCode)
        assertError(error(409, "ErrPaymentAlreadySubmitted"), is: .transactionRejected)
        assertError(error(422, nil), is: .invalidAmount)
        assertError(error(503, "ErrMaintenanceMode"), is: .serverError)
        assertError(error(500, nil), is: .serverError)
    }

    func testAWrongSignInCodeIsAnInvalidCode() {
        assertError(error(400, "ErrInvalidCode"), is: .invalidCode)
        assertError(error(401, "Err2FAInvalidCode", codeCheck: true), is: .invalidCode)
        XCTAssertNil(error(401, nil, codeCheck: true), "an unknown 401 stays a sign-in problem")
    }

    func testOnlyTheCodeRequestIsACodeCheck() {
        XCTAssertTrue(CTXSpendEndpoint.verifyEmail(email: "user@example.com", code: "123456").isCodeCheck)
        XCTAssertFalse(CTXSpendEndpoint.login(email: "user@example.com").isCodeCheck)
        XCTAssertFalse(CTXSpendEndpoint.getMerchant("merchant").isCodeCheck)
    }

    func testOtherStatusesAreLeftToTheRepository() {
        XCTAssertNil(error(403, "ErrClientDisabled"))
        XCTAssertNil(error(404, "ErrMerchantNotFound"))
        XCTAssertNil(error(404, nil))
    }

    func testABodyThatIsNotJSONFallsBackToTheStatus() {
        let actual = CTXSpendAPI.dashSpendError(statusCode: 400, body: Data("<html>".utf8), isCodeCheck: false)
        assertError(actual, is: .invalidAmount)
    }

    func testOnlyAShortIdentifierIsLoggedAsItIs() {
        XCTAssertEqual(CTXSpendAPI.loggableKey("ErrMerchantDisabled"), "ErrMerchantDisabled")
        XCTAssertEqual(CTXSpendAPI.loggableKey("Err2FATooManyAttempts"), "Err2FATooManyAttempts")
        XCTAssertEqual(CTXSpendAPI.loggableKey("no card for user@example.com"), "<text, 28 chars>")
        XCTAssertEqual(CTXSpendAPI.loggableKey("ErrSomethingNew"), "ErrSomethingNew")
        XCTAssertEqual(CTXSpendAPI.loggableKey("Xa1b2c3d4e5"), "<text, 11 chars>", "an unknown value with digits")
        XCTAssertEqual(CTXSpendAPI.loggableKey(String(repeating: "A", count: 31)), "<text, 31 chars>")
        XCTAssertEqual(CTXSpendAPI.loggableKey(""), "<text, 0 chars>")
    }

    func testARefusalAfterASessionRefreshIsMappedToo() async {
        var sent = 0
        let provider = MoyaProvider<CTXSpendEndpoint>(
            endpointClosure: { target in
                Endpoint(url: target.baseURL.appendingPathComponent(target.path).absoluteString,
                         sampleResponseClosure: {
                             sent += 1
                             return sent == 1
                                 ? .networkResponse(401, Data(#"{"error": "ErrNotAuthorized"}"#.utf8))
                                 : .networkResponse(400, Data(#"{"error": "ErrMerchantDisabled"}"#.utf8))
                         },
                         method: target.method, task: target.task, httpHeaderFields: target.headers)
            },
            stubClosure: { _ in .immediate })
        let api = CTXSpendAPI(accessTokenProvider: { "token" }, provider: provider)
        var refreshed = 0
        api.refreshSession = { refreshed += 1 }

        do {
            let _: MerchantResponse = try await api.request(.getMerchant("merchant"))
            XCTFail("the refusal must throw")
        } catch {
            XCTAssertEqual(refreshed, 1)
            XCTAssertEqual(sent, 2)
            assertError(error as? DashSpendError, is: .merchantUnavailable)
        }
    }
}
