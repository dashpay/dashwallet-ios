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

    @FocusState private var hasKeyboardFocus: Bool

    var body: some View {
        VStack(spacing: 0) {
            GeometryReader { proxy in
                top(topInset: proxy.safeAreaInsets.top)
                    .ignoresSafeArea(edges: .top)
            }
            LockScreenKeypad(
                isEnabled: viewModel.isKeypadEnabled,
                onDigit: viewModel.enter(digit:),
                onDelete: viewModel.deleteBackward
            )
        }
        .background {
            Image("image_bg")
                .resizable()
                .scaledToFill()
                .ignoresSafeArea()
                .accessibilityHidden(true)
        }
        // Typing on a hardware keyboard, as the old PIN field took it.
        .focusable()
        .focused($hasKeyboardFocus)
        .focusEffectDisabled()
        .onKeyPress(characters: .decimalDigits) { press in
            guard let digit = press.characters.first?.wholeNumberValue else { return .ignored }
            viewModel.enter(digit: digit)
            return .handled
        }
        .onKeyPress(.delete) {
            viewModel.deleteBackward()
            return .handled
        }
        .onAppear { hasKeyboardFocus = true }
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
        .padding(.horizontal, 16)
    }

    private func logo(topInset: CGFloat) -> some View {
        Image("dash_logo_template")
            .renderingMode(.template)
            .resizable()
            .scaledToFit()
            .frame(width: 109)
            .foregroundColor(.white)
            .padding(.top, topInset + 42)
            .accessibilityLabel("Dash") // a11y-ignore: A11Y009 the brand name, never translated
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
        .accessibilityElement(children: .combine)
        .accessibilityValue(viewModel.errorText == nil
            ? String(localized: "\(viewModel.pin.count) of \(viewModel.pinLength) digits entered",
                     comment: "Lock screen PIN, VoiceOver")
            : "")
    }

    /// White boxes that turn Dash blue with a dot as each digit is entered.
    private var boxes: some View {
        HStack(spacing: 10) {
            ForEach(0 ..< viewModel.pinLength, id: \.self) { index in
                let isFilled = index < viewModel.pin.count
                RoundedRectangle(cornerRadius: 8)
                    .fill(isFilled ? Color.dash.blue : Color.white)
                    .frame(width: 50, height: 50)
                    .overlay {
                        Circle()
                            .fill(Color.white)
                            .frame(width: 9, height: 9)
                            .opacity(isFilled ? 1 : 0)
                    }
            }
        }
        .modifier(ShakeEffect(shakes: CGFloat(viewModel.rejections)))
        .animation(.linear(duration: 0.4), value: viewModel.rejections)
    }
}

/// Moves the boxes side to side, three times per wrong PIN.
private struct ShakeEffect: GeometryEffect {
    var shakes: CGFloat

    var animatableData: CGFloat {
        get { shakes }
        set { shakes = newValue }
    }

    func effectValue(size: CGSize) -> ProjectionTransform {
        ProjectionTransform(CGAffineTransform(translationX: 10 * sin(shakes * .pi * 6), y: 0))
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
                Image(image)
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

// MARK: - LockScreenKeypad

/// The digits under the lock screen, laid out as the app's number keyboard:
/// keys up to 115pt wide, highlighted Dash blue while pressed.
private struct LockScreenKeypad: View {
    let isEnabled: Bool
    let onDigit: (Int) -> Void
    let onDelete: () -> Void

    private static let rows: [[Int]] = [[1, 2, 3], [4, 5, 6], [7, 8, 9]]

    var body: some View {
        VStack(spacing: 5) {
            ForEach(Self.rows, id: \.self) { row in
                HStack(spacing: 5) {
                    ForEach(row, id: \.self) { digit in
                        digitKey(digit)
                    }
                }
            }
            HStack(spacing: 5) {
                Color.clear
                    .frame(maxWidth: 115, maxHeight: 50)
                    .accessibilityHidden(true)
                digitKey(0)
                key(action: onDelete) {
                    Image(systemName: "delete.left")
                }
                // Held down, it keeps deleting, as the old keyboard's did.
                .buttonRepeatBehavior(.enabled)
                .accessibilityLabel(String(localized: "Delete", comment: "Number keyboard"))
            }
        }
        .padding(.top, 16)
        .padding(.bottom, 4)
        .frame(maxWidth: .infinity)
        .background(Color("SecondaryBackgroundColor").ignoresSafeArea())
        .disabled(!isEnabled)
    }

    private func digitKey(_ digit: Int) -> some View {
        key(action: { onDigit(digit) }) {
            Text(String(digit))
        }
    }

    private func key(action: @escaping () -> Void, @ViewBuilder label: () -> some View) -> some View {
        Button(action: action) {
            label()
                .font(.system(.title3))
                .frame(maxWidth: 115, maxHeight: 50)
                .frame(height: 50)
        }
        .buttonStyle(KeypadKeyStyle())
    }
}

/// Disabled keys look the same, as the old keyboard's did: while no PIN can
/// be entered the reason shows in place of the boxes.
private struct KeypadKeyStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundColor(configuration.isPressed
                ? Color("NumberKeyboardHighlightedTextColor")
                : Color("NumberKeyboardTextColor"))
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(configuration.isPressed ? Color.dash.blue : Color("SecondaryBackgroundColor"))
            )
            .contentShape(Rectangle())
    }
}
