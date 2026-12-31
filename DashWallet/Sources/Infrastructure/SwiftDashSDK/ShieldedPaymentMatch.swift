//
//  ShieldedPaymentMatch.swift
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
import SwiftDashSDK

/// A shielded payment the wallet saved before sending it.
protocol SavedShieldedPayment {
    /// The raw shielded address, 43 bytes.
    var recipientAddress: Data { get }
    /// The notes the payment spends, each named by its nullifier. Never logged: they link what was saved to a payment.
    var nullifiers: Set<Data> { get }
    var startedAtMs: UInt64 { get }
}

/// Tells which saved payment one row of the shielded history is.
struct ShieldedPaymentMatch: Equatable {
    let counterparty: Data
    /// Empty when the row names none, or when they cannot be read whole.
    let nullifiers: Set<Data>
    /// 0 when the time of the row is unknown.
    let createdAtMs: UInt64
    /// A row with a note position was rebuilt by a sync and can fold several payments together.
    let hasNotePosition: Bool

    /// - Returns: `nil` when the row is none of the payments; of several that fit, the one started last.
    func payment<Payment: SavedShieldedPayment>(in payments: [Payment]) -> Payment? {
        guard createdAtMs != 0, !hasNotePosition, !nullifiers.isEmpty else { return nil }
        return payments
            .filter {
                $0.recipientAddress == counterparty && $0.nullifiers == nullifiers && $0.startedAtMs <= createdAtMs
            }
            .max { $0.startedAtMs < $1.startedAtMs }
    }

    /// Splits nullifiers written one after another, 32 bytes each.
    /// - Returns: `nil` when the length does not fit, never a cut-off set.
    static func nullifiers(in bytes: Data) -> Set<Data>? {
        let length = 32
        guard bytes.count.isMultiple(of: length) else { return nil }
        return Set(stride(from: bytes.startIndex, to: bytes.endIndex, by: length).map { Data(bytes[$0..<$0 + length]) })
    }
}

extension ShieldedPaymentMatch {
    init(_ row: PersistentShieldedActivity) {
        self.init(counterparty: row.counterparty, nullifiers: Self.nullifiers(in: row.spentNullifiers) ?? [],
                  createdAtMs: row.createdAtMs, hasNotePosition: row.hasMinNotePosition)
    }
}
