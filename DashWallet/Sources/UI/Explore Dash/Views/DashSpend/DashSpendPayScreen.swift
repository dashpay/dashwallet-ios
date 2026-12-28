//
//  Created by Andrei Ashikhmin
//  Copyright © 2025 Dash Core Group. All rights reserved.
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
import SwiftUI
import DashUIKit
import SDWebImageSwiftUI

private let logger = AppLogger(category: "dash-spend-pay-screen")

struct DashSpendPayScreen: View {
    @Environment(\.presentationMode) private var presentationMode
    @StateObject private var viewModel: DashSpendPayViewModel
    let merchant: ExplorePointOfUse
    let provider: GiftCardProvider
    @State var justAuthenticated: Bool
    @State var showConfirmToast: Bool
    @State private var showErrorDialog = false
    @State private var showCustomErrorDialog = false
    /// A recorded purchase whose payment outcome is unknown, shown with a notice before
    /// its gift card details.
    @State private var pendingPurchase: PendingPurchase?
    /// A CardsRelay purchase that ended with nothing sent.
    @State private var cardsRelayDialog: CardsRelayPurchaseDialog?
    /// The device has no app for the support draft: the address is shown instead.
    @State private var showsSupportAddress = false
    /// Contact Support was tapped and the device has not answered yet whether it opened the draft.
    @State private var isOpeningSupportDraft = false
    @State private var errorMessage = ""
    @State private var errorTitle = ""
    @State private var quantities: [Decimal: Int] = [:]
    /// From the purchase sheet's appearance until it has left the screen, its closing animation included.
    @State private var isPurchaseSheetOnScreen = false
    @State private var outcomeSpeech = CardsRelayOutcomeSpeech()
    let onPurchaseSuccess: ((Data) -> Void)?
    /// Called when the screen closes because the CardsRelay session ended during a purchase.
    let onSessionEnded: (() -> Void)?

    init(
        merchant: ExplorePointOfUse,
        provider: GiftCardProvider = .ctx,
        justAuthenticated: Bool = false,
        onSessionEnded: (() -> Void)? = nil,
        onPurchaseSuccess: ((Data) -> Void)? = nil
    ) {
        self.merchant = merchant
        self.provider = provider
        self._viewModel = .init(wrappedValue: DashSpendPayViewModel(merchant: merchant, provider: provider))
        self.justAuthenticated = justAuthenticated
        self.showConfirmToast = false
        self.onPurchaseSuccess = onPurchaseSuccess
        self.onSessionEnded = onSessionEnded
    }

