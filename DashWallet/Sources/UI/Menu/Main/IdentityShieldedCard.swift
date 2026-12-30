//
//  IdentityShieldedCard.swift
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

import DashUIKit
import SwiftDashSDK
import SwiftUI

/// What the More card says about the private balance of the wallet's identity.
struct IdentityShieldedCardModel: Equatable {
    enum Balance: Equatable {
        case known(duffs: UInt64)
        /// The user hides balances (Autohide Balance, or a tap on the Home balance).
        case hidden
        case syncing
        case notKnown
    }

    /// What the card offers for the balance.
    enum Move: Equatable {
        /// Nothing to move, or nothing to say about it yet.
        case none
        case offered
        /// The wallet has not looked through the whole account yet.
        case syncing
        /// The fee takes all of it. `duffs` is the least a move costs; one of many small payments costs more.
        case belowFee(duffs: UInt64)
    }

    let balance: Balance
    let heldNote: String?
    let move: Move

    /// `received` is the SDK's last list of the account's payments, which says what a move could take along.
    /// nil while the wallet has no identity, or it is not known whether it has one.
    init?(
        hasIdentity: Bool, state: IdentityShieldedState, heldCredits: UInt64, received: ReceivedShieldedPayments?,
        isBalanceHidden: Bool
    ) {
        guard hasIdentity else { return nil }
        switch state {
        case .noIdentity:
            return nil
        case .unresolved, .syncing:
            balance = .syncing
        case .unknown:
            balance = .notKnown
        case .available(let credits):
            balance = isBalanceHidden ? .hidden : .known(duffs: credits / PlatformCreditsFormatter.creditsPerDuff)
        }
        heldNote = isBalanceHidden ? nil : ShieldedHeldAmount.text(heldCredits: heldCredits)
        move = Self.offer(credits: state.credits ?? 0, heldCredits: heldCredits, received: received)
    }

    private static func offer(credits: UInt64, heldCredits: UInt64, received: ReceivedShieldedPayments?) -> Move {
        // While a payment holds a part of the account, another move waits for it.
        guard credits > 0, heldCredits == 0, let received else { return .none }
        // The SDK then counts nothing as movable, which does not mean that the balance is too small.
        guard received.isAccountProved, received.isEstablished else { return .syncing }
        guard received.movableCredits == 0 else { return .offered }
        return .belowFee(duffs: PlatformWithdrawalAmountPolicy.minimumDuffs(received.loneTransferFee))
    }

    static func belowFeeText(leastFeeDuffs: UInt64) -> String {
        let fee = "\(leastFeeDuffs.formattedDashAmountWithoutCurrencySymbol) DASH"
        return String(localized: "This balance can't be moved now: the fee would take all of it. Moving it costs at least \(fee), and more when it is made of many small payments.",
            comment: "More › Identity Shielded card: why there is no Move button. %@ = the lowest network fee of a move with its currency sign, e.g. 0.0002 DASH. 'it' = the balance.")
    }
}

/// More › "Identity Shielded": the balance private payments from contacts arrive in.
struct IdentityShieldedCard: View {
    let model: IdentityShieldedCardModel
    let onMove: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(IdentityShieldedBalance.name)
                    .font(.subheadline.weight(.medium))
                    .foregroundColor(Color.dash.primaryText)
                Spacer(minLength: 8)
                balance
            }
            .accessibilityElement(children: .combine)
            Text(String(localized: "Private payments from your contacts arrive here.",
                comment: "More › Identity Shielded card: one line saying what this balance is for. Private = through the Shielded pool."))
                .font(.footnote)
                .foregroundColor(Color.dash.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
            if let heldNote = model.heldNote {
                note(heldNote)
            }
            move
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .modifier(MenuViewModifier())
        .accessibilityIdentifier("more_identity_shielded")
    }

    @ViewBuilder
    private var move: some View {
        switch model.move {
        case .none:
            EmptyView()
        case .offered:
            DashUIKit.DashButton(
                text: String(localized: "Move to Shielded",
                    comment: "More › Identity Shielded card button, and the title of the sheet it opens: moves this balance to the wallet's own Shielded balance. Verb."),
                fillsWidth: true,
                size: .medium,
                style: .tintedBlue,
                action: onMove)
                .padding(.top, 8)
                .accessibilityIdentifier("more_identity_shielded_move")
        case .syncing:
            note(Self.syncingText)
        case .belowFee(let duffs):
            note(IdentityShieldedCardModel.belowFeeText(leastFeeDuffs: duffs))
        }
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.footnote)
            .foregroundColor(Color.dash.secondaryText)
            .fixedSize(horizontal: false, vertical: true)
    }

    private static var syncingText: String {
        String(localized: "Syncing…",
            comment: "More › Identity Shielded card: stands in place of the amount while the wallet looks for this balance. A status, present participle.")
    }

    @ViewBuilder
    private var balance: some View {
        switch model.balance {
        case .known(let duffs):
            DashAmount(amount: Int64(clamping: duffs), font: .subheadline, dashSymbolFactor: 0.8, showDirection: false)
                .foregroundColor(Color.dash.primaryText)
        case .hidden:
            Image(systemName: "eye.slash")
                .foregroundColor(Color.dash.secondaryText)
                .accessibilityLabel(Text(String(localized: "Balance hidden",
                    comment: "More › Identity Shielded card: VoiceOver label of the crossed-out eye shown in place of the amount while the user hides balances. A status.")))
        case .syncing:
            status(Self.syncingText)
        case .notKnown:
            status(String(localized: "Balance not known yet",
                comment: "More › Identity Shielded card: stands in place of the amount when the wallet could not read this balance. A status."))
        }
    }

    private func status(_ text: String) -> some View {
        Text(text)
            .font(.subheadline)
            .foregroundColor(Color.dash.secondaryText)
    }
}

#if DEBUG
#Preview {
    VStack(spacing: 20) {
        ForEach(Array([IdentityShieldedState.available(credits: 10_000_000_000), .syncing, .unknown].enumerated()), id: \.offset) { _, state in
            if let model = IdentityShieldedCardModel(
                hasIdentity: true, state: state, heldCredits: 0, received: nil, isBalanceHidden: false) {
                IdentityShieldedCard(model: model, onMove: {})
            }
        }
    }
    .padding(20)
}
#endif
