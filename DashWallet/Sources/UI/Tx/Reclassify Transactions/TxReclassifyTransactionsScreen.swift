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

// MARK: - TxReclassifyTransactionsInfoViewControllerDelegate

protocol TxReclassifyTransactionsInfoViewControllerDelegate: AnyObject {
    func txReclassifyTransactionsFlowDidClose(controller: TxReclassifyTransactionsInfoViewController,
                                              transaction: Transaction)
}

// MARK: - TxReclassifyTransactionsInfoViewController

/// The one-time "Reclassify Your Transactions" sheet, shown on Home after the
/// first new transaction. "I Understand" closes it and opens that
/// transaction's details.
final class TxReclassifyTransactionsInfoViewController: UIHostingController<TxReclassifyTransactionsInfoScreen> {
    let transaction: Transaction
    weak var delegate: TxReclassifyTransactionsInfoViewControllerDelegate?

    init(transaction: Transaction) {
        self.transaction = transaction
        super.init(rootView: TxReclassifyTransactionsInfoScreen(transaction: transaction, onClose: {}, onUnderstand: {}))
        rootView = TxReclassifyTransactionsInfoScreen(
            transaction: transaction,
            onClose: { [weak self] in self?.dismiss(animated: true) },
            onUnderstand: { [weak self] in self?.understand() })
    }

    @available(*, unavailable)
    @MainActor required dynamic init?(coder aDecoder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func understand() {
        dismiss(animated: true) { [weak self] in
            guard let self else { return }
            self.delegate?.txReclassifyTransactionsFlowDidClose(controller: self, transaction: self.transaction)
        }
    }
}

// MARK: - TxReclassifyTransactionsInfoScreen

struct TxReclassifyTransactionsInfoScreen: View {
    let transaction: Transaction
    let onClose: () -> Void
    let onUnderstand: () -> Void

    @State private var showsWhereToChange = false

    var body: some View {
        VStack(spacing: 0) {
            DashUIKit.NavigationBar(leading: { EmptyView() }, trailing: {
                DashUIKit.NavigationBarElement.close.button(action: onClose)
            })

            ScrollView {
                VStack(spacing: 0) {
                    Image("tx.reclassify.icon")
                        .accessibilityHidden(true)
                        .padding(.bottom, 20)

                    Text(String(localized: "Reclassify Your Transactions", comment: "Reclassify transactions info screen: screen title; explains how transactions are sorted into tax categories."))
                        .font(Font(UIFont.dw_font(forTextStyle: .title1)).weight(.bold))
                        .foregroundColor(Color(uiColor: .dw_label()))
                        .multilineTextAlignment(.center)
                        .accessibilityAddTraits(.isHeader)

                    Text(String(localized: "These classifications will be reflected on the CSV export that can be used for import into tax reporting services.",
                                           comment: "Reclassify transactions info screen: text under the title. CSV export = a spreadsheet file of the transactions."))
                        .font(Font(UIFont.dw_font(forTextStyle: .subheadline)))
                        .foregroundColor(Color(uiColor: .dw_label()))
                        .multilineTextAlignment(.center)
                        .padding(.top, 8)

                    Button {
                        showsWhereToChange = true
                    } label: {
                        Text(String(localized: "Where can I change the transaction type?", comment: "Reclassify transactions info screen: button that explains where the transaction type (tax category) can be changed."))
                            .font(Font(UIFont.dw_font(forTextStyle: .footnote)).weight(.semibold))
                            .foregroundColor(.dash.blue)
                            .multilineTextAlignment(.center)
                            .frame(minHeight: 44)
                    }
                    .padding(.top, 8)

                    // The categories come from the same fallback the details
                    // screen and the CSV export use, and the tap on the Tax
                    // Category row's next category, so the walkthrough can't
                    // drift from them.
                    VStack(alignment: .leading, spacing: 28) {
                        ReclassifyRuleRow(
                            symbol: "arrow.up.circle", tint: .dash.blue,
                            title: String(localized: "Outgoing transactions", comment: "Reclassify transactions info screen: title of the section about transactions the user sent."),
                            defaultCategory: TransactionDirection.sent.defaultTaxCategory,
                            alternative: TransactionDirection.sent.defaultTaxCategory.nextTaxCategory)
                        ReclassifyRuleRow(
                            symbol: "arrow.down.circle", tint: .dash.green,
                            title: String(localized: "Incoming transactions", comment: "Reclassify transactions info screen: title of the section about transactions the user received."),
                            defaultCategory: TransactionDirection.received.defaultTaxCategory,
                            alternative: TransactionDirection.received.defaultTaxCategory.nextTaxCategory)
                        ReclassifyRuleRow(
                            symbol: "arrow.left.arrow.right.circle", tint: Color(uiColor: .systemGray),
                            title: String(localized: "Linked accounts", comment: "Reclassify transactions info screen: title of the section about accounts on exchanges and other services linked to the wallet."),
                            note: String(localized: "by default all transactions to or from your linked accounts (exchanges, staking, etc) will be marked as a transfer.",
                                                    comment: "Reclassify info: Linked accounts text, lowercase start. Transfer = tax category for own-account moves."))
                    }
                    .padding(.top, 28)
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 20)
            }

            DashUIKit.DashButton(
                text: String(localized: "I Understand", comment: "Reclassify transactions info screen: button that closes the screen; the user confirms having read it."),
                fillsWidth: true, size: .large, style: .filledBlue, action: onUnderstand)
                .padding(.horizontal, 15)
                .padding(.vertical, 15)
        }
        .background(Color(uiColor: .dw_secondaryBackground()).ignoresSafeArea())
        .sheet(isPresented: $showsWhereToChange) {
            TxReclassifyWhereToChangeScreen(transaction: transaction, onClose: { showsWhereToChange = false })
        }
    }
}

// MARK: - Rule row

/// One rule: an icon, a title, and either the default category with the one
/// it can change to, or a sentence.
private struct ReclassifyRuleRow: View {
    let symbol: String
    let tint: Color
    let title: String
    var defaultCategory: TxMetadataTaxCategory? = nil
    var alternative: TxMetadataTaxCategory? = nil
    var note: String? = nil

