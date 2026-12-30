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

import Foundation

// MARK: - CBSecureTokenService

class CBSecureTokenService: Codable {
    private(set) var accessToken: String
    private(set) var refreshToken: String
    private(set) var accessTokenExpirationDate: Date

    private var httpClient: CoinbaseAPI { CoinbaseAPI.shared }
    /// Every Coinbase request routes through `refreshTokenIfNeeded`, so
    /// parallel requests reach this service at once; the actor keeps them to
    /// one refresh and owns the task this class cannot hold safely.
    private let tokenRefreshActor = TokenRefreshActor()
    /// Set when the session ends; a late request must not mint tokens after the revoke.
    private var isRevoked: Bool {
        get { revokedLock.withLock { revoked } }
        set { revokedLock.withLock { revoked = newValue } }
    }
    private let revokedLock = NSLock()
    private var revoked = false

    init(accessToken: String, refreshToken: String, accessTokenExpirationDate: Date) {
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.accessTokenExpirationDate = accessTokenExpirationDate
    }

    var hasValidAccessToken: Bool {
        Date() < accessTokenExpirationDate
    }

    func refreshAccessToken() async throws {
        guard !isRevoked else { return }

        if hasValidAccessToken &&
            accessTokenExpirationDate.timeIntervalSince1970 - Date().timeIntervalSince1970 > 300 {
            return
        }

        try await tokenRefreshActor.refreshToken(label: "Coinbase") { [weak self] in
            // Registered in the actor before this runs, so a revoke that finds the
            // flag unset here joins this refresh.
            guard let self, !self.isRevoked else { return }
            try await self.requestNewTokens()
        }
    }

    /// Returns once a refresh already running has stored its tokens.
    func waitForRefresh() async {
        await tokenRefreshActor.waitForRunningRefresh()
    }

    /// Revoking an access token also invalidates its refresh token, so this
    /// revokes the newest pair: it waits for a refresh already running, and
    /// refreshes an expired token first.
    func revokeAccessToken() async throws {
        isRevoked = true

        // None starts a request after this wait, so only the line below can
        // still mint tokens.
        await waitForRefresh()

        if !hasValidAccessToken {
            do {
                try await requestNewTokens()
            } catch {
                DWLogger.log("Coinbase: refresh before revoke failed: \(type(of: error))")
            }
        }

        try await httpClient.request(.revokeToken(token: accessToken))
    }

    private func requestNewTokens() async throws {
        let result: CoinbaseTokenResponse = try await httpClient.request(.refreshToken(refreshToken: refreshToken))
        accessToken = result.accessToken
        refreshToken = result.refreshToken
        accessTokenExpirationDate = result.expirationDate
    }

    enum CodingKeys: String, CodingKey {
        case accessToken
        case refreshToken
        case accessTokenExpirationDate
    }
}

extension Task where Failure == Error {
    @discardableResult
    static func retrying(priority: TaskPriority? = nil, maxRetryCount: Int = 3, retryDelay: TimeInterval = 1,
                         operation: @Sendable @escaping () async throws -> Success) -> Task {
        Task(priority: priority) {
            for _ in 0..<maxRetryCount {
                do {
                    return try await operation()
                } catch {
                    let oneSecond = TimeInterval(1_000_000_000)
                    let delay = UInt64(oneSecond * retryDelay)
                    try await Task<Never, Never>.sleep(nanoseconds: delay)

                    continue
                }
            }

            try Task<Never, Never>.checkCancellation()
            return try await operation()
        }
    }
}
