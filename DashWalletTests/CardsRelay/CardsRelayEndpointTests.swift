//
//  CardsRelayEndpointTests.swift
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

final class CardsRelayEndpointTests: XCTestCase {
    private let base = URL(string: "https://api-staging1.cardsrelay.com") ?? URL(fileURLWithPath: "/")
    private let token = "test-access-token-1"
    private let txid = String(repeating: "ab", count: 32)

    override func setUp() {
        super.setUp()
        CardsRelayStubURLProtocol.reset()
    }

    override func tearDown() {
        CardsRelayStubURLProtocol.reset()
        super.tearDown()
    }

    private struct WireCase {
        let endpoint: CardsRelayEndpoint
        let method: String
        let path: String

        init(_ endpoint: CardsRelayEndpoint, _ method: String, _ path: String) {
            self.endpoint = endpoint
            self.method = method
            self.path = path
        }
    }

    private func makeTransport() -> CardsRelayTransport {
        CardsRelayTransport(configuration: CardsRelayStubURLProtocol.makeConfiguration())
    }

    private func orderRequest(_ amount: CardsRelayOrderAmount,
                              attemptKey: String = "attempt-1",
                              paymentNetwork: CardsRelayPaymentNetwork = .core) -> CardsRelayOrderRequest {
        CardsRelayOrderRequest(merchantId: "merchant-1-fixed", amount: amount,
                               refundAddress: "yTestRefundAddress", attemptKey: attemptKey,
                               paymentNetwork: paymentNetwork)
    }

    private var fixedOrder: CardsRelayEndpoint {
        .placeOrder(baseURL: base, accessToken: token,
                    request: orderRequest(.denomination(CardsRelayAmount(text: "25"))))
    }

    private var rangeOrder: CardsRelayEndpoint {
        .placeOrder(baseURL: base, accessToken: token,
                    request: orderRequest(.range(CardsRelayAmount(text: "52.50"))))
    }

    private var allEndpoints: [CardsRelayEndpoint] {
        [
            .sendLoginCode(baseURL: base, email: "user@example.com"),
            .verifyLoginCode(baseURL: base, email: "user@example.com", code: "042917"),
            .refreshToken(baseURL: base, refreshToken: "test-refresh-token-1"),
            .merchant(baseURL: base, id: "merchant-1-fixed"),
            fixedOrder,
            .order(baseURL: base, accessToken: token, id: "order-1"),
            .orderByTransaction(baseURL: base, accessToken: token, txid: txid)
        ]
    }

    @discardableResult
    private func sendRecorded(_ endpoint: CardsRelayEndpoint) async -> CardsRelayRecordedRequest? {
        CardsRelayStubURLProtocol.reset()
        for path in ["/login", "/verify-email", "/refresh-token", "/merchants/merchant-1-fixed",
                     "/gift-cards", "/gift-cards/order-1"] {
            CardsRelayStubURLProtocol.stub(path: path, status: 200, body: "{}")
        }
        _ = await makeTransport().send(endpoint)
        return CardsRelayStubURLProtocol.requests.first
    }