    fileprivate init(previewViewModel: DashSpendPayViewModel) {
        self.merchant = ExplorePointOfUse(
            id: 0,
            name: "",
            category: .unknown,
            active: true,
            city: nil,
            territory: nil,
            address1: nil,
            address2: nil,
            address3: nil,
            address4: nil,
            latitude: nil,
            longitude: nil,
            website: nil,
            phone: nil,
            logoLocation: nil,
            coverImage: nil,
            source: nil
        )
        self.provider = .ctx
        self._viewModel = .init(wrappedValue: previewViewModel)
        self.justAuthenticated = false
        self.showConfirmToast = false
        self.onPurchaseSuccess = nil
        self.onSessionEnded = nil
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            VStack(spacing: 0) {
                DashUIKit.NavigationBar(leading: {
                    DashUIKit.NavigationBarElement.back.button {
                        presentationMode.wrappedValue.dismiss()
                    }
                })

                if let notice = viewModel.cardsRelayNotice {
                    // CardsRelay without a usable offer: only the message, no list and no keyboard.
                    DashSpendCardsRelayNoticeBody(
                        merchantIconUrl: viewModel.merchantIconUrl,
                        merchantTitle: viewModel.merchantTitle,
                        isMixing: viewModel.isMixing,
                        dashBalance: viewModel.isMixing ? viewModel.coinJoinBalance : viewModel.walletBalance,
                        currencySymbol: viewModel.currencySymbol,
                        notice: notice
                    )
                } else if viewModel.isFixedDenomination {
                    // Fixed amounts are bought only as a cart.
                    DashSpendFixedContent(
                        viewModel: viewModel,
                        quantities: $quantities,
                        onAction: { handlePayAction(.multiple) }
                    )
                } else {
                    DashSpendFlexibleContent(
                        viewModel: viewModel,
                        quantities: $quantities,
                        onAction: handlePayAction
                    )
                }
            }
            // A dialog covers the form on screen; VoiceOver must not reach Pay behind it.
            .accessibilityHidden(isPurchaseDialogUp)
            overlays
        }
        .background(Color.dash.primaryBackground)
        .onAppear {
            viewModel.subscribeToUpdates()

            if justAuthenticated {
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                    justAuthenticated = false
                }
            }
        }
        .onDisappear {
            viewModel.unsubscribeFromAll()
        }
        // VoiceOver hears a CardsRelay outcome when it replaces the loading message or the form, without exploring
        // the screen again; one that arrives under a sheet or a dialog is said when that closes. Said only while the
        // app is active and the PIN screen does not cover it; otherwise it is not repeated later, it stays readable.
        .onChange(of: viewModel.cardsRelayAnnouncement) { announcement in
            guard let announcement else { return }
            announceIfHeard(outcomeSpeech.arrived(announcement, notice: viewModel.cardsRelayNotice,
                                                  isCovered: isFormCovered))
        }
        .onChange(of: isFormCovered) { isCovered in
            if !isCovered { announceIfHeard(outcomeSpeech.uncovered(notice: viewModel.cardsRelayNotice)) }
        }
        .onChange(of: viewModel.isUserSignedIn) { isSignedIn in
            // How a purchase ended is read first; the dialog that says it closes the screen itself.
            if !isSignedIn, viewModel.closesOnSignOut, !(provider == .cardsRelay && isPurchaseDialogUp) {
                presentationMode.wrappedValue.dismiss()
            }
        }
        .onChange(of: viewModel.cardsRelayLoadChanges) { _ in pruneCartToOffer() }
        .sheet(isPresented: isPurchaseSheetPresented, onDismiss: {
            viewModel.purchaseSheetDidDismiss()
            viewModel.confirmSheetDidClose()
            isPurchaseSheetOnScreen = false
        }) {
            DashSpendPurchaseSheet(viewModel: viewModel, onConfirm: purchaseGiftCard)
                .onAppear { isPurchaseSheetOnScreen = true }
        }
    }

    /// Whether a dialog that ends a purchase is up. The error dialogs of CTX and PiggyCards are left as they were.
    private var isPurchaseDialogUp: Bool {
        pendingPurchase != nil || cardsRelayDialog != nil || isOpeningSupportDraft || showsSupportAddress
            || (provider == .cardsRelay && (showErrorDialog || showCustomErrorDialog))
    }

    /// Whether the purchase sheet or a dialog of this screen covers the form.
    private var isFormCovered: Bool {
        viewModel.purchaseSheet != nil || isPurchaseSheetOnScreen || showErrorDialog || showCustomErrorDialog
            || isPurchaseDialogUp
    }

    private func announceIfHeard(_ message: String?) {
        guard let message, UIApplication.shared.applicationState == .active,
              !WalletLifecycleOverlayPresenter.shared.lockScreenVisible else { return }
        Self.announce(message)
    }

    /// Replaces the cart with the one the view model keeps for the latest CardsRelay offer.
    private func pruneCartToOffer() {
        quantities = viewModel.applyPrunedCart(quantities)
    }

    /// The sheet follows the view model's state. A swipe down reaches the view model as a
    /// dismissal: it closes the Confirm sheet and declines a price change.
    private var isPurchaseSheetPresented: Binding<Bool> {
        Binding(
            get: { viewModel.purchaseSheet != nil },
            set: { isPresented in
                if !isPresented { viewModel.dismissPurchaseSheet() }
            })
    }

    @ViewBuilder
    private var overlays: some View {
        if justAuthenticated {
            ToastView(
                text: String(localized: "Logged in to DashSpend account",
                    comment: "DashSpend › Buy gift card screen: short message shown after the user signed in. DashSpend is a feature name."),
                icon: .system("checkmark.circle")
            )
            .frame(height: 20)
            .padding(.bottom, 30)
        }

        if showConfirmToast {
            ToastView(text: String(localized: "Gift card purchase successful", comment: "DashSpend › Buy gift card screen: short message shown after a gift card was bought."))
                .frame(height: 20)
                .padding(.bottom, 30)
        }

        if showErrorDialog {
            LegacyModalDialog(
                style: .error,
                icon: .system("exclamationmark.triangle.fill"),
                heading: errorTitle,
                textBlock1: errorMessage,
                positiveButtonText: String(localized: "OK", comment: "Button that closes an alert or message after the user has read it."),
                positiveButtonAction: {
                    showErrorDialog = false
                    closeIfSignedOutOfCardsRelay()
                }
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.dash.backgroundOverlay)
            .edgesIgnoringSafeArea(.all)
        }

        if let pendingPurchase {
            LegacyModalDialog(
                style: .warning,
                icon: .system("exclamationmark.triangle.fill"),
                heading: String(localized: "Confirmation pending",
                    comment: "Title of the warning when a payment, purchase or registration was sent but its result is not confirmed yet."),
                textBlock1: pendingPurchase.notice,
                positiveButtonText: String(localized: "OK", comment: "Button that closes an alert or message after the user has read it."),
                positiveButtonAction: {
                    self.pendingPurchase = nil
                    presentationMode.wrappedValue.dismiss()
                    onPurchaseSuccess?(pendingPurchase.txId)
                }
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.dash.backgroundOverlay)
            .edgesIgnoringSafeArea(.all)
        }

        if let cardsRelayDialog {
            CardsRelayPurchaseFailedDialog(
                dialog: cardsRelayDialog,
                onClose: {
                    self.cardsRelayDialog = nil
                    viewModel.purchaseDialogDidClose(cardsRelayDialog)
                    closeIfSignedOutOfCardsRelay()
                },
                onContactSupport: { draft in
                    self.cardsRelayDialog = nil
                    isOpeningSupportDraft = true
                    Task {
                        showsSupportAddress = await !viewModel.contactCardsRelaySupport(draft)
                        isOpeningSupportDraft = false
                        if !showsSupportAddress { closeIfSignedOutOfCardsRelay() }
                    }
                }
            )
        }

        if showsSupportAddress {
            CardsRelaySupportAddressDialog(
                onCopy: {
                    showsSupportAddress = false
                    copySupportAddress()
                    closeIfSignedOutOfCardsRelay()
                },
                onClose: {
                    showsSupportAddress = false
                    closeIfSignedOutOfCardsRelay()
                }
            )
        }

        if showCustomErrorDialog {
            LegacyModalDialog(
                style: .error,
                icon: .system("exclamationmark.triangle.fill"),
                heading: errorTitle,
                textBlock1: errorMessage,
                positiveButtonText: String(localized: "Close", comment: "DashSpend › buy a gift card: button that closes the error dialog."),
                positiveButtonAction: {
                    showCustomErrorDialog = false
                    closeIfSignedOutOfCardsRelay()
                },
                negativeButtonText: viewModel.contactSupportButtonText,
                negativeButtonAction: {
                    showCustomErrorDialog = false
                    viewModel.contactSupport()
                }
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.dash.backgroundOverlay)
            .edgesIgnoringSafeArea(.all)
        }
    }

    /// Continue on the screen. `mode` is the one on screen when it was tapped, and decides
    /// what is bought: the typed amount in Single, the cart in Multiple.
    private func handlePayAction(_ mode: DashSpendMode) {
        // A purchase whose payment outcome is unknown is waiting for its notice to be read:
        // no second order from this screen. No dialog may be answered by the form behind it either.
        guard !isPurchaseDialogUp else { return }
        if !viewModel.isUserSignedIn { showSignInError(); return }

        // The price, discount and Dash amount are captured here, so the sheet shows the same
        // values that Confirm passes on, whatever the view model changes to meanwhile.
        do {
            try viewModel.beginPurchase(mode: mode, cart: quantities)
        } catch {
            showPurchaseError(error)
        }
    }

    private func purchaseGiftCard(_ snapshot: GiftCardPurchaseSnapshot) {
        Task {
            do {
                let txId = try await viewModel.purchaseGiftCardAndPay(snapshot)
                presentationMode.wrappedValue.dismiss()
                onPurchaseSuccess?(txId)
            } catch DashSpendError.purchaseCancelled {
                // A higher price was declined or could not be shown, or this was a second
                // tap on Confirm. Nothing was sent and there is nothing to report; the view
                // model logged which.
                closeIfSignedOutOfCardsRelay()
            } catch DashSpendError.paymentStatusUnknown(let txId, let reason) {
                // Paid, order placed, acceptance verdict missing. The purchase is already
                // recorded, so route to the card details exactly like a confirmed purchase —
                // its poller is what turns the pending order into a card. Reporting "Purchase
                // Failed" here is what previously left customers paying for an invisible card.
                logger.error("Gift card purchase pending network confirmation: \(reason, privacy: .public)")
                if let notice = viewModel.unknownOutcomeNotice {
                    // The buyer reads the notice first; its OK goes on to the card details.
                    pendingPurchase = PendingPurchase(txId: txId, notice: notice)
                } else {
                    presentationMode.wrappedValue.dismiss()
                    onPurchaseSuccess?(txId)
                }
            } catch DashSpendError.cardsRelaySessionEnded {
                // The merchant details say why; nothing of the choice is kept.
                presentationMode.wrappedValue.dismiss()
                onSessionEnded?()
            } catch {
                showPurchaseError(error)
            }
        }
    }

    /// A CardsRelay session that ended while a purchase ran, or under its dialog, did not close the screen then.
    /// It gives no reason: another wallet or network with no session of its own looks the same here.
    private func closeIfSignedOutOfCardsRelay() {
        guard viewModel.closesAfterStoppedPurchase else { return }
        presentationMode.wrappedValue.dismiss()
    }

    private func copySupportAddress() {
        UIPasteboard.general.string = CardsRelaySupportDraft.supportEmail
        UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first?
            .rootViewController?.topController().view
            .dw_showInfoHUD(withText: String(localized: "Copied", comment: "DashSpend › Buy gift card screen: toast after the support email address was copied. Copied is a past participle."))
    }

    private func showPurchaseError(_ error: Error) {
        DashSpendPayViewModel.logPurchaseFailure(error)
        if case DashSpendError.cardsRelayPurchaseFailed(let dialog) = error {
            cardsRelayDialog = dialog
            return
        }
        if let error = error as? DashSpendError {
            errorTitle = String(localized: "Purchase Failed",
                comment: "DashSpend › Buy gift card screen: title of the error dialog when buying a gift card failed.")
            errorMessage = error.errorDescription ?? String(localized: "Error", comment: "Title of an error alert. Noun.")

            if case .customError = error {
                showCustomErrorDialog = true
            } else {
                showErrorDialog = true
            }
        } else if SendInFlight.isRefusal(error as NSError) {
            errorTitle = String(localized: "Purchase Failed", comment: "DashSpend › Buy gift card screen: title of the error dialog when buying a gift card failed.")
            errorMessage = error.localizedDescription
            showErrorDialog = true
        } else {
            errorTitle = !error.localizedDescription.isEmpty ? error.localizedDescription : String(localized: "Error", comment: "Title of an error alert. Noun.")
            errorMessage = error.localizedDescription
            showErrorDialog = true
        }
    }

    private func showSignInError() {
        errorTitle = String(localized: "Sign in required",
            comment: "DashSpend › Buy gift card screen: title of the dialog when the user must sign in to the gift card provider first.")
        errorMessage = String(localized: "You need to sign in to DashSpend to purchase gift cards.",
            comment: "DashSpend › Buy gift card screen: message of the Sign in required dialog. DashSpend is a feature name.")
        showErrorDialog = true
    }
}

