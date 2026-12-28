//
//  CardsRelaySignInLogTests.swift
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

/// The live Keychain seam whose deletes fail while switched on.
private final class SwitchableDeleteKeychain: @unchecked Sendable {
    struct Failure: Error { }

    private let lock = NSLock()
    private var failDelete = false

    func setFailingDelete(_ enabled: Bool) {
        lock.lock()
        defer { lock.unlock() }
        failDelete = enabled
    }

    private var deleteFails: Bool {
        lock.lock()
        defer { lock.unlock() }
        return failDelete
    }

    var seam: CardsRelayKeychain {
        let live = CardsRelayKeychain.live
        return CardsRelayKeychain(
            read: { service, account in try live.read(service, account) },
            add: { service, account, data in try live.add(service, account, data) },
            delete: { [self] service, account in
                if deleteFails { throw Failure() }
                try live.delete(service, account)
            },
            accounts: { service in try live.accounts(service) }
        )
    }
}

/// The CardsRelay log lines of whole sign-in, new-code, check, sign-out and wipe journeys, written through the
/// default sinks (client, coordinator, store and repository all reach `DWLogger`) and read back from one
/// `DDLog` capture: one outcome line per request and per sign-out, none for a step refused before anything is
/// sent, and no email, login code, credential, wallet id or record id in any line (AC-16).
@MainActor
final class CardsRelaySignInLogTests: XCTestCase {
    private static let installSweptKey = "cardsRelaySession.v1.installSwept"
    private static let prefix = CardsRelayLog.prefix

    private let wallet = Data(repeating: 0xA1, count: 32)
    private let email = "reader-log@example.invalid"
    private let wrongCode = "654321"
    private let rightCode = "123456"
    private let issuedPair = "{\"accessToken\":\"test-access-1\",\"refreshToken\":\"test-refresh-1\"}"
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private var service = ""
    private var suiteName = ""
    private var defaults = UserDefaults.standard
    private var keychain = SwitchableDeleteKeychain()
    private var store: KeychainCardsRelaySessionStore?
    private var secrets: [String] = []

    override func setUp() {
        super.setUp()
        let id = UUID().uuidString
        service = "org.dash.cardsrelay.session.signinlog-\(id)"
        suiteName = service
        defaults = UserDefaults(suiteName: suiteName) ?? .standard
        defaults.set(true, forKey: Self.installSweptKey)
        keychain = SwitchableDeleteKeychain()
        store = KeychainCardsRelaySessionStore(service: service, defaults: defaults, keychain: keychain.seam)
        secrets = [email, wrongCode, rightCode, walletHex, "Fixture refusal text 7f3a",
                   "test-access-1", "test-refresh-1", "test-access-2", "test-refresh-2"]
        CardsRelayStubURLProtocol.reset()
        CardsRelayStubURLProtocol.stub(path: "/login", status: 202, body: "{\"expiresIn\": 600}")
    }

