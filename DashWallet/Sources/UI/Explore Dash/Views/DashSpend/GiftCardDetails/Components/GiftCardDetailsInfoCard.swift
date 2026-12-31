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

import SwiftUI
import DashUIKit

struct GiftCardDetailsInfoCard: View {
    /// `nil` hides the row: the price is not known yet.
    let formattedPrice: String?
    var isPaidFromShieldedBalance = false
    let card: GiftCardDetailsCardItem?
    let isLoadingCardDetails: Bool
    let hasBeenPollingForLongTime: Bool
    let loadingError: Error?
    /// Shown instead of the generic failure text when the order ended without a card.
    var orderEndedMessage: String? = nil
    /// Offered when the poller gave up on a run of failures; nil hides the affordance.
    var onRetryLoading: (() -> Void)? = nil
    /// The card is bought and not there yet: says so in the barcode's place, and leaves out what speaks of a number.
    var isOnItsWay: Bool = false
    /// The order state of a CardsRelay purchase; its message and refund rows replace the provider's own states.
    var cardsRelay: CardsRelayCardState?
    var copiesCodeOnRedeem = false
    let onRedeemLink: (String) -> Void
    let onCopy: (String) -> Void

    private var isClaimLink: Bool { card?.isClaimLink ?? false }
    @Environment(\.displayScale)
    private var displayScale

    private func isSquareBarcode(_ image: UIImage) -> Bool {
        image.size.width == image.size.height
    }

    var body: some View {
        VStack(spacing: 2) {
            if let received = cardsRelay?.cards.first {
                cardsRelayCardSection(CardsRelayCardContent(received))
            } else {
                barcodeSection
                detailsRowsSection
            }
        }
        .background(Color.dash.secondaryBackground)
        .cornerRadius(20)
    }

