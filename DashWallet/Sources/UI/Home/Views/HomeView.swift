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
import SwiftUI
import Combine
import DashUIKit
import SDWebImageSwiftUI

// MARK: - HomeViewDelegate

protocol HomeViewDelegate: AnyObject {
    func homeViewShowSyncingStatus()
    /// Opens the payments landing on the Receive tab with `network`
    /// preselected — the balance rows' receive arrows land on the QR for
    /// the balance the user tapped, with the Internal tab one tap away.
    func homeViewShowReceive(network: ChainNetwork)
    /// The mirror for the balance rows' send (out) arrows: Send on its
    /// Address step with `network`'s balance pinned as the source.
    func homeViewShowSend(network: ChainNetwork)
    /// Opens the wallet's masternode list (the Nodes shortcut).
    func homeViewShowMasternodes()
    /// Scroll-derived chrome: false at the top of the feed (bar hidden,
    /// balance header owns the space), true once the user scrolls down.
    func homeViewDidChangeTopBarVisibility(shouldShow: Bool)

#if DASHPAY
    func homeView(_ homeView: HomeView, didUpdateProfileWithUnreadNotifications unreadNotifications: UInt)
    func homeViewRequestUsername()
    /// The retry behind a `.creationFailed` / `.interrupted` registration
    /// report. Separate from `homeViewRequestUsername()` because a recovery
    /// must not meet the funding-readiness gate — see
    /// `showCreateUsernameForRecovery`.
    func homeViewRequestUsernameForRecovery(username: String)
    /// Opens the invitation QR scanner (the Join DashPay sheet's
    /// "Scan invitation QR").
    func homeViewScanInvitation()
    /// Create on the pending-invitation card: the username form in
    /// invitation mode, paid for by the invitation.
    func homeViewCreateUsername(with invitation: PendingInvitation, amountDuffs: UInt64)
    /// A verdict that ended the pending invitation — present its dialog.
    func homeViewPresentInvitationOutcome(_ outcome: InvitationValidation)
    /// Opens the internal-transfer form with Shielded preselected as the
    /// destination — the "Shield your funds first" leg of the username
    /// privacy step.
    func homeViewShieldFunds()
    /// Opens "Request details" for the contested name currently being voted
    /// on — where the row's tap and its info button both lead, matching
    /// Android's `VotingRequestDetailsFragment`.
    func homeViewShowUsernameRequestStatus(username: String?)
    func homeViewEditProfile()
    /// Opens the notifications list (header nav-bar bell).
    func homeViewShowNotifications()
#endif
}

// MARK: - HomeView

final class HomeView: UIView {
    private var cancellableBag = Set<AnyCancellable>()
    weak var delegate: HomeViewDelegate?

    private(set) var headerView: HomeHeaderView!
    let viewModel: HomeViewModel
    #if DASHPAY
    let joinDPViewModel = JoinDashPayViewModel(initialState: .callToAction)
    let pendingInvitationViewModel = PendingInvitationViewModel.shared
    #endif

    var model: DWHomeProtocol?

    weak var shortcutsDelegate: ShortcutsActionDelegate? {
        get { headerView.shortcutsDelegate }
        set { headerView.shortcutsDelegate = newValue }
    }

    init(frame: CGRect, delegate: HomeViewDelegate?, viewModel: HomeViewModel) {
        self.viewModel = viewModel
        self.delegate = delegate
        super.init(frame: frame)
        setupView()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setupView() {
        backgroundColor = UIColor.dw_secondaryBackground()

        headerView = HomeHeaderView(frame: CGRect.zero, viewModel: viewModel)
        headerView.delegate = self
        
        // Resolve the shortcuts delegate lazily (through the computed property)
        // rather than passing its current value: it is still nil here —
        // HomeViewController assigns it right after this init returns.
        let performShortcut: (ShortcutAction) -> Void = { [weak self] action in
            self?.shortcutsDelegate?.shortcutsView(didSelectAction: action, sender: nil)
        }
        #if DASHPAY
        let content = HomeViewContent(
            viewModel: self.viewModel,
            joinDPViewModel: self.joinDPViewModel,
            pendingInvitationViewModel: self.pendingInvitationViewModel,
            delegate: self.delegate,
            performShortcut: performShortcut,
            headerView: { UIViewWrapper(uiView: self.headerView) }
        )
        #else
        let content = HomeViewContent(
            viewModel: self.viewModel,
            delegate: self.delegate,
            performShortcut: performShortcut,
            headerView: { UIViewWrapper(uiView: self.headerView) }
        )
        #endif
        let swiftUIController = UIHostingController(rootView: content)
        swiftUIController.view.backgroundColor = UIColor.dw_secondaryBackground()
        
        self.addSubview(swiftUIController.view)
        swiftUIController.view.translatesAutoresizingMaskIntoConstraints = false
        
        NSLayoutConstraint.activate([
            swiftUIController.view.leadingAnchor.constraint(equalTo: self.leadingAnchor),
            swiftUIController.view.trailingAnchor.constraint(equalTo: self.trailingAnchor),
            swiftUIController.view.topAnchor.constraint(equalTo: self.topAnchor),
            swiftUIController.view.bottomAnchor.constraint(equalTo: self.bottomAnchor)
        ])
                
        swiftUIController.didMove(toParent: nil)
        configureObservers()
    }
    
    private func configureObservers() {
        NotificationCenter.default.addObserver(self,
                                               selector: #selector(setNeedsLayout),
                                               name: UIContentSizeCategory.didChangeNotification,
                                               object: nil)
        
        #if DASHPAY
        joinDPViewModel.$state
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] state in
                if state == .approved || state == .registered {
                    self?.setIdentity()
                }
            }
            .store(in: &cancellableBag)

        // Identity recovery completes after Home is already on screen. Re-read
        // the recovered owned/pending username on the canonical event instead
        // of waiting for another Home appearance or app relaunch.
        NotificationCenter.default.publisher(for: .DWDashPayRegistrationStatusUpdated)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.joinDPViewModel.checkUsername()
            }
            .store(in: &cancellableBag)

        pendingInvitationViewModel.definitiveOutcomes
            .receive(on: DispatchQueue.main)
            .sink { [weak self] outcome in
                self?.delegate?.homeViewPresentInvitationOutcome(outcome)
            }
            .store(in: &cancellableBag)
        #endif
    }

    // MARK: DWDashPayRegistrationStatusUpdated
    
    #if DASHPAY
    
    private func setIdentity() {
        guard let model = model else { return }
        
        let status = model.dashPayModel.registrationStatus
        let completed = model.dashPayModel.registrationCompleted
        
        if status?.state == .done || completed {
            let notificationAmount = model.dashPayModel.unreadNotificationsCount

            delegate?.homeView(self, didUpdateProfileWithUnreadNotifications: notificationAmount)
        } else {
            delegate?.homeView(self, didUpdateProfileWithUnreadNotifications: 0)
        }
        
        setNeedsLayout()
    }
    
    #endif
}

