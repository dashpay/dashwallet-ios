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
    case idempotencyConflict

    // Request-level refusals
    case clientUnknown
    case methodNotAllowed
    case payloadTooLarge
    case regionNotAllowed

    // Local
    case notAvailableOnNetwork

    // Open end
    case unrecognised(code: String, httpStatus: Int, inputs: [String])
    case unexpectedResponse(httpStatus: Int)

    /// A `placeOrder` whose order may already exist: a send's outcome is unknown (connection lost, unreadable
    /// success, server error, unknown or conflict answer, still processing), or the call failed or was cancelled
    /// after a still-processing answer. Screens check this case before `kind` and offer no new attempt (the same
    /// request may be sent again). Carries the failure that ended the call; the kind is that failure's.
    indirect case orderMayExist(after: CardsRelayError)

    var kind: CardsRelayErrorKind {
        switch self {
        case .authInvalid, .noSession, .renewalAbandoned:
            return .signInAgain
        case .serviceUnavailable, .connectionFailed, .stillProcessing, .sessionStoreFailed:
            return .temporary
        case .rateLimited(let retryAfter):
            return .wait(seconds: retryAfter)
        case .unrecognised(_, let httpStatus, _):
            return Self.kind(forOpenEndStatus: httpStatus)
        case .orderMayExist(let after):
            return after.kind
        case .unexpectedResponse(let httpStatus):
            // A 401 without a readable body still says the session is refused, as for an unknown code.
            return Self.kind(forOpenEndStatus: httpStatus)
        case .codeInvalid, .codeExpired, .tooManyAttempts,
             .merchantNotFound, .orderNotFound, .endpointNotFound,
             .invalidInput, .amountBelowLimit, .amountAboveLimit, .denominationNotOffered,
             .outOfStock, .quantityAboveLimit, .mixedCartNotSupported, .dailyLimitReached,
             .cryptoUnavailable, .merchantDisabled, .orderRefused, .idempotencyConflict,
             .clientUnknown, .methodNotAllowed, .payloadTooLarge, .regionNotAllowed,
             .notAvailableOnNetwork:
            return .refusal
        }
    }

    private static func kind(forOpenEndStatus httpStatus: Int) -> CardsRelayErrorKind {
        if httpStatus == 401 { return .signInAgain }
        return httpStatus >= 500 ? .temporary : .refusal
    }
}

/// The result of reading an error answer: `REQUEST_IN_PROGRESS` is waited out by the caller, never thrown.
enum CardsRelayErrorDecoding: Equatable {
    case error(CardsRelayError)
    case requestInProgress(retryAfter: Int?)
}

extension CardsRelayError {
    /// Codes whose error carries no payload.
    private static let plainCodes: [String: CardsRelayError] = [
        "AUTH_INVALID": .authInvalid,
        "SERVICE_UNAVAILABLE": .serviceUnavailable,
        "CODE_EXPIRED": .codeExpired,
        "TOO_MANY_ATTEMPTS": .tooManyAttempts,
        "MERCHANT_NOT_FOUND": .merchantNotFound,
        "ORDER_NOT_FOUND": .orderNotFound,
        "NOT_FOUND": .endpointNotFound,
        "MIXED_CART_NOT_SUPPORTED": .mixedCartNotSupported,
        "DAILY_LIMIT_REACHED": .dailyLimitReached,
        "CRYPTO_UNAVAILABLE": .cryptoUnavailable,
        "MERCHANT_DISABLED": .merchantDisabled,
        "ORDER_REFUSED": .orderRefused,
        "IDEMPOTENCY_CONFLICT": .idempotencyConflict,
        "CLIENT_UNKNOWN": .clientUnknown,
        "METHOD_NOT_ALLOWED": .methodNotAllowed,
        "PAYLOAD_TOO_LARGE": .payloadTooLarge,
        "REGION_NOT_ALLOWED": .regionNotAllowed,
    ]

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

        if let refusal = orderRefusal(code: code, inputs: inputs, fields: fields) { return .error(refusal) }
        if let plain = plainCodes[code] { return .error(plain) }

        switch code {
        case "REQUEST_IN_PROGRESS": return .requestInProgress(retryAfter: retryAfter)
        case "RATE_LIMITED": return .error(.rateLimited(retryAfter: max(1, retryAfter ?? 1)))
        case "CODE_INVALID": return .error(.codeInvalid(attemptsLeft: object["attemptsLeft"] as? Int))
        case "VALIDATION_ERROR": return .error(.invalidInput(inputs: inputs))
        default: return .error(.unrecognised(code: code, httpStatus: httpStatus, inputs: inputs))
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
