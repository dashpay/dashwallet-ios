//
//  Created by Roman Chornyi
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

/// Which balance pays for the registration, asked as its own step: shielded
/// funds leave the username unlinkable, transparent ones publish the link on
/// chain. The recommendation lives in the copy — the choice is the user's.
///
/// The pick is a `DWIdentityFundingSource` rather than a private enum of its
/// own, so it hands straight to
/// `DWIdentityRegistrationBridge.shared.preferredFundingSource` with no
/// translation step in between.
struct UsernameFundingPrivacyScreen: View {
    @StateObject private var viewModel: CreateUsernameViewModel

    /// Nothing is preselected on purpose. Picking for the user would make the
    /// privacy consequence something they passed through rather than chose,
    /// so Continue stays disabled until a row is tapped.
    @State private var selection: DWIdentityFundingSource?
    /// The shield-first variant, after "Continue without privacy" with more
    /// than one transparent balance to pay from: the tip gives way to a
    /// choice between them.
    @State private var isChoosingTransparentSource = false

    /// A funding source was chosen and the flow may move on.
    var onContinue: (DWIdentityFundingSource) -> Void
    /// Send the user off to shield funds first. Only reachable from the
    /// variant below, where there is nothing shielded to spend. `nil` means
    /// the host has nowhere to send them, and the button is disabled rather
    /// than offered and dead.
    var onShieldFunds: (() -> Void)?

    init(
        onContinue: @escaping (DWIdentityFundingSource) -> Void,
        onShieldFunds: (() -> Void)? = nil
    ) {
        self.onContinue = onContinue
        self.onShieldFunds = onShieldFunds
        // The same shared instance the rest of the flow runs on, so the
        // readiness this screen branches on is the one the form will spend.
        _viewModel = StateObject(wrappedValue: CreateUsernameViewModel.shared)
    }

    #if DEBUG
    /// Preview-only entry point, mirroring `JoinDashPayScreen`: a posed view
    /// model so the canvas never builds `CreateUsernameViewModel.shared`.
    init(
        previewViewModel: CreateUsernameViewModel,
        onContinue: @escaping (DWIdentityFundingSource) -> Void = { _ in },
        onShieldFunds: (() -> Void)? = nil
    ) {
        self.onContinue = onContinue
        self.onShieldFunds = onShieldFunds
        _viewModel = StateObject(wrappedValue: previewViewModel)
    }
    #endif

    /// Whether the shielded balance can pay for this registration *now* —
    /// funded, matured and past the pool minimum — or the registration
    /// reuses an identity that needs nothing. Anything less takes the
    /// shield-first variant, whose tip is what explains the wait.
    private var canPayFromShielded: Bool {
        CreateUsernameViewModel.shieldedPays(
            identityTopUpDuffs: viewModel.identityTopUpDuffsOrStandard,
            shieldedReady: viewModel.hasReadyShieldedFunding)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {

            Spacer()
                .frame(maxHeight: 20)

            VStack(spacing: 20) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(String(localized: "Make your username private",
                        comment: "Join DashPay › Make your username private: screen title of the step that chooses which balance pays for the username."))
                        .dashFont(.title1)
                        .foregroundStyle(Color.dash.primaryText)
                        // Both lines wrap rather than truncate: the sheet that
                        // hosts this screen cross-fades its pages in a ZStack,
                        // which proposes an ideal width first, and the title is
                        // wider than the sheet on one line.
                        .fixedSize(horizontal: false, vertical: true)

                    Text(String(localized: "To help keep your payment activity private, we recommend paying for the username from your shielded balance",
                        comment: "Join DashPay › Make your username private: description under the title. Shielded balance = the wallet's private balance."))
                        .dashFont(.body)
                        .foregroundStyle(Color.dash.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.vertical, 20)

            if !showsPicker {
                Spacer()
                    .frame(maxHeight: 20)
            }

            if showsPicker {
                fundingOptions
            } else {
                shieldFirstTip
            }

            if showsPicker {
                Spacer()
                    .frame(maxHeight: 20)
            }

            if showsPicker {
                continueButton
            } else {
                shieldFirstButtons
            }
        }
        .padding(.horizontal, 40)
    }

    /// The picker is shown when shielded funds can pay, and in the
    /// shield-first variant once the user has gone without privacy and has a
    /// transparent choice to make.
    private var showsPicker: Bool {
        canPayFromShielded || isChoosingTransparentSource
    }