// MARK: HomeHeaderViewDelegate

extension HomeView: HomeHeaderViewDelegate {
    func homeHeaderView(_ headerView: HomeHeaderView, retrySyncButtonAction sender: UIView) {
        model?.retrySyncing()
    }

    func homeHeaderViewDidUpdateContents(_ view: HomeHeaderView) {
        setNeedsLayout()
    }
}

/// Scroll thresholds (pt scrolled down) for showing/hiding the
/// navigation bar. Two values (hysteresis) so the bar doesn't flicker
/// when the user rests exactly on the boundary. File-scoped because
/// `HomeViewContent` is generic (no static stored properties).
private let kTopBarShowThreshold: CGFloat = 100
private let kTopBarHideThreshold: CGFloat = 60

/// Scroll offset of the home feed's top sentinel in the scroll view's
/// coordinate space — feeds the collapsing top bar.
private struct HomeScrollOffsetKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

/// Total scrollable-content height, measured off the same sentinel as
/// `HomeScrollOffsetKey` — feeds the short-feed reveal fallback.
private struct HomeContentHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

/// The `ScrollView`'s own viewport height — compared against
/// `HomeContentHeightKey` to detect a feed too short to cross
/// `kTopBarShowThreshold` by scrolling.
private struct HomeViewportHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

struct HomeViewContent<Content: View>: View {
    @State private var selectedTxDataItem: TransactionListDataItem? = nil
    @State private var showFilterDialog: Bool = false
    @State private var shouldShowJoinDashPayInfo: Bool = false
    @State private var navigateToDashPayFlow: Bool = false
    @State private var navigateToScanInvitation: Bool = false
    /// Same hand-off shape as the two above: the sheet only records the
    /// intent, and the delegate acts on it once the sheet is gone.
    @State private var navigateToShieldFunds: Bool = false
    @State private var pendingShieldedRecovery: Transaction? = nil
    /// An internal transfer runs past the screen that started it, and the
    /// confirm sheet closes the moment it begins — so its outcome is
    /// announced here, where the user lands.
    @ObservedObject private var internalTransfers = InternalTransferRunner.shared
    /// A pending "to Shielded" row whose lock is still being consumed is not
    /// stuck: it must not offer "tap to finish", which would start a second
    /// attempt on the same lock.
    @ObservedObject private var shieldedLocksInFlight = ShieldedAssetLocksInFlight.shared
    /// Balance whose explainer sheet is up (tap on a breakdown row's body).
    @State private var balanceInfoNetwork: ChainNetwork? = nil

    #if DASHPAY
    /// Persistent username-row state (SB-11) — read from the same
    /// app-owned identity snapshot the nav-bar avatar uses. Nil username
    /// hides the row (no identity registered).
    @State private var currentUsername: String? = nil
    @State private var currentAvatarURL: String? = nil
    @State private var currentIdentitySeed: Data = Data()
    /// Drives the header bell's unread state. Read from the same contacts
    /// bridge that feeds the UIKit nav-bar bell, refreshed on the contacts
    /// snapshot-change notification so an incoming request lights it live.
    @State private var currentHasNotifications: Bool = false
    #endif

    @ObservedObject var viewModel: HomeViewModel
    // Owned here, so `@StateObject`: `BalanceModel.init` registers with
    // `SyncingActivityMonitor.shared`, which holds its observers strongly, so
    // an instance built by a struct re-init can never be released. `HomeView`
    // is re-created far less often than the list header that hit this hard
    // (see `SyncingHeaderView`), but four live models were still found in a
    // single session.
    @StateObject private var balanceModel = BalanceModel()
    #if DASHPAY
    @ObservedObject var joinDPViewModel: JoinDashPayViewModel
    @ObservedObject var pendingInvitationViewModel: PendingInvitationViewModel
    #endif
    weak var delegate: HomeViewDelegate?
    /// Resolves the shortcuts delegate at tap time. A stored weak delegate
    /// captured here would be permanently nil: this struct is built inside
    /// `HomeView.init`, before `HomeViewController.loadView` assigns
    /// `homeView.shortcutsDelegate` (which forwards into the header view).
    var performShortcut: (ShortcutAction) -> Void = { _ in }
    @ViewBuilder var headerView: () -> Content
    
    private let topOverscrollSize: CGFloat = 1000 // Fixed value for top overscroll area

    @State private var isTopBarShown = false
    /// Measured scrollable-content height vs. the ScrollView's own viewport
    /// height — a short feed can never scroll `kTopBarShowThreshold` pt, so
    /// without this the nav-bar avatar/username row would be permanently
    /// stranded behind an unreachable reveal gesture.
    @State private var scrollContentHeight: CGFloat = 0
    @State private var scrollViewportHeight: CGFloat = 0

