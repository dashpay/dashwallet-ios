//
//  CoinbaseSessionEndTests.swift
//  DashWalletTests
//
//  Copyright © 2026 Dash Core Group. All rights reserved.
//

import AuthenticationServices
import Moya
import XCTest
@testable import dashpay

/// A Coinbase sign-in accepts only its own callback, and once a session ends
/// its tokens are revoked and nothing started for it writes, restores or ends
/// any session.
@MainActor
final class CoinbaseSessionEndTests: XCTestCase {
    private var originalAPI: CoinbaseAPI!
    private var server: CoinbaseStubServer!
    private var provider: CoinbaseSessionProvider!
    private var auth: CBAuth!

    override func setUp() async throws {
        // The tests run inside the app and clear its Coinbase data: never do
        // that to a real session. Tokens made here start with "refresh-".
        let stored = CBUserManager().storedUser
        try XCTSkipIf(stored.map { !$0.refreshToken.hasPrefix("refresh-") } ?? false,
                      "This install is linked to Coinbase")
        CBUserManager().removeUser()
        CBAccountManager.shared.removeAccount()

        server = CoinbaseStubServer()
        originalAPI = CoinbaseAPI.shared
        CoinbaseAPI.shared = CoinbaseAPI(provider: server.makeProvider { [weak self] in self?.auth?.accessToken })
        auth = CBAuth()
        provider = CoinbaseSessionProvider(auth: auth)
        CoinbaseAPI.initialize(with: provider)
    }

    override func tearDown() async throws {
        // Skipped in setUp: nothing was touched.
        guard originalAPI != nil else { return }
        // A revoke still running would reach the real API or the next test's stub.
        await auth.lastRevoke?.value
        CoinbaseAPI.shared = originalAPI
        CBUserManager().removeUser()
        CBAccountManager.shared.removeAccount()
        Self.coinbaseDefaults().keys.forEach { UserDefaults.standard.removeObject(forKey: $0) }
    }

    private static let userAccount = "coinbaseUserAccessKey"
    private static let addressKey = "maya.coinbase.depositAddress.v1.account-a.BTC:BTC"

    private static func coinbaseDefaults() -> [String: Any] {
        UserDefaults.standard.dictionaryRepresentation()
            .filter { $0.key == "coinbaseAccountKey" || $0.key.hasPrefix("maya.coinbase.depositAddress.") }
    }

    // MARK: Revoke

    func testSignOutRevokesTheSignedInToken() async throws {
        auth.currentUser = makeUser(token: "access-1")

        try await auth.signOut()

        XCTAssertNil(auth.currentUser)
        try await waitUntil { !self.server.revokes.isEmpty }
        let revoke = try XCTUnwrap(server.revokes.first)
        XCTAssertEqual(server.revokes.count, 1)
        XCTAssertEqual(revoke.form["token"], "access-1")
        XCTAssertEqual(revoke.form["client_id"], Coinbase.clientID)
        XCTAssertEqual(revoke.form["client_secret"], Coinbase.clientSecret)
        XCTAssertEqual(revoke.authorization, "Bearer access-1")
    }

    func testRevokingAnExpiredTokenRevokesAFreshOne() async throws {
        let tokens = CBSecureTokenService(accessToken: "access-1", refreshToken: "refresh-access-1",
                                          accessTokenExpirationDate: Date(timeIntervalSinceNow: -60))
        server.issuedToken = "access-2"

        try await tokens.revokeAccessToken()

        XCTAssertEqual(server.revokes.map { $0.form["token"] }, ["access-2"])
    }

    func testARevokeJoiningALateRefreshStillRevokesAFreshToken() async throws {
        let tokens = CBSecureTokenService(accessToken: "access-1", refreshToken: "refresh-access-1",
                                          accessTokenExpirationDate: Date(timeIntervalSinceNow: -60))
        server.issuedToken = "access-2"
        server.tokenDelay = 1

        let refresh = _Concurrency.Task { try? await tokens.refreshAccessToken() }
        try await waitUntil { !self.server.tokenRequests.isEmpty }
        try await tokens.revokeAccessToken()
        _ = await refresh.value

        XCTAssertEqual(server.revokes.map { $0.form["token"] }, ["access-2"])
        XCTAssertEqual(server.tokenRequests.count, 1)
    }

