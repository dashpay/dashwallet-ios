//
//  AppConnectApproveSheet.swift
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
import SwiftUI

/// The approval of an App Connect v2 request: who asks, the funding limit
/// and expiry the user can change, and what the app will and will not be
/// able to do. The terms live in the view model; this view only shows them.
struct AppConnectApproveSheet: View {
    @ObservedObject var viewModel: ConnectionsViewModel
    let request: ConnectionRequest
    /// Presents the identity top-up; `nil` where this build cannot, and
    /// the sheet then offers none.
    let onTopUp: (() -> Void)?

    @State private var showsGranted = true
    @State private var showsWithheld = false
    @State private var termsSheet: TermsSheet?

    private enum TermsSheet: String, Identifiable {
        case funding, expiry, fundingInfo, spendableInfo
        var id: String { rawValue }
    }

    var body: some View {
        // No title in the bar: the intro block below names the request. The
        // close button denies and, for a request that came by link, asks
        // about returning to the app. A swipe-down denies too, through the
        // presenter's binding, but the sheet is gone by then, so nothing is
        // asked. Both are blocked while an approval is in flight.
        DashUIKit.BottomSheet(
            showBackButton: .constant(false),
            isDismissalEnabled: .constant(!viewModel.isApproving),
            showsCloseButton: viewModel.showsSheetCloseButton,
            isCloseButtonEnabled: !viewModel.isApproving,
            onClose: { viewModel.denyPendingRequest(asksToReturn: true) },
            background: Color.dash.secondaryBackground
        ) {
            VStack(spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        header
                        // One box for what to check before approving
                        // (`approvalCaution`). A re-login, which replaces the
                        // app's row and turns off keys an earlier sign-in holds
                        // on the same connection (`AppConnect.supersededKeyIds`),
                        // leads with that, then since when and that the wallet
                        // does not know the app; otherwise the wallet does not
                        // know the app (and where it returns), then a first
                        // connection.
                        if let caution = viewModel.approvalCaution {
                            SystemMessageView(
                                title: caution.title,
                                subtitle: caution.subtitle,
                                backgroundColor: Color.dash.yellowAlpha10)
                        }
                        detailsCard
                        // A plan of encryption keys only has no limit or expiry
                        // to set.
                        if viewModel.approvalHasTerms {
                            termsCard
                        }
                        if let granted = viewModel.approvalGrantedLines {
                            DashConnectCollapsibleCard(
                                title: String(localized: "See what \(request.resolvedAppLabel) will be able to do",
                                    comment: "DashConnect › approval and connection details sheets: title of a list of what the app can do. %@ = the app's name."),
                                isExpanded: $showsGranted) {
                                    ForEach(Array(granted.enumerated()), id: \.offset) {
                                        PermissionRow(icon: .custom("dashconnect.check.circle", maxHeight: 18), text: $0.element)
                                    }
                                }
                        }
                        DashConnectCollapsibleCard(
                            title: String(localized: "See what \(request.resolvedAppLabel) will NOT have access to",
                                comment: "DashConnect › approval and connection details sheets: title of a list of what the app cannot do. %@ = the app's name. NOT is stressed."),
                            isExpanded: $showsWithheld) {
                                ForEach(DashConnectPermissionText.withheld, id: \.self) {
                                    PermissionRow(icon: .custom("dashconnect.xmark.circle", maxHeight: 18), text: $0)
                                }
                                spendableRow
                            }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 20)
                }
                // Room under the content for the toast, so nothing stays under it.
                .contentMargins(
                    .bottom, approvalNote == nil ? 0 : 72,
                    for: .scrollContent)
                // Over the end of the scrolling content, above the buttons.
                // The refusal of another request can be closed; a note on
                // why Approve did not go stays until the user acts on it.
                .dashConnectErrorToast(
                    approvalNote,
                    onDismiss: viewModel.anotherRequestNote == nil ? nil : { viewModel.dismissAnotherRequestNote() })

                footer
            }
        }
        // Every terms sheet is as tall as what it shows. The info sheets
        // start at the tallest they may be, so the first measurement is of
        // all of it; the funding and expiry sheets switch between presets and
        // a keypad or a calendar, so their height follows in an animation.
        .sheet(item: $termsSheet) { sheet in
            switch sheet {
            case .funding:
                withAnotherRequestNote(FundingLimitSheet(viewModel: viewModel, onClose: { termsSheet = nil }))
                    .selfSizingSheet(
                        fallback: .greatestFiniteMagnitude, background: Color.dash.secondaryBackground,
                        animatesHeightChanges: true)
            case .expiry:
                withAnotherRequestNote(ExpirySheet(viewModel: viewModel, onClose: { termsSheet = nil }))
                    .selfSizingSheet(
                        fallback: .greatestFiniteMagnitude, background: Color.dash.secondaryBackground,
                        animatesHeightChanges: true)
            case .fundingInfo:
                withAnotherRequestNote(FundingLimitsInfoSheet(onClose: { termsSheet = nil }))
                    .selfSizingSheet(fallback: .greatestFiniteMagnitude, background: Color.dash.secondaryBackground)
                    .presentationDragIndicator(.visible)
            case .spendableInfo:
                withAnotherRequestNote(SpendableDashInfoSheet(onClose: { termsSheet = nil }))
                    .selfSizingSheet(fallback: .greatestFiniteMagnitude, background: Color.dash.secondaryBackground)
                    .presentationDragIndicator(.visible)
            }
        }
    }

    /// A request that came while a terms sheet is up is refused onto the
    /// approval under it; the sheet on top says so too, and keeps what the
    /// user was entering. The note goes first: the sheet's height is capped
    /// and its content is top-aligned, so with large text a note under the
    /// editor could fall below the sheet, where nothing scrolls to it.
    private func withAnotherRequestNote(_ content: some View) -> some View {
        VStack(spacing: 0) {
            DashConnectInlineErrorToast(
                message: viewModel.anotherRequestNote,
                onDismiss: { viewModel.dismissAnotherRequestNote() })
                // Its whole height, so the sheet grows to the full text
                // instead of cutting it to one line.
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 20)
                .padding(.top, viewModel.anotherRequestNote == nil ? 0 : 20)
            content
        }
    }

    // MARK: - Sections

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(request.approvalTitle)
                .dashFont(.title1)
                .foregroundColor(Color.dash.primaryText)
            if !request.appUrl.isEmpty {
                HStack(spacing: 10) {
                    Image(systemName: "globe")
                        .scaledSystemFont(size: 16, relativeTo: .callout)
                        .foregroundColor(Color.dash.blue)
                        .accessibilityHidden(true)
                    Text(request.appUrl)
                        .dashFont(.headline)
                        .foregroundColor(Color.dash.blue)
                }
            }
        }
    }

    private var detailsCard: some View {
        VStack(spacing: 2) {
            DashConnectDetailLine(title: String(localized: "App ID",
                comment: "DashConnect › approval and connection details sheets: label of the row with the app's ID on Dash Platform, a long code."), value: request.appContractId)
            DashConnectDetailLine(
                title: String(localized: "Requested", comment: "DashConnect approve sheet: when the app asked"),
                value: viewModel.approvalRequestAge ?? "")
            if let username = request.walletUsername {
                DashConnectDetailLine(title: String(localized: "Username",
                    comment: "Label of a row or field with a DashPay username, the user's name on Dash Platform. A noun."), value: username)
            }
            if let identityId = request.walletIdentityId {
                DashConnectDetailLine(
                    title: String(localized: "Identity",
                        comment: "DashConnect › approve app connection sheet: row title above the user's identity ID. Identity = the user's account on Dash Platform."),
                    value: DashConnectIdentifierFormatting.truncateMiddle(identityId))
            }
        }
        .padding(6)
        .background(Color.dash.gray300Alpha10)
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    /// The funding limit and the expiry with their Change buttons.
    private var termsCard: some View {
        VStack(alignment: .leading, spacing: 2) {
            termRow(
                title: String(localized: "Identity funding limit",
                    comment: "DashConnect › approval sheet: label of the most the app may spend from the identity's balance. Identity: the user's Dash Platform identity."),
                value: viewModel.approvalFundingText ?? "",
                showsInfo: true,
                changeLabel: String(
                    localized: "Change the identity funding limit",
                    comment: "DashConnect › approval sheet: VoiceOver label of the Change button next to the identity funding limit."),
                canChange: viewModel.canChangeFundingLimit,
                onChange: { termsSheet = .funding })
            termRow(
                title: String(localized: "Connection will expire",
                    comment: "DashConnect › approval sheet: label of the date the app's connection ends, and of the calendar that changes it."),
                value: viewModel.approvalExpiryText ?? "",
                showsInfo: false,
                changeLabel: String(localized: "Change when the connection expires",
                    comment: "DashConnect › approval sheet: VoiceOver label of the Change button next to the date the connection ends."),
                canChange: true,
                onChange: { termsSheet = .expiry })
        }
        .padding(6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(Color.dash.gray300Alpha20, lineWidth: 2))
    }

    private func termRow(
        title: String,
        value: String,
        showsInfo: Bool,
        changeLabel: String,
        canChange: Bool,
        onChange: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 20) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(title)
                        .dashFont(.footnote)
                        .foregroundColor(Color.dash.tertiaryText)
                    if showsInfo {
                        Button(action: { termsSheet = .fundingInfo }) {
                            InfoRoundIcon(size: 13, color: Color.dash.gray300Alpha90)
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                        }
                        .frame(width: 18, height: 18)
                        .accessibilityLabel(Text(String(
                            localized: "What are identity funding limits?",
                            comment: "DashConnect: title of the info sheet about identity funding limits, and VoiceOver label of the button that opens it.")))
                    }
                }
                Text(value)
                    .dashFont(.subhead)
                    .foregroundColor(Color.dash.primaryText)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if canChange {
                DashUIKit.DashButton(
                    text: String(localized: "Change",
                        comment: "DashConnect › approval sheet: small button, a verb, to change the limit or end date next to it. Not money given back. Keep it short."),
                    isEnabled: !viewModel.isApproving,
                    size: .small, style: .plainBlue, action: onChange)
                    .accessibilityLabel(Text(changeLabel))
            }
        }
        .padding(.leading, 14)
        .padding(.vertical, 8)
    }

    private var spendableRow: some View {
        HStack(alignment: .top, spacing: 6) {
            PermissionRow(
                icon: .custom("dashconnect.xmark.circle", maxHeight: 18),
                text: String(localized: "Your spendable Dash balance",
                    comment: "DashConnect › approval sheet: an item in the list of what the app will NOT have access to, with an info button."))
            Spacer(minLength: 0)
            Button(action: { termsSheet = .spendableInfo }) {
                InfoRoundIcon(size: 16, color: Color.dash.gray300Alpha90)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .frame(width: 20, height: 20)
            .accessibilityLabel(Text(String(localized: "What is spendable Dash?",
                comment: "DashConnect › approval sheet: title of the info sheet on spendable Dash, the home screen balance, and VoiceOver label of the button opening it.")))
        }
    }

    /// The refusal of another request first; the approval's own note is
    /// under it and shows again once it is closed.
    private var approvalNote: String? {
        viewModel.anotherRequestNote ?? viewModel.approveError ?? viewModel.approveDisabledReason
    }

    private var footer: some View {
        VStack(spacing: 10) {
            if viewModel.approveNeedsTopUp, let onTopUp {
                DashUIKit.DashButton(
                    text: String(localized: "Top up identity",
                        comment: "DashConnect › approval sheet: button, a verb, that adds funds to the identity's Platform balance when it is too low."),
                    fillsWidth: true, size: .large, style: .tintedBlue, action: onTopUp)
            }
            DashUIKit.DashButton(
                text: String(localized: "Approve", comment: "DashConnect › sign-in approval sheet: button, a verb, that accepts the app's sign-in request."),
                isEnabled: !viewModel.isApproving && !viewModel.approveNeedsTopUp && viewModel.termsAppliedPlan != nil,
                isLoading: viewModel.isApproving,
                fillsWidth: true, size: .large, style: .filledBlue,
                action: viewModel.approvePendingRequest)
            DashUIKit.DashButton(
                text: String(localized: "Deny", comment: "DashConnect › sign-in approval sheet: button, a verb, that refuses the app's sign-in request."),
                isEnabled: !viewModel.isApproving,
                fillsWidth: true, size: .large, style: .tintedGray,
                action: { viewModel.denyPendingRequest(asksToReturn: true) })
        }
        .padding(.horizontal, 20)
        .padding(.top, 12)
        .padding(.bottom, 20)
    }
}

