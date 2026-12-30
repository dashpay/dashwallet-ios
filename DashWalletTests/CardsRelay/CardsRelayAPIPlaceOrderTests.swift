//
//  CardsRelayAPIPlaceOrderTests.swift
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

/// The waits the API asked for; the test's stand-in for sleeping.
private final class WaitRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [TimeInterval] = []

    func append(_ seconds: TimeInterval) {
        lock.lock()
        defer { lock.unlock() }
        recorded.append(seconds)
    }

    var seconds: [TimeInterval] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }
}

private final class SwitchingCallContext: CardsRelayCallContextSource, @unchecked Sendable {
    var value: CardsRelayCallContext

    init(_ value: CardsRelayCallContext) { self.value = value }

    func current() -> CardsRelayCallContext { value }
}

/// `placeOrder(_:expecting:)` through the stubbed transport: the request as sent, one body and one key for every send
/// of an attempt, the waits of `REQUEST_IN_PROGRESS`, and the order refusals of the contract's error table.
final class CardsRelayAPIPlaceOrderTests: XCTestCase {
    private typealias Fixtures = CardsRelayGuideFixtures

    private let wallet = Data(repeating: 0xA1, count: 32)
    private let ordersPath = "/gift-cards"
    /// A testnet address (public test fixture of the payment tests): the order checks it before sending.
    private let neverLoggedAddress = "ybt3gVM6cM9WprG7bRTMst1YR2GnAbWGLr"
    private let neverLoggedAttempt = "attempt-HIDDEN-7342"
    /// The refund address the order fixtures answer with.
    private let answeredRefundAddress = "yFakeAddressFixture000000000000000000"
    private let firstPair = CardsRelaySessionPair(accessToken: "test-access-1", refreshToken: "test-refresh-1")
    private let renewedBody = """
    {"accessToken": "test-access-2", "refreshToken": "test-refresh-2"}
    """

    private var store = InMemoryCardsRelaySessionStore()
    private var recorder = LogRecorder()
    private var waits = WaitRecorder()

    override func setUp() {
        super.setUp()
        CardsRelayStubURLProtocol.reset()
        store = InMemoryCardsRelaySessionStore()
        recorder = LogRecorder()
        waits = WaitRecorder()
    }

    override func tearDown() {
        CardsRelayStubURLProtocol.reset()
        super.tearDown()
    }

    // MARK: - Helpers

    /// The wallet and network every test orders for; `makeAPI` answers them as the active ones.
    private var activeSession: CardsRelaySessionKey { CardsRelaySessionKey(walletId: wallet, network: .testnet) }

    private var fixedRequest: CardsRelayOrderRequest {
        CardsRelayOrderRequest(merchantId: "4f1c-fixed", amount: .denomination(CardsRelayAmount(text: "25")),
                               refundAddress: neverLoggedAddress, attemptKey: neverLoggedAttempt)
    }

    private var rangeRequest: CardsRelayOrderRequest {
        CardsRelayOrderRequest(merchantId: "4f1c-range", amount: .range(CardsRelayAmount(text: "52.50")),
                               refundAddress: neverLoggedAddress, attemptKey: neverLoggedAttempt)
    }

    private func signIn() async throws {
        try await store.save(firstPair, for: CardsRelaySessionKey(walletId: wallet, network: .testnet))
    }

    private func makeAPI(walletId: Data? = nil, hasWallet: Bool = true,
                         sleep: (@Sendable (TimeInterval) async -> Void)? = nil) -> CardsRelayAPI {
        let transport = CardsRelayTransport(configuration: CardsRelayStubURLProtocol.makeConfiguration())
        let coordinators = CardsRelaySessionCoordinators(store: store, transport: transport)
        let recorder = self.recorder
        let waits = self.waits
        let context = CardsRelayCallContext(walletId: hasWallet ? (walletId ?? wallet) : nil, network: .testnet)
        return CardsRelayAPI(callContext: FixedCallContext(context), coordinators: coordinators,
                             transport: transport, log: { recorder.append($0) },
                             sleep: sleep ?? { waits.append($0) })
    }

    /// An API built without the `sleep:` seam, so it carries the default one.
    private func makeAPIWithDefaultSleep() -> CardsRelayAPI {
        let transport = CardsRelayTransport(configuration: CardsRelayStubURLProtocol.makeConfiguration())
        let coordinators = CardsRelaySessionCoordinators(store: store, transport: transport)
        let context = CardsRelayCallContext(walletId: wallet, network: .testnet)
        return CardsRelayAPI(callContext: FixedCallContext(context), coordinators: coordinators,
                             transport: transport, log: { _ in })
    }

    private func inProgressBody(retryAfter: Int) -> String {
        """
        {"code": "REQUEST_IN_PROGRESS", "message": "Fixture refusal text 7f3a", "retryAfter": \(retryAfter)}
        """
    }

    private func stub(_ answers: [CardsRelayStubURLProtocol.Answer]) {
        CardsRelayStubURLProtocol.stub(path: ordersPath, answers: answers)
    }

    private func answer(_ status: Int, _ body: String) -> CardsRelayStubURLProtocol.Answer {
        .response(status: status, body: Data(body.utf8))
    }

    private var sends: [CardsRelayRecordedRequest] {
        CardsRelayStubURLProtocol.requests(forPath: ordersPath)
    }

    private func bodyObject(_ request: CardsRelayRecordedRequest?) -> [String: Any] {
        guard let data = request?.body,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return object
    }

    private func assertThrows(_ expected: CardsRelayError, file: StaticString = #filePath, line: UInt = #line,
                              _ block: () async throws -> Void) async {
        do {
            try await block()
            XCTFail("expected \(expected), the call returned", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? CardsRelayError, expected, file: file, line: line)
        }
    }

    private func assertOneLine(_ fragments: [String], file: StaticString = #filePath, line: UInt = #line) {
        let lines = recorder.lines
        XCTAssertEqual(lines.count, 1, "one log line per call", file: file, line: line)
        guard let text = lines.first else { return }
        for fragment in fragments {
            XCTAssertTrue(text.contains(fragment), "\(fragment) missing in: \(text)", file: file, line: line)
        }
        let hidden = [neverLoggedAddress, answeredRefundAddress, neverLoggedAttempt, "test-access-1", "test-access-2",
                      Fixtures.errorMessageText]
        for value in hidden {
            XCTAssertFalse(text.contains(value), "the log line carries \(value)", file: file, line: line)
        }
    }

