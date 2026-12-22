//
//  CardsRelayOrderState.swift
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

/// What CardsRelay's answer about a paid order with no card means: the card screen's message and the support draft.
/// No text offers to pay again.
enum CardsRelayOrderState: CaseIterable, Equatable {
    case waiting, underpaid, expired, cancelled, refundPending, refunded, rejected

    /// Seconds after the payment from which a waiting order is said to take longer than usual.
    static let slowPoint: TimeInterval = 30

    /// - Parameters:
    ///   - status: the stored status string, `nil` while CardsRelay has never answered.
    ///   - reason: the stored reason string; read only for a rejected order.
    init(status: String?, reason: String?) {
        guard let status else {
            self = .waiting
            return
        }
        switch CardsRelayOrderStatus(wire: status) {
        case .unpaid, .paid, .fulfilled, .unrecognised: self = .waiting
        case .rejected: self = Self.rejected(reason.map(CardsRelayOrderReason.init(wire:)))
        }
    }

    private static func rejected(_ reason: CardsRelayOrderReason?) -> CardsRelayOrderState {
        switch reason {
        case .quoteExpired: return .expired
        case .underpaid: return .underpaid
        case .cancelled: return .cancelled
        case .refundPending: return .refundPending
        case .refunded: return .refunded
        case .fulfilmentFailed, .unrecognised, nil: return .rejected
        }
    }

    static func isTakingLonger(paidAt: Date, now: Date) -> Bool {
        now.timeIntervalSince(paidAt) >= slowPoint
    }

    var title: String {
        switch self {
        case .waiting: return String(localized: "Your gift card is on its way", comment: "DashSpend")
        case .underpaid: return String(localized: "The payment was too small", comment: "DashSpend")
        case .expired: return String(localized: "This order expired", comment: "DashSpend")
        case .cancelled: return String(localized: "This order was cancelled", comment: "DashSpend")
        case .refundPending: return String(localized: "A refund is on its way", comment: "DashSpend")
        case .refunded: return String(localized: "Payment returned", comment: "DashSpend")
        case .rejected: return String(localized: "This order was rejected", comment: "DashSpend")
        }
    }

    /// The second line. Only a waiting order can be taking longer.
    func detail(takingLonger: Bool) -> String? {
        switch self {
        case .waiting:
            return takingLonger ? String(localized: "This is taking longer than usual.", comment: "DashSpend") : nil
        case .underpaid:
            return String(localized: """
            CardsRelay will either accept it or return it to this wallet. Don't send anything more.
            """, comment: "DashSpend")
        case .expired:
            return String(localized: """
            It expired before your payment was received. If the payment reaches CardsRelay, they will complete the \
            order or return your Dash. Don't pay again.
            """, comment: "DashSpend")
        case .cancelled:
            return String(localized: "A payment that reached CardsRelay is returned. Don't pay again.",
                          comment: "DashSpend")
        case .refundPending:
            return String(localized: "Your payment is being returned to this wallet.", comment: "DashSpend")
        case .refunded:
            return String(localized: "Your payment was returned to this wallet.", comment: "DashSpend")
        case .rejected:
            return String(localized: "Contact Support for help.", comment: "DashSpend")
        }
    }
}
