//
//  Created by Dash Core Group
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

import DashUIKit
import LocalAuthentication
import SwiftUI

// MARK: - LockScreenView

/// The screen the app opens on: the Dash logo over the photo, the PIN boxes
/// with Forgot PIN under them, the quick actions, and the keypad.
struct LockScreenView: View {
    @ObservedObject var viewModel: LockScreenViewModel

    let onForgotPin: () -> Void
    let onQuickReceive: () -> Void
    let onScanToSend: () -> Void

    /// The screen's own width: a window on iPad can be narrower than the device.
    @State private var width: CGFloat = 0

    var body: some View {
        VStack(spacing: 0) {
            GeometryReader { proxy in
                top(topInset: proxy.safeAreaInsets.top)
                    .ignoresSafeArea(edges: .top)
            }
            // Disabled keys look the same: while no PIN can be entered the
            // reason shows in place of the boxes.
            PinKeypad(
                isEnabled: viewModel.isKeypadEnabled,
                followsFinger: true,
                // Silent unless the hidden keyboard field below is in use.
                onTouchDown: { UIDevice.current.playInputClick() },
                canDelete: { !viewModel.pin.isEmpty },
                onDigit: viewModel.enter(digit:),
                onDelete: viewModel.deleteBackward
            )
            .padding(.top, 16)
            // 10pt inside the margins gives the keys the number keyboard's
            // width on a narrow screen.
            .padding(.horizontal, horizontalMargin + 10)
            .padding(.bottom, keypadBottomSpace)
            .background(Color("SecondaryBackgroundColor").ignoresSafeArea())
        }
        // The space under the keypad is measured from the edge of the screen,
        // and the hidden field's one-point input view moves nothing.
        .ignoresSafeArea(.container, edges: .bottom)
        .ignoresSafeArea(.keyboard)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .background {
            Image("image_bg")
                .resizable()
                .scaledToFill()
                .ignoresSafeArea()
                .accessibilityHidden(true)
        }
        // Typing on a hardware keyboard, as the old PIN field took it: one
        // hidden text responder with no software keyboard, which also takes the
        // keyboard from whatever is under the lock screen.
        .background {
            LockScreenHardwareKeyboard(viewModel: viewModel)
                .frame(width: 1, height: 1)
                .accessibilityHidden(true)
        }
    }

    /// Wider on large iPhones and iPad, as the system's layout margins are.
    private var horizontalMargin: CGFloat {
        width >= 414 ? 20 : 16
    }

    private var keypadBottomSpace: CGFloat {
        if UIDevice.current.userInterfaceIdiom == .pad { return 58 }
        return UIDevice.hasHomeIndicator ? 38 : 0
    }

    /// The PIN sits in the middle of the area above the keypad — measured
    /// from the top of the screen, not from under the status bar — unless
    /// that would bring it within 4pt of the quick actions; then it moves up.
    /// When even that does not fit (a short window, large text), the area
    /// scrolls.
    private func top(topInset: CGFloat) -> some View {
        ViewThatFits(in: .vertical) {
            LockScreenTopLayout {
                logo(topInset: topInset)
                pinPanel
                actions
            }
            ScrollView {
                VStack(spacing: 4) {
                    logo(topInset: topInset)
                    pinPanel
                    actions
                }
            }
        }
        .padding(.horizontal, horizontalMargin)
    }

    private func logo(topInset: CGFloat) -> some View {
        Image("dash_logo_template")
            .renderingMode(.template)
            .resizable()
            .scaledToFit()
            // The height the old image view had, which centres the art in it.
            .frame(width: 109, height: 33)
            .foregroundColor(.white)
            // Less room above the logo on a 4.7" screen.
            .padding(.top, topInset + (UIScreen.main.bounds.height <= 667 ? 16 : 42))
            .accessibilityHidden(true)
    }

    private var pinPanel: some View {
        VStack(spacing: 8) {
            LockScreenPinInput(viewModel: viewModel)
            Button(action: onForgotPin) {
                Text(viewModel.hasPinSet
                    ? String(localized: "Forgot PIN?",
                             comment: "Lock screen: button under the PIN keypad that starts resetting the PIN with the recovery phrase.")
                    : String(localized: "Set PIN",
                             comment: "Lock screen: button when the app has no PIN, a verb phrase: set an app PIN using the recovery phrase."))
                    .font(.system(.body))
                    .foregroundColor(.white)
                    .frame(minHeight: 54)
            }
            .accessibilityIdentifier(viewModel.hasPinSet ? "lock_forgot_pin_button" : "lock_set_pin_button")
        }
    }