    // MARK: - Shielded funds are spendable: let the user choose

    private var fundingOptions: some View {
        VStack(spacing: 20) {
            // Absent when privacy was declined: an option that cannot be taken.
            if canPayFromShielded {
                DashUIKit.SimpleSelect(
                    title: String(localized: "Shielded balance", comment: "DashPay › Create username › Pay for username screen: option to pay from the private Shielded balance."),
                    description: String(localized: "Keeps your username private",
                        comment: "Join DashPay › Make your username private: description under the 'Shielded balance' option, the private way to pay."),
                    isSelected: selection == .shielded,
                    action: { selection = .shielded })
            }

            DashUIKit.SimpleSelect(
                title: String(localized: "Dash balance",
                    comment: "Create username: option title and name of the paying balance in a sentence. Dash balance = the normal (not Shielded) balance."),
                description: String(localized: "Funds will be traceable to your username",
                    comment: "Join DashPay › Make your username private: description under the 'Dash balance' option; paying from it links the funds to the username publicly."),
                isSelected: selection == .core,
                action: { selection = .core })

            if offersPlatformBalance {
                DashUIKit.SimpleSelect(
                    title: String(localized: "Platform balance",
                        comment: "DashPay › Create username › Pay for username screen: option to pay from the Platform balance. Platform = Dash Platform."),
                    // With the amount: this is the one balance the user cannot
                    // see anywhere but the advanced-mode breakdown, so "is
                    // there enough in it" is not a question the row can leave
                    // open.
                    description: String(localized: "Pays from your \(viewModel.platformPaymentBalance) Dash already on Platform",
                        comment: "Make your username private: description of the 'Platform balance' option. %@ = an amount of Dash, no currency sign (e.g. 0.05)."),
                    isSelected: selection == .platformPayment,
                    action: { selection = .platformPayment })
            }
        }
        .padding(.top, 10)
        .padding(.bottom, 20)
        .onChange(of: offersPlatformBalance) { offers in
            // The mode can be switched off from another screen while this one
            // is up. Leaving the pick on a row that is no longer offered would
            // fund the registration from a balance the user can no longer see.
            if !offers, selection == .platformPayment { selection = nil }
            // With Platform gone the choice left is Core alone, and the
            // shield-first buttons already make it.
            if !offers, !canPayFromShielded { isChoosingTransparentSource = false }
        }
    }

    /// Platform credits are an advanced-mode balance: the mode is what shows
    /// it on Home at all, so paying a username from it is offered only there —
    /// and only when there is enough of it to cover this registration.
    private var offersPlatformBalance: Bool {
        viewModel.canOfferPlatformFunding
    }

    private var continueButton: some View {
        DashUIKit.DashButton(
            text: String(localized: "Continue", comment: "Button, a verb: go on to the next step."),
            isEnabled: selection != nil,
            fillsWidth: true,
            size: .large,
            style: .filledBlue,
            action: {
                guard let selection else { return }
                // Recorded on the shared model, not just handed to the
                // callback: the create form reads it from there, because the
                // route to that form passes through a dispatcher that carries
                // no payload.
                viewModel.chooseFundingSource(selection)
                onContinue(selection)
            }
        )
        .padding(.vertical, 20)
    }

    // MARK: - Nothing shielded to spend: offer to shield first

    /// No picker here on purpose: with nothing spendable behind it, a
    /// "Shielded balance" row would be an option that cannot be taken. The
    /// choice becomes shield-now versus go-without, and the tip carries the
    /// part the user cannot see — that shielding is fast but privacy is not
    /// immediate.
    private var shieldFirstTip: some View {
        DashUIKit.SystemMessageView(
            title: tipTitle,
            subtitle: tipMessage,
            icon: tipIcon,
            backgroundColor: tipBackground
        )
        // The sheet sizes itself to what it measures, and hands the content
        // back that same height — so anything that can be squeezed settles
        // squeezed. The message must report its full height instead, or a
        // three-line tip renders as two and an ellipsis.
        .fixedSize(horizontal: false, vertical: true)
        .padding(.vertical, 20)
    }

    /// The readiness state this screen is explaining. `.ready` never reaches
    /// here — `canPayFromShielded` takes the picker branch instead — so the
    /// three blockers below are the whole vocabulary: no funds yet, funds
    /// still resting, or a shared pool under the consensus minimum. They are
    /// the rows the retired "Get ready to join DashPay" checklist showed.
    private var readinessState: ShieldedIdentityFundingReadiness.State? {
        viewModel.shieldedReadiness?.state
    }

