//
//  SendScreen.swift
//  DashWallet
//
//  External-send flow, split across two steps. Step one (`SendScreen`) is
//  address only: the recipient address (typed / pasted / scanned) decides the
//  destination type (Transparent L1 / Platform / Shielded); Continue advances
//  to step two. Step two (`ExternalSendAmountScreen`) is the From picker plus
//  the amount keypad — Core → Core continues into the classic payment
//  processor (real fee math + its own confirm); every other route confirms in
//  `SendConfirmSheet` and executes via `ShieldedTransferCoordinator`.
//

import SwiftUI
import DashUIKit
import SwiftDashSDK
import UIKit

// MARK: - Step 1: address

struct SendScreen: View {
    @ObservedObject var viewModel: SendViewModel
    var onClose: () -> Void
    var onScanQR: () -> Void
    /// The entered address is valid → advance to the amount step. The host
    /// pushes `ExternalSendAmountScreen` onto the same navigation stack.
    var onContinue: () -> Void
    /// False when embedded under a host that renders its own chrome
    /// (the balance-row send sheet) — hides the X + title header.
    var showsHeader: Bool = true

    /// Set when the screen was pushed: the header's leading slot becomes a
    /// back button instead of a close one, and the host hides the UIKit bar.
    var onBack: (() -> Void)? = nil

    @FocusState private var addressFieldFocused: Bool
    @State private var isEditingAddress = false
    /// Identifies this instance's clipboard-monitoring registration. During a
    /// tab change two `SendScreen`s are alive at once, so the outgoing one's
    /// `onDisappear` must withdraw only its own.
    @State private var clipboardMonitorToken = UUID()

    /// The address is "locked" (shown as a truncated card) once a valid
    /// destination is decoded and focus has left the field; tapping it reopens
    /// the editable field.
    private var isAddressLocked: Bool {
        viewModel.destination != nil && !isEditingAddress && !addressFieldFocused
    }

    var body: some View {
        VStack(spacing: 0) {
            if showsHeader {
                // No padding of its own: `NavigationBar` already insets its
                // leading/trailing slots by 20 and stands 64 tall.
                header
            }

            ScrollView {
                VStack(spacing: 14) {
                    addressField
                        .padding(.top, 12)

                    if let suggestion = viewModel.clipboardSuggestion,
                       suggestion.address != viewModel.trimmedAddress {
                        clipboardChip(for: suggestion)
                    }

                    scanRow
                }
                .padding(.bottom, 8)
            }
            .scrollBounceBehavior(.basedOnSize)
            .scrollDismissesKeyboard(.interactively)

            DashButton(
                text: String(localized: "Continue", comment: "Button, a verb: go on to the next step."),
                style: .filled,
                stretch: true,
                isEnabled: viewModel.canAdvanceToAmount,
                action: {
                    addressFieldFocused = false
                    onContinue()
                })
                .padding(.horizontal, 16)
                .padding(.bottom, 12)
        }
        .background(Color.dash.primaryBackground)
        .navigationBarHidden(true)
        .task {
            // A pasteboard read can block on the system permission dialog.
            // Let the address form's entrance animation finish first. This
            // view can still be on its way out when the sleep ends — its
            // removal transition outlasts the delay — which is why the read
            // itself is gated on the host's `isClipboardReadAllowed`.
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            viewModel.setClipboardMonitoring(true, token: clipboardMonitorToken)
        }
        .onDisappear { viewModel.setClipboardMonitoring(false, token: clipboardMonitorToken) }
    }

    // MARK: - Header

    /// Back when the screen was pushed, close when it is the root of its own
    /// presentation. Both come from the design system's bar rather than the
    /// UIKit one, so the glyph and its ring are the `navigationbar-*` assets.
    private var header: some View {
        DashUIKit.NavigationBar(
            leading: {
                if let onBack {
                    DashUIKit.NavigationBarElement.back.button(action: onBack)
                } else {
                    DashUIKit.NavigationBarElement.close.button(action: onClose)
                }
            },
            central: {
                Text(String(localized: "Send", comment: "Send screen: title in the navigation bar, a verb: send Dash to someone."))
                    .dashFont(.subheadMedium)
                    .foregroundColor(Color.dash.primaryText)
            })
    }

    // MARK: - Address

    private var addressField: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(String(localized: "Address", comment: "Send screen: caption above the recipient's Dash address field. A noun."))
                    .font(.caption)
                    .foregroundColor(Color.dash.secondaryText)
                Spacer()
                if let destination = viewModel.destination {
                    destinationBadge(destination)
                }
            }
            if isAddressLocked {
                lockedAddressCard
            } else {
                TextField(
                    String(localized: "Dash address", comment: "Send screen: placeholder of the text field where the user types or pastes the recipient's Dash address."),
                    text: $viewModel.addressText,
                    axis: .vertical)
                    .font(.system(.footnote, design: .monospaced))
                    .foregroundColor(.dash.primaryText)
                    .padding(12)
                    .background(Color.dash.secondaryBackground)
                    .cornerRadius(10)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .keyboardType(.asciiCapable)
                    .lineLimit(2...4)
                    .accessibilityIdentifier("send_address_field")
                    .focused($addressFieldFocused)
                    .onAppear {
                        // Rendered after tapping the locked card → put the
                        // cursor straight back into the field.
                        if isEditingAddress {
                            addressFieldFocused = true
                        }
                    }
                    .onChange(of: addressFieldFocused) { _, focused in
                        // Focus left the field → re-lock (when valid).
                        if !focused {
                            isEditingAddress = false
                        }
                    }
                    .onChange(of: viewModel.destination) { _, destination in
                        // The address just became valid (a paste, or the
                        // final typed character) → lock in right away.
                        // Software-keyboard-less setups (simulator with a
                        // hardware keyboard) never drop focus on their own,
                        // so don't wait for that.
                        if destination != nil {
                            addressFieldFocused = false
                            isEditingAddress = false
                        }
                    }
            }

            if viewModel.showsInvalidAddress {
                Text(String(localized: "This is not a valid Dash address for this network",
                    comment: "Send screen: error under the address field when the typed text is not a Dash address of the network the wallet is on (mainnet or testnet)."))
                    .font(.caption)
                    .foregroundColor(.red)
            } else if viewModel.pinnedSourceMismatch {
                Text(String(localized: "This address can't be paid from your \(viewModel.pinnedSourceTitle) balance",
                    comment: "Send screen: error under the address when it cannot be paid from this send's balance. %@ = balance name (Core, Platform or Shielded)."))
                    .font(.caption)
                    .foregroundColor(.red)
            }
        }
        .padding(.horizontal, 20)
    }

    /// The locked-in address: middle-truncated single line + pencil.
    /// Tapping reopens the editable field with the cursor in place.
    private var lockedAddressCard: some View {
        Button(action: { isEditingAddress = true }) {
            HStack(spacing: 8) {
                Text(truncateMiddle(viewModel.trimmedAddress, visible: 10))
                    .font(.system(.footnote, design: .monospaced))
                    .foregroundColor(.dash.primaryText)
                    .lineLimit(1)
                Spacer()
                Image(systemName: "pencil")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(Color.dash.secondaryText)
            }
            .padding(12)
            .frame(maxWidth: .infinity)
            .background(Color.dash.secondaryBackground)
            .cornerRadius(10)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("send_address_locked")
    }

    private func destinationBadge(_ destination: SendViewModel.DestinationKind) -> some View {
        HStack(spacing: 4) {
            Image(systemName: destinationIconName(destination))
                .font(.system(size: 10, weight: .semibold))
            Text(destinationTitle(destination))
                .font(.caption2.weight(.semibold))
        }
        .foregroundColor(.dash.blue)
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(Color.dash.blue.opacity(0.1))
        .clipShape(Capsule())
    }

    private func destinationIconName(_ destination: SendViewModel.DestinationKind) -> String {
        switch destination {
        case .core: return "d.circle.fill"
        case .platform: return "creditcard.fill"
        case .shielded: return "shield.fill"
        }
    }

    private func destinationTitle(_ destination: SendViewModel.DestinationKind) -> String {
        switch destination {
        case .core: return String(localized: "Core address",
            comment: "Send screen: label under the typed address naming its kind, an address of the Core chain (the main Dash blockchain).")
        case .platform: return String(localized: "Platform address", comment: "Send screen: label under the typed address naming its kind, an address on Dash Platform.")
        case .shielded: return String(localized: "Shielded address", comment: "Send screen: label under the typed address naming its kind, a private (shielded) address.")
        }
    }

    private func clipboardChip(for suggestion: SendViewModel.ClipboardSuggestion) -> some View {
        Button(action: { viewModel.useClipboardSuggestion() }) {
            HStack(spacing: 10) {
                Image(systemName: "doc.on.doc.fill")
                    .foregroundColor(.blue)
                VStack(alignment: .leading, spacing: 2) {
                    Text(String(localized: "Send to copied address", comment: "Send screen: caption of the chip that offers the address copied to the clipboard as the recipient."))
                        .font(.caption)
                        .foregroundColor(Color.dash.secondaryText)
                    Text(truncateMiddle(suggestion.address))
                        .font(.system(.footnote, design: .monospaced))
                        .foregroundColor(.dash.primaryText)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer()
                Text(destinationTitle(suggestion.kind))
                    .font(.caption2)
                    .foregroundColor(Color.dash.secondaryText)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.dash.gray300.opacity(0.3))
                    .cornerRadius(8)
            }
            .padding(12)
            .background(Color.dash.blue.opacity(0.08))
            .cornerRadius(10)
        }
        .padding(.horizontal, 20)
    }

    private var scanRow: some View {
        Button(action: onScanQR) {
            HStack(spacing: 6) {
                Image(systemName: "qrcode.viewfinder")
                Text(String(localized: "Scan QR", comment: "Send screen: button that opens the camera to scan a QR code with a Dash address. Keep it short."))
            }
            .font(.system(size: 14, weight: .medium))
            .foregroundColor(.blue)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
            .background(Color.dash.blue.opacity(0.12))
            .cornerRadius(10)
        }
        .padding(.horizontal, 20)
    }
}

