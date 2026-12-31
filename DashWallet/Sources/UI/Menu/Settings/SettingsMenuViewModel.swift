//  
//  Created by Andrei Ashikhmin
//  Copyright © 2024 Dash Core Group. All rights reserved.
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
import UIKit

private let logger = AppLogger(category: "settings-menu-view-model")

enum SettingsMenuNavigationDestination {
    case currencySelector
    case network
    case about
    case exportCSV
    case devnetSettings
    #if DASH_LOCALNET
    case localNetworkSettings
    #endif
}

@MainActor
class SettingsMenuViewModel: ObservableObject {
    private var cancellableBag = Set<AnyCancellable>()

    @Published var items: [MenuItemModel] = []
    @Published var navigationDestination: SettingsMenuNavigationDestination?
    @Published var advancedModeEnabled: Bool
    @Published var showAdvancedModeInfo = false
    @Published var showCSVExportActivity = false
    @Published var csvExportData: (fileName: String, file: URL)?
    @Published var showCoinJoinSweepConfirmation = false
    /// Destination-choice sheet (Dash Wallet vs Shielded). Presented
    /// instead of the plain confirmation when the shielded route is
    /// available, so this row offers the same choice as the post-sync
    /// popup rather than silently sweeping to the transparent balance.
    @Published var showCoinJoinMoveFundsSheet = false
    @Published var coinJoinSweepErrorMessage: String?
    /// Set when a network switch is refused before any teardown (today:
    /// devnet selected without a quorum URL + devnet name). Failures during
    /// the switch itself keep rendering through the lifecycle overlay's
    /// failure card, not this.
    @Published var networkSwitchErrorMessage: String?

    /// Minimum CoinJoin-account balance (duffs) worth surfacing a sweep for —
    /// below this it's un-sweepable dust/fragments, not a real denomination.
    private static let minCoinJoinSweepDuffs: UInt64 = 1000

    /// Live CoinJoin-account spendable balance (duffs) — the SDK source of
    /// truth, NOT the legacy DashSync `CoinJoinService`.
    var coinJoinLeftoverDuffs: UInt64 {
        SwiftDashSDKWalletState.shared.coinJoinBalanceDuffs
    }

    /// Whether to show the conditional "Move CoinJoin Funds" row. Gated on a
    /// finished sync as well as a leftover — see
    /// `CoinJoinMoveDestinationPolicy.menuRowAvailable`.
    var hasCoinJoinLeftover: Bool {
        CoinJoinMoveDestinationPolicy.menuRowAvailable(
            hasLeftover: coinJoinLeftoverDuffs > Self.minCoinJoinSweepDuffs,
            isChainSynced: SyncingActivityMonitor.shared.state == .syncDone)
    }

    /// Formatted leftover amount for the confirmation dialog.
    var coinJoinLeftoverFormatted: String {
        CoinJoinMoveDestinationPolicy.dashText(coinJoinLeftoverDuffs)
    }

    /// The coins, fee and payout the move confirmation was opened with; its
    /// move spends exactly these coins.
    @Published private(set) var coinJoinMoveQuote: CoinJoinMoveDestinationPolicy.MoveQuote?

    /// What the move confirmation says about `coinJoinMoveQuote`.
    var coinJoinMoveText: String { CoinJoinMoveDestinationPolicy.transparentMoveText(coinJoinMoveQuote) }
    var canMoveCoinJoin: Bool { coinJoinMoveQuote?.canMove ?? false }
    
    var networkName: String {
        return WalletEnvironment.networkDisplayName
    }
    
    var localCurrencyCode: String {
        return CurrencyExchangerObjcWrapper.localCurrencyCode
    }
    
    var isBalanceHidden: Bool {
        DWGlobalOptions.sharedInstance().balanceHidden
    }
    
    /// Effective permission from `NotificationPermissionCoordinator`: the
    /// in-app toggle and the live OS authorization combined. While the OS
    /// grant is denied the row shows off and tapping it opens the app's iOS
    /// Settings page instead of flipping a preference that can't take effect.
    @Published private var notificationPermissionState: NotificationPermissionState

    private let notificationPermissions: NotificationPermissionCoordinator

