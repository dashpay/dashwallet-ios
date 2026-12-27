//
//  Created by Claude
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

import SwiftUI
import DashUIKit

/// Last stop before a username registration is submitted: the name, what it
/// costs, and an explicit acknowledgement that it cannot be changed.
///
/// Mirrors Android's `ConfirmUsernameRequestDialogFragment`, including its two
/// messages — the requested name and the instant companion are confirmed by
/// the same sheet, one after the other, and only the sentence differs.
struct ConfirmUsernameRequestSheet: View {
    /// Which name is being confirmed. The instant companion is registered in
    /// the same submission, so it gets its own pass through this sheet rather
    /// than being folded into the contested one's confirmation.
    enum Kind {
        case requested
        case instant
    }

    let kind: Kind
    let username: String
    /// What this pass moves from the wallet, in duffs.
    ///
    /// Zero for the instant companion of a new identity: it is a second DPNS
    /// name on the identity the contested submission just funded
    /// (`DWIdentityRegistrationCoordinator`, step 3.6 — `registerDpnsName`
    /// with no asset lock), so it is paid in that identity's credits and no
    /// further DASH is spent. The sheet says so with the figure itself, as
    /// the design does, rather than with a sentence. For an existing identity
    /// it is the top-up — or, on the companion pass, what the second name
    /// adds to it.
    let amountDuffs: UInt64
    /// Contested submissions spend the contest fee whatever the vote decides,
    /// which is the one thing about the amount that is not obvious.
    let showsContestFeeNote: Bool
    /// Set when an existing identity is topped up: `amountDuffs` is then only
    /// what moves from the wallet, and the contest fund — paid from the
    /// identity's credits — is stated separately so neither hides the other.
    var identityPaidContestFeeDuffs: UInt64? = nil
    let onConfirm: () -> Void

    /// Nothing is pre-accepted: the checkbox IS the acknowledgement, so
    /// Confirm stays disabled until it is ticked.
    @State private var hasAccepted = false

    var body: some View {
        content
            // The acceptance covers the amounts that were on screen: if
            // either figure moves while the sheet is up, it has to be given
            // again. An identity that already holds enough keeps its top-up
            // at zero while the contest fee it pays changes.
            .onChange(of: amountDuffs) { _, _ in hasAccepted = false }
            .onChange(of: identityPaidContestFeeDuffs) { _, _ in hasAccepted = false }
    }

    @ViewBuilder private var content: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(spacing: 20) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(title)
                        .dashFont(.title1)
                        .foregroundStyle(Color.dash.primaryText)

                    Text(message)
                        .dashFont(.body)
                        .foregroundStyle(Color.dash.primaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }

                amountSection
            }

            if let identityPaidContestFeeDuffs {
                Text(String(localized: "Added to your identity’s credits, which pay the \(identityPaidContestFeeDuffs.dashAmount.formattedDashAmountWithoutCurrencySymbol) DASH contest fee.",
                    comment: "DashPay › Create username › Confirm sheet: note. %@ = the contest fee in Dash. Contest = the masternode vote on a name."))
                    .dashFont(.footnote)
                    .foregroundStyle(Color.dash.secondaryText)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity)
                    .padding(.top, 10)
            }

            if showsContestFeeNote {
                Text(String(
                    localized: "The contest fee is spent when you submit and is not returned, even if you do not win the name.",
                    comment: "DashPay › Create username › Confirm sheet: note under the amount for a username that goes to a masternode vote (a contest)."))
                    .dashFont(.footnote)
                    .foregroundStyle(Color.dash.secondaryText)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity)
                    .padding(.top, 10)
            }

            acceptToggle
                .padding(.top, 24)
                .frame(maxWidth: .infinity)

            DashUIKit.DashButton(
                text: String(localized: "Confirm", comment: "DashPay › Create username › confirm request sheet: button, a verb: confirm and submit the username request."),
                isEnabled: hasAccepted,
                fillsWidth: true,
                size: .large,
                style: .filledBlue,
                action: onConfirm
            )
            .padding(.top, 20)
        }
        .padding(.horizontal, 40)
        .padding(.vertical, 20)
    }

    private var title: String {
        switch kind {
        case .requested:
            return String(localized: "Confirm username request",
                comment: "DashPay › Create username › Confirm sheet: title when the user confirms a username that will go to a masternode vote.")
        case .instant:
            return String(localized: "Confirm instant username",
                comment: "DashPay › Create username › Confirm sheet: title when the user confirms an instant username, one registered at once without a vote.")
        }
    }

    private var message: String {
        switch kind {
        case .requested:
            return String(localized: "You have chosen “\(username)” as your username. Please note that the username can NOT be changed once it is registered.",
                comment: "DashPay › Create username › Confirm sheet: text for a username that goes to a vote. %@ = the chosen username. NOT is stressed.")
        case .instant:
            return String(localized: "You chose \(username) as an instant username. Please note that the username can NOT be changed once it is registered.",
                comment: "DashPay › Create username › Confirm sheet: text for an instant username (no vote). %@ = the chosen username. NOT is stressed.")
        }
    }

    /// The cost, in the design system's amount presentation. `SwapAmountView`
    /// renders the Dash figure with its logo and the converted value under it,
    /// which is the layout the mock asks for; nothing here is editable.
    private var amountSection: some View {
        SwapAmountView(
            amount: amountDuffs.dashAmount.formattedDashAmountWithoutCurrencySymbol,
            secondaryText: fiatText,
            showDashLogo: true)
            .frame(maxWidth: .infinity)
    }

    /// nil while rates are unavailable — the sheet then shows the Dash figure
    /// alone rather than a placeholder that looks like a price.
    private var fiatText: String? {
        guard let fiatAmount = try? CurrencyExchanger.shared.convertDash(
                  amount: amountDuffs.dashAmount,
                  to: App.fiatCurrency) else { return nil }

        return NumberFormatter.fiatFormatter.string(from: fiatAmount as NSNumber)
    }

    private var acceptToggle: some View {
        Button {
            hasAccepted.toggle()
        } label: {
            HStack(spacing: 8) {
                Image(dash: hasAccepted
                    ? DashIcon.Checkbox.checkmarkChecked.source
                    : DashIcon.Checkbox.checkmarkUnchecked.source)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 20, height: 20)

                Text(String(localized: "I accept", comment: "Checkbox or switch label confirming the user accepts the terms just shown (spending confirmation, username request)."))
                    .dashFont(.subheadMedium)
                    .foregroundStyle(Color.dash.primaryText)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(Color.dash.blueAlpha5)
            .clipShape(Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Previews

#if DEBUG

/// The contested request: its cost and the fee note, nothing accepted yet,
/// so Confirm is greyed out.
#Preview("Requested name — contested") {
    ConfirmUsernameRequestSheet(
        kind: .requested,
        username: "TestUser01",
        amountDuffs: ContestedUsernameFee.Amounts.legacy.fundingDuffs,
        showsContestFeeNote: true,
        onConfirm: {})
        .background(Color.dash.primaryBackground)
}

/// The instant companion, confirmed on its own pass: its own title and
/// sentence, a zero amount, and no contest fee to warn about.
#Preview("Instant username") {
    ConfirmUsernameRequestSheet(
        kind: .instant,
        username: "TestUser012",
        amountDuffs: 0,
        showsContestFeeNote: false,
        onConfirm: {})
        .background(Color.dash.primaryBackground)
}

#endif
