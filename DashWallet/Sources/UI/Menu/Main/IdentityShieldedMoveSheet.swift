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

/// "Move to Shielded", opened from the Identity Shielded card: what the move
/// brings, what it costs and what it leaves behind, then the button that starts
/// it. The PIN follows the button.
struct IdentityShieldedMoveSheet: View {
    @ObservedObject var viewModel: IdentityShieldedMoveViewModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        DashUIKit.BottomSheet.selfSizing(
            title: String(localized: "Move to Shielded",
                comment: "More › Identity Shielded card button, and the title of the sheet it opens: moves this balance to the wallet's own Shielded balance. Verb."),
            showBackButton: .constant(false),
            isDismissalEnabled: .constant(!viewModel.isMoving),
            isCloseButtonEnabled: !viewModel.isMoving,
            onClose: { dismiss() },
            content: { CappedSheetBody { content } })
            .task { await viewModel.price() }
            .onChange(of: viewModel.phase) { _, phase in
                if phase == .sent { dismiss() }
            }
    }

    @ViewBuilder
    private var content: some View {
        VStack(spacing: 16) {
            switch viewModel.phase {
            case .pricing, .sent:
                SwiftUI.ProgressView()
                    .frame(maxWidth: .infinity, minHeight: 120)
            case .review(let review, let changed):
                if changed {
                    note(String(localized: "The amounts changed. Check them again.",
                        comment: "Move to Shielded sheet: shown when the balance changed between the review and the PIN; nothing was sent."))
                }
                amounts(review)
                moveButton(isMoving: false)
            case .moving(let review):
                amounts(review)
                moveButton(isMoving: true)
            case .mayHaveBeenSent(let text):
                note(text)
                closeButton
            case .notSent(let text, let offersRetry):
                note(text)
                if offersRetry { retryButton } else { closeButton }
            }
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 20)
    }

    private func amounts(_ review: IdentityShieldedMoveReview) -> some View {
        VStack(spacing: 0) {
            row(String(localized: "Arrives in Shielded",
                comment: "Move to Shielded sheet › row label: the amount the Shielded balance receives, after the fee. Verb, third person."),
                duffs: review.arrivesDuffs)
            row(String(localized: "Network fee",
                comment: "Move to Shielded sheet › row label: the fee the network takes for the move. Noun."),
                duffs: review.feeDuffs)
            if let stays = review.staysDuffs {
                row(String(localized: "Stays here",
                    comment: "Move to Shielded sheet › row label: the part of the Identity Shielded balance this move cannot take along. Verb, third person."),
                    duffs: stays)
            }
        }
        .padding(6)
        .background(Color.dash.secondaryBackground)
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    private func row(_ label: String, duffs: UInt64) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 20) {
            Text(label)
                .dashFont(.subheadMedium)
                .foregroundColor(Color.dash.tertiaryText)
            Spacer(minLength: 0)
            DashAmount(amount: Int64(clamping: duffs), font: .subheadline, dashSymbolFactor: 0.8, showDirection: false)
                .foregroundColor(Color.dash.primaryText)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 12)
        .accessibilityElement(children: .combine)
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .dashFont(.subhead)
            .foregroundColor(Color.dash.secondaryText)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity)
    }

    private func moveButton(isMoving: Bool) -> some View {
        DashUIKit.DashButton(
            text: String(localized: "Move",
                comment: "Move to Shielded sheet › button that starts the move after the amounts were shown; the PIN follows. Verb."),
            isEnabled: !isMoving,
            isLoading: isMoving,
            fillsWidth: true,
            size: .large,
            style: .filledBlue,
            action: { Task { await viewModel.move() } })
            .accessibilityIdentifier("identity_shielded_move_confirm")
    }

    private var retryButton: some View {
        DashUIKit.DashButton(
            text: String(localized: "Try again",
                comment: "Button, a verb: repeat the action that just failed. Shown under an error on many screens."),
            fillsWidth: true,
            size: .large,
            style: .filledBlue,
            action: { Task { await viewModel.price() } })
            .accessibilityIdentifier("identity_shielded_move_retry")
    }

    private var closeButton: some View {
        DashUIKit.DashButton(
            text: String(localized: "Close",
                comment: "Move to Shielded sheet: button, a verb: closes the sheet."),
            fillsWidth: true,
            size: .large,
            style: .tintedGray,
            action: { dismiss() })
            .accessibilityIdentifier("identity_shielded_move_close")
    }
}
