//
//  CardsRelayAPICheckSessionTests.swift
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

/// `checkSession()` through the stubbed transport (AC-08, AC-09, AC-10): the local checks in order, the expiry
/// of the access credential read from its `exp` claim against the API's wall clock, the renewal through the
/// coordinator, and which failures keep the session.
final class CardsRelayAPICheckSessionTests: XCTestCase {
    private let wallet = Data(repeating: 0xA1, count: 32)
    private let email = "reader@example.invalid"
    private let renewalPath = "/refresh-token"
    /// The time of both clocks: the coordinators' and the API's wall clock, which credential expiry is compared to.
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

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
                         walletId: Data? = Data(repeating: 0xA1, count: 32),
                         store: CardsRelaySessionStore? = nil) -> CardsRelayAPI {
        let transport = CardsRelayTransport(configuration: CardsRelayStubURLProtocol.makeConfiguration())
        let fixedNow = now
        let coordinators = CardsRelaySessionCoordinators(store: store ?? self.store,
                                                         clock: CardsRelayClock(now: { fixedNow }),
                                                         transport: transport)
        let recorder = self.recorder
        return CardsRelayAPI(callContext: FixedCallContext(walletId: walletId, network: network),
                             coordinators: coordinators, transport: transport,
                             log: { recorder.append($0) }, wallClock: { fixedNow })
    }

    private func key(_ network: WalletEnvironment.NetworkKind = .testnet) -> CardsRelaySessionKey {
        CardsRelaySessionKey(walletId: wallet, network: network)
    }

    /// `header.payload.test-sig` with base64url JSON segments; the signature is not a real one.
    private func jwt(exp: Double?) -> String {
        func segment(_ object: [String: Any]) -> String {
            let data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
            return data.base64EncodedString()
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
        }
        var claims: [String: Any] = ["sub": "test-subject"]
        if let exp { claims["exp"] = exp }
        return "\(segment(["alg": "HS256", "typ": "JWT"])).\(segment(claims)).test-sig"
    }

    private var validJWT: String { jwt(exp: now.timeIntervalSince1970 + 600) }
    private var expiredJWT: String { jwt(exp: now.timeIntervalSince1970 - 60) }

    private func seed(access: String, refresh: String = "test-refresh-1", marked: Bool = false,
                      in target: CardsRelaySessionStore? = nil) async throws {
        let target = target ?? store
        try await target.save(CardsRelaySessionPair(accessToken: access, refreshToken: refresh), for: key())
        if marked { try await target.markRenewalStarted(for: key()) }
    }

    private func stubRenewal(access: String = "test-access-2", refresh: String = "test-refresh-2") {
        CardsRelayStubURLProtocol.stub(path: renewalPath, status: 200,
                                       body: "{\"accessToken\":\"\(access)\",\"refreshToken\":\"\(refresh)\"}")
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

    private func assertNoRequest(file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(CardsRelayStubURLProtocol.requests.count, 0, file: file, line: line)
    }

    private func assertOneCheckSessionLine(file: StaticString = #filePath, line: UInt = #line) {
        let lines = recorder.lines.filter { $0.contains("call=checkSession") }
        XCTAssertEqual(lines.count, 1, "one checkSession line: \(recorder.lines)", file: file, line: line)
        for hidden in [email, "test-access", "test-refresh", "test-sig"] {
            XCTAssertFalse(recorder.lines.contains { $0.contains(hidden) }, "a line carries \(hidden)",
                           file: file, line: line)
        }
    }

    // MARK: - Local checks

    func testNotTestnetThrowsNotAvailableAndSendsNothing() async throws {
        for network in [WalletEnvironment.NetworkKind.mainnet, .devnet] {
            try await store.save(CardsRelaySessionPair(accessToken: expiredJWT, refreshToken: "test-refresh-9"),
                                 for: key(network))
            let api = makeAPI(network: network)
            await assertThrows(.notAvailableOnNetwork) { _ = try await api.checkSession() }
            let kept = try await store.load(key(network))
            XCTAssertNotNil(kept, "no session is ended")
        }
        assertNoRequest()
    }

    func testNoActiveWalletIsNoneAndSendsNothing() async throws {
        let api = makeAPI(walletId: nil)
        let state = try await api.checkSession()
        XCTAssertEqual(state, CardsRelaySessionState.none)
        assertNoRequest()
        assertOneCheckSessionLine()
    }

    func testNoSessionIsNoneAndSendsNothing() async throws {
        let state = try await makeAPI().checkSession()
        XCTAssertEqual(state, CardsRelaySessionState.none)
        assertNoRequest()
    }

    // MARK: - Expiry rule (AC-08)

    func testCredentialValidByItsExpiryClaimIsActiveAndSendsNothing() async throws {
        try await seed(access: validJWT)
        let state = try await makeAPI().checkSession()
        XCTAssertEqual(state, .active)
        assertNoRequest()
        assertOneCheckSessionLine()
    }

    func testCredentialExpiredByItsClaimIsRenewedAndTheNewPairSaved() async throws {
        try await seed(access: expiredJWT)
        stubRenewal()
        let state = try await makeAPI().checkSession()
        XCTAssertEqual(state, .active)
        XCTAssertEqual(CardsRelayStubURLProtocol.requests(forPath: renewalPath).count, 1)
        let stored = try await store.load(key())
        XCTAssertEqual(stored, CardsRelayStoredSession(
            pair: CardsRelaySessionPair(accessToken: "test-access-2", refreshToken: "test-refresh-2"),
            renewalStarted: false))
        assertOneCheckSessionLine()
    }

    func testOpaqueCredentialWithoutReadableExpiryRenewsOnEveryCheck() async throws {
        try await seed(access: "test-opaque-access-1")
        stubRenewal(access: "test-opaque-access-2", refresh: "test-refresh-2")
        let api = makeAPI()
        let first = try await api.checkSession()
        XCTAssertEqual(first, .active)
        XCTAssertEqual(CardsRelayStubURLProtocol.requests(forPath: renewalPath).count, 1)
        let second = try await api.checkSession()
        XCTAssertEqual(second, .active)
        XCTAssertEqual(CardsRelayStubURLProtocol.requests(forPath: renewalPath).count, 2, "opaque: renew each time")
    }

    func testJWTWithoutExpClaimIsTreatedAsExpired() async throws {
        try await seed(access: jwt(exp: nil))
        stubRenewal()
        let state = try await makeAPI().checkSession()
        XCTAssertEqual(state, .active)
        XCTAssertEqual(CardsRelayStubURLProtocol.requests(forPath: renewalPath).count, 1)
    }

    func testRenewedValidCredentialIsNotRenewedAgain() async throws {
        try await seed(access: expiredJWT)
        stubRenewal(access: validJWT, refresh: "test-refresh-2")
        let api = makeAPI()
        _ = try await api.checkSession()
        let state = try await api.checkSession()
        XCTAssertEqual(state, .active)
        XCTAssertEqual(CardsRelayStubURLProtocol.requests(forPath: renewalPath).count, 1)
    }

    // MARK: - Expiry against the wall clock (precheck P2)

    /// The coordinators' default clock is monotonic (2001 + uptime); a credential's `exp` is Unix time. Both live
    /// clocks, as the app builds them: an `exp` a minute ago renews, one ten minutes ahead does not.
    private func makeLiveClockAPI() -> CardsRelayAPI {
        let transport = CardsRelayTransport(configuration: CardsRelayStubURLProtocol.makeConfiguration())
        let recorder = self.recorder
        return CardsRelayAPI(callContext: FixedCallContext(walletId: wallet, network: .testnet),
                             coordinators: CardsRelaySessionCoordinators(store: store, transport: transport),
                             transport: transport, log: { recorder.append($0) })
    }

    func testOnTheLiveClocksACredentialExpiredByTheWallClockIsRenewed() async throws {
        try await seed(access: jwt(exp: Date().timeIntervalSince1970 - 60))
        stubRenewal()

        let state = try await makeLiveClockAPI().checkSession()

        XCTAssertEqual(state, .active)
        XCTAssertEqual(CardsRelayStubURLProtocol.requests(forPath: renewalPath).count, 1,
                       "an expired credential was not renewed: its exp was compared with the monotonic clock")
    }

    func testOnTheLiveClocksACredentialValidByTheWallClockIsNotRenewed() async throws {
        try await seed(access: jwt(exp: Date().timeIntervalSince1970 + 600))

        let state = try await makeLiveClockAPI().checkSession()

        XCTAssertEqual(state, .active)
        assertNoRequest()
    }

    // MARK: - Email kept (AC-08), with the real Keychain store

    func testRenewalKeepsTheSignedInEmail() async throws {
        let id = UUID().uuidString
        let service = "org.dash.cardsrelay.session.test-\(id)"
        let suite = "org.dash.cardsrelay.session.test-\(id)"
        let defaults = UserDefaults(suiteName: suite) ?? .standard
        defaults.set(true, forKey: "cardsRelaySession.v1.installSwept")
        defer {
            SecItemDelete([kSecClass as String: kSecClassGenericPassword,
                           kSecAttrService as String: service] as CFDictionary)
            defaults.removePersistentDomain(forName: suite)
        }
        let keychainStore = KeychainCardsRelaySessionStore(service: service, defaults: defaults)
        await keychainStore.stageEmail(email, for: key())
        try await seed(access: expiredJWT, in: keychainStore)
        stubRenewal()

        let state = try await makeAPI(store: keychainStore).checkSession()

        XCTAssertEqual(state, .active)
        let stored = try await keychainStore.load(key())
        XCTAssertEqual(stored?.pair.accessToken, "test-access-2")
        let signIn = try await keychainStore.signInState(for: key())
        XCTAssertEqual(signIn, .signedIn(email: email))
    }

    // MARK: - AC-09 a temporary failure keeps the session

    func testRenewalServiceUnavailableOnceIsRetriedAtOnceAndTheSessionStays() async throws {
        try await seed(access: expiredJWT)
        let renewed = "{\"accessToken\":\"test-access-2\",\"refreshToken\":\"test-refresh-2\"}"
        CardsRelayStubURLProtocol.stub(path: renewalPath, answers: [
            .response(status: 503, body: Data(CardsRelayGuideFixtures.errorServiceUnavailable.utf8)),
            .response(status: 200, body: Data(renewed.utf8)),
        ])
        let api = makeAPI()

        let state = try await api.checkSession()

        XCTAssertEqual(state, .active)
        XCTAssertEqual(CardsRelayStubURLProtocol.requests(forPath: renewalPath).count, 2, "the one retry was not sent")
        let stored = try await store.load(key())
        XCTAssertEqual(stored, CardsRelayStoredSession(
            pair: CardsRelaySessionPair(accessToken: "test-access-2", refreshToken: "test-refresh-2"),
            renewalStarted: false))
        assertOneCheckSessionLine()
    }

    /// A request the transport counts as never sent is not a presentation: the mark goes, the session stays, and a
    /// later check renews with the same refresh credential.
    func testRenewalThatWasNeverSentKeepsTheSessionWithoutTheMark() async throws {
        try await seed(access: expiredJWT)
        CardsRelayStubURLProtocol.stub(path: renewalPath, answer: .failure(.notConnectedToInternet))
        let api = makeAPI()

        await assertThrows(.connectionFailed) { _ = try await api.checkSession() }

        let stored = try await store.load(key())
        XCTAssertEqual(stored?.pair.refreshToken, "test-refresh-1", "the session is kept")
        XCTAssertEqual(stored?.renewalStarted, false, "the renewal mark stayed after a request that was never sent")

        stubRenewal()
        let state = try await api.checkSession()
        XCTAssertEqual(state, .active)
        let renewed = try await store.load(key())
        XCTAssertEqual(renewed?.pair.refreshToken, "test-refresh-2")
    }

    func testRenewalTimedOutIsRetriedAtOnce() async throws {
        try await seed(access: expiredJWT)
        let renewed = "{\"accessToken\":\"test-access-2\",\"refreshToken\":\"test-refresh-2\"}"
        CardsRelayStubURLProtocol.stub(path: renewalPath, answers: [
            .failure(.timedOut),
            .response(status: 200, body: Data(renewed.utf8)),
        ])
        let api = makeAPI()

        let state = try await api.checkSession()

        XCTAssertEqual(state, .active)
        XCTAssertEqual(CardsRelayStubURLProtocol.requests(forPath: renewalPath).count, 2)
    }

    // MARK: - AC-10 an ended session

    func testRenewalRefusedEndsTheSessionAndThrowsAuthInvalid() async throws {
        try await seed(access: expiredJWT)
        CardsRelayStubURLProtocol.stub(path: renewalPath, status: 401, body: CardsRelayGuideFixtures.errorAuthInvalid)
        let api = makeAPI()
        await assertThrows(.authInvalid) { _ = try await api.checkSession() }
        let stored = try await store.load(key())
        XCTAssertNil(stored, "the session is ended")
        assertOneCheckSessionLine()
    }

    func testRenewalAndItsRetryBothUnavailableEndTheSession() async throws {
        try await seed(access: expiredJWT)
        let unavailable = CardsRelayStubURLProtocol.Answer.response(
            status: 503, body: Data(CardsRelayGuideFixtures.errorServiceUnavailable.utf8))
        CardsRelayStubURLProtocol.stub(path: renewalPath, answers: [unavailable, unavailable])
        let api = makeAPI()

        await assertThrows(.renewalAbandoned) { _ = try await api.checkSession() }

        XCTAssertEqual(CardsRelayStubURLProtocol.requests(forPath: renewalPath).count, 2)
        let stored = try await store.load(key())
        XCTAssertNil(stored, "the session is ended")
        assertOneCheckSessionLine()
    }

    func testRenewalStartedMarkOnLoadEndsTheSessionAndThrowsRenewalAbandoned() async throws {
        try await seed(access: validJWT, marked: true)
        let api = makeAPI()
        await assertThrows(.renewalAbandoned) { _ = try await api.checkSession() }
        assertNoRequest()
        let stored = try await store.load(key())
        XCTAssertNil(stored, "the session is ended")
        assertOneCheckSessionLine()
    }
}
