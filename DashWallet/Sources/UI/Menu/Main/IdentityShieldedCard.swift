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

    let balance: Balance
    let heldNote: String?

    /// nil while the wallet has no identity, or it is not known whether it has one.
    init?(hasIdentity: Bool, state: IdentityShieldedState, heldCredits: UInt64, isBalanceHidden: Bool) {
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
    }
}

/// More › "Identity Shielded": the balance private payments from contacts arrive in.
struct IdentityShieldedCard: View {
    let model: IdentityShieldedCardModel

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(String(localized: "Identity Shielded",
                    comment: "More › card title, and the source label of a Home history row: the private balance of the user's identity, separate from the wallet's Shielded balance. A balance name, noun."))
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
                Text(heldNote)
                    .font(.footnote)
                    .foregroundColor(Color.dash.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .modifier(MenuViewModifier())
        .accessibilityIdentifier("more_identity_shielded")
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
            status(String(localized: "Syncing…",
                comment: "More › Identity Shielded card: stands in place of the amount while the wallet looks for this balance. A status, present participle."))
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
                hasIdentity: true, state: state, heldCredits: 0, isBalanceHidden: false) {
                IdentityShieldedCard(model: model)
            }
        }
    }
    .padding(20)
}
#endif
