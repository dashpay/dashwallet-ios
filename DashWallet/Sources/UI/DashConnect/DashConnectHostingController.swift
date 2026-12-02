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
    /// Held until `viewDidAppear`: the approval sheet is presented from the
    /// screen, which cannot present while it is still being pushed.
    private var pendingURI: String?
    /// Whether `pendingURI` was read off a QR code rather than opened as a
    /// link. A scanned code goes in as a scan, the way the screen's own
    /// scanner hands one over.
    private var pendingURIWasScanned = false
    /// Set while a link closes what covers the screen: the dismiss's
    /// completion delivers the request then, not `viewDidAppear`, which can
    /// run first and whose answer the completion's cleanup would wipe.
    private var closingCover = false

    /// `dashPayModel` tells whether the wallet has a username and starts
    /// creating one; without it the page does not ask. `viewModel` is for
    /// tests.
    init(
        navigationController: UINavigationController,
        uri: String? = nil,
        scanned: Bool = false,
        dashPayModel: DWDashPayProtocol? = nil,
        viewModel: ConnectionsViewModel? = nil
    ) {
        let viewModel = viewModel ?? ConnectionsViewModel(
            usernameState: { dashPayModel == nil ? .present : Self.activeIdentityUsernameState() },
            rereadUsername: { if dashPayModel != nil { Self.rereadActiveIdentityNames() } },
            walletScope: {
                ConnectionsViewModel.WalletScope(
                    network: ConnectionsViewModel.WalletScope.activeChain,
                    walletId: WalletEnvironment.activeWalletIdHex as String?)
            })
        // Sheets and alerts wait for `viewDidAppear`: UIKit cannot present
        // over a screen still being pushed.
        viewModel.isPresentationReady = false
        self.viewModel = viewModel
        pendingURI = uri
        pendingURIWasScanned = scanned

        super.init(rootView: ConnectionsScreen(
            vc: navigationController,
            viewModel: viewModel,
            onCreateUsername: Self.createUsername(on: navigationController, dashPayModel: dashPayModel),
            onTopUpIdentity: Self.topUp(over: navigationController)))

        // With a username known the request starts resolving during the push;
        // otherwise `viewDidAppear` takes it, where the view model holds a
        // login until the names are read.
        if uri != nil, !viewModel.needsUsername, !viewModel.usernameUnknown {
            consumePendingURI()
        }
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
        let recoveryPending = SwiftDashSDKHost.shared.wallet.flatMap { wallet in
            SwiftDashSDKHost.shared.runningNetwork.map {
                !DWSameSeedIdentityRecoveryCoordinator.shared.isSettled(walletId: wallet.walletId, network: $0)
            }
        } ?? true
        return usernameState(
            isLoading: identity.isLoading, recoveryPending: recoveryPending, hasIdentity: identity.hasIdentity,
            namesAreLoaded: identity.namesAreLoaded, hasUsernames: !identity.usernames.isEmpty)
        #else
        return .present
        #endif
    }

    @MainActor
    /// A held login's retry. Without an identity row the identity itself is
    /// not known yet: identity recovery runs again if its last run on this
    /// runtime ended without an answer. With one, the names are read again.
    private static func rereadActiveIdentityNames() {
        #if DASHPAY
        let identityInfo = DWCurrentUserIdentityInfo.shared
        if identityInfo.refreshedSnapshot().identityId == nil {
            PlatformAddressSyncCoordinator.shared.retryIdentityRecovery()
        } else {
            identityInfo.syncFromNetwork()
        }
        #endif
    }

    /// No identity counts as missing only once the snapshot is read and
    /// identity recovery has settled: while either is pending (the SDK not
    /// started yet on a cold start from a link; a restored wallet whose
    /// identity row is not recovered yet) the identity is not known to be
    /// absent, so the state is unknown.
    nonisolated static func usernameState(
        isLoading: Bool, recoveryPending: Bool, hasIdentity: Bool, namesAreLoaded: Bool, hasUsernames: Bool
    ) -> ConnectionsViewModel.UsernameState {
        guard hasIdentity else { return isLoading || recoveryPending ? .unknown : .missing }
        guard namesAreLoaded else { return .unknown }
        return hasUsernames ? .present : .missing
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
        guard !closingCover else { return }
        consumePendingURI()
    }

    /// Opens a DashConnect request (a link, or with `scanned` a code the Home
    /// scanner read) on the Connections screen of the More tab:
    /// the one on top of `menuNav`, or a new one (`makeScreen`) pushed there.
    ///
    /// Only a new screen clears what `tabBar` presents. The open screen
    /// decides that itself (`handle(uri:)`): dismissing from here closed its
    /// approval sheet, which declined the request on it without a word, and
    /// the newcomer was refused onto the closed sheet (#1517).
    static func route(
        _ uri: String,
        scanned: Bool,
        tabBar: UITabBarController,
        menuNav: UINavigationController,
        moreTabIndex: Int?,
        makeScreen: () -> DashConnectHostingController
    ) {
        // The scheme only: a string with no `:` would be the payload itself.
        let scheme = uri.contains(":") ? String(uri.prefix { $0 != ":" }) : "unknown"
        let source = scanned ? "scan" : "link"

        if let connections = menuNav.topViewController as? DashConnectHostingController {
            DWLogger.log("🔗 DASHCONNECT :: \(source) (\(scheme)) to the open Connections screen")
            UIView.performWithoutAnimation {
                if let moreTabIndex {
                    tabBar.selectedIndex = moreTabIndex
                }
                tabBar.view.layoutIfNeeded()
            }
            connections.handle(uri: uri, scanned: scanned)
            return
        }

        DWLogger.log("🔗 DASHCONNECT :: \(source) (\(scheme)) opens Connections")
        tabBar.dismiss(animated: false, completion: nil)
        if scanned {
            if let moreTabIndex {
                tabBar.selectedIndex = moreTabIndex
            }
            menuNav.pushViewController(makeScreen(), animated: true)
            return
        }
        // A link opens the screen at once: no push animation and no tab
        // cross-fade, so its request shows as soon as it resolves.
        UIView.performWithoutAnimation {
            menuNav.pushViewController(makeScreen(), animated: false)
            if let moreTabIndex {
                tabBar.selectedIndex = moreTabIndex
            }
            tabBar.view.layoutIfNeeded()
        }
    }

    /// Handles a request that arrived for a screen that is already on the
    /// stack: a link, or with `scanned` a code another screen's scanner read.
    ///
    /// A sheet of the screen's own stays up and answers the link: closed
    /// from UIKit, it goes the way a swipe-down takes it, declining the
    /// request on it without a word (`ConnectionsViewModel.showsOwnSheet`).
    /// Anything else
    /// over the screen (the scanner, another flow's screen, an alert) is
    /// closed first, so the request can show. That comes before the window
    /// check: a full-screen flow takes the screen out of the window, and the
    /// request would wait until the user closed that flow.
    func handle(uri: String, scanned: Bool = false) {
        pendingURI = uri
        pendingURIWasScanned = scanned

        guard isViewLoaded else { return }

        // What covers the screen is presented over the tab bar.
        let presenter: UIViewController = tabBarController ?? self
        if viewModel.showsOwnSheet || presenter.presentedViewController == nil {
            consumePendingURIIfOnScreen()
            return
        }

        closingCover = true
        presenter.dismiss(animated: false) { [weak self] in
            guard let self else { return }
            closingCover = false
            // The page's alert, if that was it, is gone now; cleared before
            // the request is taken, so its answer stays.
            viewModel.message = nil
            consumePendingURIIfOnScreen()
        }
    }

    /// The approval sheet cannot be presented off screen; `viewDidAppear`
    /// takes the request then.
    private func consumePendingURIIfOnScreen() {
        guard view.window != nil else { return }
        consumePendingURI()
    }

    private func consumePendingURI() {
        guard let uri = pendingURI else { return }
        pendingURI = nil
        if pendingURIWasScanned {
            viewModel.onQRScanned(uri)
        } else {
            viewModel.onURIReceived(uri)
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
            pendingURI = nil
            viewModel.cancelPendingResolution()
        }
    }
}