/// The CardsRelay body while no list can be shown: the intro, the amount at $0, the message and a disabled Continue.
/// The loading line is grey in the middle; a refusal is a red caption above Continue.
private struct DashSpendCardsRelayNoticeBody: View {
    let merchantIconUrl: String
    let merchantTitle: String
    let isMixing: Bool
    let dashBalance: UInt64
    let currencySymbol: String
    let notice: CardsRelayNotice

    private var isLoading: Bool { notice == .loading }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 20) {
                DashSpendPayIntro(
                    merchantIconUrl: merchantIconUrl,
                    merchantTitle: merchantTitle,
                    isMixing: isMixing,
                    dashBalance: dashBalance
                )
                DashSpendAmountView(currencySymbol: currencySymbol, amount: "0")
                    .frame(height: 85)
            }
            .padding(.top, 10)
            .padding(.horizontal, 20)

            if isLoading {
                Text(notice.message)
                    .font(.subhead)
                    .foregroundColor(.dash.secondaryText)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(.horizontal, 20)
            } else {
                Spacer(minLength: 0)
                Text(notice.message)
                    .font(.caption)
                    .foregroundColor(.dash.red)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 20)
                    .padding(.bottom, 12)
            }

            DashButton(
                text: String(localized: "Continue", comment: "Button, a verb: go on to the next step."),
                isEnabled: false,
                action: {}
            )
            .padding(.horizontal, 40)
            .padding(.bottom, 20)
        }
    }
}

