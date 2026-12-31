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

import SwiftUI
import UIKit
import Combine

// MARK: - MainTabbarTabs

private enum MainTabbarTabs: Int, CaseIterable {
    case home
    case contacts
    case payment
    case explore
    case more
}

extension MainTabbarTabs {
    var accessibilityLabel: String {
        switch self {
        case .home:
            return String(localized: "Dash Wallet", comment: "Main tab bar: VoiceOver label of the Home tab. Dash Wallet is the app's name.")
        case .contacts:
            return String(localized: "Contacts", comment: "Main tab bar label and the Contacts screen title: the user's DashPay contacts, a noun. Keep it short: a tab bar label.")
        case .payment:
            return String(localized: "Payments", comment: "Main tab bar: title of the Payments tab, where the user sends and receives Dash. Keep it short: a tab bar label.")
        case .explore:
            return String(localized: "Explore", comment: "Main tab bar: tab that opens the Explore section (merchants, ATMs, usernames). Keep it short.")
        case .more:
            return String(localized: "More", comment: "Main tab bar: label of the tab that opens the menu with settings and other features. Keep it short: a tab label.")
        }
    }

    var accessibilityIdentifier: String {
        switch self {
        case .home:
            return "tabbar_home_button"
        case .contacts:
            return "tabbar_contacts_button"
        case .payment:
            return "tabbar_payments_button"
        case .explore:
            return "tabbar_explore_button"
        case .more:
            return "tabbar_menu_button"
        }
    }

    var icon: UIImage {
        let name: String

        switch self {
        case .home:
            name = "tabbar_home_icon"
        case .contacts:
            name = "tabbar_contacts_icon"
        case .payment:
            name = "tabbar_pay_button"
        case .explore:
            name = "tabbar_discover_icon"
        case .more:
            name = "tabbar_other_icon"
        }

        return UIImage(named: name)!.withRenderingMode(.alwaysOriginal)
    }

    var selectedIcon: UIImage {
        let name: String

        switch self {
        case .home:
            name = "tabbar_home_selected"
        case .contacts:
            name = "tabbar_contacts_selected"
        case .payment:
            name = "tabbar_pay_button"
        case .explore:
            name = "tabbar_discover_selected"
        case .more:
            name = "tabbar_other_selected"
        }

        return UIImage(named: name)!.withRenderingMode(.alwaysOriginal)
    }

    func tabBarItem(image: UIImage? = nil, selectedImage: UIImage? = nil) -> UITabBarItem {
        let item = UITabBarItem(
            title: nil,
            image: image ?? icon,
            selectedImage: selectedImage ?? selectedIcon)
        item.imageInsets = UIEdgeInsets(top: 6, left: 0, bottom: -6, right: 0)
        item.accessibilityLabel = accessibilityLabel
        item.accessibilityIdentifier = accessibilityIdentifier
        return item
    }
}

// MARK: - MainTabbarController

let kStaleRatesDuration: TimeInterval = 30 * 60 // 30 minutes

@objc
class MainTabbarController: UITabBarController {
    private var cancellableBag = Set<AnyCancellable>()
    private var ratesFetchErrorShown = false
    private var ratesVolatileWarningShown = false
    private var paymentIsOpened = false
    /// Clears the modals for an entry that replaces the screen (`clearModals(then:)`).
    private lazy var modalClearer = ModalClearer(self)

    weak var homeController: HomeViewController?
    /// Root of the payments tab. Held so shortcut entry points can put it on
    /// the right sub-tab before selecting it. Rebuilt by
    /// `configureControllers()`, which also refreshes `paymentsTabIndex` —
    /// the DashPay layout inserts tabs before this one.
    private weak var paymentsTabRootController: PaymentsTabRootController?
    private var paymentsTabIndex: Int?
    #if DASHPAY
    /// Nil until an identity exists — the Contacts tab is only built then, and
    /// its position moves with the rest of the DashPay layout.
    private var contactsTabIndex: Int?
    #endif
    weak var menuNavigationController: MainMenuViewController?
    /// Position of the More tab. Always built, but the DashPay layout inserts
    /// tabs before it, so `MainTabbarTabs.more.rawValue` is wrong in the core
    /// layout. Refreshed by `configureControllers()` with the rest.
    private var moreTabIndex: Int?

    #if DASHPAY
    private var pendingDashPayTabReconfiguration = false
    #endif

    // TODO: Refactor this and send notification about wiped wallet instead of chaining the delegate
    @objc
    weak var wipeDelegate: DWWipeDelegate?

    @objc
    var isDemoMode = false

    @objc
    weak var demoDelegate: DWDemoDelegate?

