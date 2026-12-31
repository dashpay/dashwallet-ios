//
//  Created by tkhp
//  Copyright © 2022 Dash Core Group. All rights reserved.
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

import AuthenticationServices
import CryptoKit
import Foundation

// MARK: - CBAuth
extension Notification.Name {
    static let userDidChangeNotification: Notification.Name = .init(rawValue: "userDidChangeNotification")
}

typealias UserDidChangeListenerHandle = AnyObject
typealias UserDidChangeListenerBlock = (CBUser?) -> Void

// MARK: - CBAuth

class CBAuth {
    public var currentUser: CBUser? {
        didSet {
            if currentUser != oldValue {
                DispatchQueue.main.async {
                    NotificationCenter.default.post(name: .userDidChangeNotification, object: self)
                }
            }
        }
    }

    /// Grows at every session boundary: sign-out and sign-in. A request that
    /// started under an older value belongs to an ended session and stores nothing.
    private(set) var sessionGeneration = 0

    /// Grows on every sign-out, which cancels a sign-in still in progress.
    private var signOutCount = 0

    /// The sign-in in progress, and the sign-out count it started under.
    private var signInAttempt: (task: Task<Void, Swift.Error>, signOuts: Int)?

    /// Runs at every session boundary, also with no user, so that whatever an
    /// earlier session left behind is dropped.
    var onSessionEnd: (@MainActor () -> Void)?

    /// The revoke started last; nothing in the app waits for it.
    private(set) var lastRevoke: Task<Void, Never>?

    /// Shows Coinbase's sign-in page and returns the URL it redirects to.
    var webAuthentication: @MainActor (URL, ASWebAuthenticationPresentationContextProviding) async throws -> URL = CBAuth.openWebAuthentication

    private var httpClient: CoinbaseAPI { CoinbaseAPI.shared }
    private lazy var userManager = CBUserManager()

    /// What the keychain holds: the tokens and the send limit.
    private var storedState: String?

    private var listeners: [UserDidChangeListenerHandle] = []

    init() {
        currentUser = userManager.storedUser
        storedState = currentUser.map(Self.state(of:))

        guard currentUser != nil else {
            return
        }

        Task {
            try await refreshUserToken()
            try await refreshAccount()
        }
    }

    /// One sign-in runs at a time: a second call joins the one in progress, so two
    /// token exchanges never race for the session.
    @MainActor
    public func signIn(with presentationContext: ASWebAuthenticationPresentationContextProviding) async throws {
        if let running = signInAttempt, running.signOuts == signOutCount {
            return try await running.task.value
        }

        let signOuts = signOutCount
        let task = Task { @MainActor in
            try await performSignIn(with: presentationContext, signOutsAtStart: signOuts)
        }
        signInAttempt = (task, signOuts)
        defer {
            if signInAttempt?.task == task {
                signInAttempt = nil
            }
        }
        try await task.value
    }

    @MainActor
    private func performSignIn(with presentationContext: ASWebAuthenticationPresentationContextProviding,
                               signOutsAtStart: Int) async throws {
        let request = CBAuthorizationRequest()

        let callbackURL = try await webAuthentication(request.url, presentationContext)
        let code = try request.code(from: callbackURL)

        let token = try await authorize(with: code, codeVerifier: request.codeVerifier)
        let tokenService = CBSecureTokenService(accessToken: token.accessToken,
                                                refreshToken: token.refreshToken,
                                                accessTokenExpirationDate: token.expirationDate)

        guard signOutsAtStart == signOutCount else {
            DWLogger.log("Coinbase: sign-in dropped, signed out while it was in progress")
            revoke { try await tokenService.revokeAccessToken() }
            throw Coinbase.Error.userSessionRevoked
        }

        if let previous = clearSession() {
            revoke { try await previous.revokeAccessToken() }
        }

        let user = CBUser(tokenService: tokenService)
        currentUser = user
        save(user: user)
    }

    @MainActor
    private static func openWebAuthentication(_ url: URL,
                                              presentationContext: ASWebAuthenticationPresentationContextProviding) async throws -> URL {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URL, Swift.Error>) in
            var didResume = false

            func resumeOnce(_ result: Result<URL, Swift.Error>) {
                guard !didResume else { return }
                didResume = true
                continuation.resume(with: result)
            }

            let authenticationSession = ASWebAuthenticationSession(url: url,
                                                                   callbackURLScheme: Coinbase.callbackURLScheme) { callbackURL, error in
                guard error == nil, let callbackURL else {
                    resumeOnce(.failure(Coinbase.Error.authFailed(.failedToRetrieveCode)))
                    return
                }
                resumeOnce(.success(callbackURL))
            }

            authenticationSession.presentationContextProvider = presentationContext
            authenticationSession.prefersEphemeralWebBrowserSession = true

