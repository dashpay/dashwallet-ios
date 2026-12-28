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

/// When the lock screen asks for biometrics by itself.
@objc(DWLockScreenViewControllerUnlockMode)
enum LockScreenUnlockMode: Int {
    /// Right away: the app was just launched.
    case instantly
    /// When the app becomes active: it was locked on going to the background.
    case applicationDidBecomeActive
}

@objc(DWLockScreenViewControllerDelegate)
protocol LockScreenViewControllerDelegate: AnyObject {
    func lockScreenViewControllerDidUnlock(_ controller: LockScreenViewController)
    /// A code scanned on the lock screen, held for the unlock (it replaces what is held): at the first unlock whose
    /// session is still current, whichever of the lock screen's own unlocks (keypad or biometrics) the holder uses, it is
    /// routed like a link (`DWExternalSendLauncher`): refused while a send runs, and held again only if the app locks
    /// during the route and nothing else was held meanwhile (`holdForUnlock:`). It has no lifetime yet (#1634).
    @objc(lockScreenViewController:didHoldScannedInputForUnlock:)
    func lockScreenViewController(_ controller: LockScreenViewController,
                                  didHoldScannedInputForUnlock paymentInput: DWPaymentInput)
    /// The support-assisted global wipe has already completed successfully.
    func lockScreenViewControllerDidWipe(_ controller: LockScreenViewController)
}

/// Hosts `LockScreenView` for `DWAppRootViewController`, and runs what the
/// screen starts: Forgot PIN, Quick Receive and Scan to Send.
///
/// A `DWBasePayViewController`, which runs the scanner: a code scanned here is
/// held, and paid only after the unlock.
@objc(DWLockScreenViewController)
final class LockScreenViewController: DWBasePayViewController, NavigationFullscreenable {
    @objc var unlockMode: LockScreenUnlockMode = .instantly
    @objc weak var delegate: LockScreenViewControllerDelegate?

    private lazy var viewModel = LockScreenViewModel()

    @objc(lockScreenWithUnlockMode:payModel:)
    static func lockScreen(unlockMode: LockScreenUnlockMode, payModel: DWPayModelProtocol) -> LockScreenViewController {
        let controller = LockScreenViewController()
        controller.unlockMode = unlockMode
        controller.payModel = payModel
        return controller
    }

    // MARK: Scan to Send

    /// The app is still locked here: the Send flow shows the source balances, so the wallet is unlocked first and
    /// Send opens over the unlocked app. Opening Send on the lock window would leave it there after the app locks again.
    /// No merchant is contacted while the app is locked: a scanned payment request is fetched by Send after the unlock.
    override func defersPaymentRequests() -> Bool { true }

    /// The root holds the scan before anything is asked, and the lock screen's own unlock opens it: the keypad on screen,
    /// or biometrics when the holder left them enabled (offered right away, as the login button does). A separate PIN
    /// prompt is not started: it would sit under the lock window while the keypad above it unlocks without the scan.
    override func presentScannedPaymentInput(_ paymentInput: DWPaymentInput) {
        delegate?.lockScreenViewController(self, didHoldScannedInputForUnlock: paymentInput)
        viewModel.authenticateUsingBiometrics()
    }

    /// Sends from the lock screen keep the balance hidden.
    override var locksBalance: Bool {
        get { true }
        set { }
    }

    var requiresNoNavigationBar: Bool { true }

    override var preferredStatusBarStyle: UIStatusBarStyle { .lightContent }

    override func viewDidLoad() {
        super.viewDidLoad()

        // A field of the app under the lock window keeps its keyboard over this
        // screen, and typing would go to it: take the keyboard down.
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)

        viewModel.onUnlock = { [weak self] in
            guard let self else { return }
            self.delegate?.lockScreenViewControllerDidUnlock(self)
        }

        let screen = LockScreenView(
            viewModel: viewModel,
            onForgotPin: { [weak self] in self?.forgotPin() },
            onQuickReceive: { [weak self] in self?.quickReceive() },
            onScanToSend: { [weak self] in self?.performScanQRCodeAction() }
        )
        let hosting = UIHostingController(rootView: screen)
        addChild(hosting)
        view.addSubview(hosting.view)
        hosting.view.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            hosting.view.topAnchor.constraint(equalTo: view.topAnchor),
            hosting.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            hosting.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            hosting.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        hosting.didMove(toParent: self)

        NotificationCenter.default.addObserver(self, selector: #selector(applicationDidBecomeActive),
                                               name: UIApplication.didBecomeActiveNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(applicationDidEnterBackground),
                                               name: UIApplication.didEnterBackgroundNotification, object: nil)
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        viewModel.startCheckingAuthState()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if unlockMode == .instantly {
            viewModel.tryOnceToUnlockUsingBiometrics(isCovered: presentedViewController != nil)
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        viewModel.stopCheckingAuthState()
        viewModel.discardEntry()
    }

    @objc private func applicationDidBecomeActive() {
        viewModel.tryOnceToUnlockUsingBiometrics(isCovered: presentedViewController != nil)
        viewModel.startCheckingAuthState()
    }