    // TODO: Move it out from here and initialize the model inside home view controller
    @objc
    var homeModel: DWHomeProtocol!

    #if DASHPAY
    /// Gate for the DashPay tabs (Contacts, Explore). Reads the
    /// SwiftDashSDK identity helper (Row #17) — true when a
    /// `PersistentIdentity` row exists for the current wallet. The
    /// previous gate read DashSync's `defaultBlockchainIdentity`,
    /// which is nil for SDK-registered identities (no Core-chain
    /// footprint for Platform-Payment-funded registrations), hiding
    /// the tabs from exactly the users the SDK flows serve.
    @MainActor
    /// DashPay's tabs need a username, not just an identity.
    ///
    /// A contested request registers the identity immediately but the name
    /// belongs to nobody until the vote resolves, so unlocking on the identity
    /// alone handed the user Contacts and a profile under a name they might
    /// never get — and that nobody could find them by meanwhile.
    /// `usernames` already excludes every in-flight contested label
    /// (`DWCurrentUserIdentityInfo`, Row #18 filter), so this reads true the
    /// moment a name is actually theirs: an instant companion registered
    /// alongside the request, or the contested name once won.
    private var hasDashPayIdentity: Bool {
        let identity = DWCurrentUserIdentityInfo.shared.refreshedSnapshot()
        guard identity.hasIdentity else { return false }

        // `usernames` is empty both for an identity that owns no name and for
        // one whose names have not been read yet, and the two must not be
        // answered the same way.
        //
        // Loaded: the list decides. Not loaded yet: keep a layout that is
        // already standing — taking Contacts away from a wallet that has had a
        // username for months, on every cold launch and for the whole session
        // when the name query fails, is the worse answer — but do not build one
        // on an unresolved name, or a contested request with nothing of its own
        // would be handed DashPay for a name it may never win, with no later
        // pass to take it back.
        if identity.namesAreLoaded { return !identity.usernames.isEmpty }
        return hasDashPayTabLayout
    }

    /// The five-tab DashPay layout is the one currently installed.
    private var hasDashPayTabLayout: Bool {
        viewControllers?.count == MainTabbarTabs.allCases.count
    }
    #endif

    #if DASHPAY
    /// The wallet the tabs were built for; nil walletId while none was open
    /// (a cold start before the runtime binds one).
    private var tabsBuiltForWallet: (network: String, walletId: String?) = ("", nil)
    /// Core's opening count when the tabs were built with no wallet open in
    /// Core; nil when one was open. The next opening is no switch.
    private var coreOpeningsWhenTabsWereBuilt: Int?
    /// An active-wallet change waited (a wipe, a username flow): its rebuild
    /// is a full one whenever it runs.
    private var pendingActiveWalletRebuild = false
    #endif

    @objc
    init(homeModel: DWHomeProtocol) {
        super.init(nibName: nil, bundle: nil)

        self.homeModel = homeModel
        configureControllers()
        
        #if DASHPAY
        tabsBuiltForWallet = Self.activeWallet()
        coreOpeningsWhenTabsWereBuilt = Self.coreOpeningsIfNoWalletIsOpen()
        NotificationCenter.default.publisher(for: .DWDashPayRegistrationStatusUpdated)
            .sink { [weak self] _ in
                self?.reconfigureDashPayTabsIfNeeded()
            }
            .store(in: &cancellableBag)

        // A runtime wallet switch may cross the identity boundary in EITHER
        // direction: the registration-status observer above only ADDS tabs
        // (`reconfigureDashPayTabsIfNeeded` early-returns when no identity), so
        // switching to a wallet without an identity needs a rebuild that also
        // REMOVES them. `reconfigureDashPayTabsForActiveWalletChange` rebuilds
        // unconditionally.
        NotificationCenter.default.publisher(for: SwiftDashSDKWalletState.activeWalletDidChangeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] note in
                self?.reconfigureDashPayTabsForActiveWalletChange(
                    afterCoreOpening: note.userInfo?[SwiftDashSDKWalletRuntime.coreOpeningKey] as? Int)
            }
            .store(in: &cancellableBag)

        // Remove destination-inappropriate tabs immediately when the selected
        // network flips. `DWCurrentUserIdentityInfo` deliberately reports no
        // identity until the destination SDK runtime is bound; the post-ready
        // active-wallet notification above rebuilds again with final state.
        NotificationCenter.default.publisher(for: NSNotification.Name.DWCurrentNetworkDidChange)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.reconfigureDashPayTabsForActiveWalletChange()
            }
            .store(in: &cancellableBag)
        #endif
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    // MARK: Life Cycle

    override func viewDidLoad() {
        super.viewDidLoad()

        delegate = self
        tabBar.barTintColor = .dw_background()
        setupRatesErrorHandling()
        #if DASHPAY
        DWIdentityKeyMaintenance.shared.start()
        #endif
    }
}

