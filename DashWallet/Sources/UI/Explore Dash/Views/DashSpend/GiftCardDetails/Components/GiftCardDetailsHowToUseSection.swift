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

struct GiftCardDetailsHowToUseSection: View {
    var isLinkCard = false
    var hasChallenge = false
    /// Off when the card has no barcode to scan: the self-checkout step would ask for one.
    var showsSelfCheckout = true

    var body: some View {
        VStack(alignment: .leading, spacing: 30) {
            Text(String(localized: "How to use your gift card", comment: "DashSpend › Gift card details › How to use: section title."))
                .font(.subhead)
                .fontWeight(.medium)
                .foregroundColor(.dash.tertiaryText)
                .frame(maxWidth: .infinity, alignment: .leading)

            if isLinkCard {
                linkSteps
            } else {
                cardSteps
            }
        }
        .padding(20)
        .background(Color.dash.secondaryBackground)
        .cornerRadius(20)
    }

    @ViewBuilder
    private var linkSteps: some View {
        FeatureSingleItem(
            iconName: .custom("image.dashspend.online"),
            title: String(localized: "Open the link", comment: "DashSpend › Gift card details › How to use: step title for a gift card redeemed through a web link."),
            description: String(
                localized: "Tap Redeem gift card to open the page where the card is claimed.",
                comment: "DashSpend › Gift card details › How to use: step text. Redeem gift card is a button name; use its translation."
            )
        )

        if hasChallenge {
            FeatureSingleItem(
                iconName: .custom("image.dashspend.online"),
                title: String(localized: "Enter the challenge code",
                    comment: "DashSpend › Gift card details › How to use: step title. Challenge code = a code the gift card page asks for."),
                description: String(
                    localized: "If the page asks for a challenge code, enter the one shown for this card.",
                    comment: "DashSpend › Gift card details › How to use: step text. Challenge code = a code the gift card page asks for."
                )
            )
        }
    }

    @ViewBuilder
    private var cardSteps: some View {
        if showsSelfCheckout {
            FeatureSingleItem(
                iconName: .custom("dp_user_generic"),
                title: String(localized: "Self-checkout", comment: "DashSpend › Gift card details › How to use: step title, a noun: paying at a self-service checkout in a shop."),
                description: String(localized: "Request assistance and show the barcode on your screen for scanning.",
                    comment: "DashSpend › Gift card details › How to use: step text for paying at a self-service checkout.")
            )
        }

        FeatureSingleItem(
            iconName: .custom("image.dashspend.shop"),
            title: String(localized: "In store", comment: "DashSpend › Gift card details › How to use: step title, paying at a shop's cashier."),
            description: String(localized: "Tell the cashier that you'd like to pay with a gift card and share the card number and pin.",
                comment: "DashSpend › Gift card details: in-store instruction for paying with the gift card. Pin = the card's PIN code.")
        )

        FeatureSingleItem(
            iconName: .custom("image.dashspend.online"),
            title: String(localized: "Online", comment: "DashSpend › Gift card details › How to use: step title, an adverb: paying on the shop's website."),
            description: String(localized: "In the payment section of your checkout, select \"gift card\" and enter your card number and pin.",
                comment: "DashSpend › Gift card details › How to use: step text for paying online. Pin = the card's PIN code.")
        )
    }
}

#Preview {
    GiftCardDetailsHowToUseSection()
        .padding()
        .background(Color.dash.primaryBackground)
}

#Preview("No barcode") {
    GiftCardDetailsHowToUseSection(showsSelfCheckout: false)
        .padding()
        .background(Color.dash.primaryBackground)
}
