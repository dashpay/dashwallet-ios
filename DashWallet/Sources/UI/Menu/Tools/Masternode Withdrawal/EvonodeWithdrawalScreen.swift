//
//  EvonodeWithdrawalScreen.swift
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
import UIKit

// MARK: - EvonodeWithdrawalScreen

/// Withdraw (claim) an evonode's Platform credits: amount keypad, the
/// destination — the registered payout address, editable only when this
/// wallet holds the payout key — and a confirmation sheet that runs the
/// claim. Pushed on the UIKit navigation stack from `MasternodeDetailScreen`.
struct EvonodeWithdrawalScreen: View {
    /// Weak: this page sits in `vc`'s own stack.
    weak var vc: UINavigationController?
    @StateObject private var viewModel: EvonodeWithdrawalViewModel

    /// Fired after a successful claim with the identity's remaining
    /// claimable balance, so the detail screen can update without refetching.
    private let onWithdrawn: (UInt64) -> Void
    /// Fired when the claim was submitted but its result could not be
    /// confirmed — the detail screen must re-read the balance (the claim may
    /// have executed) before any further attempt.
    private let onOutcomeUnconfirmed: () -> Void

    @State private var showConfirmation = false
    /// Set when the confirmation sheet closes the flow: the page pops once
    /// the sheet has finished dismissing, never while it is still on screen.
    @State private var popsAfterConfirmation = false
    @State private var showScanner = false
    @State private var pendingRedirect: QRScanResult?
    @State private var presenterAnchor = QRScanPresenterAnchor()

    init(
        vc: UINavigationController?,
        masternode: PlatformMasternode,
        keys: MasternodeWithdrawalKeys,
        claimableCredits: UInt64,
        ownerKeyIndexHint: UInt32? = nil,
        onWithdrawn: @escaping (UInt64) -> Void,
        onOutcomeUnconfirmed: @escaping () -> Void
    ) {
        self.vc = vc
        _viewModel = StateObject(wrappedValue: EvonodeWithdrawalViewModel(
            masternode: masternode,
            keys: keys,
            claimableCredits: claimableCredits,
            ownerKeyIndexHint: ownerKeyIndexHint))
        self.onWithdrawn = onWithdrawn
        self.onOutcomeUnconfirmed = onOutcomeUnconfirmed
    }

