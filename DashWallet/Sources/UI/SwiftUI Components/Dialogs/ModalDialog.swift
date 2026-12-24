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
    
    /// Presents `dialog` over the full screen; returns its controller, which UIKit holds only while it is shown.
    @discardableResult
    func showModalDialog(dialog: some View) -> UIViewController {
        let hostingController = UIHostingController(rootView: dialog)
        hostingController.modalPresentationStyle = .overFullScreen
        hostingController.modalTransitionStyle = .crossDissolve
        hostingController.view.backgroundColor = UIColor(Color.dash.backgroundOverlay)
            
        present(hostingController, animated: true, completion: nil)
        return hostingController
    }

    /// Shows a dialog and waits for it. It always answers, once: the button the user tapped, or `.unanswered`
    /// when the dialog could not be shown or went away without a tap. Presented on the topmost controller
    /// `self` presents; it closes only itself.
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
        buttonsStyle: ButtonsGroup.Style = .regular
    ) async -> ModalDialogAnswer {
        await withCheckedContinuation { continuation in
            let latch = DialogAnswerLatch(continuation)
            weak var host: AnsweringDialogHost?
            let tap: (ModalDialogAnswer) -> Void = { [weak latch] answer in
                guard let latch, latch.choose(answer) else { return }
                if let host {
                    host.closeWhenShown()
                } else {
                    latch.finish()
                }
            }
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
                positiveButtonAction: { tap(.positive) },
                negativeButtonText: negativeButtonText,
                negativeButtonAction: { tap(.negative) },
                buttonsOrientation: buttonsOrientation,
                buttonsStyle: buttonsStyle
            )

            let hostingController = AnsweringDialogHost(rootView: AnyView(dialog), latch: latch)
            hostingController.modalPresentationStyle = .overFullScreen
            hostingController.modalTransitionStyle = .crossDissolve
            hostingController.view.backgroundColor = UIColor(Color.dash.backgroundOverlay)
            host = hostingController

            // The topmost controller `self` presents: UIKit drops a present onto one that already presents.
            var presenter: UIViewController = self
            while let presented = presenter.presentedViewController, !presented.isBeingDismissed {
                presenter = presented
            }
            presenter.present(hostingController, animated: true, completion: nil)
            // A present UIKit dropped (off screen, or moving) shows nothing to answer.
            if hostingController.presentingViewController == nil {
                latch.finish()
            }
        }
    }
}

/// What an awaited dialog answered: the button tapped, or nothing when it was not shown or went away untapped.
enum ModalDialogAnswer: Equatable {
    case positive
    case negative
    case unanswered
}

/// Resumes one awaited dialog's continuation exactly once: with the first button tapped, or `.unanswered`.
@MainActor
final class DialogAnswerLatch {
    private var continuation: CheckedContinuation<ModalDialogAnswer, Never>?
    private var choice: ModalDialogAnswer?

    init(_ continuation: CheckedContinuation<ModalDialogAnswer, Never>) {
        self.continuation = continuation
    }

    /// Records the first tap; false for any later one.
    func choose(_ answer: ModalDialogAnswer) -> Bool {
        guard choice == nil, continuation != nil else { return false }
        choice = answer
        return true
    }

    /// Answers with the recorded tap, or `.unanswered`; once.
    func finish() {
        guard let continuation else { return }
        self.continuation = nil
        continuation.resume(returning: choice ?? .unanswered)
    }

    deinit {
        continuation?.resume(returning: choice ?? .unanswered)
    }
}

/// The awaited dialog's controller: it owns the latch, so a dialog taken down from outside, or released, answers.
final class AnsweringDialogHost: UIHostingController<AnyView> {
    private let latch: DialogAnswerLatch

    init(rootView: AnyView, latch: DialogAnswerLatch) {
        self.latch = latch
        super.init(rootView: rootView)
    }

    @available(*, unavailable)
    required init?(coder aDecoder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    private var closesWhenShown = false

    /// Closes the dialog and then answers; a tap that came while it was still appearing closes it once it has,
    /// since UIKit drops a dismissal during the present.
    func closeWhenShown() {
        guard !isBeingPresented else {
            closesWhenShown = true
            return
        }
        close()
    }

    /// `isBeingPresented` is still true here, so the deferred tap closes without asking it again.
    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if closesWhenShown {
            closesWhenShown = false
            close()
        }
    }

    private func close() {
        dismiss(animated: true) { [latch] in latch.finish() }
    }

    /// Gone for good (dismissed, directly or with a controller under it): answers. A screen presented over the
    /// dialog hides it without an answer; a released dialog answers through the latch.
    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isBeingDismissed || presentingViewController == nil { latch.finish() }
    }
}