// MARK: - Step 2: amount

/// The amount step for the split external-send flow. The address is already
/// chosen (locked, read-only) — this screen carries the From picker, the
/// sync gate, and the amount keypad, plus the balance/affordability
/// validations. Continue routes exactly as the old single-screen form did:
/// Core → Core into the L1 payment processor, everything else into
/// `SendConfirmSheet`.
struct SendSourceScreen: View {
    @ObservedObject var viewModel: SendViewModel
    /// Pop back to the address step.
    var onBack: () -> Void
    /// A valid source is chosen → advance to the amount step.
    var onContinue: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            SendStepHeader(onBack: onBack)

            ScrollView {
                VStack(spacing: 14) {
                    SendAddressSummary(viewModel: viewModel, onEdit: onBack)
                        .padding(.top, 12)

                    sourceCards

                    if viewModel.isBlockedBySync {
                        SyncGateNote()
                            .padding(.horizontal, 20)
                    }
                }
                .padding(.bottom, 8)
            }
            .scrollBounceBehavior(.basedOnSize)

            DashButton(
                text: String(localized: "Continue", comment: "Button, a verb: go on to the next step."),
                style: .filled,
                stretch: true,
                isEnabled: viewModel.route != nil && !viewModel.isBlockedBySync,
                action: onContinue)
                .padding(.horizontal, 16)
                .padding(.bottom, 12)
        }
        .background(Color.primaryBackground)
        .navigationBarHidden(true)
    }

    // MARK: - From picker

    @ViewBuilder
    private var sourceCards: some View {
        if let pinned = viewModel.pinnedSource {
            // Balance-row send sheet: the source is the tapped balance,
            // rendered as a fixed card (no radio, not tappable).
            sourceRow(pinned, showsRadio: false)
                .padding(.horizontal, 20)
        } else {
            VStack(spacing: 8) {
                ForEach(viewModel.validSources, id: \.self) { network in
                    sourceRow(network)
                }
            }
            .padding(.horizontal, 20)
        }
    }

    private func sourceRow(_ network: ChainNetwork, showsRadio: Bool = true) -> some View {
        let balance: String
        switch network {
        case .core: balance = viewModel.coreBalanceFormatted
        case .platform: balance = viewModel.platformCreditsFormatted
        case .shielded: balance = viewModel.shieldedBalanceFormatted
        }
        return TransferSourceRow(
            iconSystemName: sourceIconName(network),
            caption: String(localized: "From", comment: "Send › Choose balance: caption above each balance card the user can send from, a preposition: from this balance."),
            title: sourceTitle(network),
            balanceTrailing: TransferSourceRow.dashBalanceTrailing(balance),
            selected: viewModel.source == network,
            showsRadio: showsRadio,
            action: { viewModel.source = network })
    }
}

// MARK: - Step 3: amount

/// The final step of the split external-send flow: the recipient and source
/// are already chosen (both shown read-only), leaving only the amount keypad
/// and the balance/affordability validation. Continue routes exactly as the
/// old single-screen form did — Core → Core into the L1 payment processor,
/// everything else into `SendConfirmSheet`.
///
/// Also the amount step for a DashPay contact, which the contact profile and
/// the contact picker open (the picker through the From step when more than
/// one balance can pay): same screen, same view model, with the recipient
/// rendered as a contact. Paid from the Transparent balance, Send has the view
/// model sign the payment without a PIN prompt (`prepareContactReview`), then
/// opens `ConfirmContactSendSheet` on it with the exact fee and total; once the
/// review is sent and closed, `onContinueContact` has the host run
/// `sendToContact`, which broadcasts that signed payment. Paid from Platform or
/// Shielded, it confirms on `SendConfirmSheet` like any withdrawal.
struct ExternalSendAmountScreen: View {
    @ObservedObject var viewModel: SendViewModel
    /// Pop back to the previous step — the source step for an address and for
    /// a contact with a choice of balance, otherwise the contact picker.
    var onBack: () -> Void
    /// Core → Core: hand (address, amount in duffs) to the hosting
    /// controller, which routes through the L1 payment processor.
    var onContinueCore: (String, UInt64) -> Void
    /// Transparent contact route: the review was sent and has closed. The
    /// host runs `viewModel.sendToContact()` and shows the outcome.
    var onContinueContact: () -> Void
    /// A non-core route finished successfully (confirm sheet's Done).
    var onSendCompleted: () -> Void

    @State private var showConfirm = false
    /// Set by the confirm sheet's Done so `onDismiss` can tell a finished send
    /// from a cancelled one — both close the sheet the same way.
    @State private var didCompleteSend = false
    /// Pre-send review for the DashPay contact route.
    @State private var showContactConfirm = false
    @State private var showPayAgainConfirm = false
    /// The review the sheet is showing (`SendViewModel.contactReviewID`),
    /// set when it appears. Its `onDismiss` closes that review only, so a
    /// late dismissal never closes the next one; and the amount step's Send
    /// is ignored while the current review is on screen.
    @State private var shownContactReviewID: Int?
    /// The amounts on screen when Continue / Send was tapped. While a send is busy they are
    /// shown instead of a live conversion, so a rate change during the wait does not show an
    /// amount other than the one being sent.
    @State private var submittedAmounts: (dash: String, fiat: String)?