    var body: some View {
        ZStack {
            ScrollView {
                ZStack { Color.navigationBarColor } // Top overscroll area
                    .frame(height: topOverscrollSize)
                    .padding(EdgeInsets(top: -topOverscrollSize, leading: 0, bottom: 0, trailing: 0))

                LazyVStack(pinnedViews: [.sectionHeaders]) {
                    // The header nav bar (username · Dash logo · notifications)
                    // lives inside HomeBalanceView so the registered-username
                    // entry point (SB-11) sits in the always-visible balance
                    // header — reachable without scrolling the feed.
                    HomeBalanceView(
                        viewModel: balanceModel,
                        onLongPress: {
                            performShortcut(ShortcutAction(type: .localCurrency))
                        },
                        onInfo: { network in
                            balanceInfoNetwork = network
                        },
                        showsPlatformBalance: viewModel.isAdvancedMode,
                        username: navUsername,
                        avatarURL: navAvatarURL,
                        identitySeed: navIdentitySeed,
                        hasUnreadNotifications: navHasUnreadNotifications,
                        onProfileTap: { openProfileFromNav() },
                        onNotificationsTap: { openNotificationsFromNav() })
                    .frame(maxWidth: .infinity)
                    .background(Color.navigationBarColor)
                    .padding(.top, 5)
                    .padding(.bottom, -12)
                    .sheet(item: $balanceInfoNetwork) { network in
                        DashUIKit.BottomSheet(showBackButton: .constant(false)) {
                            BalanceInfoSheet(network: network) {
                                balanceInfoNetwork = nil
                            }
                        }
                        .presentationDetents([.medium, .large])
                        .presentationDragIndicator(.hidden)
                    }

                    VStack(spacing: 0) {
                        Color.navigationBarColor
                            .frame(height: 16)

                        headerView()
                            .frame(height: viewModel.headerHeight)
                    }
                    
                    ProtocolCompatibilityBanner(controller: SwiftDashSDKHost.shared.protocolCompatibility)
                        .padding(.horizontal, 16)

                    SyncingHeaderView(onFilterTap: {
                        showFilterDialog = true
                    }, onSyncTap: {
                        delegate?.homeViewShowSyncingStatus()
                    })

                    #if DASHPAY
                    // A pending invitation takes the Join DashPay row's place
                    // (Android hides that call to action while an invite is
                    // stored) — except while the row is reporting a
                    // registration, which is then the invitation's progress.
                    if pendingInvitationViewModel.invitation != nil && !joinDPViewModel.state.isRegistrationReport {
                        AcceptInvitationCard(
                            viewModel: pendingInvitationViewModel,
                            isSyncing: viewModel.isSyncing,
                            onCreate: { invitation, amountDuffs in
                                delegate?.homeViewCreateUsername(with: invitation, amountDuffs: amountDuffs)
                            },
                            onFinishRegistration: { delegate?.homeViewRequestUsername() })
                        .padding(.horizontal, 20)
                    } else if viewModel.showJoinDashpay {
                        JoinDashPayMenuItem(
                            viewModel: joinDPViewModel,
                            // The row is the action now — this is what the
                            // Upgrade/Edit/Retry button used to do.
                            onTap: { state in
                                switch state {
                                case .usernameRequired:
                                    // An identity with credits and no name: the form
                                    // finishes what is already paid for.
                                    delegate?.homeViewRequestUsername()
                                case .approved:
                                    delegate?.homeViewEditProfile()
                                    joinDPViewModel.markAsDismissed()
                                    viewModel.checkJoinDashPay()
                                case .creating, .loading, .retryLoading:
                                    // Nothing to act on while it runs.
                                    break
                                case .creationFailed, .interrupted:
                                    // Back to the form: a retry re-enters the
                                    // PIN gate and may re-spend, which deserves
                                    // a screen rather than a one-tap action.
                                    // Its recovery machinery takes over from
                                    // there.
                                    //
                                    // Straight there, past the readiness gate:
                                    // the report IS the evidence that an attempt
                                    // already ran, and the predicate that would
                                    // otherwise wave it through reads the SDK
                                    // host — which is still cold right after the
                                    // relaunch that renders `.interrupted`.
                                    delegate?.homeViewRequestUsernameForRecovery(
                                        username: joinDPViewModel.username)
                                case .voting:
                                    // The vote has its own screen — the join
                                    // sheet is a call to action for someone
                                    // who has not requested a name yet.
                                    delegate?.homeViewShowUsernameRequestStatus(
                                        username: joinDPViewModel.username)
                                case .none, .callToAction, .failed, .blocked, .contested, .registered:
                                    // TODO: ? MOCK_DASHPAY if failed, maybe need to call model?.dashPayModel.retry()
                                    // Always open the info dialog. It carries the
                                    // only "Scan invitation QR" entry in the app,
                                    // so latching it to the first-ever tap left an
                                    // invited user with no way to scan once they
                                    // had dismissed it.
                                    self.shouldShowJoinDashPayInfo = true
                                }
                            }, onDismiss: { _ in
                                joinDPViewModel.markAsDismissed()
                                viewModel.checkJoinDashPay()
                            },
                            // Same destination as the row's own tap: the
                            // details screen carries the explainer behind its
                            // own info control, as on Android.
                            onShowVotingInfo: {
                                delegate?.homeViewShowUsernameRequestStatus(
                                    username: joinDPViewModel.username)
                            },
                            isSyncing: viewModel.isSyncing
                        )
                        .padding(.horizontal, 20)
                    }
                    #endif

                    if viewModel.txItems.isEmpty {
                        // An empty feed means "nothing yet" only once the first
                        // load has finished; before that it just means the
                        // reload is still running, so show progress rather than
                        // telling the user they have no transactions.
                        if viewModel.hasLoadedInitialTxItems {
                            // With unloaded history remaining, an empty window
                            // (e.g. a filter matching nothing loaded yet) is
                            // not "no transactions" — the tail sentinel below
                            // renders and keeps paging instead.
                            if !viewModel.canLoadMoreHistory {
                                Text(String(localized: "There are no transactions to display", comment: "Home › transaction list: empty state."))
                                    .font(.caption)
                                    .foregroundColor(Color.primary.opacity(0.5))
                                    .padding(.top, 20)
                            }
                        } else {
                            HStack(spacing: 10) {
                                SwiftUI.ProgressView()
                                    .progressViewStyle(CircularProgressViewStyle())

                                Text(String(localized: "Loading transactions", comment: "Home › transaction list: status while the transaction list loads."))
                                    .font(.caption)
                                    .foregroundColor(Color.primary.opacity(0.5))
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.top, 20)
                        }
                    } else {
                        ForEach(viewModel.txItems) { group in
                            Section(header: SectionHeader(key: group.id, date: group.date)
                                .padding(.bottom, -24)
                            ) {
                                VStack(spacing: 0) {
                                    ForEach(group.items, id: \.id) { txItem in
                                        TransactionPreviewFrom(txItem: txItem)
                                            .padding(.horizontal, 5)
                                    }
                                }
                                .padding(.bottom, 4)
                                .background(Color.dash.secondaryBackground)
                                .clipShape(RoundedShape(corners: [.bottomLeft, .bottomRight], radii: 10))
                                .padding(15)
                                .shadow(color: .shadow, radius: 10, x: 0, y: 5)
                            }
                        }
                    }

                    // Tail sentinel: reaching it pages the next day-completed
                    // slice of history in. Its identity is keyed on the page
                    // stamp so `onAppear` re-fires while it stays visible
                    // (auto-continues when a page adds no visible rows under
                    // the active filter). Outside the empty/non-empty branch
                    // on purpose: a filter can hide every loaded row, and the
                    // empty state must still be able to page deeper.
                    if viewModel.canLoadMoreHistory {
                        HStack(spacing: 10) {
                            SwiftUI.ProgressView()
                                .progressViewStyle(CircularProgressViewStyle())

                            Text(String(localized: "Loading more transactions",
                                comment: "Home › transaction list: status at the bottom of the list while older transactions load."))
                                .font(.caption)
                                .foregroundColor(Color.primary.opacity(0.5))
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 16)
                        .id(viewModel.historyPageStamp)
                        .onAppear {
                            viewModel.loadMoreHistory()
                        }
                    }
                }
                .padding(EdgeInsets(top: -20, leading: 0, bottom: 0, trailing: 0))
                // Scroll sentinel as a background so it adds no layout
                // (a zero-height sibling would still get the scroll
                // content's implicit spacing and open a light gap in the
                // blue header). minY is ~0 at rest and goes negative as
                // the user scrolls down; drives the collapsing top bar.
                .background(
                    GeometryReader { proxy in
                        Color.clear
                            .preference(
                                key: HomeScrollOffsetKey.self,
                                value: proxy.frame(in: .named("homeScroll")).minY)
                            .preference(key: HomeContentHeightKey.self, value: proxy.size.height)
                    }
                )
            }
            .coordinateSpace(name: "homeScroll")
            .background(
                GeometryReader { proxy in
                    Color.clear.preference(key: HomeViewportHeightKey.self, value: proxy.size.height)
                }
            )
            .onPreferenceChange(HomeContentHeightKey.self) { scrollContentHeight = $0 }
            .onPreferenceChange(HomeViewportHeightKey.self) { scrollViewportHeight = $0 }
            .onPreferenceChange(HomeScrollOffsetKey.self) { minY in
                // A feed shorter than the viewport can never be scrolled
                // `kTopBarShowThreshold` pt, so the reveal gesture below
                // would never fire — keep the bar shown so the avatar/
                // username row stays reachable instead of stranded.
                // `scrollViewportHeight == 0` means the viewport hasn't
                // reported its size yet (first layout pass) — wait for a
                // real measurement rather than flash the bar on a feed
                // that's actually long enough to scroll normally.
                if scrollViewportHeight > 0,
                   scrollContentHeight - scrollViewportHeight < kTopBarShowThreshold {
                    if !isTopBarShown {
                        isTopBarShown = true
                        delegate?.homeViewDidChangeTopBarVisibility(shouldShow: true)
                    }
                    return
                }

                // minY == 0 at rest; more negative the further down the
                // user has scrolled.
                let scrolled = -minY
                if isTopBarShown {
                    if scrolled < kTopBarHideThreshold {
                        isTopBarShown = false
                        delegate?.homeViewDidChangeTopBarVisibility(shouldShow: false)
                    }
                } else if scrolled > kTopBarShowThreshold {
                    isTopBarShown = true
                    delegate?.homeViewDidChangeTopBarVisibility(shouldShow: true)
                }
            }
        }
        .internalTransferToast(runner: internalTransfers)
        .sheet(item: $selectedTxDataItem) { item in
            TransactionDetailsSheet(item: item)
        }
        .sheet(item: $viewModel.giftCardPurchase) { purchase in
            GiftCardDetailsSheet(purchase: purchase)
        }
        .sheet(item: $pendingShieldedRecovery) { tx in
            ShieldedRecoverySheet(transaction: tx) {
                pendingShieldedRecovery = nil
            }
        }
        .sheet(
            isPresented: $viewModel.showCoinJoinMoveFundsSheet,
            // Any dismissal (close button or swipe) counts as "Later": persist
            // it so the prompt stops re-arming every launch. After a completed
            // move the recorded balance is moot — the leftover is gone.
            onDismiss: { viewModel.deferCoinJoinSweep() }
        ) {
            CoinJoinMoveFundsSheet(amountDuffs: viewModel.coinJoinSweepAmountDuffs) {
                viewModel.showCoinJoinMoveFundsSheet = false
            }
            .presentationDetents([.medium, .large])
        }
        .sheet(isPresented: $showFilterDialog) {
            let dialog = TransactionFilterDialog(
                selectedFilters: $viewModel.selectedFilters,
                showRewards: viewModel.hasRewardsHistory,
                showMasternode: viewModel.hasMasternodeHistory
            )

            if #available(iOS 16.0, *) {
                dialog.presentationDetents([.height(TransactionFilterDialog.height(showRewards: viewModel.hasRewardsHistory, showMasternode: viewModel.hasMasternodeHistory))])
            } else {
                dialog
            }
        }
        #if DASHPAY
        .sheet(isPresented: $shouldShowJoinDashPayInfo, onDismiss: {
            if navigateToDashPayFlow {
                navigateToDashPayFlow = false
                delegate?.homeViewRequestUsername()
            }
            if navigateToScanInvitation {
                navigateToScanInvitation = false
                delegate?.homeViewScanInvitation()
            }
            if navigateToShieldFunds {
                navigateToShieldFunds = false
                delegate?.homeViewShieldFunds()
            }
        }) {
            let joinDashPayDialog = JoinDashPayInfoDialog(
                action: {
                    navigateToDashPayFlow = true
                },
                onClaimInvitation: {
                    navigateToScanInvitation = true
                },
                onShieldFunds: {
                    navigateToShieldFunds = true
                })
            
            // No detent here: the dialog is a `BottomSheet.selfSizing`, which
            // publishes its own measured height.
            joinDashPayDialog
        }
        .onChange(of: joinDPViewModel.state) { state in
            viewModel.joinDashPayState = state
            viewModel.checkJoinDashPay()
        }
        #endif
        #if DASHPAY
        .onReceive(NotificationCenter.default.publisher(for: .DWDashPayRegistrationStatusUpdated)) { _ in
            refreshUsernameRow()
        }
        // Live-refresh the header bell when the contacts snapshot changes
        // (a new incoming request / established contact), so unread lights
        // up without leaving Home.
        .onReceive(NotificationCenter.default.publisher(for: SwiftDashSDKContactsService.contactsDidChangeNotification)) { _ in
            refreshUsernameRow()
        }
        #endif
        .onAppear {
            viewModel.checkTimeSkew()
            #if DASHPAY
            viewModel.checkJoinDashPay()
            joinDPViewModel.checkUsername()
            refreshUsernameRow()
            #endif
        }
    }

    #if DASHPAY
    /// Refresh the persistent username row from the app-owned identity
    /// snapshot — the same source `HomeViewController.refreshIdentityAvatar()`
    /// reads for the nav-bar avatar, so both surfaces always agree.
    private func refreshUsernameRow() {
        let info = DWCurrentUserIdentityInfo.shared
        currentUsername = info.hasIdentity ? info.username : nil
        currentAvatarURL = info.avatarURL
        currentIdentitySeed = info.identityId ?? Data()
        currentHasNotifications = SwiftDashSDKContactsService.shared.unreadNotificationCount > 0
    }
    #endif

    // Non-`#if`-gated bridges so the (config-agnostic) HomeBalanceView call
    // site stays clean: the header nav-bar inputs and actions resolve to the
    // DashPay identity state when compiled with DASHPAY, and to inert
    // defaults otherwise.
    private var navUsername: String? {
        #if DASHPAY
        return currentUsername
        #else
        return nil
        #endif
    }

    private var navAvatarURL: String? {
        #if DASHPAY
        return currentAvatarURL
        #else
        return nil
        #endif
    }

    private var navIdentitySeed: Data {
        #if DASHPAY
        return currentIdentitySeed
        #else
        return Data()
        #endif
    }

    private var navHasUnreadNotifications: Bool {
        #if DASHPAY
        return currentHasNotifications
        #else
        return false
        #endif
    }

    private func openProfileFromNav() {
        #if DASHPAY
        delegate?.homeViewEditProfile()
        #endif
    }

    private func openNotificationsFromNav() {
        #if DASHPAY
        delegate?.homeViewShowNotifications()
        #endif
    }

    @ViewBuilder
    private func SectionHeader(key: String, date: Date) -> some View {
        VStack {
            Spacer()
            
            HStack {
                Text(key)
                    .font(.footnote)
                    .fontWeight(.medium)
                    .padding(.leading, 15)
                
                Spacer()

                // The unknown-date group (restored shielded history with no
                // recoverable date) carries the `.distantPast` sentinel — a
                // weekday for it would be fabricated.
                if date != .distantPast {
                    Text(DWDateFormatter.sharedInstance.dayOfWeek(from: date))
                        .font(.footnote)
                        .foregroundStyle(Color.dash.tertiaryText)
                        .padding(.trailing, 15)
                }
            }
            .padding(.bottom, 6)
        }
        .frame(height: 38)
        .frame(maxWidth: .infinity)
        .background(Color.dash.secondaryBackground)
        .clipShape(RoundedShape(corners: [.topLeft, .topRight], radii: 10))
        .padding(.horizontal, 15)
    }
    
    /// Chooses the transaction row icons. Gift cards without a loaded merchant logo fall back to the
    /// gift card icon instead of the generic send arrow. Reward (masternode/mining) rewards use the
    /// mining icon, since a reward's direction is `.received` and would otherwise show the receive arrow.
    private func transactionRowIcons(txItem: Transaction, metadata: TxRowMetadata?) -> (primary: IconName, secondary: IconName?) {
        if let merchantIcon = metadata?.icon {
            return (.image(merchantIcon, effect: .rounded), metadata?.secondaryIcon ?? .custom(txItem.iconName))
        }

        // Swap and Coinbase rows carry their icon as a name (convert / coinbase), not a bitmap.
        if let iconName = metadata?.iconName {
            return (iconName, metadata?.secondaryIcon)
        }

        if GiftCardMetadataProvider.shared.availableMetadata[txItem.txHashData] != nil {
            return (.custom("image.explore.dash.wts.payment.gift-card"), nil)
        }

        if txItem.transactionType == .reward {
            return (.custom(DashIcon.Transaction.mining.assetName, bundle: .dashUIKit), nil)
        }

        return (.custom(txItem.iconName), nil)
    }

    /// Blue glyph in a tinted circle — the InternalTransferScreen card icon
    /// treatment, scaled to the 30 pt tx-row icon slot.
    private func transferRouteIcon(_ systemName: String) -> AnyView {
        AnyView(
            Image(systemName: systemName)
                .font(.system(size: 15, weight: .semibold))
                .foregroundColor(.dash.blue)
                .frame(width: 30, height: 30)
                .background(Circle().fill(Color.dash.blue.opacity(0.08)))
        )
    }

    /// The merchant's icon of a gift card purchase, its initials until it is loaded, or the gift card icon when the
    /// merchant has none.
    private func shieldedRowIcon(_ item: ShieldedActivityItem) -> AnyView {
        guard let purchase = item.purchase else { return transferRouteIcon("shield.fill") }
        guard let url = item.merchantIconUrl else {
            return AnyView(Image("image.explore.dash.wts.payment.gift-card").resizable().scaledToFit())
        }
        return AnyView(
            WebImage(url: url) { image in
                image.resizable().scaledToFit()
            } placeholder: {
                MerchantLogoPlaceholder(merchantName: purchase.merchantName, style: .initials, usableFraction: 0.84)
            }
            .frame(width: 30, height: 30)
            .clipShape(Circle())
        )
    }

    private func shieldedRowBadge(_ item: ShieldedActivityItem) -> DashIconSource? {
        guard item.purchase != nil else { return item.secondarySystemIcon.map { .system($0) } }
        return item.merchantIconUrl == nil ? nil : DashIcon.Transaction.giftCard.source
    }

    @ViewBuilder
    private func TransactionPreviewFrom(
        txItem txDataItem: TransactionListDataItem
    ) -> some View {
        switch txDataItem {
        case .coinjoin(let set):
            let firstTx = set.transactionMap.values.first
            DashUIKit.TransactionView(
                icon: IconName.custom("tx.item.coinjoin.icon").dashIconSource,
                topText: String(localized: "\(set.transactionMap.count) transaction(s)",
                    comment: "Home › transaction list: count shown on a row that groups several CoinJoin transactions. %lld = the number of transactions."),
                title: String(localized: "Mixing Transactions",
                    comment: "Home › transaction list: title of a row that groups CoinJoin mixing transactions. Mixing = mixing coins for privacy (CoinJoin)."),
                subtitle: firstTx?.shortTimeString ?? "",
                dashAmount: set.amount,
                amountSign: .none,
                amountAccessorySystemImage: "arrow.triangle.2.circlepath"
            )
            .onTapGesture { self.selectedTxDataItem = txDataItem }
            .frame(height: 80)

        case .coinjoinWithdrawal(let set):
            let firstTx = set.transactionMap.values.first
            TransactionPreview(
                title: String(localized: "CoinJoin Withdrawals",
                    comment: "Home › transaction list: title of a row that groups transactions moving coins out of CoinJoin mixing. CoinJoin = a coin mixing feature, keep as is."),
                subtitle: firstTx?.shortTimeString ?? "",
                topText: String(localized: "\(set.transactionMap.count) transaction(s)",
                    comment: "Home › transaction list: count shown on a row that groups several CoinJoin transactions. %lld = the number of transactions."),
                icon: .custom("tx.item.internal.icon"),
                dashAmount: set.amount
            ) {
                self.selectedTxDataItem = txDataItem
            }
            .frame(height: 80)
            
        case .tx(let txItem, _) where txItem.isAwaitingAccounting:
            Button { self.selectedTxDataItem = txDataItem } label: {
                HStack {
                    Text(txItem.stateTitle)
                    Spacer()
                    Text(txItem.shortTimeString).foregroundStyle(.secondary)
                }
                .frame(minHeight: 66)
            }

        case .tx(let txItem, let metadata):
            let icons = transactionRowIcons(txItem: txItem, metadata: metadata)
            // The metadata names its own badge; a route or direction badge repeats the row's text.
            let badgeLabel = metadata?.secondaryIcon != nil && (metadata?.icon != nil || metadata?.iconName != nil)
                ? metadata?.secondaryIconLabel
                : nil
            // Service/merchant metadata wins over the route pair — such rows
            // are external payments, not transfers of own funds.
            let routeSymbols = metadata == nil ? HomeTransactionRoute.symbols(of: txItem) : nil
            // Same precedence for the amount treatment: only a metadata-less
            // internal move drops the +/- sign for the circulating-arrows glyph.
            let isInternalAmount = metadata == nil && txItem.internalTransferRoute != nil
            let isShieldingInFlight = txItem.isShieldedLockInFlight(in: shieldedLocksInFlight)
            // A transfer still running reads as an ordinary internal transfer
            // (its route chip); only a stuck one offers "tap to finish".
            let offersShieldedFinish = txItem.isPendingShieldedTransfer && !isShieldingInFlight
            // A DashPay contact payment shows the counterparty's avatar
            // (profile image, or the deterministic initial placeholder the
            // contacts screens use).
            let contactAvatar: AnyView? = metadata == nil
                ? txItem.dashPayPayment.map { payment in
                    AnyView(ContactAvatarView(
                        title: payment.titleName ?? "?",
                        avatarURL: payment.counterpartyAvatarURL,
                        identitySeed: payment.counterpartyIdentityId,
                        size: 30))
                }
                : nil

            DashUIKit.TransactionView(
                // A merchant logo is a bitmap and goes through `iconView` so it can be clipped to a
                // circle; every other row resolves to a named icon.
                icon: metadata?.icon == nil && routeSymbols == nil && contactAvatar == nil ? icons.primary.dashIconSource : nil,
                iconView: metadata?.icon.map {
                    AnyView(Image(uiImage: $0).resizable().scaledToFit().clipShape(Circle()))
                } ?? contactAvatar ?? routeSymbols.map { transferRouteIcon($0.source) },
                secondaryIcon: routeSymbols.map { DashIconSource.system($0.destination) }
                    ?? icons.secondary?.dashIconSource
                    // A contact avatar takes the icon slot, so the direction
                    // moves into the corner badge instead of being dropped —
                    // matching Android and the tx-detail header.
                    ?? (contactAvatar == nil ? nil : icons.primary.dashIconSource),
                title: metadata?.title ?? txItem.stateTitle,
                subtitle: txItem.shortTimeString,
                details: offersShieldedFinish
                    ? String(localized: "Pending — tap to finish",
                        comment: "Home › transaction list: status line of an unfinished transfer or username registration; tapping the row finishes it.")
                    : txItem.isPendingIdentityRegistration
                        ? String(localized: "Pending — tap to finish",
                            comment: "Home › transaction list: status line of an unfinished transfer or username registration; tapping the row finishes it.")
                    // A pending top-up has nothing to "finish" in another
                    // flow — it recovers from the tx detail sheet. A pending
                    // payment to someone else names its recipient instead.
                    : txItem.isPendingOwnFunding
                        ? String(localized: "Pending", comment: "Home › transaction list / details: status of a transaction or swap that has not finished yet. Adjective.")
                        : (metadata?.details?.isEmpty == false
                            ? metadata?.details
                            // Alias-titled contact payments show the
                            // counterparty's actual name underneath.
                            : HomeTransactionRoute.details(of: txItem) ?? txItem.dashPayPaymentDetailsName),
                dashAmount: txItem.signedDashAmount,
                // Internal moves carry no direction: no +/- sign, a
                // circulating-arrows glyph qualifies the amount instead.
                amountSign: isInternalAmount ? .none : .always,
                amountAccessorySystemImage: isInternalAmount ? "arrow.triangle.2.circlepath" : nil,
                fiat: txItem.fiatAmount,
                trailingStatusText: txItem.state == .locked ? String(localized: "Locked", comment: "Transaction state: coinbase reward locked until 100 confirmations") : nil
            ) {
                // A stuck "to Shielded" transfer opens the recovery sheet
                // instead of the read-only detail/gift-card sheets.
                if offersShieldedFinish {
                    self.pendingShieldedRecovery = txItem
                } else if txItem.isPendingIdentityRegistration {
                    #if DASHPAY
                    delegate?.homeViewRequestUsername()
                    #else
                    self.selectedTxDataItem = txDataItem
                    #endif
                } else if GiftCardMetadataProvider.shared.availableMetadata[txItem.txHashData] != nil {
                    // Check if this is a gift card transaction
                    viewModel.giftCardPurchase = .transaction(txItem.txHashData)
                } else {
                    self.selectedTxDataItem = txDataItem
                }
            }
            .secondaryIconAccessibilityLabel(badgeLabel)
            .frame(minHeight: 66)

        case .shieldedActivity(let item):
            ShieldedActivityHistoryRow(item: item, icon: shieldedRowIcon(item), badge: shieldedRowBadge(item)) {
                if !viewModel.openGiftCard(of: item) { self.selectedTxDataItem = txDataItem }
            }

        case .platformActivity(let item):
            DashUIKit.TransactionView(
                iconView: transferRouteIcon("creditcard.fill"),
                secondaryIcon: DashIconSource.system("arrow.down"),
                title: item.title,
                subtitle: item.shortTimeString,
                details: item.detailsText,
                dashAmount: item.signedDashAmount,
                amountSign: .always,
                fiat: item.fiatAmount
            ) {
                self.selectedTxDataItem = txDataItem
            }
            .frame(minHeight: 66)

        case .creditSend(let item):
            DashUIKit.TransactionView(
                iconView: transferRouteIcon(item.sourceSymbol),
                secondaryIcon: DashIconSource.system(item.secondarySymbol),
                title: item.title,
                subtitle: item.shortTimeString,
                details: item.detailsText,
                dashAmount: item.signedDashAmount,
                // An own transfer carries no direction, as the Core internal transfers.
                amountSign: item.isOwnDestination ? .none : .always,
                amountAccessorySystemImage: item.isOwnDestination ? "arrow.triangle.2.circlepath" : nil,
                fiat: item.fiatAmount,
                trailingStatusText: item.trailingStatusText
            ) {
                self.selectedTxDataItem = txDataItem
            }
            .frame(minHeight: 66)

        case .swapOrder(let item):
            DashUIKit.TransactionView(
                icon: DashIcon.Transaction.convert.source,
                secondaryIcon: item.showsErrorBadge ? DashIcon.AdditionalInfo.error.source : nil,
                title: item.title,
                subtitle: item.shortTimeString,
                details: item.statusText,
                dashAmount: item.expectedDuffs,
                amountSign: .always,
                fiat: item.sendAmountText
            ) {
                self.selectedTxDataItem = txDataItem
            }
            .frame(minHeight: 66)
        }
    }
}