    func testSignOutDoesNotWaitForTheRevoke() async throws {
        auth.currentUser = makeUser(token: "access-1")
        server.revokeDelay = 2
        let start = Date()

        try await auth.signOut()

        XCTAssertNil(auth.currentUser)
        XCTAssertLessThan(Date().timeIntervalSince(start), 1)
    }

    func testPaymentMethodsAnsweredAfterSignOutAreNotKept() async throws {
        auth.currentUser = makeUser(token: "access-1")
        let paymentMethods = PaymentMethods(authInterop: auth)
        server.paymentMethodsDelay = 1

        let request = _Concurrency.Task { try await paymentMethods.fetchPaymentMethods() }
        try await waitUntil { !self.server.paths.filter { $0.hasSuffix("payment_methods") }.isEmpty }
        try await auth.signOut()

        let result = await request.result
        XCTAssertThrowsError(try result.get())
    }

    func testDataStoredByAnOlderVersionIsDroppedOnce() throws {
        let suite = "CoinbaseSessionEndTests"
        let marker = try XCTUnwrap(UserDefaults(suiteName: suite))
        marker.removePersistentDomain(forName: suite)
        let accountKey = "coinbaseAccountKey"
        UserDefaults.standard.set("address-a", forKey: Self.addressKey)
        UserDefaults.standard.set(Data("account-a".utf8), forKey: accountKey)

        Coinbase.dropDataStoredByOlderVersions(marker)
        XCTAssertNil(UserDefaults.standard.string(forKey: Self.addressKey))
        XCTAssertNil(UserDefaults.standard.object(forKey: accountKey))

        UserDefaults.standard.set("address-b", forKey: Self.addressKey)
        UserDefaults.standard.set(Data("account-b".utf8), forKey: accountKey)
        Coinbase.dropDataStoredByOlderVersions(marker)
        XCTAssertEqual(UserDefaults.standard.string(forKey: Self.addressKey), "address-b")
        XCTAssertNotNil(UserDefaults.standard.object(forKey: accountKey))
        marker.removePersistentDomain(forName: suite)
    }

    func testARevokedSessionMintsNoNewTokens() async throws {
        let tokens = CBSecureTokenService(accessToken: "access-1", refreshToken: "refresh-access-1",
                                          accessTokenExpirationDate: Date(timeIntervalSinceNow: 100))
        try await tokens.revokeAccessToken()

        try await tokens.refreshAccessToken()

        XCTAssertTrue(server.tokenRequests.isEmpty)
    }

    func testARevokeThatFailsStillEndsTheSession() async throws {
        try await signIn()
        server.revokeFails = true

        try await auth.signOut()

        XCTAssertNil(auth.currentUser)
        XCTAssertNil(KeychainStore.data(account: Self.userAccount))
    }

    // MARK: Session boundaries

    func testSignOutRemovesTheStoredUser() async throws {
        try await signIn()
        XCTAssertNotNil(KeychainStore.data(account: Self.userAccount))

        try await auth.signOut()

        XCTAssertNil(KeychainStore.data(account: Self.userAccount))
    }

    func testSignOutWithNoUserDropsWhatAnEarlierSessionLeft() async throws {
        let service = try await serviceWithLeftovers()

        try await auth.signOut()

        XCTAssertNil(service.dashAccount)
        XCTAssertNil(UserDefaults.standard.string(forKey: Self.addressKey))
    }

    func testSignInDropsWhatAnEarlierSessionLeft() async throws {
        let service = try await serviceWithLeftovers()
        server.accountId = "account-b"

        try await signIn()
        let account = try await service.account(by: kDashAccount)

        XCTAssertEqual(account.accountId, "account-b")
        XCTAssertEqual(server.accountPaths.last, "/v2/accounts/\(kDashAccount)")
        XCTAssertNil(UserDefaults.standard.string(forKey: Self.addressKey))
    }

