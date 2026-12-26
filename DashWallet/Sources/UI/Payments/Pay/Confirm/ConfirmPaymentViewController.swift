//
//  Created by PT
//  Copyright © 2023 Dash Core Group. All rights reserved.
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

// MARK: - ConfirmPaymentViewControllerDelegate

@objc
protocol ConfirmPaymentViewControllerDelegate: AnyObject {
    func confirmPaymentViewControllerDidConfirm(_ controller: ConfirmPaymentViewController)
    func confirmPaymentViewControllerDidCancel(_ controller: ConfirmPaymentViewController)
}

// MARK: - ConfirmPaymentViewController

/// The last step of an L1 send: the amount, what it costs, and the two buttons.
///
/// Drawn with `DashUIKit.BottomSheet` rather than the hand-built stack of
/// `BalanceView` + `UITableView` + `ActionButton` it used to be, so it matches
/// the confirmation the internal transfer and the non-Core send routes present.
/// Everything around the drawing is unchanged: it is still a `SheetViewController`
/// (same presentation, same content-measured detent), still reports through
/// `ConfirmPaymentViewControllerDelegate`, and `ConfirmPaymentModel` still owns
/// what the rows say and when the button turns into "Sending…".
///
/// The model predates `ObservableObject` and pushes updates through two
/// closures, so `State` below is the thin adapter between them and SwiftUI.
class ConfirmPaymentViewController: SheetViewController {
    public var delegate: ConfirmPaymentViewControllerDelegate?
    public var isSendingEnabled = true {
        didSet {
            if !oldValue && isSendingEnabled {
                model.stopPayment()
            }

            state.isSendingEnabled = isSendingEnabled
            isModalInPresentation = !isSendingEnabled
        }
    }

    internal let model: ConfirmPaymentModel

    private let state = State()

    /// Rebuilt from the model, so the detent can be re-resolved against it.
    private lazy var hostingController: UIHostingController<AnyView> = {
        // `BottomSheet` stores its content closure, and this controller owns
        // the hosting controller that owns the sheet — so the closure holds
        // the state object and a weak controller, never `self`. A strong
        // capture kept every confirmation alive, and with it the model's
        // exchange-rate observer and its "Sending…" timer.
        let state = self.state
        let sheet = DashUIKit.BottomSheet.selfSizing(
            title: String(localized: "Confirm", comment: "Send › Confirm payment sheet: sheet title, a verb: check and confirm the payment."),
            showBackButton: .constant(false)
        ) { [weak self] in
            ConfirmPaymentSheet(
                state: state,
                onCancel: { self?.cancel() },
                onConfirm: { self?.confirm() })
        }
        return UIHostingController(rootView: AnyView(sheet))
    }()

    convenience init(dataSource: ConfirmPaymentDataSource, fiatCurrency: String) {
        let model = ConfirmPaymentModel(dataSource: dataSource, fiatCurrency: fiatCurrency)
        self.init(model: model)
    }

    init(model: ConfirmPaymentModel) {
        self.model = model

        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    @objc
    public func update(with dataSource: ConfirmPaymentDataSource) {
        model.update(with: dataSource)
    }

    /// Measured from the SwiftUI content instead of counted in rows: the sheet
    /// is `selfSizing`, and the row count is not the only thing that moves its
    /// height — a wrapped address or Dynamic Type does too.
    override func contentViewHeight() -> CGFloat {
        let width = view.bounds.width > 0 ? view.bounds.width : UIScreen.main.bounds.width
        let bottomInset = view.window?.safeAreaInsets.bottom ?? 0
        let measured = hostingController
            .sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude))
            .height
        return measured + bottomInset
    }

    override func viewDidLoad() {
        super.viewDidLoad()

        // `BottomSheet` draws its own grabber; the base class turns the system
        // one on for the hand-built content it was written for.
        sheetPresentationController?.prefersGrabberVisible = false
        presentationController?.delegate = self

        configureModel()
        configureHierarchy()
    }
}

extension ConfirmPaymentViewController {
    private func configureModel() {
        reloadState()

        model.actionButtonTitleDidChange = { [weak self] in
            self?.state.actionTitle = self?.model.actionButtonTitle ?? ""
        }

        model.dataSourceDidChange = { [weak self] in
            self?.reloadState()
        }
    }

