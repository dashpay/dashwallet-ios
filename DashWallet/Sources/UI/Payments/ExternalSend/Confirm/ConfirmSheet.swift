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

/// SCR-06 Confirm and SCR-08 Sending. Draws the ViewModel's state for a send the flow already prepared; Cancel and the
/// close button both call `cancel()`. While Send's checks run and while sending, Cancel and the close button are
/// hidden and the sheet's swipe-down is locked.
struct ConfirmSheet: View {
    @ObservedObject var viewModel: ConfirmViewModel

    var body: some View {
        DashUIKit.BottomSheet.selfSizing(
            title: String(localized: "Confirm", comment: "Send › Confirm sheet: sheet title, a verb: check and confirm the payment before it is sent."),
            showBackButton: .constant(false),
            isDismissalEnabled: .constant(!viewModel.isDismissLocked),
            showsCloseButton: viewModel.isCancelVisible,
            onClose: viewModel.cancel,
            content: { CappedSheetBody { sheetBody } })
    }

    private var sheetBody: some View {
        VStack(spacing: 16) {
            amount
            card
            warningRows
            buttons
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 20)
    }

    // MARK: - Amount, then the card: From, To, fee, total

    private var amount: some View {
        VStack(spacing: 4) {
            HStack(spacing: 4) {
                // A Max's sweep rounded to duffs is an estimate of what the plan sends.
                if viewModel.isAmountEstimate {
                    Text(verbatim: "~")
                        .font(.system(size: 34, weight: .bold))
                        .foregroundStyle(Color.dash.primaryText)
                }
                // A contact payment's plan amount, every credit (MO-1240 AC-1).
                if let figure = viewModel.exactAmountFigure {
                    ExactDashAmount(figure: figure, fontSize: 34)
                        .minimumScaleFactor(0.5) // one line: a long amount shrinks rather than losing its last credits
                } else {
                    // Every duff of the amount approved, not DashUIKit's default five digits.
                    DashUIKit.DashAmount(amount: viewModel.amountDuffs, fontSize: 34, weight: .bold, sign: .none,
                                         maximumFractionDigits: 8)
                        .minimumScaleFactor(0.5) // one line: a long amount shrinks rather than losing its last duffs
                }
            }
            if let fiat = viewModel.amountFiatText {
                Text(fiat)
                    .dashFont(.subhead)
                    .foregroundStyle(Color.dash.secondaryText)
            }
        }
        .accessibilityElement(children: .combine)
        .modifier(EstimatedAmountLabel(label: viewModel.amountAccessibilityLabel))
    }

    private var card: some View {
        VStack(spacing: 0) {
            DashUIKit.List1View(label: String(localized: "From", comment: "Send › Confirm sheet: label of the row with the balance the payment comes from. Preposition."),
                                value: viewModel.fromText)
            recipientRow
            DashUIKit.List1View(label: String(localized: "Network fee", comment: "Send › Confirm sheet: label of the row with the fee paid to the network for this payment."),
                                value: viewModel.feeRowText)
                .accessibilityElement(children: .combine)
                .accessibilityValue(viewModel.feeAccessibilityValue)
            DashUIKit.List1View(label: String(localized: "Total", comment: "Send › Confirm sheet: row label of the total, the amount plus the network fee. Noun."),
                                value: viewModel.totalRowText)
                .accessibilityElement(children: .combine)
                .accessibilityValue(viewModel.totalAccessibilityValue)
            if let stays = viewModel.staysRow, let value = viewModel.staysValueText {
                DashUIKit.List1View(label: stays.title, value: value)
                    .accessibilityElement(children: .combine)
            }
        }
        .modifier(DashUIKit.MenuViewModifier())
        .accessibilityElement(children: .contain)
    }

