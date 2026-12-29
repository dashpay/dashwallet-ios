//
//  Created by Andrei Ashikhmin
//  Copyright © 2025 Dash Core Group. All rights reserved.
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

import Combine
import DashUIKit
import SwiftDashSDK
import SwiftUI

enum MainMenuNavigationDestination {
    case explore
    case syncInfo
    case wallets
    case identities
    case security
    case settings
    case tools
    case support
    #if DASHPAY
    case voting
    #endif
    case governance
}

protocol MainMenuViewModelDelegate: AnyObject {
    func mainMenuViewModelOpenHomeScreen()
    func showPaymentsController(with pageIndex: Int)
    func showGiftCard(_ txId: Data)
}

@MainActor
class MainMenuViewModel: ObservableObject {
    
    @Published var items: [MenuItemModel] = []
    @Published var navigationDestination: MainMenuNavigationDestination?
    
    #if DASHPAY
    let dashPayReady: DWDashPayReadyProtocol?
    let dashPayModel: DWDashPayProtocol?
    let userProfileModel: CurrentUserProfileModel?
    @Published private(set) var showJoinDashpay: Bool = false
    @Published private(set) var isSyncing: Bool = false
    /// The username this wallet actually owns, or nil while it owns none.
    ///
    /// Drives the Profile entry: once a name is the user's — a plain
    /// registration, an instant companion, or a contested request that won its
    /// vote — More leads to their profile instead of offering to join.
    /// Contested labels still out for a vote are excluded by
    /// `DWCurrentUserIdentityInfo` itself, so a pending request never shows a
    /// profile that does not exist yet.
    @Published private(set) var profileUsername: String?
    /// The private balance of the wallet's identity; nil without an identity.
    @Published private(set) var identityShieldedCard: IdentityShieldedCardModel?
    /// The open "Move to Shielded" sheet.
    @Published var identityShieldedMove: IdentityShieldedMoveViewModel?
    private let identityShielded: IdentityShieldedAccountStore
    private let receivedPayments: ReceivedPrivatePayments
    #endif

    weak var delegate: MainMenuViewModelDelegate?

    private var cancellableBag = Set<AnyCancellable>()

    /// Wallets and Identities are advanced surfaces: they expose accounts,
    /// derivation and Platform identities, which is more than an ordinary user
    /// is asked to reason about. They appear only while Advanced mode is on.
    private var showsAdvancedRows: Bool {
        DWGlobalOptions.sharedInstance().advancedModeEnabled
    }