    private var tipTitle: String {
        switch readinessState {
        case .maturing:
            return String(localized: "Funds are resting", comment: "Make your username private: info box title. Resting = shielded funds wait a few hours until they can pay.")
        case .poolTooSmall:
            return String(localized: "Privacy pool too small",
                comment: "Join DashPay › Make your username private: title of the warning when the network's shared privacy pool holds too few funds for a private registration.")
        case .balanceUpdating:
            return String(localized: "Syncing", comment: "A shielded balance held after a transfer")
        case .needsFunding where shieldedCredits > 0:
            // Something IS shielded, just not enough: a generic privacy tip
            // reads as "nothing happened" to someone who just shielded funds.
            return String(localized: "Not enough shielded funds",
                comment: "Join DashPay › Make your username private: title of the info box when the shielded (private) balance is not enough to pay for the username.")
        case .needsFunding, .ready, nil:
            return String(localized: "Privacy tip", comment: "DashPay › Create username › Pay for username screen: title of the tip box about keeping the username private.")
        }
    }

    /// What the wallet holds shielded, in credits. Drives whether the funding
    /// blocker is "you have none" or "you have some, but short".
    private var shieldedCredits: UInt64 {
        viewModel.shieldedReadiness?.unspentCredits ?? 0
    }

    /// What a private registration for this name costs, in credits: 0.03 DASH
    /// for a standard name, 0.25 for a contested one.
    private var requiredCredits: UInt64 {
        viewModel.shieldedReadiness?.requiredCredits
            ?? ShieldedIdentityFundingReadiness.standardDenominationCredits
    }

    /// Credits → the DASH text the rest of the flow prints (÷1000 to duffs).
    private static func dashText(_ credits: UInt64) -> String {
        (credits / 1_000).dashAmount.formattedDashAmountWithoutCurrencySymbol
    }

    private var tipIcon: DashIconSource {
        switch readinessState {
        case .maturing, .balanceUpdating:
            // The message is about when, not about what to do.
            return DashIcon.SystemMessage.timerSmall.source
        case .poolTooSmall:
            return DashIcon.SystemMessage.warningTriangle.source
        case .needsFunding, .ready, nil:
            return DashIcon.SystemMessage.infoRectSmall.source
        }
    }

    /// Only the pool blocker is styled as a warning: it is the one state the
    /// user cannot clear by doing anything in this wallet.
    private var tipBackground: Color {
        if case .poolTooSmall = readinessState {
            return Color.dash.orangeAlpha10
        }

        return Color.dash.blueAlpha5
    }

    /// Each blocker says what is missing and, where the wallet knows it, the
    /// number behind it: the readiness snapshot carries the actual `readyAt`
    /// minute and the actual pool count, so neither has to be vague.
    private var tipMessage: String {
        // An existing identity is topped up, never funded from Shielded:
        // the registration's own refusal says what to do instead.
        if let topUp = CreateUsernameViewModel.shieldedUnpayableTopUp(identityTopUpDuffs: viewModel.identityTopUpDuffsOrStandard) {
            return DWIdentityRegistrationCoordinator.CoordinatorError
                .shieldedTopUpUnavailable(neededDuffs: topUp).errorDescription ?? ""
        }

        switch readinessState {
        case .maturing(let readyAt):
            let time = DateFormatter.localizedString(from: readyAt, dateStyle: .none, timeStyle: .short)
            return String(localized: "Your shielded funds are resting. They will be ready around \(time) — creating your username before then links it to where the funds came from.",
                comment: "Join DashPay › Make your username private: message while shielded funds rest (wait until usable). %@ = a time of day (e.g. 3:45 PM).")

        case .poolTooSmall(let current):
            // Shielding more of your own funds does not move this number, so
            // the copy says what the wait is actually on.
            return CreateUsernameViewModel.shieldedPoolTooSmallMessage(current: current)

        case .balanceUpdating(let pending):
            return ShieldedIdentityFundingReadiness.heldText(pending: pending)

        case .needsFunding(let shortfallCredits) where shieldedCredits > 0:
            // The case this screen used to answer with silence: funds were
            // shielded, the screen looked identical, and nothing said how
            // much was still missing.
            return String(localized: "Your shielded balance holds \(Self.dashText(shieldedCredits)) of the \(Self.dashText(requiredCredits)) Dash a private registration needs. Add \(CreateUsernameViewModel.shieldedShortfallDuffs(shortfallCredits).dashAmount.formattedDashAmountWithoutCurrencySymbol) Dash more, then let it rest a few hours.",
                comment: "Make your username private: message. Amounts in Dash: first %@ = shielded now, second %@ = needed, third %@ = still to add.")

        case .needsFunding, .ready, nil:
            // Nothing shielded yet (or no snapshot at all): name the amount
            // rather than only the wait.
            return String(localized: "Paying privately takes at least \(Self.dashText(requiredCredits)) Dash in your shielded balance. Funds move there in seconds, then rest a few hours before they can pay for a username.",
                comment: "Make your username private: message. %@ = the minimum amount of Dash, no currency sign (e.g. 0.03). Rest = wait until usable.")
        }
    }

