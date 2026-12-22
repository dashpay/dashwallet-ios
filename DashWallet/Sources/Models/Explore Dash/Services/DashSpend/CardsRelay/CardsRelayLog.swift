//
//  CardsRelayLog.swift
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

/// One log line per CardsRelay call, built from an allow-list of fields (AC-26). Nothing is
/// read by reflection: tokens, login codes, card fields, addresses, URIs, limits and CardsRelay's
/// message text (only its length) can never reach the line.
enum CardsRelayLog {
    enum Call: String {
        case sendLoginCode, verifyLoginCode, refreshToken, merchant, placeOrder, order, orderByTransaction, signOut
        case checkSession
    }

    enum Outcome {
        case order(CardsRelayOrder)
        case completed
        case cancelled
        case failure(CardsRelayError, code: String?, messageLength: Int?)
    }

    /// Starts every line that reaches the exported log.
    static let prefix = "CARDSRELAY :: "

    /// Stands for a value that is not 1...128 characters of `[A-Za-z0-9._:-]`.
    static let unreadable = "<unreadable>"

    /// Every free value of a line (an id, a code, a hash, an unrecognised text) passes this; nothing else can
    /// break the line or carry text of the server into it.
    static func clean(_ value: String) -> String {
        let allowed = value.unicodeScalars.allSatisfy { scalar in
            switch scalar {
            case "A"..."Z", "a"..."z", "0"..."9", ".", "_", ":", "-": return true
            default: return false
            }
        }
        let length = value.unicodeScalars.count
        return allowed && (1...128).contains(length) ? value : unreadable
    }

    /// An error code of the server is written only when it reads as a code (ADR-0082): letters and `_`, at most 30.
    /// `clean` would let an address or a key through.
    static func cleanCode(_ code: String) -> String {
        let isCode = (1...30).contains(code.utf8.count) && code.utf8.allSatisfy {
            ($0 >= 0x41 && $0 <= 0x5A) || ($0 >= 0x61 && $0 <= 0x7A) || $0 == 0x5F
        }
        return isCode ? code : unreadable
    }

    /// A field name of the server is written only as letters, `_` and `-` (`Idempotency-Key`), at most 30.
    private static func cleanInputName(_ name: String) -> String {
        cleanCode(name.replacingOccurrences(of: "-", with: "_")) == unreadable ? unreadable : name
    }

    /// A txid of the server is written only as 64 hexadecimal characters.
    static func cleanTxId(_ txid: String) -> String {
        txid.utf8.count == 64 && txid.utf8.allSatisfy { Character(UnicodeScalar($0)).isHexDigit } ? txid : unreadable
    }

    /// `requestedId` names the id a read by id asked for; it is written for a failure only, a success names the
    /// id the answer carries.
    static func line(call: Call, network: WalletEnvironment.NetworkKind, outcome: Outcome,
                     paymentTxId: String? = nil, requestedId: String? = nil) -> String {
        var tokens = ["call=\(call.rawValue)", "network=\(name(of: network))"]
        switch outcome {
        case .order(let order):
            tokens.append("outcome=success")
            tokens.append(contentsOf: orderTokens(order))
        case .completed:
            tokens.append("outcome=success")
        case .cancelled:
            tokens.append("outcome=cancelled")
        case let .failure(failure, code, messageLength):
            tokens.append("outcome=\(caseName(of: failure))")
            tokens.append("kind=\(name(of: failure.kind))")
            if case .orderMayExist = failure { tokens.append("mayExist=true") }
            if let code = code { tokens.append("code=\(cleanCode(code))") }
            if let messageLength = messageLength { tokens.append("messageLength=\(messageLength)") }
            let names = inputNames(of: failure)
            if !names.isEmpty { tokens.append("inputs=\(names.map(cleanInputName).joined(separator: ","))") }
            if let requestedId = requestedId, let key = requestedIdKey(of: call) {
                tokens.append("\(key)=\(clean(requestedId))")
            }
        }
        if let paymentTxId = paymentTxId { tokens.append("paymentTx=\(clean(paymentTxId))") }
        return tokens.joined(separator: " ")
    }

    private static func requestedIdKey(of call: Call) -> String? {
        switch call {
        case .order: return "order"
        case .merchant: return "merchant"
        case .sendLoginCode, .verifyLoginCode, .refreshToken, .placeOrder, .orderByTransaction, .signOut, .checkSession:
            return nil
        }
    }

    private static func orderTokens(_ order: CardsRelayOrder) -> [String] {
        var tokens = ["order=\(clean(order.id))", "status=\(name(of: order.status))"]
        if let reason = order.reason { tokens.append("reason=\(name(of: reason))") }
        if let txId = order.givenRefundTxId { tokens.append("refundTx=\(cleanTxId(txId))") }
        if let txId = order.partialRefund?.details?.txId { tokens.append("partialRefundTx=\(cleanTxId(txId))") }
        return tokens
    }

    private static func name(of network: WalletEnvironment.NetworkKind) -> String {
        switch network {
        case .mainnet: return "mainnet"
        case .testnet: return "testnet"
        case .devnet: return "devnet"
        }
    }

    private static func name(of kind: CardsRelayErrorKind) -> String {
        switch kind {
        case .signInAgain: return "signInAgain"
        case .temporary: return "temporary"
        case .wait: return "wait"
        case .refusal: return "refusal"
        }
    }

    static func name(of status: CardsRelayOrderStatus) -> String {
        switch status {
        case .unpaid: return "unpaid"
        case .paid: return "paid"
        case .fulfilled: return "fulfilled"
        case .rejected: return "rejected"
        // ADR-0082: a status or reason CardsRelay added later is logged as its class, never as its text.
        case .unrecognised: return "unrecognised"
        }
    }

