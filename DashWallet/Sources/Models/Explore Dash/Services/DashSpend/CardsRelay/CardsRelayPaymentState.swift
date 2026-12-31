//
//  CardsRelayPaymentState.swift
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

/// How the wallet's own send of a shielded payment ended. The raw value is the text of the column `sendResult`.
enum CardsRelaySendResult: String {
    case sent
    /// Only when it is known that no Dash left.
    case notSent
    /// Everything else, a cancelled task and an unknown error included.
    case unclear
}

/// What the wallet decided about a started shielded payment. The raw value is the text of the column `paymentState`.
enum CardsRelayPaymentState: String {
    case possiblyPaid, notSent, paid

    /// What the decision rests on. The raw value is the text of the column `paymentStateSource`.
    enum Source: String {
        case start, row, send, cardsRelay
    }

    /// The order's own payment in the wallet's history.
    enum Row {
        /// The history was read and has no such payment.
        case none
        case pending, confirmed, failed
        /// Also a status the app does not know, and a history that could not be read.
        case unknown
    }

    enum Evidence {
        case row(Row)
        case send(CardsRelaySendResult, Row)
        case answer(CardsRelayOrderStatus, CardsRelayOrderReason?)
    }

    /// - Parameter sendResult: what was reported earlier, `nil` when nothing was.
    /// - Returns: `nil` when the state stays as it is: the order is paid already, which is final, or the evidence says
    ///   nothing about the payment.
    static func decide(_ evidence: Evidence, current: CardsRelayPaymentState?,
                       sendResult: CardsRelaySendResult?) -> (state: CardsRelayPaymentState, source: Source)? {
        if current == .paid { return nil }
        switch evidence {
        case .row(let row): return decide(row, sendResult: sendResult)
        case let .send(result, row): return decide(row, sendResult: result)
        case let .answer(status, reason): return isReceived(status, reason) ? (.paid, .cardsRelay) : nil
        }
    }

    private static func decide(_ row: Row,
                               sendResult: CardsRelaySendResult?) -> (state: CardsRelayPaymentState, source: Source) {
        let withoutRow: (CardsRelayPaymentState, Source)
        switch sendResult {
        case .sent?: return (.paid, .send)
        case .notSent?: withoutRow = (.notSent, .send)
        case .unclear?: withoutRow = (.possiblyPaid, .send)
        case nil: withoutRow = (.possiblyPaid, .row)
        }
        switch row {
        case .confirmed: return (.paid, .row)
        case .failed: return (.notSent, .row)
        case .pending, .unknown: return (.possiblyPaid, .row)
        case .none: return withoutRow
        }
    }

    /// Whether CardsRelay's answer says that it received the payment.
    private static func isReceived(_ status: CardsRelayOrderStatus, _ reason: CardsRelayOrderReason?) -> Bool {
        switch status {
        case .paid, .fulfilled: return true
        case .unpaid, .unrecognised: return false
        case .rejected:
            switch reason {
            case .underpaid?, .refundPending?, .refunded?, .fulfilmentFailed?: return true
            case .quoteExpired?, .cancelled?, .unrecognised?, nil: return false
            }
        }
    }
}