    private func assertIdenticalSends(count expected: Int, file: StaticString = #filePath, line: UInt = #line) {
        let all = sends
        XCTAssertEqual(all.count, expected, file: file, line: line)
        XCTAssertEqual(Set(all.map { $0.body ?? Data() }).count, 1, "bodies differ", file: file, line: line)
        XCTAssertEqual(Set(all.map { $0.header("Idempotency-Key") ?? "" }), [neverLoggedAttempt],
                       "keys differ", file: file, line: line)
    }

    // MARK: - AC-14 the order

    func testFixedCardReturnsTheUnpaidOrderAndSendsItemsWithQuantityOne() async throws {
        try await signIn()
        stub([answer(200, Fixtures.createdOrder)])

        let order = try await makeAPI().placeOrder(fixedRequest, expecting: activeSession)

        XCTAssertEqual(order.id, "0b8f4a52-0000-4000-8000-000000000001")
        XCTAssertEqual(order.status, .unpaid)
        XCTAssertEqual(order.paymentCryptoAmount, CardsRelayAmount(text: "1.2345"))
        XCTAssertEqual(order.paymentFiatAmount, CardsRelayAmount(text: "47.50"))
        XCTAssertEqual(order.refundAddress, answeredRefundAddress)
        XCTAssertEqual(CardsRelayStubURLProtocol.requests.count, 1)
        let request = sends.first
        XCTAssertEqual(request?.method, "POST")
        XCTAssertEqual(request?.header("Authorization"), "Bearer test-access-1")
        XCTAssertEqual(request?.header("Idempotency-Key"), neverLoggedAttempt)
        let body = bodyObject(request)
        XCTAssertEqual(body["merchantId"] as? String, "4f1c-fixed")
        XCTAssertEqual(body["fiatCurrency"] as? String, "USD")
        XCTAssertEqual(body["cryptoCurrency"] as? String, "DASH")
        XCTAssertEqual(body["refundAddress"] as? String, neverLoggedAddress)
        XCTAssertNil(body["fiatAmount"])
        let items = body["items"] as? [[String: Any]]
        XCTAssertEqual(items?.count, 1)
        XCTAssertEqual(items?.first?["denomination"] as? String, "25")
        XCTAssertEqual(items?.first?["quantity"] as? Int, 1)
        assertOneLine(["call=placeOrder", "network=testnet", "outcome=success", "status=unpaid"])
    }

    func testRangeCardSendsFiatAmountAndNoItems() async throws {
        try await signIn()
        stub([answer(200, Fixtures.createdOrder)])

        _ = try await makeAPI().placeOrder(rangeRequest, expecting: activeSession)

        let body = bodyObject(sends.first)
        XCTAssertEqual(body["fiatAmount"] as? String, "52.50")
        XCTAssertNil(body["items"])
        XCTAssertEqual(body["merchantId"] as? String, "4f1c-range")
    }

    func testPremiumOrderIsReturnedWithItsNegativeDiscount() async throws {
        try await signIn()
        stub([answer(200, Fixtures.premiumOrder)])

        let order = try await makeAPI().placeOrder(rangeRequest, expecting: activeSession)

        XCTAssertEqual(order.status, .unpaid)
        XCTAssertTrue(order.percentDiscount.text.hasPrefix("-"), order.percentDiscount.text)
    }

    func testUndecodableAnswerIsUnexpectedResponse200AndTheOrderMayExist() async throws {
        try await signIn()
        stub([answer(200, "{\"unexpected\": true}")])
        let api = makeAPI()
        await assertThrows(.orderMayExist(after: .unexpectedResponse(httpStatus: 200))) {
            _ = try await api.placeOrder(fixedRequest, expecting: activeSession)
        }
        XCTAssertEqual(sends.count, 1)
    }

    // MARK: - AC-15 one body and one key for every send

    func testReplayAnswerIsTheOriginalOrder() async throws {
        try await signIn()
        stub([answer(200, Fixtures.createdOrder)])
        let api = makeAPI()

        let first = try await api.placeOrder(fixedRequest, expecting: activeSession)
        let second = try await api.placeOrder(fixedRequest, expecting: activeSession)

        XCTAssertEqual(first, second)
        assertIdenticalSends(count: 2)
    }

    func testRepeatAfterRenewalCarriesTheSameKeyAndBodyWithTheNewToken() async throws {
        try await signIn()
        stub([answer(401, Fixtures.errorAuthInvalid), answer(200, Fixtures.createdOrder)])
        CardsRelayStubURLProtocol.stub(path: "/refresh-token", status: 200, body: renewedBody)

        let order = try await makeAPI().placeOrder(fixedRequest, expecting: activeSession)

        XCTAssertEqual(order.status, .unpaid)
        XCTAssertEqual(CardsRelayStubURLProtocol.requests.map(\.path), [ordersPath, "/refresh-token", ordersPath])
        assertIdenticalSends(count: 2)
        XCTAssertEqual(sends.first?.header("Authorization"), "Bearer test-access-1")
        XCTAssertEqual(sends.last?.header("Authorization"), "Bearer test-access-2")
    }

    /// The only order send was refused (401), and the renewal never left the device: no order was placed, so the
    /// failure is not «may exist» (self-review S1).
    func testARenewalThatNeverLeftTheDeviceIsNoOrderThatMayExist() async throws {
        try await signIn()
        stub([answer(401, Fixtures.errorAuthInvalid)])
        CardsRelayStubURLProtocol.stub(path: "/refresh-token", answer: .failure(.notConnectedToInternet))

        do {
            _ = try await makeAPI().placeOrder(fixedRequest, expecting: activeSession)
            XCTFail("the order call succeeded")
        } catch {
            XCTAssertEqual(error as? CardsRelayError, .connectionFailed,
                           "a failure before the order was sent again read as \(error)")
        }
        XCTAssertEqual(CardsRelayStubURLProtocol.requests.map(\.path), [ordersPath, "/refresh-token"])
    }

    func testEverySendOfAnAttemptIsByteIdenticalAcrossRenewalAndInProgressRepeats() async throws {
        try await signIn()
        stub([answer(409, Fixtures.errorRequestInProgress), answer(401, Fixtures.errorAuthInvalid),
              answer(409, Fixtures.errorRequestInProgress), answer(200, Fixtures.createdOrder)])
        CardsRelayStubURLProtocol.stub(path: "/refresh-token", status: 200, body: renewedBody)

        _ = try await makeAPI().placeOrder(rangeRequest, expecting: activeSession)

        assertIdenticalSends(count: 4)
    }

