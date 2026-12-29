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

// MARK: - ConfirmOrderHostingController

/// Thin UIKit wrapper for the Coinbase "Order Preview". It is a
/// `BaseViewController` so the shared Coinbase helpers (2FA, result screens,
/// error alerts) work on it as they did on the UIKit screen.
final class ConfirmOrderHostingController: BaseViewController, NavigationBarDisplayable, NavigationStackControllable {
    var isNavigationBarHidden: Bool { true }

    weak var codeConfirmationController: TwoFactorAuthHostingController?

    private let viewModel: ConfirmOrderViewModel

    init(paymentMethod: CoinbasePaymentMethod, plainAmount: UInt64) {
        viewModel = ConfirmOrderViewModel(paymentMethod: paymentMethod, plainAmount: plainAmount)
        super.init(nibName: nil, bundle: nil)

        viewModel.model.transactionDelegate = self
        viewModel.onPlaceOrderFailed = { [weak self] error in
            self?.transferFromCoinbaseToWalletDidFail(with: error)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .dw_secondaryBackground()

        let rootView = ConfirmOrderView(
            viewModel: viewModel,
            onBack: { [weak self] in self?.askToCancel() },
            onCancel: { [weak self] in self?.askToCancel() },
            onFeeInfo: { [weak self] in self?.showFeeInfo() }
        )
        let hostingController = UIHostingController(rootView: rootView)
        hostingController.view.backgroundColor = .clear
        addChild(hostingController)
        view.addSubview(hostingController.view)
        hostingController.didMove(toParent: self)

        hostingController.view.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            hostingController.view.topAnchor.constraint(equalTo: view.topAnchor),
            hostingController.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            hostingController.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            hostingController.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        // Back from 2FA or from "Retry" on the failure screen: the order
        // attempt is over, so Confirm is usable again.
        if !isMovingToParent {
            viewModel.stopPlacingOrder()
        }
        // Leaving asks first, so no swipe-back.
        navigationController?.interactivePopGestureRecognizer?.isEnabled = false
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        navigationController?.interactivePopGestureRecognizer?.isEnabled = true
    }

    // MARK: NavigationStackControllable

    func shouldPopViewController() -> Bool {
        askToCancel()
        return false
    }

    // MARK: Private

    private func askToCancel() {
        guard !viewModel.isPlacingOrder else { return }
        let alert = UIAlertController(title: nil,
                                      message: String(localized: "Are you sure you want to cancel this order?", comment: "Coinbase › Buy Dash › Order preview: message of the alert that asks to confirm cancelling the purchase (Yes / No)."),
                                      preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: String(localized: "No", comment: "Coinbase: button of the alert that asks to confirm cancelling, an answer: no, keep it."), style: .cancel))
        alert.addAction(UIAlertAction(title: String(localized: "Yes", comment: "Coinbase: button of the alert that asks to confirm cancelling, an answer: yes, cancel it."), style: .default) { [weak self] _ in
            self?.navigationController?.popViewController(animated: true)
        })
        present(alert, animated: true)
    }

    private func showFeeInfo() {
        let vc = BasicInfoController()
        vc.mainAction = { UIApplication.shared.open(kCoinbaseFeeInfoURL) }
        vc.icon = "coinbase.fee.info"
        vc.headerText = String(localized: "Fees in crypto purchases", comment: "Title of the sheet that explains the fees of a crypto purchase (Coinbase order preview and Dash DEX order preview).")
        vc.descriptionText = String(localized: """
            In addition to the displayed Coinbase fee, we include a spread in the price. When using Advanced Trade, no spread is included because you are interacting directly with the order book.\n
            Cryptocurrency markets are volatile, and this allows us to temporarily lock in a price for trade execution.
            """, comment: "Coinbase › Fees in crypto purchases sheet: text. Spread: a margin added to the price. Advanced Trade: a Coinbase product name.")
        vc.actionButtonText = String(localized: "Learn More...", comment: "Coinbase › Fee info sheet: button, a verb phrase, that opens Coinbase's page about fees.")

        present(BaseNavigationController(rootViewController: vc), animated: true)
    }
}

// MARK: CoinbaseCodeConfirmationPreviewing, CoinbaseTransactionHandling

extension ConfirmOrderHostingController: CoinbaseCodeConfirmationPreviewing, CoinbaseTransactionHandling {
    /// The order is placed before 2FA is asked: backing out of 2FA asks first.
    var isCancelingToFail: Bool { true }

    func showActivityIndicator() {}

    func hideActivityIndicator() {
        viewModel.stopPlacingOrder()
    }

    func codeConfirmationControllerDidContinue(with code: String, for idem: UUID) {
        viewModel.model.continueTransferFromCoinbase(with: code, idem: idem)
    }

    func codeConfirmationControllerDidCancel() {
        hideActivityIndicator()
        showFailedTransactionStatus(text: String(localized: "The Dash was successfully deposited to your Coinbase account. But there was a problem transfering it to Dash Wallet on this device.",
                                                 comment: "Coinbase › Buy Dash: message on the failed transfer screen; the purchase worked but the Dash stayed in the Coinbase account."))
    }
}