// MARK: - Private
extension MainTabbarController {
    /// The More tab's navigation: `previous` with `menu` as its new root and
    /// every screen pushed over the old one kept, or a new one.
    static func moreNavigation(
        menu: UIViewController, keepingStackOf previous: BaseNavigationController?
    ) -> BaseNavigationController {
        guard let previous else { return BaseNavigationController(rootViewController: menu) }
        previous.setViewControllers([menu] + previous.viewControllers.dropFirst(), animated: false)
        return previous
    }

    /// With `previousMore`, the More tab keeps that navigation controller and
    /// the screens pushed on it; only its menu is built anew.
    private func configureControllers(keepingMoreStackOf previousMore: BaseNavigationController? = nil) {
        var viewControllers: [UIViewController] = []
        // The bar is hidden by children — the payments landing does it while it
        // is up — and hiding outlives the child that asked for it. A rebuild
        // replaces `viewControllers` outright, which can take that child out of
        // the hierarchy without a `viewWillDisappear` to undo it, leaving a
        // wallet with no tab bar at all. Whoever wants it hidden after this
        // will say so again on their next appearance.
        setTabBarHidden(false, animated: false)
        #if DASHPAY
        // Cleared before the rebuild, not after: this pass may be the one that
        // drops the Contacts tab (a wallet switch away from an identity), and a
        // surviving index would then point at whatever took its place.
        contactsTabIndex = nil
        #endif

        // Home
        var item = MainTabbarTabs.home.tabBarItem()

        let homeVC = HomeViewController()
        homeVC.delegate = self
        homeVC.model = homeModel
        homeVC.viewModel = homeModel is DWHomeModelStub ? HomeViewModel(transactionSource: StubTransactionSource()) : HomeViewModel.shared
        homeController = homeVC

        var nvc = BaseNavigationController(rootViewController: homeVC)
        nvc.tabBarItem = item
        viewControllers.append(nvc)
        
        #if DASHPAY
        let identityAvailable = hasDashPayIdentity

        if identityAvailable {
            // Contacts — SwiftUI screen backed by SwiftDashSDKContactsService
            // (Row #18); replaces the DashSync-era DWRootContactsViewController.
            item = MainTabbarTabs.contacts.tabBarItem()

            let contactsVC = UIHostingController(rootView: ContactsScreen())
            contactsVC.tabBarItem = item
            contactsTabIndex = viewControllers.count
            viewControllers.append(contactsVC)
        }
        #endif

        // Payment. A real tab, not a modal: the landing is where the send /
        // receive / transfer flows start. The landing hides the tab bar while
        // it is up, and `BaseNavigationController` hides it on every screen
        // pushed above the landing.
        let paymentImage = Self.makePaymentTabImage()
        item = MainTabbarTabs.payment.tabBarItem(image: paymentImage, selectedImage: paymentImage)

        let paymentsRoot = PaymentsTabRootController()
        paymentsTabRootController = paymentsRoot
        let paymentVC = BaseNavigationController(rootViewController: paymentsRoot)
        paymentVC.isNavigationBarHidden = true
        paymentVC.tabBarItem = item
        paymentsTabIndex = viewControllers.count
        viewControllers.append(paymentVC)
        
        #if DASHPAY
        if identityAvailable {
            // Explore
            item = MainTabbarTabs.explore.tabBarItem()
            
            nvc = BaseNavigationController(rootViewController: EmptyController())
            let exploreScreen = ExploreMenuScreen(
                vc: nvc,
                showBackButton: false,
                onShowSendPayment: { [weak self] in self?.showPaymentsController(withActivePage: PaymentsViewControllerState.pay) },
                onShowReceivePayment: { [weak self] in self?.showPaymentsController(withActivePage: PaymentsViewControllerState.receive) },
                onShowGiftCard: { [weak self] txId in
                    self?.selectedIndex = MainTabbarTabs.home.rawValue
                    self?.homeController?.showGiftCardDetails(txId: txId)
                }
            )
            nvc.viewControllers = [UIHostingController(rootView: exploreScreen)]
            nvc.tabBarItem = item
            viewControllers.append(nvc)
        }
        #endif

        // More
        item = MainTabbarTabs.more.tabBarItem()
        
        let menuVC: MainMenuViewController
        #if DASHPAY
        menuVC = MainMenuViewController(dashPayModel: homeModel.dashPayModel, receiveModel: homeModel.receiveModel, dashPayReady: homeModel, userProfileModel: homeModel.dashPayModel.userProfile)
        #else
        menuVC = MainMenuViewController()
        #endif
        
        menuVC.delegate = self
        menuNavigationController = menuVC

        nvc = Self.moreNavigation(menu: menuVC, keepingStackOf: previousMore)
        nvc.tabBarItem = item
        moreTabIndex = viewControllers.count
        viewControllers.append(nvc)

        #if !DASHPAY
        let identityAvailable = false
        #endif
        DWLogger.log(
            "TABBAR wallet-context: \(identityAvailable ? "dashpay" : "core") layout, \(viewControllers.count) items")
        self.viewControllers = viewControllers
    }

