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

// MARK: - CoinbaseAPIAccessTokenProvider

protocol CoinbaseAPIAccessTokenProvider: AnyObject {
    var accessToken: String? { get }

    func refreshTokenIfNeeded() async throws

    /// Coinbase answered that the token a request carried is revoked.
    func endRevokedSession(answeredFor token: String) async
}

// MARK: - CoinbaseAPI

final class CoinbaseAPI: HTTPClient<CoinbaseEndpoint> {
    weak var coinbaseAPIAccessTokenProvider: CoinbaseAPIAccessTokenProvider!

    override func request(_ target: CoinbaseEndpoint) async throws {
        try await endingRevokedSession(for: target) {
            try checkAccessTokenIfNeeded(for: target)
            try await refreshTokenIfNeeded(for: target)
            try await super.request(target)
        }
    }

    override func request<R>(_ target: CoinbaseEndpoint) async throws -> R where R : Decodable {
        try await endingRevokedSession(for: target) {
            try checkAccessTokenIfNeeded(for: target)
            try await refreshTokenIfNeeded(for: target)
            return try await super.request(target)
        }
    }

    /// The one place a "revoked" answer is read, so every caller ends the session
    /// it asked in, whatever it then does with the error.
    /// The answer speaks only for the token the request carried: a refreshed or
    /// newly linked session has another one.
    private func endingRevokedSession<T>(for target: CoinbaseEndpoint, _ request: () async throws -> T) async throws -> T {
        do {
            return try await request()
        } catch HTTPClientError.statusCode(let r) where r.statusCode == 401 {
            let revokedIds = r.error?.errors.first.map { $0.id == .invalidToken || $0.id == .revokedToken || $0.id == .invalidGrant } ?? false
            guard revokedIds || r.request?.url?.absoluteString == "https://api.coinbase.com/oauth/token" else {
                throw HTTPClientError.statusCode(r)
            }

            // Only a request made with the session's own token speaks for the session.
            let header = r.request?.value(forHTTPHeaderField: "Authorization") ?? ""
            let token = header.replacingOccurrences(of: "Bearer ", with: "")
            if target.authorizationType == .bearer, !token.isEmpty {
                await coinbaseAPIAccessTokenProvider?.endRevokedSession(answeredFor: token)
            }
            throw Coinbase.Error.userSessionRevoked
        }
    }

    private func refreshTokenIfNeeded(for target: CoinbaseEndpoint) async throws {
        guard target.authorizationType != nil else {
            return
        }

        try await coinbaseAPIAccessTokenProvider.refreshTokenIfNeeded()
    }

    private func checkAccessTokenIfNeeded(for target: CoinbaseEndpoint) throws {
        guard target.authorizationType == .bearer else {
            return
        }

        guard let _ = accessTokenProvider?() else {
            throw Coinbase.Error.userSessionRevoked
        }
    }

    static var shared = CoinbaseAPI()

    static func initialize(with coinbaseAPIAccessTokenProvider: CoinbaseAPIAccessTokenProvider) {
        shared.initialize(with: coinbaseAPIAccessTokenProvider)
    }

    private func initialize(with coinbaseAPIAccessTokenProvider: CoinbaseAPIAccessTokenProvider) {
        accessTokenProvider = { [weak coinbaseAPIAccessTokenProvider] in
            coinbaseAPIAccessTokenProvider!.accessToken
        }
        self.coinbaseAPIAccessTokenProvider = coinbaseAPIAccessTokenProvider
    }
}
