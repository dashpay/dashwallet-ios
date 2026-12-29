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

// MARK: - BuyDashHostingController

/// Thin UIKit wrapper: Buy Dash is pushed from the Coinbase integration screen
/// and pushes the order preview onto the same UIKit stack.
final class BuyDashHostingController: BaseViewController, NavigationBarDisplayable {
    var isNavigationBarHidden: Bool { true }

    private let viewModel = BuyDashViewModel()

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .dw_secondaryBackground()

        viewModel.onConfirmOrder = { [weak self] paymentMethod, amount in
            let vc = ConfirmOrderHostingController(paymentMethod: paymentMethod, plainAmount: amount)
            self?.navigationController?.pushViewController(vc, animated: true)
        }
        viewModel.onBuyFailed = { [weak self] error in
            self?.showError(error)
        }

        let rootView = BuyDashView(viewModel: viewModel, onBack: { [weak self] in
            self?.navigationController?.popViewController(animated: true)
        })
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

    // MARK: Private

    private func showError(_ error: Coinbase.Error) {
        let title: String
        let message: String
        let action: UIAlertAction?

        switch error {
        case .general(.noCashAccount), .general(.noPaymentMethods):
            title = error.failureReason ?? String(localized: "Error", comment: "Title of an error alert. Noun.")
            message = error.localizedDescription
            action = UIAlertAction(title: String(localized: "Add", comment: "Coinbase › Buy Dash: button in the 'no payment method' alert, a verb: add a payment method in Coinbase."), style: .default) { _ in
                UIApplication.shared.open(kCoinbaseAddPaymentMethodsURL)
            }
        case .transactionFailed(.notEnoughFunds):
            title = String(localized: "You don’t have enough balance", comment: "Coinbase › Buy Dash: title of the alert when the Coinbase balance is too low for the purchase.")
            message = String(localized: "Would you like to make a deposit for your purchase using a linked bank account?", comment: "Coinbase › Buy Dash: message of the alert when the Coinbase balance is too low; it offers to pay from a linked bank account.")
            action = UIAlertAction(title: String(localized: "Confirm", comment: "Coinbase › Buy Dash: alert button, a verb: pay for the purchase with a deposit from the linked bank account."), style: .default) { [weak self] _ in
                self?.viewModel.buy(retryWithDeposit: true)
            }
        case .transactionFailed(.limitExceded):
            // Over the authorization limit set when linking Coinbase.
            presentCoinbaseInfoSheet()
            return
        default:
            title = error.failureReason ?? String(localized: "Error", comment: "Title of an error alert. Noun.")
            message = error.localizedDescription
            action = nil
        }

        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        if let action {
            alert.addAction(action)
        }
        alert.addAction(UIAlertAction(title: String(localized: "Cancel", comment: "Button, a verb: cancel the action and close the alert, sheet or screen."), style: .cancel))
        present(alert, animated: true)
    }
}