/// The approve sheet's last step for a request already answered, when it
/// returns to an app the wallet does not know: whether to open that
/// address.
struct DashConnectReturnStep: View {
    /// Where the return leads, e.g. "yap.pr".
    let host: String
    /// Why a request that came meanwhile was not taken.
    var note: String?
    let onOpen: () -> Void
    let onStay: () -> Void

    var body: some View {
        // The close button stays in the wallet, as a swipe-down does
        // through the presenter's binding.
        DashUIKit.BottomSheet(
            showBackButton: .constant(false),
            onClose: onStay,
            background: Color.dash.secondaryBackground
        ) {
            VStack(spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(String(localized: "Return to \(host)?",
                            comment: "DashConnect › return step after a sign-in: title asking whether to go back to the app's website. %@ = a web address (e.g. yap.pr)."))
                            .dashFont(.title1)
                            .foregroundColor(Color.dash.primaryText)
                        Text(String(
                            localized: "This wallet does not know this app, so it cannot confirm where this address leads. Open it only if you started this on that website.",
                            comment: "DashConnect: asks before returning to an app the wallet does not know"))
                            .dashFont(.subhead)
                            .foregroundColor(Color.dash.secondaryText)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 20)
                }

                VStack(spacing: 10) {
                    DashConnectInlineErrorToast(message: note)
                    DashUIKit.DashButton(
                        text: String(
                            localized: "Return to \(host)",
                            comment: "DashConnect › Sign a request: button that opens the app or website the request came from. %@ = a website, e.g. yap.pr"),
                        fillsWidth: true, size: .large, style: .filledBlue, action: onOpen)
                    DashUIKit.DashButton(
                        text: String(
                            localized: "Stay in the wallet", comment: "DashConnect: do not return to an app the wallet does not know"),
                        fillsWidth: true, size: .large, style: .tintedGray, action: onStay)
                }
                .padding(.horizontal, 20)
                .padding(.top, 12)
                .padding(.bottom, 20)
            }
        }
    }
}