extension DashSpendPayScreen {
    /// Posts `message` to VoiceOver at high priority, so the speech of a focus change does not cut it off.
    static func announce(_ message: String) {
        var text = AttributedString(message)
        text.accessibilitySpeechAnnouncementPriority = .high
        AccessibilityNotification.Announcement(text).post()
    }
}

/// SCR-06: a CardsRelay purchase ended with nothing sent.
private struct CardsRelayPurchaseFailedDialog: View {
    let dialog: CardsRelayPurchaseDialog
    let onClose: () -> Void
    let onContactSupport: (CardsRelaySupportDraft) -> Void

    var body: some View {
        LegacyModalDialog(
            style: .error,
            icon: .system("exclamationmark.triangle.fill"),
            heading: String(localized: "Purchase Failed", comment: "DashSpend › Buy gift card screen: title of the error dialog when buying a gift card failed."),
            textBlock1: dialog.text,
            positiveButtonText: String(localized: "Close", comment: "DashSpend › Buy gift card screen: button that closes the dialog, a verb."),
            positiveButtonAction: onClose,
            negativeButtonText: dialog.support.map { _ in
                String(localized: "Contact Support", comment: "DashSpend › Buy gift card screen: button, a verb phrase: write a message to the support team.")
            },
            negativeButtonAction: dialog.support.map { draft in { onContactSupport(draft) } }
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.dash.backgroundOverlay)
        .edgesIgnoringSafeArea(.all)
    }
}

/// SCR-10: the support address, for a device that cannot open an email draft.
private struct CardsRelaySupportAddressDialog: View {
    let onCopy: () -> Void
    let onClose: () -> Void

    var body: some View {
        LegacyModalDialog(
            style: .warning,
            icon: .system("exclamationmark.triangle.fill"),
            heading: String(localized: "Contact Support", comment: "DashSpend › Buy gift card screen: title of the dialog that shows the support email address when no email app can open."),
            textBlock1: String(
                localized: "Your device can't open an email draft. Write to \(CardsRelaySupportDraft.supportEmail).",
                comment: "DashSpend › Buy gift card screen: dialog text when no email app can open. %@ = the support email address."),
            positiveButtonText: String(localized: "Copy address", comment: "DashSpend: copies the support email"),
            positiveButtonAction: onCopy,
            negativeButtonText: String(localized: "Close", comment: "DashSpend › Buy gift card screen: button that closes the dialog, a verb."),
            negativeButtonAction: onClose
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.dash.backgroundOverlay)
        .edgesIgnoringSafeArea(.all)
    }
}

