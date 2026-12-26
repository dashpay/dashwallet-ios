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

import DashUIKit
import SwiftUI
import Combine

enum DashSpendUserAuthType {
    case createAccount
    case signIn
    case otp
    
    var screenTitle: String {
        switch self {
        case .createAccount:
            return String(localized: "Create account", comment: "DashSpend › Sign-in screen: screen title when the user creates an account with the gift card provider.")
        case .signIn:
            return String(localized: "Log in to your account", comment: "DashSpend › Sign-in screen: screen title when the user signs in to the gift card provider.")
        case .otp:
            return String(localized: "Enter verification code", comment: "DashSpend › Sign-in screen: screen title when the user types the one-time code sent by email.")
        }
    }
    
    var screenSubtitle: String {
        switch self {
        case .createAccount:
            return String(localized: "Your email is only used to send a one-time password.",
                comment: "DashSpend › Sign-in screen: description under the title, about the email field.")
        case .signIn:
            return String(localized: "Your email is only used to send a one-time password.",
                comment: "DashSpend › Sign-in screen: description under the title, about the email field.")
        case .otp:
            return String(localized: "Check your email and enter the verification code.",
                comment: "DashSpend › Sign-in screen: description under the title of the verification code screen.")
        }
    }
    
    var textInputHint: String {
        switch self {
        case .createAccount, .signIn:
            return String(localized: "Email", comment: "DashSpend › sign in to the gift card provider: placeholder of the email address field.")
        case .otp:
            return String(localized: "Password", comment: "DashSpend › sign in to the gift card provider: placeholder of the field for the one-time code sent by email.")
        }
    }
}

struct DashSpendUserAuthScreen: View {
    @Environment(\.presentationMode) private var presentationMode
    @ObservedObject private var viewModel: DashSpendUserAuthViewModel
    @FocusState private var isTextFieldFocused: Bool
    @State private var navigateToOtp: Bool = false
    
    let authType: DashSpendUserAuthType
    let provider: GiftCardProvider
    let onAuthSuccess: () -> Void
    
    init(authType: DashSpendUserAuthType, provider: GiftCardProvider, onAuthSuccess: @escaping () -> Void) {
        self.authType = authType
        self.provider = provider
        self.onAuthSuccess = onAuthSuccess
        self.viewModel = DashSpendUserAuthViewModel(provider: provider, screenType: authType)
    }
    
    var body: some View {
        VStack(spacing: 0) {
            // Header
            DashUIKit.NavigationBar(
                leading: {
                    DashUIKit.NavigationBarElement.back.button {
                        presentationMode.wrappedValue.dismiss()
                    }
                },
                central: {
                    Text(verbatim: "DashSpend")
                        .dashFont(.subheadMedium)
                        .foregroundColor(.dash.primaryText)
                })
            
            // Content
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(authType.screenTitle)
                            .font(.system(size: 24, weight: .bold))
                            .foregroundColor(.dash.primaryText)
                        
                        Text(authType.screenSubtitle)
                            .font(.system(size: 13))
                            .foregroundColor(.dash.primaryText)
                            .lineSpacing(4)
                    }
                    .padding(.horizontal, 20)
                    
                    VStack(spacing: 4) {
                        TextInput(
                            label: authType.textInputHint,
                            text: $viewModel.input,
                            keyboardType: .emailAddress,
                            autocapitalization: .never,
                            isEnabled: authType != .otp,
                            onSubmit: {
                                viewModel.onContinue()
                            }
                        ).focused($isTextFieldFocused)
                        
                        if viewModel.showError {
                            Text(viewModel.errorMessage)
                                .font(.footnote)
                                .foregroundColor(.dash.red)
                                .padding(.horizontal, 8)
                        }
                    }
                    .padding(.horizontal, 20)
                }
                .padding(.top, 10)
            }
            
            Spacer()
            
            // Bottom section with button or keyboard
            if authType == .otp {
                HardwareNumericKeyboardView(
                    value: $viewModel.input,
                    showDecimalSeparator: false,
                    locale: .autoupdatingCurrent,
                    actionButtonText: String(localized: "Continue", comment: "Button, a verb: go on to the next step."),
                    actionEnabled: true,
                    inProgress: viewModel.isLoading,
                    actionHandler: {
                        viewModel.onContinue()
                    }
                )
            } else {
                ZStack(alignment: .center) {
                    DashButton(
                        text: viewModel.isLoading ? "" : String(localized: "Continue", comment: "Button, a verb: go on to the next step."),
                        isEnabled: viewModel.isInputValid(authType: authType)
                    ) {
                        if !viewModel.isLoading {
                            viewModel.onContinue()
                        }
                    }
                    .padding(.horizontal, 20)
                    
                    if viewModel.isLoading {
                        SwiftUI.ProgressView()
                            .tint(Color.dash.whiteText)
                    }
                }
                .padding(.bottom, 20)
            }
            
            NavigationLink(
                destination: DashSpendUserAuthScreen(
                    authType: .otp,
                    provider: provider,
                    onAuthSuccess: onAuthSuccess
                ).navigationBarHidden(true),
                isActive: $navigateToOtp
            ) {
                EmptyView()
            }
        }
        .background(Color.dash.secondaryBackground.ignoresSafeArea(edges: .top))
        .navigationBarHidden(true)
        .navigationBarBackButtonHidden(true)
        .onAppear {
            viewModel.screenType = authType
            
            if authType != .otp {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    isTextFieldFocused = true
                }
            } else {
                isTextFieldFocused = false
            }
        }
        .onChange(of: viewModel.screenType) { newValue in
            if newValue != authType && newValue == .otp {
                navigateToOtp = true
            }
        }
        .onChange(of: viewModel.isUserSignedIn) { isSignedIn in
            if (isSignedIn && authType == .otp) {
                presentationMode.wrappedValue.dismiss()
                onAuthSuccess()
            }
        }
    }
}