    private var actions: some View {
        HStack(spacing: 4) {
            LockScreenActionButton(
                title: String(localized: "Quick Receive",
                              comment: "Lock screen: button that shows a receiving address QR code without unlocking the app."),
                image: "icon_lock_receive",
                action: onQuickReceive
            )
            .accessibilityIdentifier("lock_quick_receive_button")
            if viewModel.showsBiometricButton, let biometrics = biometricButton {
                LockScreenActionButton(
                    title: biometrics.title,
                    image: biometrics.image,
                    action: viewModel.authenticateUsingBiometrics
                )
                .accessibilityIdentifier("lock_biometric_login_button")
            }
            LockScreenActionButton(
                title: String(localized: "Scan to Send",
                              comment: "Lock screen: button that opens the QR scanner to pay, a verb phrase."),
                image: "icon_lock_scan_to_pay",
                action: onScanToSend
            )
            .accessibilityIdentifier("lock_scan_to_send_button")
            .disabled(!viewModel.isScanEnabled)
        }
        .frame(height: 96)
        .padding(.bottom, 4)
    }

    private var biometricButton: (title: String, image: String)? {
        switch viewModel.biometryType {
        case .faceID:
            return (String(localized: "Login with Face ID",
                           comment: "Lock screen button and the biometric login setup screen title: unlock the app with Face ID. Face ID is an Apple name, keep as is."), "icon_lock_faceid")
        case .touchID:
            return (String(localized: "Login with Touch ID",
                           comment: "Lock screen button and the biometric login setup screen title: unlock the app with Touch ID. Touch ID is an Apple name, keep as is."), "icon_lock_touchid")
        default:
            return nil
        }
    }
}

// MARK: - LockScreenTopLayout

/// The logo at the top, the quick actions at the bottom, and the PIN panel
/// centred between the two ends — moved up, if need be, to stay 4pt clear of
/// the actions. Its ideal height is what all three need, so `ViewThatFits`
/// falls back to scrolling when that is more than there is.
private struct LockScreenTopLayout: Layout {
    private static let panelGap: CGFloat = 4

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard subviews.count == 3 else { return proposal.replacingUnspecifiedDimensions() }
        let width = proposal.width
        let heights = subviews.map { $0.sizeThatFits(ProposedViewSize(width: width, height: nil)).height }
        let needed = heights.reduce(0, +) + Self.panelGap
        let fittedWidth = width ?? subviews.map { $0.sizeThatFits(.unspecified).width }.max() ?? 0
        return CGSize(width: fittedWidth, height: max(proposal.height ?? needed, needed))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count == 3 else { return }
        let (logo, panel, actions) = (subviews[0], subviews[1], subviews[2])
        let width = ProposedViewSize(width: bounds.width, height: nil)

        let logoHeight = logo.sizeThatFits(width).height
        logo.place(at: CGPoint(x: bounds.midX, y: bounds.minY), anchor: .top, proposal: width)

        let actionsHeight = actions.sizeThatFits(width).height
        actions.place(at: CGPoint(x: bounds.midX, y: bounds.maxY), anchor: .bottom, proposal: width)

        let panelHeight = panel.sizeThatFits(width).height
        let lowestTop = bounds.maxY - actionsHeight - Self.panelGap - panelHeight
        let panelTop = max(bounds.minY + logoHeight, min(bounds.midY - panelHeight / 2, lowestTop))
        panel.place(at: CGPoint(x: bounds.midX, y: panelTop), anchor: .top, proposal: width)
    }
}

// MARK: - LockScreenHardwareKeyboard

/// Hardware digits and Backspace for the PIN. The field takes them only while
/// the lock screen is frontmost, so nothing is entered under a sheet or alert.
private struct LockScreenHardwareKeyboard: UIViewRepresentable {
    /// Observed, so the field is updated on every change and on the once-a-second
    /// check: it follows the keypad's state and takes the keyboard back after a
    /// sheet or alert closes.
    @ObservedObject var viewModel: LockScreenViewModel

    func makeUIView(context: Context) -> HardwareNumericKeyboardTextField {
        let field = HardwareNumericKeyboardTextField()
        // The keypad's key clicks play only while the first responder's input
        // view asks for them.
        field.inputView = DWNumberKeyboardInputViewAudioFeedback(
            frame: CGRect(x: 0, y: 0, width: UIScreen.main.bounds.width, height: 1))
        configure(field)
        return field
    }

