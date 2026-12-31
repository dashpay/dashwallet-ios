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

import SwiftDashSDK
import SwiftUI
import UniformTypeIdentifiers
import DashUIKit

struct GiftCardDetailsView: View {
    @StateObject private var viewModel: GiftCardDetailsViewModel
    @State private var showHowToUse = false
    @State private var originalBrightness: CGFloat = -1
    @State private var redeemRoute: RedeemLinkRoute?
    @State private var isOnScreen = false
    @Binding var backNavigationRequested: Bool
    var onShowBackButton: (Bool) -> Void
    var onOpenTransaction: ((Transaction) -> Void)?
    var onOpenShieldedPayment: ((ShieldedActivityItem) -> Void)?
    private let selectedCardIndex: Int
    private let isPreview: Bool
    private let shouldObserve: Bool
    
    init(
        purchase: GiftCardPurchaseKey,
        selectedCardIndex: Int = 0,
        backNavigationRequested: Binding<Bool>,
        onShowBackButton: @escaping (Bool) -> Void,
        onOpenTransaction: ((Transaction) -> Void)? = nil,
        onOpenShieldedPayment: ((ShieldedActivityItem) -> Void)? = nil
    ) {
        _viewModel = StateObject(wrappedValue: GiftCardDetailsViewModel(purchase: purchase))
        _backNavigationRequested = backNavigationRequested
        self.onShowBackButton = onShowBackButton
        self.onOpenTransaction = onOpenTransaction
        self.onOpenShieldedPayment = onOpenShieldedPayment
        self.selectedCardIndex = selectedCardIndex
        self.isPreview = false
        self.shouldObserve = true
    }

    init(
        viewModel: GiftCardDetailsViewModel,
        selectedCardIndex: Int = 0,
        backNavigationRequested: Binding<Bool>,
        onShowBackButton: @escaping (Bool) -> Void,
        onOpenTransaction: ((Transaction) -> Void)? = nil,
        onOpenShieldedPayment: ((ShieldedActivityItem) -> Void)? = nil
    ) {
        _viewModel = StateObject(wrappedValue: viewModel)
        _backNavigationRequested = backNavigationRequested
        self.onShowBackButton = onShowBackButton
        self.onOpenTransaction = onOpenTransaction
        self.onOpenShieldedPayment = onOpenShieldedPayment
        self.selectedCardIndex = selectedCardIndex
        self.isPreview = false
        self.shouldObserve = false
    }

    fileprivate init(previewViewModel: GiftCardDetailsViewModel) {
        _viewModel = StateObject(wrappedValue: previewViewModel)
        _backNavigationRequested = .constant(false)
        self.onShowBackButton = { _ in }
        self.onOpenTransaction = nil
        self.selectedCardIndex = 0
        self.isPreview = true
        self.shouldObserve = false
    }
    
    /// A CardsRelay screen can be taller than a small iPhone allows; the sheet sizes itself to its content up to
    /// this much, and the content scrolls beyond it.
    private static var maxScrollHeight: CGFloat { UIScreen.main.bounds.height * 0.8 }
    @State private var contentHeight: CGFloat = 0

