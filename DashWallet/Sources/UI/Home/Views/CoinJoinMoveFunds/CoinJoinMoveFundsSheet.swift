//
//  CoinJoinMoveFundsSheet.swift
//  DashWallet
//
//  Destination-choice sheet for the post-migration "move your mixed coins"
//  flow. Presented from every surface that offers the move — the post-sync
//  popup (`HomeViewModel.maybeShowCoinJoinSweepDialog`) and the durable
//  Settings / Tools "Move CoinJoin Funds" rows — whenever
//  `CoinJoinMoveDestinationPolicy.shieldedDestinationAvailable` holds. When it
//  does not, those surfaces fall back to their transparent-only confirmation.
//
//  The stage machine lives in `CoinJoinMoveFundsViewModel`.
//

import DashUIKit
import SwiftUI

struct CoinJoinMoveFundsSheet: View {

    @StateObject private var viewModel: CoinJoinMoveFundsViewModel
    var onDismiss: () -> Void

    init(amountDuffs: UInt64, onDismiss: @escaping () -> Void) {
        _viewModel = StateObject(wrappedValue: CoinJoinMoveFundsViewModel(amountDuffs: amountDuffs))
        self.onDismiss = onDismiss
    }

    var body: some View {
        DashUIKit.BottomSheet(
            title: String(localized: "Move your mixed coins",
                comment: "Home: title of the dialog and sheet asking the user to move coins out of CoinJoin, which is no longer supported. Mixed coins = coins mixed for privacy."),
            showBackButton: .constant(false),
            isDismissalEnabled: .constant(!viewModel.isInFlight),
            // Supplying `onClose` makes the close button live regardless of
            // `isDismissalEnabled`, so the in-flight stages have to gate it here.
            isCloseButtonEnabled: !viewModel.isInFlight,
            onClose: onDismiss
        ) {
            switch viewModel.stage {
            case .choice:
                choiceBody
            case .movingToWallet:
                walletInFlightBody
            case .shielding:
                shieldInFlightBody
            case .success(let destination):
                successBody(destination: destination)
            case .submittedUnconfirmed:
                ShieldedSubmittedUnconfirmedView(onDone: onDismiss)
            case .failed(let message, let destination):
                failedBody(message: message, destination: destination)
            }
        }
    }

    // MARK: Choice

    private var choiceBody: some View {
        VStack(spacing: 0) {
            // Scrollable: this is the only migrated sheet whose initial detent is
            // `.medium`, and the BottomSheet chrome takes 82pt of it. Letting the
            // choices scroll keeps "Later" — the only way out that records the
            // deferral — reachable on a short screen or a long translation.
            ScrollView {
                VStack(spacing: 0) {
                    DashAmount(
                        amount: Int64(viewModel.amountDuffs),
                        font: .largeTitle,
                        dashSymbolFactor: 0.7,
                        showDirection: false)
                        .padding(.top, 14)

                    Text(String(
                        localized: "CoinJoin is no longer supported — choose where to move your mixed coins.",
                        comment: "Home › Move your mixed coins sheet: description under the title. CoinJoin = a coin mixing feature, keep as is."))
                        .scaledSystemFont(size: 14, relativeTo: .subheadline)
                        .foregroundColor(.dash.secondaryText)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                        .padding(.top, 12)

                    VStack(spacing: 10) {
                        destinationCard(
                            icon: "wallet.pass.fill",
                            title: String(localized: "Dash Wallet balance",
                                comment: "Home › Move your mixed coins sheet: title of the destination option, the main Dash balance that is spent normally."),
                            subtitle: String(
                                localized: "Move to your regular spendable balance.",
                                    comment: "Home › Move your mixed coins sheet: description of the 'Dash Wallet balance' option.")
                                + "\n" + viewModel.walletMoveText,
                            isEnabled: viewModel.canMoveToWallet,
                            action: { Task { await viewModel.moveToWallet() } })
                        destinationCard(
                            icon: "shield.fill",
                            title: String(localized: "Shielded balance",
                                comment: "Home › Move your mixed coins (CoinJoin): title of the option that moves the coins to the private Shielded balance."),
                            subtitle: String(
                                localized: "Keep these coins private. Network and privacy fees apply.",
                                comment: "Home › Move your mixed coins sheet: description of the Shielded balance option, a balance whose amounts are encrypted."),
                            action: { Task { await viewModel.moveToShielded() } })
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 20)
                    .padding(.bottom, 12)
                }
            }
            .scrollBounceBehavior(.basedOnSize)

            DashButton(
                text: String(localized: "Later", comment: "Move your mixed coins (dialog and sheet): button, an adverb: close it now and decide later."),
                style: .plain,
                stretch: true,
                action: onDismiss)
                .padding(.horizontal, 16)
                .padding(.bottom, 16)
        }
    }

