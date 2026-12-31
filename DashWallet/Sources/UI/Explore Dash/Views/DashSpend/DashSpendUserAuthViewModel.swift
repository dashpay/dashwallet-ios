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

import Foundation
import Combine
import SwiftDashSDK

@MainActor
class DashSpendUserAuthViewModel: ObservableObject {
    struct Message: Equatable {
        enum Kind: Equatable {
            case error
            case info
        }

        let kind: Kind
        let text: String
    }

    @Published var input = ""
    @Published private(set) var isLoading = false
    @Published private(set) var showError = false
    @Published private(set) var errorMessage = ""
    @Published private(set) var message: Message?
    @Published private(set) var waitUntil: Date?
    @Published private(set) var isSendingNewCode = false
    @Published private(set) var shouldClose = false
    @Published var screenType: DashSpendUserAuthType
    @Published private(set) var isUserSignedIn: Bool = false
    private let provider: GiftCardProvider
    private let repository: any DashSpendRepository
    private let now: () -> Date
    private var keptEmail: String?
    /// The code was used without a session kept: its step is closed, so Continue waits for a new code.
    @Published private(set) var needsNewCode = false
    private(set) var emailForCodeStep: String?
    private var waitMessage: Message?
    private var cancellables = Set<AnyCancellable>()

    init(provider: GiftCardProvider,
         screenType: DashSpendUserAuthType,
         email: String? = nil,
         repository: (any DashSpendRepository)? = nil,
         now: @escaping () -> Date = Date.init) {
        self.screenType = screenType
        self.provider = provider
        self.repository = repository ?? DashSpendRepositoryFactory.shared.create(provider: provider)
        self.now = now
        self.keptEmail = email
        self.isUserSignedIn = self.repository.isUserSignedIn

        provider.signInClosingSwitches
            .receive(on: RunLoop.main)
            .sink { [weak self] in self?.shouldClose = true }
            .store(in: &cancellables)
    }

    /// Whether the code step offers «Send a new code» (CardsRelay only).
    var offersNewCode: Bool { isCardsRelay }

    /// The keyboard action on the code step: CardsRelay follows the continue rule, other providers stay as they were.
    func isKeyboardActionEnabled(at date: Date) -> Bool {
        !isCardsRelay || isContinueEnabled(at: date)
    }

    private var isCardsRelay: Bool {
        switch provider {
        case .cardsRelay:
            return true
        case .ctx:
            return false
        #if PIGGYCARDS_ENABLED
        case .piggyCards:
            return false
        #endif
        }
    }

    private func isWaiting(at date: Date) -> Bool {
        guard let waitUntil else { return false }
        return date < waitUntil
    }

    var canSendNewCode: Bool { canSendNewCode(at: now()) }

    var isContinueEnabled: Bool { isContinueEnabled(at: now()) }

    func canSendNewCode(at date: Date) -> Bool {
        // A switch closes the screen: until it is gone, nothing is sent from it.
        isCardsRelay && keptEmail != nil && !shouldClose && !isLoading && !isSendingNewCode && !isWaiting(at: date)
    }

    func isContinueEnabled(at date: Date) -> Bool {
        isInputValid(authType: screenType) && !shouldClose && !(screenType == .otp && needsNewCode) && !isLoading
            && !isSendingNewCode && !isWaiting(at: date)
    }

    /// The longest wait taken from CardsRelay: it asks for at most an hour (5 codes an hour), and a longer or broken
    /// value is held to a day so the countdown stays a number and still ends.
    static let longestWait = 86_400

    /// The line under the field at `date`: the wait message counts down to `waitUntil` and ends there.
    func messageText(at date: Date) -> String? {
        guard let message else { return nil }
        guard message == waitMessage, let waitUntil else { return message.text }
        let remaining = waitUntil.timeIntervalSince(date)
        guard remaining > 0 else { return nil }
        let time = Self.countdownText(seconds: Int(remaining.rounded(.up)))
        return String(localized: "Too many requests. Try again in \(time).",
                      comment: "Message on the DashSpend sign-in when CardsRelay asks the user to wait, %@ is the time left as m:ss or h:mm:ss")
    }