    func testSignInOverALiveSessionRevokesTheOldOne() async throws {
        auth.currentUser = makeUser(token: "access-old")

        try await signIn()

        try await waitUntil { !self.server.revokes.isEmpty }
        XCTAssertEqual(server.revokes.map { $0.form["token"] }, ["access-old"])
        XCTAssertNotNil(KeychainStore.data(account: Self.userAccount))
    }

    func testARevokedAnswerEndsTheSessionItWasGivenTo() async throws {
        auth.currentUser = makeUser(token: "access-1", expiresIn: 100)
        server.tokenIsRevoked = true

        try? await auth.refreshUserToken()

        XCTAssertNil(auth.currentUser)
    }

    func testASecondSignInStartedDuringTheFirstAlsoSucceeds() async throws {
        server.tokenDelay = 1
        auth.webAuthentication = { url, _ in Self.callback(code: "code-1", state: Self.query(url)["state"]) }

        let auth = auth!
        let first = _Concurrency.Task { try await auth.signIn(with: CoinbaseStubPresentation()) }
        try await waitUntil { self.server.tokenRequests.count == 1 }
        try await auth.signIn(with: CoinbaseStubPresentation())

        try await first.value
        XCTAssertNotNil(auth.currentUser)
        XCTAssertEqual(server.tokenRequests.count, 1)
        XCTAssertTrue(server.revokes.isEmpty)
    }

    func testARevokedAnswerToAnyRequestEndsTheSession() async throws {
        auth.currentUser = makeUser(token: "access-1")
        let paymentMethods = PaymentMethods(authInterop: auth)
        server.isRevokedRequest = { if case .activePaymentMethods = $0 { true } else { false } }

        _ = try? await paymentMethods.fetchPaymentMethods()

        XCTAssertNil(auth.currentUser)
    }

    func testARevokedAnswerStillEndsTheSessionWhenTheCallerRewritesTheError() async throws {
        auth.currentUser = makeUser(token: "access-1")
        let account = try await AccountService(authInterop: auth).account(by: kDashAccount)
        server.isRevokedRequest = { if case .createCoinbaseAccountAddress = $0 { true } else { false } }

        _ = try? await account.retrieveAddress()

        XCTAssertNil(auth.currentUser)
    }

    func testALateRevokedAnswerKeepsTheNewSession() async throws {
        auth.currentUser = makeUser(token: "access-1")
        let paymentMethods = PaymentMethods(authInterop: auth)
        server.isRevokedRequest = { if case .activePaymentMethods = $0 { true } else { false } }
        server.paymentMethodsDelay = 1

        let request = _Concurrency.Task { _ = try? await paymentMethods.fetchPaymentMethods() }
        try await waitUntil { !self.server.paths.filter { $0.hasSuffix("payment_methods") }.isEmpty }
        try await auth.signOut()
        let newUser = makeUser(token: "access-new")
        auth.currentUser = newUser
        await request.value

        XCTAssertTrue(auth.currentUser === newUser)
    }

    func testARevokedAnswerForARefreshedTokenKeepsTheSession() async throws {
        auth.currentUser = makeUser(token: "access-1", expiresIn: 100)
        server.tokenDelay = 1
        let auth = auth!
        let refresh = _Concurrency.Task { try? await auth.refreshUserToken() }
        try await waitUntil { !self.server.tokenRequests.isEmpty }

        // The old token's answer arrives while the refresh is still running.
        await auth.endRevokedSession(answeredFor: "access-1")
        _ = await refresh.value

        XCTAssertEqual(auth.currentUser?.accessToken, "access-issued")
    }