/// The funding limit for the whole connection: a preset, or an amount typed
/// on the keypad, up to the wallet's cap.
struct FundingLimitSheet: View {
    @ObservedObject var viewModel: ConnectionsViewModel
    let onClose: () -> Void

    @State private var isTyping = false
    @State private var typed = ""
    /// The typed amount's size, scaled with the user's text size.
    @ScaledMetric(relativeTo: .largeTitle) private var amountSize: CGFloat = 32

    var body: some View {
        BottomSheet(
            title: isTyping
                ? String(localized: "Funding limit",
                    comment: "DashConnect › approval sheet: title of the keypad sheet where the user types the most the app may spend from the identity's Platform balance.")
                : String(localized: "Identity funding limits",
                    comment: "DashConnect › approval sheet: title of the sheet with preset limits on how much the app may spend from the identity's Platform balance."),
            showBackButton: .constant(isTyping),
            onBackButtonPressed: { withAnimation(.smooth(duration: 0.3)) { isTyping = false } },
            showsCloseButton: viewModel.showsSheetCloseButton,
            onClose: onClose,
            fillsHeight: false,
            background: Color.dash.secondaryBackground
        ) {
            // One slot: during the cross-fade only the incoming view sets
            // the height the sheet animates to.
            ZStack(alignment: .top) {
                if isTyping { keypad.transition(.opacity) } else { presets.transition(.opacity) }
            }
        }
    }