    /// Shielding helps only when funds are what is missing. While they rest,
    /// or while the shared pool is short, the button would send the user off
    /// to do something that changes nothing — so it is offered disabled
    /// rather than acted on and silently wasted.
    private var canShieldFundsNow: Bool {
        guard onShieldFunds != nil else { return false }
        if CreateUsernameViewModel.shieldedUnpayableTopUp(identityTopUpDuffs: viewModel.identityTopUpDuffsOrStandard) != nil { return false }

        switch readinessState {
        case .maturing, .poolTooSmall, .balanceUpdating:
            return false
        case .needsFunding, .ready, nil:
            return true
        }
    }

    private var shieldFirstButtons: some View {
        VStack(spacing: 20) {
            DashUIKit.DashButton(
                text: String(localized: "Shield your funds first",
                    comment: "Join DashPay › Make your username private: button that takes the user to move funds into the shielded (private) balance before registering."),
                isEnabled: canShieldFundsNow,
                fillsWidth: true,
                size: .large,
                style: .filledBlue,
                action: { onShieldFunds?() }
            )

            // Going without privacy is still a choice of balance. With Platform
            // credits on offer it is asked, not made: the form holds whatever
            // is picked here and never swaps it, so a source the app chose
            // would stick. With Core the only transparent balance, there is
            // nothing to ask.
            DashUIKit.DashButton(
                text: String(localized: "Continue without privacy",
                    comment: "Join DashPay › Make your username private: button to pay for the username from a non-private balance."),
                fillsWidth: true,
                size: .large,
                style: .tintedBlue,
                action: {
                    if offersPlatformBalance {
                        selection = nil
                        isChoosingTransparentSource = true
                    } else {
                        viewModel.chooseFundingSource(.core)
                        onContinue(.core)
                    }
                }
            )
        }
        .padding(.bottom, 20)
    }
}

// MARK: - Previews

#if DEBUG

/// Shielded funds are spendable: both rows offered, nothing chosen yet, so
/// Continue is greyed out.
#Preview("Shielded ready — nothing picked") {
    UsernameFundingPrivacyScreen(
        previewViewModel: .makeForPreview(
            balance: "0.30999774",
            hasMinimumRequiredBalance: true,
            shieldedReadiness: ShieldedIdentityFundingReadiness.Snapshot(
                state: .ready,
                requiredCredits: ShieldedIdentityFundingReadiness.standardDenominationCredits,
                matureCredits: ShieldedIdentityFundingReadiness.standardDenominationCredits,
                unspentCredits: ShieldedIdentityFundingReadiness.standardDenominationCredits,
                poolNoteCount: 8)))
        .background(Color.dash.primaryBackground)
}

/// Nothing shielded to spend: the picker gives way to the tip and the
/// shield-first pair. Shielding is exactly what is missing, so the button is
/// live (the host passes `onShieldFunds`).
#Preview("Nothing shielded — shield first") {
    UsernameFundingPrivacyScreen(
        previewViewModel: .makeForPreview(
            balance: "0.30999774",
            hasMinimumRequiredBalance: true),
        onShieldFunds: {})
        .background(Color.dash.primaryBackground)
}