struct GiftCardDetailsSheet: View {
    @Environment(\.dismiss) private var dismiss

    @State private var showBackButton: Bool = false
    @State private var backNavigationRequested: Bool = false
    @State private var selectedCardIndex: Int? = nil
    @State private var txDetailRoute: TxDetailRoute? = nil
    /// While the opened transaction's removal runs, or its outcome is still
    /// unread, the detail must stay up: only it can say what the removal did.
    @State private var detailHoldsScreen = false
    @StateObject private var viewModel: GiftCardDetailsViewModel

    init(purchase: GiftCardPurchaseKey) {
        _viewModel = StateObject(wrappedValue: GiftCardDetailsViewModel(purchase: purchase))
    }
    
    var body: some View {
        let showsTxDetailRoute = shownTxDetailRoute != nil
        let dialog = DashUIKit.BottomSheet(
            showBackButton: $showBackButton,
            onBackButtonPressed: {
                handleBackNavigation()
            },
            isDismissalEnabled: .constant(!detailHoldsScreen),
            isCloseButtonEnabled: !detailHoldsScreen,
            fillsHeight: showsTxDetailRoute
        ) {
            if let txDetailRoute = shownTxDetailRoute {
                switch txDetailRoute.payment {
                case .transaction(let tx):
                    TXDetailVCWrapper(
                        tx: tx,
                        navigateBack: $backNavigationRequested,
                        onDismissed: {
                            showBackButton = shouldShowBackButton
                        }
                    )
                    .whenHoldingScreen { detailHoldsScreen = $0 }
                case .shielded:
                    if let item = viewModel.uiState.shieldedPayment {
                        ShieldedActivityDetailsView(item: item)
                    }
                }
            } else if let selectedCardIndex = shownCardIndex {
                GiftCardDetailsView(
                    viewModel: viewModel,
                    selectedCardIndex: selectedCardIndex,
                    backNavigationRequested: $backNavigationRequested,
                    onShowBackButton: { show in
                        showBackButton = show
                    },
                    onOpenTransaction: { transaction in
                        txDetailRoute = TxDetailRoute(
                            payment: .transaction(transaction),
                            selectedCardIndex: selectedCardIndex
                        )
                        showBackButton = true
                    },
                    onOpenShieldedPayment: {
                        txDetailRoute = TxDetailRoute(payment: .shielded, selectedCardIndex: selectedCardIndex)
                        showBackButton = true
                    }
                )
            } else {
                GiftCardPurchaseSelectionSheet(
                    merchantIcon: viewModel.uiState.merchantIcon,
                    merchantName: viewModel.uiState.merchantName,
                    provider: viewModel.uiState.provider,
                    cards: viewModel.uiState.cards,
                    isLoadingCardDetails: viewModel.uiState.isLoadingCardDetails,
                    hasBeenPollingForLongTime: viewModel.uiState.hasBeenPollingForLongTime,
                    loadingError: viewModel.uiState.loadingError,
                    orderEndedMessage: viewModel.uiState.orderEndedMessage,
                    onRetryLoading: viewModel.uiState.canRetryLoading ? { viewModel.retryLoadingCardDetails() } : nil,
                    needsSignIn: viewModel.uiState.needsSignIn,
                    onSelectCard: { index in
                        selectedCardIndex = index
                        showBackButton = true
                    }
                )
            }
        }

        Group {
            if #available(iOS 16.4, *) {
                if showsTxDetailRoute {
                    dialog
                        .presentationBackground(Color.dash.primaryBackground)
                        .presentationDetents([.large])
                        .presentationCornerRadius(32)
                        .presentationDragIndicator(.hidden)
                } else {
                    dialog
                        .presentationBackground(Color.dash.primaryBackground)
                        .selfSizingSheet(fallback: calculatedSelectionSheetHeight)
                        .presentationCornerRadius(32)
                        .presentationDragIndicator(.hidden)
                }
            } else if #available(iOS 16.0, *) {
                if showsTxDetailRoute {
                    dialog
                        .presentationDetents([.large])
                } else {
                    dialog
                        .selfSizingSheet(fallback: calculatedSelectionSheetHeight)
                }
            } else {
                dialog
            }
        }
        .background(Color.dash.primaryBackground)
        .accessibilityHidden(viewModel.uiState.showsSupportAddress)
        .overlay {
            if viewModel.uiState.showsSupportAddress {
                CardsRelaySupportAddressDialog(
                    onCopy: {
                        viewModel.showsSupportAddress = false
                        CardsRelaySupportAddressDialog.copyAddress()
                    },
                    onClose: { viewModel.showsSupportAddress = false })
            }
        }
        .onAppear {
            viewModel.startObserving()
            showBackButton = shouldShowBackButton
        }
        .onDisappear {
            viewModel.stopObserving()
        }
        .onChange(of: selectedCardIndex) { _ in
            showBackButton = shouldShowBackButton
        }
        .onChange(of: txDetailRoute?.id) { _ in
            showBackButton = shouldShowBackButton
        }
        .onChange(of: viewModel.uiState.shieldedPayment == nil) { _ in
            // Details left because their payment is gone do not come back by themselves.
            if shownTxDetailRoute == nil { txDetailRoute = nil }
        }
        .onChange(of: viewModel.uiState.cards.count) { cardsCount in
            if selectedCardIndex == nil, txDetailRoute == nil, cardsCount == 1 {
                selectedCardIndex = 0
            }
            showBackButton = shouldShowBackButton
        }
        .onChange(of: backNavigationRequested) { requested in
            guard requested else { return }
            backNavigationRequested = false
            handleBackNavigation()
        }
    }

    private var calculatedSelectionSheetHeight: CGFloat {
        // Merchant header + cards/loading + provider + paddings + bottom safe area.
        let baseHeight: CGFloat = 250
        if viewModel.uiState.cards.isEmpty {
            return baseHeight + 120
        }

        let rowHeight: CGFloat = 64
        let dividerHeight: CGFloat = 1
        let cardsCount = CGFloat(viewModel.uiState.cards.count)
        let listHeight = cardsCount * rowHeight + max(0, cardsCount - 1) * dividerHeight
        let cappedListHeight = min(listHeight, 5 * rowHeight + 4 * dividerHeight)

        return baseHeight + cappedListHeight
    }

    /// The card whose details are shown; `nil` while the list of cards or the sheet of a card being prepared is.
    /// A CardsRelay purchase has its details at once: one card per order, or the order's state until it comes.
    private var shownCardIndex: Int? {
        selectedCardIndex ?? (viewModel.uiState.isOnItsWay || viewModel.uiState.cardsRelay != nil ? 0 : nil)
    }

    /// The details of a shielded payment are open only while the card screen has that payment.
    private var shownTxDetailRoute: TxDetailRoute? {
        switch txDetailRoute?.payment {
        case .shielded: return viewModel.uiState.shieldedPayment == nil ? nil : txDetailRoute
        case .transaction, nil: return txDetailRoute
        }
    }

    private var shouldShowBackButton: Bool {
        shownTxDetailRoute != nil
    }

    private func handleBackNavigation() {
        guard !detailHoldsScreen else { return }
        if let txDetailRoute {
            selectedCardIndex = txDetailRoute.selectedCardIndex
            self.txDetailRoute = nil
            return
        }

        if selectedCardIndex != nil {
            if viewModel.uiState.cards.count > 1 {
                selectedCardIndex = nil
            } else {
                dismiss()
            }
            return
        }

        dismiss()
    }
}

