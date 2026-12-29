//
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
import UIKit

// MARK: - TwoFactorAuthHostingController

/// Thin UIKit wrapper: the 2FA step is pushed onto the Coinbase flow's UIKit
/// navigation stack by `CoinbaseCodeConfirmationPreviewing`.
final class TwoFactorAuthHostingController: UIHostingController<TwoFactorAuthView>, NavigationStackControllable {
    // The UIKit bar stays hidden: `UIHostingController` conforms to
    // `NavigationBarDisplayable` with `isNavigationBarHidden == true`.

    var verifyHandler: ((String, UUID) -> Void)? {
        get { viewModel.onVerify }
        set { viewModel.onVerify = newValue }
    }

    var cancelHandler: (() -> Void)?

    /// A buy order is already placed when this screen shows, so backing out
    /// asks first: cancelling here does not cancel the trade.
    var isCancelingToFail = false

    private let viewModel: TwoFactorAuthViewModel
    private var didCancel = false

    init(idem: UUID) {
        let viewModel = TwoFactorAuthViewModel(idem: idem)
        self.viewModel = viewModel
        super.init(rootView: TwoFactorAuthView(viewModel: viewModel))
        viewModel.onBack = { [weak self] in self?.backAction() }
    }

    @MainActor
    required dynamic init?(coder aDecoder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func showInvalidCodeState() {
        viewModel.showInvalidCode()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .dw_background()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        // Swiping back would skip the "are you sure" question.
        if isCancelingToFail {
            navigationController?.interactivePopGestureRecognizer?.isEnabled = false
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        navigationController?.interactivePopGestureRecognizer?.isEnabled = true
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        // Popped by a swipe: the caller still has to drop its spinner.
        if isMovingFromParent {
            cancel()
        }
    }

    // MARK: NavigationStackControllable

    func shouldPopViewController() -> Bool {
        if isCancelingToFail {
            presentCancelConfirmation()
            return false
        }

        cancel()
        return true
    }

    // MARK: Private

    private func backAction() {
        if shouldPopViewController() {
            navigationController?.popViewController(animated: true)
        }
    }

    private func cancel() {
        guard !didCancel else { return }
        didCancel = true
        cancelHandler?()
    }

    private func presentCancelConfirmation() {
        let title = String(localized: "Are you sure you want to cancel this transaction?", comment: "Coinbase › Two-factor code screen: title of the alert shown when the user goes back from the screen after the purchase was placed.")
        let message = String(localized: "Canceling this transaction does not cancel the trade order. You will receive DASH on your Coinbase account shortly.",
                             comment: "Coinbase › Two-factor code screen: message of the alert shown when the user goes back; the purchase on Coinbase stays and the Dash stays in the Coinbase account.")
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: String(localized: "No", comment: "Coinbase: button of the alert that asks to confirm cancelling, an answer: no, keep it."), style: .cancel))
        alert.addAction(UIAlertAction(title: String(localized: "Yes", comment: "Coinbase: button of the alert that asks to confirm cancelling, an answer: yes, cancel it."), style: .default) { [weak self] _ in
            self?.cancel()
        })
        present(alert, animated: true)
    }
}