    var body: some View {
        HStack(alignment: .top, spacing: 20) {
            Image(systemName: symbol)
                .scaledSystemFont(size: 30, weight: .regular, relativeTo: .title)
                .foregroundColor(tint)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 6) {
                Text(title)
                    .font(Font(UIFont.dw_font(forTextStyle: .subheadline)).weight(.semibold))
                    .foregroundColor(Color(uiColor: .dw_label()))
                    .padding(.top, 4)

                if let defaultCategory {
                    sentence(String(localized: "by default will be marked as",
                                               comment: "Reclassify info: sentence start; a tag with the default category follows it"),
                             tag: defaultCategory.stringValue, tagColor: tint, tagBackground: tint.opacity(0.12))
                }
                if let alternative {
                    sentence(String(localized: "You can change it to",
                                               comment: "Reclassify info: sentence start; a tag with the category to pick follows it"),
                             tag: alternative.stringValue,
                             tagColor: Color(uiColor: .dw_label()), tagBackground: Color.primary.opacity(0.08))
                }
                if let note {
                    Text(note)
                        .font(Font(UIFont.dw_font(forTextStyle: .footnote)))
                        .foregroundColor(Color(uiColor: .dw_secondaryText()))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .accessibilityElement(children: .combine)
    }

    /// A sentence start followed by a category tag; the tag wraps below when
    /// they don't fit on one line.
    private func sentence(_ text: String, tag: String, tagColor: Color, tagBackground: Color) -> some View {
        let start = Text(text)
            .font(Font(UIFont.dw_font(forTextStyle: .footnote)))
            .foregroundColor(Color(uiColor: .dw_secondaryText()))
        let chip = Text(tag)
            .font(Font(UIFont.dw_font(forTextStyle: .footnote)))
            .foregroundColor(tagColor)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(tagBackground, in: RoundedRectangle(cornerRadius: 6))
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) { start; chip }
            VStack(alignment: .leading, spacing: 4) { start; chip }
        }
    }
}

// MARK: - TxReclassifyWhereToChangeScreen

/// Points at the Tax Category row on the transaction's own details, shown
/// live (and so in the current theme), scaled down.
struct TxReclassifyWhereToChangeScreen: View {
    let onClose: () -> Void
    @StateObject private var preview: TxDetailViewModel