    /// A tap shows the whole recipient, wrapped, and another shortens it again.
    private var recipientRow: some View {
        Button(action: viewModel.toggleRecipient) {
            DashUIKit.List1View(label: String(localized: "To", comment: "Send › Confirm sheet: label of the row with the recipient. Preposition, where the money goes."), value: viewModel.toText)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(viewModel.isRecipientExpandable ? .isButton : [])
        .accessibilityLabel(String(localized: "To", comment: "Send › Confirm sheet: VoiceOver label of the recipient row, which expands to the full address. Preposition, where the money goes."))
        .accessibilityValue(viewModel.toAccessibilityValue)
        .accessibilityHint(viewModel.isRecipientExpandable
            ? String(localized: "Shows or shortens the whole recipient", comment: "External send: the To row's hint")
            : "")
        .accessibilityIdentifier("send_confirm_to")
    }

    // MARK: - Warnings

    @ViewBuilder private var warningRows: some View {
        ForEach(viewModel.warningItems) { warning in
            DashUIKit.SystemMessageView(
                title: warning.title,
                subtitle: warning.subtitle,
                icon: Self.icon(of: warning.style),
                backgroundColor: warning.style == .caution ? Color.dash.orangeAlpha10 : Color.dash.blueAlpha5)
        }
        if let buttonTitle = viewModel.cautionButtonTitle {
            DashUIKit.DashButton(
                text: buttonTitle,
                leadingIcon: viewModel.isCautionAcknowledged ? .system("checkmark") : nil,
                isEnabled: !viewModel.isCautionAcknowledged,
                fillsWidth: true,
                size: .medium,
                style: .tintedGray,
                action: viewModel.acknowledgeCaution)
                .accessibilityValue(viewModel.isCautionAcknowledged
                    ? String(localized: "Checked", comment: "Pay contact: the changed-address caution was acknowledged")
                    : "")
                .accessibilityIdentifier("send_confirm_address_checked")
        }
    }

    private static func icon(of style: ConfirmViewModel.Warning.Style) -> DashUIKit.DashIconSource {
        switch style {
        case .info: return DashIcon.SystemMessage.infoRectSmall.source
        case .delay: return DashIcon.SystemMessage.timerSmall.source
        case .publicExposure: return DashIcon.SystemMessage.public.source
        case .caution: return DashIcon.SystemMessage.warningTriangle.source
        }
    }

    // MARK: - Cancel and Confirm, or Sending

    @ViewBuilder private var buttons: some View {
        if viewModel.isCancelVisible {
            HStack(spacing: 8) {
                DashUIKit.DashButton(
                    text: String(localized: "Cancel", comment: "Send › Confirm sheet: button, a verb: cancel and close the sheet without sending."),
                    fillsWidth: true,
                    size: .large,
                    style: .tintedGray,
                    action: viewModel.cancel)
                    .accessibilityIdentifier("send_confirm_cancel")
                DashUIKit.DashButton(
                    text: String(localized: "Confirm", comment: "Send › Confirm sheet: button, a verb: confirm and send the payment."),
                    isEnabled: viewModel.isConfirmEnabled,
                    fillsWidth: true,
                    size: .large,
                    style: .filledBlue,
                    action: { Task { await viewModel.confirm() } })
                    .accessibilityIdentifier("send_confirm_button")
            }
        } else if viewModel.isChecking {
            // Send's checks run before its prompt: no Cancel, nothing else to tap.
            DashUIKit.DashButton(
                text: String(localized: "Confirm", comment: "Send › Confirm sheet: button, a verb: confirm and send the payment."),
                isLoading: true,
                fillsWidth: true,
                size: .large,
                style: .filledBlue)
                // The busy button shows only a spinner; VoiceOver still names it.
                .accessibilityLabel(String(localized: "Confirm", comment: "Send › Confirm sheet: VoiceOver label of the confirm button, a verb: confirm and send the payment."))
                .accessibilityIdentifier("send_confirm_checking")
        } else {
            VStack(spacing: 8) {
                if viewModel.isWaitingForNetwork {
                    DashUIKit.SystemMessageView(
                        title: String(localized: "Waiting for the network", comment: "Send › Confirm sheet: title shown after the payment was sent while the network has not confirmed it yet. Status."),
                        subtitle: String(
                            localized: "Confirming this send can take a few minutes. You can close this screen. Don't send it again.",
                            comment: "Send › Confirm sheet: message under 'Waiting for the network': confirmation can take a few minutes, the screen can be closed, and the payment must not be sent again."),
                        icon: DashIcon.SystemMessage.timerSmall.source,
                        backgroundColor: Color.dash.blueAlpha5)
                        .padding(.bottom, 8)
                }
                DashUIKit.DashButton(
                    text: String(localized: "Sending…", comment: "Send › Confirm sheet: label of the disabled confirm button while the payment is being sent. Present participle."),
                    isLoading: true,
                    fillsWidth: true,
                    size: .large,
                    style: .filledBlue)
                    .accessibilityLabel(String(localized: "Sending…", comment: "Send › Confirm sheet: VoiceOver label of the confirm button while the payment is being sent. Present participle."))
                if viewModel.isWaitingForNetwork {
                    DashUIKit.DashButton(
                        text: String(localized: "Close", comment: "Send › Confirm sheet: button, a verb: closes the sheet while the payment is still being confirmed by the network."),
                        fillsWidth: true,
                        size: .large,
                        style: .tintedGray,
                        action: viewModel.closeWhileWaitingForNetwork)
                        .accessibilityIdentifier("send_confirm_close_while_sending")
                }
            }
        }
    }
}


/// A self-sizing sheet's body: its own height up to what the sheet shows below its header, scrolling past that.
/// `BottomSheet.selfSizing` measures its content at an unconstrained height, so a `ViewThatFits` there always takes
/// the unscrolled body and pushes the buttons out of the sheet; this bounds the body instead.
///
/// The bound starts at DashUIKit's cap. The system can give the sheet less (its own sheet limit below the status bar,
/// a form sheet on iPad, a short window), and the sheet's layout cannot tell, since it is measured unconstrained:
/// the body reads how far it reaches below the sheet's visible area and lowers its bound by that, so the end of its
/// scroll is the bottom of what the holder sees. A new content height starts again from DashUIKit's cap.
///
/// Only an overflow that lasts counts: the sheet first shows at a provisional height (`.medium` before DashUIKit has
/// measured the body) and grows to the body's height a moment later. Lowering the bound to that provisional height
/// would keep the sheet there, with the buttons below its edge.
struct CappedSheetBody<Content: View>: View {
    @ViewBuilder let content: Content
    @State private var contentHeight: CGFloat = 0
    @State private var fittedHeight: CGFloat?
    @State private var overflowCheck: Task<Void, Never>?
    @State private var settle = OverflowSettle()