    @ViewBuilder
    private var barcodeSection: some View {
        if let message = cardsRelay?.message {
            messageBlock(message)
        } else if cardsRelay != nil {
            // The stored read is not looked at yet: the place is kept and nothing is said.
            RoundedRectangle(cornerRadius: 8)
                .fill(Color(UIColor.systemGray6))
                .frame(height: 72)
                .padding(.horizontal, 6)
                .padding(.top, 6)
        } else if isClaimLink {
            EmptyView()
        } else if let barcodeImage = card?.barcodeImage {
            Image(uiImage: barcodeImage)
                .interpolation(.none)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: 200, height: isSquareBarcode(barcodeImage) ? 200 : 80)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 20)
        } else {
            ZStack {
                RoundedRectangle(cornerRadius: 8)
                    .fill(Color(UIColor.systemGray6))
                    .frame(minHeight: 72, maxHeight: isOnItsWay ? nil : 72)

                if isOnItsWay {
                    Text(String(localized: "Your gift card is on its way", comment: "DashSpend › Gift card details: heading shown in the place of the barcode after paying, while the card is still being prepared."))
                        .font(.footnote)
                        .foregroundColor(.dash.tertiaryText)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                } else if isLoadingCardDetails {
                    if hasBeenPollingForLongTime {
                        Text(String(localized: "As soon as your code is generated, it will be displayed here",
                            comment: "DashSpend › Gift card details: text shown while the provider is still creating the gift card code."))
                            .font(.footnote)
                            .foregroundColor(.dash.tertiaryText)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 50)
                    } else {
                        SwiftUI.ProgressView()
                            .progressViewStyle(CircularProgressViewStyle())
                            .scaleEffect(0.8)
                    }
                } else if loadingError != nil {
                    VStack(spacing: 6) {
                        Text(orderEndedMessage ?? String(localized: "Failed to load barcode",
                            comment: "DashSpend › Gift card details: error message when the gift card's barcode could not be loaded."))
                            .font(.footnote)
                            .foregroundColor(.dash.red)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 24)

                        if let onRetryLoading {
                            Button(action: onRetryLoading) {
                                Text(String(localized: "Retry", comment: "Button, a verb: try the failed action again."))
                                    .font(.footnote.weight(.medium))
                                    .foregroundColor(.dash.blue)
                            }
                        }
                    }
                } else if card?.needsNumberAtCashier == true {
                    Text(String(localized: "Show the card number to the cashier",
                        comment: "DashSpend › Gift card details: text shown in place of a barcode when the cashier needs the card number."))
                        .font(.footnote)
                        .foregroundColor(.dash.tertiaryText)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                }
            }
            .padding(.horizontal, 6)
            .padding(.top, 6)
        }
    }

    // MARK: - A received CardsRelay card

    /// With a redeem link the link comes first; otherwise the barcode leads, as for the other providers.
    private func cardsRelayCardSection(_ content: CardsRelayCardContent) -> some View {
        VStack(spacing: 2) {
            if content.link == nil {
                cardsRelayBarcode(content)
            }

            priceRows

            cardsRelayLink(content)

            if let challenge = content.challenge {
                cardValueRow(title: String(localized: "Challenge", comment: "DashSpend › Gift card details: row title, a noun: the challenge code the gift card web page asks for."), value: challenge,
                             onCopy: { onCopy(challenge) })
            }

            if content.link != nil {
                cardsRelayBarcode(content)
            }

            if let number = content.number {
                cardValueRow(title: String(localized: "Card number", comment: "DashSpend › Gift card details: row title, the gift card's number."), value: number,
                             onCopy: { onCopy(number) })
            }

            if let pin = content.pin {
                cardValueRow(title: String(localized: "Card PIN", comment: "DashSpend › Gift card details: row title, the gift card's PIN code."), value: pin,
                             onCopy: { onCopy(pin) })
            }

            if content.showsCashierInstructions {
                cashierInstructionsRow(text: content.cashierInstruction)
            }
        }
        .padding(.horizontal, 14)
    }

    @ViewBuilder
    private func cardsRelayBarcode(_ content: CardsRelayCardContent) -> some View {
        switch content.barcode {
        case let .picture(image, isWide):
            // White behind it in dark mode too, and no smoothing, so that a till can read it.
            let width = CardsRelayBarcodeRenderer.displayWidth(
                modules: image.size.width, maxWidth: isWide ? min(290, UIScreen.main.bounds.width - 84) : 180,
                displayScale: displayScale)
            Image(uiImage: image)
                .interpolation(.none)
                .resizable()
                .frame(width: width, height: isWide ? 100 : width)
                .padding(8)
                .background(Color.white)
                .cornerRadius(8)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .accessibilityLabel(Text(String(localized: "Gift card barcode", comment: "DashSpend › Gift card details: VoiceOver label of the picture of the gift card's barcode.")))
        case .text(let value):
            cardValueRow(title: String(localized: "Barcode", comment: "DashSpend › Gift card details: row title, a noun: the text value of a gift card barcode that could not be drawn as a picture."), value: value,
                         onCopy: { onCopy(value) })
        case nil:
            EmptyView()
        }
    }

    @ViewBuilder
    private func cardsRelayLink(_ content: CardsRelayCardContent) -> some View {
        switch content.link {
        case .open(let url):
            // The title and its action on one line: a value row would put the action under an empty value.
            HStack {
                Text(String(localized: "Redeem page", comment: "DashSpend › Gift card details: row title, a noun: the web page where the gift card is claimed."))
                    .font(.subheadMedium)
                    .foregroundColor(.dash.tertiaryText)

                Spacer()

                Button(action: { onRedeemLink(url.absoluteString) }) {
                    Text(String(localized: "See card details", comment: "DashSpend › Gift card details: button, a verb phrase: open the redeem web page that shows the gift card's details."))
                        .font(.footnote)
                        .fontWeight(.medium)
                        .foregroundColor(.dash.blue)
                        .padding(.vertical, 8)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .padding(.vertical, 12)
        case .text(let text):
            cardValueRow(title: String(localized: "Redeem link", comment: "DashSpend › Gift card details: row title, a noun: the web address where the gift card is claimed, shown as text because it cannot be opened."), value: text,
                         onCopy: { onCopy(text) })
        case nil:
            EmptyView()
        }
    }

    private func messageBlock(_ message: CardsRelayCardState.Message) -> some View {
        VStack(spacing: 4) {
            Text(message.title)
                .font(.subheadMedium)
                .foregroundColor(.dash.primaryText)

            ForEach(message.lines, id: \.self) { line in
                Text(line)
                    .font(.footnote)
                    .foregroundColor(.dash.tertiaryText)
            }
        }
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 24)
        .padding(.vertical, 20)
        .frame(maxWidth: .infinity, minHeight: 72)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color(UIColor.systemGray6)))
        .padding(.horizontal, 6)
        .padding(.top, 6)
        // One element for VoiceOver: the state is read as a whole.
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var originalPriceRow: some View {
        if let formattedPrice {
            textValueRow(
                title: String(localized: "Original Price", comment: "DashSpend › Gift card details: row title, the gift card's value before the discount."),
                value: formattedPrice
            )
        }
    }

    /// The way of payment is named for a shielded purchase only, and says nothing of whether it went through.
    @ViewBuilder private var priceRows: some View {
        originalPriceRow

        if isPaidFromShieldedBalance {
            textValueRow(
                title: String(localized: "Payment method", comment: "DashSpend › Gift card details: row title, the balance the gift card is paid from."),
                value: String(localized: "Shielded balance", comment: "DashSpend › Gift card details: value of the Payment method row, the private Shielded balance.")
            )
        }
    }

    @ViewBuilder private var refundRows: some View {
        if let amount = cardsRelay?.shownRefundAmount {
            textValueRow(title: String(localized: "Refunded amount", comment: "DashSpend › Gift card details: row title, a noun: the amount of Dash returned to the wallet for a refunded order."), value: "\(amount) DASH")
        }

        if let txId = cardsRelay?.shownRefundTxId {
            cardValueRow(title: String(localized: "Refund transaction ID", comment: "DashSpend › Gift card details: row title, a noun: the identifier of the Dash transaction that returned the payment."), value: txId,
                         isCutInMiddle: true, onCopy: { onCopy(txId) })
        }
    }

    @ViewBuilder
    private var detailsRowsSection: some View {
        if isClaimLink {
            VStack(spacing: 20) {
                originalPriceRow

                if let challengeCode = card?.challengeCode {
                    cardValueRow(
                        title: String(localized: "Challenge", comment: "DashSpend › Gift card details: row title, a noun: the challenge code the gift card web page asks for."),
                        value: challengeCode,
                        onCopy: {
                            onCopy(challengeCode)
                        }
                    )
                }

                if let redeemLink = card?.redeemLink {
                    DashButton(
                        text: copiesCodeOnRedeem
                            ? String(localized: "Copy code and open link",
                                comment: "DashSpend › Gift card details: button that copies the challenge code and opens the gift card web page.")
                            : String(localized: "Redeem gift card",
                                comment: "DashSpend › Gift card details: button, a verb phrase: open the web page where the gift card is claimed."),
                        style: .filledBlue,
                        action: { onRedeemLink(redeemLink) }
                    )
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 20)
            .padding(.bottom, 20)
        } else {
            VStack(spacing: 2) {
                priceRows

                if let cardNumber = card?.cardNumber {
                    cardValueRow(
                        title: String(localized: "Card number", comment: "DashSpend › Gift card details: row title, the gift card's number."),
                        value: cardNumber,
                        onCopy: {
                            onCopy(cardNumber)
                        }
                    )
                }

                if let cardPin = card?.cardPin {
                    cardValueRow(
                        title: String(localized: "Card PIN", comment: "DashSpend › Gift card details: row title, the gift card's PIN code."),
                        value: cardPin,
                        onCopy: {
                            onCopy(cardPin)
                        }
                    )
                }

                refundRows

                if !isOnItsWay {
                    cashierInstructionsRow()
                }
            }
            .padding(.horizontal, 14)
        }
    }

    private func cashierInstructionsRow(text: String? = nil) -> some View {
        multilineValueRow(
            title: String(localized: "Cashier instructions", comment: "DashSpend › Gift card details: row title, what to tell the cashier."),
            value: text ?? String(
                localized: "Tell the cashier that you'd like to pay with a gift card and share the card number and pin.",
                comment: "DashSpend › Gift card details: in-store instruction for paying with the gift card. Pin = the card's PIN code."
            )
        )
    }

    private func textValueRow(title: String, value: String) -> some View {
        HStack(alignment: .top, spacing: 0) {
            Text(title)
                .font(.subheadMedium)
                .foregroundColor(.dash.tertiaryText)

            Spacer()

            Text(value)
                .font(.subhead)
                .foregroundColor(.dash.primaryText)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(.vertical, 12)
    }

    private func cardValueRow(title: String, value: String, isCutInMiddle: Bool = false,
                              onCopy: @escaping () -> Void) -> some View {
        HStack(alignment: .center) {
            Text(title)
                .font(.subheadMedium)
                .foregroundColor(.dash.tertiaryText)

            Spacer()

            HStack(spacing: 6) {
                Text(value)
                    .font(.subheadline)
                    .foregroundColor(.dash.primaryText)
                    // A transaction id is far longer than the row, and copy takes the whole of it. Any other value
                    // may be read out to a cashier.
                    .lineLimit(isCutInMiddle ? 1 : nil)
                    .truncationMode(isCutInMiddle ? .middle : .tail)
                    .fixedSize(horizontal: false, vertical: cardsRelay != nil && !isCutInMiddle)
                    .multilineTextAlignment(cardsRelay == nil ? .leading : .trailing)

                Button(action: onCopy) {
                    Icon(name: .custom("icon_copy_outline", maxHeight: 14))
                        .tint(.dash.primaryText)
                }
                .accessibilityLabel(Text(String(localized: "Copy \(title)", comment: "DashSpend › Gift card details: VoiceOver label of the copy button next to a row, a verb. %@ = the row's title, such as Card number.")))
            }
        }
        // A CardsRelay row grows with its value; the other providers' rows keep their height.
        .frame(minHeight: 42, maxHeight: cardsRelay == nil ? 42 : nil, alignment: .center)
    }

    private func multilineValueRow(title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title)
                .font(.subheadline)
                .fontWeight(.medium)
                .foregroundColor(.dash.tertiaryText)

            Text(value)
                .font(.subheadline)
                .foregroundColor(.dash.primaryText)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

#Preview("Barcode + PIN") {
    GiftCardDetailsInfoCard(
        formattedPrice: "$75.00",
        card: GiftCardDetailsCardItem(
            id: "preview-barcode",
            formattedPrice: "$75.00",
            cardNumber: "1234 5678 9012",
            cardPin: "7890",
            redeemUrlChallenge: nil,
            barcodeImage: UIImage(systemName: "barcode.viewfinder"),
            isClaimLink: false
        ),
        isLoadingCardDetails: false,
        hasBeenPollingForLongTime: false,
        loadingError: nil,
        onRedeemLink: { _ in },
        onCopy: { _ in }
    )
    .padding()
    .background(Color.dash.primaryBackground)
}

#Preview("Barcode cannot be drawn") {
    GiftCardDetailsInfoCard(
        formattedPrice: "$75.00",
        card: GiftCardDetailsCardItem(
            id: "preview-no-barcode",
            formattedPrice: "$75.00",
            cardNumber: "1234 5678 9012",
            cardPin: "7890",
            redeemUrlChallenge: nil,
            barcodeImage: nil,
            isClaimLink: false
        ),
        isLoadingCardDetails: false,
        hasBeenPollingForLongTime: false,
        loadingError: nil,
        onRedeemLink: { _ in },
        onCopy: { _ in }
    )
    .padding()
    .background(Color.dash.primaryBackground)
}