private struct TxDetailRoute: Identifiable {
    enum Payment {
        case transaction(Transaction)
        /// The one the card screen has now: its status changes while the details are open.
        case shielded
    }

    let id = UUID()
    let payment: Payment
    let selectedCardIndex: Int?
}

struct TransactionDetailsSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    
    /// The transaction opened from a CoinJoin group, shown over the group.
    @State private var groupedTransaction: Transaction? = nil
    @AccessibilityFocusState private var focusedGroupRow: String?
    /// While a transaction's removal is running, or its outcome is still
    /// unread, the detail must stay up: only it can say what the removal did.
    @State private var detailHoldsScreen = false
    
    var item: TransactionListDataItem
    
    var body: some View {
        DashUIKit.BottomSheet(
            showBackButton: .constant(groupedTransaction != nil),
            onBackButtonPressed: {
                closeGroupedTransaction()
            },
            isDismissalEnabled: .constant(!detailHoldsScreen),
            isCloseButtonEnabled: !detailHoldsScreen
        ) {
            TxDetailsDestination(from: item)
        }
        .background(Color.dash.primaryBackground)
        // Reaches the SwiftUI elements, the header's Back and Close among them. A grouped
        // transaction's UIKit detail answers escape itself through `onAccessibilityEscape`.
        .accessibilityAction(.escape) {
            if groupedTransaction != nil {
                closeGroupedTransaction()
            } else if !detailHoldsScreen {
                dismiss()
            }
        }
    }
    
    @ViewBuilder
    private func TxDetailsDestination(
        from txDataItem: TransactionListDataItem
    ) -> some View {
        switch txDataItem {
        case .coinjoin(let set):
            groupedTransactionsDestination(model: set)
        case .coinjoinWithdrawal(let set):
            groupedTransactionsDestination(model: set)
        case .tx(let txItem, _):
            TXDetailVCWrapper(tx: txItem, navigateBack: .constant(false))
                .whenHoldingScreen { detailHoldsScreen = $0 }
        case .shieldedActivity(let item):
            ShieldedActivityDetailsView(item: item)
        case .platformActivity(let item):
            PlatformAddressActivityDetailsView(item: item)
        case .creditSend(let item):
            CreditSendActivityDetailsView(item: item)
        case .swapOrder(let item):
            // No Dash transaction yet: the standard screen, with what the order knows.
            TXDetailVCWrapper(swapOrder: item, navigateBack: .constant(false))
                .whenHoldingScreen { detailHoldsScreen = $0 }
        }
    }
    
    private func groupedTransactionsDestination(model: GroupedTransactions) -> some View {
        InSheetPushStack(pushed: groupedTransaction) {
            GroupedTransactionsScreen(
                model: model,
                focusedRow: $focusedGroupRow,
                onOpenTransaction: openGroupedTransaction
            )
        } pushedContent: { transaction in
            // `navigateBack` stays false: the wrapper's own dismiss would close
            // the whole sheet. Back clears `groupedTransaction` instead.
            TXDetailVCWrapper(
                tx: transaction,
                navigateBack: .constant(false),
                // Always handled here: a second escape while the detail slides out
                // must not fall through to the sheet and close it.
                onAccessibilityEscape: {
                    closeGroupedTransaction()
                    return true
                }
            )
            .whenHoldingScreen { detailHoldsScreen = $0 }
            // The table runs under the home indicator and insets its own content, so the
            // detail's colour reaches the bottom edge as the group's does.
            .ignoresSafeArea(.container, edges: .bottom)
            // A fresh detail for each transaction, should one replace another directly.
            .id(transaction.txHashHexString)
        }
    }
    
    private func openGroupedTransaction(_ transaction: Transaction) {
        // Animated here so the header's Back button comes in with the levels.
        withAnimation(.inSheetPush(reduceMotion: reduceMotion)) {
            groupedTransaction = transaction
        }
        // Cleared so that going back to the same row is a change VoiceOver acts on.
        focusedGroupRow = nil
        // After the detail is in the hierarchy, so VoiceOver reads the new screen
        // from its top.
        DispatchQueue.main.async {
            UIAccessibility.post(notification: .screenChanged, argument: nil)
        }
    }
    
    private func closeGroupedTransaction() {
        guard let closed = groupedTransaction, !detailHoldsScreen else { return }
        withAnimation(.inSheetPush(reduceMotion: reduceMotion)) {
            groupedTransaction = nil
        }
        // VoiceOver returns to the row that was opened.
        DispatchQueue.main.async {
            // Skipped when another transaction opened in the meantime.
            guard groupedTransaction == nil else { return }
            focusedGroupRow = closed.txHashHexString
        }
    }
}