    /// How long an overflow must last before the bound is lowered: longer than the sheet's growth to its measured
    /// height.
    static var overflowSettleDelay: Duration { .milliseconds(600) }

    var body: some View {
        let height = min(contentHeight, fittedHeight ?? Self.maxHeight)
        ScrollView {
            content.onGeometryChange(for: CGFloat.self) { $0.size.height } action: {
                contentHeight = $0
                fittedHeight = nil
            }
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(height: height)
        .background(SheetOverflowReader(onOverflow: { overflow in
            switch settle.report(overflow) {
            case .start:
                overflowCheck = Task { @MainActor in
                    try? await Task.sleep(for: Self.overflowSettleDelay)
                    guard !Task.isCancelled, let lasting = settle.fire() else { return }
                    fittedHeight = max(0, min(contentHeight, fittedHeight ?? Self.maxHeight) - lasting)
                }
            case .cancel:
                overflowCheck?.cancel()
                overflowCheck = nil
            case .keep:
                break
            }
        }, onGrow: {
            // More room (an iPad rotation, a wider Split View): start again from DashUIKit's cap.
            fittedHeight = nil
        }))
        .onDisappear {
            // A wait that cannot fire any more ends with it, so the sheet shown again starts a new one.
            overflowCheck?.cancel()
            overflowCheck = nil
            settle.reset()
        }
    }

    /// DashUIKit's cap (95% of the window, measured without the home-indicator inset), less what `BottomSheet` puts
    /// above the content.
    static var maxHeight: CGFloat {
        let windowHeight = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }?
            .keyWindow?.bounds.height
        return (windowHeight ?? UIScreen.main.bounds.height) * 0.95 - headerHeight
    }

