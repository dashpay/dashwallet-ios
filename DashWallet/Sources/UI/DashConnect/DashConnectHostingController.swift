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
    /// Set while a link closes what covers the screen: the dismiss's
    /// completion delivers the request then, not `viewDidAppear`, which can
    /// run first and whose answer the completion's cleanup would wipe.
    private var closingCover = false
    /// The newest request that came while a cover was closing.
    private var requestAfterCover: (uri: String, scanned: Bool)?

    /// `dashPayModel` tells whether the wallet has a username and starts
    /// creating one; without it the page does not ask.
    convenience init(
        navigationController: UINavigationController,
        uri: String? = nil,
        scanned: Bool = false,
        dashPayModel: DWDashPayProtocol? = nil
    ) {
        let viewModel = ConnectionsViewModel(
            usernameState: { dashPayModel == nil ? .present : Self.activeIdentityUsernameState() },
            rereadUsername: { dashPayModel != nil && Self.rereadActiveIdentityNames() },
            walletScope: {
                ConnectionsViewModel.WalletScope(
                    network: ConnectionsViewModel.WalletScope.activeChain,
                    walletId: WalletEnvironment.activeWalletIdHex as String?)
            })
        self.init(
            navigationController: navigationController,
            viewModel: viewModel,
            uri: uri,
            scanned: scanned,
            onCreateUsername: Self.createUsername(on: navigationController, dashPayModel: dashPayModel),
            onTopUpIdentity: Self.topUp(over: navigationController))
    }

    /// `viewModel` and the two actions are injectable for tests.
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
    /// False when no recovery run could be queued and no read started.
    private static func rereadActiveIdentityNames() -> Bool {
        #if DASHPAY
        let identityInfo = DWCurrentUserIdentityInfo.shared
        if identityInfo.refreshedSnapshot().identityId == nil {
            return PlatformAddressSyncCoordinator.shared.retryIdentityRecovery()
        }
        return identityInfo.syncFromNetwork()
        #else
        return false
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
        // A link closing what covered the screen delivers its request from
        // the dismiss's completion.
        guard !closingCover, let pending = deferredInitialRequest else { return }
        deferredInitialRequest = nil
        viewModel.refreshUsername()
        handle(uri: pending.uri, scanned: pending.scanned)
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
            if viewModel.leavesARefusalUnsaid() { DashConnectInbox.shared.noteMissedOne() }
        }
    }

    /// What kind of code `uri` is, for a log line: one of a few fixed
    /// labels, so nothing the code carries reaches the log.
    nonisolated static func logLabel(of uri: String) -> String {
        if DashConnectUri.isConnectUri(uri) { return "dashpay://connect" }
        if DashConnectUri.isSignUri(uri) { return "dashpay://sign" }
        if DashConnectUri.isLegacyUri(uri) { return "dash-key/dash-st" }
        return "other"
    }

    /// Opens a DashConnect request (a link, or with `scanned` a code the Home
    /// scanner read) on the Connections screen of the More tab:
    /// the one on top of `menuNav`, or a new one (`makeScreen`) pushed there.
    /// A link opens the screen without animation, so its request is read
    /// while the screen appears; a scan keeps the push animation.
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
        // A fixed label from the classifiers, never text of the code itself.
        let scheme = Self.logLabel(of: uri)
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
        let screen = makeScreen()
        if scanned {
            if let moreTabIndex {
                tabBar.selectedIndex = moreTabIndex
            }
            menuNav.pushViewController(screen, animated: true)
        } else {
            UIView.performWithoutAnimation {
                menuNav.pushViewController(screen, animated: false)
                if let moreTabIndex {
                    tabBar.selectedIndex = moreTabIndex
                }
                tabBar.view.layoutIfNeeded()
            }
        }
    }

    /// Refuses another request while this page has one: on its sheet, or on the
    /// one that comes up once the request is read, for which the page comes
    /// forward (`showsPage`). False when the page has none.
    func refusesAnotherRequest(showsPage: () -> Void) -> Bool {
        let isWaiting = deferredInitialRequest != nil || requestAfterCover != nil
        guard viewModel.refusesAnotherRequest(whileOneWaits: isWaiting) else { return false }
        // While another tab or a full-screen flow has the window, a sheet of
        // this page is not up either, whatever the view model holds.
        let isOnScreen = viewIfLoaded?.window != nil
        if !isOnScreen || !viewModel.showsOwnSheet, !closingCover {
            showsPage()
            // Not an alert of the page's own, which the user has not read yet.
            if viewModel.message == nil, let cover = tabBarController?.presentedViewController, !cover.isBeingDismissed {
                tabBarController?.dismiss(animated: false)
            }
        }
        return true
    }

    /// Handles a request: a link, or with `scanned` a code another screen's
    /// scanner read. Network resolution begins at once, even while the screen
    /// is still being pushed; sheets wait for `viewDidAppear`. Before the
    /// screen first appears, a request waits for it while the identity or its
    /// username may still be loading.
    ///
    /// A sheet of the screen's own stays up and answers the link: closed
    /// from UIKit, it goes the way a swipe-down takes it, declining the
    /// request on it without a word (`ConnectionsViewModel.showsOwnSheet`).
    /// Anything else over the screen (the scanner, another flow's screen, an
    /// alert) is closed first, so the request can show; a full-screen flow
    /// takes the screen out of the window, and the request would otherwise
    /// wait until the user closed that flow.
    func handle(uri: String, scanned: Bool = false) {
        // A link that came while a cover is closing replaces the one waiting
        // for it: the newest is taken.
        if closingCover {
            requestAfterCover = (uri, scanned)
            return
        }

        // What covers the screen is presented over the tab bar.
        let presenter: UIViewController = tabBarController ?? self
        guard isViewLoaded, !viewModel.showsOwnSheet, presenter.presentedViewController != nil else {
            take(uri: uri, scanned: scanned)
            return
        }

        closingCover = true
        requestAfterCover = (uri, scanned)
        presenter.dismiss(animated: false) { [weak self] in
            guard let self else { return }
            closingCover = false
            // The page's alert, if that was it, is gone now; cleared before
            // the request is taken, so its answer stays.
            viewModel.message = nil
            guard let request = requestAfterCover else { return }
            requestAfterCover = nil
            take(uri: request.uri, scanned: request.scanned)
        }
    }

    /// Delivers the request, or before the screen first appears holds it
    /// while the identity or its username may still be loading.
    private func take(uri: String, scanned: Bool) {
        if shouldDeferUntilAppearance {
            deferredInitialRequest = (uri, scanned)
            return
        }
        deferredInitialRequest = nil
        deliver(uri: uri, scanned: scanned)
    }

    private func deliver(uri: String, scanned: Bool) {
        if scanned {
            viewModel.onQRScanned(uri)
        } else {
            viewModel.onURIReceived(uri)
        }
    }
}