    /// Pull everything the sheet draws off the model in one pass, and re-resolve
    /// the detent when the rows changed — an updated payment output can add or
    /// drop one.
    ///
    /// Only then: the model also calls this on every exchange-rate tick, which
    /// moves the fiat text but never the row set, and re-resolving the detent
    /// measures the whole SwiftUI tree for a height that did not change.
    private func reloadState() {
        let items = model.items ?? []
        let rowsChanged = !items.elementsEqual(state.items) { $0 === $1 }
        state.feeItem = model.feeItem
        state.totalItem = model.totalItem
        state.items = items
        state.actionTitle = model.actionButtonTitle
        // Digits only. `mainAmountString` is `formattedDashAmount`, which spells
        // the currency out — "DASH 0.02" — and the component draws the symbol.
        state.mainAmount = model.dataSource.amountToDisplay.dashAmount
            .formattedDashAmountWithoutCurrencySymbol
        state.feeDuffs = model.dataSource.feeDuffs
        state.totalDuffs = model.dataSource.totalDuffs
        state.supplementaryAmount = model.supplementaryAmountString

        if rowsChanged, #available(iOS 16.0, *) {
            sheetPresentationController?.animateChanges {
                sheetPresentationController?.invalidateDetents()
            }
        }
    }

    private func configureHierarchy() {
        view.backgroundColor = UIColor(Color.dash.primaryBackground)

        addChild(hostingController)
        hostingController.view.translatesAutoresizingMaskIntoConstraints = false
        hostingController.view.backgroundColor = .clear
        view.addSubview(hostingController.view)
        NSLayoutConstraint.activate([
            hostingController.view.topAnchor.constraint(equalTo: view.topAnchor),
            hostingController.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            hostingController.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            hostingController.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])
        hostingController.didMove(toParent: self)
    }

    private func cancel() {
        model.stopPayment()
        delegate?.confirmPaymentViewControllerDidCancel(self)
        dismiss(animated: true)
    }

    private func confirm() {
        isSendingEnabled = false
        model.confirmPayment()
        delegate?.confirmPaymentViewControllerDidConfirm(self)
    }
}

// MARK: - ConfirmPaymentViewController.State

extension ConfirmPaymentViewController {
    /// What the sheet draws, republished from `ConfirmPaymentModel`'s callbacks.
    @MainActor
    fileprivate final class State: ObservableObject {
        @Published var items: [DWTitleDetailItem] = []
        /// The members of `items` that carry the fee and the total, by identity.
        @Published var feeItem: DWTitleDetailItem?
        @Published var totalItem: DWTitleDetailItem?
        /// Absent when the data source has no duff figures; see `ConfirmPaymentDataSource`.
        @Published var feeDuffs: UInt64?
        @Published var totalDuffs: UInt64?
        @Published var actionTitle = ""
        @Published var mainAmount = ""
        @Published var supplementaryAmount = ""
        @Published var isSendingEnabled = true
    }
}

// MARK: UIAdaptivePresentationControllerDelegate

extension ConfirmPaymentViewController: UIAdaptivePresentationControllerDelegate {
    func presentationControllerWillDismiss(_ presentationController: UIPresentationController) {
        delegate?.confirmPaymentViewControllerDidCancel(self)
    }

    func presentationControllerShouldDismiss(_ presentationController: UIPresentationController) -> Bool {
        true
    }
}

// MARK: - ConfirmPaymentSheet

/// Amount, the rows that price it, and the pair of buttons.
///
/// Nothing below decides anything: the rows arrive as `DWTitleDetailItem`s the
/// model already assembled, and the confirm title is whatever the model says it
/// is right now — including its "Sending. / .. / ..." animation.
private struct ConfirmPaymentSheet: View {
    @ObservedObject var state: ConfirmPaymentViewController.State

    /// Every place a duff can occupy. A Core fee is a few hundred of them, and
    /// the component's five-place default renders that as "0" — a confirmation
    /// that names the wrong fee is worse than one that names a long number.
    private static let dashFractionDigits = 8

    /// The tallest the opening untitled rows are drawn before they scroll: a share of
    /// the screen that leaves room for the amount above them and for the titled rows
    /// and the buttons below.
    private static let maxNotesHeight = UIScreen.main.bounds.height * 0.3

    /// The untitled rows the list opens with, up to its first titled row.
    private var leadingNotes: [DWTitleDetailItem] {
        Array(state.items.prefix { ($0.title ?? "").isEmpty })
    }

    var onCancel: () -> Void
    var onConfirm: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            // `mainAmount` is digits only (see `reloadState`), so the Dash
            // symbol is the component's own logo.
            DashUIKit.SwapAmountView(
                amount: state.mainAmount,
                secondaryText: state.supplementaryAmount,
                showDashLogo: true)
                .frame(maxWidth: .infinity)
                .padding(.top, 14)