    var body: some View {
        // The container keeps its identity, so the appearance callbacks below fire once.
        VStack(spacing: 0) {
            if viewModel.uiState.cardsRelay == nil {
                ScrollView(showsIndicators: false) {
                    content
                }
            } else {
                ScrollView {
                    content
                        .onGeometryChange(for: CGFloat.self, of: \.size.height) { contentHeight = $0 }
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(height: contentHeight == 0 ? nil : min(contentHeight, Self.maxScrollHeight))
            }
        }
        .background(Color.dash.primaryBackground)
        .onAppear {
            guard !isPreview else { return }
            isOnScreen = true
            if shouldObserve {
                viewModel.startObserving()
            }
            viewModel.cardViewAppeared()
            setMaxBrightness(true)
        }
        .onDisappear {
            guard !isPreview else { return }
            isOnScreen = false
            if shouldObserve {
                viewModel.stopObserving()
            }
            viewModel.cardViewDisappeared()
            setMaxBrightness(false)
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
            viewModel.appActivityChanged(isActive: false)
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in
            viewModel.appActivityChanged(isActive: false)
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            viewModel.appActivityChanged(isActive: true)
        }
        .fullScreenCover(item: $redeemRoute, onDismiss: {
            // If the sheet went away together with the browser, nothing would lower the brightness again.
            guard isOnScreen else { return }
            setMaxBrightness(true)
        }) { route in
            GiftCardRedeemWebScreen(
                link: route.link,
                merchantName: viewModel.uiState.merchantName,
                challenge: route.challenge,
                onCopyChallenge: { GiftCardSheetFeedback.copySensitive($0) }
            )
        }
    }

    private var content: some View {
        VStack(spacing: 20) {
            if viewModel.uiState.showsMerchant {
                merchantHeaderSection
            }
            giftCardInfoSection

            if viewModel.uiState.cardsRelay == nil && viewModel.uiState.needsSignIn && selectedCard?.lacksNumberAndLink == true {
                signInNotice
            }

            if viewModel.uiState.isPaidFromShieldedBalance {
                shieldedPaymentSection
            } else {
                transactionDetailsSection
                    .disabled((viewModel.uiState.isOnItsWay || viewModel.uiState.cardsRelay != nil)
                        && viewModel.uiState.transaction == nil)
            }
            if viewModel.uiState.cardsRelay?.orderHelpUrl != nil {
                orderHelpSection
            }
            if viewModel.uiState.showsContactSupport {
                contactSupportSection
            }
            if !viewModel.uiState.isOnItsWay {
                howToUseSection
            }
            poweredBySection
        }
        .padding(.horizontal, 20)
    }

    private var merchantHeaderSection: some View {
        GiftCardDetailsMerchantHeader(
            merchantIcon: viewModel.uiState.merchantIcon,
            merchantIconUrl: viewModel.uiState.merchantIconUrl,
            merchantName: viewModel.uiState.merchantName,
            purchaseDateText: purchaseDateText
        )
    }

    private var giftCardInfoSection: some View {
        GiftCardDetailsInfoCard(
            formattedPrice: selectedCard?.formattedPrice ?? viewModel.uiState.shownPrice,
            isPaidFromShieldedBalance: viewModel.uiState.isPaidFromShieldedBalance,
            card: selectedCard,
            isLoadingCardDetails: viewModel.uiState.isLoadingCardDetails,
            hasBeenPollingForLongTime: viewModel.uiState.hasBeenPollingForLongTime,
            loadingError: viewModel.uiState.loadingError,
            orderEndedMessage: viewModel.uiState.orderEndedMessage,
            onRetryLoading: viewModel.uiState.canRetryLoading ? { viewModel.retryLoadingCardDetails() } : nil,
            isOnItsWay: viewModel.uiState.isOnItsWay,
            cardsRelay: viewModel.uiState.cardsRelay,
            copiesCodeOnRedeem: RedeemLinkPolicy.codeToCopy(
                route: linkRoute(for: selectedCard?.redeemLink),
                challenge: selectedCard?.challengeCode
            ) != nil,
            onRedeemLink: redeem,
            onCopy: { GiftCardSheetFeedback.copySensitive($0) }
        )
    }

    private var signInNotice: some View {
        Text(String(
            localized: "Sign in to DashSpend and reopen this purchase to see your gift card.",
            comment: "DashSpend › Gift card details: text shown instead of the gift card when the user is signed out of the provider. DashSpend is a feature name."
        ))
        .font(.subheadline)
        .foregroundColor(.dash.tertiaryText)
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 24)
    }

    private var selectedCard: GiftCardDetailsCardItem? {
        if viewModel.uiState.cards.indices.contains(selectedCardIndex) {
            return viewModel.uiState.cards[selectedCardIndex]
        }
        return viewModel.uiState.cards.first
    }

    private var transactionDetailsSection: some View {
        detailsRow(transactionDetailsTitle) {
            guard let transaction = viewModel.uiState.transaction else { return }
            onOpenTransaction?(transaction)
        }
    }

    /// Nothing stands here while the history does not have the payment.
    @ViewBuilder private var shieldedPaymentSection: some View {
        if let payment = viewModel.uiState.cardsRelay?.shielded?.paymentRow {
            detailsRow(transactionDetailsTitle) { onOpenShieldedPayment?(payment) }
        }
    }