    private var presets: some View {
        VStack(spacing: 10) {
            VStack(spacing: 2) {
                ForEach(viewModel.fundingPresets, id: \.credits) { preset in
                    RadioButtonRow(
                        title: PlatformCreditsFormatter.dashString(preset.credits),
                        isSelected: preset.isSelected,
                        action: {
                            if viewModel.setFundingLimit(preset.credits) { onClose() }
                        })
                }
            }
            .modifier(MenuViewModifier())
            // A limit that is none of the presets (the app's own ask, or a
            // typed amount) is this row's, selected with its amount.
            RadioButtonRow(
                title: String(localized: "Set limit", comment: "DashConnect › approval sheet › Identity funding limits: option, a verb, to type a limit of one's own."),
                trailingText: viewModel.customFundingLimitText,
                isSelected: viewModel.customFundingLimitText != nil,
                action: {
                    // Opens on the limit in effect when it is this row's.
                    typed = viewModel.customFundingLimitTyped ?? ""
                    withAnimation(.smooth(duration: 0.3)) { isTyping = true }
                })
                .modifier(MenuViewModifier())
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 20)
    }

    private var keypad: some View {
        let error = viewModel.fundingLimitError(forDash: typed)
        let credits = viewModel.credits(fromDash: typed)
        let color = error == nil ? Color.dash.primaryText : Color.dash.red
        return VStack(spacing: 0) {
            // The typed amount with the Dash sign over the keypad (Figma
            // "Custom funding limit"); what is wrong with it shows as a toast
            // under the amount.
            VStack(spacing: 4) {
                HStack(spacing: 4) {
                    Text(typed.isEmpty ? "0" : typed)
                        .font(.system(size: amountSize, weight: .medium))
                        .lineLimit(1)
                        .minimumScaleFactor(0.5)
                    DashIcon.Common.iconDashCurrency.image
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(width: 20, height: 20)
                }
                .foregroundColor(color)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text(String(localized: "\(typed.isEmpty ? "0" : typed) DASH",
                    comment: "DashConnect › Funding limit keypad: VoiceOver label of the typed amount. %@ = the number typed (e.g. 0.5). Keep DASH, the currency code.")))
                DashConnectInlineErrorToast(message: error)
            }
            .frame(maxWidth: .infinity, minHeight: 92, alignment: .top)
            .padding(.horizontal, 20)
            .padding(.top, 10)
            .padding(.bottom, 40)
            NumericKeyboardView(
                value: $typed,
                showDecimalSeparator: true,
                actionButtonText: String(localized: "Submit",
                    comment: "DashConnect › approval sheet: button, a verb, that confirms the typed funding limit or the picked end date."),
                actionEnabled: error == nil && (credits ?? 0) > 0,
                inProgress: false,
                actionHandler: {
                    if let credits, viewModel.setFundingLimit(credits) { onClose() }
                })
        }
    }
}

