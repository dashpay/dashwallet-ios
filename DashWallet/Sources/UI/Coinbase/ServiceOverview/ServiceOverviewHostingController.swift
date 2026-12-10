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

import AuthenticationServices
import SwiftUI
import UIKit

// MARK: - ServiceOverviewHostingController

/// Thin UIKit wrapper for "Link your Coinbase account". It keeps the UIKit
/// navigation bar: pushed from Buy & Sell it shows Back, opened from the home
/// shortcut the presenter adds a close button to `navigationItem`.
///
/// A plain view controller that embeds the SwiftUI view rather than a
/// `UIHostingController` subclass: every `UIHostingController` hides the UIKit
/// bar (see its `NavigationBarDisplayable` conformance).
final class ServiceOverviewHostingController: UIViewController {
    private let viewModel = ServiceOverviewViewModel(service: .coinbase)

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .dw_secondaryBackground()

        viewModel.presentationContext = self
        viewModel.onSignedIn = { [weak self] in self?.showIntegration() }
        viewModel.onSignInFailed = { [weak self] _ in self?.leaveAfterFailedSignIn() }

        let hostingController = UIHostingController(rootView: ServiceOverviewView(viewModel: viewModel))
        hostingController.view.backgroundColor = .clear
        addChild(hostingController)
        view.addSubview(hostingController.view)
        hostingController.didMove(toParent: self)

        hostingController.view.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            hostingController.view.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            hostingController.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            hostingController.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            hostingController.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
    }

    override func viewWillAppear(_ animated: Bool) {
        navigationItem.largeTitleDisplayMode = .never
        super.viewWillAppear(animated)
    }

    // MARK: Private

    /// Replaces this screen with the integration screen, so Back never returns
    /// to "Link your Coinbase account". As the root (home shortcut) the
    /// integration screen becomes the root and keeps the close button.
    private func showIntegration() {
        guard let nc = navigationController else { return }
        let vc = IntegrationViewController.controller(model: CoinbaseEntryPointModel())
        if navigationItem.rightBarButtonItem != nil {
            vc.navigationItem.rightBarButtonItem = UIBarButtonItem(systemItem: .close, primaryAction: UIAction { [weak vc] _ in
                vc?.navigationController?.dismiss(animated: true)
            })
        }
        let stack = nc.viewControllers.filter { $0 !== self } + [vc]
        nc.setViewControllers(stack, animated: true)
    }

    /// The browser was closed or sign-in failed. Pushed (Buy & Sell): go back.
    /// As the root (home shortcut): stay.
    private func leaveAfterFailedSignIn() {
        if let nc = navigationController, nc.viewControllers.first !== self {
            nc.popViewController(animated: true)
        }
    }
}

// MARK: ASWebAuthenticationPresentationContextProviding

extension ServiceOverviewHostingController: ASWebAuthenticationPresentationContextProviding {
    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        view.window ?? ASPresentationAnchor()
    }
}