    func onContinue() {
        if isCardsRelay {
            continueCardsRelay()
            return
        }

        isLoading = true
        showError = false
        
        Task {
            do {
                switch screenType {
                case .createAccount, .signIn:
                    if try await repository.login(email: input) {
                        screenType = .otp
                    }
                case .otp:
                    if try await repository.verifyEmail(code: input) {
                        isUserSignedIn = true
                    }
                }
            } catch {
                showError = true
                
                if let dashSpendError = error as? DashSpendError {
                    errorMessage = dashSpendError.errorDescription ?? String(localized: "An error occurred",
                        comment: "DashSpend › Sign-in screen: error message when signing in failed for an unknown reason.")
                } else {
                    errorMessage = error.localizedDescription.isEmpty ? String(localized: "An error occurred",
                        comment: "DashSpend › Sign-in screen: error message when signing in failed for an unknown reason.") : error.localizedDescription
                }
            }
            
            isLoading = false
        }
    }

    func sendNewCode() {
        guard canSendNewCode, let email = keptEmail else { return }
        isSendingNewCode = true
        message = nil

        Task {
            defer { isSendingNewCode = false }
            do {
                let sent = try await repository.login(email: email)
                // A switch during the request closed this sign-in: its answer changes nothing.
                guard !shouldClose else { return }
                // `false`: the wallet is already signed in and nothing was sent.
                guard sent else {
                    shouldClose = true
                    return
                }
                input = ""
                needsNewCode = false
                let text = String(localized: "We sent a new code to your email.", comment: "Confirmation on the DashSpend sign-in code step after a new code was emailed")
                message = Message(kind: .info, text: text)
            } catch {
                guard !shouldClose else { return }
                show(error)
            }
        }
    }

    func isInputValid(authType: DashSpendUserAuthType) -> Bool {
        if authType == .otp {
            return isCardsRelay ? isSixDigitCode(input) : !input.isEmpty
        }
        return input.isValidEmail
    }
    
    func clearInput() {
        input = ""
        showError = false
        message = nil
    }
    
    func logout() {
        repository.logout()
    }

    // MARK: - CardsRelay

    private func isSixDigitCode(_ text: String) -> Bool {
        let digits = text.filter { $0 != " " }
        return digits.count == 6 && digits.allSatisfy { $0.isASCII && $0.isNumber }
    }

    private func continueCardsRelay() {
        guard isContinueEnabled else { return }
        isLoading = true
        message = nil
        let step = screenType
        let value = input

        Task {
            defer { isLoading = false }
            do {
                switch step {
                case .createAccount, .signIn:
                    let sent = try await repository.login(email: value)
                    // A switch during the request closed this sign-in: its answer changes nothing.
                    guard !shouldClose else { return }
                    if sent {
                        keptEmail = value
                        emailForCodeStep = value
                        screenType = .otp
                    } else {
                        // The wallet is already signed in and nothing was sent.
                        shouldClose = true
                    }
                case .otp:
                    let verified = try await repository.verifyEmail(code: value.filter { $0 != " " })
                    guard !shouldClose else { return }
                    if verified { isUserSignedIn = true }
                }
            } catch {
                guard !shouldClose else { return }
                if step == .otp, (error as? CardsRelayError)?.usedTheCode == true {
                    // CardsRelay took the code but the session was not kept: the code is spent, and the step is closed;
                    // only a new code goes on from here.
                    needsNewCode = true
                    input = ""
                    let text = String(localized: "Signing in didn't finish on this device. Send a new code.",
                                      comment: "Message on the DashSpend sign-in code step when the code was accepted but the session could not be saved on this device")
                    message = Message(kind: .error, text: text)
                    return
                }
                show(error)
            }
        }
    }

