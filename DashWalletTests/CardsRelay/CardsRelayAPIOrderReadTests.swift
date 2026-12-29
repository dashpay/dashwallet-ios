//
//  CardsRelayAPIOrderReadTests.swift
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

/// A call-context source the test can switch while a call is in flight; it counts its reads.
private final class SwitchableCallContext: CardsRelayCallContextSource, @unchecked Sendable {
    private let lock = NSLock()
    private var context: CardsRelayCallContext
    private var reads = 0

    init(_ context: CardsRelayCallContext) {
        self.context = context
    }

    func current() -> CardsRelayCallContext {
        lock.lock()
        defer { lock.unlock() }
        reads += 1
        return context
    }

    func switchTo(_ next: CardsRelayCallContext) {
        lock.lock()
        defer { lock.unlock() }
        context = next
    }

    var readCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return reads
    }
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

/// `order(id:)` and `order(paidByTransaction:)` through the stubbed transport: one request while the session is
/// valid, one renewal and one repeat after a refusal, the refusals of the contract's error table, and the
/// wallet and network the call started on for the whole call.
final class CardsRelayAPIOrderReadTests: XCTestCase {
    private typealias Fixtures = CardsRelayGuideFixtures

    private let wallet = Data(repeating: 0xA1, count: 32)
    private let otherWallet = Data(repeating: 0xB2, count: 32)
    private let orderId = "0b8f4a52-0000-4000-8000-000000000001"
    private let orderPath = "/gift-cards/0b8f4a52-0000-4000-8000-000000000001"
    private let listPath = "/gift-cards"
    private let txid = String(repeating: "ab12", count: 16)
    private let firstPair = CardsRelaySessionPair(accessToken: "test-access-1", refreshToken: "test-refresh-1")
    private let renewedBody = """
    {"accessToken": "test-access-2", "refreshToken": "test-refresh-2"}
    """

    private var store = FailingCardsRelaySessionStore()
    private var recorder = LogRecorder()

    override func setUp() {
        super.setUp()
        CardsRelayStubURLProtocol.reset()
        store = FailingCardsRelaySessionStore()
        recorder = LogRecorder()
    }

    override func tearDown() {
        CardsRelayStubURLProtocol.reset()
        super.tearDown()
    }

    // MARK: - Helpers

    private func key(_ walletId: Data? = nil, _ network: WalletEnvironment.NetworkKind = .testnet)
        -> CardsRelaySessionKey {
        CardsRelaySessionKey(walletId: walletId ?? wallet, network: network)
    }

    private func signIn(_ walletId: Data? = nil) async throws {
        try await store.save(firstPair, for: key(walletId))
    }

    private func makeAPI(context: CardsRelayCallContextSource? = nil) -> CardsRelayAPI {
        let transport = CardsRelayTransport(configuration: CardsRelayStubURLProtocol.makeConfiguration())
        let coordinators = CardsRelaySessionCoordinators(store: store, transport: transport)
        let recorder = self.recorder
        let source = context ?? SwitchableCallContext(CardsRelayCallContext(walletId: wallet, network: .testnet))
        return CardsRelayAPI(callContext: source, coordinators: coordinators, transport: transport,
                             log: { recorder.append($0) })
    }

    private func count(_ path: String) -> Int {
        CardsRelayStubURLProtocol.requests(forPath: path).count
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
        for hidden in ["test-access-1", "test-access-2", "test-refresh-1", Fixtures.errorMessageText] {
            XCTAssertFalse(text.contains(hidden), "the log line carries \(hidden)", file: file, line: line)
        }
    }

    // MARK: - One request while the session is valid

    func testOrderByIdSendsOneGetWithTheSessionBearer() async throws {
        try await signIn()
        CardsRelayStubURLProtocol.stub(path: orderPath, status: 200, body: Fixtures.paidOrderWithoutCards)

        let order = try await makeAPI().order(id: orderId)

        XCTAssertEqual(order.id, orderId)
        XCTAssertEqual(order.status, .paid)
        XCTAssertEqual(CardsRelayStubURLProtocol.requests.count, 1)
        let request = CardsRelayStubURLProtocol.requests.first
        XCTAssertEqual(request?.method, "GET")
        XCTAssertEqual(request?.path, orderPath)
        XCTAssertEqual(request?.header("Authorization"), "Bearer test-access-1")
        XCTAssertEqual(request?.url.host, "api-staging1.cardsrelay.com")
        assertOneLine(["call=order", "network=testnet", "outcome=success", "order=\(orderId)", "status=paid"])
    }

    func testOrderByIdWithUndecodableAnswerIsUnexpectedResponse200() async throws {
        try await signIn()
        CardsRelayStubURLProtocol.stub(path: orderPath, status: 200, body: "{\"unexpected\": true}")
        let api = makeAPI()
        await assertThrows(.unexpectedResponse(httpStatus: 200)) { _ = try await api.order(id: orderId) }
        XCTAssertEqual(CardsRelayStubURLProtocol.requests.count, 1)
        assertOneLine(["call=order", "outcome=unexpectedResponse"])
    }

    // MARK: - AC-05 one renewal, one repeat

