//
//  CardsRelayAPI.swift
//  DashWallet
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

import Foundation

/// How long a login code stays valid, from CardsRelay's `expiresIn`.
struct CardsRelayLoginCodeSent: Equatable {
    let validFor: Int
}

/// The client's public face for sign-in and merchant details. Every call reads the call context once, checks
/// network, then input, then session, sends at most once and writes one log line.
final class CardsRelayAPI {
    /// A refusal read from an error answer, with the two log fields that are not part of the error.
    struct Refused: Error {
        let error: CardsRelayError
        let code: String?
        let messageLength: Int?
        /// Set when CardsRelay said the same request is still being processed; `placeOrder` waits and repeats.
        var inProgress: InProgress?

        struct InProgress {
            let retryAfter: Int?
        }
    }

    private struct LoginAnswer: Decodable {
        let expiresIn: Int
    }

    private struct PairAnswer: Decodable, CardsRelaySecretHolder {
        let accessToken: String
        let refreshToken: String
    }

    let callContext: CardsRelayCallContextSource
    let coordinators: CardsRelaySessionCoordinators
    private let transport: CardsRelayTransport
    private let log: @Sendable (String) -> Void
    let sleep: @Sendable (TimeInterval) async -> Void
    /// The wall clock an access credential's `exp` (Unix time) is compared with. The coordinators' clock is
    /// monotonic and measures only intervals.
    private let wallClock: @Sendable () -> Date

    /// `log`, `sleep` and `wallClock` are test seams; the default `log` writes to `DWLogger`, so the line reaches the
    /// exported bundle, the default `sleep` waits for real, and the default `wallClock` is the device's time.
    init(callContext: CardsRelayCallContextSource,
         coordinators: CardsRelaySessionCoordinators,
         transport: CardsRelayTransport = .live,
         log: @escaping @Sendable (String) -> Void = { DWLogger.log(CardsRelayLog.prefix + $0) },
         sleep: @escaping @Sendable (TimeInterval) async -> Void = {
             // Clamped so the conversion cannot trap; a cancelled task wakes early and its caller checks.
             let seconds = $0.isNaN ? 0 : min(max($0, 0), 3600)
             try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
         },
         wallClock: @escaping @Sendable () -> Date = { Date() }) {
        self.callContext = callContext
        self.coordinators = coordinators
        self.transport = transport
        self.log = log
        self.sleep = sleep
        self.wallClock = wallClock
    }

    // MARK: - Calls

    /// `expecting`, when given, is the wallet and network the code is asked for; another active context sends nothing.
    /// `isStillCurrent` is the caller's own switch check: `false` before the request sends nothing.
    func sendLoginCode(email: String, expecting: CardsRelaySessionKey? = nil,
                       isStillCurrent: @escaping @Sendable () async -> Bool = { true })
        async throws -> CardsRelayLoginCodeSent {
        let context = callContext.current()
        return try await perform(.sendLoginCode, context, outcome: { _ in .completed }, work: { baseURL in
            if let expecting {
                guard let walletId = context.walletId,
                      CardsRelaySessionKey(walletId: walletId, network: context.network) == expecting else {
                    throw CardsRelayError.noSession
                }
            }
            // The caller's sign-in step was closed by a switch, a switch and back included: nothing is sent for it.
            guard await isStillCurrent() else { throw CardsRelayError.noSession }
            let (status, body) = try await self.send(.sendLoginCode(baseURL: baseURL, email: email))
            guard let answer = try? JSONDecoder().decode(LoginAnswer.self, from: body) else {
                throw CardsRelayError.unexpectedResponse(httpStatus: status)
            }
            return CardsRelayLoginCodeSent(validFor: answer.expiresIn)
        })
    }