    @objc private func applicationDidEnterBackground() {
        viewModel.resetBiometricsAttempt()
        viewModel.stopCheckingAuthState()
        viewModel.discardEntry()
    }

    // MARK: Quick Receive

    private func quickReceive() {
        // The receive screen narrowed to Receive for the locked context.
        present(PaymentsLandingHostingController.quickReceiveController(), animated: true)
    }

    // MARK: Forgot PIN

    private func forgotPin() {
        viewModel.stopCheckingAuthState()

        // No PIN record: nothing was forgotten and no counter can advance, so
        // go straight to the recovery phrase. It stays mandatory — the PIN
        // guards spending, so a missing record must not hand the wallet over.
        guard viewModel.hasPinSet else {
            presentRecovery(action: .resetPin)
            return
        }

        // Prove ownership with the recovery phrase, then set a new PIN and
        // keep the wallet. Only past the wipe threshold is wiping offered too.
        guard viewModel.isAllowedToWipe else {
            presentRecovery(action: .resetPin)
            return
        }

        let sheet = UIAlertController(title: nil, message: nil,
                                      preferredStyle: UIDevice.current.userInterfaceIdiom == .pad ? .alert : .actionSheet)
        sheet.addAction(UIAlertAction(title: String(localized: "Reset PIN",
 comment: "Lock screen menu item and recovery phrase screen title, a verb phrase: set a new app PIN using the recovery phrase."), style: .default) { [weak self] _ in
            self?.presentRecovery(action: .resetPin)
        })
        sheet.addAction(UIAlertAction(title: String(localized: "Wipe All Wallets",
 comment: "Lock screen menu item and screen title, a verb phrase: delete every wallet stored on this device."), style: .destructive) { [weak self] _ in
            self?.confirmWipe()
        })
        sheet.addAction(UIAlertAction(title: String(localized: "Cancel",
 comment: "Button, a verb: cancel the action and close the alert, sheet or screen."), style: .cancel) { [weak self] _ in
            self?.viewModel.startCheckingAuthState()
        })
        present(sheet, animated: true)
    }

    private func confirmWipe() {
        WalletDeleteAllConfirmationCoordinator.present(
            from: self,
            cancelHandler: { [weak self] in self?.viewModel.startCheckingAuthState() },
            deleteAllHandler: { [weak self] in self?.presentRecovery(action: .supportWipe) }
        )
    }

    /// The recovery phrase screen, full screen: it is the root of a modal
    /// stack, so its close element leaves it.
    private func presentRecovery(action: DWRecoverAction) {
        let controller = RecoverWalletViewController()
        controller.action = action
        controller.delegate = self
        controller.closeHandler = { [weak self] in self?.dismissAndResume() }
        presentFullScreen(controller)
    }

    private func presentSetNewPin() {
        // Forgot PIN changes an existing PIN; with no PIN record it sets the first.
        let controller = SetPinViewController(intent: viewModel.hasPinSet ? .changePin : .setPin)
        controller.delegate = self
        presentFullScreen(controller)
    }

    private func presentFullScreen(_ controller: UIViewController) {
        let navigation = BaseNavigationController(rootViewController: controller)
        navigation.modalPresentationStyle = .fullScreen
        present(navigation, animated: true)
    }

    private func dismissAndResume() {
        dismiss(animated: true) { [weak self] in
            self?.viewModel.startCheckingAuthState()
        }
    }
}

// MARK: - RecoverWalletViewControllerDelegate

extension LockScreenViewController: RecoverWalletViewControllerDelegate {
    func recoverViewControllerDidVerifyPhrase(forPinReset controller: RecoverWalletViewController) {
        // Ownership proven, wallet untouched: set a new PIN, which unlocks.
        dismiss(animated: true) { [weak self] in
            self?.presentSetNewPin()
        }
    }

    func recoverViewControllerDidWipe(_ controller: RecoverWalletViewController) {
        guard controller.action == .supportWipe else {
            assertionFailure("ResetPin recovery never wipes")
            dismissAndResume()
            return
        }
        dismiss(animated: true) { [weak self] in
            guard let self else { return }
            self.delegate?.lockScreenViewControllerDidWipe(self)
        }
    }

    func recoverViewControllerDidRecoverWallet(_ controller: RecoverWalletViewController,
                                               recover recoverCommand: DWRecoverWalletCommand) {
        assertionFailure("ResetPin recovery never recovers a wallet")
        dismissAndResume()
    }
}

// MARK: - SetPinViewControllerDelegate

extension LockScreenViewController: SetPinViewControllerDelegate {
    func setPinViewControllerDidSetPin(_ controller: SetPinViewController) {
        dismiss(animated: true) { [weak self] in
            guard let self else { return }
            self.delegate?.lockScreenViewControllerDidUnlock(self)
        }
    }

    func setPinViewControllerDidCancel(_ controller: SetPinViewController) {
        // The phrase was proven but no new PIN set: back to the lock screen,
        // where the old PIN still works, or Set PIN is offered again.
        dismissAndResume()
    }
}