/// A purchase recorded against `txId` whose payment outcome is unknown, with what the buyer
/// is told about it.
private struct PendingPurchase {
    let txId: Data
    let notice: String
}

/// The purchase sheet: the Confirm sheet, which stays up with a spinner while the provider
/// answers, and the "Price updated" sheet that replaces it in place when the provider asks
/// for more than the buyer confirmed.
private struct DashSpendPurchaseSheet: View {
    @ObservedObject var viewModel: DashSpendPayViewModel
    let onConfirm: (GiftCardPurchaseSnapshot) -> Void
    /// The last content the view model asked for. Kept so the sheet does not go blank while
    /// it animates away after the view model cleared its state.
    @State private var sheet: GiftCardPurchaseSheet?

    init(viewModel: DashSpendPayViewModel, onConfirm: @escaping (GiftCardPurchaseSnapshot) -> Void) {
        self.viewModel = viewModel
        self.onConfirm = onConfirm
        _sheet = State(initialValue: viewModel.purchaseSheet)
    }

    private var title: String {
        switch sheet {
        case .confirm, .waitingForProvider:
            return String(localized: "Confirm", comment: "DashSpend › buy a gift card: title of the sheet where the user confirms the gift card purchase.")
        case .priceUpdated:
            return String(localized: "Price updated",
                comment: "DashSpend › Price updated dialog: sheet title, the gift card provider now asks a higher price than the user confirmed.")
        case nil:
            return ""
        }
    }

    private var isWaiting: Bool {
        if case .waitingForProvider = sheet { return true }
        return false
    }

    /// The share of the screen height the sheet may take. Given to the sheet and used for
    /// `contentHeightLimit`, so the two cannot differ.
    private static let maxHeightFraction: CGFloat = 0.95

    /// `DashUIKit.BottomSheet`'s chrome above the content: an 18pt grabber and a 74pt header.
    private static let chromeHeight: CGFloat = 92

    /// The height left for the content once the sheet is at its tallest. Content that is
    /// taller than the sheet is cut off at the bottom, so both dialogs are held to this and
    /// scroll inside it.
    private var contentHeightLimit: CGFloat {
        (UIDevice.screenHeight * Self.maxHeightFraction - Self.chromeHeight).rounded(.down)
    }

    var body: some View {
        DashUIKit.BottomSheet.selfSizing(
            title: title,
            showBackButton: .constant(false),
            isDismissalEnabled: .constant(!isWaiting),
            isCloseButtonEnabled: !isWaiting,
            onClose: { viewModel.dismissPurchaseSheet() },
            fallback: DashSpendConfirmationDialog.sheetFallbackHeight,
            maxHeightFraction: Self.maxHeightFraction,
            cornerRadius: 32,
            animatesHeightChanges: true
        ) {
            // The content stays drawn while the sheet animates away; it takes no taps then.
            content
                .allowsHitTesting(viewModel.purchaseSheet != nil)
        }
        .onChange(of: viewModel.purchaseSheet) { newSheet in
            if let newSheet { sheet = newSheet }
        }
    }

    @ViewBuilder
    private var content: some View {
        switch sheet {
        case .confirm(let snapshot), .waitingForProvider(let snapshot):
            DashSpendConfirmationDialog(
                merchantName: viewModel.merchantTitle,
                merchantIconUrl: viewModel.merchantIconUrl,
                originalPrice: snapshot.price,
                discount: snapshot.discount,
                youPay: snapshot.approval.fiatAmount,
                dashAmount: snapshot.approval.amount,
                quantities: snapshot.quantities.isEmpty ? nil : snapshot.quantities,
                isWaiting: isWaiting,
                readsAsPremium: viewModel.readsAsPremium(snapshot.discount),
                confirmSecondsLeft: isWaiting ? nil : viewModel.confirmSecondsLeft,
                maxHeight: contentHeightLimit,
                onConfirm: { onConfirm(snapshot) },
                onCancel: { viewModel.dismissPurchaseSheet() }
            )
        case .priceUpdated(let change):
            DashSpendPriceUpdatedDialog(
                change: change,
                maxHeight: contentHeightLimit,
                onPay: { viewModel.resolvePriceChange(pay: true) },
                onCancel: { viewModel.resolvePriceChange(pay: false) }
            )
        case nil:
            EmptyView()
        }
    }
}

#Preview("Flexible amount") {
    DashSpendPayScreen(previewViewModel: DashSpendPayPreviewViewModel())
}

#Preview("Fixed amount") {
    DashSpendPayScreen(previewViewModel: DashSpendPayFixedPreviewViewModel())
}

#Preview("CardsRelay loading") {
    DashSpendCardsRelayNoticePreview(notice: .loading)
}

#Preview("CardsRelay unavailable") {
    DashSpendCardsRelayNoticePreview(notice: .unavailable)
}