#Preview("Claim Link") {
    GiftCardDetailsInfoCard(
        formattedPrice: "$50.00",
        card: GiftCardDetailsCardItem(
            id: "preview-claim",
            formattedPrice: "$50.00",
            cardNumber: "https://giftcards.example.com/claim/ABC123",
            cardPin: nil,
            redeemUrlChallenge: "ABC1-2345",
            barcodeImage: nil,
            isClaimLink: true
        ),
        isLoadingCardDetails: false,
        hasBeenPollingForLongTime: false,
        loadingError: nil,
        onRedeemLink: { _ in },
        onCopy: { _ in }
    )
    .padding()
    .background(Color.dash.primaryBackground)
}

#Preview("Loading") {
    GiftCardDetailsInfoCard(
        formattedPrice: "$100.00",
        card: nil,
        isLoadingCardDetails: true,
        hasBeenPollingForLongTime: true,
        loadingError: nil,
        onRedeemLink: { _ in },
        onCopy: { _ in }
    )
    .padding()
    .background(Color.dash.primaryBackground)
}

#Preview("On its way") {
    GiftCardDetailsInfoCard(
        formattedPrice: "$25.00",
        card: nil,
        isLoadingCardDetails: false,
        hasBeenPollingForLongTime: false,
        loadingError: nil,
        isOnItsWay: true,
        onRedeemLink: { _ in },
        onCopy: { _ in }
    )
    .padding()
    .background(Color.dash.primaryBackground)
}