/// Some funds are shielded, but not the whole denomination — the state that
/// used to look identical to having shielded nothing at all.
#Preview("Partly shielded — 0.01 of 0.03") {
    UsernameFundingPrivacyScreen(
        previewViewModel: .makeForPreview(
            balance: "0.29786659",
            hasMinimumRequiredBalance: true,
            shieldedReadiness: ShieldedIdentityFundingReadiness.Snapshot(
                state: .needsFunding(shortfallCredits: 2_000_000_000),
                requiredCredits: ShieldedIdentityFundingReadiness.standardDenominationCredits,
                matureCredits: 0,
                unspentCredits: 1_000_000_000,
                poolNoteCount: 400)),
        onShieldFunds: {})
        .background(Color.dash.primaryBackground)
}

/// Funds are in but still resting — the timer tip names the minute they are
/// ready, and shielding more would not shorten it, so that button is off.
#Preview("Funds resting — wait it out") {
    UsernameFundingPrivacyScreen(
        previewViewModel: .makeForPreview(
            balance: "0.30999774",
            hasMinimumRequiredBalance: true,
            shieldedReadiness: ShieldedIdentityFundingReadiness.Snapshot(
                state: .maturing(readyAt: Date().addingTimeInterval(2 * 60 * 60)),
                requiredCredits: ShieldedIdentityFundingReadiness.standardDenominationCredits,
                matureCredits: 0,
                unspentCredits: ShieldedIdentityFundingReadiness.standardDenominationCredits,
                poolNoteCount: 400)),
        onShieldFunds: {})
        .background(Color.dash.primaryBackground)
}

/// A transfer holds Shielded: «Syncing», the SCR-04 note, funding from it blocked until a sync finds the notes.
#Preview("Shielded held after a transfer") {
    UsernameFundingPrivacyScreen(
        previewViewModel: .makeForPreview(
            balance: "0.30999774",
            hasMinimumRequiredBalance: true,
            shieldedReadiness: ShieldedIdentityFundingReadiness.Snapshot(
                state: .balanceUpdating(pending: false),
                requiredCredits: ShieldedIdentityFundingReadiness.standardDenominationCredits,
                matureCredits: ShieldedIdentityFundingReadiness.standardDenominationCredits,
                unspentCredits: ShieldedIdentityFundingReadiness.standardDenominationCredits,
                poolNoteCount: 400)),
        onShieldFunds: {})
        .background(Color.dash.primaryBackground)
}

/// The one blocker the user cannot clear from this wallet: the shared pool is
/// under the consensus minimum. Warning styling, real counts, shield-first off.
#Preview("Privacy pool too small") {
    UsernameFundingPrivacyScreen(
        previewViewModel: .makeForPreview(
            balance: "0.30999774",
            hasMinimumRequiredBalance: true,
            shieldedReadiness: ShieldedIdentityFundingReadiness.Snapshot(
                state: .poolTooSmall(current: 180),
                requiredCredits: ShieldedIdentityFundingReadiness.standardDenominationCredits,
                matureCredits: ShieldedIdentityFundingReadiness.standardDenominationCredits,
                unspentCredits: ShieldedIdentityFundingReadiness.standardDenominationCredits,
                poolNoteCount: 180)),
        onShieldFunds: {})
        .background(Color.dash.primaryBackground)
}

/// The wallet already has an identity with no credits: it is topped up, never
/// funded from Shielded, so even ready Shielded funds give way to the
/// registration's refusal, and shielding more is off.
#Preview("Existing identity — top-up refused") {
    UsernameFundingPrivacyScreen(
        previewViewModel: .makeForPreview(
            balance: "0.30999774",
            hasMinimumRequiredBalance: true,
            shieldedReadiness: ShieldedIdentityFundingReadiness.Snapshot(
                state: .ready,
                requiredCredits: ShieldedIdentityFundingReadiness.standardDenominationCredits,
                matureCredits: ShieldedIdentityFundingReadiness.standardDenominationCredits,
                unspentCredits: ShieldedIdentityFundingReadiness.standardDenominationCredits,
                poolNoteCount: 400),
            existingIdentityCredits: 0),
        onShieldFunds: {})
        .background(Color.dash.primaryBackground)
}

/// The existing identity already holds more than a name costs: nothing is
/// owed, so Shielded is offered with nothing shielded at all.
#Preview("Existing identity — nothing owed") {
    UsernameFundingPrivacyScreen(
        previewViewModel: .makeForPreview(
            balance: "0.30999774",
            hasMinimumRequiredBalance: true,
            existingIdentityCredits: 100_000_000_000),
        onShieldFunds: {})
        .background(Color.dash.primaryBackground)
}

#endif
