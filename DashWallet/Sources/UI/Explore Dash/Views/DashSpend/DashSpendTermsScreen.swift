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

struct DashSpendTermsScreen: View {
    @Environment(\.presentationMode) private var presentationMode
    @State private var isTermsAccepted: Bool = false
    @State private var hasViewedTerms: Bool = false
    @State private var shouldShakeLink: Bool = false
    @State private var navigateToCreateAccount: Bool = false
    
    let provider: GiftCardProvider
    let onClose: (() -> Void)?
    let onAuthSuccess: () -> Void

    /// The screen's icon: CardsRelay's own logo; CTX and PiggyCards keep the DashSpend logo.
    static func iconName(for provider: GiftCardProvider) -> String {
        switch provider {
        case .cardsRelay:
            return provider.logoName
        case .ctx:
            return "dashspend.logo"
        #if PIGGYCARDS_ENABLED
        case .piggyCards:
            return "dashspend.logo"
        #endif
        }
    }

    init(provider: GiftCardProvider, onClose: (() -> Void)? = nil, onAuthSuccess: @escaping () -> Void) {
        self.provider = provider
        self.onClose = onClose
        self.onAuthSuccess = onAuthSuccess
    }

    #if DEBUG
    /// Previews only: opens with the checkbox already ticked.
    fileprivate init(provider: GiftCardProvider, termsAccepted: Bool) {
        self.init(provider: provider, onAuthSuccess: {})
        _isTermsAccepted = State(initialValue: termsAccepted)
    }
    #endif
    
    var body: some View {
        ZStack {
            VStack(spacing: 0) {
                DashUIKit.NavigationBar(trailing: {
                    DashUIKit.NavigationBarElement.close.button {
                        presentationMode.wrappedValue.dismiss()
                    }
                })
                
                TextIntro(
                    icon: .custom(Self.iconName(for: provider), maxHeight: 32),
                    inProgress: Binding.constant(false)
                ) {
                    FeatureTopText(
                        title: String(localized: "Accept terms and\nconditions",
                            comment: "DashSpend › Terms screen: title. The line break is kept on purpose; place it where it suits your language."),
                        label: provider.termsUrl == nil
                            ? nil
                            : String(localized: "Terms & conditions", comment: "DashSpend › Terms screen: link that opens the gift card provider's terms and conditions."),
                        labelIcon: .custom("external.link"),
                        linkAction: {
                            guard let termsUrl = provider.termsUrl,
                                  let url = URL(string: termsUrl),
                                  UIApplication.shared.canOpenURL(url) else {
                                return
                            }

                            UIApplication.shared.open(url, options: [:]) { success in
                                if success {
                                    hasViewedTerms = true
                                    shouldShakeLink = false
                                }
                            }
                        },
                        shakeLabel: shouldShakeLink
                    )
                }
                .padding(.top, 20)
                
                Spacer()
                
                VStack(spacing: 10) {
                    HStack(spacing: 8) {
                        ZStack {
                            if isTermsAccepted {
                                RoundedRectangle(cornerRadius: 6)
                                    .fill(Color.dash.blue)
                                    .frame(width: 22, height: 22)
                                
                                Image(systemName: "checkmark")
                                    .font(.system(size: 14, weight: .bold))
                                    .foregroundColor(Color.dash.whiteText)
                            } else {
                                RoundedRectangle(cornerRadius: 6)
                                    .strokeBorder(Color.dash.gray300, lineWidth: 1.5)
                                    .frame(width: 22, height: 22)
                            }
                        }
                        
                        Text(String(localized: "I accept \(provider.displayName) terms and conditions",
                            comment: "DashSpend › Terms screen: checkbox text. %@ = the gift card provider's name (e.g. CTX, PiggyCards)."))
                            .font(.system(size: 14))
                            .foregroundColor(.dash.primaryText)
                            
                        Spacer()
                    }
                    .padding(.vertical, 8)
                    .onTapGesture {
                        if provider.acceptsTermsTick(hasViewedTerms: hasViewedTerms) {
                            isTermsAccepted.toggle()
                        } else {
                            shouldShakeLink = false
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                                shouldShakeLink = true
                            }
                        }
                    }
                    
                    DashButton(
                        text: String(localized: "Create account", comment: "DashSpend › Terms screen: button, a verb phrase: create an account with the gift card provider."),
                        isEnabled: isTermsAccepted,
                        action: {
                            navigateToCreateAccount = true
                        }
                    )
                }
                .padding(20)
            }
        }
        .navigationBarHidden(true)
        .navigationBarBackButtonHidden(true)
        .edgesIgnoringSafeArea(.top)
        .onReceive(provider.signInClosingSwitches.receive(on: RunLoop.main)) { close() }
        
        NavigationLink(
            destination: Group {
                DashSpendUserAuthScreen(
                    authType: .createAccount,
                    provider: provider,
                    onClose: onClose,
                    onAuthSuccess: onAuthSuccess
                ).navigationBarHidden(true)
            },
            isActive: $navigateToCreateAccount
        ) {
            EmptyView()
        }
    }
}

extension DashSpendTermsScreen {
    /// Closes the sign-in through the host when it gave a close action, else leaves this screen.
    private func close() {
        if let onClose {
            onClose()
        } else {
            presentationMode.wrappedValue.dismiss()
        }
    }
}

extension GiftCardProvider {
    /// Whether a tap on the terms checkbox ticks it: a provider with a terms link asks for the link to be opened first.
    func acceptsTermsTick(hasViewedTerms: Bool) -> Bool {
        termsUrl == nil || hasViewedTerms
    }
}

#Preview("CardsRelay terms, unticked") {
    NavigationView {
        DashSpendTermsScreen(provider: .cardsRelay, onAuthSuccess: {})
    }
}

#if DEBUG
#Preview("CardsRelay terms, ticked") {
    NavigationView {
        DashSpendTermsScreen(provider: .cardsRelay, termsAccepted: true)
    }
}
#endif

#Preview("CTX terms") {
    NavigationView {
        DashSpendTermsScreen(provider: .ctx, onAuthSuccess: {})
    }
}