#Preview("CardsRelay order states") {
    let states: [CardsRelayCardState] = [
        .init(order: .waiting), .init(order: .waiting, isTakingLonger: true), .init(order: .underpaid),
        .init(order: .expired), .init(order: .cancelled), .init(order: .refundPending),
        .init(order: .refunded, refundAmount: "0.51234567", refundTxId: String(repeating: "ab12", count: 16)),
        .init(order: .refunded), .init(order: .rejected), .init(order: .waiting, notice: .signInRequired),
        .init(order: .waiting, notice: .otherAccount),
    ]
    ScrollView {
        ForEach(states.indices, id: \.self) { index in
            GiftCardDetailsInfoCard(
                formattedPrice: "$25.00", card: nil, isLoadingCardDetails: false, hasBeenPollingForLongTime: false,
                loadingError: nil, isOnItsWay: true, cardsRelay: states[index], onRedeemLink: { _ in },
                onCopy: { _ in })
        }
        .padding()
    }
    .background(Color.dash.primaryBackground)
}

#Preview("CardsRelay cards") {
    func card(barcode: String? = "1111222233334444", format: String? = "code128", number: String? = "1111-2222",
              url: String? = nil) -> CardsRelayCardState {
        CardsRelayCardState(cards: [CardsRelayStoredCard(
            redeemType: nil, number: number, pin: number == nil ? nil : "0000", barcodeValue: barcode,
            barcodeFormat: format, redeemUrl: url, redeemUrlChallenge: url == nil ? nil : "AB12")])
    }
    let states = [card(), card(format: "qr"), card(format: "aztec"), card(barcode: nil),
                  card(barcode: nil, number: nil, url: "https://mock.example/card"),
                  card(barcode: nil, url: "http://mock.example/card")]
    return ScrollView {
        ForEach(states.indices, id: \.self) { index in
            GiftCardDetailsInfoCard(
                formattedPrice: "$25.00", card: nil, isLoadingCardDetails: false, hasBeenPollingForLongTime: false,
                loadingError: nil, cardsRelay: states[index], onRedeemLink: { _ in }, onCopy: { _ in })
        }
        .padding()
    }
    .background(Color.dash.primaryBackground)
}

#Preview("Order ended") {
    GiftCardDetailsInfoCard(
        formattedPrice: "$100.00",
        card: nil,
        isLoadingCardDetails: false,
        hasBeenPollingForLongTime: false,
        loadingError: DashSpendError.customError("Gift card order expired. Please contact support."),
        orderEndedMessage: "Gift card order expired. Please contact support.",
        onRedeemLink: { _ in },
        onCopy: { _ in }
    )
    .padding()
    .background(Color.dash.primaryBackground)
}

#Preview("Failed with retry") {
    GiftCardDetailsInfoCard(
        formattedPrice: "$100.00",
        card: nil,
        isLoadingCardDetails: false,
        hasBeenPollingForLongTime: false,
        loadingError: DashSpendError.networkError,
        onRetryLoading: {},
        onRedeemLink: { _ in },
        onCopy: { _ in }
    )
    .padding()
    .background(Color.dash.primaryBackground)
}
