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

import SwiftUI

// MARK: - SetPinViewModel

/// A new PIN, entered twice: Set PIN, then Confirm PIN. A mismatch shakes
/// the boxes and asks for the confirmation again; Cancel on Confirm PIN goes
/// back to Set PIN.
@MainActor
final class SetPinViewModel: ObservableObject {
    enum Step {
        case set
        case confirm
    }

    @Published private(set) var step: Step = .set
    @Published private(set) var pin = ""
    @Published private(set) var confirmation = ""
    /// Bumped on a mismatch, to shake the boxes.
    @Published private(set) var rejections = 0
    /// Off while the step slides or a mismatch shakes.
    @Published private(set) var isInputEnabled = true

    let pinLength = LockoutPolicy.pinLength

    /// The PIN was confirmed and saved.
    var onSet: (() -> Void)?
    /// Back on Set PIN, or saving the PIN failed.
    var onCancel: (() -> Void)?

    /// Saves the PIN; false when it could not be saved.
    private let savePin: (String) -> Bool
    /// Runs `work` after `delay`, once a slide or a shake is over.
    private let schedule: (_ delay: TimeInterval, _ work: @escaping () -> Void) -> Void
    private let feedback = UINotificationFeedbackGenerator()

    init(savePin: @escaping (String) -> Bool = { AuthenticationService.shared.setupNewPin($0) },
         schedule: @escaping (_ delay: TimeInterval, _ work: @escaping () -> Void) -> Void = { delay, work in
             DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
         }) {
        self.savePin = savePin
        self.schedule = schedule
    }

    /// Whether the wallet still needs its first PIN.
    static var shouldSetPin: Bool { !AuthenticationService.shared.hasPin() }

    var entered: String { step == .set ? pin : confirmation }

    func enter(digit: Int) {
        guard isInputEnabled, entered.count < pinLength else { return }
        switch step {
        case .set:
            pin.append(String(digit))
            if pin.count == pinLength { moveToConfirmation() }
        case .confirm:
            confirmation.append(String(digit))
            if confirmation.count == pinLength { check() }
        }
    }

    func deleteBackward() {
        guard isInputEnabled else { return }
        switch step {
        case .set:
            if !pin.isEmpty { pin.removeLast() }
        case .confirm:
            if !confirmation.isEmpty { confirmation.removeLast() }
        }
    }

    /// Back: leaves from Set PIN, starts over from Confirm PIN.
    func cancel() {
        guard isInputEnabled else { return }
        switch step {
        case .set:
            onCancel?()
        case .confirm:
            pin = ""
            confirmation = ""
            slide(to: .set)
        }
    }

    private func moveToConfirmation() {
        slide(to: .confirm)
        feedback.prepare()
    }

    private func slide(to step: Step) {
        isInputEnabled = false
        withAnimation(.spring(response: 0.35, dampingFraction: 1)) {
            self.step = step
        }
        schedule(0.35) { [weak self] in
            self?.isInputEnabled = true
        }
    }

    private func check() {
        isInputEnabled = false

        guard confirmation == pin else {
            feedback.notificationOccurred(.error)
            rejections += 1
            schedule(0.4) { [weak self] in
                guard let self else { return }
                self.confirmation = ""
                self.isInputEnabled = true
                self.feedback.prepare()
            }
            return
        }

        // Success only once the PIN is saved. Failing to save leaves, as
        // Back does, so the PIN can be set again.
        if savePin(pin) {
            feedback.notificationOccurred(.success)
            onSet?()
        } else {
            feedback.notificationOccurred(.error)
            onCancel?()
        }
    }
}

// MARK: - SetPinView

/// Set PIN and Confirm PIN over the keypad. The keypad has no Cancel: the
/// bar's back (or close) button leaves.
struct SetPinView: View {
    @ObservedObject var viewModel: SetPinViewModel

    @FocusState private var hasKeyboardFocus: Bool

    var body: some View {
        VStack(spacing: 0) {
            // Scrolls only when the largest text sizes do not fit.
            ViewThatFits(in: .vertical) {
                entry
                ScrollView { entry }
            }
            .frame(maxHeight: .infinity)

            PinKeypad(
                isEnabled: viewModel.isInputEnabled,
                onDigit: viewModel.enter(digit:),
                onDelete: viewModel.deleteBackward
            )
            // More room on iPad, as the screen had.
            .padding(.bottom, UIDevice.isIpad ? 24 : 4)
        }
        .padding(.horizontal, 16)
        .background(Color("SecondaryBackgroundColor").ignoresSafeArea())
        // Typing on a hardware keyboard, as the old PIN field took it.
        .focusable()
        .focused($hasKeyboardFocus)
        .focusEffectDisabled()
        // Fresh presses only: a held key must not fill in Confirm PIN too.
        .onKeyPress(characters: .decimalDigits, phases: .down) { press in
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

    private var entry: some View {
        VStack(spacing: 16) {
            ZStack {
                if viewModel.step == .set {
                    step(title: String(localized: "Set PIN", comment: "Set PIN screen: title, a verb phrase: choose the app PIN."), filled: viewModel.pin.count)
                        .accessibilityIdentifier("pin_set_step")
                        .frame(maxWidth: .infinity)
                        .transition(.asymmetric(insertion: .move(edge: .leading), removal: .opacity.animation(.linear(duration: 0.01))))
                } else {
                    step(title: String(localized: "Confirm PIN", comment: "Set PIN screen: title of the second step, a verb phrase: enter the new PIN again to confirm it."), filled: viewModel.confirmation.count)
                        .accessibilityIdentifier("pin_confirm_step")
                        .modifier(ShakeEffect(shakes: CGFloat(viewModel.rejections)))
                        .animation(.linear(duration: 0.4), value: viewModel.rejections)
                        .frame(maxWidth: .infinity)
                        .transition(.asymmetric(insertion: .move(edge: .trailing), removal: .opacity.animation(.linear(duration: 0.01))))
                }
            }
            .frame(maxWidth: .infinity)
            // The leaving step vanishes at once (a near-instant fade;
            // .identity would keep it on screen until the slide ends), so its
            // boxes never linger beside the incoming ones. Each step is full
            // width, so the incoming one slides in from the screen edge.
            .clipped()

            Text(String(localized: "This PIN will be required to unlock your app every time when you use it.", comment: "Set PIN screen: description under the PIN keypad."))
                .font(.system(.callout))
                .foregroundColor(Color("SecondaryTextColor"))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity)
    }

    private func step(title: String, filled: Int) -> some View {
        VStack(spacing: 16) {
            Text(title)
                .font(.system(.title3))
                .foregroundColor(Color("DarkTitleColor"))
                .minimumScaleFactor(0.5)
                .lineLimit(1)
                .accessibilityAddTraits(.isHeader)
            PinBoxes(length: viewModel.pinLength, filled: filled)
        }
        // A container, so the step identifier names the step, not each child.
        .accessibilityElement(children: .contain)
    }
}
