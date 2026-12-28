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

import UIKit
import SafariServices
import SwiftUI
import DashUIKit
import SwiftDashSDK

private let logger = AppLogger(category: "home-view-controller-shortcuts")

extension HomeViewController {
    func performAction(for action: ShortcutAction, sender: UIView?) {
        switch action.type {
        case .secureWallet:
            secureWalletAction()
        case .scanToPay:
            performScanQRCodeAction()
        case .payToAddress:
            delegate?.showPaymentsController(withActivePage: PaymentsViewControllerState.enterAddress.rawValue)
        case .buySellDash:
            buySellDashAction()
        case .payWithNFC:
            performNFCReadingAction()
        case .localCurrency:
            showLocalCurrencyAction()
        case .importPrivateKey:
            break
        case .switchToTestnet:
            Task { @MainActor in
                WalletLifecycleOverlayPresenter.shared.ensureActive()
                try? await SwiftDashSDKWalletRuntime.shared.switchNetwork(to: .testnet)
            }
        case .switchToMainnet:
            Task { @MainActor in
                WalletLifecycleOverlayPresenter.shared.ensureActive()
                try? await SwiftDashSDKWalletRuntime.shared.switchNetwork(to: .mainnet)
            }
        case .reportAnIssue:
            break
        case .createUsername:
            showCreateUsername(definedUsername: nil)
        case .receive:
            delegate?.showPaymentsController(withActivePage: PaymentsViewControllerState.receive.rawValue)
        case .explore:
            showExploreDash()
        case .spend:
            showWhereToSpend()
        case .send:
            delegate?.showPaymentsController(withActivePage: PaymentsViewControllerState.pay.rawValue)
        case .atm:
            showAtmList()
        case .sendToContact:
            showSendToContact()
        case .coinbase:
            showCoinbase()
        case .uphold:
            showUphold()
        case .topper:
            showTopper()
        case .getTestDash:
            showTestnetFaucet()
        case .switchWallet:
            showSwitchWallet()
        case .dashDEX:
            presentDashDEXAfterAuthentication()
        case .nodes:
            homeViewShowMasternodes()
        }
    }

    // MARK: - Switch Wallet

    /// Entry point of the Switch Wallet shortcut. Presentation scales with how
    /// many OTHER wallets exist: one → confirmation alert directly; two to
    /// five → bottom-sheet picker (then the same confirmation); more → the
    /// full Wallets screen (which has its own switch confirmation). The
    /// shortcut is hidden/degraded while only one wallet exists, so an empty
    /// list here is just a defensive no-op.
    private func showSwitchWallet() {
        let walletsViewModel = WalletsViewModel()
        walletsViewModel.reload()
        let others = walletsViewModel.rows.filter { !$0.isActive }
        guard !others.isEmpty else { return }

        if others.count == 1 {
            confirmWalletSwitch(to: others[0], viewModel: walletsViewModel)
        } else if others.count <= 5 {
            let dialog = WalletSwitchDialog(rows: others) { [weak self] row in
                self?.dismiss(animated: true) {
                    self?.confirmWalletSwitch(to: row, viewModel: walletsViewModel)
                }
            }
            let hostingController = UIHostingController(rootView: dialog)
            hostingController.setDetent(WalletSwitchDialog.height(rowCount: others.count))
            present(hostingController, animated: true)
        } else {
            guard let navigationController else { return }
            let controller = UIHostingController(rootView: WalletsScreen(vc: navigationController))
            navigationController.pushViewController(controller, animated: true)
        }
    }