    /// `BottomSheet`'s 18-point grabber row and its titled `NavigationBar`, at least 74 points; the bar's buttons are
    /// 44 points and its title one line, so it stays at 74 with any text size.
    static var headerHeight: CGFloat { 18 + 74 }
}

/// The overflow a `CappedSheetBody` waits on before it lowers its bound. A report of an overflow starts one wait, and
/// later reports while it waits only update the overflow it will apply, so reports that keep coming (every layout)
/// never postpone it; a report that the body fits ends the wait.
struct OverflowSettle: Equatable {
    enum Action: Equatable {
        /// Start waiting: no wait is running.
        case start
        /// A wait is running; it applies the latest overflow.
        case keep
        /// The body fits: end the wait.
        case cancel
    }

    private(set) var pendingOverflow: CGFloat?

    mutating func report(_ overflow: CGFloat) -> Action {
        guard overflow > 0.5 else {
            let wasWaiting = pendingOverflow != nil
            pendingOverflow = nil
            return wasWaiting ? .cancel : .keep
        }
        defer { pendingOverflow = overflow }
        return pendingOverflow == nil ? .start : .keep
    }

    /// Ends a wait that will not fire (the body left the screen).
    mutating func reset() {
        pendingOverflow = nil
    }

    /// The overflow to apply when the wait ends, which also ends it; nil when the body came to fit meanwhile.
    mutating func fire() -> CGFloat? {
        defer { pendingOverflow = nil }
        return pendingOverflow
    }
}

/// Reports how far the view it backs reaches below the visible area of the sheet it is shown in: the presented
/// view's height less its bottom safe-area inset, in the presented view's own coordinates, so the presentation's
/// slide-in does not count. Reported on every layout of the view or of the sheet, zero or less when it fits.
private struct SheetOverflowReader: UIViewRepresentable {
    let onOverflow: (CGFloat) -> Void
    /// The sheet's visible area grew taller.
    let onGrow: () -> Void

    func makeUIView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.isUserInteractionEnabled = false
        view.onOverflow = onOverflow
        view.onGrow = onGrow
        return view
    }

    func updateUIView(_ view: ProbeView, context: Context) {
        view.onOverflow = onOverflow
        view.onGrow = onGrow
        view.setNeedsLayout()
    }

    final class ProbeView: UIView {
        var onOverflow: ((CGFloat) -> Void)?
        var onGrow: (() -> Void)?
        private var sheetHeight: CGFloat?
        private var sheetBoundsObservation: NSKeyValueObservation?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            sheetBoundsObservation = presentedView.map { sheet in
                sheet.observe(\.bounds) { [weak self] _, _ in
                    DispatchQueue.main.async { self?.report() }
                }
            }
            report()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            report()
        }

        private func report() {
            guard let sheet = presentedView else { return }
            // Growth is read from the sheet's own height: its bottom inset changes while it slides or is dragged.
            if let sheetHeight, sheet.bounds.height > sheetHeight + 0.5 {
                DispatchQueue.main.async { [onGrow] in onGrow?() }
            }
            sheetHeight = sheet.bounds.height
            let visible = sheet.bounds.height - sheet.safeAreaInsets.bottom
            let bottom = convert(bounds, to: sheet).maxY
            let overflow = bottom - visible
            // Reported when it is gone too, so a pending check for an overflow the sheet's growth ended is dropped.
            DispatchQueue.main.async { [onOverflow] in onOverflow?(overflow) }
        }