    init(notificationPermissions: NotificationPermissionCoordinator = NotificationPermissionCoordinator()) {
        self.notificationPermissions = notificationPermissions
        // The OS half of the state arrives asynchronously; until then render
        // from the in-app toggle alone.
        self.notificationPermissionState = notificationPermissions.userWantsNotifications ? .on : .offByUser
        self.advancedModeEnabled = DWGlobalOptions.sharedInstance().advancedModeEnabled
        refreshMenuItems()
        setupCoinJoinObservers()
        setupSyncStateObserver()
        setupCurrencyChangeObserver()
        refreshNotificationPermissionState()
        // The user may come back from iOS Settings with a changed grant.
        NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.refreshNotificationPermissionState()
            }
            .store(in: &cancellableBag)
        // The flag can move without this screen touching it — the first
        // funded Platform balance turns it on while Settings is open. The
        // guard keeps that the only work this does: a change made *here*
        // has already updated the row, and rebuilding the menu a second
        // time on the next main-loop turn would be pure churn.
        NotificationCenter.default.publisher(for: .advancedModeDidChange)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                let enabled = DWGlobalOptions.sharedInstance().advancedModeEnabled
                guard enabled != self.advancedModeEnabled else { return }
                self.advancedModeEnabled = enabled
                self.refreshMenuItems()
            }
            .store(in: &cancellableBag)
    }

    private func refreshNotificationPermissionState() {
        Task { [weak self] in
            guard let self else { return }
            let state = await self.notificationPermissions.effectiveState()
            if self.notificationPermissionState != state {
                self.notificationPermissionState = state
                self.refreshMenuItems()
            }
        }
    }
    
    func resetNavigation() {
        navigationDestination = nil
        showCSVExportActivity = false
        csvExportData = nil
    }
    
    private func setupCoinJoinObservers() {
        // SDK CoinJoin-account balance drives the conditional "Move CoinJoin
        // Funds" row: it appears while a leftover exists and self-removes once
        // the post-sweep balance refresh drops it below the threshold.
        SwiftDashSDKWalletState.shared.$coinJoinBalanceDuffs
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.refreshMenuItems()
            }
            .store(in: &cancellableBag)
    }
    
    /// The "Move CoinJoin Funds" row is unavailable until the chain is synced,
    /// so the list has to rebuild when that changes — otherwise the row stays
    /// hidden for the rest of the session after a sync that finished while this
    /// screen existed.
    private func setupSyncStateObserver() {
        NotificationCenter.default.publisher(for: .syncStateChangedNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.refreshMenuItems()
            }
            .store(in: &cancellableBag)
    }

    private func setupCurrencyChangeObserver() {
        NotificationCenter.default.publisher(for: Notification.Name.fiatCurrencyDidChange)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.refreshMenuItems()
            }
            .store(in: &cancellableBag)
    }
    
    private func refreshMenuItems() {
        self.items = [
            MenuItemModel(
                title: String(localized: "Local Currency",
                    comment: "Settings: row title that opens the choice of the local currency, the money such as USD or EUR used to show values."),
                subtitle: localCurrencyCode,
                icon: .custom("image.currency", maxHeight: 30),
                action: { [weak self] in
                    self?.navigationDestination = .currencySelector
                }
            ),
            notificationsMenuItem(),
            MenuItemModel(
                title: String(localized: "Network",
                    comment: "Settings: row that opens the choice of the Dash network (Mainnet or Testnet); the current one is shown under it. A noun."),
                subtitle: networkName,
                icon: .custom("image.network.monitor", maxHeight: 30),
                action: { [weak self] in
                    self?.navigationDestination = .network
                }
            ),
        ]

        // Devnet is offered by internal builds only, so its settings row does
        // not exist in a shipping one — see `WalletEnvironment.isDevnetAvailable`.
        if WalletEnvironment.isDevnetAvailable {
            items.append(
                MenuItemModel(
                    title: String(localized: "Devnet Settings", comment: "Settings: row that opens the settings of the devnet, a developer test network (internal builds only)."),
                    subtitle: String(localized: "Quorum URL, name and contract ids",
                        comment: "Settings: subtitle of the Devnet Settings row, the values it sets. Quorum URL is a technical term; ids = identifiers."),
                    icon: .custom("image.network.monitor", maxHeight: 30),
                    action: { [weak self] in
                        self?.navigationDestination = .devnetSettings
                    }
                )
            )
        }

        // The page and its row are compiled only where the local network is —
        // see `WalletEnvironment.isLocalAvailable`.
        #if DASH_LOCALNET
        items.append(
            MenuItemModel(
                title: String(localized: "Local Network Settings", comment: "Settings: row that opens the settings of the local network, a private test network on the developer's own computer (internal builds only)."),
                subtitle: String(localized: "Quorum list URL and chain label", comment: "Settings: subtitle of the Local Network Settings row, the values it sets. Quorum list URL is a technical term; chain label = a name for the local network's blockchain."),
                icon: .custom("image.network.monitor", maxHeight: 30),
                action: { [weak self] in
                    self?.navigationDestination = .localNetworkSettings
                }
            )
        )
        #endif

        items.append(
            MenuItemModel(
                title: String(localized: "About", comment: "Settings: row that opens the About screen with the app version and technical info. A noun: About the app."),
                icon: .custom("image.about", maxHeight: 30),
                action: { [weak self] in
                    self?.navigationDestination = .about
                }
            )
        )

        // Conditional migration row: only while leftover CoinJoin funds exist.
        if hasCoinJoinLeftover {
            items.append(
                MenuItemModel(
                    title: String(localized: "Move CoinJoin Funds",
                        comment: "Settings: row that moves the leftover CoinJoin mixed coins to the spendable balance. CoinJoin is no longer supported."),
                    subtitle: String(localized: "CoinJoin is no longer supported",
                        comment: "Subtitle of the Move CoinJoin Funds row (Settings and Tools). CoinJoin is the name of the old coin mixing feature."),
                    icon: .custom("image.coinjoin.menu", maxHeight: 22),
                    action: { [weak self] in
                        guard let self else { return }
                        self.presentCoinJoinMoveSurface()
                    }
                )
            )
        }
        
        #if DASHPAY
        items.append(contentsOf: [
            MenuItemModel(
                title: String(localized: "Enable Voting",
                    comment: "Settings: title of the switch that adds the Voting item, where masternode owners vote on usernames, to the More menu. A verb phrase."),
                showToggle: true,
                isToggled: VotingPrefs.shared.votingEnabled,
                action: { [weak self] in
                    VotingPrefs.shared.votingEnabled.toggle()
                    // The switch reads the item, so the items are rebuilt for it to move.
                    self?.refreshMenuItems()
                }
            )
        ])
        #endif

        // Last: it changes what other screens show rather than doing anything
        // here, so it reads as a postscript to the settings above rather than
        // one of them.
        items.append(
            MenuItemModel(
                title: String(localized: "Advanced mode", comment: "Settings: row with a switch that shows extra technical screens and options. Mode: a setting of the app."),
                icon: .custom("image.about", maxHeight: 30),
                showInfo: true,
                showToggle: true,
                isToggled: advancedModeEnabled,
                action: { [weak self] in
                    guard let self = self else { return }
                    self.setAdvancedMode(!self.advancedModeEnabled)
                },
                infoAction: { [weak self] in
                    self?.showAdvancedModeInfo = true
                }
            )
        )
    }

    // MARK: - Notifications

    /// The Notifications row. While the OS grant is denied it is not a
    /// toggle at all: a switch there would flip on under the tap and then
    /// sit lying, because nothing this screen can do changes the grant.
    /// Instead the row says where the setting lives and opens iOS Settings.
    private func notificationsMenuItem() -> MenuItemModel {
        if notificationPermissionState == .blockedBySystem {
            return MenuItemModel(
                title: String(localized: "Notifications", comment: "Settings: row title of the switch that turns the app's push notifications on or off. A noun, plural."),
                subtitle: String(localized: "Turned off in iOS Settings",
                    comment: "Settings: subtitle of the Notifications row when notifications for the app are turned off in the iOS Settings app."),
                details: String(localized: "Open Settings", comment: "Settings › Notifications row: link text that opens the iOS Settings app. A verb phrase. Keep it short."),
                icon: .custom("image.notifications", maxHeight: 30),
                action: {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                }
            )
        }
        return MenuItemModel(
            title: String(localized: "Notifications", comment: "Settings: row title of the switch that turns the app's push notifications on or off. A noun, plural."),
            icon: .custom("image.notifications", maxHeight: 30),
            showToggle: true,
            // `.awaitingAuthorization` renders like `.on`: the user's
            // toggle is on and only the OS grant is still pending.
            isToggled: notificationPermissionState == .on
                || notificationPermissionState == .awaitingAuthorization,
            action: { [weak self] in
                guard let self = self else { return }
                self.notificationPermissions.userWantsNotifications.toggle()
                // Render the flip immediately from the toggle; the OS
                // half of the state re-derives asynchronously.
                self.notificationPermissionState = self.notificationPermissions.userWantsNotifications ? .on : .offByUser
                self.refreshMenuItems()
                self.refreshNotificationPermissionState()
            }
        )
    }

    // MARK: - Advanced mode

    /// Write the flag, then announce it. The announcement is the point: the
    /// setting reaches far beyond this screen, and a consumer that only read
    /// the value when it appeared would keep showing the old state until it
    /// was rebuilt for some unrelated reason. This is also the only path that
    /// marks the preference as the user's, which retires the automatic
    /// first-funding enable for good.
    func setAdvancedMode(_ enabled: Bool) {
        guard enabled != advancedModeEnabled else { return }
        DWGlobalOptions.sharedInstance().setAdvancedModeEnabledByUser(enabled)
        advancedModeEnabled = enabled
        DWLogger.log("Settings: advanced mode \(enabled ? "enabled" : "disabled")")
        refreshMenuItems()
    }

    // MARK: - CoinJoin Sweep

    /// Sweep the leftover CoinJoin-account balance into the user's spendable
    /// balance via the shared `WalletSendService` flow (PIN → resolve own
    /// BIP44 address → sweep → balance refresh). The "Move CoinJoin Funds"
    /// row self-removes once the refreshed balance drops below the threshold.
    func performCoinJoinSweep() async {
        DWLogger.log("SettingsMenuViewModel: sweep invoked from Settings menu")
        guard let quote = coinJoinMoveQuote, quote.canMove else { return }
        do {
            _ = try await WalletSendService.shared.sweepCoinJoin(quote: quote)
        } catch {
            WalletSendService.logCoinJoinSweepFailure(error, at: "SettingsMenuViewModel: sweep", to: logger)
            // Auth-cancel is an expected no-op (nil message); a real failure
            // surfaces an alert. The row stays visible so the user can retry.
            coinJoinSweepErrorMessage = WalletSendService.coinJoinSweepUserMessage(for: error)
        }
    }

    /// Same branch as the post-sync popup
    /// (`HomeViewModel.maybeShowCoinJoinSweepDialog`): offer the destination
    /// choice whenever the shielded route is viable, and fall back to the
    /// transparent-only confirmation when it is not. A tap that races the sync
    /// state back to syncing opens neither — the row is about to disappear.
    private func presentCoinJoinMoveSurface() {
        let route = CoinJoinMoveDestinationPolicy.menuRoute(
            isChainSynced: SyncingActivityMonitor.shared.state == .syncDone,
            shieldedAvailable: CoinJoinMoveDestinationPolicy.shieldedDestinationAvailable(
                forBalanceDuffs: coinJoinLeftoverDuffs))
        switch route {
        case .destinationChoice:
            showCoinJoinMoveFundsSheet = true
        case .transparentConfirmation:
            coinJoinMoveQuote = CoinJoinMoveDestinationPolicy.transparentMoveQuote()
            showCoinJoinSweepConfirmation = true
        case nil:
            DWLogger.log("SettingsMenuViewModel: move-funds tap ignored — chain not synced")
            refreshMenuItems()
        }
    }

    // MARK: - Network Switching

    func switchToMainnet() async -> Bool {
        await switchNetwork(to: .mainnet)
    }

    func switchToTestnet() async -> Bool {
        await switchNetwork(to: .testnet)
    }

    func switchToDevnet() async -> Bool {
        await switchNetwork(to: .devnet)
    }

    func switchToLocal() async -> Bool {
        await switchNetwork(to: .local)
    }

    /// Route through the runtime's managed switch: strict teardown → rebuild
    /// with the blocking overlay window up for the whole transition. A thrown
    /// failure normally leaves the overlay in its `.failed` phase (Retry
    /// lives there), so this only reports the outcome to the settings screen
    /// — except `devnetNotConfigured`, which is thrown BEFORE the transition
    /// begins (nothing torn down, no overlay card) and therefore surfaces
    /// here as an alert.
    private func switchNetwork(to kind: WalletEnvironment.NetworkKind) async -> Bool {
        WalletLifecycleOverlayPresenter.shared.ensureActive()
        do {
            try await SwiftDashSDKWalletRuntime.shared.switchNetwork(to: kind)
            return true
        } catch SwiftDashSDKWalletRuntime.SwitchError.devnetNotConfigured {
            networkSwitchErrorMessage =
                SwiftDashSDKWalletRuntime.SwitchError.devnetNotConfigured.localizedDescription
            return false
        } catch {
            logger.error("SettingsMenuViewModel: network switch failed: \(error)")
            return false
        }
    }

    // MARK: - CSV Report Generation
    
    func generateCSVReport() async throws -> (fileName: String, file: URL) {
        try await withCheckedThrowingContinuation { continuation in
            TaxReportGenerator.generateCSVReport(
                completionHandler: { fileName, file in
                    continuation.resume(returning: (fileName, file))
                },
                errorHandler: { error in
                    continuation.resume(throwing: error)
                }
            )
        }
    }
    
    func exportCSV() async throws {
        let result = try await generateCSVReport()
        csvExportData = result
        showCSVExportActivity = true
    }
}
