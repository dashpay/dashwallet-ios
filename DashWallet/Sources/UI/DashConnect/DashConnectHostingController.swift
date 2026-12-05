//
//  DashConnectHostingController.swift
//  DashWallet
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

/// Hosts `ConnectionsScreen` and keeps a handle on its view model, so a
/// DashConnect request that arrives while the screen is already on the stack
/// is routed into it instead of pushing a second copy.
final class DashConnectHostingController: UIHostingController<ConnectionsScreen> {
    private let viewModel: ConnectionsViewModel
    /// Initial URI deferred until `viewDidAppear` when the active identity's
    /// usernames are still loading during `init`, so a name read that completes
    /// during the push does not drop a valid sign-in.
    private var deferredInitialRequest: (uri: String, scanned: Bool)?

    /// `dashPayModel` tells whether the wallet has a username and starts
    /// creating one; without it the page does not ask.
    convenience init(
        navigationController: UINavigationController,
        uri: String? = nil,
        scanned: Bool = false,
        dashPayModel: DWDashPayProtocol? = nil
    ) {
        let viewModel = ConnectionsViewModel(
            usernameState: { dashPayModel == nil ? .present : Self.activeIdentityUsernameState() })
        self.init(
            navigationController: navigationController,
            viewModel: viewModel,
            uri: uri,
            scanned: scanned,
            onCreateUsername: Self.createUsername(on: navigationController, dashPayModel: dashPayModel),
            onTopUpIdentity: Self.topUp(over: navigationController))
    }

    init(
        navigationController: UINavigationController,
        viewModel: ConnectionsViewModel,
        uri: String? = nil,
        scanned: Bool = false,
        onCreateUsername: (() -> Void)? = nil,
        onTopUpIdentity: (() -> Void)? = nil
    ) {
        // Gate modal presentation until `viewDidAppear` so UIKit never tries
        // to present a sheet mid-push, while starting URI resolution at once.
        viewModel.isPresentationReady = false
        self.viewModel = viewModel

        super.init(rootView: ConnectionsScreen(
            vc: navigationController,
            viewModel: viewModel,
            onCreateUsername: onCreateUsername,
            onTopUpIdentity: onTopUpIdentity))

        if let uri {
            handle(uri: uri, scanned: scanned)
        }
    }

    private var shouldDeferUntilAppearance: Bool {
        !viewModel.isPresentationReady && (viewModel.needsUsername || viewModel.usernameUnknown)
    }

    /// Whether the active identity owns a username. `registrationCompleted`
    /// is not asked: it is one flag for every wallet on the network, so
    /// another wallet's name would count. Until the identity's names are
    /// read the answer is unknown: no login is approved, and the user is
    /// not asked to create a name they may have.
    @MainActor
    private static func activeIdentityUsernameState() -> ConnectionsViewModel.UsernameState {
        #if DASHPAY
        let identity = DWCurrentUserIdentityInfo.shared.refreshedSnapshot()
        guard identity.hasIdentity else { return .missing }
        guard identity.namesAreLoaded else { return .unknown }
        return identity.usernames.isEmpty ? .missing : .present
        #else
        return .present
        #endif
    }

    private static func createUsername(
        on navigationController: UINavigationController,
        dashPayModel: DWDashPayProtocol?
    ) -> (() -> Void)? {
        #if DASHPAY
        guard let dashPayModel else { return nil }
        return { [weak navigationController] in
            guard let navigationController else { return }
            MainMenuScreen.pushCreateUsernameForm(on: navigationController, dashPayModel: dashPayModel)
        }
        #else
        return nil
        #endif
    }

    /// The identity top-up, over the approve sheet. The refused request is
    /// not approved again; the app gives a new code once the balance is
    /// there. `nil` in a build without DashPay, which has no top-up.
    private static func topUp(over navigationController: UINavigationController) -> (() -> Void)? {
        #if DASHPAY
        return { [weak navigationController] in
            guard let navigationController else { return }
            var presenter: UIViewController = navigationController
            while let presented = presenter.presentedViewController { presenter = presented }
            presenter.present(IdentityCreditGate.makeTopUpController(), animated: true)
        }
        #else
        return nil
        #endif
    }

    @MainActor dynamic required init?(coder aDecoder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        viewModel.isPresentationReady = true
        if let pending = deferredInitialRequest {
            deferredInitialRequest = nil
            viewModel.refreshUsername()
            handle(uri: pending.uri, scanned: pending.scanned)
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        if isMovingFromParent || isBeingDismissed {
            viewModel.isPresentationReady = false
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isMovingFromParent || isBeingDismissed {
            deferredInitialRequest = nil
            viewModel.cancelPendingResolution()
        }
    }

    /// Handles a request immediately when the wallet already has a known
    /// username; defers pre-appearance requests while the identity or username
    /// may still be loading so `viewDidAppear` can recheck once visible.
    func handle(uri: String, scanned: Bool = false) {
        if shouldDeferUntilAppearance {
            deferredInitialRequest = (uri, scanned)
            return
        }
        deferredInitialRequest = nil
        if scanned {
            viewModel.onQRScanned(uri)
        } else {
            viewModel.onURIReceived(uri)
        }
    }
}
