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

import Combine
import DashUIKit
import SwiftUI

/// SCR-04 Send. Draws the ViewModel's state; opening Select source and going back are the flow's callbacks,
/// and Continue reports through the ViewModel's `onContinue`.
struct SendAmountScreen: View {
    @ObservedObject var viewModel: SendAmountViewModel

    var onBack: () -> Void
    var onSelectSource: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            DashUIKit.NavigationBar(
                leading: { DashUIKit.NavigationBarElement.back.button(action: onBack) })

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    DashUIKit.TopIntroView(title: String(localized: "Send", comment: "Send › Enter amount: screen title, a verb: send Dash to the destination shown below it."))
                    amountField
                    endpoints
                    amountError
                    notices
                }
                .padding(.horizontal, 20)
                .padding(.top, 10)
            }
            .scrollBounceBehavior(.basedOnSize)

            footer
        }
        .background(Color.dash.primaryBackground)
        // Over the whole screen, keypad included, so the message is never squeezed into the scroll area.
        .overlay { if viewModel.isFeeFailureDialogPresented { feeFailureDialog } }
        // Keyed by the model: a payment request's Retry installs a new one, which must load too.
        .task(id: ObjectIdentifier(viewModel)) { await viewModel.load() }
    }

    // MARK: - From and To

    private var endpoints: some View {
        DashUIKit.ConverterCard(
            fromItem: DashUIKit.ConverterCardItem(
                id: "from",
                icon: viewModel.source.icon,
                title: viewModel.sourceTitle,
                dashBalance: Int64(viewModel.sourceBalanceDuffs ?? 0),
                fiat: viewModel.sourceBalanceFiatText,
                trailingView: viewModel.sourceBalanceDuffs == nil ? AnyView(Text(verbatim: "—")) : nil,
                onTap: onSelectSource),
            toItem: DashUIKit.ConverterCardItem(
                id: "to",
                icon: viewModel.destinationIcon,
                title: viewModel.recipientName ?? viewModel.destinationLabel ?? viewModel.destinationTypeText,
                subtitle: viewModel.toCardSubtitle,
                trailingView: viewModel.toCardTrailingText.map { text in
                    AnyView(Text(text)
                        .dashFont(.subhead)
                        .foregroundStyle(Color.dash.primaryText))
                },
                showsBalance: false),
            // No swap here: the card draws its static arrow, hidden from VoiceOver.
            onSwap: nil)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("send_source_and_destination")
    }

    // MARK: - Amount

    private var amountField: some View {
        DashUIKit.EnterAmountView(
            primaryAmount: viewModel.dashAmountDisplay,
            secondaryAmount: viewModel.fiatAmountDisplay,
            primaryCurrency: .dash,
            secondaryCurrency: .fiat(viewModel.fiatCurrencyCode),
            isPrimarySelected: viewModel.unit == .dash,
            isCurrencySelectorHidden: true,
            currencyCodes: showsUnitPicker ? ["DASH", viewModel.fiatCurrencyCode] : nil,
            selectedCurrencyCode: viewModel.unit == .dash ? "DASH" : viewModel.fiatCurrencyCode,
            // Max stays in place while it is disabled; `tapMax` does nothing then. DashUIKit has no disabled Max.
            onMax: viewModel.isMaxVisible ? { viewModel.lockSource(.max); Task { await viewModel.tapMax() } } : nil,
            onSwap: showsUnitPicker ? toggleUnit : nil,
            onSelectInputType: showsUnitPicker ? { viewModel.setUnit($0 == "DASH" ? .dash : .fiat) } : nil)
            .accessibilityIdentifier("send_amount_field")
    }

    /// Why the amount cannot continue, under the From and To cards as on Internal Transfer, not inside the amount.
    @ViewBuilder private var amountError: some View {
        if let message = viewModel.amountErrorMessage {
            Text(message)
                .dashFont(.caption1)
                .foregroundColor(Color.dash.errorText)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .padding(.top, 4)
                .accessibilityIdentifier("send_amount_error")
        }
        if viewModel.isFeeRetryOffered {
            DashUIKit.DashButton(
                text: String(localized: "Try again", comment: "Send › Enter amount: button, a verb: repeat the check that failed."),
                size: .small,
                style: .tintedBlue,
                action: { Task { await viewModel.retryFee() } })
                .fixedSize()
                .accessibilityIdentifier("send_fee_retry")
                .padding(.top, 8)
        }
        if viewModel.isPayViaCoreVisible {
            DashUIKit.DashButton(
                text: String(
                    localized: "Pay via Core",
                    comment: "Send › paying a contact: button under the refusal that the contact has not published a shielded address; opens a regular Core payment to the same contact with the amount entered. A verb phrase; Core is the wallet's regular, non-shielded balance."),
                size: .small,
                style: .tintedBlue,
                action: { viewModel.payViaCore() })
                .fixedSize()
                .accessibilityIdentifier("send_pay_via_core")
                .padding(.top, 8)
        }
    }

    private var showsUnitPicker: Bool {
        viewModel.isFiatAvailable && !viewModel.isAmountLocked
    }

    private func toggleUnit() {
        viewModel.setUnit(viewModel.unit == .dash ? .fiat : .dash)
    }

    // MARK: - Notices

    private func infoMessage(_ text: String) -> some View {
        DashUIKit.SystemMessageView(
            title: text,
            icon: DashIcon.SystemMessage.infoRectSmall.source,
            backgroundColor: Color.dash.blueAlpha5)
    }

    @ViewBuilder private var notices: some View {
        if let text = viewModel.destinationNote { infoMessage(text) }
        if let text = viewModel.sourceChangedNotice { infoMessage(text) }
        if let text = viewModel.reserveNote { infoMessage(text) }
        if let text = viewModel.reserveWarning {
            DashUIKit.SystemMessageView(title: text, backgroundColor: Color.dash.orangeAlpha10)
        }
        if viewModel.isBlockedBySync { SyncGateNote() }
        if let caption = viewModel.lockedCaption {
            Text(caption)
                .dashFont(.footnote)
                .foregroundStyle(Color.dash.secondaryText)
        }
    }

    // MARK: - Fee failure

    private var feeFailureDialog: some View {
        ZStack {
            Color.dash.backgroundOverlay.ignoresSafeArea()
            DashUIKit.ModalDialog(
                icon: .warning,
                heading: SendAmountViewModel.feeFailureHeading,
                paragraphs: [SendAmountViewModel.feeFailureText],
                primaryAction: .init(title: String(localized: "Try again", comment: "Send › Enter amount › fee error dialog: button, a verb: calculate the network fee again.")) {
                    Task { await viewModel.retryFee() }
                },
                secondaryAction: .init(title: String(localized: "Close", comment: "Send › Enter amount › fee error dialog: button, a verb: closes the dialog.")) {
                    viewModel.dismissFeeFailureDialog()
                })
                .padding(.horizontal, 20)
                .accessibilityIdentifier("send_fee_failure_dialog")
        }
    }

    // MARK: - Continue

    /// The keypad carries Continue; a payment request has no keypad, so Continue stands alone.
    @ViewBuilder private var footer: some View {
        if viewModel.isKeypadVisible {
            DashUIKit.NumericKeyboardView(
                value: Binding(get: { viewModel.amountText },
                               set: { text in viewModel.lockSource(.keypad); Task { await viewModel.keypadInput(text) } }),
                showDecimalSeparator: true,
                actionButtonText: String(localized: "Continue", comment: "Send › Enter amount: button, a verb: go on to Confirm with the entered amount."),
                actionEnabled: viewModel.isContinueEnabled,
                inProgress: viewModel.isKeypadLocked,
                actionHandler: { viewModel.lockSource(.continuing); Task { await viewModel.proceed() } })
                .accessibilityIdentifier("send_amount_keypad")
        } else {
            DashUIKit.DashButton(
                text: String(localized: "Continue", comment: "Send › Enter amount: button, a verb: go on to Confirm with the entered amount."),
                isEnabled: viewModel.isContinueEnabled,
                isLoading: viewModel.isContinueLoading,
                fillsWidth: true,
                size: .large,
                style: .filledBlue,
                action: { viewModel.lockSource(.continuing); Task { await viewModel.proceed() } })
                .accessibilityIdentifier("send_amount_continue")
                .padding(.horizontal, 20)
                .padding(.vertical, 10)
        }
    }
}