    func testSameAttemptPlacedTwiceSendsTheSameBytes() async throws {
        try await signIn()
        stub([answer(200, Fixtures.createdOrder)])
        let api = makeAPI()
        _ = try await api.placeOrder(fixedRequest, expecting: activeSession)
        _ = try await api.placeOrder(fixedRequest, expecting: activeSession)
        XCTAssertEqual(sends.first?.body, sends.last?.body)
        XCTAssertNotNil(sends.first?.body)
    }

    // MARK: - AC-16 REQUEST_IN_PROGRESS

    func testInProgressThenOrderIsTwoSendsWaitingRetryAfter() async throws {
        try await signIn()
        stub([answer(409, Fixtures.errorRequestInProgress), answer(200, Fixtures.createdOrder)])

        let order = try await makeAPI().placeOrder(fixedRequest, expecting: activeSession)

        XCTAssertEqual(order.status, .unpaid)
        assertIdenticalSends(count: 2)
        XCTAssertEqual(waits.seconds, [2])
        assertOneLine(["call=placeOrder", "outcome=success"])
    }

    func testInProgressWithoutRetryAfterWaitsOneSecond() async throws {
        try await signIn()
        stub([answer(409, Fixtures.errorRequestInProgressWithoutRetryAfter), answer(200, Fixtures.createdOrder)])

        _ = try await makeAPI().placeOrder(fixedRequest, expecting: activeSession)

        XCTAssertEqual(waits.seconds, [1])
    }

    func testInProgressFourTimesIsStillProcessingAfterThreeRepeats() async throws {
        try await signIn()
        stub([answer(409, Fixtures.errorRequestInProgress)])
        let api = makeAPI()

        await assertThrows(.orderMayExist(after: .stillProcessing)) {
            _ = try await api.placeOrder(fixedRequest, expecting: activeSession)
        }

        assertIdenticalSends(count: 4)
        XCTAssertEqual(waits.seconds, [2, 2, 2])
        XCTAssertEqual(CardsRelayError.orderMayExist(after: .stillProcessing).kind, .temporary)
        assertOneLine(["call=placeOrder", "outcome=stillProcessing", "kind=temporary", "mayExist=true",
                       "code=REQUEST_IN_PROGRESS"])
    }

    func testInProgressThreeTimesThenOrderIsTheOrder() async throws {
        try await signIn()
        stub([answer(409, Fixtures.errorRequestInProgress),
              answer(409, Fixtures.errorRequestInProgressWithoutRetryAfter),
              answer(409, Fixtures.errorRequestInProgress), answer(200, Fixtures.createdOrder)])

        let order = try await makeAPI().placeOrder(fixedRequest, expecting: activeSession)

        XCTAssertEqual(order.status, .unpaid)
        assertIdenticalSends(count: 4)
        XCTAssertEqual(waits.seconds, [2, 1, 2])
    }

    func testInProgressIsNotReportedAsARefusal() async throws {
        try await signIn()
        stub([answer(409, Fixtures.errorRequestInProgress)])
        do {
            _ = try await makeAPI().placeOrder(fixedRequest, expecting: activeSession)
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual((error as? CardsRelayError)?.kind, .temporary)
        }
    }

    // MARK: - AC-17 refusals, one send, no repeat

    private func assertRefusal(_ status: Int, _ body: String, _ expected: CardsRelayError, _ fragments: [String],
                               file: StaticString = #filePath, line: UInt = #line) async throws {
        try await signIn()
        stub([answer(status, body)])
        let api = makeAPI()
        await assertThrows(expected, file: file, line: line) {
            _ = try await api.placeOrder(fixedRequest, expecting: activeSession)
        }
        XCTAssertEqual(CardsRelayStubURLProtocol.requests.count, 1, "no repeat", file: file, line: line)
        XCTAssertEqual(waits.seconds, [], "no wait", file: file, line: line)
        assertOneLine(["call=placeOrder"] + fragments, file: file, line: line)
    }

    private func amount(_ text: String) -> CardsRelayAmount { CardsRelayAmount(text: text) }

    func testInvalidInputCarriesFieldNames() async throws {
        try await assertRefusal(400, Fixtures.errorValidation, .invalidInput(inputs: ["code", "email"]),
                                ["outcome=invalidInput", "kind=refusal"])
    }

    func testAmountBelowLimitCarriesInputsAndLimits() async throws {
        try await assertRefusal(422, Fixtures.errorAmountBelowLimit,
                                .amountBelowLimit(inputs: ["fiatAmount"], min: amount("5.00"), max: amount("200.00")),
                                ["outcome=amountBelowLimit"])
    }

    func testAmountAboveLimitCarriesInputsAndLimits() async throws {
        try await assertRefusal(422, Fixtures.errorAmountAboveLimit,
                                .amountAboveLimit(inputs: ["fiatAmount"], min: amount("5.00"), max: amount("200.00")),
                                ["outcome=amountAboveLimit"])
    }

    func testDenominationNotOffered() async throws {
        try await assertRefusal(422, Fixtures.errorDenominationNotOffered,
                                .denominationNotOffered(inputs: ["denomination"]), ["outcome=denominationNotOffered"])
    }

    func testOutOfStockCarriesAvailable() async throws {
        try await assertRefusal(422, Fixtures.errorOutOfStock, .outOfStock(inputs: ["quantity"], available: 1),
                                ["outcome=outOfStock"])
    }

    func testQuantityAboveLimitCarriesMaxQuantity() async throws {
        try await assertRefusal(422, Fixtures.errorQuantityAboveLimit,
                                .quantityAboveLimit(inputs: ["quantity"], maxQuantity: 3),
                                ["outcome=quantityAboveLimit"])
    }

    func testMixedCartNotSupported() async throws {
        try await assertRefusal(422, Fixtures.errorMixedCartNotSupported, .mixedCartNotSupported,
                                ["outcome=mixedCartNotSupported"])
    }

    func testDailyLimitReached() async throws {
        try await assertRefusal(422, Fixtures.errorDailyLimitReached, .dailyLimitReached,
                                ["outcome=dailyLimitReached"])
    }

    func testCryptoUnavailable() async throws {
        try await assertRefusal(422, Fixtures.errorCryptoUnavailable, .cryptoUnavailable,
                                ["outcome=cryptoUnavailable"])
    }

