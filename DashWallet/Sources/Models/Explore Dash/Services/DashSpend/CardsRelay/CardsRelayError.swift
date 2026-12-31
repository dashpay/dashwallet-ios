//
//  CardsRelayError.swift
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

/// How the screens treat a `CardsRelayError`.
enum CardsRelayErrorKind: Equatable {
    case signInAgain
    case temporary
    case wait(seconds: Int)
    case refusal
}

/// Every way a CardsRelay call can be refused or fail. Mapped by CardsRelay's stable `code` only;
/// its message text and the values of `fields` (other than the typed hints) are never kept.
enum CardsRelayError: Error, Equatable {
    // Sign in again
    case authInvalid
    case noSession
    case renewalAbandoned

    // Temporary
    case serviceUnavailable
    case connectionFailed
    case stillProcessing
    case sessionStoreFailed

    // Wait
    case rateLimited(retryAfter: Int)

    // Sign-in refusals
    case codeInvalid(attemptsLeft: Int?)
    case codeExpired
    case tooManyAttempts

    // Not found
    case merchantNotFound
    case orderNotFound
    case endpointNotFound

    // Order refusals
    case invalidInput(inputs: [String])
    case amountBelowLimit(inputs: [String], min: CardsRelayAmount?, max: CardsRelayAmount?)
    case amountAboveLimit(inputs: [String], min: CardsRelayAmount?, max: CardsRelayAmount?)
    case denominationNotOffered(inputs: [String])
    case outOfStock(inputs: [String], available: Int?)
    case quantityAboveLimit(inputs: [String], maxQuantity: Int?)
    case mixedCartNotSupported
    case dailyLimitReached
    case cryptoUnavailable
    case merchantDisabled
    case orderRefused
    /// CardsRelay takes no new orders from this email because earlier ones were not paid.
    /// `retryAfter`: the seconds left of the block, when CardsRelay knows them.
    case unpaidOrdersPaused(retryAfter: Int?)
    case idempotencyConflict

    /// A shielded order was refused because CardsRelay takes no shielded payment: no order exists. Made only by
    /// `placeOrder`, which knows the payment network asked for; it does not promise that a Core order is accepted.
    case shieldedPaymentsUnavailable(ShieldedUnavailableCause)

    // Request-level refusals
    case clientUnknown
    case methodNotAllowed
    case payloadTooLarge
    case regionNotAllowed

    // Local
    case notAvailableOnNetwork

    // Open end
    /// `retryAfter`: the wait CardsRelay asked for, kept for a 429 (`kind` is then a wait).
    case unrecognised(code: String, httpStatus: Int, inputs: [String], retryAfter: Int? = nil)
    case unexpectedResponse(httpStatus: Int)

    /// A `placeOrder` whose order may already exist: a send's outcome is unknown (connection lost, unreadable
    /// success, server error, unknown or conflict answer, still processing), or after a still-processing answer the
    /// call was cancelled or failed with anything but a refusal of the order itself (`isRefusalOfTheOrder`). Callers
    /// check this case before `kind`; the same request may be sent again. Carries the failure that ended the call;
    /// the kind is that failure's.
    indirect case orderMayExist(after: CardsRelayError)

    enum ShieldedUnavailableCause: Equatable {
        /// CardsRelay takes no shielded payment from this app.
        case notForThisApp
        /// CardsRelay takes no Dash payment at the moment.
        case noDashPayment
    }

    var kind: CardsRelayErrorKind {
        switch self {
        case .authInvalid, .noSession, .renewalAbandoned:
            return .signInAgain
        case .serviceUnavailable, .connectionFailed, .stillProcessing, .sessionStoreFailed:
            return .temporary
        case .rateLimited(let retryAfter):
            return .wait(seconds: retryAfter)
        case let .unrecognised(_, httpStatus, _, retryAfter):
            return Self.kind(forOpenEndStatus: httpStatus, retryAfter: retryAfter)
        case .orderMayExist(let after):
            return after.kind
        case .unexpectedResponse(let httpStatus):
            // A 401 without a readable body still says the session is refused, as for an unknown code.
            return Self.kind(forOpenEndStatus: httpStatus, retryAfter: nil)
        case .codeInvalid, .codeExpired, .tooManyAttempts,
             .merchantNotFound, .orderNotFound, .endpointNotFound,
             .invalidInput, .amountBelowLimit, .amountAboveLimit, .denominationNotOffered,
             .outOfStock, .quantityAboveLimit, .mixedCartNotSupported, .dailyLimitReached,
             .cryptoUnavailable, .merchantDisabled, .orderRefused, .unpaidOrdersPaused, .idempotencyConflict,
             .clientUnknown, .methodNotAllowed, .payloadTooLarge, .regionNotAllowed,
             .notAvailableOnNetwork, .shieldedPaymentsUnavailable:
            return .refusal
        }
    }

