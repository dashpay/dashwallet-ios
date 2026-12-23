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
/// wallet's own P2PQKH addresses (`dash1q…`). A transfer and a withdrawal to
/// Core spend both. A move to Shielded, an identity top-up and a registration
/// paid from the Platform balance spend classical addresses only.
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

    /// The account a withdrawal to Core and its preflight use: as
    /// `transferAccount`, or, when every cached balance is zero, the lowest
    /// account that has an address. The cached balances only choose the
    /// account: the SDK reads the real ones. `nil` when the wallet has no
    /// Platform address at all.
    static func withdrawalAccount(classical: [Row], postQuantum: [Row]) -> UInt32? {
        richestAccount(classical + postQuantum, requiringCredits: false)
    }

    private static func richestAccount(_ rows: [Row], requiringCredits: Bool) -> UInt32? {
        var totals: [UInt32: UInt64] = [:]
        for row in rows {
            let sum = (totals[row.accountIndex] ?? 0).addingReportingOverflow(row.balance)
            totals[row.accountIndex] = sum.overflow ? .max : sum.partialValue
        }
        let best = totals.max { $0.value < $1.value || ($0.value == $1.value && $0.key > $1.key) }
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

    /// Says that `credits` of the Platform balance cannot be moved to
    /// Shielded yet; `nil` when there are none.
    static func notShieldableNote(postQuantumCredits credits: UInt64) -> String? {
        guard let amount = dashAmount(credits) else { return nil }
        return String(
            localized: "\(amount) DASH of your Platform balance can't be moved to Shielded yet. You can send it or withdraw it to your Core balance.",
            comment: "Platform to Shielded: the part of the balance on post-quantum addresses; the placeholder is a DASH amount")
    }

    /// `message`, followed by `notShieldableNote` when there is one.
    static func appendingNotShieldableNote(to message: String, postQuantumCredits: UInt64) -> String {
        guard let note = notShieldableNote(postQuantumCredits: postQuantumCredits) else { return message }
        return message + " " + note
    }

    /// Says that `credits` of the Platform balance cannot pay for an identity
    /// top-up or a registration yet; `nil` when there are none.
    static func notUsableForIdentityNote(postQuantumCredits credits: UInt64) -> String? {
        guard let amount = dashAmount(credits) else { return nil }
        return String(
            localized: "\(amount) DASH of your Platform balance can't be used for this yet. You can send it or withdraw it to your Core balance.",
            comment: "Identity top-up or username payment from Platform: the part of the balance on post-quantum addresses; the placeholder is a DASH amount")
    }

    /// `message`, followed by `notUsableForIdentityNote` when there is one.
    static func appendingNotUsableForIdentityNote(to message: String, postQuantumCredits: UInt64) -> String {
        guard let note = notUsableForIdentityNote(postQuantumCredits: postQuantumCredits) else { return message }
        return message + " " + note
    }

    /// Why Max of a move to Shielded filled in nothing: `headroom` when the
    /// classical addresses hold credits the move cannot carry, the
    /// not-shieldable note alone when only post-quantum addresses hold
    /// credits, `empty` when nothing does.
    static func shieldMaxUnavailableMessage(
        classicalCredits: UInt64, postQuantumCredits: UInt64, headroom: String, empty: String
    ) -> String {
        if classicalCredits > 0 {
            return appendingNotShieldableNote(to: headroom, postQuantumCredits: postQuantumCredits)
        }
        return notShieldableNote(postQuantumCredits: postQuantumCredits) ?? empty
    }

    private static func dashAmount(_ credits: UInt64) -> String? {
        let duffs = credits / 1000
        return duffs > 0 ? duffs.formattedDashAmountWithoutCurrencySymbol : nil
    }
}