    private var transactionDetailsTitle: String {
        String(localized: "View transaction details", comment: "DashSpend › Gift card details: button that opens the Dash payment of this gift card.")
    }

    private var contactSupportSection: some View {
        detailsRow(String(localized: "Contact Support", comment: "DashSpend › Gift card details: row title, a verb phrase: write to the support team about this purchase.")) {
            Task { await viewModel.contactCardsRelaySupport() }
        }
    }

    private var orderHelpSection: some View {
        detailsRow(String(localized: "Order help", comment: "DashSpend › Gift card details: row title, a noun: opens the gift card provider's web page with help about this order.")) {
            Task {
                if let url = await viewModel.openCardsRelayOrderHelp() {
                    GiftCardSheetFeedback.copyUnopenedPage(url)
                }
            }
        }
    }

    private func detailsRow(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Text(title)
                    .font(.subheadMedium)
                    .foregroundColor(.dash.primaryText)

                Spacer()

                Image("greyarrow")
                    .resizable()
                    .scaledToFit()
                    .frame(width: 12, height: 12)
            }
            .frame(height: 46)
            .padding(6)
            .padding(.horizontal, 14)
            .background(Color.dash.secondaryBackground)
            .clipShape(.rect(cornerRadius: 20))
        }
    }

    @ViewBuilder
    private var howToUseSection: some View {
        Group {
            if !showHowToUse {
                Button(action: {
                    withAnimation {
                        showHowToUse = true
                    }
                }) {
                    Text(String(localized: "See how to use this gift card", comment: "DashSpend › Gift card details: button that shows the How to use section."))
                        .font(.subheadMedium)
                        .foregroundColor(.dash.blue)
                }
                .padding(.horizontal, 16)
            } else {
                GiftCardDetailsHowToUseSection(
                    isLinkCard: selectedCard?.redeemLink != nil,
                    hasChallenge: selectedCard?.challengeCode != nil,
                    showsSelfCheckout: !(selectedCard?.needsNumberAtCashier ?? false)
                )
            }
        }
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity)
    }

    private var poweredBySection: some View {
        GiftCardDetailsPoweredBySection(provider: viewModel.uiState.provider)
            .padding(.bottom, 8)
    }

    private var purchaseDateText: String? {
        guard let date = viewModel.uiState.purchaseDate else { return nil }
        return dateFormatter.string(from: date)
    }

    private func linkRoute(for link: String?) -> RedeemLinkPolicy.Route {
        RedeemLinkPolicy.route(
            link,
            ctxBaseURL: CTXConstants.baseURI,
            canRefuseUploads: GiftCardRedeemWebViewModel.canRefuseUploads,
            canRefuseLocation: GiftCardRedeemWebViewModel.canRefuseLocation
        )
    }

    private func redeem(_ link: String) {
        let destination = linkRoute(for: link)
        let challenge = selectedCard?.challengeCode ?? viewModel.uiState.cardsRelay?.redeemChallenge

        switch destination {
        case .inApp:
            setMaxBrightness(false)
            redeemRoute = RedeemLinkRoute(link: link, challenge: challenge)
        case .browser(let url):
            if let code = RedeemLinkPolicy.codeToCopy(route: destination, challenge: challenge) {
                GiftCardSheetFeedback.copySensitive(code)
            }
            UIApplication.shared.open(url)
        case .blocked:
            GiftCardSheetFeedback.copyBlockedLink(link)
        }
    }

    private func setMaxBrightness(_ enable: Bool) {
        if enable {
            // Save original brightness
            if originalBrightness < 0 {
                originalBrightness = UIScreen.main.brightness
            }

            UIScreen.main.brightness = 1.0
        } else {
            // Restore original brightness
            if originalBrightness >= 0 {
                UIScreen.main.brightness = originalBrightness
                originalBrightness = -1
            }
        }
    }
    
    private var dateFormatter: DateFormatter {
        let formatter = DateFormatter()
        // en_US stays "MMMM dd, yyyy 'at' h:mm a"; other locales get their own order, words and clock (`j`).
        formatter.setLocalizedDateFormatFromTemplate("MMMMddyyyyjmm")
        return formatter
    }
}