    var body: some View {
        VStack(spacing: 0) {
            DashUIKit.NavigationBar(
                leading: {
                    DashUIKit.NavigationBarElement.back.button {
                        vc?.popViewController(animated: true)
                    }
                },
                central: {
                    Text(String(localized: "Withdraw", comment: "Masternodes › Withdraw: screen title, a verb: take the evonode's Dash Platform balance out to a Dash address."))
                        .dashFont(.subheadMedium)
                        .foregroundColor(.dash.primaryText)
                })

            ScrollView {
                VStack(spacing: 16) {
                    amountRow
                    availableRow
                    destinationCard
                    howItWorksCard
                    if let message = viewModel.amountValidationMessage {
                        ValidationNote(message: message)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.top, 12)
                .padding(.bottom, 12)
            }
            .scrollBounceBehavior(.basedOnSize)

            keyboardSection
        }
        .background(Color.dash.primaryBackground)
        .navigationBarHidden(true)
        .sheet(isPresented: $showConfirmation, onDismiss: {
            guard popsAfterConfirmation else { return }
            popsAfterConfirmation = false
            vc?.popViewController(animated: true)
        }) {
            EvonodeWithdrawalConfirmSheet(
                viewModel: viewModel,
                onCancel: { showConfirmation = false },
                onCompleted: { remaining in
                    onWithdrawn(remaining)
                    popsAfterConfirmation = true
                    showConfirmation = false
                },
                onUnconfirmedAcknowledged: {
                    onOutcomeUnconfirmed()
                    popsAfterConfirmation = true
                    showConfirmation = false
                })
                .presentationDetents([.large])
                .presentationDragIndicator(.hidden)
        }
        .qrScanPresenterAnchor(presenterAnchor)
        .fullScreenCover(isPresented: $showScanner, onDismiss: {
            guard let result = pendingRedirect else { return }
            pendingRedirect = nil
            QRScanResultRouter.route(result, from: presenterAnchor.controller)
        }) {
            QRScannerView(
                mode: .addressInput(expectsDashAddress: true),
                readsDashConnect: false,
                onResult: { result in
                    showScanner = false
                    if case .text(let value) = result {
                        viewModel.setDestination(value)
                    } else {
                        pendingRedirect = result
                    }
                },
                onCancel: { showScanner = false })
        }
    }

    // MARK: Amount

    private var amountRow: some View {
        EnterAmountView(
            primaryAmount: dashAmountText,
            secondaryAmount: fiatAmountText,
            primaryCurrency: .dash,
            secondaryCurrency: .fiat(viewModel.fiatCurrencyCode),
            isPrimarySelected: viewModel.unit == .dash,
            currencyCodes: ["DASH", viewModel.fiatCurrencyCode],
            selectedCurrencyCode: viewModel.unit == .dash ? "DASH" : viewModel.fiatCurrencyCode,
            onMax: { viewModel.fillMax() },
            onSwap: toggleUnit,
            onCurrencyTap: toggleUnit,
            onSelectInputType: { code in
                viewModel.setUnit(code.caseInsensitiveCompare("DASH") == .orderedSame ? .dash : .fiat)
            }
        )
    }

    private var availableRow: some View {
        HStack(spacing: 6) {
            Image(systemName: "server.rack")
                .font(.system(size: 13))
                .foregroundColor(Color.dash.secondaryText)
            Text(String(localized: "\(viewModel.masternode.displayTitle) · Claimable \(viewModel.claimableDashFormatted) DASH",
                comment: "Masternodes › Withdraw: line under the title. First %@ = the evonode's name (e.g. Evonode 2), second %@ = the Dash amount it can withdraw."))
                .font(.system(size: 13))
                .foregroundColor(Color.dash.secondaryText)
            Spacer()
        }
    }

    private var dashAmountText: String {
        switch viewModel.unit {
        case .dash:
            return keypadBinding.wrappedValue
        case .fiat:
            guard viewModel.parsedDashAmount > 0 else { return "" }
            return EvonodeWithdrawalViewModel.formatTyped(viewModel.parsedDashAmount, fractionDigits: 8)
        }
    }

    private var fiatAmountText: String {
        switch viewModel.unit {
        case .dash:
            guard viewModel.parsedDashAmount > 0,
                  let fiat = try? CurrencyExchanger.shared.convertDash(
                      amount: viewModel.parsedDashAmount,
                      to: viewModel.fiatCurrencyCode)
            else { return "" }
            return EvonodeWithdrawalViewModel.formatTyped(fiat, fractionDigits: 2)
        case .fiat:
            return keypadBinding.wrappedValue
        }
    }

    private func toggleUnit() {
        viewModel.setUnit(viewModel.unit == .dash ? .fiat : .dash)
    }

    private var keypadBinding: Binding<String> {
        Binding(
            get: { viewModel.amountText == "0" ? "" : viewModel.amountText },
            set: { newValue in
                viewModel.amountText = newValue.isEmpty ? "0" : newValue
            })
    }

    // MARK: Destination

    @ViewBuilder
    private var destinationCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(String(localized: "Withdraw to", comment: "Masternodes › Withdraw: heading above the address that receives the withdrawal."))
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(Color.dash.primaryText)

            if viewModel.canChooseDestination {
                AddressFieldView(
                    text: $viewModel.destinationText,
                    label: String(localized: "Dash address", comment: "Tools › Evonode withdrawal: label of the field for the Dash address the withdrawn funds go to."),
                    placeholder: String(localized: "Enter a Dash address",
                        comment: "Masternodes › Withdraw: placeholder of the field for the Dash address that receives the withdrawal."),
                    hasError: viewModel.destinationErrorMessage != nil,
                    errorText: viewModel.destinationErrorMessage,
                    onScanQR: { showScanner = true },
                    onPaste: { viewModel.pasteDestination() })

                if viewModel.payoutAddress != nil, !viewModel.destinationIsPayoutAddress {
                    Button {
                        viewModel.resetDestinationToPayoutAddress()
                    } label: {
                        Label(
                            String(localized: "Use the payout address",
                                comment: "Masternodes › Withdraw: button that puts the payout address (where the evonode's rewards go) back into the field."),
                            systemImage: "arrow.uturn.backward")
                            .font(.system(size: 13, weight: .medium))
                    }
                    .buttonStyle(.plain)
                    .foregroundColor(Color.dash.blue)
                } else if viewModel.payoutAddress != nil {
                    Label(
                        String(localized: "This is the evonode's registered payout address.",
                            comment: "Masternodes › Withdraw: note under the address field when it holds the payout address registered for the evonode."),
                        systemImage: "checkmark.circle")
                        .font(.system(size: 13))
                        .foregroundColor(Color.dash.secondaryText)
                }

                Text(String(
                    localized: "This wallet holds the evonode's payout address key, so the balance can be withdrawn to any Dash address.",
                    comment: "Masternodes › Withdraw: note under the address field. Payout address key = the key that controls where the evonode's rewards are paid."))
                    .font(.system(size: 13))
                    .foregroundColor(Color.dash.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 14))
                        .foregroundColor(Color.dash.secondaryText)
                        .padding(.top, 2)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(String(localized: "Registered payout address",
                            comment: "Masternodes › Withdraw: label above the fixed address the withdrawal goes to: the payout address registered for the evonode."))
                            .font(.system(size: 12))
                            .foregroundColor(Color.dash.secondaryText)
                        Text(viewModel.payoutAddress ?? String(localized: "Not available",
                            comment: "Tools › masternode screens: shown instead of a value (an address or a key) that could not be read. Adjective phrase."))
                            .font(.system(.footnote, design: .monospaced))
                            .foregroundColor(Color.dash.primaryText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                }
                .padding(12)
                .background(Color.dash.secondaryBackground)
                .cornerRadius(10)

                Text(String(
                    localized: "This withdrawal is signed with the evonode's owner key. Dash Platform only lets the owner key withdraw to the registered payout address, so the destination can't be changed here. To withdraw to another address, use the wallet that holds the payout address key.",
                    comment: "Masternodes › Withdraw: note under the fixed payout address when the wallet holds only the owner key (the key of the node's owner)."))
                    .font(.system(size: 13))
                    .foregroundColor(Color.dash.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(14)
        .background(Color.dash.secondaryBackground.opacity(0.6))
        .cornerRadius(12)
    }

    // MARK: How it works

    private var howItWorksCard: some View {
        HStack(alignment: .top, spacing: 12) {
            ZStack {
                Circle()
                    .fill(Color.dash.blue)
                    .frame(width: 30, height: 30)
                Image(systemName: "arrow.down.to.line")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(Color.dash.whiteText)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(String(localized: "How it works", comment: "Masternodes › Withdraw: heading of the explanation of how the withdrawal is paid out."))
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(Color.dash.primaryText)
                Text(String(localized: "Dash Platform pays the withdrawal out on the Dash chain — usually within a few minutes. A Platform fee of about \(viewModel.estimatedFeeDashFormatted) DASH is taken from the evonode's balance on top of the amount, so Max leaves a little behind to cover it.",
                    comment: "Masternodes › Withdraw: text under How it works. %@ = the estimated fee, a Dash number without the currency. Max = the button's title."))
                    .font(.system(size: 13))
                    .foregroundColor(Color.dash.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 0)
        }
        .padding(14)
        .background(Color.dash.secondaryBackground)
        .cornerRadius(12)
    }

    // MARK: Keyboard

    private var keyboardSection: some View {
        HardwareNumericKeyboardView(
            value: keypadBinding,
            showDecimalSeparator: true,
            actionButtonText: String(localized: "Continue", comment: "Button, a verb: go on to the next step."),
            actionEnabled: viewModel.canContinue,
            inProgress: false,
            actionHandler: { showConfirmation = true }
        )
        .padding(.top, 12)
        .padding(.horizontal, 16)
        .padding(.bottom, 12)
        .background(Color.dash.secondaryBackground)
        .clipShape(.rect(cornerRadius: 20))
        .background(Color.dash.secondaryBackground, ignoresSafeAreaEdges: .bottom)
    }
}

// MARK: - ValidationNote

private struct ValidationNote: View {
    let message: String

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.circle")
                .font(.system(size: 14))
                .foregroundColor(.orange)
            Text(message)
                .font(.system(size: 13))
                .foregroundColor(Color.dash.primaryText)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(12)
        .background(Color.orange.opacity(0.12))
        .cornerRadius(10)
    }
}

// MARK: - EvonodeWithdrawalConfirmSheet

/// Review → Confirm → (auth) → submitting → success / failure.
struct EvonodeWithdrawalConfirmSheet: View {
    @ObservedObject var viewModel: EvonodeWithdrawalViewModel
    let onCancel: () -> Void
    let onCompleted: (UInt64) -> Void
    /// Close after an ambiguous outcome — leaves the flow so the balance can
    /// be re-read; no retry is offered from that state.
    let onUnconfirmedAcknowledged: () -> Void

