//
//  Created by PT
//  Copyright © 2023 Dash Core Group. All rights reserved.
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

// MARK: - SecureWalletInfoType

@objc(DWSecureWalletInfoType)
enum SecureWalletInfoType: Int {
    @objc(DWSecureWalletInfoType_Setup)
    case setup

    @objc(DWSecureWalletInfoType_Reminder)
    case reminder
}

// MARK: - BackupInfoViewControllerDelegate

@objc(DWBackupInfoViewControllerDelegate)
protocol BackupInfoViewControllerDelegate: DWSecureWalletDelegate { }

// MARK: - RevealSession

/// A request to show the recovery phrase belongs to the foreground session
/// it was made in. Leaving the app ends the session, and a request made
/// before that must not show the words afterwards: the user asks again.
final class RevealSession {
    private(set) var token = 0

    func end() {
        token += 1
    }

    func isCurrent(_ requestToken: Int) -> Bool {
        requestToken == token
    }
}

// MARK: - BackupInfoViewController

/// Hosts `BackupInfoView`: why the recovery phrase matters, then Show
/// Recovery Phrase (after the PIN, unless setup just asked for it) or Skip.
@objc(DWBackupInfoViewController)
final class BackupInfoViewController: BaseViewController {
    @objc
    public weak var delegate: BackupInfoViewControllerDelegate?

    public var type: SecureWalletInfoType = .setup

    @objc
    var isSkipButtonHidden = true {
        didSet { viewModel.isSkipButtonHidden = isSkipButtonHidden }
    }

    @objc
    var isCloseButtonHidden = false {
        didSet { reloadCloseButton() }
    }

    /// Only explains, with no buttons: opened from "Why I should not take a
    /// screenshot?".
    @objc
    var isAllActionHidden = false {
        didSet {
            viewModel.areActionsHidden = isAllActionHidden
            reloadCloseButton()
        }
    }

    private let viewModel = BackupInfoViewModel()
    private let navigationBar = NavigationBarModel()
    let revealSession = RevealSession()
    private weak var failureAlert: UIAlertController?
    /// The latest Show Recovery Phrase request waiting for the wallet to be
    /// stored; the words show only if it is still from the running session.
    private var pendingRevealToken: Int?
    /// Generates the phrase and creates the wallet, when `createsNewWallet`.
    private var seedPhraseModel: DWPreviewSeedPhraseModel?

    /// `true` when this screen is the onboarding create-wallet step and no
    /// wallet exists yet — i.e. it will generate the phrase and create the
    /// wallet (lazily, in `createNewWallet(then:)`). `.setup` is also used
    /// for the "back up existing wallet" entry points, where it's `false`.
    private var createsNewWallet = false
    /// Picker state (selection + locked-after-creation); `selection` is read
    /// when the wallet is created.
    private let phraseLengthModel = RecoveryPhraseLengthPickerModel()

    @objc
    static func controller(with type: SecureWalletInfoType) -> BackupInfoViewController {
        let controller = BackupInfoViewController()
        controller.type = type
        return controller
    }

    override func viewDidLoad() {
        super.viewDidLoad()

        if type == .setup && !WalletEnvironment.hasWallet {
            // Create-wallet entry point. The wallet itself is created lazily —
            // on "Show Recovery Phrase" or "Skip" — so the user can still pick
            // the phrase length on this screen first.
            seedPhraseModel = DWPreviewSeedPhraseModel()
            createsNewWallet = true
        }

        viewModel.isSkipButtonHidden = isSkipButtonHidden
        viewModel.areActionsHidden = isAllActionHidden
        viewModel.phraseLength = createsNewWallet ? phraseLengthModel : nil
        viewModel.onShowPhrase = { [weak self] in self?.backupButtonAction() }
        viewModel.onSkip = { [weak self] in self?.skipButtonAction() }

        view.backgroundColor = UIColor(named: "SecondaryBackgroundColor")
        embedSwiftUI(BackupInfoView(viewModel: viewModel))
        installNavigationBar(navigationBar)
        reloadCloseButton()

        NotificationCenter.default.addObserver(self,
                                               selector: #selector(applicationWillResignActive),
                                               name: UIApplication.willResignActiveNotification,
                                               object: nil)
    }

    /// Wallet storage goes on, but a pending request to show the phrase ends,
    /// and an alert offering a retry goes with it. A new request starts from
    /// Show Recovery Phrase again, and with the PIN where that asks for it.
    @objc
    private func applicationWillResignActive() {
        revealSession.end()
        failureAlert?.dismiss(animated: false)
    }

    // MARK: Actions