    func testOrderByIdRefusedOnceRenewsAndRepeatsOnceWithTheNewToken() async throws {
        try await signIn()
        CardsRelayStubURLProtocol.stub(path: orderPath, answers: [
            .response(status: 401, body: Data(Fixtures.errorAuthInvalid.utf8)),
            .response(status: 200, body: Data(Fixtures.paidOrderWithoutCards.utf8))
        ])
        CardsRelayStubURLProtocol.stub(path: "/refresh-token", status: 200, body: renewedBody)

        let order = try await makeAPI().order(id: orderId)

        XCTAssertEqual(order.id, orderId)
        XCTAssertEqual(CardsRelayStubURLProtocol.requests.count, 3)
        XCTAssertEqual(CardsRelayStubURLProtocol.requests.map(\.path), [orderPath, "/refresh-token", orderPath])
        let reads = CardsRelayStubURLProtocol.requests(forPath: orderPath)
        XCTAssertEqual(reads.first?.header("Authorization"), "Bearer test-access-1")
        XCTAssertEqual(reads.last?.header("Authorization"), "Bearer test-access-2")
        let stored = try await store.load(key())
        XCTAssertEqual(stored?.pair, CardsRelaySessionPair(accessToken: "test-access-2",
                                                           refreshToken: "test-refresh-2"))
        assertOneLine(["call=order", "outcome=success"])
    }

    func testOrderByIdRefusedWithABodyless401RenewsAndRepeats() async throws {
        try await signIn()
        CardsRelayStubURLProtocol.stub(path: orderPath, answers: [
            .response(status: 401, body: Data()),
            .response(status: 200, body: Data(Fixtures.paidOrderWithoutCards.utf8))
        ])
        CardsRelayStubURLProtocol.stub(path: "/refresh-token", status: 200, body: renewedBody)

        let order = try await makeAPI().order(id: orderId)

        XCTAssertEqual(order.id, orderId)
        XCTAssertEqual(CardsRelayStubURLProtocol.requests.map(\.path), [orderPath, "/refresh-token", orderPath])
    }

    // MARK: - A refusal of a stale repeat never ends a newer session (T14, AC-09)

    func testStaleRepeatRefusedAfterAnotherCallRenewedAgainKeepsTheNewerSession() async throws {
        let otherOrderId = "0b8f4a52-0000-4000-8000-000000000002"
        let otherOrderPath = "/gift-cards/\(otherOrderId)"
        try await signIn()
        let renewedAgain = "{\"accessToken\": \"test-access-3\", \"refreshToken\": \"test-refresh-3\"}"
        let refused = CardsRelayStubURLProtocol.Answer.response(status: 401, body: Data(Fixtures.errorAuthInvalid.utf8))
        let paid = CardsRelayStubURLProtocol.Answer.response(status: 200,
                                                             body: Data(Fixtures.paidOrderWithoutCards.utf8))
        CardsRelayStubURLProtocol.stub(path: orderPath, answers: [refused, refused, paid])
        CardsRelayStubURLProtocol.stub(path: otherOrderPath, answers: [refused, paid])
        CardsRelayStubURLProtocol.stub(path: "/refresh-token", answers: [
            .response(status: 200, body: Data(renewedBody.utf8)),
            .response(status: 200, body: Data(renewedAgain.utf8))
        ])
        // One shared registry, as in the app: both calls renew through the same coordinator.
        let transport = CardsRelayTransport(configuration: CardsRelayStubURLProtocol.makeConfiguration())
        let coordinators = CardsRelaySessionCoordinators(store: store, transport: transport)
        let source = SwitchableCallContext(CardsRelayCallContext(walletId: wallet, network: .testnet))
        let first = CardsRelayAPI(callContext: source, coordinators: coordinators, transport: transport, log: { _ in })
        let second = CardsRelayAPI(callContext: source, coordinators: coordinators, transport: transport, log: { _ in })

        // Call 1: refused, renewed to the second pair, its repeat is sent and its answer held.
        CardsRelayStubURLProtocol.hold(path: orderPath, requestNumber: 2)
        let orderId = self.orderId
        let held = Task { try await first.order(id: orderId) }
        let deadline = Date().addingTimeInterval(5)
        while count(orderPath) < 2, Date() < deadline { try await Task.sleep(nanoseconds: 1_000_000) }
        XCTAssertEqual(count(orderPath), 2, "the repeat of the first call was not sent")

        // Call 2 renews again while call 1 waits for its answer. On a failure the held call is released and
        // joined before the test ends.
        do {
            _ = try await second.order(id: otherOrderId)
        } catch {
            CardsRelayStubURLProtocol.release(path: orderPath)
            _ = await held.result
            throw error
        }
        XCTAssertEqual(CardsRelayStubURLProtocol.requests(forPath: "/refresh-token").count, 2)

        // The held repeat is refused: call 1 fails, the newer session stays.
        CardsRelayStubURLProtocol.release(path: orderPath)
        await assertThrows(.authInvalid) { _ = try await held.value }

        let next = try await second.order(id: orderId)
        XCTAssertEqual(next.id, orderId)
        let reads = CardsRelayStubURLProtocol.requests(forPath: orderPath)
        XCTAssertEqual(reads.last?.header("Authorization"), "Bearer test-access-3")
        let stored = try await store.load(key())
        XCTAssertEqual(stored?.pair, CardsRelaySessionPair(accessToken: "test-access-3",
                                                           refreshToken: "test-refresh-3"))
    }