    #if DASHPAY
    private func reconfigureDashPayTabsIfNeeded() {
        // An active-wallet change that waited rebuilds every tab, whatever
        // the identity: adding tabs would keep screens it must not.
        if pendingActiveWalletRebuild {
            reconfigureDashPayTabsForActiveWalletChange()
            return
        }
        guard hasDashPayIdentity else { return }
        // The canonical registration notification can be emitted by multiple
        // reconciliation paths. Once the five-tab DashPay layout is already
        // installed, rebuilding it again would shift the selected index by
        // another +2 and can select a non-existent controller.
        guard viewControllers?.count != MainTabbarTabs.allCases.count else { return }

        if containsCreateUsernameController(in: self) {
            pendingDashPayTabReconfiguration = true
            return
        }

        reconfigureDashPayTabsPreservingSelection()
    }

    /// Rebuild the tab set for a runtime active-wallet switch. Unlike
    /// `reconfigureDashPayTabsIfNeeded` (which only adds tabs when an identity
    /// exists), this rebuilds unconditionally so the DashPay tabs are removed
    /// when the newly-active wallet has no identity. Selection resets to Home
    /// because the previously-selected tab index may not exist under the new
    /// wallet's tab set (the +2 shift `reconfigureDashPayTabsPreservingSelection`
    /// applies assumes tabs were added, which doesn't hold on removal).
    ///
    /// `afterCoreOpening`: the number of the Core opening the change was
    /// published after. Core's first opening after tabs built with no wallet
    /// open in Core, on their chain (a launch, or a first launch that keeps
    /// the wallets) keeps the More tab's screens, so a DashConnect page holding
    /// a login for that wallet stays. Any other change rebuilds every tab,
    /// as does a change that had to wait.
    private func reconfigureDashPayTabsForActiveWalletChange(afterCoreOpening opening: Int? = nil) {
        // A successful full wipe posts the wallet-removed change while the
        // recover/reset flow that initiated it is still awaiting the wiper's
        // barrier inside this tab stack. Rebuilding here would deallocate
        // that flow — its completion clears the overlay and transitions to
        // onboarding — stranding the app in a walletless main UI. Defer
        // rather than drop: a successful wipe replaces this stack with
        // onboarding anyway, but a FAILED wipe stays in the main UI and
        // still needs the reconfiguration once the flow settles.
        if case .wiping = WalletLifecycleTransitionState.shared.phase {
            pendingDashPayTabReconfiguration = true
            pendingActiveWalletRebuild = true
            return
        }
        if containsCreateUsernameController(in: self) {
            pendingDashPayTabReconfiguration = true
            pendingActiveWalletRebuild = true
            return
        }
        let waited = pendingActiveWalletRebuild
        pendingActiveWalletRebuild = false
        let wallet = Self.activeWallet()
        let builtFor = tabsBuiltForWallet
        if !waited,
           Self.keepsTheMoreStack(
               builtFor: builtFor, coreOpeningsThen: coreOpeningsWhenTabsWereBuilt, opening: opening, now: wallet),
           let previousMore = viewControllers?.first(where: { $0 === menuNavigationController?.navigationController })
               as? BaseNavigationController {
            let moreWasSelected = selectedViewController === previousMore
            configureControllers(keepingMoreStackOf: previousMore)
            selectedIndex = moreWasSelected ? (viewControllers?.firstIndex { $0 === previousMore } ?? 0) : 0
        } else {
            configureControllers()
            selectedIndex = 0
        }
        tabsBuiltForWallet = wallet
        coreOpeningsWhenTabsWereBuilt = Self.coreOpeningsIfNoWalletIsOpen()
        view.setNeedsLayout()
        view.layoutIfNeeded()
    }

    private static func activeWallet() -> (network: String, walletId: String?) {
        (ConnectionsViewModel.WalletScope.activeChain, SwiftDashSDKHost.shared.wallet?.walletId.hexEncodedString())
    }

