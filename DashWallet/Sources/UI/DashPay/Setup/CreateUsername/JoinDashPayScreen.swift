//  
//  Created by Andrei Ashikhmin
//  Copyright © 2024 Dash Core Group. All rights reserved.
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

public struct JoinDashPayScreen: View {
    @StateObject private var viewModel: CreateUsernameViewModel
    /// Continue was tapped. The sheet that hosts this screen owns what comes
    /// next — `JoinDashPayInfoDialog` turns it into its voting-info page.
    var action: () -> Void
    /// Non-nil renders the "Scan invitation QR" entry — the scan path into
    /// the Home invitation card for invited users (DIP-13).
    var onClaimInvitation: (() -> Void)? = nil

    init(action: @escaping () -> Void, onClaimInvitation: (() -> Void)? = nil) {
        self.action = action
        self.onClaimInvitation = onClaimInvitation
        // Same shared instance the form itself runs on — the sheet must read
        // the balance the next screen will spend, not a second tally of it.
        _viewModel = StateObject(wrappedValue: CreateUsernameViewModel.shared)
    }

    #if DEBUG
    /// Preview-only entry point: takes a posed view model so the canvas never
    /// builds `CreateUsernameViewModel.shared`, whose init subscribes to the
    /// SDK wallet state and the registration coordinator.
    init(previewViewModel: CreateUsernameViewModel,
         action: @escaping () -> Void = {},
         onClaimInvitation: (() -> Void)? = nil) {
        self.action = action
        self.onClaimInvitation = onClaimInvitation
        _viewModel = StateObject(wrappedValue: previewViewModel)
    }
    #endif

    public var body: some View {
        VStack(spacing: 0) {
            Spacer()
                .frame(maxHeight: 20)

            VStack(alignment: .leading, spacing: 6) {
                Text(String(localized: "Create username", comment: "DashPay › Create username: screen title and button that starts creating a DashPay username. Create is a verb."))
                    .dashFont(.title1)
                    .foregroundStyle(Color.dash.primaryText)

                Text(String(localized: "Forget about long crypto addresses, create the username, find friends and add them to your contacts",
                    comment: "DashPay › Join DashPay sheet: text under the title 'Create username'."))
                    .dashFont(.body)
                    .foregroundStyle(Color.dash.secondaryText)
            }
            .padding(.horizontal, 40)
            .padding(.vertical, 20)

            VStack(alignment: .leading, spacing: 16) {
                SheetFeature(
                    title: String(localized: "Pay to usernames",
                        comment: "DashPay › Join DashPay sheet: title of a feature in the list; the user can send Dash to a username instead of an address."),
                    description: String(localized: "No more alphanumeric addresses", comment: "DashPay › Join DashPay sheet: text under the feature title 'Pay to usernames'."),
                    icon: DashIcon.Features.username.source
                )
                SheetFeature(
                    title: String(localized: "Add your friends & family", comment: "DashPay › Join DashPay sheet: title of a feature in the list."),
                    description: String(localized: "Invite your family, find your friends by searching their usernames",
                        comment: "DashPay › Join DashPay sheet: text under the feature title 'Add your friends & family'."),
                    icon: DashIcon.Features.friends.source
                )
                SheetFeature(
                    title: String(localized: "Personalize profile", comment: "DashPay › Join DashPay sheet: title of a feature in the list. Personalize is a verb."),
                    description: String(localized: "Upload your picture, personalize your identity",
                        comment: "DashPay › Join DashPay sheet: text under the feature title 'Personalize profile'. Identity = the user's account on the Dash network."),
                    icon: DashIcon.Features.profile.source
                )
            }
            .padding(.horizontal, 40)
            .padding(.top, 10)
            .padding(.bottom, 20)

            Spacer()
                .frame(maxHeight: 20)

            VStack(spacing: 20) {
                if let balanceNote {
                    Text(balanceNote)
                        .dashFont(.caption1)
                        .foregroundStyle(Color.dash.secondaryText)
                        .multilineTextAlignment(.center)
                }

                VStack(spacing: 10) {
                    // Nothing spendable on either route: the form behind this
                    // button has nothing to fund a registration with, so the
                    // label drops back to a neutral "Continue" that reads as
                    // "not yet" rather than promising a registration.
                    DashUIKit.DashButton(
                        text: canProceed
                            ? String(localized: "Create username",
                                comment: "DashPay › Create username: screen title and button that starts creating a DashPay username. Create is a verb.")
                            : String(localized: "Continue", comment: "Button, a verb: go on to the next step."),
                        isEnabled: canProceed,
                        fillsWidth: true,
                        size: .large,
                        style: .filledBlue,
                        action: action
                    )

                    // A scanned invitation funds the registration itself, so
                    // this stays tappable while the button above is greyed
                    // out.
                    if let onClaimInvitation {
                        DashUIKit.DashButton(
                            text: String(localized: "Scan invitation QR",
                                comment: "DashPay › Join DashPay sheet: button, a verb: open the camera to scan the QR code of a DashPay invitation."),
                            fillsWidth: true,
                            size: .large,
                            style: .tintedBlue,
                            action: onClaimInvitation
                        )
                    }
                }
            }
            .padding(.horizontal, 40)
            .padding(.vertical, 20)
        }
    }
    