    func testMerchantDisabled() async throws {
        try await assertRefusal(422, Fixtures.errorMerchantDisabled, .merchantDisabled, ["outcome=merchantDisabled"])
    }

    func testMerchantNotFound() async throws {
        try await assertRefusal(404, Fixtures.errorMerchantNotFound, .merchantNotFound, ["outcome=merchantNotFound"])
    }

    func testOrderRefusedIsNeverRepeated() async throws {
        try await assertRefusal(403, Fixtures.errorOrderRefused, .orderRefused,
                                ["outcome=orderRefused", "code=ORDER_REFUSED"])
    }

    func testUnpaidOrdersBlockIsARefusalOfItsOwn() async throws {
        try await assertRefusal(403, Fixtures.errorUnpaidOrdersBlock, .unpaidOrdersPaused(retryAfter: nil),
                                ["outcome=unpaidOrdersPaused", "kind=refusal", "code=UNPAID_ORDERS_BLOCK"])
    }

    /// Key and body never change, so a conflict means an earlier order with this key: it may exist.
    func testIdempotencyConflictIsNeverRepeatedAndTheOrderMayExist() async throws {
        try await assertRefusal(409, Fixtures.errorIdempotencyConflict, .orderMayExist(after: .idempotencyConflict),
                                ["outcome=idempotencyConflict", "mayExist=true", "code=IDEMPOTENCY_CONFLICT"])
    }

    func testServiceUnavailableIsOneSendAndMayBeRetriedWithTheSameKey() async throws {
        try await signIn()
        stub([answer(503, Fixtures.errorServiceUnavailable), answer(200, Fixtures.createdOrder)])
        let api = makeAPI()

        await assertThrows(.orderMayExist(after: .serviceUnavailable)) {
            _ = try await api.placeOrder(fixedRequest, expecting: activeSession)
        }
        XCTAssertEqual(sends.count, 1)
        _ = try await api.placeOrder(fixedRequest, expecting: activeSession)

        assertIdenticalSends(count: 2)
        XCTAssertEqual(waits.seconds, [])
    }

    // MARK: - No session

    func testWithoutSessionIsNoSessionAndSendsNothing() async {
        let api = makeAPI()
        await assertThrows(.noSession) { _ = try await api.placeOrder(fixedRequest, expecting: activeSession) }
        XCTAssertEqual(CardsRelayStubURLProtocol.requests.count, 0)
        assertOneLine(["call=placeOrder", "outcome=noSession", "kind=signInAgain"])
    }

    func testWithoutActiveWalletIsNoSessionAndSendsNothing() async throws {
        try await signIn()
        let api = makeAPI(hasWallet: false)
        await assertThrows(.noSession) { _ = try await api.placeOrder(fixedRequest, expecting: activeSession) }
        XCTAssertEqual(CardsRelayStubURLProtocol.requests.count, 0)
    }

    // MARK: - T15 one renewal per call, bounded and cancellable wait

    func testSecondSignInAgainAfterTheCallsRenewalInALaterPassEndsTheSession() async throws {
        try await signIn()
        stub([answer(409, Fixtures.errorRequestInProgress), answer(401, Fixtures.errorAuthInvalid),
              answer(409, Fixtures.errorRequestInProgress), answer(401, Fixtures.errorAuthInvalid)])
        CardsRelayStubURLProtocol.stub(path: "/refresh-token", status: 200, body: renewedBody)
        let api = makeAPI()

        await assertThrows(.orderMayExist(after: .authInvalid)) {
            _ = try await api.placeOrder(fixedRequest, expecting: activeSession)
        }

        let renewals = CardsRelayStubURLProtocol.requests(forPath: "/refresh-token").count
        XCTAssertEqual(renewals, 1, "exactly one renewal per call")
        let stored = try await store.load(CardsRelaySessionKey(walletId: wallet, network: .testnet))
        XCTAssertNil(stored, "the session is ended")
        assertOneLine(["call=placeOrder", "outcome=authInvalid", "kind=signInAgain", "mayExist=true"])
    }

    // MARK: - T20 a later-pass refusal ends the session of the credential that pass sent

    func testLaterPassRefusalAfterAnotherCallRenewedEndsTheSessionOfTheCredentialItSent() async throws {
        try await signIn()
        stub([answer(401, Fixtures.errorAuthInvalid), answer(409, Fixtures.errorRequestInProgress),
              answer(401, Fixtures.errorAuthInvalid)])
        CardsRelayStubURLProtocol.stub(path: "/refresh-token", answers: [
            .response(status: 200, body: Data(renewedBody.utf8)),
            .response(status: 200, body: Data("""
            {"accessToken": "test-access-3", "refreshToken": "test-refresh-3"}
            """.utf8)),
        ])
        let transport = CardsRelayTransport(configuration: CardsRelayStubURLProtocol.makeConfiguration())
        let coordinators = CardsRelaySessionCoordinators(store: store, transport: transport)
        let coordinator = coordinators.coordinator(for: .testnet)
        let wallet = self.wallet
        let waits = self.waits
        let otherCallGeneration = GenerationBox()
        // The gap of the in-progress wait: another call is refused on generation 2 and renews to generation 3.
        let context = CardsRelayCallContext(walletId: wallet, network: .testnet)
        let recorder = self.recorder
        let api = CardsRelayAPI(callContext: FixedCallContext(context),
                                coordinators: coordinators, transport: transport, log: { recorder.append($0) },
                                sleep: { seconds in
            waits.append(seconds)
            let renewed = try? await coordinator.sessionRefused(generation: 2, for: wallet)
            otherCallGeneration.set(renewed?.generation)
        })

        await assertThrows(.orderMayExist(after: .authInvalid)) {
            _ = try await api.placeOrder(fixedRequest, expecting: activeSession)
        }

        XCTAssertEqual(waits.seconds, [2], "the call reached its in-progress wait")
        XCTAssertEqual(otherCallGeneration.value, 3, "the other call renewed to generation 3")
        XCTAssertEqual(sends.map { $0.header("Authorization") },
                       ["Bearer test-access-1", "Bearer test-access-2", "Bearer test-access-3"])
        let renewals = CardsRelayStubURLProtocol.requests(forPath: "/refresh-token").count
        XCTAssertEqual(renewals, 2, "placeOrder sent no renewal of its own after the other call's")
        let stored = try await store.load(CardsRelaySessionKey(walletId: wallet, network: .testnet))
        XCTAssertNil(stored, "the session of the refused credential is ended")
        do {
            _ = try await coordinator.credential(for: wallet)
            XCTFail("expected noSession, the coordinator still holds a credential")
        } catch {
            XCTAssertEqual(error as? CardsRelayError, .noSession)
        }
        assertOneLine(["call=placeOrder", "outcome=authInvalid", "kind=signInAgain", "mayExist=true"])
        XCTAssertFalse(recorder.lines.joined().contains("test-access-3"), "the log line carries the renewed token")
    }