    /// The always-shown switch confirmation. The switch itself runs through
    /// `WalletsViewModel.switchWallet` (shared runtime call + error logging);
    /// the home screen refreshes via the active-wallet-change notification.
    /// `viewModel` is captured by the action so it outlives the alert.
    private func confirmWalletSwitch(to row: WalletRow, viewModel: WalletsViewModel) {
        let alert = UIAlertController(
            title: String(localized: "Switch Wallet",
                comment: "Switch wallet alert and sheet title, and a Home shortcut label, a verb phrase: open another wallet on this device. Keep it short: 24 characters max."),
            message: String(localized: "Would you like to switch to \"\(row.displayName)\"? You can always switch back later.",
                comment: "Home › Switch Wallet alert: message. %@ = the name of the wallet to switch to."),
            preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: String(localized: "Cancel", comment: "Button, a verb: cancel the action and close the alert, sheet or screen."), style: .cancel))
        alert.addAction(UIAlertAction(title: String(localized: "Switch",
            comment: "Switch wallet confirmation alert: button, a verb: open the selected wallet instead of the current one."), style: .default) { _ in
            viewModel.switchWallet(to: row.walletId)
        })
        present(alert, animated: true)
    }

    // MARK: - Private

    private func secureWalletAction() {
        AuthenticationService.shared.authenticate(withPrompt: nil, usingBiometricAuthentication: false, alertIfLockout: true) { [weak self] authenticated, usedBiometrics, cancelled in
            guard authenticated else { return }
            self?.secureWalletActionAuthenticated()
        }
    }

    private func secureWalletActionAuthenticated() {
        let controller = BackupInfoViewController.controller(with: .setup)
        controller.delegate = self

        let navigationController = BaseNavigationController(rootViewController: controller)
        present(navigationController, animated: true, completion: nil)
    }

    private func buySellDashAction() {
        AuthenticationService.shared.authenticate(withPrompt: nil, usingBiometricAuthentication: DWGlobalOptions.sharedInstance().biometricAuthEnabled, alertIfLockout: true) { [weak self] authenticated, usedBiometrics, cancelled in
            guard authenticated else { return }
            self?.buySellDashActionAuthenticated()
        }
    }

    private func buySellDashActionAuthenticated() {
        let controller = BuySellPortalViewController.controller()
        controller.showCloseButton = true

        let navigationController = BaseNavigationController(rootViewController: controller)
        navigationController.modalPresentationStyle = .fullScreen
        present(navigationController, animated: true, completion: nil)
    }

    private func showLocalCurrencyAction() {
        let controller = LocalCurrencyModalController(currencyCode: nil, changesAppCurrency: true, onSelect: { _ in })
        present(controller, animated: true)
    }

    #if DASHPAY
    /// Create on the pending-invitation card: straight to the form in
    /// invitation mode. The Join DashPay sheet is skipped — the invitation
    /// pays, so there is no funding source to choose and no balance to check.
    func showCreateUsername(withInvitation invitation: PendingInvitation, amountDuffs: UInt64) {
        // A second tap on Create lands while the first push animates: only
        // Home itself pushes the form.
        guard let uri = invitation.normalizedURI,
              navigationController?.topViewController === self else { return }
        let controller = CreateUsernameViewController(invitation: invitation, invitationURI: uri, invitationAmountDuffs: amountDuffs)
        controller.completionHandler = { [weak self] result in
            guard result else { return }
            self?.view.dw_showInfoHUD(withText: String(localized: "Username was successfully requested",
                comment: "Toast after the user sent the request for a DashPay username."), offsetForNavBar: true)
        }
        navigationController?.pushViewController(controller, animated: true)
    }
    #endif

    func showCreateUsername(definedUsername: String?) {
        #if DASHPAY
        // A registration waiting to be recovered goes straight to the form.
        // A Core-funded attempt that failed with a recoverable asset lock has
        // already spent the registration amount, so the remaining balance is
        // routinely below the minimum: the interstitial would then disable
        // Continue and hide the transparent-funding escape, sealing off the
        // one screen that recognizes a pending recovery and waives the balance
        // requirement. The recovery IS the funding.
        if DWIdentityRegistrationCoordinator.shared.registrationRecovery().isPending {
            pushCreateUsernameForm(definedUsername: definedUsername)
            return
        }

        // Straight to the form. The shielded question is asked inside the
        // Join DashPay sheet's privacy page now, so the get-ready
        // interstitial that used to stand here is gone.
        pushCreateUsernameForm()
        #endif
    }

    #if DASHPAY
    /// The retry behind the Home row's `.creationFailed` / `.interrupted`
    /// report: the create form, prefilled, with NO readiness gate in front of
    /// it.
    ///
    /// Deliberately not `showCreateUsername`'s
    /// `hasPendingRegistrationRecovery()` branch. That predicate reads the SDK
    /// host (`SwiftDashSDKHost.shared.wallet` / `modelContainer`) and answers
    /// `false` while the host is still coming up — which is exactly the state a
    /// relaunched app is in when the row renders `.interrupted` from its
    /// persisted record. The tap would then fall through to the interstitial,
    /// and after a Core-funded attempt has spent the registration amount that
    /// screen disables Continue and hides the transparent escape: the user is
    /// walled off from the one form that recognizes the existing payment. The
    /// report is itself the evidence that an attempt already ran, so it decides
    /// the route and nothing else is consulted.
    func showCreateUsernameForRecovery(definedUsername: String?) {
        // Not reached through the Join DashPay sheet, so no funding pick
        // belongs to this visit: the form pins a source the recovery can use.
        CreateUsernameViewModel.discardChosenFundingSource()
        let trimmed = definedUsername?.trimmingCharacters(in: .whitespacesAndNewlines)
        pushCreateUsernameForm(
            definedUsername: (trimmed?.isEmpty ?? true) ? nil : trimmed)
    }
    #endif


    #if DASHPAY
    private func pushCreateUsernameForm(definedUsername: String? = nil) {
        let controller = CreateUsernameViewController(dashPayModel: model.dashPayModel, definedUsername: definedUsername)
        controller.completionHandler = { result in
            if (result) {
                self.view.dw_showInfoHUD(withText: String(localized: "Username was successfully requested",
                    comment: "Toast after the user sent the request for a DashPay username."), offsetForNavBar:true)
            } else {
                self.view.dw_showInfoHUD(withText: String(localized: "Your request was cancelled",
                    comment: "Toast after the user cancelled the DashPay username request."), offsetForNavBar:true)
            }
        }
        self.navigationController?.pushViewController(controller, animated: true)
    }
    #endif

    private func showExploreDash() {
        guard let navController = navigationController else { return }
        let screen = ExploreMenuScreen(
            vc: navController,
            onShowSendPayment: { [weak self] in
                self?.delegate?.showPaymentsController(withActivePage: PaymentsViewControllerState.pay.rawValue)
            },
            onShowReceivePayment: { [weak self] in
                self?.delegate?.showPaymentsController(withActivePage: PaymentsViewControllerState.receive.rawValue)
            },
            onShowGiftCard: { [weak self] txId in
                self?.showGiftCardDetails(txId: txId)
            }
        )
        let hostingController = UIHostingController(rootView: screen)
        navController.pushViewController(hostingController, animated: true)
    }

    private func showWhereToSpend() {
        let controller = MerchantListViewController()
        controller.initialSegment = .all
        controller.customNavBar = MerchantListViewController.CustomNavBarConfiguration(
            title: String(localized: "Where to Spend", comment: "Explore › Where to Spend: screen title, the list of merchants that accept Dash."),
            leading: .close,
            onBack: { [weak controller] in controller?.dismiss(animated: true) },
            onInfo: nil
        )
        controller.payWithDashHandler = { [weak self] in
            guard let self = self else { return }
            self.delegate?.showPaymentsController(withActivePage: PaymentsViewControllerState.pay.rawValue)
        }
        controller.onGiftCardPurchased = { [weak self, weak controller] txId in
            // Dismissing this flow while the pay screen's own pop is still running can be lost,
            // and the card is presented from that dismissal's completion.
            let showCard: () -> Void = { self?.showGiftCardDetails(txId: txId) }
            guard let navigationController = controller?.navigationController else {
                showCard()
                return
            }
            navigationController.afterCurrentTransition(showCard)
        }
        let navigationController = BaseNavigationController(rootViewController: controller)
        navigationController.modalPresentationStyle = .fullScreen
        present(navigationController, animated: true, completion: nil)
    }

    private func showAtmList() {
        let controller = AtmListViewController()
        controller.payWithDashHandler = { [weak self] in
            guard let self = self else { return }
            self.delegate?.showPaymentsController(withActivePage: PaymentsViewControllerState.receive.rawValue)
        }
        controller.sellDashHandler = { [weak self] in
            guard let self = self else { return }
            self.delegate?.showPaymentsController(withActivePage: PaymentsViewControllerState.pay.rawValue)
        }
        let navigationController = BaseNavigationController(rootViewController: controller)
        present(navigationController, animated: true, completion: nil)
    }

    private func showSendToContact() {
        #if DASHPAY
        // Row #18: open the SwiftUI contacts screen; paying happens
        // from a contact's profile sheet (WalletSendService.prepareContactPayment + broadcastContactPayment).
        let controller = UIHostingController(rootView: ContactsScreen())
        present(controller, animated: true)
        #endif
    }

    private func showCoinbase() {
        AuthenticationService.shared.authenticate(withPrompt: nil, usingBiometricAuthentication: DWGlobalOptions.sharedInstance().biometricAuthEnabled, alertIfLockout: true) { [weak self] authenticated, _, _ in
            guard authenticated else { return }
            self?.showCoinbaseAuthenticated()
        }
    }

    private func showCoinbaseAuthenticated() {
        // Full screen in its own navigation stack, like the Buy & Sell shortcut,
        // with a close button on the right.
        let controller: UIViewController
        if Coinbase.shared.isAuthorized {
            let integration = IntegrationViewController.controller(model: CoinbaseEntryPointModel())
            integration.userSignedOutBlock = { [weak integration] isNeedToShowSignOutError in
                guard let presenter = integration?.navigationController?.presentingViewController else { return }
                presenter.dismiss(animated: true) {
                    guard isNeedToShowSignOutError else { return }
                    presenter.showAlert(with: String(localized: "Error", comment: ""),
                                        message: Coinbase.Error.userSessionRevoked.localizedDescription,
                                        presentingViewController: presenter)
                }
            }
            controller = integration
        } else {
            controller = ServiceOverviewViewController.controller()
        }

        controller.navigationItem.rightBarButtonItem = UIBarButtonItem(systemItem: .close, primaryAction: UIAction { [weak controller] _ in
            controller?.navigationController?.dismiss(animated: true)
        })

        let navigationController = BaseNavigationController(rootViewController: controller)
        navigationController.modalPresentationStyle = .fullScreen
        present(navigationController, animated: true, completion: nil)
    }

    private func showUphold() {
        let controller = IntegrationViewController.controller(model: UpholdPortalModel())
        controller.hidesBottomBarWhenPushed = true
        let navigationController = BaseNavigationController(rootViewController: controller)
        present(navigationController, animated: true, completion: nil)
    }

    private func showTopper() {
        guard let bundleName = Bundle.main.infoDictionary?["CFBundleDisplayName"] as? String else { return }
        let urlString = TopperViewModel.shared.topperBuyUrl(walletName: bundleName)
        guard let url = URL(string: urlString) else { return }
        let safariViewController = SFSafariViewController.dw_controller(with: url)
        present(safariViewController, animated: true)
    }

    /// Testnet faucet, driven fully in-app (same flow as SwiftExampleApp's
    /// ReceiveAddressView): the SDK's `TestnetFaucet` client solves the
    /// faucet's soft cap.js proof-of-work on-device and posts the wallet's
    /// receive address to `/api/core-faucet` — 1 tDash arrives without
    /// leaving the app. On rate limit or any failure it falls back to the
    /// legacy behavior: copy the address, open the web faucet, and say why.
    private func showTestnetFaucet() {
        guard WalletEnvironment.isTestnet else { return }
        guard let address = SwiftDashSDKReceiveAddressReader.receiveAddress() else {
            openWebFaucetFallback(address: nil, reason: nil)
            return
        }

        view.dw_showProgressHUD(withMessage: String(localized: "Requesting tDash…",
            comment: "Home › testnet faucet shortcut: progress text while free test coins are requested. tDash = testnet Dash, keep as is."))
        Task { @MainActor in
            let outcome = await TestnetFaucet().requestCoreDash(address: address)
            self.view.dw_hideProgressHUD()
            switch outcome {
            case .sent(_, let amount):
                let dash = amount == amount.rounded()
                    ? String(format: "%.0f", amount)
                    : String(format: "%.4f", amount)
                self.view.dw_showInfoHUD(
                    withText: String(localized: "\(dash) tDash requested — it will arrive shortly",
                        comment: "Home › testnet faucet shortcut: toast after free test coins were requested. tDash = testnet Dash, keep as is. %@ = a number (e.g. 10)."),
                    offsetForNavBar: true)
            // The server's and the SDK's texts are not logged: they can quote the address.
            case .rateLimited:
                self.openWebFaucetFallback(address: address, reason: "rate limited")
            case .failed:
                self.openWebFaucetFallback(address: address, reason: "request failed")
            }
        }
    }

    /// Web fallback for rate-limit/failure: copy the receive address (the
    /// faucet page doesn't prefill it) and open the faucet in-app. The
    /// reason is logged, not toasted — the Safari sheet covers the HUD.
    private func openWebFaucetFallback(address: String?, reason: String?) {
        if let reason {
            logger.error("Faucet: falling back to web — \(reason, privacy: .public)")
        }
        if let address {
            UIPasteboard.general.string = address
        }
        let safariViewController = SFSafariViewController.dw_controller(with: TestnetFaucet.webURL)
        present(safariViewController, animated: true)
    }
    private func presentControllerModallyInNavigationController(_ controller: UIViewController) {
        if #available(iOS 13.0, *) {
            presentControllerModallyInNavigationController(controller, modalPresentationStyle: .automatic)
        } else {
            presentControllerModallyInNavigationController(controller, modalPresentationStyle: .fullScreen)
        }
    }

    private func presentControllerModallyInNavigationController(_ controller: UIViewController, modalPresentationStyle: UIModalPresentationStyle) {
        let cancelButton = UIBarButtonItem(barButtonSystemItem: .cancel, target: self, action: #selector(dismissModalControllerBarButtonAction(_:)))
        controller.navigationItem.leftBarButtonItem = cancelButton

        let navigationController = BaseNavigationController(rootViewController: controller)
        navigationController.modalPresentationStyle = modalPresentationStyle
        present(navigationController, animated: true, completion: nil)
    }

    @objc private func dismissModalControllerBarButtonAction(_ sender: Any) {
        dismiss(animated: true, completion: nil)
    }

    // MARK: - Shortcut Customization

    func presentShortcutSelection(for position: Int) {
        let hostingController = UIHostingController(rootView: shortcutSelectionSheetView(for: position))
        present(hostingController, animated: true)
    }

    private func shortcutSelectionSheetView(for position: Int) -> AnyView {
        let usedTypes = Set(HomeViewModel.shared.shortcutItems.map { $0.type })
        let sheet = DashUIKit.BottomSheet(title: String(localized: "Select option",
            comment: "Home › Customize shortcuts: title of the sheet listing the shortcuts to choose from."),
                                showBackButton: .constant(false)) {
            ShortcutSelectionView(usedTypes: usedTypes) { [weak self] selectedType in
                self?.applyShortcutCustomization(type: selectedType, at: position)
            }
        }

        if #available(iOS 16.4, *) {
            return AnyView(
                sheet
                    .presentationDetents([.large])
                    .presentationBackground(Color.dash.primaryBackground)
                    .presentationCornerRadius(32)
                    .presentationDragIndicator(.hidden)
            )
        } else if #available(iOS 16.0, *) {
            return AnyView(sheet.presentationDetents([.large]))
        } else {
            return AnyView(sheet)
        }
    }

    private func applyShortcutCustomization(type: ShortcutActionType, at position: Int) {
        var shortcuts: [Int] = HomeViewModel.shared.shortcutItems.map { $0.type.rawValue }

        guard position < shortcuts.count else { return }

        shortcuts[position] = type.rawValue
        DWGlobalOptions.sharedInstance().shortcuts = shortcuts.map { NSNumber(value: $0) }
        HomeViewModel.shared.reloadShortcuts()
        HomeViewModel.shared.recheckBannerAfterCustomization()
    }

    func showBackupWarningThenSelect(position: Int) {
        let alert = UIAlertController(
            title: String(localized: "Back Up Your Wallet", comment: "Home › removing the backup shortcut: alert title, asking the user to back up the recovery phrase first."),
            message: String(localized: "You haven't backed up your recovery phrase yet. Would you like to back up now before removing this shortcut?",
                comment: "Home › removing the backup shortcut: alert message under 'Back Up Your Wallet'."),
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: String(localized: "Back Up Now",
            comment: "Home › removing the backup shortcut: alert button, a verb phrase: back up the recovery phrase now."), style: .default) { [weak self] _ in
            self?.secureWalletAction()
        })
        alert.addAction(UIAlertAction(title: String(localized: "Skip",
            comment: "Button, a verb: skip this step and go on without doing it (backup, biometric login, onboarding, identity check)."), style: .destructive) { [weak self] _ in
            self?.presentShortcutSelection(for: position)
        })
        present(alert, animated: true)
    }

}
