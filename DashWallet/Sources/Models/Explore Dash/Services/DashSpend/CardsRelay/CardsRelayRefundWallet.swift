//
//  CardsRelayRefundWallet.swift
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

/// The wallet's own payment for an order, and what it received from then on.
struct CardsRelayWalletPayments: Equatable {
    /// In duffs.
    let paidAmount: UInt64
    let paidAt: Date
    let incoming: [CardsRelayRefundFit.IncomingPayment]
}

protocol CardsRelayRefundWallet: Sendable {
    /// `nil` when the active wallet does not hold the payment or cannot be read.
    func payments(since payment: Data) async -> CardsRelayWalletPayments?
}

/// Read from the active wallet through the app's SwiftDashSDK boundary.
struct LiveCardsRelayRefundWallet: CardsRelayRefundWallet {
    /// A transaction's stored time can be earlier than the block time it shows; a day covers it.
    private static let slack: TimeInterval = 86_400

    func payments(since payment: Data) async -> CardsRelayWalletPayments? {
        await Task.detached {
            guard let own = SwiftDashSDKWalletSource.fetch(txid: payment),
                  let recent = SwiftDashSDKWalletSource.fetchRecentOrFail(
                      firstSeenSince: own.date.addingTimeInterval(-Self.slack))
            else { return nil }
            let incoming = recent.transactions.filter { $0.direction == .received }.map {
                CardsRelayRefundFit.IncomingPayment(txId: $0.txHashData, amount: $0.dashAmount, date: $0.date,
                                                    addresses: $0.outputReceiveAddresses)
            }
            return CardsRelayWalletPayments(paidAmount: own.dashAmount, paidAt: own.date, incoming: incoming)
        }.value
    }
}
