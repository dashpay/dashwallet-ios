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

import UIKit

@objc(DWSetupViewControllerDelegate)
protocol SetupViewControllerDelegate: AnyObject {
    func setupViewControllerDidFinish(_ controller: SetupViewController)
}

/// Wallet setup for `DWAppRootViewController`: hosts `SetupView` and shows
/// the steps `SetupFlowModel` picks after Create a New Wallet or Recover
/// Wallet, each replacing the one before it.
@objc(DWSetupViewController)
final class SetupViewController: UIViewController, NavigationFullscreenable {
    @objc weak var delegate: SetupViewControllerDelegate?

    private let flow = SetupFlowModel()
    private var launchingWasDeferred = false
    private var isRestoring = false
    private var restoreOverlay: UIView?

    @objc
    static func controller() -> SetupViewController {
        SetupViewController()
    }

    /// Setup follows onboarding rather than the launch screen: the logo is
    /// already where it settles.
    @objc
    func setLaunchingAsDeferredController() {
        launchingWasDeferred = true
    }

    var requiresNoNavigationBar: Bool { true }

    override var preferredStatusBarStyle: UIStatusBarStyle { .lightContent }

    override func viewDidLoad() {
        super.viewDidLoad()

        view.backgroundColor = .black
        embedSwiftUI(SetupView(
            skipsLogoAnimation: launchingWasDeferred,
            onCreate: { [weak self] in self?.createWallet() },
            onRecover: { [weak self] in self?.recoverWallet() }
        ))
    }

    // MARK: Actions

    private func createWallet() {
        guard let step = flow.createWallet() else {
            assertionFailure("A new wallet always has a setup step left")
            return
        }
        navigationController?.setViewControllers([self, controller(for: step)], animated: true)
    }

    private func recoverWallet() {
        flow.startRecovering()

        let controller = DWRecoverViewController()
        controller.action = .recover
        controller.delegate = self
        navigationController?.pushViewController(controller, animated: true)
    }

    // MARK: Steps

    private func controller(for step: SetupFlowModel.Step) -> UIViewController {
        switch step {
        case .setPin:
            let controller = SetPinViewController(intent: .createNewWallet)
            controller.delegate = self
            return controller
        case .biometrics:
            let controller = BiometricAuthViewController()
            controller.onFinish = { [weak self] in
                guard let self else { return }
                self.show(self.flow.nextStep())
            }
            return controller
        case .backup:
            let controller = BackupInfoViewController.controller(with: .setup)
            controller.delegate = self
            controller.isCloseButtonHidden = true
            controller.isSkipButtonHidden = false
            return controller
        }
    }

    /// Shows `step`, or completes setup when there is none left.
    private func show(_ step: SetupFlowModel.Step?) {
        if let step {
            navigationController?.setViewControllers([self, controller(for: step)], animated: true)
        } else {
            completeSetup()
        }
    }

    private func completeSetup() {
        delegate?.setupViewControllerDidFinish(self)
    }

    // MARK: Restoring

    /// Runs a setup step that may restore the wallet, with touches blocked
    /// until it ends, and shows the step after it. A failed restore offers to
    /// try again; giving up leaves Set PIN, where the PIN is already saved.
    private func restore(_ step: @escaping @MainActor () async throws -> SetupFlowModel.Step?) {
        guard !isRestoring else { return }
        isRestoring = true
        let interactionView = navigationController?.view ?? view
        interactionView?.isUserInteractionEnabled = false
        showRestoreOverlay(on: interactionView)

        Task { @MainActor [weak self] in
            let result: Result<SetupFlowModel.Step?, Error>
            do {
                result = .success(try await step())
            } catch {
                result = .failure(error)
            }
            interactionView?.isUserInteractionEnabled = true
            guard let self else { return }
            self.isRestoring = false

            switch result {
            case .success(let next):
                self.hideRestoreOverlay()
                self.show(next)
            case .failure:
                // The overlay stays up behind the alert: the recovery phrase
                // is on the screen under it, and Try Again needs it covered.
                self.showRestoreFailure()
            }
        }
    }