    /// The single question this screen asks: can the registration be paid for
    /// right now — by a transparent balance that clears the minimum, or by a
    /// shielded balance that is actually `.ready`.
    ///
    /// Deliberately NOT `shieldedReadiness != nil`: that snapshot is assigned
    /// unconditionally once the readiness pass runs
    /// (`CreateUsernameViewModel.updateUsernameValidity`), so it is non-nil
    /// with a `.needsFunding` state and an empty shielded balance. Testing it
    /// asks whether the wallet has hydrated, not whether there is anything to
    /// spend — which left the button inviting while the line above it said
    /// the balance was short.
    ///
    /// The balances counted are the ones the privacy page will offer: Platform
    /// only in advanced mode (`canOfferPlatformFunding`). The source-agnostic
    /// `hasMinimumRequiredBalance` counts Platform in either mode, which let a
    /// short-Core wallet with advanced mode off through to a privacy page with
    /// nothing it could pick.
    private var canProceed: Bool {
        viewModel.hasMinimumRequiredCoreBalance
            || viewModel.canOfferPlatformFunding
            || viewModel.hasReadyShieldedFunding
    }

    /// The caption above the button. One slot, two different things to say:
    ///
    /// - Below the minimum, it names the minimum — same predicate as the
    ///   button, so a line saying the balance is short can never sit over a
    ///   button offering to spend it.
    /// - Above the minimum but below what a contested name costs from the
    ///   Dash or Platform balance, it names the most a username can cost from
    ///   any source. The user picks the name on the NEXT screen, and by then
    ///   a short balance reads as the name being refused rather than as a
    ///   price they were never told.
    /// - When only Shielded can pay, it names the Shielded balance: the Dash
    ///   balance is empty or short, and naming it would read as nothing to
    ///   spend over a button that offers to spend.
    private var balanceNote: String? {
        let note = CreateUsernameViewModel.joinBalanceNote(
            canProceed: canProceed,
            transparentCoversEveryName: viewModel.hasRecommendedBalance,
            transparentPays: viewModel.hasMinimumRequiredCoreBalance || viewModel.canOfferPlatformFunding,
            shieldedOnlyFunding: viewModel.shieldedOnlyFunding)
        switch note {
        case .minimum:
            return String(localized: "You should have at least \(viewModel.minimumRequiredBalance) Dash to create a username",
                comment: "DashPay › Join DashPay sheet: note under the buttons when the balance is too low. %@ = the minimum amount in Dash (e.g. 0.01).")
        case .shielded(let matureDuffs):
            return String(localized: "You have \(matureDuffs.dashAmount.formattedDashAmountWithoutCurrencySymbol) Dash in Shielded (enough for a standard username).\nSome usernames cost up to \(viewModel.recommendedBalance) Dash.",
                comment: "DashPay › Join DashPay: note. First %@ = the user's Shielded (private) balance, second %@ = the top username price, in Dash. Keep the line break.")
        case .dashBalance:
            // "available", not "you have": the figure is what can actually be
            // spent — `coreSpendableDuffs`, i.e. confirmed inputs less the
            // miner fee an ordinary send still needs. Home's header shows the
            // total, so without saying which is which the two numbers read as
            // a bug (0.25 in the header, 0.24999661 here).
            return String(localized: "You have \(viewModel.balance) Dash available (network fee reserved).\nSome usernames cost up to \(viewModel.recommendedBalance) Dash.",
                comment: "DashPay › Join DashPay: note. First %@ = the user's spendable Dash, second %@ = the top username price, in Dash. Keep the line break.")
        case nil:
            return nil
        }
    }
}