    // MARK: - T35 a call stays on the sign-in it first sent (AC-25)

    func testReadRefusedThenRenewalOvertakenBySignInAgainSendsNoRepeatUnderTheNewSignIn() async throws {
        try await signIn()
        CardsRelayStubURLProtocol.stub(path: orderPath, answers: [
            .response(status: 401, body: Data(Fixtures.errorAuthInvalid.utf8)),
            .response(status: 200, body: Data(Fixtures.paidOrderWithoutCards.utf8))
        ])
        CardsRelayStubURLProtocol.stub(path: "/refresh-token", status: 200, body: renewedBody)
        CardsRelayStubURLProtocol.hold(path: "/refresh-token", requestNumber: 1)
        let transport = CardsRelayTransport(configuration: CardsRelayStubURLProtocol.makeConfiguration())
        let coordinators = CardsRelaySessionCoordinators(store: store, transport: transport)
        let coordinator = coordinators.coordinator(for: .testnet)
        let source = SwitchableCallContext(CardsRelayCallContext(walletId: wallet, network: .testnet))
        let api = CardsRelayAPI(callContext: source, coordinators: coordinators, transport: transport, log: { _ in })
        let orderId = self.orderId
        let wallet = self.wallet

        let call = Task { try await api.order(id: orderId) }
        let deadline = Date().addingTimeInterval(5)
        while count("/refresh-token") < 1, Date() < deadline { try await Task.sleep(nanoseconds: 1_000_000) }
        XCTAssertEqual(count("/refresh-token"), 1, "the renewal was not sent")
        let newPair = CardsRelaySessionPair(accessToken: "test-access-9", refreshToken: "test-refresh-9")
        _ = await coordinator.adopt(newPair, for: wallet)
        CardsRelayStubURLProtocol.release(path: "/refresh-token")

        await assertThrows(.authInvalid) { _ = try await call.value }

        let reads = CardsRelayStubURLProtocol.requests(forPath: orderPath)
        XCTAssertEqual(reads.map { $0.header("Authorization") }, ["Bearer test-access-1"],
                       "a repeat was sent under the new sign-in")
        XCTAssertEqual(count("/refresh-token"), 1, "the new session was renewed")
        let stored = try await store.load(key())
        XCTAssertEqual(stored?.pair, newPair, "the new session's record changed")
        let held = try await coordinator.credential(for: wallet)
        XCTAssertEqual(held.accessToken, "test-access-9", "the new session was replaced or ended")
    }

    func testOrderByIdWithAFailingStoreReadIsSessionStoreFailedWithoutAnyRequest() async throws {
        try await signIn()
        await store.setFailing(.load, true)
        let api = makeAPI()

        await assertThrows(.sessionStoreFailed) { _ = try await api.order(id: orderId) }

        XCTAssertTrue(CardsRelayStubURLProtocol.requests.isEmpty)
        assertOneLine(["call=order", "outcome=sessionStoreFailed"])
    }

    func testOrderByIdUsesTheRenewedPairEvenWhenTheSaveFails() async throws {
        try await signIn()
        await store.setFailing(.save, true)
        CardsRelayStubURLProtocol.stub(path: orderPath, answers: [
            .response(status: 401, body: Data(Fixtures.errorAuthInvalid.utf8)),
            .response(status: 200, body: Data(Fixtures.paidOrderWithoutCards.utf8))
        ])
        CardsRelayStubURLProtocol.stub(path: "/refresh-token", status: 200, body: renewedBody)

        let order = try await makeAPI().order(id: orderId)

        XCTAssertEqual(order.id, orderId)
        let reads = CardsRelayStubURLProtocol.requests(forPath: orderPath)
        XCTAssertEqual(reads.last?.header("Authorization"), "Bearer test-access-2")
        XCTAssertEqual(count("/refresh-token"), 1)
    }

    func testOrderByIdRepeatRefusedAgainEndsTheSessionWithoutASecondRenewal() async throws {
        try await signIn()
        CardsRelayStubURLProtocol.stub(path: orderPath, status: 401, body: Fixtures.errorAuthInvalid)
        CardsRelayStubURLProtocol.stub(path: "/refresh-token", status: 200, body: renewedBody)
        let api = makeAPI()

        await assertThrows(.authInvalid) { _ = try await api.order(id: orderId) }

        XCTAssertEqual(count(orderPath), 2)
        XCTAssertEqual(count("/refresh-token"), 1)
        let stored = try await store.load(key())
        XCTAssertNil(stored, "the session is ended")
        assertOneLine(["call=order", "outcome=authInvalid", "kind=signInAgain"])

        let requestsBefore = CardsRelayStubURLProtocol.requests.count
        await assertThrows(.noSession) { _ = try await api.order(id: orderId) }
        XCTAssertEqual(CardsRelayStubURLProtocol.requests.count, requestsBefore, "no further request or renewal")
    }