    @objc
    private func closeAction() {
        delegate?.secureWalletRoutineDidCancel(self)
    }

    private func skipButtonAction() {
        // Skipping the backup must still leave the user with a wallet: setup
        // ends only once it is stored.
        guard createsNewWallet else {
            delegate?.secureWalletRoutineDidCancel(self)
            return
        }
        createNewWallet { [weak self] in
            guard let self else { return }
            self.delegate?.secureWalletRoutineDidCancel(self)
        }
    }

    private func backupButtonAction() {
        let authManager = AuthenticationService.shared
        // Taken before the PIN prompt, so an answer that arrives after the
        // app left the foreground does not show the words.
        let token = revealSession.token

        if type == .setup && authManager.didAuthenticate {
            showSeedPhrase(token: token)
        } else {
            authManager.authenticate(withPrompt: nil,
                                     usingBiometricAuthentication: false,
                                     alertIfLockout: true) { [weak self] authenticated, _, _ in
                guard authenticated, let self else { return }
                self.showSeedPhrase(token: token)
            }
        }
    }

    /// A new wallet's phrase once the wallet is stored; an existing wallet's
    /// phrase only when it can be read and is a valid phrase, so the backup
    /// never runs on anything else.
    func showSeedPhrase(token: Int) {
        guard revealSession.isCurrent(token) else { return }

        if createsNewWallet, let seedPhraseModel {
            pendingRevealToken = token
            createNewWallet(then: { [weak self] in
                guard let self, let pending = self.pendingRevealToken else { return }
                self.pendingRevealToken = nil
                guard self.revealSession.isCurrent(pending) else { return }
                self.showSeedPhraseViewController(model: seedPhraseModel)
            }, retry: { [weak self] in self?.backupButtonAction() })
            return
        }

        let mnemonic: String
        do {
            mnemonic = try DWPreviewSeedPhraseModel.activeWalletMnemonic()
        } catch {
            showFailure { [weak self] in self?.backupButtonAction() }
            return
        }
        showSeedPhraseViewController(model: DWPreviewSeedPhraseModel(existingSeedPhrase: mnemonic))
    }

    /// Generates the recovery phrase at the chosen length and creates the
    /// wallet from it, then runs `next`. `DWPreviewSeedPhraseModel` keeps the
    /// phrase, so the next screen shows exactly the words stored, and a retry
    /// after a failure stores the same words.
    /// A failure offers `retry`, which by default creates the wallet again.
    private func createNewWallet(then next: @escaping () -> Void, retry: (() -> Void)? = nil) {
        guard let seedPhraseModel, !viewModel.isCreatingWallet else { return }
        viewModel.isCreatingWallet = true
        reloadCloseButton()
        seedPhraseModel.newWalletWordCount = UInt(phraseLengthModel.selection.rawValue)
        phraseLengthModel.isLocked = true

        seedPhraseModel.createNewWallet { [weak self] error in
            guard let self else { return }
            self.viewModel.isCreatingWallet = false
            self.reloadCloseButton()
            if error == nil {
                next()
            } else {
                self.showFailure(retry: retry ?? { [weak self] in self?.createNewWallet(then: next) })
            }
        }
    }

    private func showSeedPhraseViewController(model: DWPreviewSeedPhraseModel) {
        let controller = RecoveryPhraseViewController(model: model, mode: .backup)
        controller.delegate = delegate
        navigationController?.pushViewController(controller, animated: true)
    }

    /// The alert keeps the cause, which can name SDK internals, off screen.
    private func showFailure(retry: @escaping () -> Void) {
        let alert = UIAlertController(
            title: String(localized: "Error"),
            message: String(localized: "An unknown error occurred. Please try again later."),
            preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel))
        alert.addAction(UIAlertAction(title: String(localized: "Try Again"), style: .default) { _ in retry() })
        failureAlert = alert
        present(alert, animated: true)
    }

    // MARK: Navigation bar

    /// Back when the screen only explains; Close when it can be closed, and
    /// not while the wallet is being created.
    private func reloadCloseButton() {
        guard isViewLoaded else { return }
        navigationBar.leading = isAllActionHidden
            ? .init(element: .back) { [weak self] in self?.navigationController?.popViewController(animated: true) }
            : nil
        navigationBar.trailing = isCloseButtonHidden || isAllActionHidden || viewModel.isCreatingWallet
            ? nil
            : .init(element: .close) { [weak self] in self?.closeAction() }
    }
}

// MARK: NavigationBarDisplayable

extension BackupInfoViewController: NavigationBarDisplayable {
    var isNavigationBarHidden: Bool { true }
}