    /// `expecting` is the wallet and network the code was asked on; a call pinned to another context sends nothing.
    /// `isStillCurrent` is the caller's own switch check: `false` before the request sends nothing, `false` after the
    /// answer keeps no pair.
    func verifyLoginCode(_ code: String, email: String, expecting: CardsRelaySessionKey,
                         isStillCurrent: @escaping @Sendable () async -> Bool = { true }) async throws {
        let context = callContext.current()
        try await perform(.verifyLoginCode, context, outcome: { _ in .completed }, work: { baseURL in
            guard Self.isSixDigits(code) else { throw CardsRelayError.invalidInput(inputs: ["code"]) }
            guard let walletId = context.walletId,
                  CardsRelaySessionKey(walletId: walletId, network: context.network) == expecting else {
                throw CardsRelayError.noSession
            }
            let coordinator = self.coordinators.coordinator(for: context.network)
            // Read before sending: a sign-out that lands while the code is being verified makes `adopt` refuse.
            let signOutsBefore = await coordinator.signOutCount(for: walletId)
            // A switch during that read, or one the caller saw (a switch and back included): the code is not sent.
            guard self.callContext.current() == context, await isStillCurrent() else { throw CardsRelayError.noSession }
            let (status, body) = try await self.send(.verifyLoginCode(baseURL: baseURL, email: email, code: code))
            guard let answer = try? JSONDecoder().decode(PairAnswer.self, from: body) else {
                throw CardsRelayError.unexpectedResponse(httpStatus: status)
            }
            // A switch while the code was verified, or one the caller saw (a switch and back included): the pair is
            // not kept.
            guard self.callContext.current() == context, await isStillCurrent() else { throw CardsRelayError.noSession }
            let pair = CardsRelaySessionPair(accessToken: answer.accessToken, refreshToken: answer.refreshToken)
            _ = try await coordinator.adopt(pair, for: walletId, signOutsBefore: signOutsBefore)
        })
    }

    /// Whether the wallet has a session whose access credential is valid now, renewing it when it has expired.
    func checkSession() async throws -> CardsRelaySessionState {
        let context = callContext.current()
        return try await perform(.checkSession, context, outcome: { _ in .completed }, work: { _ in
            guard let walletId = context.walletId else { return .none }
            let coordinator = self.coordinators.coordinator(for: context.network)
            let wallClock = self.wallClock
            let found = try await coordinator.renewIfExpired(for: walletId, isValid: { token in
                guard let expiresAt = Self.accessExpiry(of: token) else { return false }
                return expiresAt > wallClock()
            })
            return found ? .active : .none
        })
    }

    /// An answer for another card than `id` is an unexpected response: its amounts are never shown under this card.
    func merchant(id: String) async throws -> CardsRelayMerchant {
        let context = callContext.current()
        // The value is written to the line only once it has passed the check.
        let checked = Self.isResourceId(id) ? id : nil
        return try await perform(.merchant, context, requestedId: checked, outcome: { _ in .completed },
                                 work: { baseURL in
            guard Self.isResourceId(id) else { throw CardsRelayError.invalidInput(inputs: ["id"]) }
            let (status, body) = try await self.send(.merchant(baseURL: baseURL, id: id))
            guard let merchant = try? JSONDecoder().decode(CardsRelayMerchant.self, from: body),
                  merchant.id == id else {
                throw CardsRelayError.unexpectedResponse(httpStatus: status)
            }
            return merchant
        })
    }

    /// A merchant or order id is placed in a URL path: 1...128 characters of `A-Z a-z 0-9 - _`.
    static func isResourceId(_ id: String) -> Bool {
        (1...128).contains(id.utf8.count) && id.utf8.allSatisfy {
            ($0 >= 0x41 && $0 <= 0x5A) || ($0 >= 0x61 && $0 <= 0x7A) || ($0 >= 0x30 && $0 <= 0x39)
                || $0 == 0x2D || $0 == 0x5F
        }
    }