    func testOrderByTransactionRefusedOnceRenewsAndRepeatsOnce() async throws {
        try await signIn()
        CardsRelayStubURLProtocol.stub(path: listPath, answers: [
            .response(status: 401, body: Data(Fixtures.errorAuthInvalid.utf8)),
            .response(status: 200, body: Data(Fixtures.paidOrderWithoutCards.utf8))
        ])
        CardsRelayStubURLProtocol.stub(path: "/refresh-token", status: 200, body: renewedBody)

        let order = try await makeAPI().order(paidByTransaction: txid)

        XCTAssertEqual(order.id, orderId)
        XCTAssertEqual(CardsRelayStubURLProtocol.requests.map(\.path), [listPath, "/refresh-token", listPath])
        let reads = CardsRelayStubURLProtocol.requests(forPath: listPath)
        XCTAssertEqual(reads.last?.header("Authorization"), "Bearer test-access-2")
        XCTAssertEqual(reads.last?.queryItems, [URLQueryItem(name: "txid", value: txid)])
    }

    // MARK: - AC-08 temporary failures leave the session

    func testOrderByIdServiceUnavailableKeepsTheSessionAndDoesNotRepeat() async throws {
        try await signIn()
        CardsRelayStubURLProtocol.stub(path: orderPath, status: 503, body: Fixtures.errorServiceUnavailable)
        let api = makeAPI()

        await assertThrows(.serviceUnavailable) { _ = try await api.order(id: orderId) }

        XCTAssertEqual(CardsRelayStubURLProtocol.requests.count, 1)
        let stored = try await store.load(key())
        XCTAssertEqual(stored, CardsRelayStoredSession(pair: firstPair, renewalStarted: false))
        assertOneLine(["call=order", "outcome=serviceUnavailable", "kind=temporary"])
    }

    func testOrderByIdConnectionFailureKeepsTheSessionAndDoesNotRepeat() async throws {
        try await signIn()
        CardsRelayStubURLProtocol.stub(path: orderPath, answer: .failure(.timedOut))
        let api = makeAPI()

        await assertThrows(.connectionFailed) { _ = try await api.order(id: orderId) }

        XCTAssertEqual(CardsRelayStubURLProtocol.requests.count, 1)
        let stored = try await store.load(key())
        XCTAssertEqual(stored, CardsRelayStoredSession(pair: firstPair, renewalStarted: false))
    }

    func testOrderByTransactionServiceUnavailableKeepsTheSessionAndDoesNotRepeat() async throws {
        try await signIn()
        CardsRelayStubURLProtocol.stub(path: listPath, status: 503, body: Fixtures.errorServiceUnavailable)
        let api = makeAPI()

        await assertThrows(.serviceUnavailable) { _ = try await api.order(paidByTransaction: txid) }

        XCTAssertEqual(CardsRelayStubURLProtocol.requests.count, 1)
        let stored = try await store.load(key())
        XCTAssertEqual(stored, CardsRelayStoredSession(pair: firstPair, renewalStarted: false))
    }

    // MARK: - AC-10 no session

    func testOrderByIdWithoutSessionIsNoSessionAndSendsNothing() async {
        let api = makeAPI()
        await assertThrows(.noSession) { _ = try await api.order(id: orderId) }
        XCTAssertEqual(CardsRelayStubURLProtocol.requests.count, 0)
        assertOneLine(["call=order", "outcome=noSession", "kind=signInAgain"])
    }

    func testOrderByIdWithoutActiveWalletIsNoSessionAndSendsNothing() async throws {
        try await signIn()
        let api = makeAPI(context: SwitchableCallContext(CardsRelayCallContext(walletId: nil, network: .testnet)))
        await assertThrows(.noSession) { _ = try await api.order(id: orderId) }
        XCTAssertEqual(CardsRelayStubURLProtocol.requests.count, 0)
    }

    func testOrderByTransactionWithoutSessionIsNoSessionAndSendsNothing() async {
        let api = makeAPI()
        await assertThrows(.noSession) { _ = try await api.order(paidByTransaction: txid) }
        XCTAssertEqual(CardsRelayStubURLProtocol.requests.count, 0)
    }

    func testOrderByTransactionWithoutActiveWalletIsNoSessionAndSendsNothing() async throws {
        try await signIn()
        let api = makeAPI(context: SwitchableCallContext(CardsRelayCallContext(walletId: nil, network: .testnet)))
        await assertThrows(.noSession) { _ = try await api.order(paidByTransaction: txid) }
        XCTAssertEqual(CardsRelayStubURLProtocol.requests.count, 0)
    }

    // MARK: - AC-20 order not found

    func testOrderByIdNotFoundIsOrderNotFound() async throws {
        try await signIn()
        CardsRelayStubURLProtocol.stub(path: orderPath, status: 404, body: Fixtures.errorOrderNotFound)
        let api = makeAPI()

        await assertThrows(.orderNotFound) { _ = try await api.order(id: orderId) }

        XCTAssertEqual(CardsRelayStubURLProtocol.requests.count, 1)
        let stored = try await store.load(key())
        XCTAssertEqual(stored, CardsRelayStoredSession(pair: firstPair, renewalStarted: false))
        assertOneLine(["call=order", "outcome=orderNotFound", "code=ORDER_NOT_FOUND"])
    }

    func testMissingOrderAndAnotherAccountsOrderGiveTheSameResult() async throws {
        try await signIn()
        var results: [CardsRelayError?] = []
        for body in [Fixtures.errorOrderNotFound, Fixtures.errorOrderNotFoundOfAnotherAccount] {
            CardsRelayStubURLProtocol.stub(path: orderPath, status: 404, body: body)
            let api = makeAPI()
            do {
                _ = try await api.order(id: orderId)
                XCTFail("expected orderNotFound")
            } catch {
                results.append(error as? CardsRelayError)
            }
        }

        XCTAssertEqual(results, [.orderNotFound, .orderNotFound])
        XCTAssertEqual(CardsRelayStubURLProtocol.requests.count, 2)
        let stored = try await store.load(key())
        XCTAssertEqual(stored, CardsRelayStoredSession(pair: firstPair, renewalStarted: false))
    }