    /// Core's opening count while it has no wallet open, nil while it has
    /// one. The host may hold the wallet before Core opens it.
    private static func coreOpeningsIfNoWalletIsOpen() -> Int? {
        let runtime = SwiftDashSDKWalletRuntime.shared
        return runtime.hasOpenCore ? nil : runtime.coreOpenings
    }

    /// Whether a change from the wallet the tabs were built for to `now` is
    /// no switch: the same wallet on the same chain, or the first wallet to
    /// open on that chain. The rule a held DashConnect login goes on by.
    nonisolated static func isTheSameWallet(
        builtFor: (network: String, walletId: String?), now: (network: String, walletId: String?)
    ) -> Bool {
        ConnectionsViewModel.WalletScope(network: builtFor.network, walletId: builtFor.walletId)
            .admits(ConnectionsViewModel.WalletScope(network: now.network, walletId: now.walletId))
    }

    /// Whether a rebuild for `now` keeps the screens open on More: only when
    /// the tabs were built while Core had no wallet open (`coreOpeningsThen`
    /// its opening count then), the change came right after the next opening,
    /// and `now` is the first wallet on that chain (or the one the host
    /// already had). An opening Core made without a notification (a plain
    /// launch) uses that number up, so the next change rebuilds. The same
    /// wallet starting again, its rows changing or its local stores being
    /// reset rebuild every tab, as a switch does: a screen kept there would
    /// hold what it read before.
    nonisolated static func keepsTheMoreStack(
        builtFor: (network: String, walletId: String?), coreOpeningsThen: Int?, opening: Int?,
        now: (network: String, walletId: String?)
    ) -> Bool {
        guard let coreOpeningsThen, let opening, opening == coreOpeningsThen + 1 else { return false }
        return now.walletId != nil && isTheSameWallet(builtFor: builtFor, now: now)
    }

    /// The same wallet gains its DashPay tabs: a screen open on More (a
    /// DashConnect page holding a login until the names are read) stays.
    private func reconfigureDashPayTabsPreservingSelection() {
        let previousIndex = selectedIndex
        pendingDashPayTabReconfiguration = false
        let previousMore = viewControllers?.first { $0 === menuNavigationController?.navigationController } as? BaseNavigationController
        configureControllers(keepingMoreStackOf: previousMore)
        selectedIndex = previousIndex == 0 ? 0 : previousIndex + 2
        view.setNeedsLayout()
        view.layoutIfNeeded()
    }

    private func containsCreateUsernameController(in controller: UIViewController?) -> Bool {
        guard let controller else { return false }

        if controller is CreateUsernameViewController {
            return true
        }

        if let navigationController = controller as? UINavigationController,
           navigationController.viewControllers.contains(where: { $0 is CreateUsernameViewController }) {
            return true
        }

        if let tabBarController = controller as? UITabBarController,
           tabBarController.viewControllers?.contains(where: { containsCreateUsernameController(in: $0) }) == true {
            return true
        }

        if controller.children.contains(where: { containsCreateUsernameController(in: $0) }) {
            return true
        }

        return containsCreateUsernameController(in: controller.presentedViewController)
    }

    func applyPendingDashPayTabReconfiguration() {
        if containsCreateUsernameController(in: self) {
            return
        }

        // Deliberately NOT gated on `pendingDashPayTabReconfiguration`. That
        // flag is only raised once `reconfigureDashPayTabsIfNeeded` has already
        // seen an identity, but the canonical registration notification can be
        // posted before `DWCurrentUserIdentityInfo` observes the new
        // `PersistentIdentity` row — the `hasDashPayIdentity` guard then
        // returns first and the flag is never set. Gating here on a flag that
        // was never raised is what left the DashPay tabs missing until the
        // next launch. `reconfigureDashPayTabsIfNeeded` is idempotent (it
        // early-returns once the five-tab layout is installed), so calling it
        // unconditionally is safe.
        reconfigureDashPayTabsIfNeeded()
    }
    #endif

    private static func makePaymentTabImage() -> UIImage {
        let size: CGFloat = 47
        let rect = CGRect(x: 0, y: 0, width: size, height: size)

        let renderer = UIGraphicsImageRenderer(size: rect.size)
        let image = renderer.image { _ in
            UIColor.dw_dashBlue().setFill()
            UIBezierPath(ovalIn: rect).fill()

            if let icon = UIImage(named: "tabbar_pay_button") {
                let iconSize = CGSize(width: 22, height: 22)
                let iconOrigin = CGPoint(x: (size - iconSize.width) / 2, y: (size - iconSize.height) / 2)
                icon.draw(in: CGRect(origin: iconOrigin, size: iconSize))
            }
        }

        return image.withRenderingMode(.alwaysOriginal)
    }