private struct RedeemLinkRoute: Identifiable {
    let id = UUID()
    let link: String
    let challenge: String?
}

@MainActor
enum GiftCardSheetFeedback {
    private static let clipboardLifetime: TimeInterval = 120
    private static weak var noticeView: UIView?

    /// Copies a card secret so that it stays on this device and leaves the pasteboard after two minutes.
    static func copySensitive(_ value: String) {
        UIPasteboard.general.setItems(
            [[UTType.utf8PlainText.identifier: value]],
            options: [
                .localOnly: true,
                .expirationDate: Date().addingTimeInterval(clipboardLifetime),
            ]
        )
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        showNotice(String(localized: "Copied", comment: "Shown after something is copied to the clipboard. A past participle: it has been copied."))
    }

    static func showBlockedLinkNotice() {
        showNotice(String(localized: "This link can't be opened here.",
            comment: "DashSpend › Gift card details: short message when the gift card link is not a web page the app can open."))
    }

    /// A paid card behind a link the app will not open stays reachable: the buyer gets the link itself.
    static func copyBlockedLink(_ link: String) {
        UIPasteboard.general.setItems(
            [[UTType.utf8PlainText.identifier: link]],
            options: [
                .localOnly: true,
                .expirationDate: Date().addingTimeInterval(clipboardLifetime),
            ]
        )
        UINotificationFeedbackGenerator().notificationOccurred(.warning)
        showNotice(String(localized: "Link copied. Contact support to redeem.",
                          comment: "DashSpend › Gift card details: short message after the gift card link was copied because it cannot be opened."))
    }

    /// A web page the device will not open stays reachable: the user gets its address.
    static func copyUnopenedPage(_ url: URL) {
        UIPasteboard.general.setItems(
            [[UTType.utf8PlainText.identifier: url.absoluteString]],
            options: [
                .localOnly: true,
                .expirationDate: Date().addingTimeInterval(clipboardLifetime),
            ]
        )
        UINotificationFeedbackGenerator().notificationOccurred(.warning)
        showNotice(String(localized: "Can't open the page. Link copied.",
                          comment: "DashSpend › Gift card details: short message after a web page could not be opened in the browser and its link was copied."))
    }

    static func hideNotice() {
        noticeView?.dw_hideInfoHUD()
    }

    // Shown over the topmost controller so it appears above the gift card sheet and the redeem screen.
    private static func showNotice(_ text: String) {
        let windowScene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first
        let keyWindow = windowScene?.windows.first(where: { $0.isKeyWindow }) ?? windowScene?.windows.first
        noticeView = keyWindow?.rootViewController?.topController().view
        noticeView?.dw_showInfoHUD(withText: text)
    }
}

#Preview("Barcode + PIN") {
    GiftCardDetailsView(previewViewModel: .previewBarcodeCard())
}

#Preview("Claim Link") {
    GiftCardDetailsView(previewViewModel: .previewClaimLinkCard())
}

#Preview("Loading State") {
    GiftCardDetailsView(previewViewModel: .previewLoadingCard())
}

#Preview("CardsRelay card on its way") {
    GiftCardDetailsView(previewViewModel: .previewOnItsWayCard())
}

#Preview("CardsRelay order help") {
    var state = CardsRelayCardState(order: .refunded)
    state.orderId = "ord_preview"
    return GiftCardDetailsView(previewViewModel: .previewCardsRelayCard(state))
}

#Preview("CardsRelay refunded") {
    GiftCardDetailsView(previewViewModel: .previewCardsRelayCard(CardsRelayCardState(
        order: .refunded, refundAmount: "0.4999", refundTxId: String(repeating: "ab", count: 32))))
}

#Preview("CardsRelay received card") {
    GiftCardDetailsView(previewViewModel: .previewCardsRelayCard(CardsRelayCardState(cards: [
        CardsRelayStoredCard(redeemType: "barcode", number: "6006 4912 3456 7890 123", pin: "1234",
                             barcodeValue: "600649123456789012", barcodeFormat: "code128", redeemUrl: nil,
                             redeemUrlChallenge: nil),
    ])))
}

