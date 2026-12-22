//
//  CardsRelayPurchaseLog.swift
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

private let logger = AppLogger(category: "cardsrelay-purchase")

/// One log line per step of a CardsRelay purchase, so an exported log shows where a purchase stopped (AC-19). A line
/// is built from the fields of its step only; no address, email, credential, attempt key or text of CardsRelay can be
/// put into one.
enum CardsRelayPurchaseLog {
    /// CardsRelay's quote against the price the Confirm sheet showed.
    struct Prices: Equatable {
        let quotedFiat: CardsRelayAmount
        let shownFiat: Decimal
        /// `nil` when the quoted amount cannot be read.
        let quotedDuffs: UInt64?
        let shownDuffs: UInt64
    }

    enum StopReason: Equatable {
        /// Less than 10 seconds after the last new order.
        case orderWait
        case offline, restoring, insufficientFunds
        case sessionEnded
        case noRefundAddress
        /// Another wallet or network than the purchase started on.
        case walletChanged
        /// The order call failed before anything was sent.
        case orderNotSent
        /// The stored session could not be read.
        case sessionNotRead
        /// The confirmed exchange rate went stale while the sheet was open; nothing was ordered.
        case staleRate
        /// The details could not be read again, and Confirm would have placed a new order over them.
        case merchantNotRead
        case notPayable(CardsRelayPayableOrder.Refusal)
        case quoteNotCovered, quoteExpired
        case notSaved, txIdNotWritten
        case pinCancelled
        case paymentNotSent
        case screenClosed
    }

    enum StoreAction: String {
        case clearTxId, markPaid, record, remove, read, readWallets, deleteWallet
    }

    /// What met a storage failure: a purchase the wallet user started, or a repair that runs again later (ADR-0085).
    enum Origin: Equatable { case purchase, background }

    enum Step: Equatable {
        case confirmTapped
        case orderPlaced(order: String, Prices)
        case refused(CardsRelayError)
        case orderUnknown(CardsRelayError)
        /// The unknown attempt is sent again under its key.
        case repeated
        case priceAccepted(order: String)
        case priceDeclined(order: String)
        case saved(order: String)
        case pinAsked(order: String)
        case paid(order: String, txId: Data)
        case outcomeUnknown(order: String, txId: Data)
        case stopped(StopReason, order: String?)
        /// The saved orders could not be read or changed; the reconciler tries again.
        case storageFailed(order: String?, StoreAction, Origin)
        /// The reconciler linked a payment to its order after the purchase was cut off.
        case linked(order: String, txId: Data)
        case removed(order: String)
    }

    enum Level: Equatable { case info, warning, error }

    static func write(_ step: Step) {
        let text = CardsRelayLog.prefix + line(for: step)
        switch level(of: step) {
        case .info: logger.info("\(text, privacy: .public)")
        case .warning: logger.warning("\(text, privacy: .public)")
        case .error: logger.error("\(text, privacy: .public)")
        }
    }

    /// A failure of a purchase the wallet user started is an error, one of a repair in the background a warning; what
    /// the wallet user chose themselves is neither.
    static func level(of step: Step) -> Level {
        switch step {
        case .confirmTapped, .orderPlaced, .repeated, .priceAccepted, .priceDeclined, .saved, .pinAsked, .paid,
             .linked, .removed:
            return .info
        case .refused, .orderUnknown, .outcomeUnknown:
            return .error
        case .storageFailed(_, _, let origin):
            switch origin {
            case .purchase: return .error
            case .background: return .warning
            }
        case .stopped(let reason, _):
            switch reason {
            case .orderWait, .pinCancelled, .screenClosed:
                return .info
            case .offline, .restoring, .insufficientFunds, .sessionEnded, .noRefundAddress, .walletChanged,
                 .orderNotSent, .sessionNotRead, .staleRate, .merchantNotRead,
                 .notPayable, .quoteNotCovered, .quoteExpired, .notSaved, .txIdNotWritten,
                 .paymentNotSent:
                return .error
            }
        }
    }

    // One arm per step: the complexity is the step count.
    // swiftlint:disable:next cyclomatic_complexity
    static func line(for step: Step) -> String {
        switch step {
        case .confirmTapped: return "purchase=confirmTapped"
        case let .orderPlaced(order, prices): return "purchase=orderPlaced \(id(order)) \(tokens(prices))"
        case .refused(let error): return "purchase=refused \(code(error))\(walletError(error))"
        case .orderUnknown(let error): return "purchase=orderUnknown \(code(error))"
        case .repeated: return "purchase=repeated"
        case .priceAccepted(let order): return "purchase=priceAccepted \(id(order))"
        case .priceDeclined(let order): return "purchase=priceDeclined \(id(order))"
        case .saved(let order): return "purchase=saved \(id(order))"
        case .pinAsked(let order): return "purchase=pinAsked \(id(order))"
        case let .paid(order, txId): return "purchase=paid \(id(order)) \(transaction(txId))"
        case let .outcomeUnknown(order, txId): return "purchase=outcomeUnknown \(id(order)) \(transaction(txId))"
        case let .stopped(reason, order):
            return "purchase=stopped reason=\(name(of: reason))" + (order.map { " \(id($0))" } ?? "")
        case let .storageFailed(order, action, _):
            return "purchase=storageFailed" + (order.map { " \(id($0))" } ?? "") + " action=\(action.rawValue)"
        case let .linked(order, txId): return "purchase=linked \(id(order)) \(transaction(txId))"
        case .removed(let order): return "purchase=removed \(id(order))"
        }
    }

    // MARK: - Tokens

    private static func id(_ order: String) -> String { "order=\(CardsRelayLog.clean(order))" }

    /// The txid as block explorers show it.
    private static func transaction(_ txIdWire: Data) -> String { "tx=\(Data(txIdWire.reversed()).hexEncodedString())" }

    private static func code(_ error: CardsRelayError) -> String { "code=\(error.wireCode ?? "none")" }

    /// The wallet picks the refund address by itself, so one CardsRelay does not accept is the wallet's own error.
    private static func walletError(_ error: CardsRelayError) -> String {
        guard case .invalidInput(let inputs) = error, inputs.contains("refundAddress") else { return "" }
        return " walletError=refundAddress"
    }

    private static func tokens(_ prices: Prices) -> String {
        let quotedUSD = prices.quotedFiat.decimal == nil ? CardsRelayLog.unreadable
            : CardsRelayLog.clean(prices.quotedFiat.text)
        return ["quotedUSD=\(quotedUSD)", "shownUSD=\(prices.shownFiat)",
         "quotedDuffs=\(prices.quotedDuffs.map(String.init) ?? "unknown")", "shownDuffs=\(prices.shownDuffs)"]
            .joined(separator: " ")
    }

    /// The name of the case; for an order that cannot be paid, with the reason.
    private static func name(of reason: StopReason) -> String {
        if case .notPayable(let refusal) = reason { return "notPayable.\(refusal.rawValue)" }
        return "\(reason)"
    }
}