    private func closePayments(completion: (() -> Void)? = nil) {
        guard let top = selectedViewController?.topController(),
              top != selectedViewController
        else {
            completion?()
            return
        }

        top.dismiss(animated: true) {
            completion?()
        }
    }
}

// MARK: - Public
extension MainTabbarController {
    /// Switch to the history. Used by flows that finish somewhere else and
    /// want the user to land where their transaction shows up.
    @objc
    public func showHome() {
        selectedIndex = MainTabbarTabs.home.rawValue
    }

    #if DASHPAY
    /// Switch to the contacts tab. Returns false when there is none — the tab
    /// exists only alongside a DashPay identity — so the caller can say so
    /// rather than appearing to do nothing.
    @discardableResult
    func showContacts() -> Bool {
        guard let contactsTabIndex else { return false }
        selectedIndex = contactsTabIndex
        return true
    }
    #endif

    /// Switch to the More tab, without disturbing what it is showing.
    ///
    /// Where a submitted username request is reported in one sentence, which
    /// is where the create flow leaves the user once the request is in.
    @discardableResult
    func showMore() -> Bool {
        guard let moreTabIndex else { return false }
        selectedIndex = moreTabIndex
        return true
    }

    /// Opens the Connections screen for a `dashpay://connect` link, or for a
    /// `dash-key:` or `dash-st:` one, which it refuses; and the sheet of a
    /// `dashpay://sign` one.
    @objc
    public func openDashConnect(_ uri: String) {
        openDashConnect(uri, scanned: false)
    }

    /// Opens a DashConnect request, a link or with `scanned` a code one of the
    /// app's scanners read: a `dashpay://sign` one on its own sheet, any other
    /// on the Connections screen.
    ///
    /// The More tab's index moves with the DashPay layout, so it comes from
    /// `moreTabIndex` rather than from the tab enum.
    func openDashConnect(_ uri: String, scanned: Bool) {
        guard let menuNav = menuNavigationController?.navigationController else {
            dismiss(animated: false, completion: nil)
            DWLogger.log("🔗 DASHCONNECT :: \(scanned ? "scan" : "link") dropped: no More tab")
            return
        }

        guard !DashConnectUri.isSignUri(uri) else {
            guard !refusesAnotherDashConnectRequest() else { return }
            AppSignHostingController.route(
                uri, carrier: scanned ? .scanned : .link, tabBar: self,
                makeScreen: { AppSignHostingController(viewModel: AppSignViewModel(platform: SwiftDashSDKAppSignPlatform())) })
            return
        }
        // The Connections page answers by itself while it has a request.
        if let sign = AppSignHostingController.open(on: self) {
            sign.refuseAnotherRequest()
            return
        }

        DashConnectHostingController.route(
            uri, scanned: scanned, tabBar: self, menuNav: menuNav, moreTabIndex: moreTabIndex,
            makeScreen: {
                DashConnectHostingController(
                    navigationController: menuNav, uri: uri, scanned: scanned,
                    dashPayModel: homeModel?.dashPayModel)
            })
    }

    /// Refuses a request while another one has the screen, on that one's sheet
    /// or as soon as it is read. False when none has it.
    func refusesAnotherDashConnectRequest() -> Bool {
        if let sign = AppSignHostingController.open(on: self) {
            sign.refuseAnotherRequest()
            return true
        }
        let connections = menuNavigationController?.navigationController?.topViewController as? DashConnectHostingController
        return connections?.refusesAnotherRequest(showsPage: { showMore() }) ?? false
    }

    /// The onboarding carousel's Pay with Ease page: the Send amount step
    /// with a demo payment typed in, 2.5 DASH to a shielded address.
    @objc
    public func openPaymentsScreen() {
        assert(isDemoMode, "Invalid usage. Should be used in Demo mode only")
        let screen = ExternalSendAmountScreen(
            viewModel: SendViewModel.makeForOnboardingDemo(),
            onBack: {},
            onContinueCore: { _, _ in },
            onContinueContact: {},
            onSendCompleted: {})
        let navigationController = BaseNavigationController(rootViewController: UIHostingController(rootView: screen))
        navigationController.isNavigationBarHidden = true
        presentModal(navigationController)
    }

    @objc
    public func closePaymentsScreen() {
        assert(isDemoMode, "Invalid usage. Should be used in Demo mode only")
        closePayments()
    }
    
