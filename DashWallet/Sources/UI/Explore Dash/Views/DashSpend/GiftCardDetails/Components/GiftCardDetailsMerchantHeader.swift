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
import SDWebImageSwiftUI

struct GiftCardDetailsMerchantHeader: View {
    let merchantIcon: UIImage?
    /// Loaded when there is no `merchantIcon`; the placeholder stands in until then and on failure.
    var merchantIconUrl: String?
    let merchantName: String
    let purchaseDateText: String?

    /// The gift card badge marks a merchant that has an icon, also while it loads; the initials of one without stand alone.
    var showsBadge: Bool { merchantIcon != nil || GiftCardMerchantIcon.url(merchantIconUrl) != nil }

    var body: some View {
        HStack(spacing: 15) {
            ZStack(alignment: .bottomTrailing) {
                if let icon = merchantIcon {
                    Image(uiImage: icon)
                        .resizable()
                        .transition(.opacity)
                        .scaledToFit()
                        .frame(width: 50, height: 50)
                        .clipShape(Circle())
                } else {
                    WebImage(url: GiftCardMerchantIcon.url(merchantIconUrl)) { image in
                        image
                            .resizable()
                            .scaledToFit()
                    } placeholder: {
                        MerchantLogoPlaceholder(merchantName: merchantName)
                    }
                    .frame(width: 50, height: 50)
                    .clipShape(Circle())
                }

                if showsBadge {
                    Image("image.explore.dash.wts.payment.gift-card")
                        .resizable()
                        .scaledToFit()
                        .frame(width: 20, height: 20)
                        .frame(width: 23, height: 23)
                        .background(Circle().fill(Color.dash.secondaryBackground))
                        .offset(x: 2, y: 2)
                }
            }

            VStack(alignment: .leading, spacing: 1) {
                Text(merchantName)
                    .font(.subhead)
                    .fontWeight(.medium)
                    .foregroundColor(.dash.primaryText)

                if let purchaseDateText = purchaseDateText {
                    Text(purchaseDateText)
                        .font(.footnote)
                        .foregroundColor(.dash.tertiaryText)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

#Preview("With Icon") {
    GiftCardDetailsMerchantHeader(
        merchantIcon: UIImage(systemName: "cart.fill"),
        merchantName: "Amazon",
        purchaseDateText: "May 04, 2026 at 5:35 PM"
    )
    .padding()
    .background(Color.dash.primaryBackground)
}

#Preview("No Icon") {
    GiftCardDetailsMerchantHeader(
        merchantIcon: nil,
        merchantName: "Target",
        purchaseDateText: "May 04, 2026 at 3:10 PM"
    )
    .padding()
    .background(Color.dash.primaryBackground)
}