extension GiftCardPurchaseKey: Identifiable {
    var id: Self { self }
}

private extension DashUIKit.TransactionView {
    /// The badge's VoiceOver label when the row has one; without it DashUIKit keeps the badge
    /// hidden from VoiceOver.
    func secondaryIconAccessibilityLabel(_ label: String?) -> Self {
        guard let label else { return self }
        return secondaryIconAccessibilityLabel(Text(verbatim: label))
    }
}

/// The route treatment of a Core transaction's History row: the icon pair and the pill.
enum HomeTransactionRoute {
    /// SF-symbol pair for an internal transfer's route: the source balance as
    /// the main icon, the destination as the corner badge. Symbols match the
    /// InternalTransferScreen cards (Core = d.circle, Shielded = shield).
    /// Core → Core self-sends return nil and keep the generic internal icon.
    static func symbols(of txItem: Transaction) -> (source: String, destination: String)? {
        switch txItem.internalTransferRoute {
        case .coreToShielded: return ("d.circle.fill", "shield.fill")
        case .shieldedToCore: return ("shield.fill", "d.circle.fill")
        case .coreToPlatform: return ("d.circle.fill", "creditcard.fill")
        case .coreToIdentity: return ("d.circle.fill", "person.crop.circle.fill")
        case .coreToCore, nil: return nil
        }
    }

