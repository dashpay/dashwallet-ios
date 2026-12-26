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

    var body: some View {
        VStack(spacing: 5) {
            Text(String(localized: "Powered by", comment: "DashSpend › Gift card details: text above the name of the company that provides the gift card."))
                .font(.caption)
                .foregroundColor(.dash.tertiaryText)

            if provider == "PiggyCards" {
                Image("piggycards.logo")
                    .resizable()
                    .scaledToFit()
                    .frame(height: 22)
            } else {
                Image("ctx.logo")
                    .resizable()
                    .scaledToFit()
                    .frame(width: 43, height: 13)
            }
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