    #if DASHPAY
    /// An invitation was stored: bring Home forward, where its card is — out
    /// of any modal, onto the Home tab, and back to Home's root screen. The
    /// one route for an opened link and both scanners.
    @objc
    public func showHomeForInvitation() {
        dismiss(animated: false, completion: nil)
        selectedIndex = MainTabbarTabs.home.rawValue
        homeController?.navigationController?.popToRootViewController(animated: false)
    }
    #endif
}

// MARK: - ExternalSendEntryScreen

/// What a link, a held scan or `dashwallet://scanqr` replaces (`ExternalSendLauncher.route`).
extension MainTabbarController: ExternalSendEntryScreen {
    func clearModals(then continuation: @escaping () -> Void) {
        modalClearer.clear(then: continuation)
    }

    func showHomeForEntry() {
        selectedIndex = MainTabbarTabs.home.rawValue
    }

    /// Home's scanner presents from Home, so a screen pushed over Home is popped first.
    func openScanner() {
        homeController?.navigationController?.popToRootViewController(animated: false)
        homeController?.performScanQRCodeAction()
    }
}

// MARK: MainMenuViewControllerDelegate

extension MainTabbarController: MainMenuViewControllerDelegate {
    func mainMenuViewControllerOpenHomeScreen() {
        selectedIndex = MainTabbarTabs.home.rawValue
    }
    
    func showGiftCard(_ txId: Data) {
        selectedIndex = MainTabbarTabs.home.rawValue
        homeController?.showGiftCardDetails(txId: txId)
    }
}

// MARK: DWWipeDelegate

extension MainTabbarController: DWWipeDelegate {
    func didWipeWallet() {
        wipeDelegate?.didWipeWallet()
    }

    func beginWipeWallet() {
        wipeDelegate?.beginWipeWallet?()
    }

    func beginDebugWipeWallet() {
        wipeDelegate?.beginDebugWipeWallet?()
    }
}

// MARK: - PaymentsViewControllerState

/// Which payments page a shortcut or Home action opens.
@objc(DWPaymentsViewControllerIndex)
enum PaymentsViewControllerState: Int {
    @objc(DWPaymentsViewControllerIndex_None)
    case none = -1

    @objc(DWPaymentsViewControllerIndex_Receive)
    case receive = 0

    @objc(DWPaymentsViewControllerIndex_Pay)
    case pay = 1

    @objc(DWPaymentsViewControllerIndex_EnterAddress)
    case enterAddress = 2
}

// MARK: HomeViewControllerDelegate

extension MainTabbarController: HomeViewControllerDelegate {
    func showPaymentsController(withActivePage pageIndex: NSInteger) {
        showPaymentsController(withActivePage: PaymentsViewControllerState(rawValue: pageIndex)!)
    }

    func showPaymentsController(withActivePage pageIndex: PaymentsViewControllerState) {
        switch pageIndex {
        case .receive:
            selectPaymentsTab(activeTab: .receive)
        case .enterAddress:
            presentSendToAddressScreen()
        case .pay, .none:
            selectPaymentsTab(activeTab: .send)
        }
    }

    /// Payments open as a large-detent sheet over whatever the user was
    /// looking at, not as a tab switched to.
    ///
    /// The tab bar item stays — it is still how you get here — but selecting
    /// its index is intercepted in `shouldSelect`. A sheet keeps the screen
    /// underneath visible at the top and brings its own grabber and
    /// swipe-to-dismiss, which is what "not full screen" means here.
    ///
    /// Every shortcut and menu entry comes through this one path, so they all
    /// start at the destination picker rather than wherever a long-lived tab
    /// was last left.
    private func selectPaymentsTab(activeTab: PaymentsLandingTab) {
        // Re-entering while it is already up would either fail silently or
        // stack a second copy; put the open one on the requested tab instead.
        if let presented = presentedViewController as? BaseNavigationController,
           let landing = presented.viewControllers.first as? PaymentsLandingHostingController {
            presented.popToRootViewController(animated: false)
            landing.select(tab: activeTab)
            return
        }
        presentPaymentsLandingScreen(activeTab: activeTab, showsHeader: false, asSheet: true)
    }

    /// The "Send to Address" shortcut skips the payments landing: straight to the Address screen of the
    /// external send flow.
    private func presentSendToAddressScreen() {
        presentModal(ExternalSendHostController.addressHost(pinned: nil))
    }

    /// The balance-row receive arrows open a focused two-tab sheet
    /// (Receive ↔ Internal transfer, no Send) for the tapped balance,
    /// rather than the full-screen three-tab landing.
    func showReceiveLanding(network: ChainNetwork) {
        presentPaymentsLandingScreen(
            activeTab: .receive,
            receiveNetwork: network,
            visibleTabs: [.receive, .internalTransfer],
            embedInternalTransfer: true,
            showsHeader: false,
            asSheet: true)
    }