    private func show(_ error: Error) {
        if error is CancellationError { return }
        guard let relayError = error as? CardsRelayError else {
            message = Message(kind: .error, text: String(localized: "An error occurred", comment: "Generic error shown on the DashSpend sign-in screens when nothing more specific is known"))
            return
        }

        switch relayError.kind {
        case .signInAgain:
            shouldClose = true
        case .temporary:
            let text = String(localized: "A temporary problem occurred. Please try again.",
                              comment: "Error on the DashSpend sign-in screens when CardsRelay is temporarily unavailable, the user can try again")
            message = Message(kind: .error, text: text)
        case .wait(let asked):
            let seconds = min(max(asked, 0), Self.longestWait)
            waitUntil = now().addingTimeInterval(TimeInterval(seconds))
            let time = Self.countdownText(seconds: seconds)
            let text = String(localized: "Too many requests. Try again in \(time).",
                              comment: "Message on the DashSpend sign-in when CardsRelay asks the user to wait, %@ is the time left as m:ss or h:mm:ss")
            message = Message(kind: .error, text: text)
            waitMessage = message
        case .refusal:
            message = Message(kind: .error, text: refusalText(relayError))
        }
    }

    private func refusalText(_ error: CardsRelayError) -> String {
        let noLongerWorks = String(localized: "This code no longer works. Send a new code.",
                                   comment: "Message on the DashSpend sign-in code step when the code expired or its attempts are used up")
        let generic = String(localized: "An error occurred", comment: "Generic error shown on the DashSpend sign-in screens when nothing more specific is known")

        switch error {
        case .codeInvalid(let attemptsLeft):
            guard let attemptsLeft else {
                return String(localized: "Wrong code. Please try again.", comment: "Error on the DashSpend sign-in code step when the typed code is wrong")
            }
            if attemptsLeft <= 0 { return noLongerWorks }
            return String(localized: "Wrong code. \(attemptsLeft) attempts left.", comment: "Error on the DashSpend sign-in code step when the code is wrong, %lld is the number of attempts left")
        case .codeExpired, .tooManyAttempts:
            return noLongerWorks
        case .invalidInput(let inputs):
            if inputs.contains("email") {
                return String(localized: "Enter a valid email address.", comment: "Error on the DashSpend sign-in when CardsRelay refused the typed email address")
            }
            return generic
        case .authInvalid, .noSession, .renewalAbandoned,
             .serviceUnavailable, .connectionFailed, .stillProcessing, .sessionStoreFailed,
             .rateLimited,
             .merchantNotFound, .orderNotFound, .endpointNotFound,
             .amountBelowLimit, .amountAboveLimit, .denominationNotOffered,
             .outOfStock, .quantityAboveLimit, .mixedCartNotSupported, .dailyLimitReached,
             .cryptoUnavailable, .merchantDisabled, .orderRefused, .unpaidOrdersPaused, .idempotencyConflict,
             .clientUnknown, .methodNotAllowed, .payloadTooLarge, .regionNotAllowed,
             .notAvailableOnNetwork, .shieldedPaymentsUnavailable,
             .unrecognised, .unexpectedResponse, .orderMayExist:
            return generic
        }
    }

    nonisolated static func countdownText(seconds: Int) -> String {
        let total = max(seconds, 0)
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%d:%02d", minutes, secs)
    }
}

private extension String {
    var isValidEmail: Bool {
        let emailRegex = "[A-Z0-9a-z._%+-]+@[A-Za-z0-9.-]+\\.[A-Za-z]{2,64}"
        let emailPredicate = NSPredicate(format:"SELF MATCHES %@", emailRegex)
        return emailPredicate.evaluate(with: self)
    }
}

extension GiftCardProvider {
    /// Fires when a sign-in screen of this provider must close: for CardsRelay, on a wallet or network switch, since
    /// its session belongs to one wallet and network (AC-17); never for the other providers.
    var signInClosingSwitches: AnyPublisher<Void, Never> {
        switch self {
        case .cardsRelay:
            return Publishers.Merge(
                NotificationCenter.default.publisher(for: SwiftDashSDKWalletState.activeWalletDidChangeNotification),
                NotificationCenter.default.publisher(for: NSNotification.Name.DWCurrentNetworkDidChange))
                .map { _ in () }
                .eraseToAnyPublisher()
        case .ctx:
            return Empty().eraseToAnyPublisher()
        #if PIGGYCARDS_ENABLED
        case .piggyCards:
            return Empty().eraseToAnyPublisher()
        #endif
        }
    }
}