        /// The root view of the presented view controller this view is shown in (not a child controller's, which
        /// reports its parent's presenter as its own).
        private var presentedView: UIView? {
            var responder: UIResponder? = self
            while let current = responder {
                if let controller = current as? UIViewController, controller.parent == nil,
                   controller.presentingViewController != nil {
                    return controller.view
                }
                responder = current.next
            }
            return nil
        }
    }
}

#if DEBUG

private let previewAddress = "XyZ8kFqW3nR5tHmB2vJcL7pQaS4dEuG9wN"
private let previewIdentityID = "7Zp3MqIdentityIDxxxxxxxxxxxxxxxxxxxxxxoVyBn"
private let previewShielded =
    "tdash1z4qkl8m3v9x2c7r5n0w6y8t3p1f4g7h2j5k8l0q3w6e9r2t5y8u1i4o7p0a3s6d9f2g5h8j1k4l7z0x3c6v9b2n5m8q1w4e7r0t3y6u9"

@MainActor
private final class PreviewExecutor: ExternalSendExecuting {
    func prepare(route: SendRoute, destination: Destination, amount: UInt64,
                 isMax: Bool, sweepCredits: UInt64?,
                 destinationOwner: CreditSendDestinationOwner) async throws -> PreparedExternalSend {
        throw ExternalSendError.feeUnavailable
    }

    func authorize(_ prepared: PreparedExternalSend, promptOpens: @escaping @MainActor () -> Void) async
        -> ConfirmAuthorization { .authorized }
    func send(_ prepared: PreparedExternalSend) async -> SendOutcome { .sent }
    func discard(_ prepared: PreparedExternalSend) {}
}

private struct PreviewBalances: ExternalSendBalanceReading {
    func spendableBalance(of source: SendSource) async -> UInt64? { nil }
}

/// 1 DASH = 50 units of the local currency.
private struct PreviewConverter: SendAmountConverting {
    func fiat(forDuffs duffs: UInt64) -> Decimal? { Decimal(duffs) / 100_000_000 * 50 }
    func duffs(forFiat fiat: Decimal) -> UInt64? { nil }
    func fiatText(forDuffs duffs: UInt64) -> String? { "$\(fiat(forDuffs: duffs) ?? 0)" }
    func fiatText(forCredits credits: UInt64) -> String? { "$\(Decimal(credits) / 100_000_000_000 * 50)" }
}

private func previewWarning(_ id: Int, _ style: ConfirmViewModel.Warning.Style, _ title: String,
                            _ subtitle: String? = nil) -> ConfirmViewModel.Warning {
    ConfirmViewModel.Warning(id: id, style: style, title: title, subtitle: subtitle)
}

private let publicWarning = previewWarning(
    0, .publicExposure,
    "Sending from Shielded to an address that is not Shielded makes the amount and the destination public.")
private let notInstantWarning = previewWarning(
    0, .info, "When sending from Shielded balance, the transaction is not instant and takes some time")
private let publicToCoreWarning = previewWarning(
    1, .publicExposure, "When sending from Shielded balance to Core the amount and destination becomes public")
private let reserveWarning = previewWarning(0, .caution, SendAmountViewModel.reserveWarningText)
private let unusedPlatformFeeNote = previewWarning(
    0, .info, "Any unused part of the Platform fee goes to the identity.")

