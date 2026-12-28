//
//  Created by Pavel Tikhonenko
//  Copyright © 2022 Dash Core Group. All rights reserved.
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
import UIKit

// MARK: - TxDetailScreen

/// The transaction details: header, the info card (addresses, contact, fee,
/// date), tax category, recovery actions, the raw transaction and the block
/// explorers.
struct TxDetailScreen: View {
    enum Chrome {
        /// Embedded in another screen or sheet.
        case none
        /// The root of a modal stack: a close circle at the top.
        case closeButton
        /// The success screen after a payment: a Close button at the bottom.
        case bottomCloseButton
    }

    @ObservedObject var viewModel: TxDetailViewModel
    let chrome: Chrome
    let onClose: () -> Void
    /// The contact a host already shows, and how to go back to it: that
    /// contact's row goes back instead of stacking a second profile on top.
    let contactReturn: TXDetailViewController.ContactReturn?
    let openURL: (URL) -> Void

    @State private var showsExplorerPicker = false
    @State private var showsRawTransaction = false
    @State private var profileContact: ContactItem?
    /// The explorer page chosen in the picker, opened once the picker has
    /// finished closing.
    @State private var pendingExplorerURL: URL?

    var body: some View {
        VStack(spacing: 0) {
            if chrome == .closeButton {
                DashUIKit.NavigationBar(leading: { EmptyView() }, trailing: {
                    DashUIKit.NavigationBarElement.close.button(action: onClose)
                })
                .disabled(viewModel.holdsScreenForRemoval)
            }

            ScrollView {
                LazyVStack(spacing: 15) {
                    ForEach(viewModel.sections, id: \.section) { content in
                        if content.section == .header {
                            if let header = viewModel.header {
                                TxDetailHeader(header: header, model: viewModel.model)
                            }
                        } else {
                            card(content.rows, separated: content.section != .info)
                        }
                    }
                }
                .padding(.horizontal, 20)
                .padding(.top, chrome == .closeButton ? 0 : 8)
                .padding(.bottom, 20)
            }
            // The dim covers the content, not the bars: Close stays tappable
            // and reachable by VoiceOver during a retry, on the top bar and on
            // the bottom button. A removal holds the screen, so Close is off
            // then. VoiceOver skips the content under the dim, as touches do.
            .accessibilityHidden(viewModel.progressMessage != nil)
            .overlay { progressOverlay }

            if chrome == .bottomCloseButton {
                DashUIKit.DashButton(
                    text: String(localized: "Close", comment: "Transaction details: button, a verb: closes the transaction details screen."),
                    fillsWidth: true, size: .large, style: .filledBlue, action: onClose)
                    .disabled(viewModel.holdsScreenForRemoval)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 15)
            }
        }
        .background(Color(uiColor: .dw_secondaryBackground()).ignoresSafeArea())
        .overlay(alignment: .bottom) { toastOverlay }
        .onAppear { viewModel.start() }
        .alert(
            viewModel.alert?.title ?? "",
            isPresented: Binding(get: { viewModel.alert != nil }, set: { if !$0 { viewModel.alert = nil } }),
            presenting: viewModel.alert
        ) { alert in
            if let confirmTitle = alert.confirmTitle {
                Button(confirmTitle, role: .destructive) { alert.onConfirm?() }
                Button(String(localized: "Cancel", comment: "Button, a verb: cancel the action and close the alert, sheet or screen."), role: .cancel) {}
            } else {
                Button(String(localized: "OK", comment: "Button that closes an alert or message after the user has read it."), role: .cancel) { alert.onDismiss?() }
            }
        } message: { alert in
            Text(alert.message)
        }
        .sheet(isPresented: $showsExplorerPicker, onDismiss: {
            // Safari is presented from the dismissal's completion: nothing
            // presents over a sheet that is still leaving. Closing the picker
            // without a choice leaves nothing to open.
            guard let url = pendingExplorerURL else { return }
            pendingExplorerURL = nil
            openURL(url)
        }) {
            DashUIKit.BottomSheet(
                title: String(
                    localized: "Select block explorer",
                    comment: "Transaction details › View in Block Explorer: title of the sheet where the user picks which block explorer website to open."),
                showBackButton: .constant(false)
            ) {
                BlockExplorerSelectionView { explorer in
                    pendingExplorerURL = viewModel.model.getExplorerURL(explorer: explorer)
                    showsExplorerPicker = false
                }
            }
            .presentationDetents([.height(240)])
        }
        .sheet(isPresented: $showsRawTransaction) {
            DashUIKit.BottomSheet(
                title: String(
                    localized: "Transaction",
                    comment: "Transaction details › raw transaction sheet: sheet title; the sheet lists every field of the stored transaction. A noun."),
                showBackButton: .constant(false)
            ) {
                RawTransactionView(txidWire: viewModel.model.transaction.txHashData)
            }
        }
        .sheet(item: $profileContact) { contact in
            ContactProfileSheet(contact: contact)
        }
    }

    // MARK: Cards

    /// A card of rows; actions are separated by a line, the info rows are not.
    private func card(_ rows: [TxDetailViewModel.Row], separated: Bool) -> some View {
        VStack(spacing: 0) {
            ForEach(Array(rows.enumerated()), id: \.element) { index, row in
                if separated, index > 0 {
                    Rectangle()
                        .fill(Color(uiColor: .dw_separatorLine()))
                        .frame(height: 1 / UIScreen.main.scale)
                        .padding(.horizontal, 15)
                }
                rowView(row)
            }
        }
        .background(Color(uiColor: .dw_background()))
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    @ViewBuilder
    private func rowView(_ row: TxDetailViewModel.Row) -> some View {
        switch row {
        case .values(let title, let values):
            TxDetailValuesRow(title: title, values: values)
        case .contact(let title, let party):
            Button { openContact(party) } label: {
                TxDetailContactRow(title: title, contact: party)
                    .padding(.horizontal, 15)
                    .padding(.vertical, 8)
                    .frame(minHeight: 52)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        case .taxCategory(let title, let category):
            Button {
                // A light tap confirms the category changed in place.
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                viewModel.toggleTaxCategory()
            } label: {
                HStack(spacing: 13) {
                    rowTitle(title)
                    Spacer(minLength: 8)
                    Text(category)
                        .font(Font(UIFont.dw_font(forTextStyle: .footnote)))
                        .foregroundColor(Color(uiColor: .dw_label()))
                    Image(systemName: "repeat")
                        .scaledSystemFont(size: 12, weight: .semibold, relativeTo: .footnote)
                        .foregroundColor(.dash.blue)
                        .frame(width: 14, height: 24)
                        .accessibilityHidden(true)
                }
                .padding(.leading, 15)
                .padding(.trailing, 20)
                .frame(minHeight: 52)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint(Text(String(localized: "Changes the tax category", comment: "Transaction details: VoiceOver hint of the Tax Category row")))
        case .retry(let title):
            actionRow(title, action: viewModel.retryStuckAssetLock)
        case .removeUnconfirmed:
            actionRow(String(localized: "Remove if Not on Network", comment: "Delete a never-accepted transaction from local wallet state"),
                      color: .systemRed, action: viewModel.confirmRemoveUnconfirmed)
        case .viewTransaction:
            actionRow(String(
                localized: "View Transaction",
                comment: "Transaction details: button, a verb: opens the screen with the transaction's raw data and fields.")) { showsRawTransaction = true }
        case .copyRawTransaction:
            actionRow(String(
                localized: "Copy Raw Transaction",
                comment: "Transaction details: button, a verb: copies the transaction's raw data (as hexadecimal text) to the clipboard."), action: copyRawTransaction)
        case .explorer:
            actionRow(String(localized: "View in Block Explorer", comment: "Transaction details: button, a verb: opens the transaction on a block explorer website.")) { showsExplorerPicker = true }
        case .swapExplorer(let title):
            actionRow(title) {
                if let link = viewModel.model.swapExplorerLink { openURL(link.url) }
            }
        }
    }

    private func rowTitle(_ title: String) -> some View {
        Text(title)
            .font(Font(UIFont.dw_font(forTextStyle: .footnote)).weight(.medium))
            .foregroundColor(Color(uiColor: .dw_secondaryText()))
    }

    private func actionRow(_ title: String, color: UIColor = .dw_label(), action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Text(title)
                    .font(Font(UIFont.dw_font(forTextStyle: .footnote)).weight(.medium))
                    .foregroundColor(Color(uiColor: color))
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .scaledSystemFont(size: 13, weight: .semibold, relativeTo: .footnote)
                    .foregroundColor(Color(uiColor: .tertiaryLabel))
                    .accessibilityHidden(true)
            }
            .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
            .padding(.horizontal, 15)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: Overlays

    @ViewBuilder
    private var progressOverlay: some View {
        if let message = viewModel.progressMessage {
            ZStack {
                Color.black.opacity(0.3).ignoresSafeArea()
                VStack(spacing: 12) {
                    SwiftUI.ProgressView()
                    Text(message)
                        .dashFont(.subhead)
                        .foregroundStyle(Color.dash.primaryText)
                        .multilineTextAlignment(.center)
                }
                .padding(24)
                .background(Color.dash.secondaryBackground)
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                .padding(40)
            }
            // `.isModal` would hide the bar's Close from VoiceOver too, so the
            // content under the dim is hidden instead.
            .accessibilityElement(children: .combine)
        }
    }

    @ViewBuilder
    private var toastOverlay: some View {
        if let toast = viewModel.toast {
            DashUIKit.Toast(style: toast.style, message: toast.message)
                .padding(.horizontal, 20)
                .padding(.bottom, 16)
                // Information only, as the info HUD was: the bottom Close
                // button under it keeps working.
                .allowsHitTesting(false)
                .transition(.opacity)
                // Each toast is its own event: a newer one, even with the same
                // text, restarts the timer, and a replaced toast's timer ends
                // without clearing its successor.
                .task(id: toast.id) {
                    let seconds: UInt64 = toast.style == .copied ? 2 : 3
                    do {
                        try await Task.sleep(nanoseconds: seconds * 1_000_000_000 + 500_000_000)
                    } catch {
                        return
                    }
                    if viewModel.toast == toast {
                        withAnimation { viewModel.toast = nil }
                    }
                }
        }
    }

    // MARK: Actions

    /// Copies the serialized transaction hex. A transaction whose bytes are
    /// not stored on this device says so rather than copying nothing.
    private func copyRawTransaction() {
        if let hex = viewModel.rawTransactionHex() {
            UIPasteboard.general.string = hex
            withAnimation { viewModel.toast = .init(style: .copied, message: String(localized: "Copied", comment: "Shown after something is copied to the clipboard. A past participle: it has been copied.")) }
        } else {
            withAnimation {
                viewModel.toast = .init(style: .info, message: String(
                    localized: "Raw transaction unavailable",
                    comment: "Transaction details: message when the raw data of the transaction is not stored on this device, so nothing was copied."))
            }
        }
    }

    /// Opens the counterparty's contact profile, resolved from the contacts
    /// service's live snapshot. A payment whose contact is no longer there says
    /// so rather than silently doing nothing.
    private func openContact(_ party: TxDetailModel.ContactParty) {
        if let contactReturn, contactReturn.identityId == party.identityId {
            contactReturn.goBack()
            return
        }
        guard let contact = viewModel.contact(for: party) else {
            withAnimation {
                viewModel.toast = .init(style: .info, message: String(
                    localized: "Contact is no longer available",
                    comment: "Transaction details: message when the DashPay contact of a payment is gone."))
            }
            return
        }
        profileContact = contact
    }
}

// MARK: - Header

private struct TxDetailHeader: View {
    let header: TxDetailViewModel.Header
    /// For the Dash amount only, which is formatted in memory.
    let model: TxDetailModel

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(header.title)
                    .font(Font(UIFont.dw_font(forTextStyle: .subheadline)).weight(.medium))
                    .foregroundColor(Color(uiColor: .dw_label()))

                // The leading digits matter most: cut at the end, as the
                // old header label did.
                AttributedLabel(
                    text: model.dashAmountString(
                        with: UIFont.preferredFont(forTextStyle: .largeTitle).withWeight(UIFont.Weight.medium.rawValue)),
                    lineBreakMode: .byTruncatingTail)

                Text(header.fiatAmount)
                    .font(Font(UIFont.dw_font(forTextStyle: .footnote)))
                    .foregroundColor(Color(uiColor: .dw_secondaryText()))
            }
            .accessibilityElement(children: .combine)

            Spacer(minLength: 0)

            Group {
                if let contact = header.contactParty {
                    TxDetailContactAvatar(contact: contact, directionIcon: header.icon)
                        .frame(width: 62, height: 62)
                } else {
                    Image(uiImage: header.icon)
                        .renderingMode(header.icon.renderingMode == .alwaysTemplate ? .template : .original)
                        .foregroundColor(Color(uiColor: header.tintColor))
                        .frame(width: 50, height: 50)
                }
            }
            .accessibilityHidden(true)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 2)
    }
}