    var body: some View {
        VStack(spacing: 0) {
            #if DASHPAY
            if let contact = viewModel.contactRecipient {
                DashUIKit.NavigationBar(leading: {
                    // Leaving mid-broadcast would hide the outcome — the
                    // success, or the "don't send it again" notice.
                    DashUIKit.NavigationBarElement.back.button(action: leaveStep)
                })
                SendContactIntro(
                    contact: contact,
                    balanceDuffs: viewModel.contactSpendableDuffs)
                    .padding(.horizontal, 20)
            } else {
                SendStepHeader(onBack: leaveStep)
            }
            #else
            SendStepHeader(onBack: leaveStep)
            #endif

            ScrollView {
                VStack(spacing: 14) {
                    // The contact route names its recipient in the intro
                    // above; only the address route repeats it as a card,
                    // where tapping it is also the way back to editing.
                    if !isContactSend {
                        SendAddressSummary(viewModel: viewModel, onEdit: leaveStep)
                            .padding(.top, 12)
                    }

                    if showsFromSummary {
                        fromSummary
                    }

                    amountRow
                        .padding(.horizontal, 20)
                        .padding(.top, 6)

                    if let completion = viewModel.coreDrainCompletionNotice {
                        Text(completion)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 20)
                    }
                    if let estimateNotice = viewModel.coreDrainEstimateNotice {
                        Text(estimateNotice)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 20)
                    }
                    if let action = viewModel.coreDrainActionTitle {
                        Button(action) { viewModel.performCoreDrainAction() }
                            .disabled(viewModel.isCoreDrainLoading || isSendBusy)
                    }

                    if let message = viewModel.amountValidationMessage {
                        TransferAmountValidationNote(message: message)
                            .padding(.horizontal, 20)
                    }
                    #if DASHPAY
                    // Not on a host that offers only Transparent: the
                    // note points to Platform, which it can't pay from.
                    if isContactSend && !viewModel.contactIsTransparentOnly {
                        Text(ShieldedTransferCoordinator.CoordinatorError.shieldedContactPaymentsUnavailable.localizedDescription)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 20)
                    }
                    if viewModel.contactPriorPaymentAwaitsDecision {
                        Button(String(localized: "Pay again", comment: "Send › paying a DashPay contact: button, a verb: pay the contact even though the outcome of an earlier payment is unknown.")) {
                            showPayAgainConfirm = true
                        }
                        .alert(
                            String(localized: "Pay this contact again?", comment: "Send › paying a DashPay contact: alert title asking whether to pay even though an earlier payment may still arrive."),
                            isPresented: $showPayAgainConfirm
                        ) {
                            Button(String(localized: "Pay again", comment: "Send › paying a DashPay contact: button, a verb: pay the contact even though the outcome of an earlier payment is unknown."), role: .destructive) {
                                viewModel.payAgainDespiteUnconfirmedPayment()
                            }
                            Button(String(localized: "Cancel", comment: "Button, a verb: cancel the action and close the alert, sheet or screen."), role: .cancel) {}
                        } message: {
                            Text(String(
                                localized: "The earlier payment may still arrive, and your contact could be paid twice.",
                                comment: "Send › paying a DashPay contact: message of the 'Pay this contact again?' alert."))
                        }
                    }
                    #endif

                    // The address flow meets this gate on the source step,
                    // which won't advance while it is up — but a restored
                    // wallet can start resyncing while this screen is open, and
                    // the contact flow never passes through that step at all.
                    if viewModel.isBlockedBySync {
                        SyncGateNote(paysContact: viewModel.paysContact)
                            .padding(.horizontal, 20)
                    }
                }
                .padding(.bottom, 8)
            }
            .scrollBounceBehavior(.basedOnSize)

            keyboardSection
        }
        .background(Color.dash.primaryBackground)
        .navigationBarHidden(true)
        .onChange(of: isSendBusy) { _, busy in
            if !busy { submittedAmounts = nil }
        }
        // A tap that never became a send (a cancelled PIN or review) leaves its snapshot; an
        // edit makes it stale.
        .onChange(of: viewModel.amountText) { _, _ in
            if !isSendBusy { submittedAmounts = nil }
        }
        .onChange(of: viewModel.unit) { _, _ in
            if !isSendBusy { submittedAmounts = nil }
        }
        // Only the step whose Continue / Send started the send announces it: another amount
        // step alive under a sheet hears the same notification.
        .onChange(of: viewModel.isSendWaitingForNetwork) { _, waiting in
            guard waiting, submittedAmounts != nil else { return }
            UIAccessibility.post(
                notification: .announcement,
                argument: String(localized: "Sending", comment: "Send: VoiceOver announcement when a confirmed payment is being sent and waits for the network."))
        }
        // `onDismiss`, not the sheet's own completion closure: leaving the flow
        // pops the steps under this sheet, and doing that while it is still
        // presented tears down the presenter mid-dismissal. A cancel dismisses
        // the same way and must not unwind, so the outcome is carried across.
        #if DASHPAY
        // A sheet or the PIN prompt over this step does not count as leaving
        // it; a pop, a dismissal or a tab switch does.
        .onAppear { viewModel.contactAmountStepDidAppear() }
        .onDisappear { viewModel.contactAmountStepDidDisappear() }
        // The broadcast starts from `onDismiss`, once the review is gone, so
        // the host's outcome screen never presents over a sheet that is still
        // on its way out. Any other close abandons the signed payment.
        .sheet(isPresented: $showContactConfirm, onDismiss: {
            let closedReviewID = shownContactReviewID
            shownContactReviewID = nil
            if viewModel.isSendingToContact {
                onContinueContact()
            } else {
                // A sheet that never appeared was replaced by the next
                // review before it showed; that review is not this one's to
                // close, and the next prepare already released its payment.
                if let closedReviewID { viewModel.cancelContactReview(id: closedReviewID) }
            }
        }) {
            if let contact = viewModel.contactRecipient,
               let duffs = viewModel.contactReviewDuffs,
               let feeDuffs = viewModel.contactReviewFeeDuffs,
               let totalDuffs = viewModel.contactReviewTotalDuffs {
                ConfirmContactSendSheet(
                    contact: contact,
                    amountDuffs: duffs,
                    feeDuffs: feeDuffs,
                    totalDuffs: totalDuffs,
                    fiatText: viewModel.contactReviewFiatText ?? "",
                    // The contact can be removed, or its channel break, while
                    // the review is open — or only seem to, for a moment
                    // during a sync. Send waits rather than the review closing.
                    unavailableMessage: viewModel.contactUnavailableMessage,
                    onCancel: { showContactConfirm = false },
                    onSend: {
                        // The review's amount is the one sent: preparing it ended the step's
                        // busy state, which dropped the snapshot of the amount step's tap.
                        let reviewed = reviewedAmounts
                        if viewModel.confirmContactReview() {
                            submittedAmounts = reviewed
                            showContactConfirm = false
                        }
                    })
                    .onAppear { shownContactReviewID = viewModel.contactReviewID }
                // No detent here: the sheet is `BottomSheet.selfSizing`, which
                // sets its own from the measured content.
            }
        }
        #endif
        .sheet(isPresented: $showConfirm, onDismiss: {
            guard didCompleteSend else { return }
            didCompleteSend = false
            onSendCompleted()
        }) {
            if let route = viewModel.route, route != .coreToCore {
                SendConfirmSheet(
                    route: route,
                    destinationAddress: viewModel.trimmedAddress,
                    destinationRaw43: shieldedRecipientRaw43,
                    dashDuffs: viewModel.frozenCoreDrainSubmission?.dashDuffs
                        ?? viewModel.frozenPlatformWithdrawal?.dashDuffs ?? viewModel.dashDuffs,
                    creditsAmount: viewModel.frozenPlatformWithdrawal?.creditsAmount ?? viewModel.creditsPreview,
                    fiatText: viewModel.frozenCoreDrainSubmission?.fiatText
                        ?? viewModel.frozenPlatformWithdrawal?.fiatText ?? viewModel.fiatAmountString,
                    withdrawalFeeCredits: viewModel.frozenPlatformWithdrawal?.feeCredits,
                    isFullShieldedSweep: viewModel.isFullShieldedSweep,
                    coreShieldedDrain: viewModel.frozenCoreDrainSubmission?.confirmation,
                    contactRecipient: viewModel.contactPaymentRecipient,
                    contactCoreFeeCredits: viewModel.contactCoreFeeCredits,
                    contactNetworkFeeCredits: viewModel.contactNetworkFeeCredits,
                    contactUnavailableMessage: contactUnavailableMessage,
                    recheckContact: recheckContact,
                    confirmedLockMinerFeeDuffs: viewModel.frozenCoreLockMinerFeeDuffs,
                    onCancel: { showConfirm = false },
                    onCompleted: {
                        viewModel.sendWasHandedOff()
                        didCompleteSend = true
                        showConfirm = false
                    })
                    .presentationDetents([.large])
                    .presentationDragIndicator(.hidden)
            }
        }
    }

    private var contactUnavailableMessage: String? {
        #if DASHPAY
        viewModel.contactUnavailableMessage
        #else
        nil
        #endif
    }

    private func recheckContact() -> String? {
        #if DASHPAY
        viewModel.recheckContactAvailability()
        #else
        nil
        #endif
    }

    private var shieldedRecipientRaw43: Data? {
        if case .shielded(let raw43) = viewModel.destination { return raw43 }
        return nil
    }

    // MARK: - Amount

    private var amountRow: some View {
        EnterAmountView(
            primaryAmount: dashAmountText,
            secondaryAmount: fiatAmountText,
            primaryCurrency: .dash,
            secondaryCurrency: .fiat(viewModel.fiatCurrencyCode),
            isPrimarySelected: isDashInputSelected,
            currencyCodes: amountCurrencyCodes,
            selectedCurrencyCode: selectedAmountCurrencyCode,
            onMax: { viewModel.fillMaxFromWallet() },
            onSwap: toggleAmountUnit,
            onCurrencyTap: toggleAmountUnit,
            onSelectInputType: selectAmountCurrency
        )
        // The amount being sent is signed: it does not change on screen while the send waits.
        .disabled(isSendBusy)
    }

    // MARK: - Keyboard

    private var keyboardSection: some View {
        HardwareNumericKeyboardView(
            value: keypadBinding,
            showDecimalSeparator: true,
            // A Transparent contact payment's review, opened by this tap, is
            // the last step before the broadcast; every other route continues
            // to a flow of its own (the L1 payment processor or
            // `SendConfirmSheet`).
            actionButtonText: isContactCoreSend
                ? String(localized: "Send", comment: "Send › Enter amount: button under the keypad that sends the payment to a DashPay contact, a verb.")
                : String(localized: "Continue",
                    comment: "Button, a verb: go on to the next step."),
            actionEnabled: viewModel.canContinue,
            inProgress: isSendBusy || viewModel.isCoreDrainLoading,
            actionHandler: continueAction
        )
    }

    private func continueAction() {
        submittedAmounts = (dash: dashAmountText, fiat: fiatAmountText)
        if isContactCoreSend {
            // Never straight to the broadcast: this signs the payment and
            // opens the review on its exact fee and total; only the review's
            // Send asks for the PIN and broadcasts it.
            #if DASHPAY
            if let shown = shownContactReviewID, shown == viewModel.contactReviewID { return }
            // A review that was asked for and never appeared, or is still on
            // its way in, left this set; clear it so the next one presents.
            showContactConfirm = false
            Task { @MainActor in
                if await viewModel.prepareContactReview() {
                    showContactConfirm = true
                }
            }
            #endif
            return
        }
        guard let route = viewModel.route else { return }
        if route == .coreToCore {
            onContinueCore(viewModel.trimmedAddress, viewModel.dashDuffsUnsigned)
        } else {
            // Frozen before the sheet is asked for, never read from view
            // state: see `frozenCoreDrainSubmission`.
            viewModel.freezeCoreDrainSubmission()
            guard viewModel.freezePlatformWithdrawal(), viewModel.freezeCoreLockMinerFee() else { return }
            showConfirm = true
        }
    }

    /// True on the DashPay contact route. Always false in the dashwallet
    /// target, which has no contacts — so the contact branches below are
    /// compiled out of every path there.
    private var isContactSend: Bool {
        #if DASHPAY
        return viewModel.contactRecipient != nil
        #else
        return false
        #endif
    }

    /// A contact paid from the Transparent balance, through the SDK's
    /// one-shot contact send. Platform and Shielded pay a contact through a
    /// withdrawal, confirmed on `SendConfirmSheet` like any other.
    private var isContactCoreSend: Bool {
        isContactSend && viewModel.route == .coreToCore
    }

    /// Whether there is a From step behind this screen for the card to go
    /// back to.
    private var fromSummaryIsEditable: Bool {
        !isContactSend || viewModel.contactOffersSourceChoice
    }

    /// The From card states the source chosen on the step behind this one. A
    /// contact send with no such step states its balance in the intro, and
    /// names the source only when it is not the Transparent balance.
    private var showsFromSummary: Bool {
        fromSummaryIsEditable || viewModel.source != .core
    }

    /// From the amount step's Send to the review, and from the review's Send
    /// on — `isSendingToContact` covers the review's exit as well as the
    /// broadcast.
    private var isContactSendInFlight: Bool {
        #if DASHPAY
        return viewModel.isContactPaymentInFlight
        #else
        return false
        #endif
    }

    /// A contact payment in flight, or any confirmed send waiting for the network.
    private var isSendBusy: Bool {
        isContactSendInFlight || viewModel.isSendWaitingForNetwork
    }

    /// Leaving mid-send would hide the outcome — the success, or the "don't send it again"
    /// notice — so the step stays until it.
    private func leaveStep() {
        if !isSendBusy { onBack() }
    }

    /// The source picked on the previous step, read-only. Tapping goes back —
    /// except on a contact route with only one funded balance, where there
    /// is no From step behind this screen, so the card is a fact rather than
    /// a way back.
    private var fromSummary: some View {
        Button(action: leaveStep) {
            HStack(spacing: 10) {
                Image(systemName: sourceIconName(viewModel.source))
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(.dashBlue)
                    .frame(width: 24)
                VStack(alignment: .leading, spacing: 2) {
                    Text(String(localized: "From", comment: "Send › Enter amount: caption above the name of the balance the payment is paid from, a preposition."))
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Text(sourceTitle(viewModel.source))
                        .font(.system(size: 15, weight: .medium))
                        .foregroundColor(.primaryText)
                }
                Spacer()
                if fromSummaryIsEditable {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(.secondary)
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity)
            .background(Color.secondaryBackground)
            .cornerRadius(10)
        }
        .buttonStyle(.plain)
        .disabled(!fromSummaryIsEditable)
        .padding(.horizontal, 20)
    }

    // MARK: - Amount helpers

    private var isDashInputSelected: Bool {
        viewModel.unit == .dash
    }

    #if DASHPAY
    /// The contact review's amount as the step shows it: in DASH, the reviewed duffs rather than
    /// a live conversion of a fiat entry.
    private var reviewedAmounts: (dash: String, fiat: String) {
        guard viewModel.unit == .fiat, let duffs = viewModel.contactReviewDuffs else {
            return (dash: dashAmountText, fiat: fiatAmountText)
        }
        let dash = InternalTransferViewModel.formatTyped(Decimal(duffs) / 100_000_000, fractionDigits: 8)
        return (dash: dash, fiat: fiatAmountText)
    }
    #endif

    private var dashAmountText: String {
        if isSendBusy, let submitted = submittedAmounts { return submitted.dash }
        if let amount = viewModel.coreDrainDashDisplay { return amount }
        switch viewModel.unit {
        case .dash:
            return keypadBinding.wrappedValue
        case .fiat:
            guard viewModel.parsedDashAmount > 0 else { return "" }
            return InternalTransferViewModel.formatTyped(
                viewModel.parsedDashAmount,
                fractionDigits: 8)
        }
    }

    private var fiatAmountText: String {
        if isSendBusy, let submitted = submittedAmounts { return submitted.fiat }
        if let amount = viewModel.coreDrainFiatDisplay { return amount }
        switch viewModel.unit {
        case .dash:
            guard viewModel.parsedDashAmount > 0,
                  let fiatAmount = try? CurrencyExchanger.shared.convertDash(
                    amount: viewModel.parsedDashAmount,
                    to: viewModel.fiatCurrencyCode)
            else { return "" }
            return InternalTransferViewModel.formatTyped(
                fiatAmount,
                fractionDigits: 2)
        case .fiat:
            return keypadBinding.wrappedValue
        }
    }

    private var amountCurrencyCodes: [String] {
        ["DASH", viewModel.fiatCurrencyCode]
    }

    private var selectedAmountCurrencyCode: String {
        isDashInputSelected ? "DASH" : viewModel.fiatCurrencyCode
    }

    private func toggleAmountUnit() {
        viewModel.unit = isDashInputSelected ? .fiat : .dash
    }

    private func selectAmountCurrency(_ currencyCode: String) {
        viewModel.unit =
            currencyCode.caseInsensitiveCompare("DASH") == .orderedSame
            ? .dash
            : .fiat
    }

    private var keypadBinding: Binding<String> {
        Binding(
            get: { viewModel.amountText == "0" ? "" : viewModel.amountText },
            set: { newValue in
                if newValue.isEmpty {
                    viewModel.amountText = "0"
                // Shorter text always passes: a unit switch can leave more decimals than
                // the new unit allows, and refusing backspace would lock the field.
                } else if newValue.count < viewModel.amountText.count
                    || InternalTransferViewModel.typedTextFitsPrecision(newValue, unit: viewModel.unit) {
                    viewModel.amountText = newValue
                }
            })
    }
}