    /// An opaque cover with a spinner, so a long restore does not look frozen
    /// and the recovery phrase typed on the screen under it is not readable.
    private func showRestoreOverlay(on host: UIView?) {
        guard restoreOverlay == nil, let host else { return }
        let overlay = UIView(frame: host.bounds)
        overlay.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        overlay.backgroundColor = .black

        let spinner = UIActivityIndicatorView(style: .large)
        spinner.color = .white
        spinner.startAnimating()

        let label = UILabel()
        label.text = String(localized: "Restoring your wallet…",
                            comment: "Wallet setup screen: progress text shown under a spinner while the wallet is restored from the recovery phrase.")
        label.textColor = .white
        label.font = .preferredFont(forTextStyle: .body)
        label.adjustsFontForContentSizeCategory = true
        label.textAlignment = .center
        label.numberOfLines = 0

        let stack = UIStackView(arrangedSubviews: [spinner, label])
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 16
        stack.translatesAutoresizingMaskIntoConstraints = false
        overlay.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: overlay.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: overlay.centerYAnchor),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: overlay.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: overlay.trailingAnchor, constant: -24),
        ])

        overlay.isAccessibilityElement = true
        overlay.accessibilityLabel = label.text
        overlay.accessibilityTraits = .updatesFrequently

        host.addSubview(overlay)
        restoreOverlay = overlay
        UIAccessibility.post(notification: .screenChanged, argument: overlay)
    }

    private func hideRestoreOverlay() {
        restoreOverlay?.removeFromSuperview()
        restoreOverlay = nil
    }

    /// The alert keeps the cause, which can name SDK internals, off screen.
    private func showRestoreFailure() {
        let alert = UIAlertController(
            title: String(localized: "Error"),
            message: String(localized: "An unknown error occurred. Please try again later."),
            preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: String(localized: "Cancel", comment: "Button, a verb: cancel the action and close the alert, sheet or screen."), style: .cancel) { [weak self] _ in
            self?.cancelRestore()
        })
        alert.addAction(UIAlertAction(title: String(localized: "Try Again", comment: "Button, a verb phrase: retry the failed wallet restore. Shown in the alert that reports a failed recovery."), style: .default) { [weak self] _ in
            guard let self else { return }
            self.restore { [flow = self.flow] in try await flow.retryRecovery() }
        })
        (navigationController?.topViewController ?? self).present(alert, animated: true)
    }

    /// Set PIN replaced the recovery phrase screen, so giving up there returns
    /// to the start of setup; with a PIN already set, the phrase screen stays.
    private func cancelRestore() {
        hideRestoreOverlay()
        flow.cancelRecovery()
        if navigationController?.topViewController is SetPinViewController {
            navigationController?.popViewController(animated: true)
        }
    }
}

// MARK: - SetPinViewControllerDelegate

extension SetupViewController: SetPinViewControllerDelegate {
    func setPinViewControllerDidCancel(_ controller: SetPinViewController) {
        flow.didCancelPin()
        navigationController?.popViewController(animated: true)
    }

    func setPinViewControllerDidSetPin(_ controller: SetPinViewController) {
        restore { [flow] in try await flow.didSetPin() }
    }
}

// MARK: - BackupInfoViewControllerDelegate

extension SetupViewController: BackupInfoViewControllerDelegate {
    func secureWalletRoutineDidCancel(_ controller: UIViewController) {
        completeSetup()
    }

    func secureWalletRoutineDidVerify(_ controller: UIViewController) { }

    func secureWalletRoutineDidFinish(_ controller: VerifiedSuccessfullyViewController) {
        completeSetup()
    }
}

// MARK: - DWRecoverViewControllerDelegate

extension SetupViewController: DWRecoverViewControllerDelegate {
    func recoverViewControllerDidRecoverWallet(_ controller: DWRecoverViewController,
                                               recover recoverCommand: DWRecoverWalletCommand) {
        restore { [flow] in
            try await flow.didEnterRecoveryPhrase {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    recoverCommand.execute { error in
                        if let error {
                            continuation.resume(throwing: error)
                        } else {
                            continuation.resume()
                        }
                    }
                }
            }
        }
    }

    func recoverViewControllerDidWipe(_ controller: DWRecoverViewController) {
        navigationController?.popViewController(animated: true)
    }
}
