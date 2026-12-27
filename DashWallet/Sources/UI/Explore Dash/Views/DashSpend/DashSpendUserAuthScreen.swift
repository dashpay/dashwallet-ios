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
    @StateObject private var viewModel: DashSpendUserAuthViewModel
    @FocusState private var isTextFieldFocused: Bool
    @State private var navigateToOtp: Bool = false
    
    let authType: DashSpendUserAuthType
    let provider: GiftCardProvider
    let onClose: (() -> Void)?
    let onAuthSuccess: () -> Void
    
    init(authType: DashSpendUserAuthType,
         provider: GiftCardProvider,
         email: String? = nil,
         onClose: (() -> Void)? = nil,
         onAuthSuccess: @escaping () -> Void) {
        self.init(authType: authType,
                  provider: provider,
                  viewModel: DashSpendUserAuthViewModel(provider: provider, screenType: authType, email: email),
                  onClose: onClose,
                  onAuthSuccess: onAuthSuccess)
    }

    init(authType: DashSpendUserAuthType,
         provider: GiftCardProvider,
         viewModel: @autoclosure @escaping () -> DashSpendUserAuthViewModel,
         onClose: (() -> Void)? = nil,
         onAuthSuccess: @escaping () -> Void) {
        self.authType = authType
        self.provider = provider
        self.onClose = onClose
        self.onAuthSuccess = onAuthSuccess
        self._viewModel = StateObject(wrappedValue: viewModel())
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
                        
                        if viewModel.offersNewCode {
                            cardsRelayMessageAndAction
                        } else if viewModel.showError {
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
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    HardwareNumericKeyboardView(
                        value: $viewModel.input,
                        showDecimalSeparator: false,
                        locale: .autoupdatingCurrent,
                        actionButtonText: String(localized: "Continue", comment: "Button, a verb: go on to the next step."),
                        actionEnabled: viewModel.isKeyboardActionEnabled(at: context.date),
                        inProgress: viewModel.isLoading,
                        actionHandler: {
                            viewModel.onContinue()
                        }
                    )
                }
            } else {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    ZStack(alignment: .center) {
                        DashButton(
                            text: viewModel.isLoading ? "" : String(localized: "Continue", comment: "Button, a verb: go on to the next step."),
                            isEnabled: viewModel.offersNewCode
                                ? viewModel.isContinueEnabled(at: context.date)
                                : viewModel.isInputValid(authType: authType)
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
            }
            
            NavigationLink(
                destination: DashSpendUserAuthScreen(
                    authType: .otp,
                    provider: provider,
                    email: viewModel.emailForCodeStep,
                    onClose: onClose,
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
        .onChange(of: viewModel.shouldClose) { shouldClose in
            if shouldClose {
                closeSignIn()
            }
        }
    }

    /// The message line under the field and, on the code step, «Send a new code»; both follow the clock each second.
    private var cardsRelayMessageAndAction: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            VStack(alignment: .leading, spacing: 4) {
                if let text = viewModel.messageText(at: context.date) {
                    Text(text)
                        .font(.footnote)
                        .foregroundColor(viewModel.message?.kind == .info ? .dash.secondaryText : .dash.red)
                        .padding(.horizontal, 8)
                }

                if authType == .otp {
                    DashUIKit.DashButton(
                        text: String(localized: "Send a new code", comment: "Button on the DashSpend sign-in code step that asks CardsRelay to email a new code"),
                        isEnabled: viewModel.canSendNewCode(at: context.date),
                        isLoading: viewModel.isSendingNewCode,
                        size: .small,
                        style: .plainBlue,
                        action: viewModel.sendNewCode
                    )
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// Closes the sign-in stack through the host when it gave a close action, else leaves this screen.
    private func closeSignIn() {
        if let onClose {
            onClose()
        } else {
            presentationMode.wrappedValue.dismiss()
        }
    }
}

// MARK: - Previews

#if DEBUG
private final class PreviewDashSpendRepository: DashSpendRepository {
    enum Outcome {
        case succeed
        case fail(Error)
        case hang
    }

    var isUserSignedIn = false
    var isUserSignedInPublisher: AnyPublisher<Bool, Never> { Just(false).eraseToAnyPublisher() }
    var userEmailPublisher: AnyPublisher<String?, Never> { Just(nil).eraseToAnyPublisher() }

    private let login: Outcome
    private let verify: Outcome

    nonisolated init(login: Outcome = .succeed, verify: Outcome = .succeed) {
        self.login = login
        self.verify = verify
    }

    func signUp(email: String) async throws -> Bool { true }

    func login(email: String) async throws -> Bool {
        try await run(login)
    }

    func verifyEmail(code: String) async throws -> Bool {
        try await run(verify)
    }

    func logout() {}

    private func run(_ outcome: Outcome) async throws -> Bool {
        switch outcome {
        case .succeed:
            return true
        case .fail(let error):
            throw error
        case .hang:
            try await Task.sleep(nanoseconds: UInt64.max / 2)
            return true
        }
    }
}

/// Puts the screen into one state by feeding its view model a typed code and then the action under test.
private struct DashSpendUserAuthPreview: View {
    enum Action {
        case none
        case continueTapped
        case newCodeTapped
    }

    @StateObject private var model: DashSpendUserAuthViewModel
    private let authType: DashSpendUserAuthType
    private let provider: GiftCardProvider
    private let code: String
    private let action: Action

    init(provider: GiftCardProvider = .cardsRelay,
         authType: DashSpendUserAuthType = .otp,
         repository: PreviewDashSpendRepository = PreviewDashSpendRepository(),
         code: String = "",
         action: Action = .none) {
        self.provider = provider
        self.authType = authType
        self.code = code
        self.action = action
        _model = StateObject(wrappedValue: DashSpendUserAuthViewModel(
            provider: provider,
            screenType: authType,
            email: "reader@example.com",
            repository: repository,
            now: Date.init))
    }

    var body: some View {
        DashSpendUserAuthScreen(authType: authType, provider: provider, viewModel: model, onAuthSuccess: {})
            .task {
                model.input = code
                switch action {
                case .none:
                    break
                case .continueTapped:
                    model.onContinue()
                case .newCodeTapped:
                    model.sendNewCode()
                }
            }
    }
}

#Preview("Default") {
    DashSpendUserAuthPreview()
}

#Preview("Validation - invalid code") {
    DashSpendUserAuthPreview(code: "12 34")
}

#Preview("Verifying") {
    DashSpendUserAuthPreview(
        repository: PreviewDashSpendRepository(verify: .hang),
        code: "123 456", action: .continueTapped)
}

#Preview("New code loading") {
    DashSpendUserAuthPreview(repository: PreviewDashSpendRepository(login: .hang), action: .newCodeTapped)
}