    func updateUIView(_ field: HardwareNumericKeyboardTextField, context: Context) {
        configure(field)
    }

    private func configure(_ field: HardwareNumericKeyboardTextField) {
        field.inputEnabled = viewModel.isKeypadEnabled
        field.onKey = { key in
            if key == NumericKeyboardLocaleSupport.deleteKey {
                viewModel.deleteBackward()
            } else if let digit = Int(key) {
                viewModel.enter(digit: digit)
            }
        }
        field.syncFirstResponderState()
    }
}

// MARK: - LockScreenPinInput

/// "Enter PIN", the attempts left, and the four boxes — or, when no PIN can
/// be entered, the reason in their place.
private struct LockScreenPinInput: View {
    @ObservedObject var viewModel: LockScreenViewModel

    var body: some View {
        VStack(spacing: 16) {
            Text(viewModel.title)
                .font(.system(.title3))
                .foregroundColor(Color("LightTitleColor"))
                .multilineTextAlignment(.center)
                .minimumScaleFactor(0.5)
                .accessibilityIdentifier("lock_pin_title")

            VStack(spacing: 8) {
                if let attempts = viewModel.attemptsText {
                    Text(attempts)
                        .font(.system(.footnote))
                        .foregroundColor(Color("LightTitleColor"))
                        .multilineTextAlignment(.center)
                }

                if let error = viewModel.errorText {
                    Text(error)
                        .font(.system(.subheadline))
                        .foregroundColor(Color("LightTitleColor"))
                        .multilineTextAlignment(.center)
                } else {
                    boxes
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var boxes: some View {
        PinBoxes(length: viewModel.pinLength, filled: viewModel.filledBoxes, emptyColor: .white)
            // The last box fills at once: the shake's animation would fade it in.
            .animation(nil, value: viewModel.filledBoxes)
            .modifier(ShakeEffect(shakes: CGFloat(viewModel.rejections)))
            .animation(.linear(duration: 0.4), value: viewModel.rejections)
    }
}

// MARK: - LockScreenActionButton

/// An icon over a caption: Quick Receive, biometric login, Scan to Send.
private struct LockScreenActionButton: View {
    let title: String
    let image: String
    let action: () -> Void

    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(decorative: image)
                Text(title)
                    .font(.system(.caption))
                    .foregroundColor(Color("LightTitleColor"))
                    .multilineTextAlignment(.center)
                    .minimumScaleFactor(0.5)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(FadingButtonStyle())
        .opacity(isEnabled ? 1 : 0.5)
    }
}

private struct FadingButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.5 : 1)
            .animation(.easeOut(duration: 0.075), value: configuration.isPressed)
    }
}

// MARK: - Previews

#if DEBUG
/// A lock screen state for previews, without the keychain.
private final class PreviewAuthentication: LockScreenAuthenticating {
    let pinRecord: AuthenticationService.PinRecord
    private let precheck: AuthenticationService.Precheck

    init(pinRecord: AuthenticationService.PinRecord = .set, lockedOut: Bool = false, attempts: String? = nil) {
        self.pinRecord = pinRecord
        precheck = .init(shouldContinueAuthentication: !lockedOut, shouldLockout: lockedOut, attemptsMessage: attempts)
    }

    func verifyPin(_ inputPin: String) -> AuthenticationService.PinVerification { .wrongPinTryAgain }
    func authenticationPrecheck() -> AuthenticationService.Precheck { precheck }
    var failCount: UInt64 { 0 }
    var lockoutErrorMessage: String { "Try again in 6 minutes" }
    var biometryType: LABiometryType { .faceID }
    var isBiometricAuthenticationAllowed: Bool { false }
    func authenticateUsingBiometricsOnly(_ completion: @escaping (Bool) -> Void) { completion(false) }
}

@MainActor
private func previewScreen(_ service: PreviewAuthentication) -> some View {
    LockScreenView(viewModel: LockScreenViewModel(service: service),
                   onForgotPin: { }, onQuickReceive: { }, onScanToSend: { })
}

#Preview("Enter PIN") { previewScreen(.init()) }
#Preview("Attempts left") { previewScreen(.init(attempts: "1 attempt(s) remaining")) }
#Preview("Locked out") { previewScreen(.init(lockedOut: true)) }
#Preview("No PIN") { previewScreen(.init(pinRecord: .missing)) }
#Preview("Unreadable PIN") { previewScreen(.init(pinRecord: .unreadable)) }
#endif
