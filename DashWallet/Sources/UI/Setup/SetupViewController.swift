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
    private var restoreCover: UIHostingController<RestoreCoverView>?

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

        let controller = RecoverWalletViewController()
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
    private func show(_ step: SetupFlowModel.Step?, animated: Bool = true) {
        if let step {
            navigationController?.setViewControllers([self, controller(for: step)], animated: animated)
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
    ///
    /// `covering` is false for a step that restores nothing (the phrase was
    /// entered and Set PIN comes next), which needs no cover.
    private func restore(covering: Bool = true,
                         _ step: @escaping @MainActor () async throws -> SetupFlowModel.Step?) {
        guard !isRestoring else { return }
        isRestoring = true
        let interactionView = navigationController?.view ?? view
        interactionView?.isUserInteractionEnabled = false
        if covering { showRestoreOverlay(on: interactionView) }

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
                if covering {
                    // The next screen replaces the phrase screen under the
                    // cover, without a transition that could show it, and the
                    // cover goes once the screen is in place. With no next
                    // step the cover leaves with the setup it covers:
                    // `setupViewControllerDidFinish` replaces the root.
                    self.show(next, animated: false)
                    if next != nil {
                        self.hideRestoreOverlay()
                        UIAccessibility.post(notification: .screenChanged,
                                             argument: self.navigationController?.topViewController?.view)
                    }
                } else {
                    self.show(next)
                }
            case .failure:
                // The cover stays up behind the alert: the recovery phrase is
                // on the screen under it, and Try Again needs it covered.
                self.showRestoreOverlay(on: interactionView)
                self.restoreCover?.rootView = RestoreCoverView(isBusy: false)
                self.showRestoreFailure()
            }
        }
    }

    /// An opaque cover over the setup screens while a restore runs, so a long
    /// restore does not look frozen and the recovery phrase typed on the
    /// screen under it can be neither read nor edited. It stays behind the
    /// failure alert, without the spinner.
    private func showRestoreOverlay(on host: UIView?) {
        host?.endEditing(true)
        if let cover = restoreCover {
            cover.rootView = RestoreCoverView(isBusy: true)
            UIAccessibility.post(notification: .screenChanged, argument: cover.view)
            return
        }
        guard let host else { return }
        let cover = UIHostingController(rootView: RestoreCoverView(isBusy: true))
        cover.view.backgroundColor = .black
        cover.view.frame = host.bounds
        cover.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        cover.view.accessibilityViewIsModal = true
        // Child of the controller whose view holds it, so appearance and trait
        // changes reach it from the right parent.
        let parent = navigationController ?? self
        parent.addChild(cover)
        host.addSubview(cover.view)
        cover.didMove(toParent: parent)
        restoreCover = cover
        UIAccessibility.post(notification: .screenChanged, argument: cover.view)
    }

    private func hideRestoreOverlay() {
        guard let cover = restoreCover else { return }
        cover.willMove(toParent: nil)
        cover.view.removeFromSuperview()
        cover.removeFromParent()
        restoreCover = nil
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

// MARK: - RecoverWalletViewControllerDelegate

extension SetupViewController: RecoverWalletViewControllerDelegate {
    func recoverViewControllerDidRecoverWallet(_ controller: RecoverWalletViewController,
                                               recover recoverCommand: DWRecoverWalletCommand) {
        restore(covering: flow.restoresWhenPhraseIsEntered) { [flow] in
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

    func recoverViewControllerDidWipe(_ controller: RecoverWalletViewController) {
        navigationController?.popViewController(animated: true)
    }
}