#Preview("New code sent") {
    DashSpendUserAuthPreview(action: .newCodeTapped)
}

#Preview("Wrong code") {
    DashSpendUserAuthPreview(
        repository: PreviewDashSpendRepository(verify: .fail(CardsRelayError.codeInvalid(attemptsLeft: 3))),
        code: "123 456", action: .continueTapped)
}

#Preview("Code no longer works") {
    DashSpendUserAuthPreview(
        repository: PreviewDashSpendRepository(verify: .fail(CardsRelayError.codeExpired)),
        code: "123 456", action: .continueTapped)
}

// The countdown reads the real clock, so the wait is long enough to stay on screen while the preview is open.
#Preview("Wait") {
    DashSpendUserAuthPreview(
        repository: PreviewDashSpendRepository(verify: .fail(CardsRelayError.rateLimited(retryAfter: 3600))),
        code: "123 456", action: .continueTapped)
}

#Preview("Temporary problem") {
    DashSpendUserAuthPreview(
        repository: PreviewDashSpendRepository(verify: .fail(CardsRelayError.serviceUnavailable)),
        code: "123 456", action: .continueTapped)
}

#Preview("CTX code step") {
    DashSpendUserAuthPreview(provider: .ctx, code: "abc")
}

#Preview("Email step") {
    DashSpendUserAuthPreview(authType: .signIn, code: "reader@example.com")
}

#Preview("Email step - sending") {
    DashSpendUserAuthPreview(authType: .signIn, repository: PreviewDashSpendRepository(login: .hang),
                             code: "reader@example.com", action: .continueTapped)
}

#Preview("Email step - invalid email") {
    DashSpendUserAuthPreview(
        authType: .signIn,
        repository: PreviewDashSpendRepository(login: .fail(CardsRelayError.invalidInput(inputs: ["email"]))),
        code: "reader@example.com", action: .continueTapped)
}

#Preview("Email step - temporary problem") {
    DashSpendUserAuthPreview(
        authType: .signIn,
        repository: PreviewDashSpendRepository(login: .fail(CardsRelayError.serviceUnavailable)),
        code: "reader@example.com", action: .continueTapped)
}

// The countdown reads the real clock, so the wait is long enough to stay on screen while the preview is open.
#Preview("Email step - wait") {
    DashSpendUserAuthPreview(
        authType: .signIn,
        repository: PreviewDashSpendRepository(login: .fail(CardsRelayError.rateLimited(retryAfter: 3600))),
        code: "reader@example.com", action: .continueTapped)
}

#Preview("CTX email step - error") {
    DashSpendUserAuthPreview(
        provider: .ctx, authType: .signIn,
        repository: PreviewDashSpendRepository(login: .fail(DashSpendError.networkError)),
        code: "reader@example.com", action: .continueTapped)
}
#endif