    /// The least height the preview gets before the sheet scrolls instead.
    private static let previewMinHeight: CGFloat = 320

    init(transaction: Transaction, onClose: @escaping () -> Void) {
        self.onClose = onClose
        _preview = StateObject(wrappedValue: TxDetailViewModel(model: TxDetailModel(transaction: transaction)))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            DashUIKit.NavigationBar(leading: { EmptyView() }, trailing: {
                DashUIKit.NavigationBarElement.close.button(action: onClose)
            })

            // The texts and the preview scroll together, so at a large text size
            // or in a short window nothing is cut off. The preview keeps a height
            // it can be read at and takes the rest of the sheet when there is room.
            GeometryReader { sheet in
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        Text(String(localized: "Where can I change the tax category?", comment: "Reclassify transactions: where to change the tax category screen"))
                            .font(Font(UIFont.dw_font(forTextStyle: .title2)).weight(.bold))
                            .foregroundColor(Color(uiColor: .dw_label()))
                            .accessibilityAddTraits(.isHeader)
                            .padding(.horizontal, 20)

                        Text(String(localized: "These classifications will be reflected on the CSV export that can be used for import into tax reporting services.",
                                               comment: "Tax category help: explanation text. CSV export = the transaction history file the app exports."))
                            .font(Font(UIFont.dw_font(forTextStyle: .subheadline)))
                            .foregroundColor(Color(uiColor: .dw_secondaryText()))
                            .padding(.horizontal, 20)
                            .padding(.top, 8)

                        // The preview below is decorative and hidden from VoiceOver, so
                        // the answer is also given in words.
                        Text(String(format: String(localized: "Open the transaction's details and tap %@ to change it.",
                                                   comment: "Reclassify transactions: where to change the tax category screen. %@ is the title of the Tax Category row on the transaction details screen, already translated."),
                                    TxDetailModel.taxCategoryRowTitle))
                            .font(Font(UIFont.dw_font(forTextStyle: .subheadline)).weight(.semibold))
                            .foregroundColor(Color(uiColor: .dw_label()))
                            .padding(.horizontal, 20)
                            .padding(.top, 8)

                        GeometryReader { geometry in
                            let width = max(0, geometry.size.width - 80)
                            let height = max(0, geometry.size.height - 40)
                            // Laid out at the full sheet width, as the screen itself is,
                            // then scaled down to fit, so nothing truncates.
                            let scale = width / (geometry.size.width + 40)
                            // With too little room (a small phone at an accessibility
                            // text size, where the texts above take the height) the
                            // preview is left out rather than given a negative frame.
                            if width >= 1, height >= 1, scale > 0 {
                                TxDetailScreen(viewModel: preview, chrome: .none, onClose: {}, contactReturn: nil, openURL: { _ in })
                                    // Starts scrolled to the end, where the Tax Category row
                                    // sits above only the action rows, so a long address list
                                    // or a short sheet can't push it out of view. Content
                                    // shorter than the preview stays top-aligned.
                                    .defaultScrollAnchor(.bottom, for: .initialOffset)
                                    .frame(width: width / scale, height: height / scale)
                                    .scaleEffect(scale, anchor: .topLeading)
                                    .frame(width: width, height: height, alignment: .topLeading)
                                    .clipShape(UnevenRoundedRectangle(topLeadingRadius: 20, topTrailingRadius: 20))
                                    .padding(.top, 40)
                                    .padding(.horizontal, 40)
                                    .allowsHitTesting(false)
                                    .accessibilityHidden(true)
                            }
                        }
                        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 30))
                        .clipShape(RoundedRectangle(cornerRadius: 30))
                        .padding(20)
                        .frame(minHeight: Self.previewMinHeight, maxHeight: .infinity)
                    }
                    .frame(minHeight: sheet.size.height, alignment: .top)
                }
            }
        }
        .background(Color(uiColor: .dw_secondaryBackground()).ignoresSafeArea())
    }
}