    var body: some View {
        DashUIKit.BottomSheet(
            title: String(localized: "Confirm withdrawal", comment: "Masternode detail › Withdraw: title of the confirmation sheet, a verb phrase."),
            showBackButton: .constant(false),
            isDismissalEnabled: .constant(!(isInFlight || isUnconfirmed)),
            // Supplying `onClose` makes the close button live regardless of
            // `isDismissalEnabled`, so the protected phases have to gate it here.
            isCloseButtonEnabled: !(isInFlight || isUnconfirmed),
            onClose: closeAction
        ) {
            switch viewModel.phase {
            case let .success(remaining):
                successBody(remainingCredits: remaining)
            case let .submittedUnconfirmed(detail):
                unconfirmedBody(detail: detail)
            default:
                detailsBody
            }
        }
    }

    private var isUnconfirmed: Bool {
        if case .submittedUnconfirmed = viewModel.phase { return true }
        return false
    }

    /// The close button has to do what the visible button of the current phase
    /// does. `onCancel` only closes the sheet, so on success it would skip
    /// `onWithdrawn(remaining)` and leave the withdrawal screen showing the
    /// stale pre-withdrawal claimable balance.
    private var closeAction: () -> Void {
        switch viewModel.phase {
        case let .success(remaining):
            return { onCompleted(remaining) }
        case .submittedUnconfirmed:
            return onUnconfirmedAcknowledged
        default:
            return onCancel
        }
    }