// MARK: - Shared step chrome

/// Back + "Send" title, shared by the source and amount steps.
private struct SendStepHeader: View {
    var onBack: () -> Void

    var body: some View {
        DashUIKit.NavigationBar(
            leading: { DashUIKit.NavigationBarElement.back.button(action: onBack) },
            central: {
                Text(String(localized: "Send", comment: "Send: title in the navigation bar of the send steps, a verb: send Dash."))
                    .dashFont(.subheadMedium)
                    .foregroundColor(Color.dash.primaryText)
            })
    }
}

#if DASHPAY

/// The contact route's intro under its navigation bar: the design system's
/// TopIntro — a large left-aligned title, and the recipient named underneath.
///
/// `TopIntroView` draws the title. The recipient line is composed here rather
/// than passed as its `mainDescription` because the component's descriptions
/// are plain strings and this one carries an avatar; it uses the same
/// `.subhead` token, so the two read as one block. A `TopIntroView` overload
/// taking a description view would let this drop — a DashUIKit change, not one
/// to make from here.
private struct SendContactIntro: View {
    let contact: ContactItem
    /// The selected source's balance in duffs, shown on its own line. It is
    /// the spendable figure the button is gated on, not the raw balance —
    /// typing the number shown here must not come back as "insufficient
    /// balance". Nil while it is unknown, shown as unavailable, never as 0.
    let balanceDuffs: UInt64?

    /// Hidden first, like the merchant pay screen: the number is here to be
    /// consulted, not broadcast to whoever is looking at the phone.
    @State private var balanceHidden = true

    private enum Layout {
        static let eyeCircleSize: CGFloat = 28
        static let eyeIconSize: CGFloat = 14
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                DashUIKit.TopIntroView(title: String(localized: "Send",
                    comment: "Send to a DashPay contact: large title of the screen, a verb, followed by 'to' and the contact's name."))

                HStack(spacing: 6) {
                    Text(String(localized: "to",
                        comment: "Send to a DashPay contact: word between the title 'Send' and the contact's avatar and name, a preposition: send to this person."))
                        .dashFont(.subhead)
                        .foregroundColor(Color.dash.primaryText)
                    ContactAvatarView(
                        title: contact.displayTitle,
                        avatarURL: contact.avatarURL,
                        identitySeed: contact.contactIdentityId,
                        size: 24)
                    Text(contact.displayTitle)
                        .dashFont(.subhead)
                        .foregroundColor(Color.dash.primaryText)
                        .lineLimit(1)
                }

                // What the send has to spend, not which balance it came from:
                // the From card below names the source whenever there was a
                // choice of one, or when it is not the Transparent balance.
                // Masked until asked for, with the eye control and the
                // hidden-first default `DashSpendPayIntro` established for
                // this same row.
                HStack(spacing: 4) {
                    Text(String(localized: "Balance:", comment: "Send screen: the funding balance"))

                    if balanceHidden {
                        Text(verbatim: "***********")
                    } else if let balanceDuffs {
                        DashAmount(amount: Int64(balanceDuffs), font: .subheadline, showDirection: false)
                        Text(verbatim: "~").font(.subheadline)
                        fiatText(balanceDuffs)
                    } else {
                        Text(String(localized: "Not available",
                            comment: "Send › Enter amount: shown instead of the balance when it cannot be read yet. Adjective phrase."))
                    }

                    Button(action: {
                        withAnimation(.easeInOut(duration: 0.2)) { balanceHidden.toggle() }
                    }) {
                        eyeIcon
                    }
                    .buttonStyle(.plain)
                    // `eyeIcon` is two icons in a ZStack and carries no text,
                    // so VoiceOver would announce this control unnamed.
                    .accessibilityLabel(Text(balanceHidden
                        ? String(localized: "Show balance", comment: "Send screen: reveal the funding balance")
                        : String(localized: "Hide balance", comment: "Send screen: mask the funding balance")))
                }
                .font(.subheadline)
                .foregroundColor(Color.dash.secondaryText)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var eyeIcon: some View {
        ZStack {
            Circle()
                .fill(Color.dash.gray300Alpha10)
                .frame(width: Layout.eyeCircleSize, height: Layout.eyeCircleSize)

            Icon(name: .custom("eye_opened-icon", maxHeight: Layout.eyeIconSize))
                .foregroundColor(.dash.primaryText)
                .opacity(balanceHidden ? 1 : 0)

            Icon(name: .custom("eye_closed-icon", maxHeight: Layout.eyeIconSize))
                .foregroundColor(.dash.primaryText)
                .opacity(balanceHidden ? 0 : 1)
        }
        .compositingGroup()
    }

    @ViewBuilder
    private func fiatText(_ balanceDuffs: UInt64) -> some View {
        let text = try? CurrencyExchanger.shared
            .convertDash(amount: balanceDuffs.dashAmount, to: App.fiatCurrency)
            .formattedFiatAmount

        Text(text ?? String(localized: "Not available",
            comment: "Shown instead of an amount, usually its value in local currency, when it cannot be calculated (e.g. no exchange rate). Adjective phrase."))
            .font(.subheadline)
            .foregroundColor(Color.dash.secondaryText)
    }
}

#endif

/// The chosen recipient, read-only — a truncated address, or a DashPay
/// contact's avatar and name when the flow was opened from the contact picker.
/// Tapping (`onEdit`) pops back to whichever step chose it. Shared by the
/// source and amount steps.
private struct SendAddressSummary: View {
    @ObservedObject var viewModel: SendViewModel
    var onEdit: () -> Void

    var body: some View {
        Button(action: onEdit) {
            VStack(alignment: .leading, spacing: 6) {
                caption
                card
            }
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 20)
    }

    @ViewBuilder
    private var caption: some View {
        HStack {
            Text(isContactRecipient
                ? String(localized: "To", comment: "Send: caption above the recipient, a DashPay contact, a preposition: the payment goes to this person.")
                : String(localized: "Address",
                    comment: "Send screen: caption above the recipient's Dash address field. A noun."))
                .font(.caption)
                .foregroundColor(.secondary)
            Spacer()
            // A contact has no address form to name — the row below already
            // says who is being paid.
            if !isContactRecipient, let destination = viewModel.destination {
                destinationBadge(destination)
            }
        }
    }

    @ViewBuilder
    private var card: some View {
        #if DASHPAY
        if let contact = viewModel.contactRecipient {
            contactCard(contact)
        } else {
            addressCard
        }
        #else
        addressCard
        #endif
    }

    private var addressCard: some View {
        HStack(spacing: 8) {
            Text(truncateMiddle(viewModel.trimmedAddress, visible: 10))
                .font(.system(.footnote, design: .monospaced))
                .foregroundColor(.primaryText)
                .lineLimit(1)
            Spacer()
            Image(systemName: "pencil")
                .font(.system(size: 13, weight: .medium))
                .foregroundColor(.secondary)
        }
        .padding(12)
        .frame(maxWidth: .infinity)
        .background(Color.secondaryBackground)
        .cornerRadius(10)
    }