// MARK: - Previews

#if DEBUG

/// Enough for a contested name from the Dash balance (`ContestedUsernameFee`):
/// no info line at all, Continue enabled. This is the state the redesign's
/// "has enough balance" sheet starts from.
#Preview("Enough for a contested name") {
    JoinDashPayScreen(
        previewViewModel: .makeForPreview(
            balance: "0.30000000",
            hasMinimumRequiredBalance: true,
            hasRecommendedBalance: true),
        onClaimInvitation: {})
}

/// Enough for a standard name but not for a contested one — the info line
/// names both numbers ("You have 0.05 Dash. Some usernames cost up to 0.25 Dash.").
#Preview("Standard balance only") {
    JoinDashPayScreen(
        previewViewModel: .makeForPreview(
            balance: "0.05000000",
            hasMinimumRequiredBalance: true),
        onClaimInvitation: {})
}

/// No transparent funds and a shielded route that is known but NOT funded
/// (`.needsFunding`). Nothing is spendable on either route, so the shortfall
/// line shows and the button is the greyed-out "Continue" — the snapshot
/// merely existing no longer counts as a funding source.
#Preview("No funds — shielded route not ready") {
    JoinDashPayScreen(
        previewViewModel: .makeForPreview(
            balance: "0.00999774",
            shieldedReadiness: ShieldedIdentityFundingReadiness.Snapshot(
                state: .needsFunding(shortfallCredits: ShieldedIdentityFundingReadiness.standardDenominationCredits),
                requiredCredits: ShieldedIdentityFundingReadiness.standardDenominationCredits,
                matureCredits: 0,
                unspentCredits: 0,
                poolNoteCount: nil)),
        onClaimInvitation: {})
}

/// Nothing in the Dash balance, a standard name's worth ready in Shielded:
/// Continue enabled, and the info line names the Shielded balance.
#Preview("Shielded only — standard name") {
    JoinDashPayScreen(
        previewViewModel: .makeForPreview(
            shieldedReadiness: ShieldedIdentityFundingReadiness.Snapshot(
                state: .ready,
                requiredCredits: ShieldedIdentityFundingReadiness.standardDenominationCredits,
                matureCredits: ShieldedIdentityFundingReadiness.standardDenominationCredits,
                unspentCredits: ShieldedIdentityFundingReadiness.standardDenominationCredits,
                poolNoteCount: nil)),
        onClaimInvitation: {})
}

/// Wallet not hydrated yet: no balance and no readiness snapshot at all.
/// Greyed out for the same reason as the preview above. No invitation entry
/// here, so the sheet's short form is visible too.
#Preview("Wallet not hydrated — Continue disabled") {
    JoinDashPayScreen(previewViewModel: .makeForPreview())
}

/// The same greyed-out state with an invitation entry: the only way forward
/// for a wallet with nothing in it, since the voucher funds the registration.
#Preview("No funds — invitation is the only route") {
    JoinDashPayScreen(previewViewModel: .makeForPreview(), onClaimInvitation: {})
}

#endif