#if DEBUG

private let previewAddress = "XyZ8kFqW3nR5tHmB2vJcL7pQaS4dEuG9wN"
private let previewIdentityID = "4EfA9Jrvv7vTuTWfQsoCgQ9nQJi1JkZDzrmAu5AY4DpZ"

private struct PreviewBalances: ExternalSendBalanceReading {
    func spendableBalance(of source: SendSource) async -> UInt64? { nil }
}

private struct PreviewIdentity: CurrentIdentityReading {
    func currentIdentity() async -> SelectSourceIdentity? { nil }
}

private struct PreviewEstimator: SendFeeEstimating {
    func estimate(route: SendRoute, amount: UInt64) async -> SendFeeEstimate { .unavailable }
}

private struct PreviewPlanner: SendMaxPlanning {
    func maxPlan(route: SendRoute, destination: Destination, limit: SendFundingLimit) async -> SendMaxPlanResult {
        .unavailable(reason: nil)
    }
    func canFund(route: SendRoute, amount: UInt64, fee: UInt64?, isMax: Bool, limit: SendFundingLimit) async
        -> SendFundingCheck { .notChecked }
    func fundingLimit(route: SendRoute) async -> SendFundingLimit { .none }
}

/// 1 DASH = 50 units of the local currency.
private struct PreviewConverter: SendAmountConverting {
    func fiat(forDuffs duffs: UInt64) -> Decimal? { Decimal(duffs) / 100_000_000 * 50 }
    func duffs(forFiat fiat: Decimal) -> UInt64? { nil }
    func fiatText(forDuffs duffs: UInt64) -> String? { "$\(fiat(forDuffs: duffs) ?? 0)" }
    func fiatText(forCredits credits: UInt64) -> String? { "$\(Decimal(credits) / 100_000_000_000 * 50)" }
}