    private func destinationCard(
        icon: String, title: String, subtitle: String, isEnabled: Bool = true, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                ZStack {
                    Circle()
                        .fill(Color.dash.blue)
                        .frame(width: 34, height: 34)
                    Image(systemName: icon)
                        .scaledSystemFont(size: 15, weight: .semibold, relativeTo: .subheadline)
                        .dynamicTypeSize(...DynamicTypeSize.xxxLarge) // drawn inside a fixed-size badge
                        .foregroundColor(Color.dash.whiteText)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .scaledSystemFont(size: 15, weight: .semibold, relativeTo: .subheadline)
                        .foregroundColor(.dash.primaryText)
                    Text(subtitle)
                        .scaledSystemFont(size: 13, relativeTo: .footnote)
                        .foregroundColor(.dash.secondaryText)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer()

                Image(systemName: "chevron.right")
                    .scaledSystemFont(size: 13, weight: .semibold, relativeTo: .footnote)
                    .foregroundColor(.dash.secondaryText)
            }
            .padding(14)
            .background(Color.dash.secondaryBackground)
            .cornerRadius(12)
            .opacity(isEnabled ? 1 : 0.5)
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
    }

    // MARK: In flight

    private var walletInFlightBody: some View {
        VStack(alignment: .leading, spacing: 16) {
            ShieldedTransferStepList(
                labels: [String(localized: "Moving funds", comment: "Home › Move your mixed coins sheet: progress step label while the coins are moved.")],
                currentIndex: 0)
            Spacer(minLength: 12)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 24)
        .padding(.vertical, 24)
    }

    private var shieldInFlightBody: some View {
        VStack(alignment: .leading, spacing: 16) {
            if viewModel.preparation != nil {
                // More mixed coins than one drain can safely spend: they are
                // consolidated first, which adds a step ahead of the lock.
                ShieldedTransferStepList(
                    labels: [
                        String(localized: "Authorizing",
                            comment: "Shielded transfer progress checklist: step label, the step where the user confirms with the PIN or biometrics."),
                        String(localized: "Preparing your coins",
                            comment: "Home › Move your mixed coins: progress step label, the coins are combined before they move."),
                        String(localized: "Locking funds",
                            comment: "Shielded transfer progress checklist: step label, the coins are locked on the Core blockchain first."),
                        String(localized: "Generating proof",
                            comment: "Progress step list, a step of a private (Shielded) transfer: the privacy proof is being created. Keep it short."),
                        String(localized: "Broadcasting", comment: "Progress step of a private (Shielded) transfer: the transaction is being sent to the network. Keep it short."),
                    ],
                    currentIndex: viewModel.preparedChecklistIndex)
            } else {
                // Same steps as the internal transfer's Core → Shielded route —
                // the drain is one asset lock, driven by the same coordinator.
                ShieldedTransferStepList(
                    currentPhase: viewModel.coordinator.phase,
                    steps: [
                        .init(label: String(localized: "Authorizing",
                            comment: "Shielded transfer progress checklist: step label, the step where the user confirms with the PIN or biometrics."), phase: .signing),
                        .init(label: String(localized: "Locking funds",
                            comment: "Shielded transfer progress checklist: step label, the coins are locked on the Core blockchain first."), phase: .locking),
                        .init(label: String(localized: "Generating proof",
                            comment: "Progress step list, a step of a private (Shielded) transfer: the privacy proof is being created. Keep it short."), phase: .proving),
                        .init(label: String(localized: "Broadcasting",
                            comment: "Progress step of a private (Shielded) transfer: the transaction is being sent to the network. Keep it short."), phase: .broadcasting),
                    ])
            }

            Text(String(
                localized: "Building the privacy proof can take up to a minute. Keep the app open.",
                comment: "Transfer to the Shielded balance › progress sheet: note under the steps. Privacy proof = the zero-knowledge proof of a private transfer."))
                .font(.caption)
                .foregroundColor(.dash.secondaryText)
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 12)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 24)
        .padding(.vertical, 24)
    }

    // MARK: Terminal

    private func successBody(destination: CoinJoinMoveFundsViewModel.Destination) -> some View {
        VStack(spacing: 16) {
            Image(systemName: "checkmark.circle.fill")
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: 64, height: 64)
                .foregroundColor(.green)
                .padding(.top, 24)

            Text(String(localized: "Funds moved", comment: "Home › Move your mixed coins sheet: success title after the coins were moved."))
                .font(.title3)
                .fontWeight(.semibold)
                .foregroundColor(.dash.primaryText)

            Text(destination == .shielded
                ? String(
                    localized: "Your mixed coins were moved to your Shielded balance. For best privacy, wait at least 2 hours before using these funds.",
                    comment: "Home › Move your mixed coins sheet: success message. Shielded balance = the private balance.")
                : String(
                    localized: "Your mixed coins were moved to your Dash Wallet balance.",
                    comment: "Home › Move your mixed coins sheet: success message. Dash Wallet balance = the main balance."))
                .scaledSystemFont(size: 14, relativeTo: .subheadline)
                .foregroundColor(.dash.secondaryText)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)

            Spacer(minLength: 12)

            DashButton(
                text: String(localized: "Done",
                    comment: "Home › Move your mixed coins (CoinJoin) › success: button, a noun/adjective: closes the sheet after the coins were moved."),
                style: .filled,
                stretch: true,
                action: onDismiss)
                .padding(.horizontal, 16)
                .padding(.bottom, 16)
        }
    }

    private func retry(_ destination: CoinJoinMoveFundsViewModel.Destination) {
        Task {
            switch destination {
            case .wallet:
                viewModel.reviewWalletMoveAgain()
            case .shielded:
                await viewModel.retryShielded()
            }
        }
    }

    /// A nil `destination` offers no retry, only Close.
    private func failedBody(message: String, destination: CoinJoinMoveFundsViewModel.Destination?) -> some View {
        VStack(spacing: 0) {
            Image(systemName: "exclamationmark.triangle.fill")
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: 48, height: 48)
                .foregroundColor(.orange)
                .padding(.top, 24)

            Text(message)
                .scaledSystemFont(size: 14, relativeTo: .subheadline)
                .foregroundColor(.dash.primaryText)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
                .padding(.top, 16)

            Spacer(minLength: 12)

            if let destination {
                ButtonsGroup(
                    orientation: .horizontal,
                    size: .large,
                    positiveButtonText: String(localized: "Try again", comment: "Button, a verb: repeat the action that just failed. Shown under an error on many screens."),
                    positiveButtonAction: { retry(destination) },
                    negativeButtonText: String(localized: "Close", comment: "Home › Move your mixed coins (CoinJoin) › failed: button, a verb: closes the sheet without retrying."),
                    negativeButtonAction: onDismiss)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 16)
            } else {
                DashButton(
                    text: String(localized: "Close", comment: "Home › Move your mixed coins (CoinJoin) › failed: button, a verb: closes the sheet."),
                    style: .filled,
                    stretch: true,
                    action: onDismiss)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 16)
            }
        }
    }
}