    #if DASHPAY
    private func contactCard(_ contact: ContactItem) -> some View {
        HStack(spacing: 10) {
            ContactAvatarView(
                title: contact.displayTitle,
                avatarURL: contact.avatarURL,
                identitySeed: contact.contactIdentityId)
            VStack(alignment: .leading, spacing: 2) {
                Text(contact.displayTitle)
                    .scaledSystemFont(size: 15, weight: .medium, relativeTo: .subheadline)
                    .foregroundColor(.primaryText)
                    .lineLimit(1)
                // Only when it adds something: the title is already the alias
                // or profile name when one of those is known.
                if let username = contact.username?.withoutDashSuffix,
                   !username.isEmpty,
                   username != contact.displayTitle {
                    Text(username)
                        .scaledSystemFont(size: 12, relativeTo: .caption)
                        .foregroundColor(Color.dash.tertiaryText)
                        .lineLimit(1)
                }
            }
            Spacer()
            Image(systemName: "chevron.right")
                .scaledSystemFont(size: 13, weight: .medium, relativeTo: .footnote)
                .foregroundColor(.secondary)
        }
        .padding(12)
        .frame(maxWidth: .infinity)
        .background(Color.secondaryBackground)
        .cornerRadius(10)
    }
    #endif

    private var isContactRecipient: Bool {
        #if DASHPAY
        return viewModel.contactRecipient != nil
        #else
        return false
        #endif
    }
}

// MARK: - Shared helpers

private func sourceIconName(_ network: ChainNetwork) -> String {
    switch network {
    case .core: return "d.circle.fill"
    case .platform: return "creditcard.fill"
    case .shielded: return "shield.fill"
    }
}

private func sourceTitle(_ network: ChainNetwork) -> String {
    // One source of truth: simple mode calls the Core balance "Dash Wallet".
    network.balanceName
}

private func destinationBadge(_ destination: SendViewModel.DestinationKind) -> some View {
    HStack(spacing: 4) {
        Image(systemName: destinationIconName(destination))
            .font(.system(size: 10, weight: .semibold))
        Text(destinationTitle(destination))
            .font(.caption2.weight(.semibold))
    }
    .foregroundColor(.dashBlue)
    .padding(.horizontal, 8)
    .padding(.vertical, 3)
    .background(Color.dashBlue.opacity(0.1))
    .clipShape(Capsule())
}

private func destinationIconName(_ destination: SendViewModel.DestinationKind) -> String {
    switch destination {
    case .core: return "d.circle.fill"
    case .platform: return "creditcard.fill"
    case .shielded: return "shield.fill"
    }
}

private func destinationTitle(_ destination: SendViewModel.DestinationKind) -> String {
    switch destination {
    case .core: return String(localized: "Core address",
        comment: "Send: label naming the kind of the recipient's address, an address of the Core chain (the main Dash blockchain).")
    case .platform: return String(localized: "Platform address", comment: "Send: label naming the kind of the recipient's address, an address on Dash Platform.")
    case .shielded: return String(localized: "Shielded address", comment: "Send: label naming the kind of the recipient's address, a private (shielded) address.")
    }
}

#if DASHPAY
/// Pre-send review for a DashPay contact payment. The payment is already
/// signed (`SendViewModel.prepareContactReview`), so the fee and total are
/// the exact figures of the transaction Send broadcasts.
private struct ConfirmContactSendSheet: View {
    let contact: ContactItem
    let amountDuffs: UInt64
    /// The exact fee of the signed payment.
    let feeDuffs: UInt64
    let totalDuffs: UInt64
    let fiatText: String
    /// Why Send is disabled; nil when the contact can be paid.
    let unavailableMessage: String?
    var onCancel: () -> Void
    var onSend: () -> Void

    private static let dashFractionDigits = 8

    var body: some View {
        // The same parts as the L1 confirmation (`ConfirmPaymentViewController`)
        // and the internal transfer's: the design system's sheet with its title,
        // grabber and close button, the amount pair, a card of rows, and the
        // button pair. Unlike those, the To row is the design system's list-8,
        // with the contact's avatar. `selfSizing` measures the content, so nothing below may
        // grow greedily — no `Spacer`, no `maxHeight: .infinity`.
        DashUIKit.BottomSheet.selfSizing(
            title: String(localized: "Confirm", comment: "Send to a DashPay contact › Confirm sheet: sheet title, a verb: confirm the payment before it is sent."),
            showBackButton: .constant(false),
            onClose: onCancel
        ) {
            VStack(spacing: 0) {
                // Digits only: the component draws the Dash symbol itself, as an
                // image VoiceOver cannot name — so the pair is read as one,
                // with the unit spelled out.
                DashUIKit.SwapAmountView(
                    amount: amountDuffs.formattedDashAmountWithoutCurrencySymbol,
                    secondaryText: fiatText,
                    showDashLogo: true)
                    .padding(.top, 14)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(amountDuffs.formattedDashAmount)
                    .accessibilityValue(fiatText)

                VStack(spacing: 0) {
                    DashUIKit.List8View(
                        label: String(localized: "To", comment: "Send to a DashPay contact › Confirm sheet: row label before the contact who gets the payment, a preposition."),
                        value: contact.displayTitle,
                        truncationMode: contact.displayTitleIsName ? .tail : .middle
                    ) {
                        ContactAvatarView(
                            title: contact.displayTitle,
                            avatarURL: contact.avatarURL,
                            identitySeed: contact.contactIdentityId,
                            size: 24)
                    }
                    // Every place a duff can occupy, as on the L1 confirmation:
                    // the component's default rounds a Core fee to "0".
                    DashUIKit.MenuItem(
                        title: String(localized: "Network fee", comment: "Send › Confirm sheet: row label of the fee paid to the Dash network for this transaction."),
                        accessory: .balance(
                            dash: Int64(clamping: feeDuffs), sign: .none,
                            maximumFractionDigits: Self.dashFractionDigits))
                    DashUIKit.MenuItem(
                        title: String(localized: "Total", comment: "Send › Confirm sheet: row label of the total, the amount plus the network fee."),
                        accessory: .balance(
                            dash: Int64(clamping: totalDuffs), sign: .none,
                            maximumFractionDigits: Self.dashFractionDigits))
                }
                .modifier(MenuViewModifier())
                .padding(.top, 20)

                // The card already sits inside this stack's side padding.
                if let unavailableMessage {
                    TransferAmountValidationNote(message: unavailableMessage)
                        .padding(.top, 20)
                }

                HStack(spacing: 20) {
                    DashUIKit.DashButton(
                        text: String(localized: "Cancel", comment: "Button, a verb: cancel the action and close the alert, sheet or screen."),
                        fillsWidth: true,
                        size: .large,
                        style: .tintedGray,
                        action: onCancel)
                    DashUIKit.DashButton(
                        text: String(localized: "Send", comment: "Send to a DashPay contact › Confirm sheet: button that sends the payment, a verb."),
                        isEnabled: unavailableMessage == nil,
                        fillsWidth: true,
                        size: .large,
                        style: .filledBlue,
                        action: onSend)
                }
                .padding(.top, 24)
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 20)
        }
    }
}
#endif

/// Middle-truncated address display shared by the screen's clipboard chip
/// and the confirm sheet's To row.
private func truncateMiddle(_ s: String, visible: Int = 8) -> String {
    guard s.count > visible * 2 + 3 else { return s }
    let head = s.prefix(visible)
    let tail = s.suffix(visible)
    return "\(head)…\(tail)"
}

// MARK: - SendConfirmSheet

/// Confirmation half-sheet for the non-core external send routes. Same
/// skeleton as `InternalTransferConfirmSheet` (summary → progress checklist →
/// success), but the To row is the recipient's address and execution runs the
/// coordinator's external-destination legs. Core → Core never reaches this
/// sheet — it rides the classic payment processor.
struct SendConfirmSheet: View {

    let route: SendViewModel.Route
    let destinationAddress: String
    /// The recipient's raw 43-byte Orchard payload — required for the
    /// shielded-destination routes (`.coreToShielded`,
    /// `.platformToShielded`, `.shieldedToShielded`), nil otherwise.
    let destinationRaw43: Data?
    let dashDuffs: Int64
    let creditsAmount: UInt64
    let fiatText: String
    /// The fee the SDK reported for this amount, shown on the sheet — only
    /// meaningful for `.platformToCore`.
    var withdrawalFeeCredits: UInt64? = nil
    var isFullShieldedSweep: Bool = false
    /// `.coreToShielded` Max: the whole eligible Core balance drains into the
    /// recipient's address through the SDK wallet drain. `dashDuffs` and
    /// `fiatText` are then its estimate; the figures below come from here.
    var coreShieldedDrain: CoreShieldedDrainConfirmation? = nil
    /// A DashPay contact paid through `.platformToCore` / `.shieldedToCore`.
    /// There is no `destinationAddress` then: the coordinator reserves one of
    /// the contact's addresses after the user confirms and authorizes.
    var contactRecipient: ContactPaymentRecipient? = nil
    /// The Core fee added on top of a contact payment so the contact receives
    /// at least the amount shown (`SendViewModel.contactCoreFeeCredits`).
    var contactCoreFeeCredits: UInt64 = 0
    /// A Shielded contact payment's network fee, priced by the amount step
    /// (`SendViewModel.contactNetworkFeeCredits`): the fee of the notes the
    /// withdrawal would spend, an upper bound. Shown, and authorized with the
    /// amount; nil refuses the payment. A Platform contact payment uses
    /// `withdrawalFeeCredits` instead.
    var contactNetworkFeeCredits: UInt64? = nil
    /// Why the contact cannot be paid now, from the amount step's model.
    var contactUnavailableMessage: String? = nil
    /// Has that model re-read the contacts service and answers the same
    /// reason; Confirm and Try again ask it before they start. The model's
    /// refreshed state is the one the sheet shows.
    var recheckContact: () -> String? = { nil }
    /// `.coreToShielded`, not Max: the lock's miner fee, quoted once at
    /// Continue (`SendViewModel.freezeCoreLockMinerFee()`).
    var confirmedLockMinerFeeDuffs: UInt64? = nil
    var onCancel: () -> Void
    var onCompleted: () -> Void