/// The screen without `load()`, which would overwrite the fixed preview state.
private struct PreviewHost: View {
    @ObservedObject var viewModel: SendAmountViewModel

    var body: some View {
        SendAmountScreen(viewModel: viewModel, onBack: {}, onSelectSource: {})
    }
}

@MainActor
private func previewScreen(
    _ destination: Destination = Destination(type: .coreAddress, text: previewAddress),
    source: SendSource = .core, balance: UInt64? = 300_000_000, unit: InternalTransferUnit = .dash,
    text: String = "", duffs: UInt64 = 0, fee: UInt64? = 1_000, isMax: Bool = false,
    estimating: Bool = false, failed: Bool = false, recipient: IdentityRecipient? = nil,
    changedNotice: String? = nil, restoreSyncRunning: Bool = false, ownIdentityID: String? = nil,
    closesFeeDialog: Bool = false, withdrawalRefusal: PlatformWithdrawalAmountCheck? = nil, maxNotice: String? = nil,
    contactRefusal: ContactPrepareRefusal? = nil, contactChannelBroken: Bool = false
) -> some View {
    let vm = SendAmountViewModel(destination: destination, pinnedSource: nil, recipient: recipient,
                                 balances: PreviewBalances(),
                                 feeEstimator: PreviewEstimator(), maxPlanner: PreviewPlanner(),
                                 converter: PreviewConverter(), currentIdentity: PreviewIdentity(),
                                 initialRestoreSync: Just(false).eraseToAnyPublisher(),
                                 chainSynced: Just(true).eraseToAnyPublisher(),
                                 contacts: PreviewContacts(channelBroken: contactChannelBroken),
                                 contactsChanged: Empty().eraseToAnyPublisher(), log: { _ in })
    vm.setPreview(source: source, balanceDuffs: balance, unit: unit, amountText: text, amountDuffs: duffs,
                  fee: fee, isMax: isMax, isEstimating: estimating, estimateFailed: failed,
                  sourceChangedNotice: changedNotice, initialRestoreSyncRunning: restoreSyncRunning,
                  ownIdentityID: ownIdentityID, withdrawalRefusal: withdrawalRefusal, maxNotice: maxNotice)
    if closesFeeDialog { vm.dismissFeeFailureDialog() }
    if let contactRefusal { vm.confirmReportedContactRefusal(contactRefusal) }
    return PreviewHost(viewModel: vm)
}

#Preview("Amount empty") { previewScreen() }

#if DASHPAY
/// A contact payment (pay-contact-shielded SCR-04): the contact's name and username on the To card.
private func previewContact(name: String? = "Alice Smith", username: String = "alice") -> Destination {
    guard let target = ContactTarget(contact: previewContactItem(name: name, username: username)) else {
        return Destination(type: .coreAddress, text: "")
    }
    return Destination(contact: target)
}

private func previewContactItem(name: String? = "Alice Smith", username: String = "alice",
                                channelBroken: Bool = false) -> ContactItem {
    ContactItem(
        contactIdentityId: Data(repeating: 0xC1, count: 32), relationship: .established, username: username,
        profileDisplayName: name, alias: nil, note: nil, isHidden: false, paymentChannelBroken: channelBroken,
        avatarURL: nil, publicMessage: nil, createdAt: Date(timeIntervalSince1970: 1_780_000_000),
        incomingCreatedAt: nil, outgoingCreatedAt: nil)
}