    /// The balance-row send (out) arrows open the external send flow on its Address screen with the tapped
    /// balance pinned as the source.
    func showSendLanding(network: ChainNetwork) {
        presentModal(ExternalSendHostController.addressHost(pinned: SendSource(network)))
    }

    private func presentPaymentsLandingScreen(activeTab: PaymentsLandingTab,
                                              receiveNetwork: ChainNetwork = .core,
                                              visibleTabs: [PaymentsLandingTab] = PaymentsLandingTab.allCases,
                                              embedInternalTransfer: Bool = false,
                                              showsHeader: Bool = true,
                                              asSheet: Bool = false) {
        let controller = PaymentsLandingHostingController(
            activeTab: activeTab, receiveNetwork: receiveNetwork,
            visibleTabs: visibleTabs, embedInternalTransfer: embedInternalTransfer,
            showsHeader: showsHeader)
        let navigationController = BaseNavigationController(rootViewController: controller)
        navigationController.isNavigationBarHidden = true
        navigationController.isModalInPresentation = false
        if asSheet {
            if let sheet = navigationController.sheetPresentationController {
                sheet.detents = [.large()]
                sheet.prefersGrabberVisible = true
            }
        } else {
            navigationController.modalPresentationStyle = .fullScreen
        }
        presentModal(navigationController)
    }

    private func presentModal(_ nav: UIViewController) {
        if isDemoMode {
            demoDelegate?.presentModalController(nav, sender: self)
        } else {
            selectedViewController?.topController().present(nav, animated: true)
        }
    }
}

// MARK: UITabBarControllerDelegate

extension MainTabbarController: UITabBarControllerDelegate {
    func tabBarController(_ tabBarController: UITabBarController, shouldSelect viewController: UIViewController) -> Bool {
        // Payments is a sheet, not a destination. Its tab item is kept because
        // it is the button everyone reaches for, but selecting the index would
        // put the landing full screen — the presentation it was moved off.
        if let paymentsTabIndex,
           viewControllers?.firstIndex(of: viewController) == paymentsTabIndex {
            selectPaymentsTab(activeTab: .send)
            return false
        }
        return true
    }
}


// MARK: - EmptyController

private final class EmptyController: UIViewController { }

// MARK: - Exchange Rates

extension MainTabbarController {
    private func setupRatesErrorHandling() {
        BaseRatesProvider.shared.$hasFetchError
            .receive(on: DispatchQueue.main)
            .sink { [weak self] hasError in
                guard let self = self else { return }
                
                if hasError && !self.ratesFetchErrorShown {
                    self.showRatesError()
                    self.ratesFetchErrorShown = true
                }
            }
            .store(in: &cancellableBag)
        
        BaseRatesProvider.shared.$isVolatile
            .receive(on: DispatchQueue.main)
            .sink { [weak self] isVolatile in
                guard let self = self else { return }
                
                if isVolatile && !self.ratesVolatileWarningShown {
                    self.showVolatileWarning()
                    self.ratesVolatileWarningShown = true
                }
            }
            .store(in: &cancellableBag)
    }
    
    private func showRatesError() {
        let lastUpdated = BaseRatesProvider.shared.lastUpdated
        let now = Date().timeIntervalSince1970
        let text: String
        
        if lastUpdated != 0 && Double(lastUpdated) + kStaleRatesDuration < now {
            text = String(localized: "Prices are at least 30 minutes old. Fiat values may be incorrect.",
                comment: "Main screen: warning toast when exchange rates are out of date. Fiat values = amounts in local currency (e.g. USD).")
        } else {
            text = String(localized: "Prices weren't retrieved. Fiat values may be incorrect.",
                comment: "Main screen: warning toast when exchange rates could not be loaded. Fiat values = amounts in local currency (e.g. USD).")
        }
        
        self.showToast(
            text: text,
            icon: .system("exclamationmark.triangle.fill"),
            actionText: String(localized: "OK", comment: "Button that closes an alert or message after the user has read it."),
            action: { toastView in
                self.hideToast(toastView: toastView)
            }
        )
    }
    
    private func showVolatileWarning() {
        self.showToast(
            text: String(localized: "Prices have fluctuated more than 50% since the last update.",
                comment: "Main screen: warning toast when exchange rates changed sharply since they were last loaded."),
            icon: .system("exclamationmark.triangle.fill"),
            actionText: String(localized: "OK", comment: "Button that closes an alert or message after the user has read it."),
            action: { toastView in
                self.hideToast(toastView: toastView)
            }
        )
    }
}