    // MARK: - T16 log lines (AC-26): the requested id, code and message length, only checked values

    func testOrderByIdNotFoundLineNamesTheRequestedIdTheCodeAndTheMessageLength() async throws {
        try await signIn()
        CardsRelayStubURLProtocol.stub(path: orderPath, status: 404, body: Fixtures.errorOrderNotFound)
        let api = makeAPI()

        await assertThrows(.orderNotFound) { _ = try await api.order(id: orderId) }

        assertOneLine(["call=order", "outcome=orderNotFound", "code=ORDER_NOT_FOUND",
                       "messageLength=\(Fixtures.errorMessageText.count)", orderId])
    }

    func testServerOrderIdWithANewlineOrFiveHundredCharactersIsLoggedAsPlaceholder() async throws {
        try await signIn()
        for hostile in ["bad\\nid", String(repeating: "a", count: 500)] {
            recorder = LogRecorder()
            let api = makeAPI()
            let body = Fixtures.paidOrderWithoutCards.replacingOccurrences(of: orderId, with: hostile)
            CardsRelayStubURLProtocol.stub(path: orderPath, status: 200, body: body)

            _ = try? await api.order(id: orderId)

            let lines = recorder.lines
            XCTAssertEqual(lines.count, 1, "one log line per call")
            let text = lines.first ?? ""
            XCTAssertTrue(text.contains("outcome=success"), text)
            XCTAssertTrue(text.contains("order=<unreadable>"), text)
            XCTAssertFalse(text.contains("\n"), "the line spans several lines: \(text)")
            XCTAssertFalse(text.contains("aaaaaaaaaa"), text)
        }
    }

    func testServerErrorCodeWithANewlineOrFiveHundredCharactersIsLoggedAsPlaceholder() async throws {
        try await signIn()
        for hostile in ["BAD\\nCODE", String(repeating: "X", count: 500)] {
            recorder = LogRecorder()
            let api = makeAPI()
            CardsRelayStubURLProtocol.stub(path: orderPath, status: 404,
                                           body: "{\"code\": \"\(hostile)\", \"message\": \"text\"}")

            _ = try? await api.order(id: orderId)

            let lines = recorder.lines
            XCTAssertEqual(lines.count, 1, "one log line per call")
            let text = lines.first ?? ""
            XCTAssertTrue(text.contains("code=<unreadable>"), text)
            XCTAssertFalse(text.contains("\n"), "the line spans several lines: \(text)")
            XCTAssertFalse(text.contains("XXXXXXXXXX"), text)
            XCTAssertFalse(text.contains("BAD"), text)
        }
    }

    func testOrderByTransactionWithAWrongValueNeverPutsItInTheLine() async throws {
        let wrong = [
            "yXrefundAddressFixture00000000000000000",
            "dash:yXpaymentAddressFixture0000000000?amount=1.5",
            "reader@example.invalid",
            "line\nbreak" + String(repeating: "a", count: 60)
        ]
        for value in wrong {
            recorder = LogRecorder()
            let api = makeAPI()

            await assertThrows(.invalidInput(inputs: ["txid"])) { _ = try await api.order(paidByTransaction: value) }

            let lines = recorder.lines
            XCTAssertEqual(lines.count, 1, "one log line per call")
            let text = lines.first ?? ""
            XCTAssertTrue(text.contains("outcome=invalidInput"), text)
            XCTAssertFalse(text.contains("paymentTx="), "an unchecked value is in the line: \(text)")
            XCTAssertFalse(text.contains(value), text)
            XCTAssertFalse(text.contains("reader@example"), text)
            XCTAssertFalse(text.contains("yXrefundAddress"), text)
            XCTAssertFalse(text.contains("dash:"), text)
            XCTAssertFalse(text.contains("\n"), text)
        }
    }

    func testOrderByTransactionWithACheckedValueNamesItInTheLine() async throws {
        try await signIn()
        CardsRelayStubURLProtocol.stub(path: listPath, status: 404, body: Fixtures.errorOrderNotFound)
        let api = makeAPI()

        await assertThrows(.orderNotFound) { _ = try await api.order(paidByTransaction: txid) }

        assertOneLine(["call=orderByTransaction", "outcome=orderNotFound", "paymentTx=\(txid)"])
    }

    // MARK: - AC-21 read by paying transaction

    func testOrderByTransactionReturnsTheOrderWithOneGetAndTheTxidQuery() async throws {
        try await signIn()
        CardsRelayStubURLProtocol.stub(path: listPath, status: 200, body: Fixtures.paidOrderWithoutCards)

        let order = try await makeAPI().order(paidByTransaction: txid)

        XCTAssertEqual(order.id, orderId)
        XCTAssertEqual(CardsRelayStubURLProtocol.requests.count, 1)
        let request = CardsRelayStubURLProtocol.requests.first
        XCTAssertEqual(request?.method, "GET")
        XCTAssertEqual(request?.path, listPath)
        XCTAssertEqual(request?.queryItems, [URLQueryItem(name: "txid", value: txid)])
        XCTAssertEqual(request?.header("Authorization"), "Bearer test-access-1")
        assertOneLine(["call=orderByTransaction", "outcome=success", "paymentTx=\(txid)", "order=\(orderId)"])
    }