#Preview("CardsRelay sold out") {
    DashSpendCardsRelayNoticePreview(notice: .soldOut)
}

#Preview("CardsRelay could not load") {
    DashSpendCardsRelayNoticePreview(notice: .couldNotLoad)
}

#Preview("CardsRelay declined, with support") {
    CardsRelayPurchaseFailedDialog(
        dialog: CardsRelayPurchaseDialog(
            text: "CardsRelay declined this order. Nothing was sent. Please contact support.",
            support: CardsRelaySupportDraft(merchant: "Mock Number", amount: 25, code: "ORDER_REFUSED")),
        onClose: {}, onContactSupport: { _ in })
}

#Preview("CardsRelay outside the limits, Close only") {
    CardsRelayPurchaseFailedDialog(
        dialog: CardsRelayPurchaseDialog(
            text: "This amount can't be bought right now. Please choose an amount from $5 to $200.",
            readsMerchantAgain: true),
        onClose: {}, onContactSupport: { _ in })
}

#Preview("CardsRelay failed, largest text") {
    CardsRelayPurchaseFailedDialog(
        dialog: CardsRelayPurchaseDialog(
            text: "New CardsRelay orders are paused because earlier ones were not paid. Please contact support.",
            support: CardsRelaySupportDraft(merchant: "Mock Number", amount: 25, code: "UNPAID_ORDERS_BLOCK")),
        onClose: {}, onContactSupport: { _ in })
        .environment(\.dynamicTypeSize, .accessibility5)
}

#Preview("No mail app") {
    CardsRelaySupportAddressDialog(onCopy: {}, onClose: {})
}

#Preview("Confirmation pending") {
    LegacyModalDialog(
        style: .warning,
        icon: .system("exclamationmark.triangle.fill"),
        heading: String(localized: "Confirmation pending", comment: "Title of the warning when a payment, purchase or registration was sent but its result is not confirmed yet."),
        textBlock1: WalletSendService.unknownBroadcastOutcomeNotice,
        positiveButtonText: String(localized: "OK", comment: "Button that closes an alert or message after the user has read it."),
        positiveButtonAction: {}
    )
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background(Color.dash.backgroundOverlay)
}

/// A notice body with fixed values, for the previews.
private struct DashSpendCardsRelayNoticePreview: View {
    let notice: CardsRelayNotice

    var body: some View {
        DashSpendCardsRelayNoticeBody(
            merchantIconUrl: "",
            merchantTitle: "Mock Number",
            isMixing: false,
            dashBalance: 100_000_000,
            currencySymbol: "$",
            notice: notice
        )
        .background(Color.dash.primaryBackground)
    }
}

#Preview("CardsRelay re-read with a choice") {
    DashSpendFixedContentPreview(quantities: [25: 1], card: .previewCard(soldOut: nil))
}

#Preview("CardsRelay choice gone") {
    DashSpendFixedContentPreview(quantities: [:], card: .previewCard(soldOut: 25))
}

#Preview("CardsRelay premium") {
    DashSpendFixedContentPreview(quantities: [10: 1], card: .previewCard(soldOut: nil, savingsBasisPoints: -150))
}

#Preview("CardsRelay insufficient funds") {
    DashSpendFixedContentPreview(quantities: [25: 1], card: .previewCard(soldOut: nil),
                                 walletRefusal: DashSpendError.insufficientFunds)
}

#Preview("CardsRelay kept after a failed read") {
    DashSpendFixedContentPreview(quantities: [25: 1], card: .previewCard(soldOut: nil),
                                 walletRefusal: DashSpendError.customError(CardsRelayNotice.couldNotLoad.message))
}

#Preview("CardsRelay range") {
    DashSpendRangeContentPreview()
}

private extension CardsRelayMerchant {
    /// A fixed card of $10, $25, $50 and $100 with 5 cards of each in stock, except `soldOut` (a face value), which
    /// has none; every card saves `savingsBasisPoints` (negative: a premium).
    static func previewCard(soldOut: Int?, savingsBasisPoints: Int = 500) -> CardsRelayMerchant {
        let denominations = [10, 25, 50, 100].map { value in
            CardsRelayFixedDenomination(amount: CardsRelayAmount(text: "\(value)"),
                                        stock: value == soldOut ? 0 : 5,
                                        savingsBasisPoints: value == soldOut ? nil : savingsBasisPoints)
        }
        return CardsRelayMerchant(id: "preview-card", isEnabled: true, redeemType: .number,
                                  lowestSavingsBasisPoints: savingsBasisPoints, denominations: .fixed(denominations))
    }

    /// A range card of $5 to $200: 5% up to $52.50, 4% above.
    static let previewRangeCard = CardsRelayMerchant(
        id: "preview-range", isEnabled: true, redeemType: .number, lowestSavingsBasisPoints: 400,
        denominations: .range(min: CardsRelayAmount(text: "5"), max: CardsRelayAmount(text: "200"),
                              bands: [CardsRelaySavingsBand(min: CardsRelayAmount(text: "5"),
                                                            max: CardsRelayAmount(text: "52.50"), basisPoints: 500),
                                      CardsRelaySavingsBand(min: CardsRelayAmount(text: "52.50"),
                                                            max: CardsRelayAmount(text: "200"), basisPoints: 400)]))
}