            // The untitled rows that open the list (a payment request's recipient name,
            // its note and its list of addresses) scroll once they are taller than
            // `maxNotesHeight`. The titled rows under them (the address, the fee, the
            // total) and the buttons stay in place, so a long list cannot push them off
            // the sheet. A list that opens with a titled row has no scroll view at all.
            VStack(spacing: 0) {
                if !leadingNotes.isEmpty {
                    ScrollView {
                        VStack(spacing: 0) {
                            ForEach(Array(leadingNotes.enumerated()), id: \.offset) { _, item in
                                untitledRow(item)
                            }
                        }
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .frame(maxHeight: Self.maxNotesHeight)
                }
                ForEach(Array(state.items.dropFirst(leadingNotes.count).enumerated()), id: \.offset) { _, item in
                    if let title = item.title, !title.isEmpty {
                        DashUIKit.MenuItem(
                            title: title,
                            accessory: accessory(for: item))
                    } else {
                        untitledRow(item)
                    }
                }
            }
            .modifier(MenuViewModifier())
            .padding(.top, 20)

            HStack(spacing: 20) {
                DashUIKit.DashButton(
                    text: String(localized: "Cancel", comment: "Button, a verb: cancel the action and close the alert, sheet or screen."),
                    // Deliberately not `state.isSendingEnabled`: confirming
                    // also sets `isModalInPresentation`, so disabling Cancel
                    // too would leave a send that never resolves with no way
                    // off the sheet. Only the confirm button locks, as before.
                    isEnabled: true,
                    fillsWidth: true,
                    size: .large,
                    style: .tintedGray,
                    action: onCancel
                )

                DashUIKit.DashButton(
                    text: state.actionTitle,
                    isEnabled: state.isSendingEnabled,
                    fillsWidth: true,
                    size: .large,
                    style: .filledBlue,
                    action: onConfirm
                )
            }
            .padding(.top, 24)
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 20)
    }

    /// How a row's value is drawn.
    ///
    /// The two money rows go through `.balance`, which renders the amount with
    /// the library's own Dash symbol. Their `attributedDetail` carries one too,
    /// but as an image attachment — read back as plain text it disappears and
    /// the row shows a bare number, which is what it did.
    ///
    /// Matched by identity against the items `ConfirmPaymentModel` handed over
    /// as the fee and the total, not by title: data sources title those rows
    /// differently ("Network fee" on the L1 path, "Fee" on Uphold), and a
    /// title match that misses degrades silently into the plain-text row.
    private func accessory(for item: DWTitleDetailItem) -> DashUIKit.MenuItemAccessory {
        if let fee = state.feeDuffs, item === state.feeItem {
            return .balance(dash: Int64(clamping: fee), sign: .none,
                            maximumFractionDigits: Self.dashFractionDigits)
        }
        if let total = state.totalDuffs, item === state.totalItem {
            return .balance(dash: Int64(clamping: total), sign: .none,
                            maximumFractionDigits: Self.dashFractionDigits)
        }
        return .text(detail(of: item))
    }

    /// A row the model built without a title: a BIP70 merchant's name, its memo
    /// and requested-amount line, Uphold's "fee will be deducted" note.
    /// `MenuItem` would draw it as an empty label with the text squeezed into
    /// the trailing value, so it takes the full width, wraps, and keeps the
    /// alignment its data source asked for.
    private func untitledRow(_ item: DWTitleDetailItem) -> some View {
        let alignment: (text: TextAlignment, frame: Alignment)
        switch item.detailAlignment {
        case .center: alignment = (.center, .center)
        case .right: alignment = (.trailing, .trailing)
        default: alignment = (.leading, .leading)
        }
        return Text(detail(of: item))
            .dashFont(.subhead)
            .foregroundColor(Color.dash.secondaryText)
            .multilineTextAlignment(alignment.text)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: alignment.frame)
            // `MenuItem`'s own insets, so the text lines up with the titled rows.
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
    }

    /// The row's value as plain text, shortened when the model asked for one
    /// truncated line — an address, which otherwise wraps and pushes the whole
    /// row out of shape. `MenuItem` takes a string rather than a styled view, so
    /// the shortening happens here instead of as a truncation mode.
    ///
    /// An attributed detail's image attachments (the Dash symbol) read back as
    /// U+FFFC, which renders as a visible replacement glyph, so they are dropped.
    private func detail(of item: DWTitleDetailItem) -> String {
        let value = item.plainDetail
            ?? item.attributedDetail?.string
            .replacingOccurrences(of: "\u{FFFC}", with: "")
            .trimmingCharacters(in: .whitespaces)
            ?? ""
        guard item.style == .truncatedSingleLine, value.count > 24 else { return value }
        return "\(value.prefix(12))…\(value.suffix(12))"
    }
}