    func testOrderByTransactionReturnsTheSameOrderAsReadById() async throws {
        try await signIn()
        CardsRelayStubURLProtocol.stub(path: listPath, status: 200, body: Fixtures.paidOrderWithoutCards)
        CardsRelayStubURLProtocol.stub(path: orderPath, status: 200, body: Fixtures.paidOrderWithoutCards)
        let api = makeAPI()

        let byTransaction = try await api.order(paidByTransaction: txid)
        let byId = try await api.order(id: orderId)

        XCTAssertEqual(byTransaction, byId)
    }

    func testOrderByTransactionAcceptsUpperCaseHex() async throws {
        try await signIn()
        let upper = txid.uppercased()
        CardsRelayStubURLProtocol.stub(path: listPath, status: 200, body: Fixtures.paidOrderWithoutCards)

        _ = try await makeAPI().order(paidByTransaction: upper)

        XCTAssertEqual(CardsRelayStubURLProtocol.requests.count, 1)
        XCTAssertEqual(CardsRelayStubURLProtocol.requests.first?.queryItems, [URLQueryItem(name: "txid", value: upper)])
    }

    func testOrderByTransactionNotRecordedYetIsOrderNotFoundAndMayBeRetried() async throws {
        try await signIn()
        CardsRelayStubURLProtocol.stub(path: listPath, answers: [
            .response(status: 404, body: Data(Fixtures.errorOrderNotFound.utf8)),
            .response(status: 200, body: Data(Fixtures.paidOrderWithoutCards.utf8))
        ])
        let api = makeAPI()

        await assertThrows(.orderNotFound) { _ = try await api.order(paidByTransaction: txid) }
        let order = try await api.order(paidByTransaction: txid)

        XCTAssertEqual(order.id, orderId)
        XCTAssertEqual(count(listPath), 2)
    }

    func testOrderByTransactionRejectsMalformedTxidBeforeTheSessionAndSendsNothing() async throws {
        let malformed = [
            String(txid.dropLast()),
            txid + "a",
            String(txid.dropLast()) + "g",
            "",
            " " + String(txid.dropLast())
        ]
        let api = makeAPI()
        for bad in malformed {
            // No session is stored: the input check comes first, so the error is not noSession.
            await assertThrows(.invalidInput(inputs: ["txid"])) { _ = try await api.order(paidByTransaction: bad) }
        }
        XCTAssertEqual(CardsRelayStubURLProtocol.requests.count, 0)
        XCTAssertEqual(recorder.lines.count, malformed.count, "one log line per call")
        let expected = ["call=orderByTransaction", "outcome=invalidInput", "inputs=txid"]
        for line in recorder.lines {
            for fragment in expected {
                XCTAssertTrue(line.contains(fragment), "\(fragment) missing in: \(line)")
            }
        }
    }

    func testOrderByTransactionMalformedTxidWithSessionSendsNothing() async throws {
        try await signIn()
        let api = makeAPI()
        await assertThrows(.invalidInput(inputs: ["txid"])) {
            _ = try await api.order(paidByTransaction: String(txid.dropLast()))
        }
        XCTAssertEqual(CardsRelayStubURLProtocol.requests.count, 0)
    }

    // MARK: - T39 id allow-list (AC-13, AC-20, AC-24)

    private let badIds = ["", "a/b", "..", "a b", "é", String(repeating: "o", count: 129)]

    func testOrderIdOutsideTheAllowListIsRefusedBeforeTheSessionWithoutARequestOrTheIdInTheLine() async {
        let api = makeAPI() // no session is stored: the input check comes first, so the error is not noSession
        for bad in badIds {
            await assertThrows(.invalidInput(inputs: ["id"])) { _ = try await api.order(id: bad) }
        }
        XCTAssertEqual(CardsRelayStubURLProtocol.requests.count, 0)
        XCTAssertEqual(recorder.lines.count, badIds.count, "one log line per call")
        for (line, bad) in zip(recorder.lines, badIds) {
            let tokens = line.split(separator: " ").map(String.init)
            XCTAssertTrue(tokens.contains("call=order"), line)
            XCTAssertTrue(tokens.contains("outcome=invalidInput"), line)
            XCTAssertTrue(tokens.contains("inputs=id"), line)
            XCTAssertFalse(tokens.contains("order=\(bad)"), "the line carries the bad id: \(line)")
            XCTAssertFalse(bad.count > 1 && line.contains(bad), "the line carries the bad id: \(line)")
        }
    }

    func testOrderIdOutsideTheAllowListWithSessionSendsNothing() async throws {
        try await signIn()
        let api = makeAPI()
        for bad in badIds {
            await assertThrows(.invalidInput(inputs: ["id"])) { _ = try await api.order(id: bad) }
        }
        XCTAssertEqual(CardsRelayStubURLProtocol.requests.count, 0)
    }