/// Answers every CardsRelay read with `card`; no network.
private struct DashSpendPreviewCatalogue: CardsRelayCatalogueReading {
    let card: CardsRelayMerchant

    func merchant(id: String) async throws -> CardsRelayMerchant { card }
}

/// Thrown by every preview stand-in call a preview never makes, so none pretends to succeed.
private struct DashSpendPreviewUnavailable: Error {}

/// A signed-in session whose orders all fail; no Keychain, no network.
@MainActor
private final class DashSpendPreviewSession: CTXGiftCardOrdering {
    var isUserSignedIn: Bool { true }
    var isUserSignedInPublisher: AnyPublisher<Bool, Never> { Just(true).eraseToAnyPublisher() }

    func getMerchant(merchantId: String) async throws -> MerchantResponse { throw DashSpendPreviewUnavailable() }

    func purchaseGiftCard(merchantId: String, fiatAmount: String, fiatCurrency: String,
                          cryptoCurrency: String) async throws -> GiftCardResponse {
        throw DashSpendPreviewUnavailable()
    }
}

#if PIGGYCARDS_ENABLED
extension DashSpendPreviewSession: PiggyCardsGiftCardOrdering {
    func getGiftCards(country: String, sourceId: String, merchantId: String) async throws -> [PiggyCardsGiftcard] {
        throw DashSpendPreviewUnavailable()
    }

    func orderGiftCards(merchantId: String, lineItems: [PiggyCardsRepository.OrderLineItem],
                        fiatCurrency: String, cryptoCurrency: String) async throws -> GiftCardInfo {
        throw DashSpendPreviewUnavailable()
    }
}
#endif

/// Pays nothing: every payment fails.
private struct DashSpendPreviewPayments: GiftCardPaying {
    func payWithDashUrl(url paymentUrlString: String, awaitAcceptance: Bool,
                        validate: @escaping (Confirmation) async throws -> Void) async throws -> Data {
        throw DashSpendPreviewUnavailable()
    }

    func payGiftCardOrder(address: String, amount: UInt64,
                          lastCheck: WalletSendService.LastSendCheck?) async throws -> Data {
        throw DashSpendPreviewUnavailable()
    }
}

/// Records nothing.
private struct DashSpendPreviewPurchases: GiftCardPurchaseRecording {
    func record(_ purchase: GiftCardPurchaseRecord) {}
}

extension DashSpendPayViewModel.Dependencies {
    /// What every preview view model runs on: stand-ins that touch no singleton, Keychain, wallet or network. The
    /// catalogue answers with `card`, or fails when there is none.
    @MainActor
    static func preview(card: CardsRelayMerchant? = nil) -> DashSpendPayViewModel.Dependencies {
        let session = DashSpendPreviewSession()
        let catalogue: any CardsRelayCatalogueReading = card.map { DashSpendPreviewCatalogue(card: $0) }
            ?? DashSpendPreviewNoCatalogue()
        #if PIGGYCARDS_ENABLED
        return DashSpendPayViewModel.Dependencies(ctx: session, piggyCards: session, cardsRelay: session,
                                                  cardsRelayCatalogue: catalogue,
                                                  payments: DashSpendPreviewPayments(),
                                                  purchases: DashSpendPreviewPurchases(),
                                                  makeCardsRelayPurchase: { fatalError("previews buy nothing") })
        #else
        return DashSpendPayViewModel.Dependencies(ctx: session, cardsRelay: session, cardsRelayCatalogue: catalogue,
                                                  payments: DashSpendPreviewPayments(),
                                                  purchases: DashSpendPreviewPurchases(),
                                                  makeCardsRelayPurchase: { fatalError("previews buy nothing") })
        #endif
    }
}

/// The catalogue of a preview with no CardsRelay card: every read fails.
private struct DashSpendPreviewNoCatalogue: CardsRelayCatalogueReading {
    func merchant(id: String) async throws -> CardsRelayMerchant { throw DashSpendPreviewUnavailable() }
}

/// The fixed-card content of the CardsRelay card `card`, loaded the way the screen loads it. «Re-read with a choice»:
/// $10, $25, $50 and $100 in stock, the cart holds one $25 card, so the cost line and Continue are on and the panel
/// says «One card per order». «Choice gone»: the $25 card is sold out and the cart is empty, so the $25 «+» is off.
/// Fixed values, no network.
private struct DashSpendFixedContentPreview: View {
    @State var quantities: [Decimal: Int]
    @StateObject private var viewModel: DashSpendPayFixedPreviewViewModel

