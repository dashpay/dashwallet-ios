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
/// read by reflection: the fields for tokens, login codes, card data, addresses, URIs, limits and CardsRelay's
/// message text (only its length) are never written. Ids are written as received if `clean` accepts them.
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

    /// Stands for a value the line does not take as it is (see `clean`, `cleanCode`, `cleanInputName`).
    static let unreadable = "<unreadable>"

    /// Resource ids and payment/refund transaction ids pass this check; error codes and input names have the
    /// narrower `cleanCode` and `cleanInputName`. Nothing accepted here can break the line.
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

    /// CardsRelay's error code, written only in its own form (`^[A-Z][A-Z0-9_]{0,47}$`): a value shaped like an
    /// address, a transaction id or a login code (mixed case, lowercase hex, digits first) never reaches the line.
    static func cleanCode(_ value: String) -> String {
        matches(value, first: { ("A"..."Z").contains($0) },
                rest: { ("A"..."Z").contains($0) || ("0"..."9").contains($0) || $0 == "_" }, maxLength: 48)
    }

    /// The name of an input CardsRelay refused, written only in a field name's form (`^[A-Za-z][A-Za-z0-9_.-]{0,31}$`):
    /// at most 32 characters, so neither an address (34) nor a transaction id (64) fits, and never digits first.
    static func cleanInputName(_ value: String) -> String {
        let isLetter: (Unicode.Scalar) -> Bool = { ("A"..."Z").contains($0) || ("a"..."z").contains($0) }
        return matches(value, first: isLetter,
                       rest: { isLetter($0) || ("0"..."9").contains($0) || "_.-".unicodeScalars.contains($0) },
                       maxLength: 32)
    }

    private static func matches(_ value: String, first: (Unicode.Scalar) -> Bool, rest: (Unicode.Scalar) -> Bool,
                                maxLength: Int) -> String {
        let scalars = value.unicodeScalars
        guard let head = scalars.first, scalars.count <= maxLength, first(head),
              scalars.dropFirst().allSatisfy(rest) else { return unreadable }
        return value
    }

    /// A txid of the server is written only as 64 hexadecimal characters.
    static func cleanTxId(_ txid: String) -> String {
        txid.utf8.count == 64 && txid.utf8.allSatisfy { Character(UnicodeScalar($0)).isHexDigit } ? txid : unreadable
    }

    /// `requestedId` names the id a read by id asked for; it is written for a failure only. An order success
    /// names the id the answer carries, a merchant success names none.
    /// `paymentNetwork` is the one a placement asked for; it is written for a failed shielded one only. An order
    /// success names the payment network the answer carries.
    static func line(call: Call, network: WalletEnvironment.NetworkKind, outcome: Outcome,
                     paymentTxId: String? = nil, requestedId: String? = nil,
                     paymentNetwork: CardsRelayPaymentNetwork? = nil) -> String {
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
            tokens += failedPlacementTokens(paymentNetwork)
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

    private static func failedPlacementTokens(_ paymentNetwork: CardsRelayPaymentNetwork?) -> [String] {
        switch paymentNetwork {
        case .shielded?: return ["paymentNetwork=\(name(of: CardsRelayPaymentNetwork.shielded))"]
        case .core?, nil: return []
        }
    }

    private static func orderTokens(_ order: CardsRelayOrder) -> [String] {
        var tokens = ["order=\(clean(order.id))", "status=\(name(of: order.status))",
                      "paymentNetwork=\(name(of: order.network))"]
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

    static func name(of network: CardsRelayOrderNetwork) -> String {
        switch network {
        case .core: return "core"
        case .shielded: return "shielded"
        case .notNamed: return "notNamed"
        case .unrecognised: return "unrecognised"
        }
    }

    static func name(of paymentNetwork: CardsRelayPaymentNetwork) -> String {
        switch paymentNetwork {
        case .core: return "core"
        case .shielded: return "shielded"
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
             let .unrecognised(_, _, inputs, _):
            return inputs
        case .orderMayExist(let after):
            return inputNames(of: after)
        case .authInvalid, .noSession, .renewalAbandoned, .serviceUnavailable, .connectionFailed,
             .stillProcessing, .sessionStoreFailed, .rateLimited, .codeInvalid, .codeExpired,
             .tooManyAttempts, .merchantNotFound, .orderNotFound, .endpointNotFound,
             .mixedCartNotSupported, .dailyLimitReached, .cryptoUnavailable, .merchantDisabled,
             .orderRefused, .unpaidOrdersPaused, .idempotencyConflict, .clientUnknown, .methodNotAllowed,
             .payloadTooLarge, .regionNotAllowed, .notAvailableOnNetwork, .unexpectedResponse,
             .shieldedPaymentsUnavailable:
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
        case .shieldedPaymentsUnavailable: return "shieldedPaymentsUnavailable"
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
        /// The call about a shielded order failed; its own line does not name the payment network.
        case notAnswered
        case storeNotRead, storeNotWritten
        /// Whether and how the refund payment was named.
        case refundNamedById, refundNamedByFit, refundNotNamed, refundIdUnreadable, refundIdHeld, refundWalletNotRead
    }

    static func watchLine(_ note: WatchNote, orderId: String?, purchase: GiftCardPurchaseKey) -> String {
        "watch \(subject(orderId, purchase)) reason=\(note.rawValue)"
    }

    /// A change of the order state; no card field is written, only how many cards are stored.
    static func watchLine(_ read: CardsRelayOrderRead) -> String {
        var tokens = ["watch \(subject(read.orderId, read.purchase))",
                      "state=\(name(of: CardsRelayOrderStatus(wire: read.status)))"]
        if let reason = read.reason { tokens.append("reason=\(name(of: CardsRelayOrderReason(wire: reason)))") }
        if !read.cards.isEmpty { tokens.append("cards=\(read.cards.count)") }
        return tokens.joined(separator: " ")
    }

    private static func subject(_ orderId: String?, _ purchase: GiftCardPurchaseKey) -> String {
        switch purchase {
        case .transaction(let txId):
            return orderId.map { "order=\(clean($0))" } ?? "paymentTx=\(CardsRelayTransactionId.text(of: txId))"
        case .shieldedOrder(let id):
            return "order=\(clean(id)) paymentNetwork=\(name(of: CardsRelayPaymentNetwork.shielded))"
        }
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

// MARK: - Shielded orders

extension CardsRelayLog {
    /// What was being read or written when the store failed.
    enum ShieldedAction: String, CaseIterable {
        case save, start, report, row, answer, remove
    }

    /// Why an order was not asked about at the app start.
    enum ShieldedSkip: String, CaseIterable {
        case signInRequired, startedLongAgo, walletNotActive, askedToWait
    }

    /// One line per step of a shielded order. A case takes only ids, states, sources and reasons, so no address,
    /// amount, note, email, card secret or text of an error can be put into a line.
    enum ShieldedStep {
        case saved(order: String)
        /// `from` is `nil` when the payment had no state yet.
        case stateChanged(order: String, from: CardsRelayPaymentState?, to: CardsRelayPaymentState,
                          source: CardsRelayPaymentState.Source)
        case startRefused(order: String, CardsRelayShieldedOrders.Refusal)
        /// A result was reported for a payment that was never started.
        case startMissing(order: String, CardsRelaySendResult)
        /// `order` is `nil` when the orders of a wallet were read together.
        case storageFailed(order: String?, ShieldedAction)
        /// The question at the app start waits until the wallet is opened and its history was read.
        case checkWaiting(order: String)
        case checkSkipped(order: String, ShieldedSkip)
        case removed(order: String)
    }

    static func shieldedLine(_ step: ShieldedStep) -> String {
        switch step {
        case .saved(let order): return shielded("saved", order)
        case let .stateChanged(order, from, to, source):
            return shielded("state", order, "from=\(from?.rawValue ?? "none")", "to=\(to.rawValue)",
                            "source=\(source.rawValue)")
        case let .startRefused(order, refusal): return shielded("startRefused", order, "reason=\(refusal.rawValue)")
        case let .startMissing(order, result): return shielded("startMissing", order, "result=\(result.rawValue)")
        case let .storageFailed(order, action): return shielded("storageFailed", order, "action=\(action.rawValue)")
        case .checkWaiting(let order): return shielded("checkWaiting", order)
        case let .checkSkipped(order, reason): return shielded("checkSkipped", order, "reason=\(reason.rawValue)")
        case .removed(let order): return shielded("removed", order)
        }
    }

    private static func shielded(_ step: String, _ order: String?, _ rest: String...) -> String {
        (["shielded=\(step)"] + [order.map { "order=\(clean($0))" }].compactMap { $0 }
            + ["paymentNetwork=\(name(of: CardsRelayPaymentNetwork.shielded))"] + rest).joined(separator: " ")
    }
}