    private var isInFlight: Bool {
        switch viewModel.phase {
        case .authorizing, .submitting: return true
        default: return false
        }
    }

    private var detailsBody: some View {
        VStack(spacing: 0) {
            DashAmount(
                amount: Int64(clamping: viewModel.amountDuffs),
                font: .largeTitle,
                dashSymbolFactor: 0.7,
                showDirection: false)
                .padding(.top, 14)

            Text(viewModel.fiatAmountString)
                .font(.subheadline)
                .foregroundColor(.dash.secondaryText)
                .padding(.top, 6)

            summaryCard
                .padding(.horizontal, 20)
                .padding(.top, 20)

            if case let .failed(message) = viewModel.phase {
                Text(message)
                    .font(.system(size: 13))
                    .foregroundColor(.red)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
                    .padding(.top, 12)
            } else if !viewModel.canChooseDestination {
                Text(String(
                    localized: "Owner-key withdrawals are always paid to the registered payout address.",
                    comment: "Masternodes › Withdraw: note shown when the destination cannot be chosen, because the wallet only holds the evonode's owner key."))
                    .font(.system(size: 13))
                    .foregroundColor(.dash.secondaryText)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
                    .padding(.top, 12)
            }

            Spacer(minLength: 12)

            switch viewModel.phase {
            case .idle:
                ButtonsGroup(
                    orientation: .horizontal,
                    size: .large,
                    positiveButtonText: String(localized: "Confirm",
                        comment: "Tools › Evonode withdrawal › Confirm withdrawal: button, a verb: confirms and sends the withdrawal."),
                    positiveButtonAction: { Task { await viewModel.submit() } },
                    negativeButtonText: String(localized: "Cancel", comment: "Button, a verb: cancel the action and close the alert, sheet or screen."),
                    negativeButtonAction: onCancel)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 16)

            case .failed:
                ButtonsGroup(
                    orientation: .horizontal,
                    size: .large,
                    positiveButtonText: String(localized: "Try again", comment: "Button, a verb: repeat the action that just failed. Shown under an error on many screens."),
                    positiveButtonAction: { viewModel.resetAfterFailure() },
                    negativeButtonText: String(localized: "Close", comment: "Tools › Evonode withdrawal › failed: button, a verb: closes the sheet without retrying."),
                    negativeButtonAction: onCancel)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 16)

            case .authorizing, .submitting:
                HStack(spacing: 10) {
                    SwiftUI.ProgressView()
                    Text(viewModel.phase == .authorizing
                        ? String(localized: "Waiting for authorization…",
                            comment: "Masternodes › Withdraw: status next to a spinner while the app waits for the user's PIN or Face ID to approve the withdrawal.")
                        : String(localized: "Submitting to Dash Platform…",
                            comment: "Masternodes › Withdraw: status next to a spinner while the withdrawal is being sent to Dash Platform."))
                        .font(.system(size: 14))
                        .foregroundColor(.dash.secondaryText)
                }
                .padding(.bottom, 28)

            case .success, .submittedUnconfirmed:
                EmptyView()
            }
        }
    }

    /// Ambiguous outcome: broadcast accepted, result unconfirmed. The claim
    /// may have gone through and the identity nonce was consumed, so no
    /// "Try again" here — only Close, which makes the detail screen re-read
    /// the balance.
    private func unconfirmedBody(detail: String) -> some View {
        VStack(spacing: 16) {
            Image(systemName: "clock.badge.exclamationmark")
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: 64, height: 64)
                .foregroundColor(.orange)
                .padding(.top, 24)

            Text(String(localized: "Result not confirmed",
                comment: "Masternodes › Withdraw: title of the result screen when the withdrawal was sent but its outcome could not be confirmed."))
                .font(.title3)
                .fontWeight(.semibold)
                .foregroundColor(.dash.primaryText)

            Text(String(
                localized: "The withdrawal was sent to Dash Platform, but its result couldn't be confirmed. It may have gone through. Don't submit it again — check the claimable balance and the payout address first.",
                comment: "Masternodes › Withdraw: text of the result screen when the withdrawal was sent but its outcome could not be confirmed."))
                .font(.system(size: 13))
                .foregroundColor(.dash.secondaryText)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)

            Text(detail)
                .font(.system(size: 11))
                .foregroundColor(.dash.tertiaryText)
                .multilineTextAlignment(.center)
                .lineLimit(4)
                .padding(.horizontal, 24)

            Spacer(minLength: 12)

            DashButton(
                text: String(localized: "Close", comment: "Tools › Evonode withdrawal › sent but not yet confirmed: button, a verb: closes the sheet."),
                style: .filled,
                stretch: true,
                action: onUnconfirmedAcknowledged)
                .padding(.horizontal, 16)
                .padding(.bottom, 16)
        }
    }

    private func successBody(remainingCredits: UInt64) -> some View {
        VStack(spacing: 16) {
            Image(systemName: "checkmark.circle.fill")
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: 64, height: 64)
                .foregroundColor(.green)
                .padding(.top, 24)

            Text(String(localized: "Withdrawal submitted", comment: "Masternodes › Withdraw: title of the result screen after the withdrawal was sent to Dash Platform."))
                .font(.title3)
                .fontWeight(.semibold)
                .foregroundColor(.dash.primaryText)

            DashAmount(
                amount: Int64(clamping: viewModel.amountDuffs),
                font: .title,
                dashSymbolFactor: 0.7,
                showDirection: false)

            Text(String(
                localized: "Dash Platform will pay it out on the Dash chain shortly — it usually arrives within a few minutes.",
                comment: "Masternodes › Withdraw: text of the result screen after the withdrawal was sent; tells when the Dash arrives."))
                .font(.system(size: 13))
                .foregroundColor(.dash.secondaryText)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)

            Text(String(localized: "Remaining claimable balance: \((remainingCredits / EvonodeWithdrawalViewModel.creditsPerDuff).formattedDashAmountWithoutCurrencySymbol) DASH",
                comment: "Masternodes › Withdraw: line on the result screen. %@ = the evonode's balance left to withdraw in Dash, a number without the currency (e.g. 0.75)."))
                .font(.system(size: 13, weight: .medium))
                .foregroundColor(.dash.primaryText)

            Spacer(minLength: 12)

            DashButton(
                text: String(localized: "Done", comment: "Tools › Evonode withdrawal › success: button, a noun/adjective: closes the sheet after the withdrawal."),
                style: .filled,
                stretch: true,
                action: { onCompleted(remainingCredits) })
                .padding(.horizontal, 16)
                .padding(.bottom, 16)
        }
    }

    // MARK: Summary

    private var summaryCard: some View {
        VStack(spacing: 0) {
            summaryRow(
                label: String(localized: "From", comment: "Tools › Evonode withdrawal › Confirm withdrawal: row label, a preposition: where the funds come from."),
                value: String(localized: "\(viewModel.masternode.displayTitle) · Platform balance",
                    comment: "Masternodes › Withdraw › confirmation: value of the From row. %@ = the evonode's name (e.g. Evonode 2); paid from its Platform balance."))
            divider
            summaryRow(
                label: String(localized: "To", comment: "Tools › Evonode withdrawal › Confirm withdrawal: row label, a preposition: the address the funds go to."),
                value: destinationValue,
                monospaced: true)
            divider
            summaryRow(
                label: String(localized: "Signed with",
                    comment: "Masternodes › Withdraw › confirmation: row title; the value is the key that signs the withdrawal (owner key or payout address key)."),
                value: viewModel.signingKeyLabel)
            divider
            summaryRow(
                label: String(localized: "Network fee", comment: "Tools › Evonode withdrawal › Confirm withdrawal: row label: the estimated fee paid to the network."),
                value: "≈ " + viewModel.estimatedFeeDashFormatted + " DASH")
        }
        .background(Color.dash.secondaryBackground)
        .cornerRadius(12)
    }

    private var destinationValue: String {
        if viewModel.canChooseDestination {
            let address = viewModel.destinationText.trimmingCharacters(in: .whitespacesAndNewlines)
            return viewModel.destinationIsPayoutAddress
                ? String(localized: "\(address) (payout address)",
                    comment: "Masternodes › Withdraw › confirmation: value of the To row. %@ = the receiving Dash address, which is the evonode's payout address.")
                : address
        }
        return viewModel.payoutAddress
            ?? String(localized: "Registered payout address",
                comment: "Masternodes › Withdraw › confirmation: value of the To row when the address is unknown: the payout address registered for the node.")
    }

    private func summaryRow(label: String, value: String, monospaced: Bool = false) -> some View {
        HStack(alignment: .top) {
            Text(label)
                .font(.system(size: 14))
                .foregroundColor(.dash.secondaryText)
            Spacer(minLength: 16)
            Text(value)
                .font(monospaced ? .system(size: 12, design: .monospaced) : .system(size: 14, weight: .medium))
                .foregroundColor(.dash.primaryText)
                .multilineTextAlignment(.trailing)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 14)
    }

    private var divider: some View {
        Rectangle()
            .fill(Color.dash.gray300.opacity(0.3))
            .frame(height: 1)
            .padding(.horizontal, 14)
    }
}