    @StateObject private var coordinator = ShieldedTransferCoordinator()

    private var contactBlockMessage: String? {
        contactRecipient == nil ? nil : contactUnavailableMessage
    }

    /// False when the contact can no longer be paid; the refreshed model then
    /// shows why.
    private func contactCanBePaid() -> Bool {
        contactRecipient == nil || recheckContact() == nil
    }

    /// The lock `CoreCoinConsolidationSheet` is up for, after the coordinator
    /// refused it over the asset-lock input limit.
    @State private var coinConsolidationCheck: AssetLockInputLimit.Check?

    /// The higher miner fee the SDK reported when it refused this lock, taken
    /// on Try again: the user retries with the fee the sheet then shows.
    @State private var raisedLockMinerFeeDuffs: UInt64?

    private var isCoreDrain: Bool { coreShieldedDrain != nil }

    /// An estimate is marked as one wherever the figure is drawn.
    private var displayedFiatText: String { isCoreDrain ? "≈ " + fiatText : fiatText }

    var body: some View {
        DashUIKit.BottomSheet(
            title: String(localized: "Confirm", comment: "Send › Confirm sheet: sheet title, a verb: confirm the payment before it is sent."),
            showBackButton: .constant(false),
            isDismissalEnabled: .constant(isSwipeDismissible),
            // Supplying `onClose` makes the close button live regardless of
            // `isDismissalEnabled`, so the protected phases have to gate it here.
            isCloseButtonEnabled: !isInFlight,
            onClose: closeAction
        ) {
            switch coordinator.phase {
            case .success:
                successBody
            case .submittedUnconfirmed:
                if coordinator.contactWithdrawalOutcomeUnknown {
                    ShieldedSubmittedUnconfirmedView(
                        title: String(localized: "Payment status unknown",
                            comment: "Send › paying a DashPay contact: result screen title when the wallet could not learn whether the payment was sent."),
                        message: String(
                            localized: "We couldn't confirm whether this payment went through. Don't send it again — check your balance and this contact's activity first.",
                            comment: "Send › paying a DashPay contact: message under 'Payment status unknown'. Activity = the list of payments with this contact on their profile."),
                        onDone: onCompleted)
                } else {
                    ShieldedSubmittedUnconfirmedView(
                        onDone: onCompleted,
                        detail: unconfirmedDetail,
                        onResume: canResumeUnconfirmedLock ? resumeUnconfirmedLock : nil)
                }
            default:
                detailsBody
            }
        }
        // Offered only after a failure that proved nothing was sent: once the
        // sheet closes, Confirm is offered again for the user to retry.
        .coreCoinConsolidationSheet(check: $coinConsolidationCheck) { coordinator.reset() }
    }

    private static let drainPendingDetail = String(
        localized: "Check the Max transfer's status from the pending transaction in History, or by tapping Max again.",
        comment: "Send confirm sheet: drain outcome pending")

    private static let resumeDetail = String(
        localized: "If it does not arrive, Resume continues this same transfer to the same recipient. It cannot pay twice.",
        comment: "Send confirm sheet: an unconfirmed Core to Shielded send can be resumed")

    private var unconfirmedDetail: String? {
        if isCoreDrain { return Self.drainPendingDetail }
        return canResumeUnconfirmedLock ? Self.resumeDetail : nil
    }

    /// The unknown result left this send's asset lock recorded. Only this
    /// sheet still holds the recipient: every later recovery surface resumes
    /// the lock to the wallet's own shielded address.
    private var canResumeUnconfirmedLock: Bool {
        route == .coreToShielded && !isCoreDrain && destinationRaw43 != nil
            && coordinator.canResumeUnconfirmedAssetLock
    }

    /// The close button has to do what the visible button of the current phase
    /// does: `onCompleted` once the send may have gone out, which also unwinds
    /// the send flow. `onCancel` only closes the sheet, so routing those phases
    /// there would drop the user back on the amount screen with the amount
    /// still entered, one tap away from sending it twice.
    private var closeAction: () -> Void {
        Self.leavesAsSent(coordinator.phase, failureSentNothing: coordinator.lastFailureSentNothing)
            ? onCompleted : onCancel
    }

    /// A swipe closes the sheet without any of its callbacks, which has the
    /// effect of `onCancel`: back to the amount. So only a sheet whose close
    /// button cancels, and that is not sending, may close so.
    private var isSwipeDismissible: Bool {
        !isInFlight && !Self.leavesAsSent(coordinator.phase, failureSentNothing: coordinator.lastFailureSentNothing)
    }

    /// The input limit to offer combining coins for: only after a failure that
    /// proved nothing was sent, since the combine reopens Confirm.
    nonisolated static func consolidationCheck(
        _ check: AssetLockInputLimit.Check?, failureSentNothing: Bool
    ) -> AssetLockInputLimit.Check? {
        failureSentNothing ? check : nil
    }

    /// Whether the sheet in `phase` closes as a finished send (`onCompleted`):
    /// after a success, an unknown result, and a failure that does not prove
    /// nothing was sent (`ShieldedTransferCoordinator.lastFailureSentNothing`).
    nonisolated static func leavesAsSent(_ phase: ShieldedTransferCoordinator.Phase, failureSentNothing: Bool) -> Bool {
        switch phase {
        case .success, .submittedUnconfirmed:
            return true
        case .failed:
            return !failureSentNothing
        case .idle, .signing, .locking, .proving, .broadcasting:
            return false
        }
    }

    private var isInFlight: Bool {
        switch coordinator.phase {
        case .signing, .locking, .proving, .broadcasting:
            return true
        default:
            return false
        }
    }

    // MARK: - Idle / in-flight / failed body