// MARK: - Values row

/// A titled row with one or more right-aligned values (addresses truncate in
/// the middle).
private struct TxDetailValuesRow: View {
    let title: String
    let values: [TxDetailViewModel.Value]

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 15) {
            Text(title)
                .font(Font(UIFont.dw_font(forTextStyle: .footnote)).weight(.medium))
                .foregroundColor(Color(uiColor: .dw_secondaryText()))
                // Gets its full width first, but a title too long for the
                // card (a translation at an accessibility size) ends in an
                // ellipsis instead of running past it.
                .lineLimit(1)
                .layoutPriority(1)

            Spacer(minLength: 0)

            VStack(alignment: .trailing, spacing: 2) {
                ForEach(Array(values.enumerated()), id: \.offset) { _, value in
                    switch value {
                    case .plain(let text):
                        Text(text)
                            .font(Font(UIFont.dw_font(forTextStyle: .footnote)))
                            .foregroundColor(Color(uiColor: .dw_label()))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    case .attributed(let text):
                        // Keeps its own font (caption1, the size the Dash
                        // symbol is drawn for), as the table cell did.
                        AttributedLabel(text: text, alignment: .right)
                    }
                }
            }
        }
        .padding(.horizontal, 15)
        .padding(.vertical, 12)
        .frame(minHeight: 52)
        .accessibilityElement(children: .combine)
    }
}

