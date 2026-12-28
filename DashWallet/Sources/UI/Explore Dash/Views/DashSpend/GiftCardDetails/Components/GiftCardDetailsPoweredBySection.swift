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

struct GiftCardDetailsPoweredBySection: View {
    let provider: String?

    /// A logo and the size it is shown at; no width keeps its own proportions.
    struct Logo {
        let name: String
        var width: CGFloat?
        let height: CGFloat
    }

    /// The provider's logo; a purchase stored with no provider is CTX's.
    var logo: Logo {
        switch provider {
        case "PiggyCards": return Logo(name: "piggycards.logo", height: 22)
        case GiftCardProvider.cardsRelay.displayName:
            return Logo(name: GiftCardProvider.cardsRelay.logoName, height: 16)
        default: return Logo(name: "ctx.logo", width: 43, height: 13)
        }
    }

    var body: some View {
        VStack(spacing: 5) {
            Text(String(localized: "Powered by", comment: "DashSpend › Gift card details: text above the name of the company that provides the gift card."))
                .font(.caption)
                .foregroundColor(.dash.tertiaryText)

            Image(logo.name)
                .resizable()
                .scaledToFit()
                .frame(width: logo.width, height: logo.height)
        }
        .frame(maxWidth: .infinity)
    }
}

#Preview("CTX") {
    GiftCardDetailsPoweredBySection(provider: "CTX")
        .padding()
        .background(Color.dash.primaryBackground)
}

#Preview("PiggyCards") {
    GiftCardDetailsPoweredBySection(provider: "PiggyCards")
        .padding()
        .background(Color.dash.primaryBackground)
}

#Preview("CardsRelay") {
    GiftCardDetailsPoweredBySection(provider: "CardsRelay")
        .padding()
        .background(Color.dash.primaryBackground)
}