    // MARK: - T35 a pass stays on the sign-in the call first sent (AC-25)

    /// CardsRelay is processing the attempt: whatever the renewal then fails with, the order may exist.
    func testARefusedRenewalAfterAStillProcessingAnswerLeavesTheOrderThatMayExist() async throws {
        try await signIn()
        stub([answer(409, Fixtures.errorRequestInProgress), answer(401, Fixtures.errorAuthInvalid)])
        CardsRelayStubURLProtocol.stub(path: "/refresh-token", status: 400,
                                       body: #"{"code": "VALIDATION_ERROR", "message": "no"}"#)

        do {
            _ = try await makeAPI().placeOrder(fixedRequest, expecting: activeSession)
            XCTFail("the order call succeeded")
        } catch {
            guard case .orderMayExist = error as? CardsRelayError else { return XCTFail("read as \(error)") }
        }
    }

    func testASwitchDuringTheInProgressWaitSendsNothingMore() async throws {
        try await signIn()
        stub([answer(409, Fixtures.errorRequestInProgress), answer(200, Fixtures.createdOrder)])
        let transport = CardsRelayTransport(configuration: CardsRelayStubURLProtocol.makeConfiguration())
        let context = SwitchingCallContext(CardsRelayCallContext(walletId: wallet, network: .testnet))
        let api = CardsRelayAPI(callContext: context,
                                coordinators: CardsRelaySessionCoordinators(store: store, transport: transport),
                                transport: transport, log: { _ in },
                                sleep: { _ in context.value = CardsRelayCallContext(walletId: nil, network: .testnet) })

        await assertThrows(.orderMayExist(after: .noSession)) {
            _ = try await api.placeOrder(fixedRequest, expecting: activeSession)
        }

        XCTAssertEqual(sends.count, 1)
    }

    func testSignInAgainDuringTheInProgressWaitSendsNothingMoreAndIsAuthInvalidWithTheOrderMayExist() async throws {
        try await signIn()
        stub([answer(409, Fixtures.errorRequestInProgress), answer(200, Fixtures.createdOrder)])
        let transport = CardsRelayTransport(configuration: CardsRelayStubURLProtocol.makeConfiguration())
        let coordinators = CardsRelaySessionCoordinators(store: store, transport: transport)
        let coordinator = coordinators.coordinator(for: .testnet)
        let wallet = self.wallet
        let newPair = CardsRelaySessionPair(accessToken: "test-access-9", refreshToken: "test-refresh-9")
        let context = CardsRelayCallContext(walletId: wallet, network: .testnet)
        let api = CardsRelayAPI(callContext: FixedCallContext(context), coordinators: coordinators,
                                transport: transport, log: { _ in },
                                sleep: { _ in _ = await coordinator.adopt(newPair, for: wallet) })

        await assertThrows(.orderMayExist(after: .authInvalid)) {
            _ = try await api.placeOrder(fixedRequest, expecting: activeSession)
        }

        XCTAssertEqual(sends.map { $0.header("Authorization") }, ["Bearer test-access-1"],
                       "a later pass sent under the new sign-in")
        XCTAssertEqual(CardsRelayStubURLProtocol.requests(forPath: "/refresh-token").count, 0)
        let stored = try await store.load(CardsRelaySessionKey(walletId: wallet, network: .testnet))
        XCTAssertEqual(stored?.pair, newPair, "the new session's record changed")
        let held = try await coordinator.credential(for: wallet)
        XCTAssertEqual(held.accessToken, "test-access-9", "the new session was replaced or ended")
    }

    func testSignOutDuringTheInProgressWaitSendsNothingMoreAndIsNoSessionWithTheOrderMayExist() async throws {
        try await signIn()
        stub([answer(409, Fixtures.errorRequestInProgress), answer(200, Fixtures.createdOrder)])
        let transport = CardsRelayTransport(configuration: CardsRelayStubURLProtocol.makeConfiguration())
        let coordinators = CardsRelaySessionCoordinators(store: store, transport: transport)
        let coordinator = coordinators.coordinator(for: .testnet)
        let wallet = self.wallet
        let context = CardsRelayCallContext(walletId: wallet, network: .testnet)
        let api = CardsRelayAPI(callContext: FixedCallContext(context), coordinators: coordinators,
                                transport: transport, log: { _ in },
                                sleep: { _ in try? await coordinator.signOut(wallet) })

        await assertThrows(.orderMayExist(after: .noSession)) {
            _ = try await api.placeOrder(fixedRequest, expecting: activeSession)
        }

        XCTAssertEqual(sends.count, 1, "a later pass was sent after the sign-out")
        XCTAssertEqual(CardsRelayStubURLProtocol.requests(forPath: "/refresh-token").count, 0)
        let stored = try await store.load(CardsRelaySessionKey(walletId: wallet, network: .testnet))
        XCTAssertNil(stored, "the signed-out wallet's record is still there")
    }

    // MARK: - T38 after a still-processing answer every other failure says the order may exist (AC-16)

    private func assertMayExist(_ answers: [CardsRelayStubURLProtocol.Answer], after inner: CardsRelayError,
                                fragments: [String], file: StaticString = #filePath, line: UInt = #line) async throws {
        try await signIn()
        stub(answers)
        CardsRelayStubURLProtocol.stub(path: "/refresh-token", status: 200, body: renewedBody)
        let api = makeAPI()
        let expected = CardsRelayError.orderMayExist(after: inner)
        await assertThrows(expected, file: file, line: line) {
            _ = try await api.placeOrder(fixedRequest, expecting: activeSession)
        }
        XCTAssertEqual(expected.kind, inner.kind, file: file, line: line)
        assertOneLine(["call=placeOrder", "mayExist=true", "kind=\(kindName(inner.kind))"] + fragments,
                      file: file, line: line)
    }

    private func kindName(_ kind: CardsRelayErrorKind) -> String {
        switch kind {
        case .signInAgain: return "signInAgain"
        case .temporary: return "temporary"
        case .wait: return "wait"
        case .refusal: return "refusal"
        }
    }

    /// A refusal of the order itself after a still-processing answer is thrown as itself: CardsRelay returns an
    /// existing order for the same key, so there is none.
    func testARefusalOfTheOrderAfterInProgressIsReportedAsItself() async throws {
        let refusals: [(Int, String, CardsRelayError)] = [
            (404, Fixtures.errorMerchantNotFound, .merchantNotFound),
            (400, Fixtures.errorValidation, .invalidInput(inputs: ["code", "email"])),
            (422, Fixtures.errorAmountBelowLimit,
             .amountBelowLimit(inputs: ["fiatAmount"], min: amount("5.00"), max: amount("200.00"))),
            (422, Fixtures.errorAmountAboveLimit,
             .amountAboveLimit(inputs: ["fiatAmount"], min: amount("5.00"), max: amount("200.00"))),
            (422, Fixtures.errorDenominationNotOffered, .denominationNotOffered(inputs: ["denomination"])),
            (422, Fixtures.errorOutOfStock, .outOfStock(inputs: ["quantity"], available: 1)),
            (422, Fixtures.errorQuantityAboveLimit, .quantityAboveLimit(inputs: ["quantity"], maxQuantity: 3)),
            (422, Fixtures.errorMixedCartNotSupported, .mixedCartNotSupported),
            (422, Fixtures.errorDailyLimitReached, .dailyLimitReached),
            (422, Fixtures.errorCryptoUnavailable, .cryptoUnavailable),
            (422, Fixtures.errorMerchantDisabled, .merchantDisabled),
            (403, Fixtures.errorOrderRefused, .orderRefused),
            (403, Fixtures.errorUnpaidOrdersBlock, .unpaidOrdersPaused(retryAfter: nil)),
        ]
        for (status, body, expected) in refusals {
            try await startAgain()
            stub([answer(409, Fixtures.errorRequestInProgress), answer(status, body)])
            let api = makeAPI()
            await assertThrows(expected) { _ = try await api.placeOrder(fixedRequest, expecting: activeSession) }
            XCTAssertEqual(sends.count, 2, "\(expected)")
            XCTAssertFalse(recorder.lines.joined().contains("mayExist"), "\(expected)")
        }
    }

    /// Refusals that say nothing about the order of this key leave it unknown after a still-processing answer.
    func testAnyOtherFailureAfterInProgressLeavesTheOrderUnknown() async throws {
        let failures: [(Int, String, CardsRelayError)] = [
            (429, Fixtures.errorRateLimited, .rateLimited(retryAfter: 30)),
            (503, Fixtures.errorServiceUnavailable, .serviceUnavailable),
            (409, Fixtures.errorIdempotencyConflict, .idempotencyConflict),
            (400, Fixtures.errorClientUnknown, .clientUnknown),
            (405, Fixtures.errorMethodNotAllowed, .methodNotAllowed),
            (413, Fixtures.errorPayloadTooLarge, .payloadTooLarge),
            (403, Fixtures.errorRegionNotAllowed, .regionNotAllowed),
            (404, Fixtures.errorNotFound, .endpointNotFound),
            (422, Fixtures.errorUnknownCode,
             .unrecognised(code: "BRAND_NEW_REFUSAL", httpStatus: 422, inputs: ["widget"])),
        ]
        for (status, body, inner) in failures {
            try await startAgain()
            stub([answer(409, Fixtures.errorRequestInProgress), answer(status, body)])
            let api = makeAPI()
            await assertThrows(.orderMayExist(after: inner)) {
                _ = try await api.placeOrder(fixedRequest, expecting: activeSession)
            }
        }
    }

    private func startAgain() async throws {
        CardsRelayStubURLProtocol.reset()
        store = InMemoryCardsRelaySessionStore()
        recorder = LogRecorder()
        waits = WaitRecorder()
        try await signIn()
    }

    func testEveryErrorIsClassedAsARefusalOfTheOrderOrNot() {
        let refusals: [CardsRelayError] = [
            .merchantNotFound, .invalidInput(inputs: []), .amountBelowLimit(inputs: [], min: nil, max: nil),
            .amountAboveLimit(inputs: [], min: nil, max: nil), .denominationNotOffered(inputs: []),
            .outOfStock(inputs: [], available: nil), .quantityAboveLimit(inputs: [], maxQuantity: nil),
            .mixedCartNotSupported, .dailyLimitReached, .cryptoUnavailable, .merchantDisabled, .orderRefused,
            .unpaidOrdersPaused(retryAfter: nil),
        ]
        for error in refusals {
            XCTAssertTrue(error.isRefusalOfTheOrder, "\(error)")
            XCTAssertFalse(CardsRelayError.orderMayExist(after: error).isRefusalOfTheOrder, "\(error)")
        }
        let others: [CardsRelayError] = [
            .authInvalid, .noSession, .renewalAbandoned, .serviceUnavailable, .connectionFailed, .stillProcessing,
            .sessionStoreFailed, .rateLimited(retryAfter: 1), .codeInvalid(attemptsLeft: nil), .codeExpired,
            .tooManyAttempts, .orderNotFound, .endpointNotFound, .idempotencyConflict, .clientUnknown,
            .methodNotAllowed, .payloadTooLarge, .regionNotAllowed, .notAvailableOnNetwork,
            .unrecognised(code: "X", httpStatus: 422, inputs: []), .unexpectedResponse(httpStatus: 422),
        ]
        for error in others { XCTAssertFalse(error.isRefusalOfTheOrder, "\(error)") }
    }

    // MARK: - The order is sent only for the wallet and network it was prepared for

    func testAnotherActiveWalletSendsNothingAndLeavesNoOrder() async throws {
        try await signIn()
        let api = makeAPI()
        let otherWallet = CardsRelaySessionKey(walletId: Data(repeating: 0xB2, count: 32), network: .testnet)
        await assertThrows(.noSession) { _ = try await api.placeOrder(fixedRequest, expecting: otherWallet) }
        XCTAssertEqual(CardsRelayStubURLProtocol.requests.count, 0)
        XCTAssertFalse(recorder.lines.joined().contains("mayExist"))
    }

    func testAnotherActiveNetworkSendsNothingAndLeavesNoOrder() async throws {
        try await signIn()
        let api = makeAPI()
        let otherNetwork = CardsRelaySessionKey(walletId: wallet, network: .mainnet)
        await assertThrows(.noSession) { _ = try await api.placeOrder(fixedRequest, expecting: otherNetwork) }
        XCTAssertEqual(CardsRelayStubURLProtocol.requests.count, 0)
        XCTAssertFalse(recorder.lines.joined().contains("mayExist"))
    }

    func testConnectionFailureAfterInProgressIsWrapped() async throws {
        try await assertMayExist([answer(409, Fixtures.errorRequestInProgress), .failure(.notConnectedToInternet)],
                                 after: .connectionFailed, fragments: ["outcome=connectionFailed"])
    }

    func testUnreadable200AfterInProgressIsWrapped() async throws {
        try await assertMayExist([answer(409, Fixtures.errorRequestInProgress), answer(200, "{\"unexpected\": true}")],
                                 after: .unexpectedResponse(httpStatus: 200), fragments: ["outcome=unexpectedResponse"])
    }

    func testSessionRefusedAfterTheRenewalAfterInProgressIsWrapped() async throws {
        try await assertMayExist([answer(409, Fixtures.errorRequestInProgress), answer(401, Fixtures.errorAuthInvalid),
                                  answer(401, Fixtures.errorAuthInvalid)],
                                 after: .authInvalid, fragments: ["outcome=authInvalid"])
    }

    func testRefusalOnTheFirstSendIsNotWrapped() async throws {
        try await signIn()
        stub([answer(403, Fixtures.errorOrderRefused)])
        let api = makeAPI()
        await assertThrows(.orderRefused) { _ = try await api.placeOrder(fixedRequest, expecting: activeSession) }
        XCTAssertFalse(recorder.lines.joined().contains("mayExist"), "no in-progress answer was seen")
    }

    // MARK: - A send whose outcome is unknown leaves an order that may exist, on the first send too (AC-16)

    func testConnectionFailureOnTheFirstSendIsWrapped() async throws {
        try await assertMayExist([.failure(.notConnectedToInternet)], after: .connectionFailed,
                                 fragments: ["outcome=connectionFailed"])
        XCTAssertEqual(sends.count, 1)
    }

    func testUnreadable200OnTheFirstSendIsWrapped() async throws {
        try await assertMayExist([answer(200, "{\"unexpected\": true}")],
                                 after: .unexpectedResponse(httpStatus: 200), fragments: ["outcome=unexpectedResponse"])
    }

    func testServiceUnavailableOnTheFirstSendIsWrapped() async throws {
        try await assertMayExist([answer(503, Fixtures.errorServiceUnavailable)], after: .serviceUnavailable,
                                 fragments: ["outcome=serviceUnavailable"])
    }

    func testServerErrorWithoutABodyOnTheFirstSendIsWrapped() async throws {
        try await assertMayExist([answer(502, "")], after: .unexpectedResponse(httpStatus: 502),
                                 fragments: ["outcome=unexpectedResponse"])
    }

    func testTimeoutAnswerWithoutABodyOnTheFirstSendIsWrapped() async throws {
        try await assertMayExist([answer(408, "")], after: .unexpectedResponse(httpStatus: 408),
                                 fragments: ["outcome=unexpectedResponse"])
    }

    func testUnknownCodeOnTheFirstSendIsWrapped() async throws {
        let body = Data(Fixtures.errorUnknownCode.utf8)
        guard case .error(let unknown) = CardsRelayError.decode(httpStatus: 400, body: body) else {
            return XCTFail("the unknown-code fixture does not read as an error")
        }
        try await assertMayExist([answer(400, Fixtures.errorUnknownCode)], after: unknown,
                                 fragments: ["outcome=unrecognised"])
    }

    func testConnectionFailureOfTheRepeatAfterARenewalIsWrapped() async throws {
        try await assertMayExist([answer(401, Fixtures.errorAuthInvalid), .failure(.networkConnectionLost)],
                                 after: .connectionFailed, fragments: ["outcome=connectionFailed"])
        XCTAssertEqual(CardsRelayStubURLProtocol.requests(forPath: "/refresh-token").count, 1)
    }

    func testInvalidAttemptKeyOrMerchantIdIsInvalidInputAndSendsNothing() async throws {
        try await signIn()
        let api = makeAPI()
        let longKey = String(repeating: "k", count: 256)
        for key in ["", "has space", "k\r\nX-Injected: 1", "ключ", longKey] {
            let request = CardsRelayOrderRequest(merchantId: "4f1c-fixed",
                                                 amount: .denomination(CardsRelayAmount(text: "25")),
                                                 refundAddress: neverLoggedAddress, attemptKey: key)
            await assertThrows(.invalidInput(inputs: ["attemptKey"])) {
                _ = try await api.placeOrder(request, expecting: activeSession)
            }
        }
        let badMerchant = CardsRelayOrderRequest(merchantId: "../x\n",
                                                 amount: .denomination(CardsRelayAmount(text: "25")),
                                                 refundAddress: neverLoggedAddress, attemptKey: neverLoggedAttempt)
        await assertThrows(.invalidInput(inputs: ["merchantId"])) {
            _ = try await api.placeOrder(badMerchant, expecting: activeSession)
        }
        XCTAssertEqual(sends.count, 0)
        XCTAssertFalse(recorder.lines.joined().contains("mayExist"))
    }

    /// A refund goes back to this address: only a P2PKH or P2SH address of the call's network is sent (review T8).
    func testRefundAddressThatIsNotOfTheCallsNetworkIsInvalidInputAndSendsNothing() async throws {
        try await signIn()
        let api = makeAPI()
        let mainnetAddress = "Xrt6xwqYD4PQWbwwnJ9e2ejR1KX94b9EZe"
        let broken = String(neverLoggedAddress.dropLast()) + "x"
        for address in ["", "not-an-address", mainnetAddress, broken, neverLoggedAddress + " ", "0x1234"] {
            let request = CardsRelayOrderRequest(merchantId: "4f1c-fixed",
                                                 amount: .denomination(CardsRelayAmount(text: "25")),
                                                 refundAddress: address, attemptKey: neverLoggedAttempt)
            await assertThrows(.invalidInput(inputs: ["refundAddress"])) { _ = try await api.placeOrder(request, expecting: activeSession) }
        }
        let allBad = CardsRelayOrderRequest(merchantId: "../x\n", amount: .denomination(CardsRelayAmount(text: "25")),
                                            refundAddress: mainnetAddress, attemptKey: "")
        await assertThrows(.invalidInput(inputs: ["merchantId", "refundAddress", "attemptKey"])) {
            _ = try await api.placeOrder(allBad, expecting: activeSession)
        }
        XCTAssertEqual(sends.count, 0)
        XCTAssertFalse(recorder.lines.joined().contains(mainnetAddress), "the refused address reached the log")
    }

    /// The card's amount must read as a plain positive decimal; it is named by the body field it goes in (review R7).
    func testAnAmountThatIsNotAPositiveDecimalIsInvalidInputAndSendsNothing() async throws {
        try await signIn()
        let api = makeAPI()
        for text in ["", "0", "0.00", "-5", "abc", "25junk", "1e3", String(repeating: "9", count: 31)] {
            let amount = CardsRelayAmount(text: text)
            for (orderAmount, input) in [(CardsRelayOrderAmount.denomination(amount), "denomination"),
                                         (.range(amount), "fiatAmount")] {
                let request = CardsRelayOrderRequest(merchantId: "4f1c-fixed", amount: orderAmount,
                                                     refundAddress: neverLoggedAddress, attemptKey: neverLoggedAttempt)
                await assertThrows(.invalidInput(inputs: [input])) { _ = try await api.placeOrder(request, expecting: activeSession) }
            }
        }
        XCTAssertEqual(sends.count, 0)
    }

    func testRefundAddressIsCheckedAgainstEachNetwork() {
        let testnet = neverLoggedAddress
        let mainnet = "Xrt6xwqYD4PQWbwwnJ9e2ejR1KX94b9EZe"
        XCTAssertTrue(CardsRelayAPI.isRefundAddress(testnet, on: .testnet))
        XCTAssertTrue(CardsRelayAPI.isRefundAddress(testnet, on: .devnet))
        XCTAssertFalse(CardsRelayAPI.isRefundAddress(testnet, on: .mainnet))
        XCTAssertTrue(CardsRelayAPI.isRefundAddress(mainnet, on: .mainnet))
        XCTAssertFalse(CardsRelayAPI.isRefundAddress(mainnet, on: .testnet))
    }

    func testFailureBeforeAnySendIsNotWrapped() async throws {
        let api = makeAPI()
        await assertThrows(.noSession) { _ = try await api.placeOrder(fixedRequest, expecting: activeSession) }
        XCTAssertEqual(sends.count, 0)
        XCTAssertFalse(recorder.lines.joined().contains("mayExist"), "nothing was sent")
    }

    func testEveryErrorIsClassedForAnUnknownOrderOutcome() {
        let unknown: [CardsRelayError] = [.connectionFailed, .serviceUnavailable, .stillProcessing,
                                          .unexpectedResponse(httpStatus: 200), .idempotencyConflict,
                                          .unrecognised(code: "X", httpStatus: 400, inputs: [])]
        for error in unknown { XCTAssertTrue(CardsRelayAPI.leavesOrderUnknown(error), "\(error)") }
        let known: [CardsRelayError] = [.noSession, .authInvalid, .renewalAbandoned, .sessionStoreFailed,
                                        .rateLimited(retryAfter: 1), .orderRefused, .invalidInput(inputs: []),
                                        .notAvailableOnNetwork, .orderMayExist(after: .connectionFailed),
                                        .unexpectedResponse(httpStatus: 401),
                                        .unrecognised(code: "X", httpStatus: 401, inputs: []),
                                        .unexpectedResponse(httpStatus: 429),
                                        .unrecognised(code: "X", httpStatus: 429, inputs: [], retryAfter: 5)]
        for error in known { XCTAssertFalse(CardsRelayAPI.leavesOrderUnknown(error), "\(error)") }
    }

    func testInProgressWaitIsClampedToOneToTenSeconds() async throws {
        for retryAfter in [-1, 0, 86400, 99_999_999_999] {
            CardsRelayStubURLProtocol.reset()
            store = InMemoryCardsRelaySessionStore()
            recorder = LogRecorder()
            waits = WaitRecorder()
            try await signIn()
            stub([answer(409, inProgressBody(retryAfter: retryAfter)), answer(200, Fixtures.createdOrder)])

            let order = try await makeAPI().placeOrder(fixedRequest, expecting: activeSession)

            XCTAssertEqual(order.status, .unpaid, "retryAfter \(retryAfter)")
            XCTAssertEqual(waits.seconds.count, 1, "retryAfter \(retryAfter)")
            for seconds in waits.seconds {
                XCTAssertTrue((1 ... 10).contains(seconds), "retryAfter \(retryAfter) asked \(seconds) s")
            }
        }
    }

    func testCancellingDuringTheInProgressWaitSendsNothingMoreAndTheOrderMayExist() async throws {
        try await signIn()
        stub([answer(409, Fixtures.errorRequestInProgress), answer(200, Fixtures.createdOrder)])
        let waits = self.waits
        let api = makeAPI(sleep: { seconds in
            waits.append(seconds)
            try? await Task.sleep(nanoseconds: 60 * 1_000_000_000) // returns early when cancelled
        })
        let request = fixedRequest
        let session = activeSession

        let task = Task { try await api.placeOrder(request, expecting: session) }
        for _ in 0 ..< 500 where waits.seconds.isEmpty {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(waits.seconds.count, 1, "the call reached its wait")
        task.cancel()

        do {
            _ = try await task.value
            XCTFail("expected orderMayExist, the call returned")
        } catch {
            XCTAssertEqual(error as? CardsRelayError, .orderMayExist(after: .stillProcessing), "got \(error)")
        }
        XCTAssertEqual(sends.count, 1, "no send after the cancellation")
        assertOneLine(["call=placeOrder", "outcome=stillProcessing", "mayExist=true"])
    }

    // The two default-sleep tests trap in the unfixed code and take the test process down; keep them last.

    func testZDefaultSleepWithANegativeValueDoesNotTrap() async {
        let api = makeAPIWithDefaultSleep()
        let task = Task { await api.sleep(-1) }
        task.cancel()
        await task.value
    }

    func testZZDefaultSleepWithAHugeValueDoesNotTrap() async {
        let api = makeAPIWithDefaultSleep()
        let task = Task { await api.sleep(1e12) }
        task.cancel()
        await task.value
    }
}

/// The generation another call was handed inside the wait.
private final class GenerationBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Int?

    func set(_ generation: Int?) {
        lock.lock()
        defer { lock.unlock() }
        stored = generation
    }

    var value: Int? {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }
}

private struct FixedCallContext: CardsRelayCallContextSource {
    let context: CardsRelayCallContext

    init(_ context: CardsRelayCallContext) {
        self.context = context
    }

    func current() -> CardsRelayCallContext { context }
}
