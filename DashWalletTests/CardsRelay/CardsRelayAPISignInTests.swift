//
//  CardsRelayAPISignInTests.swift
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
import Security
import XCTest

private struct FixedCallContext: CardsRelayCallContextSource {
    let walletId: Data?
    let network: WalletEnvironment.NetworkKind

    func current() -> CardsRelayCallContext {
        CardsRelayCallContext(walletId: walletId, network: network)
    }
}

/// Answers `before` for the first `switchAfter` reads, `after` for every later one: a switch between two reads.
private final class SwitchingCallContext: CardsRelayCallContextSource, @unchecked Sendable {
    private let lock = NSLock()
    private let before: CardsRelayCallContext
    private let after: CardsRelayCallContext
    private let switchAfter: Int
    private var reads = 0

    init(before: CardsRelayCallContext, after: CardsRelayCallContext, switchAfter: Int = 1) {
        self.before = before
        self.after = after
        self.switchAfter = switchAfter
    }

    func current() -> CardsRelayCallContext {
        lock.lock()
        defer { lock.unlock() }
        reads += 1
        return reads <= switchAfter ? before : after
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

/// `sendLoginCode`, `verifyLoginCode` and `merchant(id:)` through the stubbed transport: the local checks in
/// their order (network, input, session), the refusals of the contract's error table, one request and one log
/// line per call.
final class CardsRelayAPISignInTests: XCTestCase {
    private typealias Fixtures = CardsRelayGuideFixtures

    private let wallet = Data(repeating: 0xA1, count: 32)
    private let email = "reader@example.invalid"
    private let code = "654321"
    private let stagingHost = "api-staging1.cardsrelay.com"
    private let issuedPair = """
    {"accessToken": "test-access-1", "refreshToken": "test-refresh-1"}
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

    private func makeAPI(network: WalletEnvironment.NetworkKind = .testnet,
                         walletId: Data? = Data(repeating: 0xA1, count: 32)) -> CardsRelayAPI {
        let transport = CardsRelayTransport(configuration: CardsRelayStubURLProtocol.makeConfiguration())
        let coordinators = CardsRelaySessionCoordinators(store: store, transport: transport)
        let recorder = self.recorder
        return CardsRelayAPI(callContext: FixedCallContext(walletId: walletId, network: network),
                             coordinators: coordinators, transport: transport,
                             log: { recorder.append($0) })
    }

    private func key(_ network: WalletEnvironment.NetworkKind = .testnet) -> CardsRelaySessionKey {
        CardsRelaySessionKey(walletId: wallet, network: network)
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
        for hidden in [email, code, "test-access-1", "test-refresh-1", Fixtures.errorMessageText] {
            XCTAssertFalse(text.contains(hidden), "the log line carries \(hidden)", file: file, line: line)
        }
    }

    private func assertNoRequest(file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(CardsRelayStubURLProtocol.requests.count, 0, file: file, line: line)
    }

    private func assertStaging(_ request: CardsRelayRecordedRequest, file: StaticString = #filePath,
                               line: UInt = #line) {
        XCTAssertEqual(request.url.host, stagingHost, file: file, line: line)
        XCTAssertEqual(request.url.scheme, "https", file: file, line: line)
        XCTAssertEqual(request.header("X-Client-Id"), "dcg_ios", file: file, line: line)
    }

    // MARK: - AC-01 sendLoginCode

    func testSendLoginCodeReturnsValidityFrom202() async throws {
        CardsRelayStubURLProtocol.stub(path: "/login", status: 202, body: "{\"expiresIn\": 600}")
        let sent = try await makeAPI().sendLoginCode(email: email)
        XCTAssertEqual(sent, CardsRelayLoginCodeSent(validFor: 600))
    }

    func testSendLoginCodePostsEmailToStagingAsDashWalletIOS() async throws {
        CardsRelayStubURLProtocol.stub(path: "/login", status: 202, body: "{\"expiresIn\": 600}")
        _ = try await makeAPI().sendLoginCode(email: email)
        let requests = CardsRelayStubURLProtocol.requests
        XCTAssertEqual(requests.count, 1)
        guard let request = requests.first else { return }
        XCTAssertEqual(request.method, "POST")
        XCTAssertEqual(request.path, "/login")
        assertStaging(request)
        let body = request.body.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: String] }
        XCTAssertEqual(body, ["email": email])
    }

    func testSendLoginCodeNeedsNoSessionAndStoresNone() async throws {
        CardsRelayStubURLProtocol.stub(path: "/login", status: 202, body: "{\"expiresIn\": 600}")
        _ = try await makeAPI(walletId: nil).sendLoginCode(email: email)
        let stored = try await store.load(key())
        XCTAssertNil(stored)
    }

    /// A code asked for one wallet and network is never sent for another (review C4).
    func testSendLoginCodePinnedToAnotherContextSendsNothing() async {
        let api = makeAPI()
        let other = CardsRelaySessionKey(walletId: Data(repeating: 0xB2, count: 32), network: .testnet)
        await assertThrows(.noSession) { _ = try await api.sendLoginCode(email: self.email, expecting: other) }
        let mainnet = key(.mainnet)
        await assertThrows(.noSession) { _ = try await api.sendLoginCode(email: self.email, expecting: mainnet) }
        assertNoRequest()
    }

    /// The caller saw a switch (and back) before the code was asked for: nothing is sent (review C6).
    func testSendLoginCodeWhoseCallerSawASwitchSendsNothing() async {
        CardsRelayStubURLProtocol.stub(path: "/login", status: 202, body: "{\"expiresIn\": 600}")
        await assertThrows(.noSession) {
            _ = try await self.makeAPI().sendLoginCode(email: self.email, expecting: self.key(),
                                                       isStillCurrent: { false })
        }
        assertNoRequest()
    }

    func testSendLoginCodePinnedToTheCurrentContextIsSent() async throws {
        CardsRelayStubURLProtocol.stub(path: "/login", status: 202, body: "{\"expiresIn\": 600}")
        let sent = try await makeAPI().sendLoginCode(email: email, expecting: key())
        XCTAssertEqual(sent.validFor, 600)
        XCTAssertEqual(CardsRelayStubURLProtocol.requests(forPath: "/login").count, 1)
    }

    func testSendLoginCodeWritesOneSuccessLine() async throws {
        CardsRelayStubURLProtocol.stub(path: "/login", status: 202, body: "{\"expiresIn\": 600}")
        _ = try await makeAPI().sendLoginCode(email: email)
        assertOneLine(["call=sendLoginCode", "network=testnet", "outcome=success"])
    }

    func testSendLoginCodeMalformedEmailAnswerMapsToInvalidInputEmail() async {
        CardsRelayStubURLProtocol.stub(path: "/login", status: 400, body: Fixtures.errorGuideExample)
        let api = makeAPI()
        await assertThrows(.invalidInput(inputs: ["email"])) { _ = try await api.sendLoginCode(email: "nope") }
        XCTAssertEqual(CardsRelayStubURLProtocol.requests.count, 1)
        assertOneLine(["call=sendLoginCode", "outcome=invalidInput", "inputs=email"])
    }

    // MARK: - AC-04 limits and temporary kinds, one request

    func testSendLoginCodeRateLimitedCarriesWaitAndSendsOnce() async {
        CardsRelayStubURLProtocol.stub(path: "/login", status: 429, body: """
        {"code": "RATE_LIMITED", "message": "Fixture refusal text 7f3a", "retryAfter": 60}
        """)
        let api = makeAPI()
        await assertThrows(.rateLimited(retryAfter: 60)) { _ = try await api.sendLoginCode(email: email) }
        XCTAssertEqual(CardsRelayStubURLProtocol.requests(forPath: "/login").count, 1)
        assertOneLine(["call=sendLoginCode", "outcome=rateLimited", "kind=wait"])
    }

    func testVerifyLoginCodeRateLimitedCarriesWaitAndSendsOnce() async throws {
        CardsRelayStubURLProtocol.stub(path: "/verify-email", status: 429, body: Fixtures.errorRateLimited)
        let api = makeAPI()
        await assertThrows(.rateLimited(retryAfter: 30)) {
            try await api.verifyLoginCode(code, email: email, expecting: key())
        }
        XCTAssertEqual(CardsRelayStubURLProtocol.requests(forPath: "/verify-email").count, 1)
        let stored = try await store.load(key())
        XCTAssertNil(stored)
    }

    func testSendLoginCodeServiceUnavailableIsNotRepeated() async {
        CardsRelayStubURLProtocol.stub(path: "/login", status: 503, body: Fixtures.errorServiceUnavailable)
        let api = makeAPI()
        await assertThrows(.serviceUnavailable) { _ = try await api.sendLoginCode(email: email) }
        XCTAssertEqual(CardsRelayStubURLProtocol.requests(forPath: "/login").count, 1)
        assertOneLine(["call=sendLoginCode", "outcome=serviceUnavailable", "kind=temporary"])
    }

    func testSendLoginCodeConnectionFailureIsNotRepeated() async {
        CardsRelayStubURLProtocol.stub(path: "/login", answer: .failure(.timedOut))
        let api = makeAPI()
        await assertThrows(.connectionFailed) { _ = try await api.sendLoginCode(email: email) }
        XCTAssertEqual(CardsRelayStubURLProtocol.requests(forPath: "/login").count, 1)
        assertOneLine(["call=sendLoginCode", "outcome=connectionFailed"])
    }

    func testVerifyLoginCodeServiceUnavailableIsNotRepeated() async {
        CardsRelayStubURLProtocol.stub(path: "/verify-email", status: 503, body: Fixtures.errorServiceUnavailable)
        let api = makeAPI()
        await assertThrows(.serviceUnavailable) { try await api.verifyLoginCode(code, email: email, expecting: key()) }
        XCTAssertEqual(CardsRelayStubURLProtocol.requests(forPath: "/verify-email").count, 1)
    }

    // MARK: - AC-02 verifyLoginCode stores the session

    func testVerifyLoginCodeStoresPairForWalletAndNetwork() async throws {
        CardsRelayStubURLProtocol.stub(path: "/verify-email", status: 200, body: issuedPair)
        try await makeAPI().verifyLoginCode(code, email: email, expecting: key())
        let stored = try await store.load(key())
        XCTAssertEqual(stored, CardsRelayStoredSession(
            pair: CardsRelaySessionPair(accessToken: "test-access-1", refreshToken: "test-refresh-1"),
            renewalStarted: false))
        let otherNetwork = try await store.load(key(.mainnet))
        XCTAssertNil(otherNetwork)
        assertOneLine(["call=verifyLoginCode", "network=testnet", "outcome=success"])
    }

    func testVerifyLoginCodePostsEmailAndCodeToStaging() async throws {
        CardsRelayStubURLProtocol.stub(path: "/verify-email", status: 200, body: issuedPair)
        try await makeAPI().verifyLoginCode(code, email: email, expecting: key())
        guard let request = CardsRelayStubURLProtocol.requests.first else { return XCTFail("no request") }
        XCTAssertEqual(CardsRelayStubURLProtocol.requests.count, 1)
        XCTAssertEqual(request.method, "POST")
        assertStaging(request)
        let body = request.body.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: String] }
        XCTAssertEqual(body, ["email": email, "code": code])
    }

    /// A verified code whose pair could not be saved is a temporary problem, and nothing is held (review R8).
    func testVerifyLoginCodeWhoseSaveFailsThrowsSessionStoreFailedAndHoldsNothing() async throws {
        CardsRelayStubURLProtocol.stub(path: "/verify-email", status: 200, body: issuedPair)
        await store.setFailing(.save, true)
        let transport = CardsRelayTransport(configuration: CardsRelayStubURLProtocol.makeConfiguration())
        let coordinators = CardsRelaySessionCoordinators(store: store, transport: transport)
        let recorder = self.recorder
        let api = CardsRelayAPI(callContext: FixedCallContext(walletId: wallet, network: .testnet),
                                coordinators: coordinators, transport: transport, log: { recorder.append($0) })

        await assertThrows(.sessionStoreFailed) {
            try await api.verifyLoginCode(self.code, email: self.email, expecting: self.key())
        }

        let stored = try await store.load(key())
        XCTAssertNil(stored)
        await store.setFailing(.save, false)
        let held = try? await coordinators.coordinator(for: .testnet).credential(for: wallet)
        XCTAssertNil(held, "the unsaved pair is still held")
        XCTAssertEqual(recorder.lines.filter { $0.contains("call=verifyLoginCode") }.count, 1)
    }

    func testVerifyLoginCodeWhoseSaveFailsEndsTheRecordOfThePreviousAccount() async throws {
        let previous = CardsRelaySessionPair(accessToken: "test-access-0", refreshToken: "test-refresh-0")
        try await store.save(previous, for: key())
        CardsRelayStubURLProtocol.stub(path: "/verify-email", status: 200, body: issuedPair)
        await store.setFailing(.save, true)

        await assertThrows(.sessionStoreFailed) {
            try await self.makeAPI().verifyLoginCode(self.code, email: self.email, expecting: self.key())
        }

        let stored = try await store.load(key())
        XCTAssertNil(stored, "the previous account's record is still in the store: \(String(describing: stored))")
    }

    // MARK: - AC-03 refusals of verify

    func testVerifyLoginCodeWrongCodeCarriesAttemptsLeftAndStoresNothing() async throws {
        CardsRelayStubURLProtocol.stub(path: "/verify-email", status: 400, body: Fixtures.errorCodeInvalid)
        let api = makeAPI()
        await assertThrows(.codeInvalid(attemptsLeft: 2)) {
            try await api.verifyLoginCode(code, email: email, expecting: key())
        }
        let stored = try await store.load(key())
        XCTAssertNil(stored)
        assertOneLine(["call=verifyLoginCode", "outcome=codeInvalid", "kind=refusal"])
    }

    func testVerifyLoginCodeExpiredCode() async throws {
        CardsRelayStubURLProtocol.stub(path: "/verify-email", status: 400, body: Fixtures.errorCodeExpired)
        let api = makeAPI()
        await assertThrows(.codeExpired) { try await api.verifyLoginCode(code, email: email, expecting: key()) }
        let stored = try await store.load(key())
        XCTAssertNil(stored)
    }

    func testVerifyLoginCodeTooManyAttempts() async throws {
        CardsRelayStubURLProtocol.stub(path: "/verify-email", status: 400, body: Fixtures.errorTooManyAttempts)
        let api = makeAPI()
        await assertThrows(.tooManyAttempts) { try await api.verifyLoginCode(code, email: email, expecting: key()) }
        let stored = try await store.load(key())
        XCTAssertNil(stored)
    }

    func testVerifyLoginCodeRefusesMalformedCodesWithoutContactingCardsRelay() async throws {
        let api = makeAPI()
        for bad in ["12345", "12a456", "１２３４５６", "1234567", "", " 65432", "65432\n"] {
            await assertThrows(.invalidInput(inputs: ["code"])) {
                try await api.verifyLoginCode(bad, email: email, expecting: key())
            }
        }
        assertNoRequest()
        let stored = try await store.load(key())
        XCTAssertNil(stored)
        XCTAssertEqual(recorder.lines.count, 7, "one log line per call, local refusals included")
    }

    func testVerifyLoginCodeMalformedCodeLogsInputNameOnly() async {
        let api = makeAPI()
        await assertThrows(.invalidInput(inputs: ["code"])) {
            try await api.verifyLoginCode("12a456", email: email, expecting: key())
        }
        assertOneLine(["call=verifyLoginCode", "network=testnet", "outcome=invalidInput", "inputs=code"])
    }

    // MARK: - AC-10 no active wallet

    func testVerifyLoginCodeWithoutActiveWalletIsNoSessionAndSendsNothing() async {
        let api = makeAPI(walletId: nil)
        await assertThrows(.noSession) { try await api.verifyLoginCode(code, email: email, expecting: key()) }
        assertNoRequest()
        assertOneLine(["call=verifyLoginCode", "outcome=noSession", "kind=signInAgain"])
    }

    func testInputIsCheckedBeforeSession() async {
        let api = makeAPI(walletId: nil)
        await assertThrows(.invalidInput(inputs: ["code"])) {
            try await api.verifyLoginCode("12345", email: email, expecting: key())
        }
        assertNoRequest()
    }

    func testSendLoginCodeNeedsNoActiveWallet() async throws {
        CardsRelayStubURLProtocol.stub(path: "/login", status: 202, body: "{\"expiresIn\": 600}")
        let sent = try await makeAPI(walletId: nil).sendLoginCode(email: email)
        XCTAssertEqual(sent.validFor, 600)
    }

    // MARK: - AC-17 expected context

    private func seedPair(_ walletId: Data, _ network: WalletEnvironment.NetworkKind, _ n: Int) async throws {
        try await store.save(CardsRelaySessionPair(accessToken: "test-access-\(n)", refreshToken: "test-refresh-\(n)"),
                             for: CardsRelaySessionKey(walletId: walletId, network: network))
    }

    func testVerifyLoginCodeForAnotherWalletThanPinnedIsNoSessionAndTouchesNothing() async throws {
        let other = Data(repeating: 0xB2, count: 32)
        try await seedPair(wallet, .testnet, 1)
        try await seedPair(other, .testnet, 2)
        let api = makeAPI()
        let expectingOther = CardsRelaySessionKey(walletId: other, network: .testnet)
        await assertThrows(.noSession) { try await api.verifyLoginCode(code, email: email, expecting: expectingOther) }
        assertNoRequest()
        let pinned = try await store.load(key())
        let otherStored = try await store.load(expectingOther)
        XCTAssertEqual(pinned?.pair.accessToken, "test-access-1")
        XCTAssertEqual(otherStored?.pair.accessToken, "test-access-2")
        assertOneLine(["call=verifyLoginCode", "outcome=noSession", "kind=signInAgain"])
    }

    func testVerifyLoginCodeForAnotherNetworkThanPinnedIsNoSessionAndTouchesNothing() async throws {
        try await seedPair(wallet, .testnet, 1)
        try await seedPair(wallet, .mainnet, 3)
        let api = makeAPI()
        await assertThrows(.noSession) { try await api.verifyLoginCode(code, email: email, expecting: key(.mainnet)) }
        assertNoRequest()
        let pinned = try await store.load(key())
        let mainnet = try await store.load(key(.mainnet))
        XCTAssertEqual(pinned?.pair.accessToken, "test-access-1")
        XCTAssertEqual(mainnet?.pair.accessToken, "test-access-3")
        assertOneLine(["call=verifyLoginCode", "outcome=noSession"])
    }

    func testVerifyLoginCodeForAnotherContextKeepsTheStagedEmail() async throws {
        let id = UUID().uuidString
        let service = "org.dash.cardsrelay.session.test-\(id)"
        let defaults = UserDefaults(suiteName: service) ?? .standard
        defaults.set(true, forKey: "cardsRelaySession.v1.installSwept")
        defer {
            SecItemDelete([kSecClass as String: kSecClassGenericPassword,
                           kSecAttrService as String: service] as CFDictionary)
            defaults.removePersistentDomain(forName: service)
        }
        let keychainStore = KeychainCardsRelaySessionStore(service: service, defaults: defaults)
        await keychainStore.stageEmail(email, for: key())
        let transport = CardsRelayTransport(configuration: CardsRelayStubURLProtocol.makeConfiguration())
        let api = CardsRelayAPI(callContext: FixedCallContext(walletId: wallet, network: .testnet),
                                coordinators: CardsRelaySessionCoordinators(store: keychainStore, transport: transport),
                                transport: transport, log: { _ in })
        let other = CardsRelaySessionKey(walletId: Data(repeating: 0xB2, count: 32), network: .testnet)

        await assertThrows(.noSession) { try await api.verifyLoginCode(code, email: email, expecting: other) }

        assertNoRequest()
        // The staged email is still there: the next pair saved for the pinned key is stored with it.
        let pair = CardsRelaySessionPair(accessToken: "test-access-1", refreshToken: "test-refresh-1")
        try await keychainStore.save(pair, for: key())
        let signIn = try await keychainStore.signInState(for: key())
        XCTAssertEqual(signIn, .signedIn(email: email))
    }

    func testMalformedCodeIsInvalidInputEvenWhenExpectingDiffersFromThePinnedContext() async {
        let api = makeAPI()
        let other = CardsRelaySessionKey(walletId: Data(repeating: 0xB2, count: 32), network: .testnet)
        await assertThrows(.invalidInput(inputs: ["code"])) {
            try await api.verifyLoginCode("12345", email: email, expecting: other)
        }
        assertNoRequest()
    }

    func testVerifyLoginCodeWithoutActiveWalletIsNoSessionForAnyExpectation() async {
        let api = makeAPI(walletId: nil)
        await assertThrows(.noSession) { try await api.verifyLoginCode(code, email: email, expecting: key()) }
        assertNoRequest()
    }

    // MARK: - AC-24 network first

    func testDevnetRefusesEveryCallBeforeAnyRequest() async throws {
        try await store.save(CardsRelaySessionPair(accessToken: "test-access-9", refreshToken: "test-refresh-9"),
                             for: key(.devnet))
        let api = makeAPI(network: .devnet)
        await assertThrows(.notAvailableOnNetwork) { _ = try await api.sendLoginCode(email: email) }
        await assertThrows(.notAvailableOnNetwork) {
            try await api.verifyLoginCode(code, email: email, expecting: key())
        }
        await assertThrows(.notAvailableOnNetwork) { _ = try await api.merchant(id: "demo-product-fixed") }
        assertNoRequest()
        XCTAssertEqual(recorder.lines.count, 3, "one log line per call")
        XCTAssertTrue(recorder.lines.allSatisfy { $0.contains("outcome=notAvailableOnNetwork") })
        let kept = try await store.load(key(.devnet))
        XCTAssertNotNil(kept, "no session is ended")
    }

    func testMainnetCallsGoToTheProductionServerWithTheSameClientId() async throws {
        CardsRelayStubURLProtocol.stub(path: "/merchants/demo-product-fixed", status: 200, body: Fixtures.fixedMerchant)
        _ = try await makeAPI(network: .mainnet).merchant(id: "demo-product-fixed")
        let request = try XCTUnwrap(CardsRelayStubURLProtocol.requests.first)
        XCTAssertEqual(request.url.host, "api.cardsrelay.com")
        XCTAssertEqual(request.headers["X-Client-Id"], "dcg_ios")
        assertOneLine(["call=merchant", "network=mainnet", "outcome=success"])
    }

    func testNetworkIsCheckedBeforeInputAndSession() async {
        let api = makeAPI(network: .devnet, walletId: nil)
        await assertThrows(.notAvailableOnNetwork) {
            try await api.verifyLoginCode("12a", email: email, expecting: key())
        }
        assertNoRequest()
        assertOneLine(["call=verifyLoginCode", "network=devnet", "outcome=notAvailableOnNetwork", "kind=refusal"])
    }

    // MARK: - AC-12 / AC-13 merchant

    func testMerchantDecodesLikeTheModelAndNeedsNoSession() async throws {
        CardsRelayStubURLProtocol.stub(path: "/merchants/demo-product-fixed", status: 200, body: Fixtures.fixedMerchant)
        let merchant = try await makeAPI(walletId: nil).merchant(id: "demo-product-fixed")
        let expected = try JSONDecoder().decode(CardsRelayMerchant.self, from: Data(Fixtures.fixedMerchant.utf8))
        XCTAssertEqual(merchant, expected)
        guard let request = CardsRelayStubURLProtocol.requests.first else { return XCTFail("no request") }
        XCTAssertEqual(CardsRelayStubURLProtocol.requests.count, 1)
        XCTAssertEqual(request.method, "GET")
        assertStaging(request)
        assertOneLine(["call=merchant", "network=testnet", "outcome=success"])
    }

    func testMerchantSignedInSendsNoCredential() async throws {
        try await store.save(CardsRelaySessionPair(accessToken: "test-access-1", refreshToken: "test-refresh-1"),
                             for: key())
        CardsRelayStubURLProtocol.stub(path: "/merchants/demo-product-range", status: 200, body: Fixtures.rangeMerchant)
        let merchant = try await makeAPI().merchant(id: "demo-product-range")
        XCTAssertEqual(merchant.id, "demo-product-range")
        XCTAssertNil(CardsRelayStubURLProtocol.requests.first?.header("Authorization"))
    }

    func testMerchantSoldOutDenominationKeepsZeroStockAndAbsentSavings() async throws {
        CardsRelayStubURLProtocol.stub(path: "/merchants/demo-product-fixed", status: 200, body: Fixtures.fixedMerchant)
        let merchant = try await makeAPI().merchant(id: "demo-product-fixed")
        guard case .fixed(let list) = merchant.denominations else { return XCTFail("expected fixed") }
        XCTAssertEqual(list.map { $0.stock }, [4, 12, 0])
        XCTAssertEqual(list.map { $0.savingsBasisPoints }, [300, 350, nil])
    }

    func testMerchantAnswerForAnotherCardIsAnUnexpectedResponse() async {
        CardsRelayStubURLProtocol.stub(path: "/merchants/demo-product-range", status: 200, body: Fixtures.fixedMerchant)
        let api = makeAPI()
        await assertThrows(.unexpectedResponse(httpStatus: 200)) { _ = try await api.merchant(id: "demo-product-range") }
        assertOneLine(["call=merchant", "outcome=unexpectedResponse", "merchant=demo-product-range"])
    }

    func testMerchantNotFoundIsDistinctFromEndpointNotFound() async {
        CardsRelayStubURLProtocol.stub(path: "/merchants/x", status: 404, body: Fixtures.errorMerchantNotFound)
        let api = makeAPI()
        await assertThrows(.merchantNotFound) { _ = try await api.merchant(id: "x") }
        assertOneLine(["call=merchant", "outcome=merchantNotFound", "kind=refusal"])
    }

    func testMerchantFailureLineNamesTheRequestedIdTheCodeAndTheMessageLength() async {
        CardsRelayStubURLProtocol.stub(path: "/merchants/demo-product-fixed", status: 404,
                                       body: Fixtures.errorMerchantNotFound)
        let api = makeAPI()
        await assertThrows(.merchantNotFound) { _ = try await api.merchant(id: "demo-product-fixed") }
        assertOneLine(["call=merchant", "outcome=merchantNotFound", "code=MERCHANT_NOT_FOUND",
                       "messageLength=\(Fixtures.errorMessageText.count)", "demo-product-fixed"])
    }

    func testMerchantFailureLineNamesAnAcceptedIdOfOneHundredTwentyEightCharacters() async {
        let longId = String(repeating: "m", count: 128)
        CardsRelayStubURLProtocol.stub(path: "/merchants/\(longId)", status: 404, body: Fixtures.errorMerchantNotFound)
        let api = makeAPI()
        await assertThrows(.merchantNotFound) { _ = try await api.merchant(id: longId) }
        assertOneLine(["call=merchant", "outcome=merchantNotFound", "merchant=\(longId)"])
        XCTAssertFalse(recorder.lines.joined().contains("<unreadable>"))
    }

    func testMerchantNotFoundWithoutBodyIsEndpointNotFound() async {
        CardsRelayStubURLProtocol.stub(path: "/merchants/x", status: 404)
        let api = makeAPI()
        await assertThrows(.endpointNotFound) { _ = try await api.merchant(id: "x") }
        XCTAssertEqual(CardsRelayStubURLProtocol.requests.count, 1)
        assertOneLine(["call=merchant", "outcome=endpointNotFound"])
    }

    func testMerchantServiceUnavailableIsNotRepeated() async {
        CardsRelayStubURLProtocol.stub(path: "/merchants/x", status: 503, body: Fixtures.errorServiceUnavailable)
        let api = makeAPI()
        await assertThrows(.serviceUnavailable) { _ = try await api.merchant(id: "x") }
        XCTAssertEqual(CardsRelayStubURLProtocol.requests.count, 1)
    }

    func testMerchantConnectionFailure() async {
        CardsRelayStubURLProtocol.stub(path: "/merchants/x", answer: .failure(.notConnectedToInternet))
        let api = makeAPI()
        await assertThrows(.connectionFailed) { _ = try await api.merchant(id: "x") }
        assertOneLine(["call=merchant", "outcome=connectionFailed", "kind=temporary"])
    }

    // MARK: - T39 id allow-list (AC-13, AC-20, AC-24)

    private let badIds = ["", "a/b", "..", "a b", "é", String(repeating: "m", count: 129)]

    func testMerchantIdOutsideTheAllowListIsRefusedWithoutARequestOrTheIdInTheLine() async {
        let api = makeAPI()
        for bad in badIds {
            await assertThrows(.invalidInput(inputs: ["id"])) { _ = try await api.merchant(id: bad) }
        }
        assertNoRequest()
        XCTAssertEqual(recorder.lines.count, badIds.count, "one log line per call")
        for (line, bad) in zip(recorder.lines, badIds) {
            let tokens = line.split(separator: " ").map(String.init)
            XCTAssertTrue(tokens.contains("call=merchant"), line)
            XCTAssertTrue(tokens.contains("outcome=invalidInput"), line)
            XCTAssertTrue(tokens.contains("inputs=id"), line)
            XCTAssertFalse(tokens.contains("merchant=\(bad)"), "the line carries the bad id: \(line)")
            XCTAssertFalse(bad.count > 1 && line.contains(bad), "the line carries the bad id: \(line)")
        }
    }

    func testMerchantIdOfTheAllowedAlphabetIsSent() async throws {
        let longest = String(repeating: "A", count: 64) + String(repeating: "z", count: 32)
            + String(repeating: "0", count: 16) + String(repeating: "-", count: 8) + String(repeating: "_", count: 8)
        XCTAssertEqual(longest.count, 128)
        let ids = [longest, "0b8f4a52-0000-4000-8000-000000000001", "demo-product-fixed"]
        for id in ids {
            CardsRelayStubURLProtocol.stub(path: "/merchants/\(id)", status: 200,
                                           body: Fixtures.fixedMerchant.replacingOccurrences(of: "demo-product-fixed",
                                                                                             with: id))
            _ = try await makeAPI(walletId: nil).merchant(id: id)
        }
        XCTAssertEqual(CardsRelayStubURLProtocol.requests.map(\.path), ids.map { "/merchants/\($0)" })
    }

    func testMerchantBadIdOnDevnetIsNotAvailableOnNetwork() async {
        let api = makeAPI(network: .devnet)
        await assertThrows(.notAvailableOnNetwork) { _ = try await api.merchant(id: "a/b") }
        assertNoRequest()
    }

    // MARK: - T37 signOut (AC-28, AC-24, AC-27)

    private func makeAPIAndCoordinators(network: WalletEnvironment.NetworkKind = .testnet)
        -> (CardsRelayAPI, CardsRelaySessionCoordinators) {
        let transport = CardsRelayTransport(configuration: CardsRelayStubURLProtocol.makeConfiguration())
        let coordinators = CardsRelaySessionCoordinators(store: store, transport: transport)
        let recorder = self.recorder
        let api = CardsRelayAPI(callContext: FixedCallContext(walletId: wallet, network: network),
                                coordinators: coordinators, transport: transport, log: { recorder.append($0) })
        return (api, coordinators)
    }

    private func seedSession(_ walletId: Data, _ n: Int, network: WalletEnvironment.NetworkKind) async throws {
        try await store.save(CardsRelaySessionPair(accessToken: "test-access-\(n)", refreshToken: "test-refresh-\(n)"),
                             for: CardsRelaySessionKey(walletId: walletId, network: network))
    }

    func testSignOutOnMainnetRemovesTheRecordSendsNothingAndWritesOneLine() async throws {
        try await seedSession(wallet, 1, network: .mainnet)
        let api = makeAPI(network: .mainnet)

        try await api.signOut(walletId: wallet, network: .mainnet)

        let stored = try await store.load(key(.mainnet))
        XCTAssertNil(stored, "the record is still in the store")
        assertNoRequest()
        assertOneLine(["call=signOut", "network=mainnet", "outcome=success"])
    }

    func testSignOutOfAWalletThatIsNotActiveLeavesTheActiveWalletsRecord() async throws {
        let other = Data(repeating: 0xB2, count: 32)
        try await seedSession(wallet, 1, network: .testnet)
        try await seedSession(other, 2, network: .testnet)
        let api = makeAPI(walletId: wallet)

        try await api.signOut(walletId: other, network: .testnet)

        let removed = try await store.load(CardsRelaySessionKey(walletId: other, network: .testnet))
        XCTAssertNil(removed, "the signed-out wallet's record is still in the store")
        let kept = try await store.load(key())
        XCTAssertEqual(kept?.pair.accessToken, "test-access-1", "the active wallet's record was touched")
        assertNoRequest()
        assertOneLine(["call=signOut", "network=testnet", "outcome=success"])
    }

    func testVerifyLoginCodeStartedBeforeASignOutIsNoSessionAndStoresAndHoldsNothing() async throws {
        let (api, coordinators) = makeAPIAndCoordinators()
        CardsRelayStubURLProtocol.stub(path: "/verify-email", status: 200, body: issuedPair)
        CardsRelayStubURLProtocol.hold(path: "/verify-email", requestNumber: 1)
        let verifying = Task { try await api.verifyLoginCode(self.code, email: self.email, expecting: self.key()) }
        let deadline = Date().addingTimeInterval(5)
        while CardsRelayStubURLProtocol.requests(forPath: "/verify-email").isEmpty, Date() < deadline {
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        XCTAssertEqual(CardsRelayStubURLProtocol.requests(forPath: "/verify-email").count, 1, "verify not sent")

        try await api.signOut(walletId: wallet, network: .testnet)
        CardsRelayStubURLProtocol.release(path: "/verify-email")
        let result = await verifying.result

        switch result {
        case .success: XCTFail("a code verified before the sign-out signed in")
        case .failure(let error): XCTAssertEqual(error as? CardsRelayError, .noSession)
        }
        let stored = try await store.load(key())
        XCTAssertNil(stored, "the pair of a verification older than the sign-out was stored")
        do {
            let credential = try await coordinators.coordinator(for: .testnet).credential(for: wallet)
            XCTFail("the pair of a verification older than the sign-out was held: \(credential)")
        } catch {
            XCTAssertEqual(error as? CardsRelayError, .noSession)
        }
    }

    /// A switch while the sign-out count is read: the code is not sent for the wallet that is no longer active
    /// (review N2).
    func testVerifyLoginCodeWhoseContextChangesDuringTheSignOutReadSendsNothing() async throws {
        let api = makeSwitchingAPI(switchAfter: 1)
        CardsRelayStubURLProtocol.stub(path: "/verify-email", status: 200, body: issuedPair)

        await assertThrows(.noSession) {
            try await api.verifyLoginCode(self.code, email: self.email, expecting: self.key())
        }

        assertNoRequest()
        let stored = try await store.load(key())
        XCTAssertNil(stored, "a pair was stored for the wallet that is no longer active")
    }

    /// A switch while the code is verified: the pair CardsRelay answers is not kept for the wallet that is no longer
    /// active (review N2, AC-17).
    func testVerifyLoginCodeWhoseContextChangesWhileTheCodeIsVerifiedKeepsNothing() async throws {
        let api = makeSwitchingAPI(switchAfter: 2)
        CardsRelayStubURLProtocol.stub(path: "/verify-email", status: 200, body: issuedPair)

        await assertThrows(.noSession) {
            try await api.verifyLoginCode(self.code, email: self.email, expecting: self.key())
        }

        XCTAssertEqual(CardsRelayStubURLProtocol.requests(forPath: "/verify-email").count, 1)
        let stored = try await store.load(key())
        XCTAssertNil(stored, "a pair was stored for the wallet that is no longer active")
    }

    /// The caller saw a switch (and back) while the code was verified: the pair is not kept, although the context is
    /// the same again (review C6, AC-17).
    func testVerifyLoginCodeWhoseCallerSawASwitchWhileTheCodeIsVerifiedKeepsNothing() async throws {
        let api = makeAPI(walletId: wallet)
        CardsRelayStubURLProtocol.stub(path: "/verify-email", status: 200, body: issuedPair)
        let checks = CallCounter()

        await assertThrows(.noSession) {
            try await api.verifyLoginCode(self.code, email: self.email, expecting: self.key(),
                                          isStillCurrent: { checks.next() < 1 })
        }

        XCTAssertEqual(CardsRelayStubURLProtocol.requests(forPath: "/verify-email").count, 1)
        let stored = try await store.load(key())
        XCTAssertNil(stored, "a pair was stored for a sign-in its caller closed")
    }

    /// The caller saw a switch (and back) during the sign-out count read: the code is not sent (review C6).
    func testVerifyLoginCodeWhoseCallerSawASwitchDuringTheSignOutReadSendsNothing() async throws {
        let api = makeAPI(walletId: wallet)
        CardsRelayStubURLProtocol.stub(path: "/verify-email", status: 200, body: issuedPair)

        await assertThrows(.noSession) {
            try await api.verifyLoginCode(self.code, email: self.email, expecting: self.key(),
                                          isStillCurrent: { false })
        }

        assertNoRequest()
    }

    private final class CallCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        /// Returns the number of earlier calls.
        func next() -> Int {
            lock.lock(); defer { lock.unlock() }
            defer { count += 1 }
            return count
        }
    }

    private func makeSwitchingAPI(switchAfter: Int) -> CardsRelayAPI {
        let transport = CardsRelayTransport(configuration: CardsRelayStubURLProtocol.makeConfiguration())
        let coordinators = CardsRelaySessionCoordinators(store: store, transport: transport)
        let recorder = self.recorder
        let context = SwitchingCallContext(
            before: CardsRelayCallContext(walletId: wallet, network: .testnet),
            after: CardsRelayCallContext(walletId: Data(repeating: 0xB2, count: 32), network: .testnet),
            switchAfter: switchAfter)
        return CardsRelayAPI(callContext: context, coordinators: coordinators, transport: transport,
                             log: { recorder.append($0) })
    }

    func testVerifyLoginCodeAfterASignOutSignsIn() async throws {
        let (api, coordinators) = makeAPIAndCoordinators()
        try await seedSession(wallet, 0, network: .testnet)
        try await api.signOut(walletId: wallet, network: .testnet)
        CardsRelayStubURLProtocol.stub(path: "/verify-email", status: 200, body: issuedPair)

        try await api.verifyLoginCode(code, email: email, expecting: key())

        let stored = try await store.load(key())
        XCTAssertEqual(stored?.pair.accessToken, "test-access-1")
        let held = try await coordinators.coordinator(for: .testnet).credential(for: wallet)
        XCTAssertEqual(held.accessToken, "test-access-1")
    }

    func testSignOutWithAFailingEndThrowsSessionStoreFailedAndLogsIt() async throws {
        try await seedSession(wallet, 1, network: .testnet)
        await store.setFailing(.end, true)
        let api = makeAPI()

        await assertThrows(.sessionStoreFailed) { try await api.signOut(walletId: wallet, network: .testnet) }

        assertNoRequest()
        let signOutLines = recorder.lines.filter { $0.contains("call=signOut") }
        XCTAssertEqual(signOutLines.count, 1, "one signOut line: \(recorder.lines)")
        XCTAssertEqual(signOutLines.first?.contains("outcome=sessionStoreFailed"), true, "\(signOutLines)")
    }
}