#if DEBUG
extension CoinJoinMoveFundsSheet {

    /// Preview-only: inject a model already parked at a given stage, which the
    /// production initializer deliberately does not allow.
    init(previewViewModel: CoinJoinMoveFundsViewModel) {
        _viewModel = StateObject(wrappedValue: previewViewModel)
        onDismiss = { }
    }
}

#Preview("Choice") {
    CoinJoinMoveFundsSheet(amountDuffs: 99_000_000) { }
}

#Preview("Moving to wallet") {
    CoinJoinMoveFundsSheet(
        previewViewModel: .preview(amountDuffs: 99_000_000, stage: .movingToWallet))
}

#Preview("Shielding") {
    CoinJoinMoveFundsSheet(
        previewViewModel: .preview(amountDuffs: 99_000_000, stage: .shielding))
}

#Preview("Success — wallet") {
    CoinJoinMoveFundsSheet(
        previewViewModel: .preview(amountDuffs: 99_000_000, stage: .success(.wallet)))
}

#Preview("Success — shielded") {
    CoinJoinMoveFundsSheet(
        previewViewModel: .preview(amountDuffs: 99_000_000, stage: .success(.shielded)))
}

#Preview("Submitted, unconfirmed") {
    CoinJoinMoveFundsSheet(
        previewViewModel: .preview(amountDuffs: 99_000_000, stage: .submittedUnconfirmed))
}

#Preview("Failed — wallet, no retry") {
    CoinJoinMoveFundsSheet(
        previewViewModel: .preview(
            amountDuffs: 99_000_000,
            stage: .failed(message: "We couldn't confirm all of your CoinJoin funds reached the network.",
                           destination: nil)))
}

#Preview("Failed — shielded") {
    CoinJoinMoveFundsSheet(
        previewViewModel: .preview(
            amountDuffs: 99_000_000,
            stage: .failed(message: "The network did not accept the transaction.",
                           destination: .shielded)))
}
#endif