    private func jsonBody(_ request: CardsRelayRecordedRequest?, file: StaticString = #filePath,
                          line: UInt = #line) throws -> NSDictionary {
        let data = try XCTUnwrap(request?.body, "no body recorded", file: file, line: line)
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? NSDictionary, file: file, line: line)
    }

    // MARK: - Base URL per network (AC-23)

    func testTestnetHasTheStagingServer() {
        XCTAssertEqual(CardsRelayConstants.baseURL(for: .testnet), base)
    }

    func testMainnetHasTheProductionServer() {
        XCTAssertEqual(CardsRelayConstants.baseURL(for: .mainnet), URL(string: "https://api.cardsrelay.com"))
    }

    func testDevnetHasNoServer() {
        XCTAssertNil(CardsRelayConstants.baseURL(for: .devnet))
    }

    func testClientIdIsDashWalletIos() {
        XCTAssertEqual(CardsRelayConstants.clientId, "dcg_ios")
    }

    func testEveryRequestGoesToTheStagingHost() async {
        for endpoint in allEndpoints {
            let request = await sendRecorded(endpoint)
            XCTAssertEqual(request?.url.host, "api-staging1.cardsrelay.com")
            XCTAssertEqual(request?.url.scheme, "https")
        }
    }

    // MARK: - Redirects are never followed

    /// A followed redirect would carry the bearer, the attempt key and, on a 307/308, the body to another host.
    func testARedirectIsNotFollowedAndItsAnswerIsReturned() async {
        for status in [302, 307, 308] {
            CardsRelayStubURLProtocol.reset()
            let redirect = CardsRelayStubURLProtocol.Answer.redirect(status: status,
                                                                     location: "https://other.example.invalid/steal")
            CardsRelayStubURLProtocol.stub(path: "/refresh-token", answer: redirect)
            CardsRelayStubURLProtocol.stub(path: "/steal", status: 200, body: "{}")

            let result = await makeTransport().send(.refreshToken(baseURL: base, refreshToken: "test-refresh-token-1"))

            XCTAssertEqual(result, .response(httpStatus: status, body: Data()), "status \(status)")
            XCTAssertEqual(CardsRelayStubURLProtocol.requests.map(\.path), ["/refresh-token"], "status \(status)")
        }
    }

    // MARK: - Descriptions carry no secret (AC-26)

    func testOrderRequestDescriptionCleansTheMerchantId() {
        let request = CardsRelayOrderRequest(merchantId: "x\nCARDSRELAY call=forged",
                                             amount: .range(CardsRelayAmount(text: "5")),
                                             refundAddress: "yTestRefundAddress", attemptKey: "attempt-1",
                                             paymentNetwork: .core)
        for text in [request.description, String(describing: Array(Mirror(reflecting: request).children))] {
            XCTAssertFalse(text.contains("\n") || text.contains("forged"), text)
        }
    }

    func testDescriptionsOfEndpointsAndOrderRequestsCarryNoSecret() {
        let secrets = ["user@example.com", "042917", "test-refresh-token-1", token, "yTestRefundAddress",
                       "attempt-1", txid]
        let request = orderRequest(.denomination(CardsRelayAmount(text: "25")))
        var rendered: [String] = []
        for endpoint in allEndpoints {
            rendered.append("\(endpoint)")
            rendered.append(String(describing: endpoint))
        }
        rendered.append("\(request)")
        rendered.append(String(describing: request))
        for text in rendered {
            for secret in secrets {
                XCTAssertFalse(text.contains(secret), "\(text) shows a secret")
            }
        }
        XCTAssertTrue("\(request)".contains("merchant-1-fixed"))
        XCTAssertTrue("\(request)".contains("paymentNetwork: core"))
        var dumped = ""
        dump(orderRequest(.denomination(CardsRelayAmount(text: "25")), paymentNetwork: .shielded), to: &dumped)
        XCTAssertTrue(dumped.contains("shielded"), dumped)
        for secret in secrets { XCTAssertFalse(dumped.contains(secret), dumped) }
    }

    // MARK: - Headers

    func testEveryRequestCarriesTheClientId() async {
        for endpoint in allEndpoints {
            let request = await sendRecorded(endpoint)
            XCTAssertEqual(request?.header("X-Client-Id"), "dcg_ios", "\(endpoint)")
        }
    }

    func testContentTypeIsJsonOnlyWithABody() async throws {
        for endpoint in allEndpoints {
            let recorded = await sendRecorded(endpoint)
            let request = try XCTUnwrap(recorded, "\(endpoint)")
            if request.body == nil {
                XCTAssertNil(request.header("Content-Type"), "\(request.method) \(request.path)")
            } else {
                XCTAssertEqual(request.header("Content-Type"), "application/json", request.path)
            }
        }
    }

    func testNoConditionalHeaderIsEverSent() async throws {
        let read = CardsRelayEndpoint.order(baseURL: base, accessToken: token, id: "order-1")
        for endpoint in allEndpoints + [read, read] {
            let recorded = await sendRecorded(endpoint)
            let request = try XCTUnwrap(recorded, "\(endpoint)")
            XCTAssertNil(request.header("If-None-Match"))
            XCTAssertNil(request.header("ETag"))
            XCTAssertNil(request.header("If-Modified-Since"))
        }
    }

    func testRepeatedReadOfTheSameOrderStaysUnconditional() async {
        CardsRelayStubURLProtocol.stub(path: "/gift-cards/order-1", answer:
            .response(status: 200, body: Data("{}".utf8)))
        let transport = makeTransport()
        let read = CardsRelayEndpoint.order(baseURL: base, accessToken: token, id: "order-1")
        _ = await transport.send(read)
        _ = await transport.send(read)
        let requests = CardsRelayStubURLProtocol.requests(forPath: "/gift-cards/order-1")
        XCTAssertEqual(requests.count, 2)
        XCTAssertTrue(requests.allSatisfy { $0.header("If-None-Match") == nil })
    }

    func testSignedInEndpointsCarryTheirOwnBearerToken() async {
        let signedIn: [CardsRelayEndpoint] = [
            fixedOrder,
            .order(baseURL: base, accessToken: token, id: "order-1"),
            .orderByTransaction(baseURL: base, accessToken: token, txid: txid)
        ]
        for endpoint in signedIn {
            let request = await sendRecorded(endpoint)
            XCTAssertEqual(request?.header("Authorization"), "Bearer \(token)", "\(request?.path ?? "")")
        }
        let other = CardsRelayEndpoint.order(baseURL: base, accessToken: "test-access-token-2", id: "order-1")
        let otherRequest = await sendRecorded(other)
        XCTAssertEqual(otherRequest?.header("Authorization"), "Bearer test-access-token-2")
    }

    func testSignInRenewalAndMerchantEndpointsCarryNoAuthorization() async throws {
        let open: [CardsRelayEndpoint] = [
            .sendLoginCode(baseURL: base, email: "user@example.com"),
            .verifyLoginCode(baseURL: base, email: "user@example.com", code: "042917"),
            .refreshToken(baseURL: base, refreshToken: "test-refresh-token-1"),
            .merchant(baseURL: base, id: "merchant-1-fixed")
        ]
        for endpoint in open {
            let recorded = await sendRecorded(endpoint)
            let request = try XCTUnwrap(recorded, "\(endpoint)")
            XCTAssertNil(request.header("Authorization"), request.path)
        }
    }

    func testOnlyPlaceOrderCarriesTheAttemptKey() async throws {
        let placed = await sendRecorded(.placeOrder(baseURL: base, accessToken: token,
                                                    request: orderRequest(.denomination(CardsRelayAmount(text: "25")),
                                                                          attemptKey: "attempt-xyz")))
        XCTAssertEqual(placed?.header("Idempotency-Key"), "attempt-xyz")
        for endpoint in allEndpoints {
            let recorded = await sendRecorded(endpoint)
            let request = try XCTUnwrap(recorded, "\(endpoint)")
            if request.method == "POST", request.path == "/gift-cards" { continue }
            XCTAssertNil(request.header("Idempotency-Key"), request.path)
        }
    }

    // MARK: - Paths and methods

    func testPathsAndMethods() async throws {
        let expected: [WireCase] = [
            WireCase(.sendLoginCode(baseURL: base, email: "user@example.com"), "POST", "/login"),
            WireCase(.verifyLoginCode(baseURL: base, email: "user@example.com", code: "042917"),
                     "POST", "/verify-email"),
            WireCase(.refreshToken(baseURL: base, refreshToken: "test-refresh-token-1"), "POST", "/refresh-token"),
            WireCase(.merchant(baseURL: base, id: "merchant-1-fixed"), "GET", "/merchants/merchant-1-fixed"),
            WireCase(fixedOrder, "POST", "/gift-cards"),
            WireCase(.order(baseURL: base, accessToken: token, id: "order-1"), "GET", "/gift-cards/order-1"),
            WireCase(.orderByTransaction(baseURL: base, accessToken: token, txid: txid), "GET", "/gift-cards")
        ]
        for wire in expected {
            let (endpoint, method, path) = (wire.endpoint, wire.method, wire.path)
            let request = await sendRecorded(endpoint)
            XCTAssertEqual(request?.method, method, path)
            XCTAssertEqual(request?.path, path)
        }
        let byTx = await sendRecorded(.orderByTransaction(baseURL: base, accessToken: token, txid: txid))
        XCTAssertEqual(byTx?.queryItems, [URLQueryItem(name: "txid", value: txid)])
    }

    // MARK: - Bodies

    func testAShieldedOrderIsTheCoreRequestPlusItsPaymentNetwork() async throws {
        for amount in [CardsRelayOrderAmount.denomination(CardsRelayAmount(text: "25")),
                       .range(CardsRelayAmount(text: "52.50"))] {
            let core = await sendRecorded(.placeOrder(baseURL: base, accessToken: token, request: orderRequest(amount)))
            let shielded = await sendRecorded(.placeOrder(
                baseURL: base, accessToken: token, request: orderRequest(amount, paymentNetwork: .shielded)))
            var expected = try XCTUnwrap(try jsonBody(core) as? [String: Any])
            XCTAssertNil(expected["network"])
            expected["network"] = "shielded"
            XCTAssertEqual(try jsonBody(shielded), expected as NSDictionary)
            XCTAssertEqual(shielded?.url, core?.url)
            XCTAssertEqual(shielded?.header("Idempotency-Key"), core?.header("Idempotency-Key"))
        }
    }

    /// A literal copy of the Core order's request from before orders named a payment network.
    func testTheCoreOrderRequestIsByteForByteTheOneBeforePaymentNetworks() async throws {
        let bodies: [(endpoint: CardsRelayEndpoint, body: String)] = [
            (fixedOrder, #"{"cryptoCurrency":"DASH","fiatCurrency":"USD","items":[{"denomination":"25","quantity":1}],"#
                + #""merchantId":"merchant-1-fixed","refundAddress":"yTestRefundAddress"}"#),
            (rangeOrder, #"{"cryptoCurrency":"DASH","fiatAmount":"52.50","fiatCurrency":"USD","#
                + #""merchantId":"merchant-1-fixed","refundAddress":"yTestRefundAddress"}"#),
        ]
        // Added by the network layer to every request, not by the endpoint.
        let transportHeaders: Set<String> = ["accept-encoding", "accept-language", "user-agent", "content-length"]
        for (endpoint, body) in bodies {
            let recorded = await sendRecorded(endpoint)
            let request = try XCTUnwrap(recorded)
            XCTAssertEqual(request.method, "POST")
            XCTAssertEqual(request.url.absoluteString, "https://api-staging1.cardsrelay.com/gift-cards")
            XCTAssertEqual(request.headers.filter { !transportHeaders.contains($0.key.lowercased()) },
                           ["X-Client-Id": "dcg_ios", "Content-Type": "application/json",
                            "Authorization": "Bearer test-access-token-1", "Idempotency-Key": "attempt-1"])
            XCTAssertEqual(request.body, Data(body.utf8))
        }
    }

    func testSignInBodies() async throws {
        let login = await sendRecorded(.sendLoginCode(baseURL: base, email: "user@example.com"))
        XCTAssertEqual(try jsonBody(login), ["email": "user@example.com"])

        let verify = await sendRecorded(.verifyLoginCode(baseURL: base, email: "user@example.com", code: "042917"))
        XCTAssertEqual(try jsonBody(verify), ["email": "user@example.com", "code": "042917"])

        let refresh = await sendRecorded(.refreshToken(baseURL: base, refreshToken: "test-refresh-token-1"))
        XCTAssertEqual(try jsonBody(refresh), ["refreshToken": "test-refresh-token-1"])
    }

    func testFixedOrderBodyUsesItemsWithQuantityOne() async throws {
        let request = await sendRecorded(fixedOrder)
        let expected: NSDictionary = [
            "merchantId": "merchant-1-fixed",
            "fiatCurrency": "USD",
            "cryptoCurrency": "DASH",
            "items": [["denomination": "25", "quantity": 1]],
            "refundAddress": "yTestRefundAddress"
        ]
        XCTAssertEqual(try jsonBody(request), expected)
    }

    func testRangeOrderBodyUsesFiatAmountAndNoItems() async throws {
        let request = await sendRecorded(rangeOrder)
        let expected: NSDictionary = [
            "merchantId": "merchant-1-fixed",
            "fiatCurrency": "USD",
            "cryptoCurrency": "DASH",
            "fiatAmount": "52.50",
            "refundAddress": "yTestRefundAddress"
        ]
        XCTAssertEqual(try jsonBody(request), expected)
        XCTAssertNil(try jsonBody(request)["items"])
    }

    func testSameOrderEncodedTwiceGivesIdenticalBytes() async throws {
        for endpoint in [fixedOrder, rangeOrder] {
            let first = await sendRecorded(endpoint)
            let second = await sendRecorded(endpoint)
            XCTAssertNotNil(first?.body)
            XCTAssertEqual(first?.body, second?.body)
        }
    }

    // MARK: - Timeouts (spec §6)

    func testOrdinaryCallsTimeOutAfterSixtySeconds() async {
        XCTAssertEqual(CardsRelayConstants.ordinaryTimeout, 60)
        for endpoint in allEndpoints {
            let request = await sendRecorded(endpoint)
            if request?.path == "/refresh-token" { continue }
            XCTAssertEqual(request?.timeoutInterval, 60, "\(request?.path ?? "")")
        }
    }

    func testRenewalSendTimesOutAfterTwentySeconds() async {
        XCTAssertEqual(CardsRelayConstants.renewalTimeout, 20)
        let request = await sendRecorded(.refreshToken(baseURL: base, refreshToken: "test-refresh-token-1"))
        XCTAssertEqual(request?.timeoutInterval, 20)
    }

    // MARK: - Transport result

    func testTransportReturnsStatusAndBody() async {
        CardsRelayStubURLProtocol.stub(path: "/merchants/merchant-1-fixed", status: 404, body: "{\"code\":\"X\"}")
        let result = await makeTransport().send(.merchant(baseURL: base, id: "merchant-1-fixed"))
        XCTAssertEqual(result, .response(httpStatus: 404, body: Data("{\"code\":\"X\"}".utf8)))
    }

    func testTransportReportsAConnectionFailure() async {
        CardsRelayStubURLProtocol.stub(path: "/merchants/merchant-1-fixed", answer: .failure(.timedOut))
        let result = await makeTransport().send(.merchant(baseURL: base, id: "merchant-1-fixed"))
        XCTAssertEqual(result, .connectionFailure)
    }

    /// Only errors that say no connection or no host count as not sent.
    func testTransportReportsARequestThatNeverLeftTheDevice() async {
        let notSent: [URLError.Code] = [.notConnectedToInternet, .cannotFindHost, .cannotConnectToHost,
                                        .dnsLookupFailed, .dataNotAllowed, .internationalRoamingOff]
        for code in notSent {
            CardsRelayStubURLProtocol.stub(path: "/merchants/merchant-1-fixed", answer: .failure(code))
            let result = await makeTransport().send(.merchant(baseURL: base, id: "merchant-1-fixed"))
            XCTAssertEqual(result, .notSent, "\(code)")
        }
        for code in [URLError.Code.timedOut, .networkConnectionLost, .secureConnectionFailed] {
            CardsRelayStubURLProtocol.stub(path: "/merchants/merchant-1-fixed", answer: .failure(code))
            let result = await makeTransport().send(.merchant(baseURL: base, id: "merchant-1-fixed"))
            XCTAssertEqual(result, .connectionFailure, "\(code)")
        }
    }
}
