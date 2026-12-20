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

    /// What a transfer must leave on the source for its fee.
    enum TransferReserve: Equatable {
        /// The headroom the app keeps on top of the amount, in credits.
        case known(UInt64)
        /// The SDK decides it when it selects the inputs, and nothing reports
        /// it beforehand: no largest amount can be offered.
        case unknown
    }

    /// Whether a transfer may spend post-quantum addresses: the wallet holds
    /// credits there, or the network can credit them at any moment (the
    /// proved version is 16 or later, or not known).
    static func transferMaySpendPostQuantum(postQuantumCredits: UInt64, verifiedVersion: UInt32?) -> Bool {
        guard postQuantumCredits == 0, let verifiedVersion else { return true }
        return verifiedVersion >= PlatformRecipientPolicy.postQuantumProtocolVersion
    }

    /// The reserve of a transfer from a wallet holding `postQuantumCredits` on
    /// post-quantum addresses, on a network proved to be at `verifiedVersion`.
    ///
    /// A post-quantum input adds an archive fee that depends on how many such
    /// inputs the SDK selects, and the SDK has no transfer preflight, so the
    /// reserve is not known whenever the transfer may spend such an input.
    /// TODO(pv16-transfer-preflight): ask the SDK once it reports the largest
    /// transferable amount.
    static func transferReserve(
        postQuantumCredits: UInt64, verifiedVersion: UInt32?, classicalReserveCredits: UInt64
    ) -> TransferReserve {
        transferMaySpendPostQuantum(postQuantumCredits: postQuantumCredits, verifiedVersion: verifiedVersion)
            ? .unknown : .known(classicalReserveCredits)
    }

    /// Whether the fee a transfer's confirmation showed still describes the
    /// transfer about to be signed. A confirmation that named the classical
    /// figure no longer does once the transfer may spend post-quantum
    /// addresses.
    static func transferConfirmationHolds(
        feeShownAsUnknown: Bool, postQuantumCredits: UInt64, verifiedVersion: UInt32?
    ) -> Bool {
        feeShownAsUnknown
            || !transferMaySpendPostQuantum(postQuantumCredits: postQuantumCredits, verifiedVersion: verifiedVersion)
    }

    /// Shown where Max cannot be offered for a transfer.
    static let transferMaxUnavailableMessage = String(
        localized: "The fee for this transfer isn't known in advance, so the largest amount can't be filled in. Enter an amount instead.",
        comment: "Send from Platform: Max is unavailable while the transfer may spend post-quantum addresses")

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

    /// The fee row of a transfer's confirmation when the reserve is unknown.
    static let transferFeeUnknownText = String(
        localized: "Set when sent",
        comment: "Send from Platform confirmation: value of the Network fee row when the fee is not known before sending")

    /// Under the confirmation's figures when the reserve is unknown.
    static let transferFeeUnknownNote = String(
        localized: "The network sets the fee when the transfer is sent and takes it from your Platform balance on top of the amount.",
        comment: "Send from Platform confirmation: shown when the fee is not known before sending")

    /// The Total row of a transfer's confirmation when the reserve is
    /// unknown; `amount` is the formatted amount sent.
    static func transferTotalWithUnknownFee(amount: String) -> String {
        String(
            localized: "\(amount) + fee",
            comment: "Send from Platform confirmation: Total when the fee is not known before sending; the placeholder is a DASH amount")
    }

    private static func dashAmount(_ credits: UInt64) -> String? {
        let duffs = credits / 1000
        return duffs > 0 ? duffs.formattedDashAmountWithoutCurrencySymbol : nil
    }
}