            if !authenticationSession.start() {
                resumeOnce(.failure(Coinbase.Error.authFailed(.failedToStartAuthSession)))
            }
        }
    }

    func authorize(with code: String, codeVerifier: String) async throws -> CoinbaseTokenResponse {
        try await httpClient.request(.getToken(code, codeVerifier: codeVerifier))
    }

    @MainActor
    public func signOut() async throws {
        signOutCount += 1
        if let user = clearSession() {
            revoke { try await user.revokeAccessToken() }
        }
    }

    /// The one place a session ends. Returns the user it ended, if any.
    @MainActor
    private func clearSession() -> CBUser? {
        let user = currentUser
        if user != nil {
            DWLogger.log("Coinbase: session ended")
        }
        sessionGeneration += 1
        currentUser = nil
        save(user: nil)
        onSessionEnd?()
        return user
    }

    /// Ends the session only if `token` is still its access token once a refresh
    /// in flight has landed. Unlike a sign-out, it leaves a sign-in in progress
    /// alone.
    @MainActor
    func endRevokedSession(answeredFor token: String) async {
        guard let user = currentUser else { return }
        await user.waitForTokenRefresh()
        guard currentUser === user, user.accessToken == token else { return }
        endRevoked()
    }

    @MainActor
    private func endRevoked() {
        DWLogger.log("Coinbase: session revoked by Coinbase")
        if let user = clearSession() {
            revoke { try await user.revokeAccessToken() }
        }
    }

    /// Not awaited: signing out does not depend on the network.
    private func revoke(_ request: @escaping () async throws -> Void) {
        lastRevoke = Task.detached(priority: .userInitiated) {
            do {
                try await request()
                DWLogger.log("Coinbase: token revoke sent")
            } catch {
                DWLogger.log("Coinbase: token revoke failed: \(type(of: error))")
            }
        }
    }

    public func addUserDidChangeListener(_ listener: @escaping UserDidChangeListenerBlock) -> UserDidChangeListenerHandle {
        let handle = NotificationCenter.default.addObserver(forName: .userDidChangeNotification, object: self, queue: .main) { notification in
            guard let auth = notification.object as? CBAuth else { return }
            listener(auth.currentUser)
        }
        listeners.append(handle)

        DispatchQueue.main.async { [weak self] in
            listener(self?.currentUser)
        }
        return handle
    }

    public func removeUserDidChangeListener(handle: UserDidChangeListenerHandle) {
        listeners.removeAll(where: { $0 === handle })
    }
}

// MARK: SecureTokenProvider

extension CBAuth {
    var accessToken: String? {
        currentUser?.accessToken
    }
}

extension CBAuth {
    @MainActor
    func refreshUserToken() async throws {
        guard let user = currentUser else {
            throw Coinbase.Error.general(.noActiveUser)
        }

        do {
            try await user.refreshAccessToken()
            // Every request comes through here; write only what the keychain lacks.
            guard currentUser === user, Self.state(of: user) != storedState else { return }
            save(user: user)
        } catch Coinbase.Error.userSessionRevoked {
            // The refused refresh speaks for this user's tokens.
            guard currentUser === user else { return }
            endRevoked()
        }
    }

    @MainActor
    func refreshAccount() async throws {
        guard let user = currentUser else {
            throw Coinbase.Error.general(.noActiveUser)
        }

        try await user.refreshUser()
        guard currentUser === user else { return }
        save(user: user)
    }

    private static func state(of user: CBUser) -> String {
        "\(user.accessToken)|\(user.refreshToken)|\(user.sendLimit)|\(user.sendLimitCurrency)"
    }

    @discardableResult
    private func save(user: CBUser?) -> Bool {
        // Read before the write: an answer landing in between is then written next time.
        let state = user.map(Self.state(of:))
        let saved = user.map { userManager.store(user: $0) } ?? userManager.removeUser()
        if saved {
            storedState = state
        } else {
            DWLogger.log("Coinbase: could not \(user == nil ? "remove" : "store") the user in the keychain")
        }
        return saved
    }
}

// MARK: - CBAuthorizationRequest

/// One sign-in attempt: the `state` its callback must repeat and the PKCE
/// verifier its code is exchanged with.
struct CBAuthorizationRequest {
    let state = CBAuthorizationRequest.randomToken()
    let codeVerifier = CBAuthorizationRequest.randomToken()

    var url: URL {
        var urlComponents = URLComponents()
        urlComponents.scheme = "https"
        urlComponents.host = "login.coinbase.com"
        urlComponents.path = "/oauth2/auth"
        urlComponents.queryItems = [
            URLQueryItem(name: "response_type", value: Coinbase.responseType),
            URLQueryItem(name: "client_id", value: Coinbase.clientID),
            URLQueryItem(name: "redirect_uri", value: Coinbase.redirectUri),
            URLQueryItem(name: "scope", value: Coinbase.scope),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "code_challenge", value: Self.codeChallenge(for: codeVerifier)),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
        ]

        guard let url = urlComponents.url else {
            fatalError("URL must be valid")
        }

        return url
    }

    /// The code from a callback that belongs to this attempt.
    func code(from callbackURL: URL) throws -> String {
        let queryItems = URLComponents(string: callbackURL.absoluteString)?.queryItems ?? []
        func value(_ name: String) -> String? {
            queryItems.first { $0.name == name }?.value
        }

        guard value("state") == state else {
            DWLogger.log("Coinbase: sign-in callback rejected, state does not match")
            throw Coinbase.Error.authFailed(.failedToRetrieveCode)
        }
        guard let code = value("code") else {
            throw Coinbase.Error.authFailed(.failedToRetrieveCode)
        }
        return code
    }

    static func codeChallenge(for verifier: String) -> String {
        base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
    }

    /// 32 random bytes as 43 URL-safe characters.
    private static func randomToken() -> String {
        var generator = SystemRandomNumberGenerator()
        return base64URL(Data((0..<32).map { _ in UInt8.random(in: .min ... .max, using: &generator) }))
    }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
