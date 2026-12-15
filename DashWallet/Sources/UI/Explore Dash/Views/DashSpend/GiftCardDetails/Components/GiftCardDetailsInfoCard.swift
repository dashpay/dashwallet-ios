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
    let onOpenClaimLink: (String) -> Void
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
                    .frame(height: 72)

                if isLoadingCardDetails {
                    if hasBeenPollingForLongTime {
                        Text(String(localized: "As soon as your code is generated, it will be displayed here", comment: "DashSpend"))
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
                        Text(orderEndedMessage ?? String(localized: "Failed to load barcode", comment: "DashSpend"))
                            .font(.footnote)
                            .foregroundColor(.dash.red)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 24)

                        if let onRetryLoading {
                            Button(action: onRetryLoading) {
                                Text(String(localized: "Retry", comment: "DashSpend"))
                                    .font(.footnote.weight(.medium))
                                    .foregroundColor(.dash.blue)
                            }
                        }
                    }
                } else if card?.needsNumberAtCashier == true {
                    Text(String(localized: "Show the card number to the cashier", comment: "DashSpend"))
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
            let actionConfig: (actionName: String, action: () -> Void)? = {
                guard let claimLink = card?.cardNumber else { return nil }

                return (
                    actionName: String(localized: "See card details", comment: "DashSpend"),
                    action: { onOpenClaimLink(claimLink) }
                )
            }()

            VStack(spacing: 20) {
                textValueRow(
                    title: String(localized: "Original Price", comment: "DashSpend"),
                    value: formattedPrice,
                    actionConfig: actionConfig
                )

                if let redeemUrlChallenge = card?.redeemUrlChallenge, !redeemUrlChallenge.isEmpty {
                    cardValueRow(
                        title: String(localized: "Challenge", comment: "DashSpend"),
                        value: redeemUrlChallenge,
                        onCopy: {
                            onCopy(redeemUrlChallenge)
                        }
                    )
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 20)
            .padding(.bottom, 20)
        } else {
            VStack(spacing: 2) {
                textValueRow(
                    title: String(localized: "Original Price", comment: "DashSpend"),
                    value: formattedPrice
                )

                if let cardNumber = card?.cardNumber {
                    cardValueRow(
                        title: String(localized: "Card number", comment: "DashSpend"),
                        value: cardNumber,
                        onCopy: {
                            onCopy(cardNumber)
                        }
                    )
                }

                if let cardPin = card?.cardPin {
                    cardValueRow(
                        title: String(localized: "Card PIN", comment: "DashSpend"),
                        value: cardPin,
                        onCopy: {
                            onCopy(cardPin)
                        }
                    )
                }

                multilineValueRow(
                    title: String(localized: "Cashier instructions", comment: "DashSpend"),
                    value: String(
                        localized: "Tell the cashier that you'd like to pay with a gift card and share the card number and pin.",
                        comment: "DashSpend"
                    )
                )
            }
            .padding(.horizontal, 14)
        }
    }

    private func textValueRow(
        title: String,
        value: String,
        actionConfig: (actionName: String, action: () -> Void)? = nil
    ) -> some View {
        HStack(alignment: .top, spacing: 0) {
            Text(title)
                .font(.subheadMedium)
                .foregroundColor(.dash.tertiaryText)

            Spacer()

            VStack(alignment: .trailing, spacing: 0) {
                Text(value)
                    .font(.subhead)
                    .foregroundColor(.dash.primaryText)

                if let actionConfig {
                    Button(action: actionConfig.action) {
                        Text(actionConfig.actionName)
                            .font(.footnote)
                            .fontWeight(.medium)
                            .foregroundColor(.dash.blue)
                            .padding(.vertical, 4)
                    }
                    .buttonStyle(.plain)
                }
            }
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
        onOpenClaimLink: { _ in },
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
        onOpenClaimLink: { _ in },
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
        onOpenClaimLink: { _ in },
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
        onOpenClaimLink: { _ in },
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
        onOpenClaimLink: { _ in },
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
        onOpenClaimLink: { _ in },
        onCopy: { _ in }
    )
    .padding()
    .background(Color.dash.primaryBackground)
}