    /// Whether CardsRelay definitely refused the order itself. It returns an existing order for the same attempt key,
    /// so after one of these there is none, also when an earlier send of the attempt was left unknown. A refusal of
    /// the request (a limit, the session, the client) says nothing about an order of that key. One arm per case, no
    /// wildcard: a new error must decide.
    var isRefusalOfTheOrder: Bool {
        switch self {
        case .merchantNotFound, .invalidInput, .amountBelowLimit, .amountAboveLimit, .denominationNotOffered,
             .outOfStock, .quantityAboveLimit, .mixedCartNotSupported, .dailyLimitReached, .cryptoUnavailable,
             .merchantDisabled, .orderRefused, .unpaidOrdersPaused, .shieldedPaymentsUnavailable:
            return true
        case .authInvalid, .noSession, .renewalAbandoned, .serviceUnavailable, .connectionFailed, .stillProcessing,
             .sessionStoreFailed, .rateLimited, .codeInvalid, .codeExpired, .tooManyAttempts, .orderNotFound,
             .endpointNotFound, .idempotencyConflict, .clientUnknown, .methodNotAllowed, .payloadTooLarge,
             .regionNotAllowed, .notAvailableOnNetwork, .unrecognised, .unexpectedResponse, .orderMayExist:
            return false
        }
    }

    /// The kind an answer's HTTP status gives when its code does not: 401 signs in again, 429 waits (the time asked,
    /// at least 1 s, as `rateLimited`), a server error is temporary, anything else a refusal.
    private static func kind(forOpenEndStatus httpStatus: Int, retryAfter: Int?) -> CardsRelayErrorKind {
        if httpStatus == 401 { return .signInAgain }
        if httpStatus == 429 { return .wait(seconds: max(1, retryAfter ?? 1)) }
        return httpStatus >= 500 ? .temporary : .refusal
    }
}

/// The result of reading an error answer: `REQUEST_IN_PROGRESS` is waited out by the caller, never thrown.
enum CardsRelayErrorDecoding: Equatable {
    case error(CardsRelayError)
    case requestInProgress(retryAfter: Int?)
}

extension CardsRelayError {
    /// Errors without a payload that CardsRelay sends, by their code.
    private static let plainCodes: [String: CardsRelayError] = {
        let plain: [CardsRelayError] = [
            .authInvalid, .serviceUnavailable, .codeExpired, .tooManyAttempts, .merchantNotFound, .orderNotFound,
            .endpointNotFound, .mixedCartNotSupported, .dailyLimitReached, .cryptoUnavailable, .merchantDisabled,
            .orderRefused, .idempotencyConflict, .clientUnknown, .methodNotAllowed,
            .payloadTooLarge, .regionNotAllowed,
        ]
        return Dictionary(uniqueKeysWithValues: plain.compactMap { error in error.wireCode.map { ($0, error) } })
    }()

    /// CardsRelay's stable code for this error, for the log and a support draft; `nil` for a failure no code of
    /// CardsRelay stands for. A code the client does not know is passed through `CardsRelayLog.cleanCode`.
    /// One arm per case, no wildcard: a new error must name its code.
    var wireCode: String? {
        switch self {
        case .authInvalid: return "AUTH_INVALID"
        case .serviceUnavailable: return "SERVICE_UNAVAILABLE"
        case .stillProcessing: return "REQUEST_IN_PROGRESS"
        case .rateLimited: return "RATE_LIMITED"
        case .codeInvalid: return "CODE_INVALID"
        case .codeExpired: return "CODE_EXPIRED"
        case .tooManyAttempts: return "TOO_MANY_ATTEMPTS"
        case .merchantNotFound: return "MERCHANT_NOT_FOUND"
        case .orderNotFound: return "ORDER_NOT_FOUND"
        case .endpointNotFound: return "NOT_FOUND"
        case .invalidInput: return "VALIDATION_ERROR"
        case .amountBelowLimit: return "AMOUNT_BELOW_LIMIT"
        case .amountAboveLimit: return "AMOUNT_ABOVE_LIMIT"
        case .denominationNotOffered: return "DENOMINATION_NOT_OFFERED"
        case .outOfStock: return "OUT_OF_STOCK"
        case .quantityAboveLimit: return "QUANTITY_ABOVE_LIMIT"
        case .mixedCartNotSupported: return "MIXED_CART_NOT_SUPPORTED"
        case .dailyLimitReached: return "DAILY_LIMIT_REACHED"
        case .cryptoUnavailable: return "CRYPTO_UNAVAILABLE"
        case .shieldedPaymentsUnavailable(.notForThisApp): return "VALIDATION_ERROR"
        case .shieldedPaymentsUnavailable(.noDashPayment): return "CRYPTO_UNAVAILABLE"
        case .merchantDisabled: return "MERCHANT_DISABLED"
        case .orderRefused: return "ORDER_REFUSED"
        case .unpaidOrdersPaused: return "UNPAID_ORDERS_BLOCK"
        case .idempotencyConflict: return "IDEMPOTENCY_CONFLICT"
        case .clientUnknown: return "CLIENT_UNKNOWN"
        case .methodNotAllowed: return "METHOD_NOT_ALLOWED"
        case .payloadTooLarge: return "PAYLOAD_TOO_LARGE"
        case .regionNotAllowed: return "REGION_NOT_ALLOWED"
        case .unrecognised(let code, _, _, _): return CardsRelayLog.cleanCode(code)
        case .orderMayExist(let after): return after.wireCode
        case .noSession, .renewalAbandoned, .connectionFailed, .sessionStoreFailed, .notAvailableOnNetwork,
             .unexpectedResponse:
            return nil
        }
    }