@MainActor
private func previewSheet(
    route: SendRoute = .coreToCore, destination: Destination? = nil, recipient: IdentityRecipient? = nil,
    amount: UInt64 = 150_000_000, state: ConfirmViewModel.State = .ready, fee: UInt64? = 1_000,
    warnings: [ConfirmViewModel.Warning] = [], expanded: Bool = false, waitingForNetwork: Bool = false,
    amountRounded: Bool = false, stays: IdentityShieldedStays? = nil, cautionAddress: String? = nil,
    caution: ConfirmWarning? = nil,
    contactPlan: PlannedShieldedSpend? = nil
) -> some View {
    let target = destination ?? Destination(type: .coreAddress, text: previewAddress)
    let vm = ConfirmViewModel(
        request: SendAmountRequest(route: route, destination: target, amount: amount, isMax: false,
                                   isOwnIdentityDestination: recipient?.isOwnCurrentIdentity == true),
        recipient: recipient, executor: PreviewExecutor(), balances: PreviewBalances(),
        converter: PreviewConverter())
    vm.setPreview(state: state, feeDuffs: fee, warnings: warnings, waitingForNetwork: waitingForNetwork,
                  amountRounded: amountRounded, stays: stays, cautionAddress: cautionAddress, caution: caution,
                  contactPlan: contactPlan)
    if expanded { vm.toggleRecipient() }
    return Color.dash.primaryBackground.ignoresSafeArea()
        .sheet(isPresented: .constant(true)) { ConfirmSheet(viewModel: vm) }
}

private let identityDestination = Destination(type: .identityID, text: previewIdentityID)

#Preview("Ready, exact fee") { previewSheet() }

#if DASHPAY
/// A contact payment (pay-contact-shielded SCR-07).
private func previewContactDestination(name: String? = "Alice Smith", username: String = "alice") -> Destination {
    let contact = ContactItem(
        contactIdentityId: Data(repeating: 0xC1, count: 32), relationship: .established, username: username,
        profileDisplayName: name, alias: nil, note: nil, isHidden: false, paymentChannelBroken: false,
        avatarURL: nil, publicMessage: nil, createdAt: Date(timeIntervalSince1970: 1_780_000_000),
        incomingCreatedAt: nil, outgoingCreatedAt: nil)
    guard let target = ContactTarget(contact: contact) else { return Destination(type: .coreAddress, text: "") }
    return Destination(contact: target)
}

private func previewPrivacyLine(_ name: String = "Alice Smith") -> ConfirmViewModel.Warning {
    previewWarning(0, .info, "\(name) won't see who sent the payment")
}

/// A contact payment's plan in credits that are not whole duffs: Confirm shows every credit (MO-1240 AC-1).
private func previewContactPlan(
    credits: UInt64 = 1_000_000_613, feeCredits: UInt64 = 114_140_787
) -> PlannedShieldedSpend {
    PlannedShieldedSpend(amountCredits: credits, recipientCredits: credits, feeCredits: feeCredits,
                         totalDebitedCredits: credits + feeCredits, digest: Data(repeating: 7, count: 32),
                         nullifiers: [])
}

#Preview("Contact") {
    previewSheet(route: .identityShieldedToContact, destination: previewContactDestination(), amount: 1_000_000,
                 fee: 114_141, warnings: [previewPrivacyLine()], contactPlan: previewContactPlan())
}

#Preview("Contact, no display name") {
    previewSheet(route: .identityShieldedToContact,
                 destination: previewContactDestination(name: nil, username: "ross11123"),
                 amount: 1_000_000, fee: 114_141, warnings: [previewPrivacyLine("ross11123")],
                 contactPlan: previewContactPlan())
}

#Preview("Contact, display name repeats the username") {
    previewSheet(route: .identityShieldedToContact,
                 destination: previewContactDestination(name: "Ross11123", username: "ross11123"),
                 amount: 1_000_000, fee: 114_141, warnings: [previewPrivacyLine("ross11123")],
                 contactPlan: previewContactPlan())
}

#Preview("Contact, long name and username") {
    previewSheet(route: .shieldedToContact,
                 destination: previewContactDestination(name: "Private Contact Test Second",
                                                        username: "privatecontacttest-2"),
                 amount: 1_000_000, fee: 114_141, warnings: [previewPrivacyLine()], contactPlan: previewContactPlan())
}