/// A `UILabel` for attributed text with image attachments (the Dash
/// symbol), which SwiftUI's `Text` does not draw.
///
/// The symbol is a bitmap tinted when the string is built, so it keeps the
/// colour of whichever theme was current then (a white symbol in light mode).
/// The label tints it again with the text colour at that spot, resolved for
/// the screen's own theme, and again whenever the theme changes.
private struct AttributedLabel: UIViewRepresentable {
    let text: NSAttributedString
    var alignment: NSTextAlignment = .natural
    var font: UIFont?
    /// Addresses keep both ends; the header amount cuts at the end.
    var lineBreakMode: NSLineBreakMode = .byTruncatingMiddle
    @Environment(\.colorScheme) private var colorScheme

    func makeUIView(context: Context) -> UILabel {
        let label = UILabel()
        label.adjustsFontForContentSizeCategory = true
        label.setContentHuggingPriority(.required, for: .vertical)
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return label
    }

    func updateUIView(_ label: UILabel, context: Context) {
        let traits = UITraitCollection(userInterfaceStyle: colorScheme == .dark ? .dark : .light)
        label.attributedText = Self.retintingAttachments(of: text, for: traits)
        if let font { label.font = font }
        label.textAlignment = alignment
        label.lineBreakMode = lineBreakMode
    }

    private static func retintingAttachments(of text: NSAttributedString,
                                             for traits: UITraitCollection) -> NSAttributedString {
        let result = NSMutableAttributedString(attributedString: text)
        let fullRange = NSRange(location: 0, length: result.length)
        result.enumerateAttribute(.attachment, in: fullRange) { value, range, _ in
            guard let attachment = value as? NSTextAttachment,
                  let image = attachment.image,
                  let color = result.attribute(.foregroundColor, at: range.location, effectiveRange: nil) as? UIColor,
                  let tinted = image.sd_tintedImage(with: color.resolvedColor(with: traits)) else { return }
            // In place, so a subclass's own layout (DashTextAttachment's
            // offset) is kept; every label of this screen shares one theme.
            attachment.image = tinted
        }
        return result
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UILabel, context: Context) -> CGSize? {
        let fitting = uiView.sizeThatFits(CGSize(width: proposal.width ?? .greatestFiniteMagnitude, height: .greatestFiniteMagnitude))
        return CGSize(width: min(fitting.width, proposal.width ?? fitting.width), height: fitting.height)
    }
}