    func testOrderIdOf128AllowedCharactersIsSent() async throws {
        try await signIn()
        let id = String(repeating: "aB3-_", count: 25) + "xyz"
        XCTAssertEqual(id.count, 128)
        CardsRelayStubURLProtocol.stub(path: "/gift-cards/\(id)", status: 200, body: Fixtures.paidOrderWithoutCards)
        _ = try await makeAPI().order(id: id)
        XCTAssertEqual(CardsRelayStubURLProtocol.requests.map(\.path), ["/gift-cards/\(id)"])
    }

    func testOrderBadIdOnMainnetIsNotAvailableOnNetwork() async {
        let source = SwitchableCallContext(CardsRelayCallContext(walletId: wallet, network: .mainnet))
        let api = makeAPI(context: source)
        await assertThrows(.notAvailableOnNetwork) { _ = try await api.order(id: "a/b") }
        XCTAssertEqual(CardsRelayStubURLProtocol.requests.count, 0)
    }

    // MARK: - AC-25 the call starts on one wallet and one network

    func testContextIsReadOnceAndWalletSwitchMidCallDoesNotChangeRenewalRepeatOrStoreKey() async throws {
        try await signIn()
        try await signIn(otherWallet)
        let source = SwitchableCallContext(CardsRelayCallContext(walletId: wallet, network: .testnet))
        CardsRelayStubURLProtocol.stub(path: orderPath, answers: [
            .response(status: 401, body: Data(Fixtures.errorAuthInvalid.utf8)),
            .response(status: 200, body: Data(Fixtures.paidOrderWithoutCards.utf8))
        ])
        CardsRelayStubURLProtocol.stub(path: "/refresh-token", status: 200, body: renewedBody)
        CardsRelayStubURLProtocol.onRequest(path: orderPath) { _ in
            source.switchTo(CardsRelayCallContext(walletId: self.otherWallet, network: .testnet))
        }

        let order = try await makeAPI(context: source).order(id: orderId)

        XCTAssertEqual(order.id, orderId)
        XCTAssertEqual(source.readCount, 1)
        let refresh = CardsRelayStubURLProtocol.requests(forPath: "/refresh-token")
        XCTAssertEqual(refresh.count, 1)
        let body = refresh.first?.body.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: String] }
        XCTAssertEqual(body, ["refreshToken": "test-refresh-1"])
        XCTAssertEqual(CardsRelayStubURLProtocol.requests(forPath: orderPath).last?.header("Authorization"),
                       "Bearer test-access-2")
        let renewed = try await store.load(key(wallet))
        XCTAssertEqual(renewed?.pair.accessToken, "test-access-2")
        let untouched = try await store.load(key(otherWallet))
        XCTAssertEqual(untouched, CardsRelayStoredSession(pair: firstPair, renewalStarted: false))
    }

    func testAReadForAnotherWalletOrNetworkThanExpectedSendsNothing() async throws {
        try await signIn()
        try await signIn(otherWallet)
        let api = makeAPI(context: SwitchableCallContext(
            CardsRelayCallContext(walletId: otherWallet, network: .testnet)))

        for expected in [key(wallet), key(otherWallet, .mainnet)] {
            await assertThrows(.noSession) { _ = try await api.order(id: orderId, expecting: expected) }
            await assertThrows(.noSession) {
                _ = try await api.order(paidByTransaction: txid, expecting: expected)
            }
        }
        XCTAssertEqual(CardsRelayStubURLProtocol.requests.count, 0)
    }

    func testAReadForAnotherWalletAfterItsRenewalIsNotRepeated() async throws {
        try await signIn()
        try await signIn(otherWallet)
        let source = SwitchableCallContext(CardsRelayCallContext(walletId: wallet, network: .testnet))
        CardsRelayStubURLProtocol.stub(path: orderPath, answers: [
            .response(status: 401, body: Data(Fixtures.errorAuthInvalid.utf8)),
            .response(status: 200, body: Data(Fixtures.paidOrderWithoutCards.utf8))
        ])
        CardsRelayStubURLProtocol.stub(path: "/refresh-token", status: 200, body: renewedBody)
        CardsRelayStubURLProtocol.onRequest(path: orderPath) { _ in
            source.switchTo(CardsRelayCallContext(walletId: self.otherWallet, network: .testnet))
        }
        let api = makeAPI(context: source)

        await assertThrows(.noSession) { _ = try await api.order(id: orderId, expecting: key(wallet)) }

        XCTAssertEqual(count(orderPath), 1, "the repeat after the renewal was not sent")
    }

    func testAStoppedReadSendsNothing() async throws {
        try await signIn()
        CardsRelayStubURLProtocol.stub(path: orderPath, status: 200, body: Fixtures.paidOrderWithoutCards)
        let api = makeAPI()
        let call = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await api.order(id: orderId, expecting: key(wallet))
        }

        let result = await call.result

        XCTAssertThrowsError(try result.get())
        XCTAssertEqual(count(orderPath), 0)
    }

    func testNetworkSwitchMidCallKeepsTheServerCoordinatorAndStoreKeyOfTheStart() async throws {
        try await signIn()
        let source = SwitchableCallContext(CardsRelayCallContext(walletId: wallet, network: .testnet))
        CardsRelayStubURLProtocol.stub(path: orderPath, answers: [
            .response(status: 401, body: Data(Fixtures.errorAuthInvalid.utf8)),
            .response(status: 200, body: Data(Fixtures.paidOrderWithoutCards.utf8))
        ])
        CardsRelayStubURLProtocol.stub(path: "/refresh-token", status: 200, body: renewedBody)
        CardsRelayStubURLProtocol.onRequest(path: orderPath) { _ in
            source.switchTo(CardsRelayCallContext(walletId: self.wallet, network: .mainnet))
        }

        let order = try await makeAPI(context: source).order(id: orderId)

        XCTAssertEqual(order.id, orderId)
        XCTAssertEqual(source.readCount, 1)
        XCTAssertEqual(CardsRelayStubURLProtocol.requests.map(\.path), [orderPath, "/refresh-token", orderPath])
        XCTAssertTrue(CardsRelayStubURLProtocol.requests.allSatisfy { $0.url.host == "api-staging1.cardsrelay.com" })
        let renewed = try await store.load(key(wallet, .testnet))
        XCTAssertEqual(renewed?.pair.accessToken, "test-access-2")
        let otherNetwork = try await store.load(key(wallet, .mainnet))
        XCTAssertNil(otherNetwork)
        assertOneLine(["call=order", "network=testnet", "outcome=success"])
    }

    func testWalletSwitchMidCallEndsTheStartingWalletsSessionWhenTheRepeatIsRefused() async throws {
        try await signIn()
        try await signIn(otherWallet)
        let source = SwitchableCallContext(CardsRelayCallContext(walletId: wallet, network: .testnet))
        CardsRelayStubURLProtocol.stub(path: orderPath, status: 401, body: Fixtures.errorAuthInvalid)
        CardsRelayStubURLProtocol.stub(path: "/refresh-token", status: 200, body: renewedBody)
        CardsRelayStubURLProtocol.onRequest(path: orderPath) { _ in
            source.switchTo(CardsRelayCallContext(walletId: self.otherWallet, network: .testnet))
        }
        let api = makeAPI(context: source)

        await assertThrows(.authInvalid) { _ = try await api.order(id: orderId) }

        let ended = try await store.load(key(wallet))
        XCTAssertNil(ended, "the starting wallet's session is the one ended")
        let kept = try await store.load(key(otherWallet))
        XCTAssertEqual(kept, CardsRelayStoredSession(pair: firstPair, renewalStarted: false))
    }

    func testOrderByTransactionWalletSwitchMidCallKeepsTheStartingWallet() async throws {
        try await signIn()
        let source = SwitchableCallContext(CardsRelayCallContext(walletId: wallet, network: .testnet))
        CardsRelayStubURLProtocol.stub(path: listPath, answers: [
            .response(status: 401, body: Data(Fixtures.errorAuthInvalid.utf8)),
            .response(status: 200, body: Data(Fixtures.paidOrderWithoutCards.utf8))
        ])
        CardsRelayStubURLProtocol.stub(path: "/refresh-token", status: 200, body: renewedBody)
        CardsRelayStubURLProtocol.onRequest(path: listPath) { _ in
            source.switchTo(CardsRelayCallContext(walletId: nil, network: .mainnet))
        }

        let order = try await makeAPI(context: source).order(paidByTransaction: txid)

        XCTAssertEqual(order.id, orderId)
        XCTAssertEqual(source.readCount, 1)
        let renewed = try await store.load(key(wallet))
        XCTAssertEqual(renewed?.pair.accessToken, "test-access-2")
    }

    // MARK: - The default sink reaches the exported log (AC-27)

    private struct DefaultSinkContext: CardsRelayCallContextSource {
        func current() -> CardsRelayCallContext {
            CardsRelayCallContext(walletId: Data(repeating: 0xA1, count: 32), network: .testnet)
        }
    }

    func testDefaultSinkWritesTheCallLineToTheExportedLogFiles() async throws {
        CardsRelayStubURLProtocol.reset()
        defer { CardsRelayStubURLProtocol.reset() }
        let marker = UUID().uuidString
        let store = InMemoryCardsRelaySessionStore()
        let wallet = Data(repeating: 0xA1, count: 32)
        try await store.save(CardsRelaySessionPair(accessToken: "test-access-1", refreshToken: "test-refresh-1"),
                             for: CardsRelaySessionKey(walletId: wallet, network: .testnet))
        CardsRelayStubURLProtocol.stub(path: "/gift-cards/\(marker)", status: 404,
                                       body: CardsRelayGuideFixtures.errorOrderNotFound)
        let transport = CardsRelayTransport(configuration: CardsRelayStubURLProtocol.makeConfiguration())
        let api = CardsRelayAPI(callContext: DefaultSinkContext(),
                                coordinators: CardsRelaySessionCoordinators(store: store, transport: transport),
                                transport: transport)

        _ = try? await api.order(id: marker)

        DDLog.flushLog()
        let files = DWLogger.sharedInstance().logFiles()
        let contents = try files.map { try String(contentsOf: $0, encoding: .utf8) }
        let line = contents.joined().split(separator: "\n").first { $0.contains(marker) }
        let text = try XCTUnwrap(line.map(String.init), "no line with the requested id in the exported log")
        XCTAssertTrue(text.contains(CardsRelayLog.prefix + "call=order"), text)
        XCTAssertTrue(text.contains("outcome=orderNotFound"), text)
        XCTAssertTrue(text.contains("code=ORDER_NOT_FOUND"), text)
        XCTAssertFalse(text.contains("test-access-1"), text)
    }
}