    /// The menu is built once, so without this a row toggled in Settings would
    /// not appear until something else rebuilt it.
    private func observeAdvancedMode() {
        NotificationCenter.default.publisher(for: .advancedModeDidChange)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.buildMenuSections()
            }
            .store(in: &cancellableBag)
    }

    #if DASHPAY
    init(dashPayModel: DWDashPayProtocol? = nil,
         dashPayReady: DWDashPayReadyProtocol? = nil,
         userProfileModel: CurrentUserProfileModel? = nil,
         identityShielded store: IdentityShieldedAccountStore? = nil,
         receivedPayments payments: ReceivedPrivatePayments? = nil) {
        let identityShielded = store ?? PlatformAddressSyncCoordinator.shared.identityShielded
        let receivedPayments = payments ?? PlatformAddressSyncCoordinator.shared.receivedPrivatePayments
        self.identityShielded = identityShielded
        self.receivedPayments = receivedPayments
        self.dashPayModel = dashPayModel
        self.dashPayReady = dashPayReady
        self.userProfileModel = userProfileModel
        buildMenuSections()
        observeAdvancedMode()

        userProfileModel?.$showJoinDashpay
            .receive(on: DispatchQueue.main)
            .assign(to: &$showJoinDashpay)

        userProfileModel?.$isSyncing
            .receive(on: DispatchQueue.main)
            .assign(to: &$isSyncing)

        Publishers.CombineLatest4(
            identityShielded.$scope, identityShielded.$state, identityShielded.$heldCredits, receivedPayments.$received)
            .sink { [weak self] scope, state, held, received in
                self?.showIdentityShielded(hasIdentity: scope != nil, state: state, heldCredits: held, received: received)
            }
            .store(in: &cancellableBag)

        refreshProfileUsername()
        // The same notifications the banner policy listens to: registration
        // finishing, a contest resolving in our favour, or a wallet/network
        // switch changing whose names these are.
        for name in [
            Notification.Name.DWDashPayRegistrationStatusUpdated,
            SwiftDashSDKWalletState.activeWalletDidChangeNotification,
            NSNotification.Name.DWCurrentNetworkDidChange
        ] {
            NotificationCenter.default.publisher(for: name)
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.refreshProfileUsername() }
                .store(in: &cancellableBag)
        }
    }

    func refreshProfileUsername() {
        // Only names this identity actually owns.
        //
        // `DWGlobalOptions.dashpayUsername` used to stand in for them, and it
        // cannot: it is one global value, cleared on a network change but not
        // on a wallet change, and `namesAreLoaded` is also true for an identity
        // that owns nothing. Switching between two wallets on one network then
        // showed the first wallet's username on the second wallet's profile
        // row — and opened the editor against the second wallet's identity.
        let identity = MainActor.assumeIsolated { DWCurrentUserIdentityInfo.shared.refreshedSnapshot() }
        let username = identity.usernames.first
        profileUsername = (username?.isEmpty == false) ? username : nil
    }

    /// Whether balances are hidden may have changed on another screen.
    func refreshIdentityShieldedCard() {
        showIdentityShielded(
            hasIdentity: identityShielded.scope != nil, state: identityShielded.state,
            heldCredits: identityShielded.heldCredits, received: receivedPayments.received)
    }

    func openIdentityShieldedMove() {
        identityShieldedMove = .live(store: identityShielded)
    }

    private func showIdentityShielded(
        hasIdentity: Bool, state: IdentityShieldedState, heldCredits: UInt64, received: ReceivedShieldedPayments?
    ) {
        identityShieldedCard = IdentityShieldedCardModel(
            hasIdentity: hasIdentity, state: state, heldCredits: heldCredits, received: received,
            isBalanceHidden: DWGlobalOptions.sharedInstance().balanceHidden)
    }

    func refreshJoinDashPayBanner() {
        userProfileModel?.refreshJoinDashPayBanner()
    }
    #else
    init() {
        buildMenuSections()
        observeAdvancedMode()
    }
    #endif
    
    // MARK: - Menu Building
    
    func buildMenuSections() {
        var allItems: [MenuItemModel] = []
        
        // Explore
        allItems.append(MenuItemModel(
            title: String(localized: "Explore", comment: "More menu: row title that opens the Explore section (merchants, ATMs, usernames)."),
            icon: .custom("image.explore", maxHeight: 30),
            action: { [weak self] in
                self?.navigationDestination = .explore
            }
        ))
        
        // Sync Info
        allItems.append(MenuItemModel(
            title: String(localized: "Sync Info", comment: "Menu › Sync Info: screen title. The screen lists diagnostic pages about how the wallet syncs with the Dash network."),
            icon: .system("arrow.triangle.2.circlepath"),
            action: { [weak self] in
                self?.navigationDestination = .syncInfo
            }
        ))

        if showsAdvancedRows {
            // Wallets
            allItems.append(MenuItemModel(
                title: String(localized: "Wallets", comment: "More menu: item that opens the list of wallets stored on this device."),
                icon: .custom(DashIcon.Menu.wallet.rawValue, bundle: .dashUIKit, maxHeight: 30),
                action: { [weak self] in
                    self?.navigationDestination = .wallets
                }
            ))

            // Identities — the device's Dash Platform identities (under Wallets)
            allItems.append(MenuItemModel(
                title: String(localized: "Identities",
                    comment: "More menu: item that opens the list of Dash Platform identities, the on-chain accounts behind usernames. A noun, plural."),
                icon: .custom(DashIcon.Menu.identities.rawValue, bundle: .dashUIKit, maxHeight: 30),
                action: { [weak self] in
                    self?.navigationDestination = .identities
                }
            ))
        }

        // Security
        allItems.append(MenuItemModel(
            title: String(localized: "Security", comment: "More menu: item that opens the security options (recovery phrase, PIN, biometrics). A noun."),
            icon: .custom(DashIcon.Menu.security.rawValue, bundle: .dashUIKit, maxHeight: 30),
            action: { [weak self] in
                self?.navigationDestination = .security
            }
        ))
        
        // Settings
        allItems.append(MenuItemModel(
            title: String(localized: "Settings", comment: "More menu: item that opens the app's settings. A noun."),
            icon: .custom(DashIcon.Menu.settings.rawValue, bundle: .dashUIKit, maxHeight: 30),
            action: { [weak self] in
                self?.navigationDestination = .settings
            }
        ))
        
        // Tools
        allItems.append(MenuItemModel(
            title: String(localized: "Tools", comment: "Menu: row that opens the Tools screen (key export, CSV export, logs and other utilities). Noun, plural."),
            icon: .custom(DashIcon.Menu.tools.rawValue, bundle: .dashUIKit, maxHeight: 30),
            action: { [weak self] in
                self?.navigationDestination = .tools
            }
        ))
        
        #if DASHPAY
        // Voting — between Tools and Support, where Android has it. Not an
        // advanced-mode row: a masternode owner votes whatever mode the
        // wallet is in. Behind Settings → "Enable Voting".
        if VotingPrefs.shared.votingEnabled {
            allItems.append(MenuItemModel(
                title: String(localized: "Voting",
                    comment: "More menu: row title, a noun: opens Username voting, where masternode owners vote on requested usernames. Keep it short: a menu row."),
                icon: .custom(DashIcon.Menu.voting.rawValue, bundle: .dashUIKit, maxHeight: 30),
                action: { [weak self] in
                    self?.navigationDestination = .voting
                }
            ))
        }
        #endif

        // Support
        allItems.append(MenuItemModel(
            title: String(localized: "Support", comment: "More menu: item that contacts the Dash support team. A noun."),
            icon: .custom(DashIcon.Menu.support.rawValue, bundle: .dashUIKit, maxHeight: 30),
            action: { [weak self] in
                self?.navigationDestination = .support
            }
        ))
        
        // Governance — Masternodes, the operator's tools. Advanced mode only;
        // voting moved out of it to its own row above. Not DashPay-gated:
        // Masternodes is a Core-side surface every build configuration has.
        if showsAdvancedRows {
            allItems.append(MenuItemModel(
                title: String(localized: "Governance", comment: "More menu: item that opens the Governance screen with the masternode tools."),
                icon: .system("server.rack"),
                action: { [weak self] in
                    self?.navigationDestination = .governance
                }
            ))
        }
        
        self.items = allItems
    }
    
    // MARK: - Actions

    func resetNavigation() {
        navigationDestination = nil
    }
    
}