    init(quantities: [Decimal: Int], card: CardsRelayMerchant, walletRefusal: Error? = nil) {
        _quantities = State(initialValue: quantities)
        _viewModel = StateObject(wrappedValue: DashSpendPayFixedPreviewViewModel(provider: .cardsRelay, card: card,
                                                                                walletRefusal: walletRefusal))
    }

    var body: some View {
        DashSpendFixedContent(viewModel: viewModel, quantities: $quantities, onAction: {})
            .background(Color.dash.primaryBackground)
            // The screen sets the amount from the cart as it is edited; here the cart is given, so it is set once
            // the offer has loaded.
            .onChange(of: viewModel.cardsRelayLoadChanges) { _ in
                let total = quantities.reduce(Decimal(0)) { $0 + $1.key * Decimal($1.value) }
                viewModel.updateTotalAmount(total, quantities: quantities)
            }
    }
}

/// The range content of a CardsRelay range card ($5 to $200), loaded the way the screen loads it, with $52.75 typed:
/// the cost line at 4% and Continue on. Fixed values, no network.
private struct DashSpendRangeContentPreview: View {
    @State private var quantities: [Decimal: Int] = [:]
    @StateObject private var viewModel = DashSpendPayFixedPreviewViewModel(provider: .cardsRelay,
                                                                           card: .previewRangeCard)

    var body: some View {
        DashSpendFlexibleContent(viewModel: viewModel, quantities: $quantities, onAction: { _ in })
            .background(Color.dash.primaryBackground)
            .onChange(of: viewModel.cardsRelayLoadChanges) { _ in viewModel.input = "52.75" }
    }
}

private class DashSpendPayFixedPreviewViewModel: DashSpendPayViewModel {
    override var isMixing: Bool { false }
    override func subscribeToUpdates() {}
    override func unsubscribeFromAll() {}

    /// What the wallet checks refuse in this preview; nil for none.
    private let walletRefusal: Error?

    /// Sets `walletRefusal` instead of checking the wallet and the network, so the preview shows a fixed outcome.
    override func checkAmountForErrors() { error = walletRefusal }

    /// With `card`, the CardsRelay offer loads from a catalogue that answers with it.
    init(provider: GiftCardProvider = .ctx, card: CardsRelayMerchant? = nil, walletRefusal: Error? = nil) {
        self.walletRefusal = walletRefusal
        let providerId = provider == .cardsRelay ? "cardsrelay" : "ctx"
        let merchant = ExplorePointOfUse(
            id: 2,
            name: "Domino's",
            category: .merchant(
                ExplorePointOfUse.Merchant(
                    merchantId: "dominos-123",
                    paymentMethod: .giftCard,
                    type: .online,
                    deeplink: nil,
                    savingsBasisPoints: 500,
                    denominationsType: "fixed",
                    denominations: [],
                    redeemType: "online",
                    giftCardProviders: [
                        ExplorePointOfUse.Merchant.GiftCardProviderInfo(
                            providerId: providerId, savingsPercentage: 500,
                            denominationsType: "fixed", sourceId: card?.id
                        )
                    ]
                )
            ),
            active: true,
            city: nil,
            territory: nil,
            address1: nil,
            address2: nil,
            address3: nil,
            address4: nil,
            latitude: nil,
            longitude: nil,
            website: nil,
            phone: nil,
            logoLocation: nil,
            coverImage: nil,
            source: providerId
        )
        super.init(merchant: merchant, provider: provider, dependencies: .preview(card: card))
        merchantTitle = "Domino's"
        isFixedDenomination = true
        if card == nil {
            denominations = [5, 25, 50, 100]
        } else {
            // The read the screen starts when the Confirm sheet closes; it loads the offer from the catalogue above.
            confirmSheetDidClose()
        }
    }
}

private class DashSpendPayPreviewViewModel: DashSpendPayViewModel {
    override var isMixing: Bool { false }
    override func subscribeToUpdates() {}
    override func unsubscribeFromAll() {}

    init() {
        let merchant = ExplorePointOfUse(
            id: 1,
            name: "Amazon",
            category: .merchant(
                ExplorePointOfUse.Merchant(
                    merchantId: "amazon-123",
                    paymentMethod: .giftCard,
                    type: .online,
                    deeplink: nil,
                    savingsBasisPoints: 1000,
                    denominationsType: "range",
                    denominations: [],
                    redeemType: "online",
                    giftCardProviders: [
                        ExplorePointOfUse.Merchant.GiftCardProviderInfo(
                            providerId: "ctx", savingsPercentage: 1000,
                            denominationsType: "range", sourceId: nil
                        )
                    ]
                )
            ),
            active: true,
            city: nil,
            territory: nil,
            address1: nil,
            address2: nil,
            address3: nil,
            address4: nil,
            latitude: nil,
            longitude: nil,
            website: nil,
            phone: nil,
            logoLocation: nil,
            coverImage: nil,
            source: "ctx"
        )
        super.init(merchant: merchant, provider: .ctx, dependencies: .preview())
        merchantTitle = "Amazon"
        minimumAmount = 5
        maximumAmount = 100
    }
}
