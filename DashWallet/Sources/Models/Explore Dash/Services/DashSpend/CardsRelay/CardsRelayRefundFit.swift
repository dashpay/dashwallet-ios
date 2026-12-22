//
//  CardsRelayRefundFit.swift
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

/// Which incoming payment may be named a refund when CardsRelay gives no transaction id (AC-14).
enum CardsRelayRefundFit {
    /// The most a refund may fall short of the payment, in duffs. CardsRelay returns what it received less only the
    /// network fee (API guide, 10 December 2026).
    static let maxRefundFee: UInt64 = 100_000

    struct IncomingPayment: Equatable {
        /// Wire order.
        let txId: Data
        /// The wallet's time of the transaction.
        let date: Date
        /// What each of the wallet's addresses received in it, in duffs.
        let received: [String: UInt64]
    }

    /// - Parameters:
    ///   - paidAmount: the wallet's own payment for the order, in duffs, and `paidAt` its time.
    ///   - taken: transactions that carry a refund name already, or that CardsRelay gave for another order.
    /// - Returns: the one payment that fits; `nil` when none does or when several do.
    static func refundTxId(refundAddress: String?, paidAmount: UInt64, paidAt: Date, incoming: [IncomingPayment],
                           taken: Set<Data>) -> Data? {
        guard let refundAddress, !refundAddress.isEmpty else { return nil }
        let fits = incoming.filter {
            // Only what arrived at the refund address counts: the transaction's other outputs are not the refund.
            guard let amount = $0.received[refundAddress] else { return false }
            return $0.date > paidAt && amount <= paidAmount && paidAmount - amount <= maxRefundFee
                && !taken.contains($0.txId)
        }
        return fits.count == 1 ? fits[0].txId : nil
    }
}