    override func tearDown() {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service]
        SecItemDelete(query as CFDictionary)
        defaults.removePersistentDomain(forName: suiteName)
        CardsRelayStubURLProtocol.reset()
        store = nil
        super.tearDown()
    }

    // MARK: - Helpers

    private var sessionStore: KeychainCardsRelaySessionStore {
        guard let store else { preconditionFailure("setUp creates the store") }
        return store
    }

    private var walletHex: String { wallet.map { String(format: "%02x", $0) }.joined() }

    private func key(_ network: WalletEnvironment.NetworkKind = .testnet) -> CardsRelaySessionKey {
        CardsRelaySessionKey(walletId: wallet, network: network)
    }

    private func makeAPI(store target: KeychainCardsRelaySessionStore? = nil)
        -> (api: CardsRelayAPI, store: KeychainCardsRelaySessionStore) {
        let used = target ?? sessionStore
        let transport = CardsRelayTransport(configuration: CardsRelayStubURLProtocol.makeConfiguration())
        let fixedNow = now
        let coordinators = CardsRelaySessionCoordinators(store: used, clock: CardsRelayClock(now: { fixedNow }),
                                                         transport: transport)
        let context = FixedCallContext(walletId: wallet, network: .testnet)
        return (CardsRelayAPI(callContext: context, coordinators: coordinators, transport: transport,
                              wallClock: { fixedNow }), used)
    }

    private func makeRepository(store target: KeychainCardsRelaySessionStore? = nil) -> CardsRelayRepository {
        let built = makeAPI(store: target)
        return CardsRelayRepository(api: built.api, store: built.store,
                                    callContext: FixedCallContext(walletId: wallet, network: .testnet))
    }

    private func jwt(exp: Double) -> String {
        func segment(_ object: [String: Any]) -> String {
            let data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
            return data.base64EncodedString()
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
        }
        return "\(segment(["alg": "HS256", "typ": "JWT"])).\(segment(["sub": "test-subject", "exp": exp])).test-sig"
    }

    /// A signed-in record written the way a verified code writes it. Its tokens and record id join the secrets.
    private func seedSignedIn(_ network: WalletEnvironment.NetworkKind = .testnet,
                              access: String = "test-access-seed", refresh: String = "test-refresh-seed") async throws {
        await sessionStore.stageEmail(email, for: key(network))
        let pair = CardsRelaySessionPair(accessToken: access, refreshToken: refresh)
        try await sessionStore.save(pair, for: key(network))
        secrets += [access, refresh]
        try collectRecordIds()
    }

    private func collectRecordIds() throws {
        for account in try CardsRelayKeychain.live.accounts(service) {
            guard let data = try CardsRelayKeychain.live.read(service, account),
                  let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let recordId = json["recordId"] as? String else { continue }
            secrets.append(recordId)
        }
    }

    /// Every CardsRelay line the DWLogger wrote while `body` ran and the work it started settled.
    private func capturedLines(_ body: () async throws -> Void) async rethrows -> [String] {
        let capture = CapturingLogger(marker: Self.prefix)
        DDLog.add(capture, with: .all)
        defer { DDLog.remove(capture) }
        try await body()
        try? await Task.sleep(nanoseconds: 400_000_000)
        DDLog.flushLog()
        // A line written through AppLogger carries its thread, category and level tag before the prefix.
        return capture.texts.map { text in
            text.range(of: Self.prefix).map { String(text[$0.upperBound...]) } ?? text
        }
    }

    private func assertNoSecrets(_ lines: [String], file: StaticString = #filePath, line: UInt = #line) {
        for text in lines {
            for secret in secrets {
                XCTAssertFalse(text.contains(secret), "a log line leaks a secret: \(text)", file: file, line: line)
            }
        }
    }

    private func assertLines(_ lines: [String], _ expected: [String], file: StaticString = #filePath,
                             line: UInt = #line) {
        XCTAssertEqual(lines.count, expected.count, "lines: \(lines)", file: file, line: line)
        for (index, prefix) in expected.enumerated() where index < lines.count {
            XCTAssertTrue(lines[index].hasPrefix(prefix), "line \(index) is \(lines[index]), expected \(prefix)",
                          file: file, line: line)
        }
        assertNoSecrets(lines, file: file, line: line)
    }

    // MARK: - Sign in

    /// Code sent, wrong code, new code, accepted: four requests, four lines in request order.
    func testSignInJourneyWritesOneOutcomeLinePerRequest() async throws {
        CardsRelayStubURLProtocol.stub(path: "/verify-email", answers: [
            .response(status: 400, body: Data(CardsRelayGuideFixtures.errorCodeInvalid.utf8)),
            .response(status: 200, body: Data(issuedPair.utf8)),
        ])
        let repository = makeRepository()

        let lines = try await capturedLines {
            _ = try await repository.login(email: email)
            _ = try? await repository.verifyEmail(code: wrongCode)
            _ = try await repository.login(email: email)
            _ = try await repository.verifyEmail(code: rightCode)
        }
        try collectRecordIds()

        assertLines(lines, [
            "call=sendLoginCode network=testnet outcome=success",
            "call=verifyLoginCode network=testnet outcome=codeInvalid",
            "call=sendLoginCode network=testnet outcome=success",
            "call=verifyLoginCode network=testnet outcome=success",
        ])
        assertNoSecrets(lines)
        XCTAssertEqual(CardsRelayStubURLProtocol.requests.count, 4)
    }

    // MARK: - Local refusals

    /// A bad email and a 5-digit code are refused on the screen: nothing is sent and nothing is written.
    func testLocalRefusalsWriteNoLineAndSendNothing() async throws {
        let repository = makeRepository()
        let emailModel = DashSpendUserAuthViewModel(provider: .cardsRelay, screenType: .signIn, repository: repository)
        let codeModel = DashSpendUserAuthViewModel(provider: .cardsRelay, screenType: .otp, email: email,
                                                   repository: repository)

        let lines = await capturedLines {
            emailModel.input = "not-an-email"
            emailModel.onContinue()
            codeModel.input = "12345"
            codeModel.onContinue()
        }

        XCTAssertFalse(emailModel.isContinueEnabled)
        XCTAssertFalse(codeModel.isContinueEnabled)
        assertLines(lines, [])
        XCTAssertEqual(CardsRelayStubURLProtocol.requests.count, 0)
    }

    /// A repository-level refusal before anything is sent: `verifyEmail` with no code step started.
    func testVerifyWithoutAnAskedCodeWritesNoLine() async throws {
        let repository = makeRepository()

        let lines = await capturedLines { _ = try? await repository.verifyEmail(code: rightCode) }

        assertLines(lines, [])
        XCTAssertEqual(CardsRelayStubURLProtocol.requests.count, 0)
    }

    // MARK: - Login while signed in

    func testLoginRefusedWhileSignedInWritesOneRepositoryLineAndNoEmail() async throws {
        try await seedSignedIn()
        let repository = makeRepository()

        let lines = try await capturedLines { _ = try await repository.login(email: email) }

        assertLines(lines, ["call=login outcome=skippedSignedIn"])
        XCTAssertEqual(CardsRelayStubURLProtocol.requests.count, 0)
    }

    // MARK: - Check

    func testCheckWithActiveSessionWritesOneCheckSessionLineAndSendsNothing() async throws {
        try await seedSignedIn(access: jwt(exp: now.timeIntervalSince1970 + 600))
        let repository = makeRepository()

        let lines = try await capturedLines { try await repository.checkSession() }

        assertLines(lines, ["call=checkSession network=testnet outcome=success"])
        XCTAssertEqual(CardsRelayStubURLProtocol.requests.count, 0)
    }

    /// The renewal is a request of its own, so its `refreshToken` line comes before the check's line.
    func testCheckThatRenewsWritesTheRenewalLineAndTheCheckSessionLine() async throws {
        try await seedSignedIn(access: jwt(exp: now.timeIntervalSince1970 - 60))
        CardsRelayStubURLProtocol.stub(path: "/refresh-token", status: 200,
                                       body: "{\"accessToken\":\"test-access-2\",\"refreshToken\":\"test-refresh-2\"}")
        let repository = makeRepository()

        let lines = try await capturedLines { try await repository.checkSession() }

        assertLines(lines, [
            "call=refreshToken network=testnet outcome=success",
            "call=checkSession network=testnet outcome=success",
        ])
        XCTAssertEqual(CardsRelayStubURLProtocol.requests(forPath: "/refresh-token").count, 1)
    }

    func testCheckRefusedWritesTheRenewalLineAndTheCheckSessionLineWithTheRefusalKind() async throws {
        try await seedSignedIn(access: jwt(exp: now.timeIntervalSince1970 - 60))
        CardsRelayStubURLProtocol.stub(path: "/refresh-token", status: 401,
                                       body: CardsRelayGuideFixtures.errorAuthInvalid)
        let repository = makeRepository()

        let lines = await capturedLines { _ = try? await repository.checkSession() }

        assertLines(lines, [
            "call=refreshToken network=testnet outcome=",
            "call=checkSession network=testnet outcome=",
        ])
        XCTAssertFalse(lines.contains { $0.contains("outcome=success") }, "lines: \(lines)")
        XCTAssertEqual(CardsRelayStubURLProtocol.requests(forPath: "/refresh-token").count, 1)
    }

    // MARK: - Sign out

    /// The client's sign-out line, then the repository's `logout` line.
    func testSignOutWritesTheClientLineAndTheLogoutLine() async throws {
        try await seedSignedIn()
        let repository = makeRepository()

        let lines = await capturedLines { repository.logout() }

        assertLines(lines, [
            "call=signOut network=testnet outcome=success",
            "call=logout outcome=success",
        ])
        XCTAssertEqual(CardsRelayStubURLProtocol.requests.count, 0)
    }

    /// A delete that fails: the coordinator's two lines (the end failed, then the record is marked for a relaunch),
    /// the client's failure line and the logout line; the next launch's sweep then removes the retired item and
    /// writes its own line.
    func testFailedSignOutIsRetiredAndTheNextLaunchSweepRemovesIt() async throws {
        try await seedSignedIn()
        let repository = makeRepository()
        keychain.setFailingDelete(true)

        let lines = await capturedLines {
            repository.logout()
            try? await Task.sleep(nanoseconds: 400_000_000)
            keychain.setFailingDelete(false)
            let relaunched = KeychainCardsRelaySessionStore(service: service, defaults: defaults,
                                                            keychain: keychain.seam)
            await CardsRelaySessionCleanup(api: makeAPI(store: relaunched).api, store: relaunched).sweepAtLaunch()
        }

        assertLines(lines, [
            "ending the session on sign-out failed",
            "ending the session's record failed, it is marked so a relaunch ends it",
            "call=signOut network=testnet outcome=sessionStoreFailed",
            "call=logout outcome=sessionStoreFailed",
            "sweep item removed",
        ])
        XCTAssertNil(try CardsRelayKeychain.live.accounts(service).first, "the sweep left the item behind")
    }

    // MARK: - Wipe

    func testWipeWritesOneClientSignOutLinePerNetwork() async throws {
        for network in WalletEnvironment.NetworkKind.allCases { try await seedSignedIn(network) }
        let cleanup = CardsRelaySessionCleanup(api: makeAPI().api, store: sessionStore)

        let lines = await capturedLines { await cleanup.signOutEverywhere(walletId: wallet) }

        XCTAssertEqual(lines.count, 4, "lines: \(lines)")
        for name in ["mainnet", "testnet", "devnet", "local"] {
            XCTAssertEqual(lines.filter { $0 == "call=signOut network=\(name) outcome=success" }.count, 1,
                           "lines: \(lines)")
        }
        assertNoSecrets(lines)
    }
}
