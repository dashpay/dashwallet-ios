//  
//  Created by Andrei Ashikhmin
//  Copyright © 2024 Dash Core Group. All rights reserved.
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

/// The app's own dialog, kept for the screens that already use it. New screens use
/// DashUIKit's `ModalDialog`; moving these is dashpay/dashwallet-ios#1355.
struct LegacyModalDialog: View {
    enum Style {
        case regular
        case warning
        case error
    }
    
    var style: Style = .regular
    var icon: IconName? = nil
    var heading: String
    var textBlock1: String? = nil
    var textBlock2: String? = nil
    var smallButtonText: String? = nil
    var smallButtonIcon: IconName? = nil
    var smallButtonAction: (() -> Void)? = nil
    var positiveButtonText: String
    var positiveButtonAction: () -> Void
    var negativeButtonText: String? = nil
    var negativeButtonAction: (() -> Void)? = nil
    var buttonsOrientation: Axis = .vertical
    var buttonsStyle: ButtonsGroup.Style = .regular
    
    var body: some View {
        VStack {
            if let icon = icon {
                switch icon {
                case .custom(let name, let bundle, let maxHeight):
                    Image(name, bundle: bundle)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 48, height: 48)
                        .padding(.top, 12)
                        .padding(.bottom, 16)
                case .system(let name):
                    Image(systemName: name)
                        .resizable()
                        .scaledToFit()
                        .imageScale(.medium)
                        .frame(width: 20, height: 20)
                        .frame(width: 48, height: 48)
                        .foregroundColor(Color.dash.whiteText)
                        .background(iconBackgroundColor(for: style))
                        .clipShape(Circle())
                        .padding(.top, 12)
                        .padding(.bottom, 16)
                case .image(let image, let maxHeight):
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 48, height: 48)
                        .padding(.top, 12)
                        .padding(.bottom, 16)
                }
            }
            
            Text(heading)
                .font(.calloutMedium)
                .lineSpacing(3)
                .multilineTextAlignment(.center)
            
            if let text = textBlock1 {
                Text(text)
                    .font(.subhead)
                    .lineSpacing(3)
                    .multilineTextAlignment(.center)
                    .foregroundColor(.dash.secondaryText)
                    .padding(.top, 1)
            }
            
            if let text = textBlock2 {
                Text(text)
                    .font(.subhead)
                    .lineSpacing(3)
                    .multilineTextAlignment(.center)
                    .foregroundColor(.dash.secondaryText)
                    .padding(.top, 1)
            }
            
            if let text = smallButtonText {
                DashButton(
                    text: text,
                    trailingIcon: smallButtonIcon,
                    style: .plain,
                    size: .extraSmall
                ) {
                    smallButtonAction?()
                }
                .overrideForegroundColor(.dash.blue)
            }
            
            ButtonsGroup(
                orientation: buttonsOrientation,
                style: buttonsStyle,
                positiveButtonText: positiveButtonText,
                positiveButtonAction: positiveButtonAction,
                negativeButtonText: negativeButtonText,
                negativeButtonAction: negativeButtonAction
            )
            .padding(.top, 24)
        }
        .padding(20)
        .background(Color.dash.secondaryBackground)
        .cornerRadius(16)
        .shadow(radius: 10)
        .frame(maxWidth: 340)
    }
    
    private func iconBackgroundColor(for style: Style) -> Color {
        switch style {
        case .regular:
            return .dash.blue
        case .warning:
            return .dash.yellow
        case .error:
            return .dash.red
        }
    }
}

extension UIViewController {
    func showModalDialog(
        style: LegacyModalDialog.Style = .regular,
        icon: IconName? = nil,
        heading: String,
        textBlock1: String? = nil,
        textBlock2: String? = nil,
        smallButtonText: String? = nil,
        smallButtonIcon: IconName? = nil,
        smallButtonAction: (() -> Void)? = nil,
        positiveButtonText: String,
        positiveButtonAction: (() -> Void)? = nil,
        negativeButtonText: String? = nil,
        negativeButtonAction: (() -> Void)? = nil,
        buttonsOrientation: Axis = .vertical,
        buttonsStyle: ButtonsGroup.Style = .regular
    ) { 
        let dialog = LegacyModalDialog(
            style: style,
            icon: icon,
            heading: heading,
            textBlock1: textBlock1,
            textBlock2: textBlock2,
            smallButtonText: smallButtonText,
            smallButtonIcon: smallButtonIcon,
            smallButtonAction: smallButtonAction,
            positiveButtonText: positiveButtonText,
            positiveButtonAction: {
                self.dismiss(animated: true)
                positiveButtonAction?()
            },
            negativeButtonText: negativeButtonText,
            negativeButtonAction: {
                self.dismiss(animated: true)
                negativeButtonAction?()
            },
            buttonsOrientation: buttonsOrientation,
            buttonsStyle: buttonsStyle
        )

        showModalDialog(dialog: dialog)
    }
    
