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

import DashUIKit
import SwiftUI

/// The review of a Shielded <-> Identity Shielded transfer. Drawing only: every figure and state is
/// `IdentityShieldedReviewViewModel`'s.
struct IdentityShieldedReviewSheet: View {
    @ObservedObject var viewModel: IdentityShieldedReviewViewModel
    /// Called with whether the sheet closes after a confirm.
    var onFinished: (Bool) -> Void
    var onCancel: () -> Void

    var body: some View {
        DashUIKit.BottomSheet.selfSizing(
            title: String(localized: "Confirm", comment: "Payments › Internal transfer › Shielded ↔ Identity Shielded review sheet: sheet title, a verb: check and confirm the transfer."),
            showBackButton: .constant(false),
            // Neither the swipe nor the close button may take the sheet away while the check or the
            // send runs: its outcome would have no sheet to report on.
            isDismissalEnabled: .constant(viewModel.isCancelEnabled),
            isCloseButtonEnabled: viewModel.isCancelEnabled
        ) {
            VStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 20) {
                    if viewModel.isStale {
                        DashUIKit.SystemMessageView(
                            title: viewModel.staleTitle,
                            subtitle: viewModel.staleMessage,
                            backgroundColor: Color.dash.yellowAlpha10)
                    }

                    if let refusal = viewModel.refusalText {
                        DashUIKit.SystemMessageView(
                            title: refusal,
                            icon: DashIcon.SystemMessage.timerSmall.source,
                            backgroundColor: Color.dash.yellowAlpha10)
                    }

                    DashUIKit.SwapAmountView(
                        amount: viewModel.amountText,
                        secondaryText: viewModel.fiatText,
                        showDashLogo: true)
                        .frame(maxWidth: .infinity)
                        .padding(.top, 14)

                    VStack(alignment: .leading, spacing: 2) {
                        DashUIKit.MenuItem(
                            title: String(localized: "From", comment: ""), accessory: .text(viewModel.fromName))
                        DashUIKit.MenuItem(
                            title: String(localized: "To", comment: ""), accessory: .text(viewModel.toName))
                        DashUIKit.MenuItem(title: viewModel.feeTitle, accessory: .text(viewModel.feeText))
                        DashUIKit.MenuItem(title: viewModel.totalTitle, accessory: .text(viewModel.totalText))
                        if let stays = viewModel.staysRow {
                            DashUIKit.MenuItem(
                                title: stays.title, helpText: stays.note, accessory: .text(stays.amountText))
                        }
                    }
                    .modifier(MenuViewModifier())
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 20)

                HStack(spacing: 20) {
                    DashUIKit.DashButton(
                        text: String(localized: "Cancel", comment: "Payments › Internal transfer › Shielded ↔ Identity Shielded review sheet: button, a verb: close the sheet without sending the transfer."),
                        isEnabled: viewModel.isCancelEnabled,
                        fillsWidth: true,
                        size: .large,
                        style: .tintedGray,
                        action: onCancel)

                    DashUIKit.DashButton(
                        text: String(localized: "Confirm", comment: "Payments › Internal transfer › Shielded ↔ Identity Shielded review sheet: button, a verb: confirm and send the transfer."),
                        isEnabled: viewModel.isConfirmEnabled,
                        isLoading: viewModel.isConfirming,
                        fillsWidth: true,
                        size: .large,
                        style: .filledBlue,
                        action: confirm)
                }
                .padding(20)
            }
        }
    }

    private func confirm() {
        Task { onFinished(await viewModel.confirm()) }
    }
}

#if DEBUG

/// Answers with `outcome`; with none it never answers, which is the confirming state.
@MainActor
private final class PreviewSender: IdentityShieldedPlanSending {
    let outcome: IdentityShieldedSendOutcome?

    init(outcome: IdentityShieldedSendOutcome? = nil) { self.outcome = outcome }