    static func name(of reason: CardsRelayOrderReason) -> String {
        switch reason {
        case .quoteExpired: return "quoteExpired"
        case .underpaid: return "underpaid"
        case .cancelled: return "cancelled"
        case .refundPending: return "refundPending"
        case .refunded: return "refunded"
        case .fulfilmentFailed: return "fulfilmentFailed"
        // ADR-0082: a status or reason CardsRelay added later is logged as its class, never as its text.
        case .unrecognised: return "unrecognised"
        }
    }

    private static func inputNames(of failure: CardsRelayError) -> [String] {
        switch failure {
        case let .invalidInput(inputs), let .denominationNotOffered(inputs),
             let .amountBelowLimit(inputs, _, _), let .amountAboveLimit(inputs, _, _),
             let .outOfStock(inputs, _), let .quantityAboveLimit(inputs, _),
             let .unrecognised(_, _, inputs):
            return inputs
        case .orderMayExist(let after):
            return inputNames(of: after)
        case .authInvalid, .noSession, .renewalAbandoned, .serviceUnavailable, .connectionFailed,
             .stillProcessing, .sessionStoreFailed, .rateLimited, .codeInvalid, .codeExpired,
             .tooManyAttempts, .merchantNotFound, .orderNotFound, .endpointNotFound,
             .mixedCartNotSupported, .dailyLimitReached, .cryptoUnavailable, .merchantDisabled,
             .orderRefused, .unpaidOrdersPaused, .idempotencyConflict, .clientUnknown, .methodNotAllowed,
             .payloadTooLarge, .regionNotAllowed, .notAvailableOnNetwork, .unexpectedResponse:
            return []
        }
    }

    // One arm per case, no wildcard (a new error must get its own name): the complexity is the case count.
    // swiftlint:disable:next cyclomatic_complexity
    private static func caseName(of failure: CardsRelayError) -> String {
        switch failure {
        case .authInvalid: return "authInvalid"
        case .noSession: return "noSession"
        case .renewalAbandoned: return "renewalAbandoned"
        case .serviceUnavailable: return "serviceUnavailable"
        case .connectionFailed: return "connectionFailed"
        case .stillProcessing: return "stillProcessing"
        case .sessionStoreFailed: return "sessionStoreFailed"
        case .rateLimited: return "rateLimited"
        case .codeInvalid: return "codeInvalid"
        case .codeExpired: return "codeExpired"
        case .tooManyAttempts: return "tooManyAttempts"
        case .merchantNotFound: return "merchantNotFound"
        case .orderNotFound: return "orderNotFound"
        case .endpointNotFound: return "endpointNotFound"
        case .invalidInput: return "invalidInput"
        case .amountBelowLimit: return "amountBelowLimit"
        case .amountAboveLimit: return "amountAboveLimit"
        case .denominationNotOffered: return "denominationNotOffered"
        case .outOfStock: return "outOfStock"
        case .quantityAboveLimit: return "quantityAboveLimit"
        case .mixedCartNotSupported: return "mixedCartNotSupported"
        case .dailyLimitReached: return "dailyLimitReached"
        case .cryptoUnavailable: return "cryptoUnavailable"
        case .merchantDisabled: return "merchantDisabled"
        case .orderRefused: return "orderRefused"
        case .unpaidOrdersPaused: return "unpaidOrdersPaused"
        case .idempotencyConflict: return "idempotencyConflict"
        case .clientUnknown: return "clientUnknown"
        case .methodNotAllowed: return "methodNotAllowed"
        case .payloadTooLarge: return "payloadTooLarge"
        case .regionNotAllowed: return "regionNotAllowed"
        case .notAvailableOnNetwork: return "notAvailableOnNetwork"
        case .unrecognised: return "unrecognised"
        case .unexpectedResponse: return "unexpectedResponse"
        case .orderMayExist(let after): return caseName(of: after)
        }
    }
}

// MARK: - The order watch

extension CardsRelayLog {
    /// Why the watch did not ask, or could not keep or use what it was told. The call's own line names a failed call.
    enum WatchNote: String {
        case walletNotActive, askedToWait, signInRequired, otherAccount, notFoundByPayment, walletWiped
        case storeNotRead, storeNotWritten
        /// Whether and how the refund payment was named.
        case refundNamedById, refundNamedByFit, refundNotNamed, refundIdUnreadable, refundIdHeld, refundWalletNotRead
    }

    static func watchLine(_ note: WatchNote, orderId: String?, payment: Data) -> String {
        "watch \(subject(orderId, payment)) reason=\(note.rawValue)"
    }

    /// A change of the order state; no card field is written, only how many cards are stored.
    static func watchLine(_ read: CardsRelayOrderRead) -> String {
        var tokens = ["watch order=\(clean(read.orderId))",
                      "state=\(name(of: CardsRelayOrderStatus(wire: read.status)))"]
        if let reason = read.reason { tokens.append("reason=\(name(of: CardsRelayOrderReason(wire: reason)))") }
        if !read.cards.isEmpty { tokens.append("cards=\(read.cards.count)") }
        return tokens.joined(separator: " ")
    }

    private static func subject(_ orderId: String?, _ payment: Data) -> String {
        orderId.map { "order=\(clean($0))" } ?? "paymentTx=\(CardsRelayTransactionId.text(of: payment))"
    }
}

/// Writes a line only when it differs from the one before, so that a reason repeated at every check is written when
/// it changes.
final class CardsRelayChangedLines: @unchecked Sendable {
    private let lock = NSLock()
    private let sink: (String) -> Void
    private var last: String?

    init(sink: @escaping (String) -> Void) {
        self.sink = sink
    }

    func write(_ line: String) {
        lock.lock()
        defer { lock.unlock() }
        guard line != last else { return }
        last = line
        sink(line)
    }
}
