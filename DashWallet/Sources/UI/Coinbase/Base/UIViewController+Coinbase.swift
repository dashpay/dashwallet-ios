//
//  Created by tkhp
//  Copyright © 2022 Dash Core Group. All rights reserved.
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

extension BaseViewController {
    public func showSuccessTransactionStatus(text: String) {
        let viewModel = OperationStatusViewModel(
            kind: .success,
            title: String(localized: "Transfer successful", comment: "Coinbase: title of the screen shown when a transfer succeeded."),
            message: text
        )
        viewModel.onClose = { [weak self] in
            guard let wSelf = self else { return }
            let nav = wSelf.navigationController

            // Dismiss any lingering overlay before we change the navigation stack.
            if let presented = nav?.presentedViewController ?? wSelf.presentedViewController {
                presented.dismiss(animated: false)
            }

            if let coinbaseRoot = nav?.controller(by: IntegrationViewController.self) {
                nav?.popToViewController(coinbaseRoot, animated: true)
                return
            }

            if let nav, nav.viewControllers.count > 1 {
                nav.popToRootViewController(animated: true)
                if nav.presentingViewController != nil {
                    nav.dismiss(animated: true)
                }
            } else {
                nav?.dismiss(animated: true) ?? wSelf.dismiss(animated: true)
            }
        }

        navigationController?.pushViewController(OperationStatusHostingController(viewModel: viewModel), animated: true)
    }

    public func showFailedTransactionStatus(text: String) {
        let viewModel = OperationStatusViewModel(
            kind: .failure,
            title: String(localized: "Transfer Failed", comment: "Coinbase: title of the screen shown when a transfer failed."),
            message: text,
            supportButtonTitle: String(localized: "Contact Coinbase Support",
                comment: "Coinbase: link on the two-factor code screen and button on the failed transfer screen, a verb phrase: contact Coinbase's support team.")
        )
        viewModel.onRetry = { [weak self] in
            guard let wSelf = self else { return }
            wSelf.navigationController?.popToViewController(wSelf, animated: true)
        }
        viewModel.onClose = { [weak self] in
            guard let wSelf = self, let nav = wSelf.navigationController else { return }
            if let previous = wSelf.previousControllerOnNavigationStack {
                nav.popToViewController(previous, animated: true)
            } else {
                nav.popToViewController(wSelf, animated: true)
            }
        }
        viewModel.onSupport = { UIApplication.shared.open(kCoinbaseContactURL) }
        navigationController?.pushViewController(OperationStatusHostingController(viewModel: viewModel), animated: true)
    }
}

// MARK: - CoinbaseCodeConfirmationPreviewing

protocol CoinbaseCodeConfirmationPreviewing: ActivityIndicatorPreviewing {
    var codeConfirmationController: TwoFactorAuthHostingController? { set get }
    var isCancelingToFail: Bool { get }
    func codeConfirmationControllerDidContinue(with code: String, for idem: UUID)
    func codeConfirmationControllerDidCancel()
}

extension CoinbaseCodeConfirmationPreviewing where Self: BaseViewController {
    var isCancelingToFail: Bool { false }

    func showCodeConfirmationController(idem: UUID) {
        let vc = TwoFactorAuthHostingController(idem: idem)
        vc.isCancelingToFail = isCancelingToFail
        vc.verifyHandler = { [weak self] (code: String, idem: UUID) in
            self?.codeConfirmationControllerDidContinue(with: code, for: idem)
        }
        vc.cancelHandler = { [weak self] in
            self?.codeConfirmationControllerDidCancel()
        }
        navigationController?.pushViewController(vc, animated: true)

        codeConfirmationController = vc
    }

    func showInvalidCodeState() {
        codeConfirmationController?.showInvalidCodeState()
    }
}

// MARK: - CoinbaseTransactionHandling

protocol CoinbaseTransactionHandling: CoinbaseCodeConfirmationPreviewing, CoinbaseTransactionDelegate, ErrorPresentable { }

extension CoinbaseTransactionHandling where Self: BaseViewController {
    func transferFromCoinbaseToWalletDidFail(with error: Error) {
        if case Coinbase.Error.transactionFailed(let r) = error {
            switch r {
            case .twoFactorRequired(let idem):
                showCodeConfirmationController(idem: idem)
            case .invalidVerificationCode:
                showInvalidCodeState()
            case .invalidAmount, .enteredAmountTooLow, .limitExceded, .notEnoughFunds:
                hideActivityIndicator()
                present(error: error)
            case .message(let msg):
                showFailedTransactionStatus(text: msg)
            default:
                showFailedTransactionStatus(text: r.localizedDescription)
            }
        } else {
            hideActivityIndicator()
            present(error: error)
        }
    }

    private func handleTransferFailure(with reason: Coinbase.Error.TransactionFailureReason) { }

    func transferFromCoinbaseToWalletDidCancel() {
        hideActivityIndicator()
    }

    func transferFromCoinbaseToWalletDidSucceed() {
        let successText = String(
            localized: "It could take up to 10 minutes to transfer Dash from Coinbase to Dash Wallet on this device",
            comment: "Coinbase › Transfer Dash: message on the success screen after Dash was sent from Coinbase to this wallet."
        )

        if let confirmationController = codeConfirmationController,
           confirmationController.presentingViewController != nil {
            codeConfirmationController = nil
            confirmationController.dismiss(animated: false) { [weak self] in
                self?.showSuccessTransactionStatus(text: successText)
            }
            return
        }

        codeConfirmationController = nil
        showSuccessTransactionStatus(text: successText)
    }
}
