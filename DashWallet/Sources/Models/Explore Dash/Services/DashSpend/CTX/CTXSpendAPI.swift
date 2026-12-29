//
//  Created by Andrei Ashikhmin
//  Copyright © 2025 Dash Core Group. All rights reserved.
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
import Moya

final class CTXSpendAPI: HTTPClient<CTXSpendEndpoint> {
    weak var ctxSpendAPIAccessTokenProvider: CTXSpendTokenProvider!
    /// Renews the access token after a 401; tests replace it.
    var refreshSession: () async throws -> Void = { try await CTXSpendTokenService.shared.refreshAccessToken() }
    
    override func request(_ target: CTXSpendEndpoint) async throws {
        try await sendRefreshingSession(target) { try await self.send(target) }
    }
    
    override func request<R>(_ target: CTXSpendEndpoint) async throws -> R where R: Decodable {
        try await sendRefreshingSession(target) { try await self.send(target) }
    }

    private func send(_ target: CTXSpendEndpoint) async throws {
        try await super.request(target)
    }

    private func send<R>(_ target: CTXSpendEndpoint) async throws -> R where R: Decodable {
        try await super.request(target)
    }

    /// Sends `target`; on a 401 refreshes the session once and sends it again. Both sends go
    /// through `sendMappingRefusals`, so a refusal after a refresh reads the same as one before it.
    private func sendRefreshingSession<T>(_ target: CTXSpendEndpoint,
                                          _ send: () async throws -> T) async throws -> T {
        try checkAccessTokenIfNeeded(for: target)
        do {
            return try await sendMappingRefusals(target, send)
        } catch HTTPClientError.statusCode(let r) where r.statusCode == 401 {
            try await handleUnauthorizedError(for: target, response: r)
            return try await sendMappingRefusals(target, send)
        }
    }

    /// A 401 is passed on as it is: the caller decides whether a session refresh applies.
    private func sendMappingRefusals<T>(_ target: CTXSpendEndpoint,
                                        _ send: () async throws -> T) async throws -> T {
        do {
            return try await send()
        } catch HTTPClientError.statusCode(let r) where r.statusCode != 401 {
            throw Self.dashSpendError(statusCode: r.statusCode, body: r.data, isCodeCheck: target.isCodeCheck)
                ?? HTTPClientError.statusCode(r)
        } catch HTTPClientError.decoder {
            throw DashSpendError.parsingError
        }
    }
    
    // MARK: - Error responses

    /// The error for a CTX refusal. CTX answers `{"error": "<key>", "message": "<text>"}`; a key
    /// we know gives its own error whatever the status, any other refusal falls back to its HTTP
    /// status. `nil` leaves the response to the caller: an unknown key on 403 or 404 is mapped by
    /// the repository, and a 401 on a signed-in request refreshes the session first.
    static func dashSpendError(statusCode: Int, body: Data, isCodeCheck: Bool) -> DashSpendError? {
        let key = (try? JSONDecoder().decode(CTXErrorBody.self, from: body))?.error
        if let key {
            DWLogger.log("DashSpend: CTX refused a request, status \(statusCode), key \(loggableKey(key))")
        }
        if let error = key.flatMap(dashSpendError(forKey:)) {
            return error
        }

        switch statusCode {
        case 400:
            return isCodeCheck ? .invalidCode : .invalidAmount
        case 409:
            return .transactionRejected
        case 422:
            return .invalidAmount
        case 429:
            return .tooManyRequests
        case 500...:
            return .serverError
        default:
            return nil
        }
    }

    /// The key as it may be written to the exported log (ADR-0082): a key the wallet maps as it
    /// is, an unknown one only when it is 1–30 ASCII letters or `_`, anything else only as its
    /// length, so text from the server never reaches the log.
    static func loggableKey(_ key: String) -> String {
        if dashSpendError(forKey: key) != nil {
            return key
        }
        let isPlainToken = (1...30).contains(key.count)
            && key.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.letters.contains($0) || $0 == "_") }
        return isPlainToken ? key : "<text, \(key.count) chars>"
    }

    private static func dashSpendError(forKey key: String) -> DashSpendError? {
        switch key {
        case "ErrMerchantDisabled", "ErrNoAvailableStock", "ErrNoDiscountsAvailable":
            return .merchantUnavailable
        case "ErrPurchaseLimitExceeded":
            return .purchaseAllowanceExceeded
        case "ErrDiscountsExpired", "ErrProviderDiscountNotFound":
            return .discountChanged
        case "ErrInvalidCode", "Err2FAInvalidCode":
            return .invalidCode
        case "ErrRateLimitReached", "Err2FATooManyAttempts":
            return .tooManyRequests
        default:
            return nil
        }
    }

    // Direct request method that bypasses refresh logic (used by token service)
    func requestDirectly<R>(_ target: CTXSpendEndpoint) async throws -> R where R: Decodable {
        return try await super.request(target)
    }
    
    func requestDirectly(_ target: CTXSpendEndpoint) async throws {
        try await super.request(target)
    }
    
    private func handleUnauthorizedError(for target: CTXSpendEndpoint, response: Moya.Response) async throws {
        guard target.authorizationType == .bearer else {
            throw Self.dashSpendError(statusCode: response.statusCode, body: response.data, isCodeCheck: target.isCodeCheck)
                ?? DashSpendError.unauthorized
        }
        
        try await refreshSession()
        
        // Update the access token provider after refresh
        accessTokenProvider = { [weak self] in
            self?.ctxSpendAPIAccessTokenProvider?.accessToken
        }
    }
    
    private func checkAccessTokenIfNeeded(for target: CTXSpendEndpoint) throws {
        guard target.authorizationType == .bearer else {
            return
        }
        
        guard let _ = accessTokenProvider?() else {
            throw DashSpendError.unauthorized
        }
    }
    
    static var shared = CTXSpendAPI()
    
    static func initialize(with ctxSpendAPIAccessTokenProvider: CTXSpendTokenProvider) {
        shared.initialize(with: ctxSpendAPIAccessTokenProvider)
    }
    
    private func initialize(with ctxSpendAPIAccessTokenProvider: CTXSpendTokenProvider) {
        accessTokenProvider = { [weak ctxSpendAPIAccessTokenProvider] in
            ctxSpendAPIAccessTokenProvider!.accessToken
        }
        self.ctxSpendAPIAccessTokenProvider = ctxSpendAPIAccessTokenProvider
        
        // Configure the token service
        if let tokenProvider = ctxSpendAPIAccessTokenProvider as? CTXSpendTokenProvider {
            CTXSpendTokenService.shared.configure(with: tokenProvider)
        }
    }
}

private struct CTXErrorBody: Decodable {
    let error: String
}

extension CTXSpendEndpoint {
    /// The request that checks the code e-mailed at sign-in.
    var isCodeCheck: Bool {
        switch self {
        case .verifyEmail:
            return true
        case .login, .refreshToken, .purchaseGiftCard, .getMerchant, .getGiftCardByTxid, .getGiftCardByOrderId:
            return false
        }
    }
}