    /// Ends the wallet's session on `network`. No network check and no call context, so it works on mainnet and
    /// for a wallet that is not active; nothing is sent. Writes one log line.
    func signOut(walletId: Data, network: WalletEnvironment.NetworkKind) async throws {
        do {
            try await coordinators.coordinator(for: network).signOut(walletId)
        } catch let error as CardsRelayError {
            log(CardsRelayLog.line(call: .signOut, network: network,
                                   outcome: .failure(error, code: nil, messageLength: nil)))
            throw error
        }
        log(CardsRelayLog.line(call: .signOut, network: network, outcome: .completed))
    }

    // MARK: - Shared prelude

    /// Checks the network, runs `work` with the server of that network and writes the call's one log line.
    func perform<Result>(_ call: CardsRelayLog.Call, _ context: CardsRelayCallContext,
                         paymentTxId: String? = nil, requestedId: String? = nil,
                         outcome: (Result) -> CardsRelayLog.Outcome,
                         work: (URL) async throws -> Result) async throws -> Result {
        do {
            guard let baseURL = CardsRelayConstants.baseURL(for: context.network) else {
                throw CardsRelayError.notAvailableOnNetwork
            }
            let result = try await work(baseURL)
            record(call, context, outcome(result), paymentTxId: paymentTxId, requestedId: requestedId)
            return result
        } catch let refused as Refused {
            record(call, context, .failure(refused.error, code: refused.code, messageLength: refused.messageLength),
                   paymentTxId: paymentTxId, requestedId: requestedId)
            throw refused.error
        } catch let cancelled as CancellationError {
            record(call, context, .cancelled, paymentTxId: paymentTxId, requestedId: requestedId)
            throw cancelled
        } catch let error as CardsRelayError {
            record(call, context, .failure(error, code: nil, messageLength: nil), paymentTxId: paymentTxId,
                   requestedId: requestedId)
            throw error
        }
    }

    private func record(_ call: CardsRelayLog.Call, _ context: CardsRelayCallContext,
                        _ outcome: CardsRelayLog.Outcome, paymentTxId: String?, requestedId: String?) {
        log(CardsRelayLog.line(call: call, network: context.network, outcome: outcome,
                               paymentTxId: paymentTxId, requestedId: requestedId))
    }

    /// One send, never repeated. A 2xx answer is returned; any other becomes a `Refused`.
    func send(_ endpoint: CardsRelayEndpoint) async throws -> (status: Int, body: Data) {
        switch await transport.send(endpoint) {
        case .connectionFailure, .notSent:
            throw CardsRelayError.connectionFailed
        case let .response(status, body):
            guard (200..<300).contains(status) else { throw Self.refusal(httpStatus: status, body: body) }
            return (status, body)
        }
    }

    /// `REQUEST_IN_PROGRESS` is reported as `.stillProcessing`; only `placeOrder` waits it out, through `inProgress`.
    static func refusal(httpStatus: Int, body: Data) -> Refused {
        let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
        let messageLength = (object?["message"] as? String)?.count
        let code = object?["code"] as? String
        switch CardsRelayError.decode(httpStatus: httpStatus, body: body) {
        case .error(let error):
            return Refused(error: error, code: code, messageLength: messageLength)
        case .requestInProgress(let retryAfter):
            return Refused(error: .stillProcessing, code: code, messageLength: messageLength,
                           inProgress: Refused.InProgress(retryAfter: retryAfter))
        }
    }

    /// The `exp` claim of a JWT access credential, in seconds since 1970. It is read, not verified: the payload is
    /// decoded without checking the signature, and only decides whether to renew. Nil when the credential is not a
    /// readable JWT or carries no numeric `exp`.
    private static func accessExpiry(of token: String) -> Date? {
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return nil }
        var payload = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        payload += String(repeating: "=", count: (4 - payload.count % 4) % 4)
        guard let data = Data(base64Encoded: payload),
              let claims = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let exp = claims["exp"] as? NSNumber, exp.doubleValue.isFinite else { return nil }
        return Date(timeIntervalSince1970: exp.doubleValue)
    }

    private static func isSixDigits(_ code: String) -> Bool {
        let bytes = Array(code.utf8)
        return bytes.count == 6 && bytes.allSatisfy { (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) }
    }
}