private let addressChangedLine = previewWarning(
    1, .caution, "Alice Smith's address changed since you last tried to pay them. "
        + "Check with them and check History before you send.")

/// AC-12: the To row shows the whole new address the caution asks to check, collapsed or not.
#Preview("Contact, address changed") {
    previewSheet(route: .shieldedToContact, destination: previewContactDestination(), amount: 1_000_000,
                 fee: 114_141, warnings: [previewPrivacyLine(), addressChangedLine], cautionAddress: previewShielded,
                 contactPlan: previewContactPlan())
}

#Preview("Contact, address changed, long name, large Dynamic Type") {
    let contact = previewContactDestination(name: "Private Contact Test Second", username: "privatecontacttest-2")
    return previewSheet(route: .shieldedToContact, destination: contact, amount: 1_000_000, fee: 114_141,
                        warnings: [previewPrivacyLine(), addressChangedLine], cautionAddress: previewShielded,
                        contactPlan: previewContactPlan())
        .dynamicTypeSize(.accessibility3)
}

private let newOwnerLine = previewWarning(
    1, .caution, "This username now belongs to a different person than the one you tried to pay before. "
        + "Check History before you send.")

#Preview("Username, another person, large Dynamic Type") {
    previewSheet(route: .shieldedToContact, destination: previewContactDestination(), amount: 1_000_000,
                 fee: 114_141, warnings: [previewPrivacyLine(), newOwnerLine], caution: .contactNewOwner,
                 contactPlan: previewContactPlan())
        .dynamicTypeSize(.accessibility3)
}

#Preview("Username, may have been paid") {
    previewSheet(route: .shieldedToContact, destination: previewContactDestination(), amount: 1_000_000,
                 fee: 114_141, warnings: [
                     previewPrivacyLine(),
                     previewWarning(1, .caution,
                                    // swiftlint:disable:next line_length
                                    "An earlier payment to this person may have gone through. Check History before you send.")
                 ], caution: .contactMayHaveBeenPaid, contactPlan: previewContactPlan())
}

#Preview("Contact, after Max, rest stays") {
    previewSheet(route: .shieldedToContact, destination: previewContactDestination(), amount: 40_000_000,
                 fee: 114_141, warnings: [previewPrivacyLine()], stays: .movable(12_345_000_613),
                 contactPlan: previewContactPlan(credits: 40_000_000_613))
}

#Preview("Contact, whole duffs") {
    previewSheet(route: .shieldedToContact, destination: previewContactDestination(), amount: 1_000_000,
                 fee: 114_141, warnings: [previewPrivacyLine()],
                 contactPlan: previewContactPlan(credits: 1_000_000_000, feeCredits: 114_141_000))
}

#Preview("Contact, after Max, unmovable rest") {
    previewSheet(route: .identityShieldedToContact, destination: previewContactDestination(), amount: 40_000_000,
                 fee: 114_141, warnings: [previewPrivacyLine()], stays: .unmovableRemainder(90_000_613),
                 contactPlan: previewContactPlan(credits: 40_000_000_613))
}
#endif

/// "~" before fee and total, "about" for VoiceOver, no note under the fee.
#Preview("Ready, estimated fee") { previewSheet(route: .platformToCore) }

#Preview("Ready, stacked warnings") {
    previewSheet(route: .shieldedToPlatform, destination: Destination(type: .platformAddress, text: previewAddress),
                 warnings: [
                     publicWarning,
                     previewWarning(1, .info, SendWarningText.doubleCheckTitle, SendWarningText.doubleCheckBody)
                 ])
}

/// From "Shielded balance", the two notices under the card, no Processing time.
#Preview("Shielded to Core") {
    previewSheet(route: .shieldedToCore, warnings: [notInstantWarning, publicToCoreWarning])
}