    private static let hintKeys: Set<String> = ["min", "max", "max_quantity", "available"]

    /// Reads an error answer. A missing, empty or non-JSON body is "no readable body".
    static func decode(httpStatus: Int, body: Data?) -> CardsRelayErrorDecoding {
        guard let object = readableObject(body), let code = object["code"] as? String else {
            return .error(httpStatus == 404 ? .endpointNotFound : .unexpectedResponse(httpStatus: httpStatus))
        }
        return map(code: code, object: object, httpStatus: httpStatus)
    }

    private static func readableObject(_ body: Data?) -> [String: Any]? {
        guard let body = body, !body.isEmpty else { return nil }
        return (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
    }

    private static func map(code: String, object: [String: Any], httpStatus: Int) -> CardsRelayErrorDecoding {
        let fields = object["fields"] as? [String: Any] ?? [:]
        let inputs = fields.keys.filter { !hintKeys.contains($0) }.sorted()
        let retryAfter = object["retryAfter"] as? Int

        // Every 401 refuses the session and every 429 asks to wait, whatever the code says besides: an answer whose
        // code is not the status's own (AUTH_INVALID, RATE_LIMITED) is read as an unknown code on that status (sign in
        // again, so the call renews; or wait), keeping the code.
        if (httpStatus == 401 && code != "AUTH_INVALID") || (httpStatus == 429 && code != "RATE_LIMITED") {
            return .error(.unrecognised(code: code, httpStatus: httpStatus, inputs: inputs, retryAfter: retryAfter))
        }
        if let refusal = orderRefusal(code: code, inputs: inputs, fields: fields) { return .error(refusal) }
        if let plain = plainCodes[code] { return .error(plain) }

        switch code {
        case "REQUEST_IN_PROGRESS": return .requestInProgress(retryAfter: retryAfter)
        case "UNPAID_ORDERS_BLOCK": return .error(.unpaidOrdersPaused(retryAfter: retryAfter))
        case "RATE_LIMITED": return .error(.rateLimited(retryAfter: max(1, retryAfter ?? 1)))
        case "CODE_INVALID": return .error(.codeInvalid(attemptsLeft: object["attemptsLeft"] as? Int))
        case "VALIDATION_ERROR": return .error(.invalidInput(inputs: inputs))
        default:
            return .error(.unrecognised(code: code, httpStatus: httpStatus, inputs: inputs, retryAfter: retryAfter))
        }
    }

    /// The order refusals that carry typed hints from `fields`; `nil` for any other code.
    private static func orderRefusal(code: String, inputs: [String], fields: [String: Any]) -> CardsRelayError? {
        func limit(_ key: String) -> CardsRelayAmount? {
            (fields[key] as? String).map { CardsRelayAmount(text: $0) }
        }

        switch code {
        case "AMOUNT_BELOW_LIMIT":
            return .amountBelowLimit(inputs: inputs, min: limit("min"), max: limit("max"))
        case "AMOUNT_ABOVE_LIMIT":
            return .amountAboveLimit(inputs: inputs, min: limit("min"), max: limit("max"))
        case "DENOMINATION_NOT_OFFERED": return .denominationNotOffered(inputs: inputs)
        case "OUT_OF_STOCK": return .outOfStock(inputs: inputs, available: fields["available"] as? Int)
        case "QUANTITY_ABOVE_LIMIT":
            return .quantityAboveLimit(inputs: inputs, maxQuantity: fields["max_quantity"] as? Int)
        default: return nil
        }
    }
}