    func showModalDialog(dialog: some View) {
        let hostingController = UIHostingController(rootView: dialog)
        hostingController.modalPresentationStyle = .overFullScreen
        hostingController.modalTransitionStyle = .crossDissolve
        hostingController.view.backgroundColor = UIColor(Color.dash.backgroundOverlay)
            
        present(hostingController, animated: true, completion: nil)
    }

    @MainActor
    @discardableResult
    func showModalDialog(
        style: LegacyModalDialog.Style = .regular,
        icon: IconName? = nil,
        heading: String,
        textBlock1: String? = nil,
        textBlock2: String? = nil,
        smallButtonText: String? = nil,
        smallButtonIcon: IconName? = nil,
        smallButtonAction: (() -> Void)? = nil,
        positiveButtonText: String,
        negativeButtonText: String? = nil,
        buttonsOrientation: Axis = .vertical,
        buttonsStyle: ButtonsGroup.Style = .regular,
        onAnswer: @escaping () -> Void = { }
    ) async -> Bool? {
        await presentModalDialog(onAnswer: onAnswer) { answer in
            LegacyModalDialog(
                style: style,
                icon: icon,
                heading: heading,
                textBlock1: textBlock1,
                textBlock2: textBlock2,
                smallButtonText: smallButtonText,
                smallButtonIcon: smallButtonIcon,
                smallButtonAction: smallButtonAction,
                positiveButtonText: positiveButtonText,
                positiveButtonAction: { answer(true) },
                negativeButtonText: negativeButtonText,
                negativeButtonAction: { answer(false) },
                buttonsOrientation: buttonsOrientation,
                buttonsStyle: buttonsStyle
            )
        }
    }

    /// Whether UIKit presents a dialog from this controller now: on a window, presenting nothing, not in a transition.
    var canPresentModalDialog: Bool {
        viewIfLoaded?.window != nil && presentedViewController == nil && !isBeingPresented && !isBeingDismissed
            && transitionCoordinator == nil
    }

    /// Presents the dialog `build` makes and returns the answer it gives through `answer`, which also takes the dialog
    /// away. `nil`, never a button's answer, when the dialog was not answered: its view disappeared without an answer
    /// (its presenter going away), or, at once, this controller cannot present now (UIKit would refuse it and its
    /// buttons would never be shown). A caller that needs the answer treats `nil` as not answered. `onAnswer` runs when
    /// the answer is given, before the dialog is gone. The first answer counts: a later tap before the dialog is gone
    /// changes nothing and dismisses nothing.
    @MainActor
    func presentModalDialog(onAnswer: @escaping () -> Void = { },
                            _ build: (_ answer: @escaping (Bool) -> Void) -> some View) async -> Bool? {
        guard canPresentModalDialog else { return nil }
        return await withCheckedContinuation { continuation in
            let answer = ModalDialogAnswer(continuation)
            let dialog = build { value in
                guard !answer.isAnswered else { return }
                answer.isAnswered = true
                answer.value = value
                onAnswer()
                self.dismiss(animated: true) { answer.resume() }
            }
            let hostingController = UIHostingController(rootView: dialog.onDisappear { answer.resume() })
            hostingController.modalPresentationStyle = .overFullScreen
            hostingController.modalTransitionStyle = .crossDissolve
            hostingController.view.backgroundColor = UIColor(Color.dash.backgroundOverlay)
            present(hostingController, animated: true, completion: nil)
        }
    }
}

/// Resumes a dialog's continuation once, with the answer its button set; `nil` when no button did.
@MainActor
private final class ModalDialogAnswer {
    private var continuation: CheckedContinuation<Bool?, Never>?
    var value: Bool?
    /// A button answered; the dialog is going away.
    var isAnswered = false

    init(_ continuation: CheckedContinuation<Bool?, Never>) {
        self.continuation = continuation
    }

    func resume() {
        continuation?.resume(returning: value)
        continuation = nil
    }
}