/// The preview contacts hold every contact's id as an established contact.
private struct PreviewContacts: EstablishedContactChecking {
    let channelBroken: Bool

    func contact(contactIdentityId: Data) -> ContactItem? {
        previewContactItem(channelBroken: channelBroken)
    }
}

#Preview("Contact, Identity Shielded") {
    previewScreen(previewContact(), source: .identityShielded, balance: 5_230_000, text: "0.01", duffs: 1_000_000)
}

#Preview("Contact, no display name") {
    previewScreen(previewContact(name: nil, username: "ross11123"), source: .identityShielded, balance: 5_230_000,
                  text: "0.01", duffs: 1_000_000)
}

#Preview("Contact, display name repeats the username") {
    previewScreen(previewContact(name: "Ross11123", username: "ross11123"), source: .identityShielded,
                  balance: 5_230_000, text: "0.01", duffs: 1_000_000)
}

#Preview("Contact, long name and username") {
    previewScreen(previewContact(name: "Private Contact Test Second", username: "privatecontacttest-2"),
                  source: .shielded,
                  balance: 100_000_000, text: "0.01", duffs: 1_000_000)
}

#Preview("Contact, refused, can continue") {
    previewScreen(previewContact(), source: .shielded, text: "0.01", duffs: 1_000_000, contactRefusal: .notPublished)
}

#Preview("Refused — Pay via Core") {
    previewScreen(previewContact(), source: .shielded, text: "0.01", duffs: 1_000_000, contactRefusal: .notPublished)
}

#Preview("Refused — Core broken") {
    previewScreen(previewContact(), source: .shielded, text: "0.01", duffs: 1_000_000, contactRefusal: .notPublished,
                  contactChannelBroken: true)
}

#Preview("Refused — Could not be checked") {
    previewScreen(previewContact(), source: .shielded, text: "0.01", duffs: 1_000_000,
                  contactRefusal: .couldNotBeChecked)
}

#Preview("Pay via Core — largest text size") {
    previewScreen(previewContact(), source: .shielded, text: "0.01", duffs: 1_000_000, contactRefusal: .notPublished)
        .environment(\.dynamicTypeSize, .accessibility5)
}

#Preview("Contact, refused, cannot continue") {
    previewScreen(previewContact(), source: .shielded, text: "0.01", duffs: 1_000_000,
                  contactRefusal: .earlierPaymentMayArrive)
}

#Preview("Contact, below the plan's fee") {
    previewScreen(previewContact(), source: .shielded, text: "0.001", duffs: 100_000,
                  contactRefusal: .belowPlanFee(feeCredits: 114_140_001))
}

#Preview("Contact, source not read") { previewScreen(previewContact(), source: .identityShielded, balance: nil) }

#Preview("Contact, long name") {
    previewScreen(previewContact(name: "Alexandria Montgomery-Wellington", username: "alexandria-montgomery"),
                  source: .shielded, balance: 300_000_000)
}
#endif

#Preview("Ready") { previewScreen(text: "1.5", duffs: 150_000_000) }

#Preview("Estimating") { previewScreen(text: "1.5", duffs: 150_000_000, estimating: true) }

#Preview("Fee failed") { previewScreen(text: "1.5", duffs: 150_000_000, fee: nil, failed: true) }

#Preview("Fee failed, dialog closed") {
    previewScreen(text: "1.5", duffs: 150_000_000, fee: nil, failed: true, closesFeeDialog: true)
}

#Preview("Not enough") { previewScreen(text: "5", duffs: 500_000_000) }

#Preview("Platform withdrawal refused, reason") {
    previewScreen(source: .platform, text: "1.5", duffs: 150_000_000, withdrawalRefusal: PlatformWithdrawalAmountCheck(
        amountCredits: 150_000_000_000, canWithdraw: false, estimatedFeeCredits: 0,
        reason: "Could not confirm the Platform balance right now. Try again.",
        minWithdrawableCredits: nil, maxWithdrawableCredits: nil))
}

#Preview("Platform withdrawal refused, below the minimum") {
    previewScreen(source: .platform, text: "0.00001", duffs: 1_000, withdrawalRefusal: PlatformWithdrawalAmountCheck(
        amountCredits: 1_000_000, canWithdraw: false, estimatedFeeCredits: 0, reason: "Below the minimum",
        minWithdrawableCredits: 50_000_000, maxWithdrawableCredits: 2_000_000_000))
}

