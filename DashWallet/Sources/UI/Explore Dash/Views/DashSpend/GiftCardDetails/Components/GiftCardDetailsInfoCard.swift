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
    let formattedPrice: String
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
    var copiesCodeOnRedeem = false
    let onRedeemLink: (String) -> Void
    let onCopy: (String) -> Void

    private var isClaimLink: Bool { card?.isClaimLink ?? false }

    private func isSquareBarcode(_ image: UIImage) -> Bool {
        image.size.width == image.size.height
    }

    var body: some View {
        VStack(spacing: 2) {
            barcodeSection
            detailsRowsSection
        }
        .background(Color.dash.secondaryBackground)
        .cornerRadius(20)
    }

    @ViewBuilder
    private var barcodeSection: some View {
        if isClaimLink {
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

    @ViewBuilder
    private var detailsRowsSection: some View {
        if isClaimLink {
            VStack(spacing: 20) {
                textValueRow(
                    title: String(localized: "Original Price", comment: "DashSpend › Gift card details: row title, the gift card's value before the discount."),
                    value: formattedPrice
                )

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
                textValueRow(
                    title: String(localized: "Original Price", comment: "DashSpend › Gift card details: row title, the gift card's value before the discount."),
                    value: formattedPrice
                )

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

                if !isOnItsWay {
                    multilineValueRow(
                        title: String(localized: "Cashier instructions", comment: "DashSpend › Gift card details: row title, what to tell the cashier."),
                        value: String(
                            localized: "Tell the cashier that you'd like to pay with a gift card and share the card number and pin.",
                            comment: "DashSpend › Gift card details: in-store instruction for paying with the gift card. Pin = the card's PIN code."
                        )
                    )
                }
            }
            .padding(.horizontal, 14)
        }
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

    private func cardValueRow(title: String, value: String, onCopy: @escaping () -> Void) -> some View {
        HStack(alignment: .center) {
            Text(title)
                .font(.subheadMedium)
                .foregroundColor(.dash.tertiaryText)

            Spacer()

            HStack(spacing: 6) {
                Text(value)
                    .font(.subheadline)
                    .foregroundColor(.dash.primaryText)

                Button(action: onCopy) {
                    Icon(name: .custom("icon_copy_outline", maxHeight: 14))
                        .tint(.dash.primaryText)
                }
            }
        }
        .frame(height: 42, alignment: .center)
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