// MARK: - Previews of a purchase paid from the shielded balance

private struct ShieldedCardPreview: View {
    private static let card = CardsRelayStoredCard(
        redeemType: "barcode", number: "6006 4912 3456 7890 123", pin: "1234", barcodeValue: "600649123456789012",
        barcodeFormat: "code128", redeemUrl: nil, redeemUrlChallenge: nil)

    private static func state(_ payment: CardsRelayPaymentState, _ order: CardsRelayOrderState? = .waiting,
                              _ change: (inout CardsRelayCardState) -> Void = { _ in }) -> CardsRelayCardState {
        var state = CardsRelayCardState(order: order, orderId: "ord_preview", shielded: .init(
            payment: payment, merchantName: "Mock Number", merchantIconUrl: nil, price: 25,
            startedAt: Date(timeIntervalSince1970: 1_713_657_600)))
        change(&state)
        return state
    }

    static let paid = [
        state(.paid), state(.paid) { $0.isTakingLonger = true }, state(.paid, .underpaid), state(.paid, .expired),
        state(.paid, .cancelled), state(.paid, .refundPending),
        state(.paid, .refunded) {
            $0.refundAmount = "0.4999"
            $0.refundTxId = String(repeating: "ab", count: 32)
        },
        state(.paid, .refunded) { $0.refundAmount = "0.4999" }, state(.paid, .rejected),
        state(.paid) { $0.notice = .signInRequired }, state(.paid) { $0.notice = .otherAccount },
    ]
    /// With its payment in the history, so that «View transaction details» stands on the screen.
    private static let withDetails = state(.possiblyPaid) {
        $0.shielded?.paymentRow = ShieldedActivityItem(row: PersistentShieldedActivity(
            walletId: Data(), accountIndex: 0, entryId: Data(), kindTag: ShieldedActivityItem.Kind.sent.rawValue,
            direction: ShieldedActivityItem.Direction.outgoing.rawValue,
            status: ShieldedActivityItem.Status.pending.rawValue, amount: 50_000_000_000, fee: 0, hasFee: false,
            blockHeight: 0, hasBlockHeight: false, createdAtMs: 1_713_657_600_000, identityId: Data(),
            counterparty: Data(), memo: Data(), noteCmxs: Data(), spentNullifiers: Data()))
    }
    static let possiblyPaid = [
        withDetails, state(.possiblyPaid), state(.possiblyPaid, .rejected), state(.possiblyPaid, .expired),
        state(.possiblyPaid, .cancelled), state(.possiblyPaid) { $0.notice = .signInRequired },
        state(.possiblyPaid) { $0.notice = .otherAccount },
    ]
    static let other = [
        state(.notSent), state(.notSent) { $0.notice = .signInRequired },
        state(.notSent) { $0.notice = .otherAccount }, state(.paid, nil) { $0.cards = [card] },
        CardsRelayCardState(orderId: "ord_preview"), CardsRelayCardState(isUnreadable: true, orderId: "ord_preview"),
    ]

    let states: [CardsRelayCardState]

    var body: some View {
        ScrollView {
            VStack(spacing: 32) {
                ForEach(states.indices, id: \.self) {
                    GiftCardDetailsView(previewViewModel: .previewShieldedCard(states[$0]))
                }
            }
        }
        .background(Color.dash.primaryBackground)
    }
}

#Preview("Shielded, paid") { ShieldedCardPreview(states: ShieldedCardPreview.paid) }

#Preview("Shielded, paid, dark") {
    ShieldedCardPreview(states: ShieldedCardPreview.paid).preferredColorScheme(.dark)
}

#Preview("Shielded, possibly paid") { ShieldedCardPreview(states: ShieldedCardPreview.possiblyPaid) }

#Preview("Shielded, possibly paid, dark") {
    ShieldedCardPreview(states: ShieldedCardPreview.possiblyPaid).preferredColorScheme(.dark)
}

#Preview("Shielded, not sent, card, not read") { ShieldedCardPreview(states: ShieldedCardPreview.other) }

#Preview("Shielded, not sent, card, not read, dark") {
    ShieldedCardPreview(states: ShieldedCardPreview.other).preferredColorScheme(.dark)
}