/// A Shielded Max whose sweep duffs round: "~" before the amount, fee and total; "about" for VoiceOver.
#Preview("Shielded Max, rounded to duffs") {
    previewSheet(route: .shieldedToPlatform, destination: Destination(type: .platformAddress, text: previewAddress),
                 amount: 6_082, fee: 7_001, amountRounded: true)
}

/// Send's checks before its prompt: Confirm busy, no Cancel, no close button, no swipe.
#Preview("Checking") { previewSheet(state: .checking) }

/// The PIN prompt is up: Confirm off, Cancel stays.
#Preview("Authorizing") { previewSheet(state: .authorizing) }

#Preview("Sending") { previewSheet(state: .sending) }

/// The lock's proof is late: the wait is explained and Close leaves the send running.
#Preview("Sending, waiting for the network") {
    previewSheet(route: .coreToShielded, state: .sending, waitingForNetwork: true)
}

#Preview("Sending, waiting for the network, large Dynamic Type") {
    previewSheet(route: .coreToShielded, state: .sending, waitingForNetwork: true)
        .dynamicTypeSize(.xxxLarge)
}

#Preview("Identity, reserve warning") {
    previewSheet(route: .identityToCore, warnings: [reserveWarning])
}

#Preview("Recipient, someone else's identity") {
    previewSheet(
        route: .platformToIdentity, destination: identityDestination,
        recipient: IdentityRecipient(id: previewIdentityID, username: "bob", isOwnCurrentIdentity: false))
}

#Preview("Recipient, own identity") {
    previewSheet(
        route: .coreToIdentity, destination: identityDestination,
        recipient: IdentityRecipient(id: previewIdentityID, username: "alice", isOwnCurrentIdentity: true),
        warnings: [unusedPlatformFeeNote, previewWarning(1, .info, "This tops up your own Identity credits.")])
}

/// Core -> Identity only: the lock carries Platform's minimum top-up fee, and what Platform does not charge reaches
/// the identity.
#Preview("Core to someone else's identity, unused Platform fee") {
    previewSheet(
        route: .coreToIdentity, destination: identityDestination,
        recipient: IdentityRecipient(id: previewIdentityID, username: "bob", isOwnCurrentIdentity: false),
        fee: 52_750, warnings: [unusedPlatformFeeNote])
}

#Preview("Recipient expanded") { previewSheet(expanded: true) }

#Preview("Payment request, recipient expanded") {
    previewSheet(destination: Destination(type: .coreAddress, text: previewAddress, label: "Merchant",
                                          paymentRequestURL: URL(string: "https://merchant.example/pay/1"),
                                          isVerifiedMerchant: true),
                 expanded: true)
}

#Preview("Identity, recipient expanded") {
    previewSheet(
        route: .platformToIdentity, destination: identityDestination,
        recipient: IdentityRecipient(id: previewIdentityID, username: "bob", isOwnCurrentIdentity: false),
        expanded: true)
}

#Preview("Shielded recipient expanded, large Dynamic Type") {
    previewSheet(route: .shieldedToShielded, destination: Destination(type: .shieldedAddress, text: previewShielded),
                 expanded: true)
        .dynamicTypeSize(.accessibility3)
}

#Preview("Shielded recipient collapsed, large Dynamic Type") {
    previewSheet(route: .shieldedToShielded, destination: Destination(type: .shieldedAddress, text: previewShielded))
        .dynamicTypeSize(.accessibility3)
}

#Preview("Long text, large Dynamic Type") {
    previewSheet(
        route: .shieldedToCore, amount: 123_456_789_012_345, fee: 12_345_678,
        warnings: [notInstantWarning, publicToCoreWarning]
    )
    .dynamicTypeSize(.accessibility3)
}

#endif

/// Reads an estimated amount as "about" for VoiceOver; an exact amount keeps its combined label.
private struct EstimatedAmountLabel: ViewModifier {
    let label: String?

    func body(content: Content) -> some View {
        if let label {
            content.accessibilityLabel(label)
        } else {
            content
        }
    }
}