/// When every key of the connection expires: a preset, or a date up to the
/// wallet's cap.
struct ExpirySheet: View {
    @ObservedObject var viewModel: ConnectionsViewModel
    let onClose: () -> Void

    @State private var isPickingDate = false
    @State private var date = Date()
    /// Why the picked date was not taken.
    @State private var dateError: String?

    var body: some View {
        BottomSheet(
            title: isPickingDate
                ? String(localized: "Set date",
                    comment: "DashConnect › approval sheet › Connection expiration period: option, a verb, to pick an end date, and the title of the calendar it opens.")
                : String(localized: "Connection expiration period",
                    comment: "DashConnect › approval sheet: title of the sheet with options for how long the app's connection lasts (e.g. 30 days)."),
            showBackButton: .constant(isPickingDate),
            onBackButtonPressed: { withAnimation(.smooth(duration: 0.3)) { isPickingDate = false } },
            showsCloseButton: viewModel.showsSheetCloseButton,
            onClose: onClose,
            fillsHeight: false,
            background: Color.dash.secondaryBackground
        ) {
            ZStack(alignment: .top) {
                if isPickingDate { picker.transition(.opacity) } else { presets.transition(.opacity) }
            }
        }
    }

    private var presets: some View {
        VStack(spacing: 10) {
            VStack(spacing: 2) {
                ForEach(viewModel.expiryPresets, id: \.days) { preset in
                    RadioButtonRow(
                        title: String(localized: "\(preset.days) days",
                            comment: "DashConnect › approval sheet › Connection expiration period: option for how long the connection lasts. %lld = a number of days."),
                        isSelected: preset.isSelected,
                        action: {
                            // A preset already past at Platform's time is
                            // not taken: the picker stays for another choice.
                            if viewModel.setExpiry(days: preset.days) { onClose() }
                        })
                }
            }
            .modifier(MenuViewModifier())
            // An expiry that is none of the presets (the app's own ask, or a
            // picked date) is this row's, selected with its date.
            RadioButtonRow(
                title: String(localized: "Set date",
                    comment: "DashConnect › approval sheet › Connection expiration period: option, a verb, to pick an end date, and the title of the calendar it opens."),
                trailingText: viewModel.customExpiryText,
                isSelected: viewModel.customExpiryText != nil,
                action: {
                    // Opens on the expiry in effect, not on today.
                    date = viewModel.approvalExpiryDate ?? viewModel.expiryDateRange.lowerBound
                    dateError = nil
                    withAnimation(.smooth(duration: 0.3)) { isPickingDate = true }
                })
                .modifier(MenuViewModifier())
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 20)
    }

    private var picker: some View {
        VStack(spacing: 20) {
            DatePicker(
                String(localized: "Connection will expire",
                    comment: "DashConnect › approval sheet: label of the date the app's connection ends, and of the calendar that changes it."),
                selection: $date,
                in: viewModel.expiryDateRange,
                displayedComponents: .date)
                .datePickerStyle(.graphical)
            DashConnectInlineErrorToast(message: dateError)
            DashUIKit.DashButton(
                text: String(localized: "Submit", comment: "DashConnect › approval sheet: button, a verb, that confirms the typed funding limit or the picked end date."),
                fillsWidth: true, size: .large, style: .filledBlue,
                action: {
                    if viewModel.setExpiry(date: date) {
                        onClose()
                    } else {
                        dateError = String(
                            localized: "This date has passed or is too far away. Pick another one.",
                            comment: "DashConnect expiry date picker: the picked date was refused")
                    }
                })
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 20)
        .onChange(of: date) { _, _ in dateError = nil }
    }
}