#Preview("Platform Max found nothing") {
    previewScreen(source: .platform, maxNotice: "Your Platform balance is too low to cover the transfer fee.")
}

#Preview("Initial restore sync") { previewScreen(text: "1.5", duffs: 150_000_000, restoreSyncRunning: true) }

#Preview("No source funds") {
    previewScreen(Destination(type: .identityID, text: previewIdentityID), source: .shielded, balance: 0)
}

#Preview("Fiat unit") { previewScreen(unit: .fiat, text: "75", duffs: 150_000_000) }

#Preview("Max") { previewScreen(text: "2.99999", duffs: 299_999_000, isMax: true) }

#Preview("Locked payment request") {
    previewScreen(Destination(type: .paymentRequest, text: "", amountDuffs: 100_000_000,
                              paymentRequestURL: URL(string: "https://merchant.example/pay/1")),
                  text: "1", duffs: 100_000_000)
}

#Preview("Verified merchant with memo") {
    previewScreen(Destination(type: .coreAddress, text: previewAddress, amountDuffs: 100_000_000, label: "Merchant",
                              message: "Order 7", paymentRequestURL: URL(string: "https://merchant.example/pay/1"),
                              isVerifiedMerchant: true),
                  text: "1", duffs: 100_000_000)
}

#Preview("Labelled link with message") {
    previewScreen(Destination(type: .coreAddress, text: previewAddress, label: "Coffee Shop", message: "Table 4"),
                  text: "0.1", duffs: 10_000_000)
}

#Preview("Long label and message") {
    previewScreen(Destination(type: .coreAddress, text: previewAddress,
                              label: "A merchant with a very long trading name that will not fit on one line",
                              message: "Order 123456 · two coffees, one croissant, delivery to the third floor"),
                  text: "0.1", duffs: 10_000_000)
}

/// Credits of an identity in the previews.
private let previewCredits: UInt64 = 5_000_000_000

#Preview("Identity source") {
    previewScreen(source: .identity, balance: AmountRules.dashValue(of: previewCredits), fee: 1_000_000)
}

#Preview("Identity source, Max") {
    previewScreen(source: .identity, balance: AmountRules.dashValue(of: previewCredits), text: "0.03999",
                  duffs: 3_999_000, fee: 1_000_000, isMax: true)
}

#Preview("Identity, reserve spent, Max off") {
    previewScreen(source: .identity, balance: AmountRules.dashValue(of: AmountRules.identityReserveCredits),
                  fee: 1_000_000)
}

#Preview("Identity, reserve warning") {
    previewScreen(source: .identity, balance: AmountRules.dashValue(of: previewCredits), text: "0.0399",
                  duffs: 3_990_000, fee: 1_000_000)
}

private let previewOwnRecipient = IdentityRecipient(id: previewIdentityID, username: "alice",
                                                    isOwnCurrentIdentity: true)

#Preview("Recipient, own identity") {
    previewScreen(Destination(type: .identityID, text: previewIdentityID), recipient: previewOwnRecipient)
}

#Preview("Own identity from Core, below the top-up minimum") {
    previewScreen(Destination(type: .identityID, text: previewIdentityID), text: "0.0005", duffs: 50_000,
                  recipient: previewOwnRecipient, ownIdentityID: previewIdentityID)
}

#Preview("Recipient with username") {
    previewScreen(Destination(type: .identityID, text: previewIdentityID),
                  recipient: IdentityRecipient(id: previewIdentityID, username: "bob", isOwnCurrentIdentity: false))
}

#Preview("Recipient without username") {
    previewScreen(Destination(type: .identityID, text: previewIdentityID),
                  recipient: IdentityRecipient(id: previewIdentityID, username: nil, isOwnCurrentIdentity: false))
}

#Preview("Source changed notice") {
    previewScreen(Destination(type: .platformAddress, text: "tdash1script", isScriptForm: true), source: .shielded,
                  changedNotice: "Core can't pay this kind of Platform address, so the source was changed to Shielded.")
}

#Preview("Long text, large Dynamic Type") {
    previewScreen(Destination(type: .platformAddress,
                              text: "dash1kxqyzzjn8cl0sgr5vmw4pe3tq7h2fuaxd9yc6gs0lnrzv5w8j4ek3m2pt7qhxy9"),
                  source: .platform, balance: 123_456_789_012_345, text: "1234.56789", duffs: 123_456_789_000)
        .dynamicTypeSize(.accessibility3)
}

#endif