    /// Route pill text for an internal transfer row ("Transparent →
    /// Platform"), shown in the small badge next to the time. Nil for plain
    /// self-sends and non-transfers.
    static func details(of txItem: Transaction) -> String? {
        // A lock paying someone else's Shielded or Platform address or
        // identity, proven, names where the money went, as the Shielded
        // history's Sent rows do; an own or undecided recipient keeps the route.
        if let recipient = txItem.assetLockRecipientAddress {
            if case .externalUnnamed? = txItem.assetLockRecipient { return recipient }
            return ShieldedActivityItem.shortAddress(recipient)
        }
        switch txItem.internalTransferRoute {
        case .coreToShielded:
            if txItem.isCoinJoinFundedTransfer {
                return String(localized: "CoinJoin → Shielded", comment: "Transfer of own mixed funds into the private shielded balance")
            }
            return String(localized: "Core → Shielded", comment: "Transfer of own funds into the private shielded balance")
        case .shieldedToCore:
            return String(localized: "Shielded → Core", comment: "Transfer of own funds from the private shielded balance back to the transparent wallet")
        case .coreToPlatform:
            return String(localized: "Core → Platform", comment: "Transfer of own funds into the Platform balance")
        case .coreToIdentity, .coreToCore, nil:
            // Identity fundings carry their purpose in the title
            // ("Identity registration"), so no route pill.
            return nil
        }
    }
}