/// What spendable Dash is: the wallet's own balance, which an app connection
/// never touches.
struct SpendableDashInfoSheet: View {
    let onClose: () -> Void

    /// The text's natural height: the scroll view takes no more than this,
    /// so the sheet sizes to its content (`selfSizingSheet`) and scrolls only
    /// when the text is taller than the sheet can be.
    @State private var textHeight: CGFloat = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(String(localized: "What is spendable Dash?",
                        comment: "DashConnect › approval sheet: title of the info sheet on spendable Dash, the home screen balance, and VoiceOver label of the button opening it."))
                        .dashFont(.title2)
                        .foregroundColor(Color.dash.primaryText)
                    Text(String(
                        localized: "This is the Dash on your wallet's home screen – the balance you can send to anyone.",
                        comment: "DashConnect: what spendable Dash is"))
                        .dashFont(.subhead)
                        .foregroundColor(Color.dash.primaryText)
                    Text(String(
                        localized: "It's separate from your identity's balance, which only pays for network actions.",
                        comment: "DashConnect: what spendable Dash is"))
                        .dashFont(.subhead)
                        .foregroundColor(Color.dash.primaryText)
                        .padding(.top, 14)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 40)
                .padding(.top, 40)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { textHeight = $0 }
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(maxHeight: textHeight)

            DashUIKit.DashButton(
                text: String(localized: "Got it",
                    comment: "Button that closes an info sheet (DashConnect info sheets, Home balance info). An acknowledgement, like 'OK, I understand'."),
                fillsWidth: true, size: .large, style: .tintedGray, action: onClose)
                .padding(.horizontal, 40)
                .padding(.vertical, 30)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.dash.secondaryBackground)
    }
}

private enum AppConnectApproveSheetPreview {
    /// A request for one HIGH key on Yappr's "post" documents, with a
    /// budget and an expiry, and an encryption key.
    static var request: ConnectionRequest {
        var request = MockDashConnectDataSource.sampleRequest
        let contract = MockDashConnectDataSource.sampleLoginRequest.contractId
        let binding = AppConnectRequest.AuthBinding(
            kind: .documentType, securityLevel: .high, id: contract, totalBudget: 1_000_000_000,
            expiresAt: 1_800_000_000_000, documentTypeName: "post")
        request.login = .appConnect(AppConnect.GrantPlan(
            appId: contract, appEphemeralPubKeyHash: Data(repeating: 1, count: 20),
            auth: [.init(bindingIndex: 0, binding: binding, totalBudget: 1_000_000_000, expiresAt: 1_800_000_000_000)],
            encryption: [], connectionId: nil, identityHint: nil, createdAt: 1_793_000_000_000))
        return request
    }

    @MainActor
    static func viewModel(isApproving: Bool = false, error: String? = nil) -> ConnectionsViewModel {
        let viewModel = ConnectionsViewModel(dataSource: MockDashConnectDataSource(), featureUnavailable: false)
        viewModel.pendingRequest = request
        viewModel.isApproving = isApproving
        viewModel.approveError = error
        return viewModel
    }
}

#Preview("Approve") {
    AppConnectApproveSheet(viewModel: AppConnectApproveSheetPreview.viewModel(), request: AppConnectApproveSheetPreview.request, onTopUp: {})
}

#Preview("Approving") {
    AppConnectApproveSheet(
        viewModel: AppConnectApproveSheetPreview.viewModel(isApproving: true),
        request: AppConnectApproveSheetPreview.request, onTopUp: nil)
}

#Preview("Failed") {
    AppConnectApproveSheet(
        viewModel: AppConnectApproveSheetPreview.viewModel(error: "Could not complete the DashConnect request: the network did not answer."),
        request: AppConnectApproveSheetPreview.request, onTopUp: {})
}

#Preview("Return step") {
    DashConnectReturnStep(host: "yap.pr", onOpen: {}, onStay: {})
}

#Preview("Return step, with a note") {
    DashConnectReturnStep(
        host: "a-very-long-host-name.example.org",
        note: "Another request arrived while this one was on screen; ask the app again.",
        onOpen: {}, onStay: {})
}

#Preview("Funding limit") {
    FundingLimitSheet(viewModel: AppConnectApproveSheetPreview.viewModel(), onClose: {})
}
