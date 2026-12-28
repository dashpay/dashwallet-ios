//
//  OwnPlatformFunds.swift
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
//

import Foundation

/// The wallet's Platform credits by address type, and the rules that follow
/// from where they sit (docs/adr/0103).
///
/// Classical addresses are P2PKH (`dash1k…`); post-quantum ones are the
/// wallet's own P2PQKH addresses (`dash1q…`). A transfer, a withdrawal to
/// Core, a move to Shielded, an identity top-up and a registration paid from
/// the Platform balance spend both.
enum OwnPlatformFunds {
    /// One address: its Platform payment account and its balance in credits.
    struct Row: Equatable {
        let accountIndex: UInt32
        let balance: UInt64
    }

    /// The Platform payment account a transfer spends from: the one holding
    /// the most credits over both address types, the lowest index on a tie.
    /// `nil` when no address holds credits.
    static func transferAccount(classical: [Row], postQuantum: [Row]) -> UInt32? {
        richestAccount(classical + postQuantum, requiringCredits: true)
    }

    /// The credits on every address, of both types, of the account a transfer
    /// spends from (`transferAccount`). An overflowing sum saturates. `nil`
    /// when no address holds credits.
    static func transferAccountCredits(classical: [Row], postQuantum: [Row]) -> UInt64? {
        guard let account = transferAccount(classical: classical, postQuantum: postQuantum) else { return nil }
        return totals(classical + postQuantum)[account]
    }

    /// The account a withdrawal to Core and its preflight use: as
    /// `transferAccount`, or, when every cached balance is zero, the lowest
    /// account that has an address. The cached balances only choose the
    /// account: the SDK reads the real ones. `nil` when the wallet has no
    /// Platform address at all.
    static func withdrawalAccount(classical: [Row], postQuantum: [Row]) -> UInt32? {
        richestAccount(classical + postQuantum, requiringCredits: false)
    }

    private static func totals(_ rows: [Row]) -> [UInt32: UInt64] {
        rows.reduce(into: [:]) { totals, row in
            let sum = (totals[row.accountIndex] ?? 0).addingReportingOverflow(row.balance)
            totals[row.accountIndex] = sum.overflow ? .max : sum.partialValue
        }
    }

    private static func richestAccount(_ rows: [Row], requiringCredits: Bool) -> UInt32? {
        let best = totals(rows).max { $0.value < $1.value || ($0.value == $1.value && $0.key > $1.key) }
        guard let best, !requiringCredits || best.value > 0 else { return nil }
        return best.key
    }

    /// One of the wallet's own post-quantum addresses, as far as choosing
    /// among them needs it.
    struct Slot: Equatable {
        let hash: Data
        let accountIndex: UInt32
        let addressIndex: UInt32
        let isUsed: Bool
        /// The balance last proven; zero while no proof has spoken for it.
        var balance: UInt64 = 0
        /// Whether a proof has spoken for the address, so `balance` is known.
        var isBalanceProven = true
    }

    /// The own post-quantum address that takes what is left of a Core →
    /// Platform funding after `recipient` got its amount: another address of
    /// the recipient's account, an unused one before a used one, the lowest
    /// index first. `nil` when the account has no other address.
    static func remainderSlot(among slots: [Slot], recipient: Data) -> Slot? {
        guard let account = slots.first(where: { $0.hash == recipient })?.accountIndex else { return nil }
        return slots
            .filter { $0.accountIndex == account && $0.hash != recipient }
            .min { ($0.isUsed ? 1 : 0, $0.addressIndex) < ($1.isUsed ? 1 : 0, $1.addressIndex) }
    }

    /// Whether a pass over the own addresses may be compared with the last
    /// one for received payments. Every post-quantum address has its text
    /// form, or the read of the forms finished and the ones still without a
    /// form hold nothing.
    static func activityCanBeObserved(
        slots: [Slot], hasForm: (Data) -> Bool, formsReadFinished: Bool
    ) -> Bool {
        let formless = slots.filter { !hasForm($0.hash) }
        return formless.isEmpty || (formsReadFinished && formless.allSatisfy { $0.balance == 0 })
    }
}