    func sendReviewedPlan(_ review: IdentityShieldedReview) async -> IdentityShieldedSendOutcome {
        guard let outcome else {
            await withCheckedContinuation { (_: CheckedContinuation<Void, Never>) in }
            return .unknown
        }
        return outcome
    }
}

private final class PreviewManagerToken {}

private let previewToken = PreviewManagerToken()

@MainActor
private func previewPlan(amount: UInt64, fee: UInt64, digest: UInt8) -> IdentityShieldedSpendPlan {
    IdentityShieldedSpendPlan(
        amount: amount, fee: fee, totalInput: amount + fee, totalDebited: amount + fee,
        noteCount: 2, digest: Data(repeating: digest, count: 32))
}

@MainActor
private func reviewSample(
    stays: IdentityShieldedStays = .none,
    direction: IdentityShieldedDirection = .shieldedToIdentity,
    sender: IdentityShieldedPlanSending? = nil,
    replan: @escaping @MainActor () async -> IdentityShieldedPlanOutcome = { .failed }
) -> IdentityShieldedReviewViewModel {
    let scope = IdentityShieldedScope(
        walletId: Data(repeating: 7, count: 32), network: "testnet",
        identityId: Data(repeating: 1, count: 32), identityIndex: 0,
        managerInstance: ObjectIdentifier(previewToken))
    let identityAccount = IdentityShieldedAccountStore.accountBase
    let toIdentity = direction == .shieldedToIdentity
    return IdentityShieldedReviewViewModel(
        plan: previewPlan(amount: 1_000_000_000, fee: 1_141_400, digest: 1), stays: stays, direction: direction,
        sourceAccount: toIdentity ? 0 : identityAccount, destinationAccount: toIdentity ? identityAccount : 0,
        scope: scope, replan: replan, sender: sender ?? PreviewSender(), fiat: { _ in "$0.32" })
}

@MainActor
private func reviewSheetSample(_ viewModel: IdentityShieldedReviewViewModel) -> some View {
    IdentityShieldedReviewSheet(viewModel: viewModel, onFinished: { _ in }, onCancel: {})
        .background(Color.dash.primaryBackground)
}

@available(iOS 17, *)
#Preview("Default") {
    reviewSheetSample(reviewSample())
}

@available(iOS 17, *)
#Preview("After Max, movable rest") {
    reviewSheetSample(reviewSample(stays: .movable(3_000_000_000), direction: .identityToShielded))
}

@available(iOS 17, *)
#Preview("Unmovable remainder") {
    reviewSheetSample(reviewSample(stays: .unmovableRemainder(500_000)))
}

@available(iOS 17, *)
#Preview("Confirming") {
    let viewModel = reviewSample()
    return reviewSheetSample(viewModel)
        .task { _ = await viewModel.confirm() }
}

/// A send that found the plan changed: the fresh plan's figures and the banner.
@available(iOS 17, *)
#Preview("Stale") {
    let fresh = previewPlan(amount: 990_000_000, fee: 2_000_000, digest: 2)
    let viewModel = reviewSample(
        sender: PreviewSender(outcome: .planChanged),
        replan: {
            .fits(plan: fresh, amount: fresh.amount, fee: fresh.fee, total: fresh.totalDebited, stays: .none)
        })
    return reviewSheetSample(viewModel)
        .task { _ = await viewModel.confirm() }
}

/// A send the sync owner refused because an earlier transfer still holds the source: the review stays, saying why.
@available(iOS 17, *)
#Preview("Refused, source held") {
    let viewModel = reviewSample(sender: PreviewSender(outcome: .refused(.held(.pending))))
    return reviewSheetSample(viewModel)
        .task { _ = await viewModel.confirm() }
}

/// Identity Shielded as the source, its balance still updating: the refusal names Identity Shielded.
@available(iOS 17, *)
#Preview("Refused, Identity Shielded updating") {
    let viewModel = reviewSample(
        direction: .identityToShielded, sender: PreviewSender(outcome: .refused(.held(.awaitingScan))))
    return reviewSheetSample(viewModel)
        .task { _ = await viewModel.confirm() }
}

#endif
