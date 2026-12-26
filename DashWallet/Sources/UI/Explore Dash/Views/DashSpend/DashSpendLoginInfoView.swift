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

struct DashSpendLoginInfoView: View {
    let provider: GiftCardProvider
    let onCreateNewAccount: () -> Void
    let onLogIn: () -> Void
    let onTermsAndConditions: () -> Void
    /// Called when the choice must close without a choice (a wallet or network switch for CardsRelay).
    var onClose: () -> Void = {}
    @State private var inProgress: Bool = false
    
    var body: some View {
        DashUIKit.BottomSheet(showBackButton: .constant(false)) {
            VStack {
                TextIntro(
                    icon: .custom(provider.logoName, maxHeight: 60),
                    inProgress: $inProgress
                ) {
                    FeatureTopText(
                        title: String(localized: "Create an account or log into an existing one",
                            comment: "DashSpend › Account sheet: title, the user needs an account with the gift card provider."),
                        label: provider.termsUrl == nil
                            ? nil
                            : String(localized: "Terms & conditions", comment: "DashSpend › Account sheet: link that opens the gift card provider's terms and conditions."),
                        labelIcon: .custom("external.link"),
                        linkAction: onTermsAndConditions
                    )
                }
                
                ButtonsGroup(
                    orientation: .vertical,
                    size: .large,
                    positiveActionEnabled: true,
                    positiveButtonText: String(localized: "Create new account",
                        comment: "DashSpend › Account sheet: button, a verb phrase: create an account with the gift card provider."),
                    positiveButtonAction: {
                        onCreateNewAccount()
                    },
                    negativeButtonText: String(localized: "Log in",
                        comment: "DashSpend › Account sheet: button, a verb: sign in to an existing account with the gift card provider."),
                    negativeButtonAction: {
                        onLogIn()
                    }
                )
                .padding(.horizontal)
                .padding(.bottom, 10)
            }
        }
        .onReceive(provider.signInClosingSwitches.receive(on: RunLoop.main)) { onClose() }
    }
}

#Preview("CTX") {
    DashSpendLoginInfoView(
        provider: .ctx,
        onCreateNewAccount: {},
        onLogIn: {},
        onTermsAndConditions: {}
    )
}

#Preview("CardsRelay: logo and terms link") {
    DashSpendLoginInfoView(
        provider: .cardsRelay,
        onCreateNewAccount: {},
        onLogIn: {},
        onTermsAndConditions: {}
    )
}