    private var detailsBody: some View {
        VStack(spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if isCoreDrain {
                    Text(verbatim: "≈")
                        .font(.largeTitle)
                        .foregroundColor(.dash.primaryText)
                }
                DashAmount(
                    amount: dashDuffs,
                    font: .largeTitle,
                    dashSymbolFactor: 0.7,
                    showDirection: false)
            }
            .padding(.top, 14)

            Text(displayedFiatText)
                .font(.subheadline)
                .foregroundColor(.dash.secondaryText)
                .padding(.top, 6)

            summaryCard
                .padding(.horizontal, 20)
                .padding(.top, 20)

            if case let .failed(message) = coordinator.phase {
                Text(Self.failureText(message, sentNothing: coordinator.lastFailureSentNothing))
                    .font(.system(size: 13))
                    .foregroundColor(.red)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
                    .padding(.top, 12)
            } else {
                infoCard
                    .padding(.horizontal, 20)
                    .padding(.top, 12)
            }

            if let contactBlockMessage, !isInFlight {
                Text(contactBlockMessage)
                    .font(.system(size: 13))
                    .foregroundColor(.red)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
                    .padding(.top, 8)
            }

            Spacer(minLength: 12)

            switch coordinator.phase {
            case .idle:
                ButtonsGroup(
                    orientation: .horizontal,
                    size: .large,
                    positiveActionEnabled: contactBlockMessage == nil,
                    positiveButtonText: String(localized: "Confirm", comment: "Send › Confirm sheet: button that confirms and starts the payment, a verb."),
                    positiveButtonAction: confirm,
                    negativeButtonText: String(localized: "Cancel", comment: "Button, a verb: cancel the action and close the alert, sheet or screen."),
                    negativeButtonAction: onCancel)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 16)

            case .failed:
                if let check = Self.consolidationCheck(
                    coordinator.inputLimitCheck, failureSentNothing: coordinator.lastFailureSentNothing) {
                    ButtonsGroup(
                        orientation: .horizontal,
                        size: .large,
                        positiveButtonText: CoreCoinConsolidationViewModel.combineButtonTitle,
                        positiveButtonAction: { coinConsolidationCheck = check },
                        negativeButtonText: String(localized: "Close", comment: "Send › Confirm sheet: button that closes the sheet after the payment failed, a verb."),
                        negativeButtonAction: closeAction)
                        .padding(.horizontal, 16)
                        .padding(.bottom, 16)
                } else if canTryAgain {
                    ButtonsGroup(
                        orientation: .horizontal,
                        size: .large,
                        positiveActionEnabled: contactBlockMessage == nil,
                        positiveButtonText: String(localized: "Try again", comment: "Button, a verb: repeat the action that just failed. Shown under an error on many screens."),
                        positiveButtonAction: tryAgain,
                        negativeButtonText: String(localized: "Close", comment: "Send › Confirm sheet: button that closes the sheet after the payment failed, a verb."),
                        negativeButtonAction: closeAction)
                        .padding(.horizontal, 16)
                        .padding(.bottom, 16)
                } else {
                    DashButton(
                        text: String(localized: "Close", comment: "Send › Confirm sheet: button that closes the sheet after the payment failed, a verb."),
                        style: .filled,
                        stretch: true,
                        action: closeAction)
                        .padding(.horizontal, 16)
                        .padding(.bottom, 16)
                }

            case .signing, .locking, .proving, .broadcasting:
                ShieldedTransferStepList(currentPhase: coordinator.phase, steps: progressSteps)
                    .padding(.horizontal, 24)
                    .padding(.bottom, 24)

            case .success, .submittedUnconfirmed:
                EmptyView()
            }
        }
    }

    // MARK: - Success body

    private var successBody: some View {
        VStack(spacing: 16) {
            PaymentSuccessHeader(
                title: String(localized: "Sent", comment: "Send › success: title after the payment was sent. Past participle."),
                amountDuffs: dashDuffs,
                fiatText: displayedFiatText)

            // Paid from Platform or Shielded, the payment is sent now and
            // lands a few minutes later: say so.
            if let contactRecipient {
                Text(String.localizedStringWithFormat(
                    String(
                        localized: "%@ will receive it in a few minutes, once the network processes the payment.",
                        comment: "Send › paying a DashPay contact: note on the success screen after a payment from the Platform or Shielded balance. %@ is the contact's display name."),
                    contactRecipient.displayName))
                    .font(.callout)
                    .foregroundColor(.dash.secondaryText)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
            }

            Spacer(minLength: 12)

            DashButton(
                text: String(localized: "Done", comment: "Send › Confirm sheet: button on the success screen that closes the sheet after the payment was sent."),
                style: .filled,
                stretch: true,
                action: onCompleted)
                .padding(.horizontal, 16)
                .padding(.bottom, 16)
        }
    }

    // MARK: - Pieces

    private var summaryCard: some View {
        VStack(spacing: 0) {
            summaryRow(
                label: String(localized: "From", comment: "Send › Confirm sheet: row label before the balance the payment is paid from, a preposition."),
                value: fromLabel)
            divider
            HStack {
                Text(String(localized: "To", comment: "Send › Confirm sheet: row label before the recipient's address, a preposition."))
                    .font(.system(size: 14))
                    .foregroundColor(.dash.secondaryText)
                Spacer()
                if let contactRecipient {
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(contactRecipient.displayName)
                            .font(.footnote)
                            .foregroundColor(.dash.primaryText)
                            .lineLimit(1)
                        if let detail = contactRecipient.distinguishingDetail {
                            Text(detail)
                                .font(.caption)
                                .foregroundColor(.dash.secondaryText)
                                .lineLimit(1)
                        }
                    }
                } else {
                    Text(truncateMiddle(destinationAddress))
                        .font(.system(.footnote, design: .monospaced))
                        .foregroundColor(.dash.primaryText)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 14)
            divider
            summaryRow(
                label: String(localized: "Network fee", comment: "Send › Confirm sheet: row label of the fee paid to the Dash network for this transaction."),
                value: networkFeeString)
            if let breakdown = coreShieldedDrain?.feeBreakdownText {
                Text(breakdown)
                    .font(.footnote)
                    .foregroundColor(.dash.secondaryText)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14)
                    .padding(.bottom, 10)
            }
            divider
            summaryRow(
                label: String(localized: "Total", comment: "Send › Confirm sheet: row label of the total, the amount plus the network fee."),
                value: totalString)
        }
        .background(Color.dash.secondaryBackground)
        .cornerRadius(12)
    }

    private var fromLabel: String {
        switch route {
        case .platformToPlatform, .platformToCore, .platformToShielded:
            return String(localized: "Platform balance",
                comment: "Send › Confirm sheet: name of the balance the payment is paid from, the Dash Platform balance (Platform credits).")
        case .shieldedToCore, .shieldedToPlatform, .shieldedToShielded:
            return String(localized: "Shielded balance", comment: "Send › Confirm sheet: name of the balance the payment is paid from, the private (shielded) balance.")
        case .coreToCore, .coreToShielded:
            return String(localized: "Core balance", comment: "The transparent (Core) balance of the Dash Wallet")
        }
    }

    private func summaryRow(label: String, value: String) -> some View {
        HStack {
            Text(label)
                .font(.system(size: 14))
                .foregroundColor(.dash.secondaryText)
            Spacer()
            Text(value)
                .font(.system(size: 15, weight: .semibold))
                .foregroundColor(.dash.primaryText)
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

    // MARK: - Network fee estimate

    /// Platform credits per DASH (1e11).
    private static let creditsPerDash: Decimal = 100_000_000_000

    /// Flat fee estimate (credits) for the active route — same estimators as
    /// the internal transfer's confirm sheet. `nil` → the row shows "—".
    private var networkFeeCredits: UInt64? {
        if let drain = coreShieldedDrain { return drain.totalFeeCredits }
        // A Shielded contact payment states the fee the amount step priced,
        // plus the Core fee: both are part of what it costs the sender.
        if contactRecipient != nil, route == .shieldedToCore {
            return contactNetworkFeeCredits.map { $0 + contactCoreFeeCredits }
        }
        return routeFeeCredits
    }

    private var routeFeeCredits: UInt64? {
        switch route {
        case .coreToShielded:
            // The pool fee, rounded UP to a whole duff as the lock charges it,
            // plus the lock's Core miner fee, so Amount + Network fee equals
            // Total exactly.
            guard let poolFeeDuffs = CoreToShieldedAmountPolicy.currentPoolFeeDuffs,
                  let minerFeeDuffs = coreLockMinerFeeDuffs else { return nil }
            let fee = poolFeeDuffs.addingReportingOverflow(minerFeeDuffs)
            let credits = fee.partialValue.multipliedReportingOverflow(by: 1000)
            return fee.overflow || credits.overflow ? nil : credits.partialValue
        case .platformToPlatform:
            // Credit transfer: the metered transition fee. The executor
            // states ~0.001 DASH as the conservative max.
            return 100_000_000
        case .platformToCore:
            return withdrawalFeeCredits
        case .platformToShielded:
            // The Type 15 shield is an output-only bundle padded to exactly
            // 2 actions, charged the flat base fee — same number the Rust
            // side reserves on input 0.
            return try? SwiftDashSDKHost.shared.manager?.estimateShieldedFee(kind: .transfer, numActions: 2)
        case .shieldedToCore:
            // The shielded withdrawal fee and the Core fee.
            return InternalTransferViewModel.shieldedWithdrawalFeeCredits(numActions: 2)
        case .shieldedToPlatform:
            return try? SwiftDashSDKHost.shared.manager?.estimateShieldedFee(kind: .unshield, numActions: 2)
        case .shieldedToShielded:
            return try? SwiftDashSDKHost.shared.manager?.estimateShieldedFee(kind: .transfer, numActions: 2)
        case .coreToCore:
            // Never presented here — the L1 processor shows the real fee.
            return nil
        }
    }

    private var networkFeeString: String {
        guard let credits = networkFeeCredits else { return "—" }
        let dash = Decimal(credits) / Self.creditsPerDash
        return "~ " + CurrencyExchanger.shared.fiatAmountString(for: dash)
    }

    /// What actually leaves the source balance. Core→Shielded charges the
    /// pool fee on top of the amount (the executed lock value), and Platform
    /// → Core pays the transition fee the SDK reported on top; every other
    /// route's total is the amount itself. "—" when the fee estimate is
    /// unavailable — `canContinue` fails closed before that can be confirmed,
    /// but the row must never show the un-inflated number.
    private var totalString: String {
        if let drain = coreShieldedDrain {
            // The whole candidate balance leaves the wallet; nothing comes
            // back as change. The SDK settles the exact figure at confirm.
            guard let total = Int64(exactly: drain.candidateBalanceDuffs) else { return "—" }
            return "≈ " + total.formattedDashAmount
        }
        // A contact paid from Shielded loses the amount plus the withdrawal
        // fee from that balance; the fee is an estimate.
        if contactRecipient != nil, route == .shieldedToCore {
            guard let amountDuffs = UInt64(exactly: dashDuffs),
                  let feeCredits = networkFeeCredits,
                  let totalDuffs = Self.withdrawalDebitDuffs(amountDuffs: amountDuffs, feeCredits: feeCredits),
                  let signedTotal = Int64(exactly: totalDuffs)
            else { return "—" }
            return "~ " + signedTotal.formattedDashAmount
        }
        if route == .platformToCore {
            // The transition fee the SDK reported is paid on top of the
            // amount, from the same Platform balance.
            guard let amountDuffs = UInt64(exactly: dashDuffs),
                  let feeCredits = withdrawalFeeCredits,
                  let total = PlatformWithdrawalAmountPolicy.totalDuffs(
                      amountDuffs: amountDuffs, feeCredits: feeCredits),
                  let signedTotal = Int64(exactly: total)
            else { return "—" }
            return signedTotal.formattedDashAmount
        }
        guard route == .coreToShielded else {
            return dashDuffs.formattedDashAmount
        }
        guard let lockDuffs = coreLockDuffs, let minerFeeDuffs = coreLockMinerFeeDuffs else { return "—" }
        let total = lockDuffs.addingReportingOverflow(minerFeeDuffs)
        guard !total.overflow, let signedTotal = Int64(exactly: total.partialValue) else { return "—" }
        return signedTotal.formattedDashAmount
    }

    /// Core → Shielded: the asset-lock value, the amount plus the pool fee.
    private var coreLockDuffs: UInt64? {
        guard route == .coreToShielded, !isCoreDrain,
              let amountDuffs = UInt64(exactly: dashDuffs),
              let poolFeeCredits = CoreToShieldedAmountPolicy.poolFeeCredits
        else { return nil }
        return CoreToShieldedAmountPolicy.lockValueDuffs(forAmountDuffs: amountDuffs, poolFeeCredits: poolFeeCredits)
    }

    /// The lock's Core miner fee: shown in the fee rows and passed to the SDK
    /// as the lock's fee ceiling. The fee quoted at Continue, or the higher
    /// one the SDK reported on a refusal, which the sheet shows with it.
    private var coreLockMinerFeeDuffs: UInt64? {
        guard route == .coreToShielded, !isCoreDrain else { return nil }
        return coordinator.raisedAssetLockFeeDuffs ?? raisedLockMinerFeeDuffs ?? confirmedLockMinerFeeDuffs
    }

    /// What a withdrawal takes from its funding balance: the amount plus the
    /// fee, rounded up to a whole duff. Nil on overflow.
    nonisolated static func withdrawalDebitDuffs(amountDuffs: UInt64, feeCredits: UInt64) -> UInt64? {
        let feeDuffs = feeCredits / 1000 + (feeCredits % 1000 == 0 ? 0 : 1)
        let (total, overflow) = amountDuffs.addingReportingOverflow(feeDuffs)
        return overflow ? nil : total
    }

    // MARK: - Info card

    private var infoCard: some View {
        HStack(alignment: .top, spacing: 12) {
            ZStack {
                Circle()
                    .fill(Color.dash.blue)
                    .frame(width: 30, height: 30)
                Image(systemName: infoIcon)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(Color.dash.whiteText)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(infoTitle)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(.dash.primaryText)
                Text(infoBody)
                    .font(.system(size: 13))
                    .foregroundColor(.dash.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer()
        }
        .padding(14)
        .background(Color.dash.secondaryBackground)
        .cornerRadius(12)
    }

    private var infoIcon: String {
        switch route {
        case .platformToCore, .shieldedToCore: return "clock.fill"
        default: return "exclamationmark.shield.fill"
        }
    }

    private var infoTitle: String {
        if isCoreDrain {
            return String(localized: "Sends all eligible Core funds", comment: "Send confirm sheet: Core drain")
        }
        switch route {
        case .platformToCore, .shieldedToCore:
            return String(localized: "Processing time", comment: "Send › Confirm sheet: title of the info box saying how long the withdrawal takes to arrive.")
        default:
            return String(localized: "Double-check the address", comment: "Send › Confirm sheet: title of the info box asking the user to check the recipient's address once more.")
        }
    }

    private var infoBody: String {
        if isCoreDrain {
            return String(
                localized: "All eligible funds in your Core balance will be sent to this address when you confirm. Nothing is kept as change. The amount and fees are estimates. CoinJoin funds are excluded. Dash sent to a wrong address can't be recovered.",
                comment: "Send confirm sheet: Core drain")
        }
        // A contact is paid by name, so say who receives it and when, not
        // how the payment reaches their address.
        if let contactRecipient {
            return String.localizedStringWithFormat(
                String(
                    localized: "%@ receives it once the network processes the payment — this can take up to 10 minutes.",
                    comment: "Send › Confirm sheet: note when paying a DashPay contact from the Platform or Shielded balance. %@ is the contact's display name."),
                contactRecipient.displayName)
        }
        switch route {
        case .shieldedToCore:
            return String(
                localized: "The Dash arrives at the recipient's address after the network processes the withdrawal — this can take up to 10 minutes.",
                comment: "Send › Confirm sheet: text of the 'Processing time' info box when sending from the Shielded balance to a Core address.")
        case .platformToCore:
            return String(
                localized: "The Dash arrives at the recipient's address once the network processes the withdrawal.",
                comment: "Send › Confirm sheet: text of the 'Processing time' info box when sending from the Platform balance to a Core address.")
        default:
            return String(
                localized: "Dash sent to a wrong address can't be recovered. Make sure the address is exactly the one you intend to pay.",
                comment: "Send › Confirm sheet: text of the 'Double-check the address' info box.")
        }
    }

    // MARK: - Progress checklist

    private var progressSteps: [ShieldedTransferStepList.Step] {
        var steps: [ShieldedTransferStepList.Step] = [
            .init(label: String(localized: "Authorizing",
                comment: "Shielded transfer progress checklist: step label, the step where the user confirms with the PIN or biometrics."), phase: .signing)
        ]
        // The wallet drain is one opaque SDK call that locks, proves and
        // broadcasts; the coordinator reports it as a single stage.
        if isCoreDrain {
            steps.append(.init(label: String(localized: "Sending",
                comment: "Send › Confirm sheet: progress step while all Core funds are being sent, a status: sending in progress."), phase: .locking))
            return steps
        }
        // Only the asset-lock route has the on-chain locking stage.
        if route == .coreToShielded {
            steps.append(.init(label: String(localized: "Locking funds",
                comment: "Shielded transfer progress checklist: step label, the coins are locked on the Core blockchain first."), phase: .locking))
        }
        // Only shielded legs build an Orchard proof.
        switch route {
        case .coreToShielded, .platformToShielded, .shieldedToCore, .shieldedToPlatform,
             .shieldedToShielded:
            steps.append(.init(label: String(localized: "Generating proof",
                comment: "Send › Confirm sheet: progress step while the wallet builds the cryptographic proof a private (shielded) transfer needs."), phase: .proving))
        case .platformToPlatform, .platformToCore, .coreToCore:
            break
        }
        steps.append(.init(label: String(localized: "Broadcasting",
            comment: "Send › Confirm sheet: progress step while the transaction is being sent to the Dash network, a status."), phase: .broadcasting))
        return steps
    }

    // MARK: - Actions

    private func confirm() {
        submit(lockMinerFeeDuffs: coreLockMinerFeeDuffs)
    }

    /// `lockMinerFeeDuffs`: the Core → Shielded lock's fee ceiling, the miner
    /// fee the sheet shows as this confirmation is made.
    private func submit(lockMinerFeeDuffs: UInt64?) {
        guard contactCanBePaid() else { return }
        Task {
            switch route {
            case .coreToShielded:
                guard let destinationRaw43 else {
                    coordinator.reset()
                    return
                }
                if let drain = coreShieldedDrain {
                    await coordinator.performWalletDrain(
                        drain, recipient: .external(raw43: destinationRaw43))
                    return
                }
                await coordinator.performAssetLock(
                    recipientAmountDuffs: UInt64(dashDuffs),
                    recipientRaw43: destinationRaw43,
                    maxFeeDuffs: lockMinerFeeDuffs)
            case .platformToPlatform:
                await coordinator.performPlatformSend(
                    destination: destinationAddress,
                    amountCredits: creditsAmount)
            case .platformToShielded:
                guard let destinationRaw43 else {
                    coordinator.reset()
                    return
                }
                await coordinator.performShield(
                    amountCredits: creditsAmount,
                    recipientRaw43: destinationRaw43)
            case .platformToCore:
                await coordinator.performPlatformWithdraw(
                    amountCredits: creditsAmount,
                    toCoreAddress: destinationAddress,
                    contactRecipient: contactRecipient,
                    contactNetworkFeeCredits: withdrawalFeeCredits)
            case .shieldedToCore:
                await coordinator.performWithdraw(
                    amountCredits: creditsAmount,
                    sweepAll: isFullShieldedSweep,
                    toCoreAddress: destinationAddress,
                    contactRecipient: contactRecipient,
                    contactNetworkFeeCredits: contactNetworkFeeCredits)
            case .shieldedToPlatform:
                await coordinator.performUnshield(
                    amountCredits: creditsAmount,
                    sweepAll: isFullShieldedSweep,
                    toPlatformAddress: destinationAddress)
            case .shieldedToShielded:
                guard let destinationRaw43 else {
                    coordinator.reset()
                    return
                }
                await coordinator.performShieldedTransfer(
                    amountCredits: creditsAmount,
                    sweepAll: isFullShieldedSweep,
                    recipientRaw43: destinationRaw43)
            case .coreToCore:
                // Unreachable: the screen routes Core → Core through the L1
                // payment processor and never presents this sheet.
                break
            }
        }
    }

    /// After a failure that may have sent, the sheet says so instead of the
    /// failure's own text, also next to a Try again that resumes the
    /// payment's own lock.
    nonisolated static func failureText(_ message: String, sentNothing: Bool) -> String {
        PossibleSendText.failure(message, sentNothing: sentNothing)
    }

    /// A retry either resumes this send's recorded lock or sends afresh. A
    /// fresh send is offered only when the payment may be sent again
    /// (`lastFailureMaySendAgain`): after any other failure it could pay twice.
    private var canTryAgain: Bool {
        retriesRecordedLock || coordinator.lastFailureMaySendAgain
    }

    private var retriesRecordedLock: Bool {
        route == .coreToShielded && !isCoreDrain
            && coordinator.lastAssetLockOutPoint != nil && destinationRaw43 != nil
    }

    private func tryAgain() {
        // If the just-failed Core → Shielded attempt already committed its
        // asset lock, RESUME that exact outpoint with the same recipient
        // instead of building a second lock (which strands the first) —
        // mirrors the internal transfer's retry. A drain that reached a lock
        // ends in `.submittedUnconfirmed`, never here; a failed one left no
        // marker, so it confirms afresh under a new operation.
        if retriesRecordedLock, let destinationRaw43 {
            Task {
                await coordinator.retryLastAssetLock(recipientRaw43: destinationRaw43)
            }
            return
        }
        // A lock refused over its fee ceiling retries with the fee the sheet
        // shows now, the one the SDK reported.
        let lockMinerFeeDuffs = coreLockMinerFeeDuffs
        if let raised = coordinator.raisedAssetLockFeeDuffs { raisedLockMinerFeeDuffs = raised }
        coordinator.reset()
        submit(lockMinerFeeDuffs: lockMinerFeeDuffs)
    }

    /// Continues the recorded lock to the same recipient. Never starts a
    /// fresh payment: without a recorded lock it does nothing.
    private func resumeUnconfirmedLock() {
        guard canResumeUnconfirmedLock, let destinationRaw43 else { return }
        Task {
            await coordinator.retryLastAssetLock(recipientRaw43: destinationRaw43)
        }
    }
}


/// Shared explanation for the restored-wallet initial-sync gate.
struct SyncGateNote: View {
    var paysContact = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "clock.arrow.circlepath")
                .font(.system(size: 13))
                .foregroundColor(.orange)
            Text(paysContact
                ? WalletSendService.contactPaymentRestoreSyncMessage
                : String(
                    localized: "Your restored wallet is completing its initial sync. Sending from your Core balance will be available once it finishes.",
                    comment: "Core send blocked during a restored wallet's initial sync"))
                .font(.caption)
                .foregroundColor(.dash.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(Color.orange.opacity(0.08))
        .cornerRadius(10)
    }
}

#Preview("Confirm: Platform to Core") {
    SendConfirmSheet(
        route: .platformToCore,
        destinationAddress: "XpESxaUmonkq8RaLLp46Brx2K39ggQe226",
        destinationRaw43: nil,
        dashDuffs: 150_000_000,
        creditsAmount: 150_000_000_000,
        fiatText: "$45.00",
        withdrawalFeeCredits: 28_600_000,
        onCancel: {},
        onCompleted: {})
}

#Preview("Confirm: Shielded to Core, Max") {
    SendConfirmSheet(
        route: .shieldedToCore,
        destinationAddress: "XpESxaUmonkq8RaLLp46Brx2K39ggQe226",
        destinationRaw43: nil,
        dashDuffs: 2_099_972_640,
        creditsAmount: 2_099_972_640_000,
        fiatText: "$629.99",
        isFullShieldedSweep: true,
        onCancel: {},
        onCompleted: {})
}
