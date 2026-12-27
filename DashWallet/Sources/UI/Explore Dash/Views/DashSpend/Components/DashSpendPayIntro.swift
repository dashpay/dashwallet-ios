//  
//  Created by Roman Chornyi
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


import SwiftUI
import DashUIKit
import SDWebImageSwiftUI

struct DashSpendPayIntro: View {
    let merchantIconUrl: String
    let merchantTitle: String
    let isMixing: Bool
    let dashBalance: UInt64

    @State private var balanceHidden: Bool = true

    private enum Layout {
        static let vStackSpacing: CGFloat = 0
        static let merchantHStackSpacing: CGFloat = 5
        static let balanceHStackSpacing: CGFloat = 4
        static let merchantIconSize: CGFloat = 18
        static let eyeCircleSize: CGFloat = 28
        static let eyeIconSize: CGFloat = 14
    }

    private var balanceLabel: String {
        (isMixing ? String(localized: "Mixed balance",
            comment: "DashSpend › Buy gift card screen: label before the balance when CoinJoin mixing is on, the balance of mixed (private) coins. A colon follows.")
            : String(localized: "Balance",
            comment: "DashSpend › Pay: label before the user's balance, a noun; a colon and the amount follow.")) + ":"
    }

    private var merchantIcon: some View {
        WebImage(url: URL(string: merchantIconUrl)) { image in
            image
                .resizable()
                .scaledToFit()
                .clipShape(Circle())
        } placeholder: {
            // No icon yet (missing URL or still loading): show the generated placeholder.
            // Initials rather than the full name — at 18pt the name style bottoms out at the
            // 6pt font floor and clips, whereas initials scale to fit.
            MerchantLogoPlaceholder(merchantName: merchantTitle, style: .initials)
                .clipShape(Circle())
        }
        .frame(width: Layout.merchantIconSize, height: Layout.merchantIconSize)
    }

    private var eyeIcon: some View {
        ZStack {
            Circle()
                .fill(Color.dash.gray300Alpha10)
                .frame(width: Layout.eyeCircleSize, height: Layout.eyeCircleSize)

            Icon(name: .custom("eye_opened-icon", maxHeight: Layout.eyeIconSize))
                .foregroundColor(.dash.primaryText)
                .opacity(balanceHidden ? 1 : 0)

            Icon(name: .custom("eye_closed-icon", maxHeight: Layout.eyeIconSize))
                .foregroundColor(.dash.primaryText)
                .opacity(balanceHidden ? 0 : 1)
        }
        .compositingGroup()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Layout.vStackSpacing) {
            Text(String(localized: "Buy gift card", comment: "DashSpend › Buy gift card screen: screen title, a verb phrase."))
                .font(.title1)
                .fontWeight(.bold)

            HStack(alignment: .center, spacing: Layout.merchantHStackSpacing) {
                Text(String(localized: "at",
                    comment: "DashSpend › Buy gift card: preposition before the merchant's logo and name, as in Buy gift card at Starbucks. Keep it short."))
                merchantIcon
                Text(merchantTitle)
            }
            .font(.subhead)

            HStack(spacing: Layout.balanceHStackSpacing) {
                Text(balanceLabel)

                if balanceHidden {
                    Text(verbatim: "***********")
                } else {
                    DashAmount(amount: Int64(dashBalance), font: .subheadline, showDirection: false)
                    Text(verbatim: "~").font(.subheadline)
                    formattedFiatText(from: dashBalance)
                }

                Button(action: { withAnimation(.easeInOut(duration: 0.2)) { balanceHidden.toggle() } }) {
                    eyeIcon
                }
            }
            .font(.subheadline)
            .foregroundColor(.dash.secondaryText)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func formattedFiatText(from dashAmount: UInt64) -> some View {
        let text = try? CurrencyExchanger.shared.convertDash(amount: dashAmount.dashAmount, to: App.fiatCurrency).formattedFiatAmount

        Text(text ?? String(localized: "Not available",
            comment: "Shown instead of an amount, usually its value in local currency, when it cannot be calculated (e.g. no exchange rate). Adjective phrase."))
            .font(.subheadline)
            .foregroundColor(.dash.secondaryText)
    }
}

#Preview("DashSpendPayIntro") {
    VStack(spacing: 20) {
        Text(verbatim: "DashSpendPayIntro").font(.caption).foregroundColor(Color.dash.secondaryText)
        DashSpendPayIntro(
            merchantIconUrl: "",
            merchantTitle: "Amazon",
            isMixing: false,
            dashBalance: 555566
        )
        Divider()
        Text(verbatim: "SendIntro (reference)").font(.caption).foregroundColor(Color.dash.secondaryText)
        SendIntro(
            title: "Buy gift card",
            preposition: "at",
            destination: "Amazon",
            dashBalance: nil,
            balanceLabel: "Balance:",
            avatarView: {
                Circle().fill(Color.orange).frame(width: 18, height: 18)
            }
        )
    }
    .padding()
}