    func testAMissingDashAccountIsFetchedAgain() async throws {
        auth.currentUser = makeUser(token: "access-1")
        let service = AccountService(authInterop: auth)
        server.accountFails = true
        await service.restoreDashAccountIfMissing()
        XCTAssertNil(service.dashAccount)

        server.accountFails = false
        var seenByAScreen = false
        let observer = NotificationCenter.default.addObserver(forName: .accountDidChangeNotification, object: nil, queue: nil) { _ in
            seenByAScreen = seenByAScreen || service.dashAccount != nil
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        await service.restoreDashAccountIfMissing()
        XCTAssertTrue(seenByAScreen)

        XCTAssertEqual(service.dashAccount?.accountId, "account-a")
    }

    func testAUserTheKeychainRefusedToRemoveDoesNotComeBack() async throws {
        try await signIn()
        let refusing = CBUserManager(write: { _ in false })
        XCTAssertFalse(refusing.removeUser())

        XCTAssertNil(refusing.storedUser)
        XCTAssertNotNil(KeychainStore.data(account: Self.userAccount))

        XCTAssertNil(CBUserManager().storedUser)
        XCTAssertNil(KeychainStore.data(account: Self.userAccount))
    }

    func testTheSendLimitReachesTheKeychainWithoutATokenChange() async throws {
        try await signIn()
        _ = try await auth.currentUser?.fetchAuthInfo()
        XCTAssertEqual(auth.currentUser?.sendLimit, 5)

        try await auth.refreshUserToken()

        XCTAssertEqual(CBUserManager().storedUser?.sendLimit, 5)
    }

    func testPaymentMethodsAreFetchedAgainForANewSession() async throws {
        auth.currentUser = makeUser(token: "access-1")
        let paymentMethods = PaymentMethods(authInterop: auth)
        let first = try await paymentMethods.fetchPaymentMethods()
        XCTAssertEqual(first.map(\.id), ["method-a"])

        try await auth.signOut()
        auth.currentUser = makeUser(token: "access-2")
        server.paymentMethodId = "method-b"

        let methods = try await paymentMethods.fetchPaymentMethods()
        XCTAssertEqual(methods.map(\.id), ["method-b"])
    }

    func testAnAddressAnsweredForAnEndedSessionIsDropped() {
        let ended = Coinbase.shared.sessionGeneration - 1

        XCTAssertNil(ExchangeAddressProvider.cacheCoinbaseAddress("address-a", for: "TEST:TEST", requestedIn: ended))
        XCTAssertFalse(Self.coinbaseDefaults().values.contains { $0 as? String == "address-a" })
    }

    func testARevokedSessionDoesNotCancelTheSignInReplacingIt() async throws {
        auth.currentUser = makeUser(token: "access-old")
        let paymentMethods = PaymentMethods(authInterop: auth)
        server.isRevokedRequest = { if case .activePaymentMethods = $0 { true } else { false } }
        server.tokenDelay = 1
        auth.webAuthentication = { url, _ in Self.callback(code: "code-1", state: Self.query(url)["state"]) }

        let auth = auth!
        let signIn = _Concurrency.Task { try await auth.signIn(with: CoinbaseStubPresentation()) }
        try await waitUntil { !self.server.tokenRequests.isEmpty }
        _ = try? await paymentMethods.fetchPaymentMethods()
        XCTAssertNil(auth.currentUser)

        try await signIn.value
        XCTAssertEqual(auth.currentUser?.accessToken, "access-issued")
    }

    // MARK: Late answers

    func testRefreshLandingAfterSignOutIsRevokedAndNotStored() async throws {
        auth.currentUser = makeUser(token: "access-1", expiresIn: 100)
        server.issuedToken = "access-2"
        server.tokenDelay = 1

        let auth = auth!
        let refresh = _Concurrency.Task { try? await auth.refreshUserToken() }
        try await waitUntil { !self.server.tokenRequests.isEmpty }
        try await auth.signOut()
        _ = await refresh.value

        try await waitUntil { !self.server.revokes.isEmpty }
        XCTAssertEqual(server.revokes.map { $0.form["token"] }, ["access-2"])
        XCTAssertNil(auth.currentUser)
        XCTAssertNil(CBUserManager().storedUser)
    }

    func testRevokedAnswerForAnEndedSessionKeepsTheNewOne() async throws {
        auth.currentUser = makeUser(token: "access-1", expiresIn: 100)
        server.tokenIsRevoked = true
        server.tokenDelay = 1

        let auth = auth!
        let refresh = _Concurrency.Task { try? await auth.refreshUserToken() }
        try await waitUntil { !self.server.tokenRequests.isEmpty }
        try await auth.signOut()
        let newUser = makeUser(token: "access-new")
        auth.currentUser = newUser
        _ = await refresh.value

        XCTAssertTrue(auth.currentUser === newUser)
    }

    // MARK: Sign-in

    func testSignInSendsTheStateAndTheVerifierOfItsAttempt() async throws {
        var authorizeURL: URL?
        auth.webAuthentication = { url, _ in
            authorizeURL = url
            return Self.callback(code: "code-1", state: Self.query(url)["state"])
        }

        try await auth.signIn(with: CoinbaseStubPresentation())

        let query = Self.query(try XCTUnwrap(authorizeURL))
        let exchange = try XCTUnwrap(server.tokenRequests.first)
        XCTAssertEqual(exchange.form["code"], "code-1")
        XCTAssertEqual(query["code_challenge_method"], "S256")
        XCTAssertEqual(query["code_challenge"],
                       CBAuthorizationRequest.codeChallenge(for: try XCTUnwrap(exchange.form["code_verifier"])))
        XCTAssertNotNil(auth.currentUser)
    }

    func testCallbackWithoutTheAttemptStateIsRejected() async throws {
        var attempts = 0
        for state in [nil, "another-attempt"] {
            auth.webAuthentication = { _, _ in
                attempts += 1
                return Self.callback(code: "code-1", state: state)
            }

            do {
                try await auth.signIn(with: CoinbaseStubPresentation())
                XCTFail("Signed in with state \(state ?? "none")")
            } catch {}
        }

        XCTAssertEqual(attempts, 2)
        XCTAssertTrue(server.tokenRequests.isEmpty)
        XCTAssertNil(auth.currentUser)
    }

    func testSignOutDuringTheTokenExchangeStoresNothing() async throws {
        auth.webAuthentication = { url, _ in Self.callback(code: "code-1", state: Self.query(url)["state"]) }
        server.issuedToken = "access-2"
        server.tokenDelay = 1

        let auth = auth!
        let signIn = _Concurrency.Task { try await auth.signIn(with: CoinbaseStubPresentation()) }
        try await waitUntil { !self.server.tokenRequests.isEmpty }
        try await auth.signOut()

        let result = await signIn.result
        XCTAssertThrowsError(try result.get())
        try await waitUntil { !self.server.revokes.isEmpty }
        XCTAssertEqual(server.revokes.map { $0.form["token"] }, ["access-2"])
        XCTAssertNil(CBUserManager().storedUser)
    }

    func testSignInAsksOnlyForTheScopesTheAppUses() {
        XCTAssertEqual(Self.query(CBAuthorizationRequest().url)["scope"]?.split(separator: ",").map(String.init),
                       ["wallet:accounts:read", "wallet:user:read", "wallet:payment-methods:read", "wallet:buys:create",
                        "wallet:deposits:create", "wallet:transactions:send", "wallet:addresses:create"])
    }

    func testPKCEChallengeMatchesTheRFCExample() {
        XCTAssertEqual(CBAuthorizationRequest.codeChallenge(for: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"),
                       "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
    }

    // MARK: Sign-in screen

    func testTheLinkButtonWorksAgainAfterASignInEnds() {
        let screen = ServiceOverviewViewController.controller()
        screen.loadViewIfNeeded()
        let outcomes: [() -> Void] = [
            { screen.didSignIn() },
            { screen.signInDidFail(error: Coinbase.Error.authFailed(.failedToRetrieveCode)) },
        ]

        for finish in outcomes {
            screen.showActivityIndicator()
            finish()
            XCTAssertEqual((screen.actionButton as? UIView)?.isUserInteractionEnabled, true)
        }
    }

    func testASignInStartedAfterASignOutDoesNotJoinTheCancelledOne() async throws {
        auth.webAuthentication = { url, _ in Self.callback(code: "code-1", state: Self.query(url)["state"]) }
        server.tokenDelay = 1

        let auth = auth!
        let cancelled = _Concurrency.Task { try await auth.signIn(with: CoinbaseStubPresentation()) }
        try await waitUntil { !self.server.tokenRequests.isEmpty }
        try await auth.signOut()
        try await auth.signIn(with: CoinbaseStubPresentation())

        let result = await cancelled.result
        XCTAssertThrowsError(try result.get())
        XCTAssertNotNil(auth.currentUser)
        XCTAssertEqual(server.tokenRequests.count, 2)
    }

    func testARevokeIsStillSentWhenTheRefreshBeforeItFails() async throws {
        let tokens = CBSecureTokenService(accessToken: "access-1", refreshToken: "refresh-access-1",
                                          accessTokenExpirationDate: Date(timeIntervalSinceNow: -60))
        server.tokenFails = true

        try await tokens.revokeAccessToken()

        XCTAssertEqual(server.revokes.map { $0.form["token"] }, ["access-1"])
    }

    func testAUserStoredAfterARefusedRemovalIsKept() {
        XCTAssertFalse(CBUserManager(write: { _ in false }).removeUser())

        CBUserManager().store(user: makeUser(token: "access-2"))

        XCTAssertEqual(CBUserManager().storedUser?.accessToken, "access-2")
    }

    func testOneRestoreOfTheDashAccountRunsPerSession() async throws {
        auth.currentUser = makeUser(token: "access-1")
        let service = AccountService(authInterop: auth)
        server.accountDelay = 1

        let first = _Concurrency.Task { await service.restoreDashAccountIfMissing() }
        try await waitUntil { !self.server.accountPaths.isEmpty }
        await service.restoreDashAccountIfMissing()
        XCTAssertEqual(server.accountPaths.count, 1)

        // The ended session's fetch is still running and must not block this one.
        try await auth.signOut()
        auth.currentUser = makeUser(token: "access-2")
        await service.restoreDashAccountIfMissing()
        await first.value

        XCTAssertEqual(server.accountPaths.count, 2)
    }

    // MARK: Cached accounts

    func testAccountIsFetchedByNameAgainAfterItIsRemoved() async throws {
        auth.currentUser = makeUser(token: "access-1")
        let service = AccountService(authInterop: auth)
        _ = try await service.account(by: kDashAccount)

        service.removeStoredAccount()
        server.accountId = "account-b"
        let account = try await service.account(by: kDashAccount)

        XCTAssertEqual(account.accountId, "account-b")
        XCTAssertEqual(server.accountPaths.last, "/v2/accounts/\(kDashAccount)")
    }

    func testFetchesOfOneAccountThatOverlapShareOneRequest() async throws {
        auth.currentUser = makeUser(token: "access-1")
        let service = AccountService(authInterop: auth)
        server.accountDelay = 1

        let first = _Concurrency.Task { try await service.account(by: kDashAccount) }
        let second = _Concurrency.Task { try await service.account(by: kDashAccount) }
        let accounts = [try await first.value, try await second.value]

        // One answer, so there is no older one for the app to keep.
        XCTAssertEqual(server.accountPaths.count, 1)
        XCTAssertTrue(accounts[0] === accounts[1])
        XCTAssertTrue(service.dashAccount === accounts[0])
    }

    func testAFailedAccountFetchIsNotReused() async throws {
        auth.currentUser = makeUser(token: "access-1")
        let service = AccountService(authInterop: auth)
        server.accountFails = true
        _ = try? await service.account(by: kDashAccount)
        server.accountFails = false

        _ = try await service.account(by: kDashAccount)

        XCTAssertNotNil(service.dashAccount)
    }

    func testAccountAnsweredAfterSignOutIsNotStored() async throws {
        auth.currentUser = makeUser(token: "access-1")
        let service = AccountService(authInterop: auth)
        Coinbase.dropSessionData(atEverySessionEndOf: auth, accounts: service)
        server.accountDelay = 1

        let request = _Concurrency.Task { _ = try? await service.account(by: kDashAccount) }
        try await waitUntil { !self.server.accountPaths.isEmpty }
        try await auth.signOut()
        await request.value

        XCTAssertNil(CBAccountManager.shared.storedAccount(with: auth))
        XCTAssertNil(service.dashAccount)
    }

    // MARK: Helpers

    private func signIn() async throws {
        auth.webAuthentication = { url, _ in Self.callback(code: "code-1", state: Self.query(url)["state"]) }
        try await auth.signIn(with: CoinbaseStubPresentation())
    }

    /// A stored account and address with no signed-in user, wired as the app wires them.
    private func serviceWithLeftovers() async throws -> AccountService {
        auth.currentUser = makeUser(token: "access-old")
        let service = AccountService(authInterop: auth)
        _ = try await service.account(by: kDashAccount)
        auth.currentUser = nil
        UserDefaults.standard.set("address-a", forKey: Self.addressKey)
        Coinbase.dropSessionData(atEverySessionEndOf: auth, accounts: service)
        return service
    }

    private func makeUser(token: String, expiresIn: TimeInterval = 3600) -> CBUser {
        CBUser(tokenService: CBSecureTokenService(accessToken: token,
                                                  refreshToken: "refresh-\(token)",
                                                  accessTokenExpirationDate: Date(timeIntervalSinceNow: expiresIn)))
    }

    private static func query(_ url: URL) -> [String: String] {
        var values: [String: String] = [:]
        URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.forEach { values[$0.name] = $0.value }
        return values
    }

    private static func callback(code: String, state: String?) -> URL {
        var components = URLComponents(string: Coinbase.redirectUri)!
        components.queryItems = [URLQueryItem(name: "code", value: code)]
            + (state.map { [URLQueryItem(name: "state", value: $0)] } ?? [])
        return components.url!
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = Date(timeIntervalSinceNow: 5)
        while !condition() {
            guard Date() < deadline else {
                XCTFail("Timed out")
                return
            }
            try await _Concurrency.Task.sleep(nanoseconds: 20_000_000)
        }
    }
}

// MARK: - CoinbaseStubPresentation

private final class CoinbaseStubPresentation: NSObject, ASWebAuthenticationPresentationContextProviding {
    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        ASPresentationAnchor()
    }
}

// MARK: - CoinbaseSessionProvider

private final class CoinbaseSessionProvider: CoinbaseAPIAccessTokenProvider {
    private let auth: CBAuth

    init(auth: CBAuth) {
        self.auth = auth
    }

    var accessToken: String? { auth.accessToken }
    func endRevokedSession(answeredFor token: String) async {
        await auth.endRevokedSession(answeredFor: token)
    }

    func refreshTokenIfNeeded() async throws {
        try await auth.refreshTokenIfNeeded()
    }
}

// MARK: - CoinbaseStubServer

/// Answers the Coinbase API from memory and records what was sent.
private final class CoinbaseStubServer: PluginType {
    struct Sent {
        let path: String
        let form: [String: String]
        let authorization: String?
    }

    var issuedToken = "access-issued"
    var tokenIsRevoked = false
    var tokenFails = false
    var revokeFails = false
    /// The requests answered "revoked". Never all of them: a new `CBUser` asks
    /// for its own info.
    var isRevokedRequest: (CoinbaseEndpoint) -> Bool = { _ in false }
    var accountFails = false
    var paymentMethodId = "method-a"
    var revokeDelay: TimeInterval = 0
    var paymentMethodsDelay: TimeInterval = 0
    var tokenDelay: TimeInterval = 0
    var accountDelay: TimeInterval = 0
    var accountId = "account-a"

    private let lock = NSLock()
    private var sent: [Sent] = []

    private var requests: [Sent] {
        lock.lock()
        defer { lock.unlock() }
        return sent
    }

    var revokes: [Sent] { requests.filter { $0.path == "/oauth2/revoke" } }
    var tokenRequests: [Sent] { requests.filter { $0.path == "/oauth2/token" } }
    var paths: [String] { requests.map(\.path) }
    var accountPaths: [String] { requests.map(\.path).filter { $0.hasPrefix("/v2/accounts") } }

    func willSend(_ request: RequestType, target: TargetType) {
        guard let urlRequest = request.request, let url = urlRequest.url else { return }

        var form: [String: String] = [:]
        if let body = urlRequest.httpBody, let text = String(data: body, encoding: .utf8) {
            var components = URLComponents()
            components.percentEncodedQuery = text
            components.queryItems?.forEach { form[$0.name] = $0.value }
        }

        lock.lock()
        defer { lock.unlock() }
        sent.append(Sent(path: url.path,
                         form: form,
                         authorization: urlRequest.value(forHTTPHeaderField: "Authorization")))
    }

    /// `accessToken` is what the app's provider puts into a bearer request.
    func makeProvider(accessToken: @escaping () -> String?) -> MoyaProvider<CoinbaseEndpoint> {
        MoyaProvider<CoinbaseEndpoint>(
            endpointClosure: { [unowned self] target in
                let (status, body) = answer(to: target)
                return Endpoint(url: URL(target: target).absoluteString,
                                sampleResponseClosure: { .networkResponse(status, Data(body.utf8)) },
                                method: target.method,
                                task: target.task,
                                httpHeaderFields: target.headers)
            },
            stubClosure: { [unowned self] target in
                let delay: TimeInterval
                switch target {
                case .getToken, .refreshToken: delay = tokenDelay
                case .account: delay = accountDelay
                case .revokeToken: delay = revokeDelay
                case .activePaymentMethods: delay = paymentMethodsDelay
                default: delay = 0
                }
                return delay > 0 ? .delayed(seconds: delay) : .immediate
            },
            plugins: [AccessTokenPlugin { _ in accessToken() ?? "" }, self])
    }

    private func answer(to target: CoinbaseEndpoint) -> (Int, String) {
        if isRevokedRequest(target) {
            return (401, #"{"errors":[{"id":"revoked_token","message":"revoked"}]}"#)
        }
        if accountFails, case .account = target {
            return (500, "{}")
        }
        switch target {
        case .getToken, .refreshToken:
            if tokenFails {
                return (500, "{}")
            }
            if tokenIsRevoked {
                return (401, #"{"errors":[{"id":"revoked_token","message":"revoked"}]}"#)
            }
            return (200, """
            {"access_token":"\(issuedToken)","refresh_token":"refresh-\(issuedToken)","expires_in":3600}
            """)
        case .account:
            return (200, """
            {"data":{"id":"\(accountId)","name":"DASH","primary":true,"type":"wallet",
            "currency":{"code":"DASH","name":"Dash","color":"#000000","exponent":8,"type":"crypto"},
            "balance":{"amount":"1.0","currency":"DASH"},"resource":"account",
            "resource_path":"/v2/accounts/\(accountId)","allow_deposits":true,"allow_withdrawals":true}}
            """)
        case .userAuthInformation:
            return (200, """
            {"data":{"method":"oauth","scopes":[],"oauth_meta":{"send_limit_amount":"5",
            "send_limit_currency":"USD","send_limit_period":"day"}}}
            """)
        case .revokeToken:
            return (revokeFails ? 500 : 200, "{}")
        case .activePaymentMethods:
            return (200, """
            {"payment_methods":[{"id":"\(paymentMethodId)","type":"ACH","name":"Bank","currency":"USD",
            "verified":true,"allow_buy":true,"allow_sell":true,"allow_deposit":true,"allow_withdraw":true}]}
            """)
        default:
            return (200, "{}")
        }
    }
}
