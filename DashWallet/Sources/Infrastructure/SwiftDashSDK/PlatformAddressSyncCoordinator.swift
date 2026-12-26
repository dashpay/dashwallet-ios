//
//  PlatformAddressSyncCoordinator.swift
//  DashWallet
//
//  Drives the SwiftDashSDK Platform L2 address sync (BLAST). Despite
//  the name collision with the old `SwiftDashSDKSPVCoordinator`, this is
//  a completely different pipeline: it polls DAPI over HTTP/gRPC for
//  Platform-layer address balances, does **not** do P2P chain sync, and
//  uses the Platform chain tip (hundreds of thousands of blocks), not
//  the L1 core chain tip (millions).
//
//  Pipeline shape — see `PlatformBalanceSyncService.swift` in the
//  SwiftExampleApp for the reference implementation this mirrors:
//
//   1. `SDK.initialize()` once per process.
//   2. `SDK(network:)` per network.
//   3. `ModelContainer` over `DashModelContainer.modelTypes`, one sqlite
//      file per network under Documents/SwiftDashSDK/Platform/<network>/.
//   4. `PlatformWalletManager.configure(sdk:, modelContainer:)`.
//   5. `SwiftDashSDKHost.start(network:)` loads the persisted
//      `ManagedPlatformWallet`; create/import paths go through the host before
//      BLAST starts.
//   6. `startPlatformAddressSync()` — spawns the tokio loop.
//   7. Subscribe to `manager.$lastPlatformAddressSyncEvent` on main,
//      filter by our wallet id, accumulate counters, compute balance
//      snapshot from `ManagedPlatformAddressWallet.addressesWithBalances()`.
//

import Combine
import Foundation
import SwiftDashSDK
import SwiftData
import UIKit

/// Decides when the app should supplement the SDK's regular shielded polling
/// with a forced pass. External same-seed spends do not produce a local
/// invalidation signal, and iOS may suspend the SDK's background timer, so a
/// bounded freshness check is required even while Core sync is caught up.
struct ShieldedSyncFreshnessPolicy {
    static let watchdogInterval: TimeInterval = 15
    static let maximumFullScanAge: TimeInterval = 90
    /// The ordinary background loop observes the SDK's caught-up cooldown.
    /// Explicit `syncShieldedNow()` requests use the SDK's `force=true` path
    /// and bypass it; attended Receive sessions use that path independently.
    static let foregroundFreshnessGrace: TimeInterval = 30

    static func shouldRefreshForWatchdog(
        now: Date,
        lastFullScanAt: Date?,
        monitoringStartedAt: Date,
        isSyncing: Bool,
        refreshInFlight: Bool
    ) -> Bool {
        guard !isSyncing, !refreshInFlight else { return false }
        let freshnessBaseline = lastFullScanAt ?? monitoringStartedAt
        return now.timeIntervalSince(freshnessBaseline) >= maximumFullScanAge
    }

    static func shouldRefreshOnForeground(
        now: Date,
        lastFullScanAt: Date?,
        monitoringStartedAt: Date,
        isSyncing: Bool,
        refreshInFlight: Bool
    ) -> Bool {
        guard !isSyncing, !refreshInFlight else { return false }
        let freshnessBaseline = lastFullScanAt ?? monitoringStartedAt
        return now.timeIntervalSince(freshnessBaseline) >= foregroundFreshnessGrace
    }
}

enum PlatformAccountAvailability: Equatable {
    case unknown
    case available
    case unavailable
}

struct PlatformAccountAvailabilityPolicy {
    static func resolve(
        hasWalletRecord: Bool,
        hasPlatformPaymentAccount: Bool
    ) -> PlatformAccountAvailability {
        guard hasWalletRecord else { return .unknown }
        return hasPlatformPaymentAccount ? .available : .unavailable
    }
}

struct PlatformSyncRearmPolicy {
    static func requiresRuntimeRearm(
        isRunning: Bool,
        hasWalletManager: Bool
    ) -> Bool {
        !isRunning || !hasWalletManager
    }
}

@MainActor
@objc(DWPlatformAddressSyncCoordinator)
public final class PlatformAddressSyncCoordinator: NSObject, ObservableObject {

    // MARK: - Singleton

    public static let shared = PlatformAddressSyncCoordinator()

    // MARK: - Logging

    fileprivate static let logger = AppLogger(category: "swift-sdk-migration.platform-address-sync-coordinator")

    // MARK: - Published state

    @Published public private(set) var isRunning: Bool = false
    @Published public private(set) var isShieldedRunning: Bool = false
    private var lifecycleGeneration: UInt64 = 0
    @Published public private(set) var runningNetwork: Network? = nil

    @Published public private(set) var isSyncing: Bool = false
    /// True for the whole Clear sequence (Rust reset → SwiftData zeroing
    /// → display wipe → loop re-arm); gates the Sync Now / Clear buttons.
    @Published public private(set) var isClearing: Bool = false
    @Published public private(set) var lastSyncTime: Date? = nil
    @Published public private(set) var lastError: String? = nil
    /// English reason for `lastError`, for the exported log: `lastError` is shown on screen, so it is localized.
    public private(set) var lastErrorLogReason: String?

    /// Startup failure of `platformAddressWallet()`, held apart from
    /// `lastError` because it outlives the events that clear it.
    ///
    /// The address wallet and the manager's Platform address sync fail
    /// independently: the sync can complete successfully while this wallet is
    /// missing, and every success clears `lastError`. Publishing the startup
    /// failure only once would let the first successful pass erase it, leaving
    /// the status screen reporting a healthy sync over address surfaces that
    /// cannot work. Kept here and re-published wherever `lastError` is cleared
    /// on success. Cleared by `clearDisplay()`, which runs on teardown, wipe
    /// and network-switch preparation — every path that invalidates the wallet
    /// this error was recorded against — and overwritten by the next start.
    private var addressWalletStartupError: String?
    /// English reason for `addressWalletStartupError`, see `lastErrorLogReason`.
    private var addressWalletStartupLogReason: String?
    @Published private(set) var platformAccountAvailability: PlatformAccountAvailability = .unknown

    @Published public private(set) var platformBalance: UInt64 = 0
    @Published public private(set) var platformBalanceState: PlatformBalanceState = .unavailable
    @Published public private(set) var shieldedBalanceState: ShieldedBalanceState = .unavailable
    @Published public private(set) var shieldedInitializationError: String?
    @Published public private(set) var shieldedRecoveryError: String?
    /// Numeric compatibility for amount calculations, gated by availability at
    /// every UI/send entry point. Unknown is never rendered as this fallback.
    public var shieldedBalance: UInt64 { shieldedBalanceState.credits ?? 0 }
    /// True while a shielded spend has been observed but its change note has
    /// not reached the local scan yet. During this window `shieldedBalance`
    /// keeps the last reliable value instead of publishing a transient zero.
    @Published public private(set) var isShieldedBalanceReconciling: Bool = false
    @Published public private(set) var activeAddressCount: Int = 0
    /// The part of `platformBalance` on the wallet's own post-quantum
    /// addresses, as the last local read found it.
    @Published public private(set) var postQuantumPlatformBalance: UInt64 = 0
    /// Balances by Platform payment account, for choosing the account a
    /// spend uses (`OwnPlatformFunds`).
    private var classicalFunds: [OwnPlatformFunds.Row] = []
    private var postQuantumFunds: [OwnPlatformFunds.Row] = []
    @Published public private(set) var derivedAddresses: [DerivedPlatformAddress] = []
    /// The wallet's own post-quantum addresses, in the same form. Only the
    /// ones whose text form the wallet has given so far; what the screens do
    /// with them is `PlatformRecipientPolicy`'s to decide.
    @Published public private(set) var derivedPostQuantumAddresses: [DerivedPlatformAddress] = []
    private var postQuantumSlots: [OwnPlatformFunds.Slot] = []
    /// The text and storage forms of the own post-quantum addresses, by
    /// hash. Rust encodes them; the stored rows carry the hash only.
    private var postQuantumForms: [Data: ManagedPlatformAddressWallet.P2pqkhAddress] = [:]
    private var postQuantumFormsLoad: Task<Void, Never>?
    /// Raised when the forms are discarded, so a read begun for the wallet
    /// selected before does not store what it returns.
    private var postQuantumFormsEpoch: UInt64 = 0
    /// The wallet gave no form for a stored address. Kept so the read that
    /// follows a load does not start the next one; a derivation clears it.
    private var postQuantumFormsIncomplete = false

    @Published public private(set) var checkpointHeight: UInt64 = 0
    @Published public private(set) var chainTipHeight: UInt64 = 0
    @Published public private(set) var lastSyncHeight: UInt64 = 0
    @Published public private(set) var lastKnownRecentBlock: UInt64 = 0
    @Published public private(set) var lastSyncBlockTime: Date? = nil

    @Published public private(set) var syncCountSinceLaunch: Int = 0
    @Published public private(set) var totalTrunkQueries: UInt32 = 0
    @Published public private(set) var totalBranchQueries: UInt32 = 0
    @Published public private(set) var totalCompactedQueries: UInt32 = 0
    @Published public private(set) var totalRecentQueries: UInt32 = 0
    @Published public private(set) var totalRecentEntries: UInt32 = 0
    @Published public private(set) var totalCompactedEntries: UInt32 = 0

    // MARK: - Main-actor-owned state

    private var sdk: SDK?
    private var walletManager: PlatformWalletManager?
    private var wallet: ManagedPlatformWallet?
    private var platformAddressWallet: ManagedPlatformAddressWallet?
    private var modelContainer: ModelContainer?

    public var swiftDataContainer: ModelContainer? { modelContainer }

    /// Read-only handle to the live SDK wallet manager plus the wallet it was
    /// started for (nil until BLAST starts). The Sync Info diagnostic screens
    /// observe the manager's published sync mirrors (`dashPaySyncIsSyncing`,
    /// `shieldedSyncIsSyncing`, …) through this; lifecycle stays owned here.
    public var platformWalletManager: PlatformWalletManager? { walletManager }
    public var activeWalletId: Data? { wallet?.walletId }

    /// The derivation of own post-quantum addresses in flight, if any.
    private var postQuantumDerivation: Task<Void, Never>?
    private var syncEventCancellable: AnyCancellable?
    private var syncStateCancellable: AnyCancellable?
    private var shieldedEventCancellable: AnyCancellable?
    private var shieldedFreshnessTask: Task<Void, Never>?
    /// Same-seed identity recovery left running by a start that did not await
    /// it (`identityRecoveryInBackground`), an awaited start's run, and asked
    /// retries. `performStop` and the wallet wipe cancel them and wait for
    /// them (`cancelAndAwaitIdentityRecovery`) before tearing anything down or
    /// deleting wallet data.
    private let identityRecoveryRuns = IdentityRecoveryRuns()
    /// Shielded-sync stops `performStop` started without waiting for them
    /// (`startShieldedStop(on:)`). The slot holds the latest one, and each
    /// stop task also waits for the one it replaced, so waiting on the slot
    /// (`awaitPendingShieldedStop`) covers every stop still in flight.
    private var pendingShieldedStop: Task<Void, Never>?
    private var shieldedMonitoringStartedAt = Date()
    private var lastFullShieldedSyncAt: Date?
    private var shieldedReconciliationTask: Task<Void, Never>?
    private var latestObservedShieldedBalance: UInt64 = 0

    /// Long-lived resolver for the shielded sub-wallet bind in `performStart`.
    /// Stored (not local) because `MnemonicResolver` hands Rust an unretained
    /// pointer, so ARC must own it across the bind — mirrors SwiftExampleApp
    /// holding one `shieldedResolver` for the app lifetime. Reads the mnemonic
    /// from the keychain silently (no biometric prompt).
    private let shieldedResolver = MnemonicResolver()
    private let shieldedBalances = ShieldedBalanceController()
    private let platformBalances = PlatformBalanceController()
    private var platformBalanceSession: PlatformBalanceController.Session?
    private var balanceObservers = Set<AnyCancellable>()
    private var shieldedPreparedManager: PlatformWalletManager?
    private var shieldedRecoveryObservers = Set<AnyCancellable>()
    private var shieldedSyncStateCancellable: AnyCancellable?
    private let networkStatus: NetworkStatusProviding = NetworkStatusService.shared
    private lazy var shieldedRecovery: ShieldedRecoveryController = ShieldedRecoveryController(
        prepare: { [weak self] in
            guard let self else { throw CancellationError() }
            try await self.prepareShieldedForRecovery()
        },
        sync: { [weak self] in
            guard let self, let manager = self.walletManager else { throw CancellationError() }
            try await manager.syncShieldedNow()
        },
        isSyncing: { [weak self] in self?.walletManager?.shieldedSyncIsSyncing ?? false },
        canPrepare: {
            guard let network = WalletEnvironment.network else { return false }
            return SwiftDashSDKWalletRuntime.shared.isCoreRuntimeReady(for: network)
        },
        shouldRefreshOnForeground: { [weak self] in
            guard let self else { return false }
            // A failed/stopped runtime still needs preparation immediately.
            guard let manager = self.walletManager, self.isShieldedRunning,
                  self.shieldedBalances.isPrepared else { return true }
            return ShieldedSyncFreshnessPolicy.shouldRefreshOnForeground(
                now: Date(), lastFullScanAt: self.lastFullShieldedSyncAt,
                monitoringStartedAt: self.shieldedMonitoringStartedAt,
                isSyncing: manager.shieldedSyncIsSyncing,
                refreshInFlight: self.shieldedRecovery.isRecovering)
        })

    // MARK: - Init

    private override init() {
        super.init()
        platformBalances.$state
            .sink { [weak self] state in
                self?.platformBalanceState = state
                self?.platformBalance = state.credits ?? 0
                if let credits = state.credits {
                    self?.enableAdvancedModeIfFunded(balance: credits)
                }
            }
            .store(in: &balanceObservers)
        shieldedBalances.$state
            .sink { [weak self] in self?.shieldedBalanceState = $0 }
            .store(in: &balanceObservers)
        Publishers.CombineLatest(shieldedBalances.$lastError, shieldedBalances.$syncStartError)
            .sink { [weak self] restoreError, startError in
                self?.shieldedInitializationError = startError ?? restoreError
            }
            .store(in: &balanceObservers)
    }

    /// Publish the selected wallet's persisted Platform amount before the
    /// pre-SPV identity discovery. This does not start or bind sync services.
    func prepareLocalPlatformState(
        manager: PlatformWalletManager, walletId: Data, network: Network
    ) {
        guard isSelectedWalletScope(walletId: walletId, network: network),
              SwiftDashSDKHost.shared.manager === manager,
              SwiftDashSDKHost.shared.runningNetwork == network,
              SwiftDashSDKHost.shared.wallet?.walletId == walletId else { return }
        let session = beginPlatformBalanceSession(manager: manager, walletId: walletId, network: network)
        let started = CFAbsoluteTimeGetCurrent()
        guard let container = SwiftDashSDKHost.shared.modelContainer else {
            let completedAtMilliseconds = Int64(Date().timeIntervalSince1970 * 1_000)
            DWLogger.log("PLATFORM-BALANCE local-read result=no-container duration_ms=0 completed_unix_ms=\(completedAtMilliseconds)")
            return
        }
        let outcome = readPlatformBalance(container: container, session: session, network: network)
        let milliseconds = Int((CFAbsoluteTimeGetCurrent() - started) * 1_000)
        let completedAtMilliseconds = Int64(Date().timeIntervalSince1970 * 1_000)
        DWLogger.log("PLATFORM-BALANCE local-read result=\(outcome.rawValue) duration_ms=\(milliseconds) completed_unix_ms=\(completedAtMilliseconds)")
    }

    private func beginPlatformBalanceSession(
        manager: PlatformWalletManager, walletId: Data, network: Network
    ) -> PlatformBalanceController.Session {
        let scope = PlatformBalanceController.Scope(walletId: walletId, network: String(network.rawValue))
        invalidatePlatformSnapshotUnless(scope: scope)
        let session = platformBalances.begin(scope: scope, owner: ObjectIdentifier(manager))
        platformBalanceSession = session
        return session
    }

    /// Restores the engine before any startup network wait or shielded pass.
    /// Also used when Platform sync is started without the runtime entry point.
    func prepareLocalShieldedState(
        manager: PlatformWalletManager,
        walletId: Data,
        network: Network
    ) async {
        guard isSelectedWalletScope(walletId: walletId, network: network) else { return }
        shieldedPreparedManager = manager
        let scope = ShieldedBalanceController.Scope(walletId: walletId, network: String(network.rawValue))
        await shieldedBalances.restore(scope: scope, owner: ObjectIdentifier(manager), bind: { [self, manager] in
            let dbPath = try SwiftDashSDKHost.shared.shieldedTreeDBPath(for: network)
            try manager.configureShielded(dbPath: dbPath)
            try manager.bindShielded(walletId: walletId, resolver: shieldedResolver)
        }) { [self, manager] in
            let state = try await ShieldedBalanceController.readLocalSnapshot(
                load: {
                    guard self.isSelectedWalletScope(walletId: walletId, network: network),
                          SwiftDashSDKHost.shared.manager === manager else { throw CancellationError() }
                    return try await manager.localShieldedBalanceSnapshot(walletId: walletId)
                },
                isBindingChange: { ($0 as? ShieldedLocalBalanceReadError) == .bindingChanged })
            switch state {
            case .unbound, .restoreIncomplete:
                throw StartError.failed("Shielded wallet restoration is incomplete")
            case .ready(let snapshot):
                guard let account = snapshot.accounts[0] else {
                    throw StartError.failed("Shielded account is not bound")
                }
                switch account.source {
                case .noHistory: return .unavailable
                case .restored: return .restored(account.spendableCredits)
                case .scannedThisSession: return .refreshed(account.spendableCredits)
                }
            }
        }
    }

    func invalidateBalancesIfSelectionChanged() {
        let selectedScope = WalletEnvironment.network.flatMap { network -> ShieldedBalanceController.Scope? in
            // Same registry mapping as `isSelectedWalletScope`: a devnet
            // selection read through testnet's key looks like "nothing
            // selected" and invalidates the snapshot that was just loaded.
            let kind = WalletEnvironment.networkKind(for: network)
            return WalletEnvironment.activeWalletId(for: kind).map {
                ShieldedBalanceController.Scope(walletId: $0, network: String(network.rawValue))
            }
        }
        shieldedBalances.invalidateUnless(scope: selectedScope)
        invalidatePlatformSnapshotUnless(scope: selectedScope.map {
            .init(walletId: $0.walletId, network: $0.network)
        })
    }

    private func invalidatePlatformSnapshotUnless(scope: PlatformBalanceController.Scope?) {
        guard platformBalances.invalidateUnless(scope: scope) else { return }
        // Selection changes precede host startup. Discard the previous receive
        // address now, even if loading the new wallet later fails or awaits.
        platformBalanceSession = nil
        activeAddressCount = 0
        derivedAddresses = []
        derivedPostQuantumAddresses = []
        postQuantumSlots = []
        discardPostQuantumForms()
    }

    /// Drops the forms read for the wallet so far, and the result of a read
    /// still under way.
    private func discardPostQuantumForms() {
        postQuantumFormsLoad?.cancel()
        postQuantumFormsLoad = nil
        postQuantumFormsEpoch &+= 1
        postQuantumForms = [:]
        postQuantumFormsIncomplete = false
    }

    /// Platform recovery must never turn a failed Core start into a periodic
    /// full runtime rebuild. Core lifecycle events own retries until it is ready.
    func startShieldedRecoveryMonitoring() {
        guard let network = WalletEnvironment.network,
              SwiftDashSDKWalletRuntime.shared.isCoreRuntimeReady(for: network) else { return }
        if shieldedRecoveryObservers.isEmpty {
            // The publisher delivers its initial value asynchronously. Seed
            // connectivity so a first online manual request is admitted now.
            shieldedRecovery.connectivityChanged(isOnline: networkStatus.isOnline)
        }
        shieldedRecovery.start(isForeground: UIApplication.shared.applicationState != .background)
        guard shieldedRecoveryObservers.isEmpty else { return }
        networkStatus.statusPublisher
            .removeDuplicates()
            .sink { [weak self] status in
                if status != .online { self?.shieldedBalances.markStale() }
                self?.shieldedRecovery.connectivityChanged(isOnline: status == .online)
            }
            .store(in: &shieldedRecoveryObservers)
        NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in self?.shieldedRecovery.foregroundChanged(isForeground: true) }
            .store(in: &shieldedRecoveryObservers)
        NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)
            .sink { [weak self] _ in self?.shieldedRecovery.foregroundChanged(isForeground: false) }
            .store(in: &shieldedRecoveryObservers)
        shieldedRecovery.$lastError
            .sink { [weak self] in self?.shieldedRecoveryError = $0 }
            .store(in: &shieldedRecoveryObservers)
    }

    func stopShieldedRecoveryMonitoring() {
        shieldedRecovery.stop()
        shieldedRecoveryObservers.removeAll()
    }

    var canRecoverShielded: Bool {
        guard let network = WalletEnvironment.network, WalletEnvironment.hasSDKWallet else { return false }
        return SwiftDashSDKWalletRuntime.shared.isCoreRuntimeReady(for: network)
    }

    @discardableResult
    func recoverShieldedNow() -> Bool {
        guard canRecoverShielded, networkStatus.isOnline else { return false }
        startShieldedRecoveryMonitoring()
        return shieldedRecovery.requestManualSync()
    }

    private func prepareShieldedForRecovery() async throws {
        // The SDK refuses `startShieldedSync` while a stop is in flight.
        await awaitPendingShieldedStop()
        // Every recovery generation bump also cancels this operation. Past a
        // cancelled wait, the generation read below is already the new one
        // and would pass `isCurrentSession`.
        try Task.checkCancellation()
        guard let recoveryNetwork = WalletEnvironment.network,
              SwiftDashSDKWalletRuntime.shared.isCoreRuntimeReady(for: recoveryNetwork) else {
            throw CancellationError()
        }
        if walletManager == nil {
            let generation = shieldedRecovery.generation
            await SwiftDashSDKWalletRuntime.shared.rearmPlatformSync { [weak self] in
                self?.shieldedRecovery.isCurrentSession(generation) == true
                    && SwiftDashSDKWalletRuntime.shared.isCoreRuntimeReady(for: recoveryNetwork)
            }
        }
        try Task.checkCancellation()
        guard let manager = walletManager, let walletId = wallet?.walletId,
              let network = runningNetwork else {
            throw StartError.failed(lastError ?? "Wallet runtime is unavailable")
        }
        guard isSelectedWalletScope(walletId: walletId, network: network) else {
            throw CancellationError()
        }
        await prepareLocalShieldedState(manager: manager, walletId: walletId, network: network)
        try Task.checkCancellation()
        guard walletManager === manager, wallet?.walletId == walletId, runningNetwork == network,
              isSelectedWalletScope(walletId: walletId, network: network) else {
            throw CancellationError()
        }
        guard shieldedPreparedManager === manager, shieldedBalances.isBound else {
            throw StartError.failed(shieldedInitializationError ?? "Shielded wallet restoration is incomplete")
        }
        if try !manager.isShieldedSyncRunning() { try manager.startShieldedSync() }
        isShieldedRunning = true
        shieldedBalances.recordSyncStarted()
    }

    /// Shared lifecycle guard: rejects an obsolete wallet/network after an
    /// await. Shielded binding/readiness is checked separately for its own loop.
    private func isSelectedWalletScope(walletId: Data, network: Network) -> Bool {
        guard WalletEnvironment.network == network else { return false }
        // The registry has a key per network kind, devnet included, so the
        // lookup goes through the shared mapping: reading devnet's wallet id
        // out of testnet's key never matches, and every Platform and shielded
        // preparation guarded by this returns early on devnet.
        let kind = WalletEnvironment.networkKind(for: network)
        return WalletEnvironment.activeWalletId(for: kind) == walletId
    }

    // MARK: - Public lifecycle (Obj-C bridge)

    @objc(startForCurrentNetwork)
    public nonisolated static func startForCurrentNetwork() {
        Task { @MainActor in
            await shared.startForCurrentNetworkMainActor()
        }
    }

    @objc(stop)
    public nonisolated static func stop() {
        Task { @MainActor in
            await shared.performStop(deletingPersistedWallet: false)
        }
    }

    /// Wipe-path entry: delete the `PersistentWallet` row from SwiftData BEFORE
    /// stopping the BLAST tokio task, so in-flight `walletNetwork(walletId:)`
    /// callbacks early-exit instead of racing the teardown. Mirrors
    /// `WalletDetailView.deleteWallet()` + `rebindWalletScopedServices()` in
    /// SwiftExampleApp. Must only be called when the wallet is actually being
    /// wiped — a plain stop/restart should use `stop()` to preserve address +
    /// balance history.
    @objc(stopForWipe)
    public nonisolated static func stopForWipe() {
        Task { @MainActor in
            await shared.performStop(deletingPersistedWallet: true)
        }
    }

    // MARK: - Public lifecycle (Swift)

    public nonisolated func start(for network: Network) {
        Task { @MainActor in
            await self.performStart(network: network)
        }
    }

    public nonisolated func stop() {
        Task { @MainActor in
            await self.performStop(deletingPersistedWallet: false)
        }
    }

    // MARK: - Public lifecycle (async)
    //
    // Used by `SwiftDashSDKWalletRuntime`'s single async lifecycle pipeline.
    // The nonisolated/objc wrappers above stay for fire-and-forget callers.

    /// `identityRecoveryInBackground`: return once the sync loops are up and
    /// leave the same-seed identity recovery running (see `performStart`)
    /// instead of awaiting its DAPI round trips.
    @MainActor
    public func startAsync(for network: Network, identityRecoveryInBackground: Bool = false) async throws {
        await performStart(network: network, identityRecoveryInBackground: identityRecoveryInBackground)
        if isRunning && runningNetwork == network {
            return
        }
        throw StartError.failed(lastError ?? "BLAST start failed")
    }

    @MainActor
    public func stopAsync(preservingRecovery: Bool = false) async {
        await performStop(deletingPersistedWallet: false, preservingRecovery: preservingRecovery)
    }

    @MainActor
    public static func stopForWipeAsync() async {
        await shared.performStop(deletingPersistedWallet: true)
    }

    /// Release the `ModelContainer` kept across `stopAsync` (see
    /// `performStop`: it is retained so persister contexts do not dangle while
    /// tokio winds down). Only the local-store reset calls this, after the
    /// host's native teardown has returned; with a manager still bound the
    /// call is refused and logged, because that manager may still write
    /// through the container.
    @MainActor
    func dropRetainedModelContainer() {
        guard walletManager == nil, shieldedPreparedManager == nil else {
            DWLogger.log("🧹 STORE-RESET container release rejected: BLAST manager still bound")
            return
        }
        modelContainer = nil
    }

    /// Cancel every identity recovery run (a start's, awaited or in the
    /// background, and asked retries) and wait until each has returned; see
    /// `IdentityRecoveryRuns.cancelAndAwait`. Asked retries are refused from
    /// now until a start binds a manager again and puts its own run in the
    /// slot. Returns which refusal this
    /// is, for `allowIdentityRecoveryRetriesAfterAFailedWipe`.
    @discardableResult
    public func cancelAndAwaitIdentityRecovery() async -> Int {
        await identityRecoveryRuns.cancelAndAwait()
    }

    /// The manager bound now, for a caller that has to tell later whether the
    /// binding changed in between.
    var boundManagerID: ObjectIdentifier? { walletManager.map(ObjectIdentifier.init) }

    /// A wipe that failed and kept the bound wallet leaves the runtime and its
    /// binding as they were, so the asked retries its cancel (`refusal`)
    /// refused may run again. The wipe goes on past a failure, so the bound
    /// wallet may be gone although the wipe failed: the manager must still
    /// hold that very wallet and its mnemonic must still be stored. They stay
    /// refused otherwise, as after a successful wipe, once the binding
    /// changed, or once a later stop or switch refused them again; a new
    /// binding allows them itself.
    func allowIdentityRecoveryRetriesAfterAFailedWipe(boundTo managerID: ObjectIdentifier?, refusal: Int) {
        guard let managerID, boundManagerID == managerID, let wallet,
              walletManager?.wallets[wallet.walletId] === wallet,
              (try? WalletStorage().listWalletIdsWithMnemonic().contains(wallet.walletId)) == true
        else { return }
        identityRecoveryRuns.allowRetries(ifStillRefusedBy: refusal)
    }

#if DASHPAY
    /// Run the same-seed identity recovery again for the bound wallet when
    /// its last run on this runtime ended without settling (Platform was
    /// down at startup), for a reader still waiting for the identity: a held
    /// DashConnect login the user asked for again, at most
    /// `IdentityRecoveryLedger.maxAskedRetries` times. Core and the Platform
    /// loop are left as they are. The run joins `identityRecoveryRuns`, so a
    /// stop cancels and waits for it as for the start's own. True when the
    /// run was queued.
    @discardableResult
    func retryIdentityRecovery() -> Bool {
        guard let manager = walletManager, SwiftDashSDKHost.shared.manager === manager,
              let wallet, let network = runningNetwork,
              let container = SwiftDashSDKHost.shared.modelContainer,
              isSelectedWalletScope(walletId: wallet.walletId, network: network),
              DWSameSeedIdentityRecoveryCoordinator.shared.mayRetry(walletId: wallet.walletId, network: network)
        else { return false }
        let generation = lifecycleGeneration
        let asked = identityRecoveryRuns.retry(stillCurrent: { [weak self] in
            guard let self else { return false }
            return lifecycleGeneration == generation && walletManager === manager
                && isSelectedWalletScope(walletId: wallet.walletId, network: network)
        }, dropped: {
            DWLogger.log("🪪 IDENT-RECOVERY [\(wallet.walletId.hexEncodedString().prefix(8))] retry a waiting login asked for was dropped before it ran")
            NotificationCenter.default.post(name: DWSameSeedIdentityRecoveryCoordinator.askedReadDroppedNotification, object: nil)
        }) {
            await DWSameSeedIdentityRecoveryCoordinator.shared.recoverIfNeeded(
                wallet: wallet, modelContainer: container, network: network, askedRetry: true)
        }
        DWLogger.log("🪪 IDENT-RECOVERY [\(wallet.walletId.hexEncodedString().prefix(8))] retry asked by a waiting login: \(asked ? "queued" : "refused, a stop or wipe is pending")")
        return asked
    }
#endif

    /// Wait until every shielded-sync stop `performStop` started has
    /// returned. The SDK's async stop cancels the loop at once, then waits up
    /// to 10 s off the main thread for a pass in flight; one that times out
    /// returns while that pass keeps running. While a stop is in flight the
    /// SDK refuses to start the loop again and to run its synchronous wallet
    /// deletion, and building a new manager blocks until the drain ends, so
    /// the callers that do any of these wait here first, as does the
    /// runtime's `fullReset` before the host teardown.
    public func awaitPendingShieldedStop() async {
        while let stop = pendingShieldedStop {
            await stop.value
            if pendingShieldedStop == stop {
                pendingShieldedStop = nil
            }
        }
    }

    /// Start stopping `manager`'s shielded sync loop without waiting for it:
    /// the SDK's async `stopShieldedSync()` cancels the loop at once and
    /// drains a pass in flight off the main thread. Never suspends.
    private func startShieldedStop(on manager: PlatformWalletManager) {
        let previous = pendingShieldedStop
        pendingShieldedStop = Task {
            await Self.stopShieldedSync(on: manager)
            await previous?.value
        }
    }

    private static func stopShieldedSync(on manager: PlatformWalletManager) async {
        let started = CFAbsoluteTimeGetCurrent()
        let result: String
        do {
            try await manager.stopShieldedSync()
            result = "ok"
            logger.info("🛡️ SHIELD :: stopped")
        } catch PlatformWalletError.shutdownIncomplete {
            result = "shutdownIncomplete"
            logger.error("🛡️ SHIELD :: stop timed out; the pass in flight keeps running")
        } catch {
            result = "error"
            logger.error("🛡️ SHIELD :: stopShieldedSync threw: \(error)")
        }
        let milliseconds = Int((CFAbsoluteTimeGetCurrent() - started) * 1000)
        // The host's shutdown line does not include this wait.
        DWLogger.log("🛡️ SHIELD stop result=\(result) in \(milliseconds)ms")
    }

    enum StartError: LocalizedError {
        case failed(String)

        var errorDescription: String? {
            switch self {
            case .failed(let message):
                return String(localized: "BLAST start failed: \(message)", comment: "Platform Sync Status error")
            }
        }
    }

    public func syncNow() async {
        guard !isSyncing else { return }

        if PlatformSyncRearmPolicy.requiresRuntimeRearm(
            isRunning: isRunning,
            hasWalletManager: walletManager != nil
        ) {
            setLastError(nil, log: nil)
            await SwiftDashSDKWalletRuntime.shared.rearmPlatformSync()
        }

        guard let manager = walletManager else {
            // A missing SDK wallet is a valid post-wipe state, not a Platform
            // sync failure. When wallet material does exist, the serialized
            // runtime re-arm above owns the concrete start error and leaves it
            // in `lastError`. A wallet that exists without a Platform Payment
            // account is handled by `platformAccountAvailability`.
            if !WalletEnvironment.hasSDKWallet {
                platformAccountAvailability = .unavailable
                setLastError(nil, log: nil)
            } else if platformAccountAvailability != .unavailable && lastError == nil {
                setLastError(String(localized: "Platform sync could not be started", comment: "Sync diagnostics"),
                             log: "Platform sync could not be started")
            }
            return
        }

        // Re-arming starts the background loop as part of binding the runtime.
        // Its seeded publisher may have flipped this while we were awaiting
        // the lifecycle queue, so do not launch a competing one-shot sync.
        guard !isSyncing else { return }

        do {
            if try !manager.isPlatformAddressSyncRunning() {
                try manager.startPlatformAddressSync()
            }
            isSyncing = true
            setLastError(addressWalletStartupError, log: addressWalletStartupLogReason)
            try await manager.syncPlatformAddressNow()
        } catch {
            isSyncing = false
            setLastError(error.localizedDescription, log: "syncPlatformAddressNow threw: \(AppLogMessage.errorSummary(error))")
            Self.logger.error("🛰️ PLATFORM-ADDR :: syncPlatformAddressNow threw: \(error)")
        }
    }

    // MARK: - Transfer

    /// Submits a Platform credit transfer to `destination`. The SDK selects
    /// the inputs (`ManagedPlatformAddressWallet.transferWithP2pqkh`) among
    /// the classical and the post-quantum addresses of the account holding
    /// the most credits; below protocol 16 it selects classical ones only.
    /// The returned `[UpdatedBalance]` rows, which never name a post-quantum
    /// address, are applied to SwiftData alongside the Rust persister.
    ///
    /// `maxFeeCredits` is the fee the confirmation showed
    /// (`preflightTransfer`'s `feeReserve`). The SDK selects the inputs
    /// again when the transfer runs; a selection that would keep more for
    /// the fee throws `PlatformWalletError.addressFeeAboveLimit` before
    /// anything is signed.
    public func transfer(
        destination: String,
        amount: UInt64,
        maxFeeCredits: UInt64
    ) async throws {
        guard isRunning,
              let addressWallet = platformAddressWallet,
              let container = modelContainer,
              let walletId = wallet?.walletId,
              let network = runningNetwork
        else { throw SendError.coordinatorNotReady }

        let recipient = try Self.outsideRecipient(bech32m: destination, isMainnet: network == .mainnet)

        let context = container.mainContext
        try refreshOwnFunds(container: container, walletId: walletId, network: network)
        guard let senderAccountIndex = OwnPlatformFunds.transferAccount(
            classical: classicalFunds, postQuantum: postQuantumFunds)
        else { throw SendError.noFundedAddress }

        let signer = KeychainSigner(
            modelContainer: container,
            network: network)

        Self.logger.info(
            "🛰️ PLATFORM-SEND :: → \(destination) :: amount=\(amount, privacy: .private) account=\(senderAccountIndex)")

        // No change routing since the SDK's credit-balance transfer model:
        // the Rust auto-selector partially consumes the last input and the
        // surplus stays on the source address (no change output exists).
        let updated = try await addressWallet.transferWithP2pqkh(
            accountIndex: senderAccountIndex,
            destinations: [PlatformAddressDestinationCredit(destination: recipient, credits: amount)],
            maxFeeCredits: maxFeeCredits,
            signer: signer)

        applyUpdatedBalances(updated, walletId: walletId, context: context)

        Task { await self.syncNow() }
    }

    /// Preflight of `transfer(destination:amount:maxFeeCredits:)`, from the
    /// account it spends: whether the SDK can fund `amount` to `destination`,
    /// the fee it would keep on top, and the most it could send there. The
    /// SDK counts the classical and the post-quantum addresses; nothing is
    /// signed.
    public func preflightTransfer(
        destination: String,
        amount: UInt64
    ) async throws -> ManagedPlatformAddressWallet.TransferPreflight {
        guard isRunning,
              let addressWallet = platformAddressWallet,
              let container = modelContainer,
              let walletId = wallet?.walletId,
              let network = runningNetwork
        else { throw SendError.coordinatorNotReady }
        let recipient = try Self.outsideRecipient(bech32m: destination, isMainnet: network == .mainnet)
        try refreshOwnFunds(container: container, walletId: walletId, network: network)
        guard let accountIndex = OwnPlatformFunds.transferAccount(
            classical: classicalFunds, postQuantum: postQuantumFunds)
        else { throw SendError.noFundedAddress }
        return try await addressWallet.preflightTransferWithP2pqkh(
            accountIndex: accountIndex,
            destinations: [PlatformAddressDestinationCredit(destination: recipient, credits: amount)],
            signer: KeychainSigner(modelContainer: container, network: network))
    }

    /// The destination of a transfer to someone else's address: any Platform
    /// address type except P2SH, for the given network only. The address
    /// types the network credits are `PlatformRecipientPolicy`'s to judge.
    static func outsideRecipient(bech32m: String, isMainnet: Bool) throws -> PlatformAddressDestination {
        guard case .platform? = DashAddressClassifier.classifyBech32m(bech32m, isMainnet: isMainnet),
              let storageBytes = try? PlatformAddressText.storageBytes(fromBech32m: bech32m.lowercased())
        else { throw SendError.invalidDestination }
        // Storage type byte 0x01 = P2SH.
        guard storageBytes.first != 1 else { throw SendError.p2shNotSupported }
        return PlatformAddressDestination(storageBytes: storageBytes)
    }

    /// Reads both address types' balances again, so a spend chooses its
    /// account from the rows as they are now. Every spend helper reads them
    /// before its SDK call, so a failed read is a `SendError`: the
    /// coordinator counts every `SendError` as proof that nothing was sent.
    private func refreshOwnFunds(container: ModelContainer, walletId: Data, network: Network) throws {
        let read: PlatformBalanceReader.Snapshot?
        do {
            read = try PlatformBalanceReader.read(container: container, walletId: walletId, network: network)
        } catch {
            DWLogger.log("Platform address read failed before a spend (\(type(of: error)))")
            throw SendError.addressesUnreadable
        }
        guard let snapshot = read else {
            classicalFunds = []
            postQuantumFunds = []
            return
        }
        classicalFunds = snapshot.classical
        postQuantumFunds = snapshot.postQuantum
    }

    /// Account the Platform → Core withdrawal and its preflight use
    /// (`OwnPlatformFunds.withdrawalAccount`). Throws when the wallet has no
    /// Platform address at all.
    private func withdrawalAccountIndex(
        container: ModelContainer, walletId: Data, network: Network
    ) throws -> UInt32 {
        try refreshOwnFunds(container: container, walletId: walletId, network: network)
        guard let account = OwnPlatformFunds.withdrawalAccount(
            classical: classicalFunds, postQuantum: postQuantumFunds)
        else { throw SendError.noFundedAddress }
        return account
    }

    /// Apply the FFI-reported per-address balances to the rows of the wallet
    /// that spent (two wallets can hold the same address) — idempotent
    /// with the Rust persister callback; keeps @Query-bound rows fresh even
    /// if the callback ordering ever changes.
    private func applyUpdatedBalances(
        _ updated: [ManagedPlatformAddressWallet.UpdatedBalance],
        walletId: Data,
        context: ModelContext
    ) {
        for entry in updated {
            let entryHash = entry.hash
            let descriptor = FetchDescriptor<PersistentPlatformAddress>(
                predicate: #Predicate { $0.addressHash == entryHash && $0.walletId == walletId })
            guard let row = try? context.fetch(descriptor).first else { continue }
            row.balance = entry.balance
            row.nonce = entry.nonce
            row.isUsed = true
            row.lastUpdated = Date()
        }
        try? context.save()
    }

    // MARK: - Core ↔ Platform balance movement

    /// SDK-owned affordability preflight for Platform Payment → Shielded.
    ///
    /// The Platform balance shown by this coordinator is the sum of every
    /// address of both types, but one shield spends only the addresses the
    /// Rust wallet selects among them. Keep that selection rule in the SDK
    /// and expose its exact result to the internal-transfer UI instead of
    /// reimplementing it from `derivedAddresses` here. A post-quantum address
    /// counts with the balance the last sync pass proved for it; below
    /// protocol 16 the SDK counts classical addresses only.
    public func preflightShield(
        paymentAccount: UInt32 = 0
    ) async throws -> PlatformWalletManager.ShieldedShieldPreflight {
        guard isRunning,
              let manager = walletManager,
              let walletId = wallet?.walletId
        else { throw SendError.coordinatorNotReady }

        return try await manager.shieldedShieldPreflightWithP2pqkh(
            walletId: walletId,
            paymentAccount: paymentAccount)
    }

    /// Preflight of a Platform → Core withdrawal of exactly `amountCredits`
    /// from the account `withdrawToCore` spends, at the Core fee rate
    /// `withdrawToCore` pays (`WithdrawalCoreFee.ratePerByte`).
    /// `amountCredits` is what leaves Platform: the Core fee comes out of it.
    /// The SDK chooses the paying addresses among both types and reserves the
    /// transition fee; an amount it cannot withdraw comes back with `canWithdraw == false`,
    /// the SDK's reason and, where it could compute them, the smallest and
    /// largest such amount.
    public func preflightWithdrawal(
        amountCredits: UInt64
    ) async throws -> ManagedPlatformAddressWallet.WithdrawalPreflight {
        guard isRunning,
              let addressWallet = platformAddressWallet,
              let container = modelContainer,
              let walletId = wallet?.walletId,
              let network = runningNetwork
        else { throw SendError.coordinatorNotReady }
        let accountIndex = try withdrawalAccountIndex(
            container: container, walletId: walletId, network: network)
        return try await addressWallet.preflightWithdrawalWithP2pqkh(
            accountIndex: accountIndex,
            amountCredits: amountCredits,
            coreFeePerByte: WithdrawalCoreFee.ratePerByte,
            signer: KeychainSigner(modelContainer: container, network: network))
    }

    /// Platform → Core withdrawal of `amountCredits` to `coreAddress` at the
    /// Core fee rate `WithdrawalCoreFee.ratePerByte`. `amountCredits` is
    /// what leaves Platform; the Core fee comes out of it, so `coreAddress`
    /// receives `amountCredits − WithdrawalCoreFee.feeCredits`. The SDK
    /// chooses the paying addresses among both types and reserves the
    /// transition fee on top of the amount; an amount the account cannot
    /// meet throws before anything is signed. `maxFeeCredits` is the
    /// transition fee the confirmation was shown for
    /// (`preflightWithdrawal`'s `estimatedFee`): a plan that would keep more
    /// throws `PlatformWalletError.addressFeeAboveLimit` before anything is
    /// signed. The L1 payout arrives asynchronously once the chain processes
    /// the withdrawal.
    public func withdrawToCore(
        amountCredits: UInt64,
        address coreAddress: String,
        maxFeeCredits: UInt64
    ) async throws {
        guard isRunning,
              let addressWallet = platformAddressWallet,
              let container = modelContainer,
              let walletId = wallet?.walletId,
              let network = runningNetwork
        else { throw SendError.coordinatorNotReady }
        let context = container.mainContext
        let accountIndex = try withdrawalAccountIndex(
            container: container, walletId: walletId, network: network)
        let signer = KeychainSigner(modelContainer: container, network: network)

        Self.logger.info(
            "🛰️ PLATFORM-WITHDRAW :: amount=\(amountCredits, privacy: .private) account=\(accountIndex)")

        let updated = try await addressWallet.withdrawWithP2pqkh(
            accountIndex: accountIndex,
            coreAddress: coreAddress,
            amountCredits: amountCredits,
            coreFeePerByte: WithdrawalCoreFee.ratePerByte,
            maxFeeCredits: maxFeeCredits,
            signer: signer)

        applyUpdatedBalances(updated, walletId: walletId, context: context)
        Task { await self.syncNow() }
    }

    /// Fund the wallet's own Platform balance from the Core L1 balance via an
    /// asset lock (funding type 4, `AssetLockAddressTopUp`). The lock carries
    /// a static reserve on top of `recipientAmountDuffs`; the requested amount
    /// is paid explicitly to one own Platform address and the reserve remainder
    /// is returned to a second own Platform address.
    public func fundFromCore(
        recipientAmountDuffs: UInt64,
        lockValueDuffs: UInt64,
        maxFeeDuffs: UInt64,
        onAssetLockBuilt: AssetLockBuiltHandler? = nil
    ) async throws {
        let env = try resolveFundEnvironment(recipientAmountDuffs: recipientAmountDuffs)
        let signer = KeychainSigner(modelContainer: env.container, network: env.network)

        Self.logger.info(
            "🛰️ PLATFORM-FUND :: core → platform recipient=\(recipientAmountDuffs, privacy: .private) lock=\(lockValueDuffs, privacy: .private) account=\(env.accountIndex)")

        let updated = try await expectingOwnCredits(
            env, recipientAmountDuffs: recipientAmountDuffs, lockValueDuffs: lockValueDuffs
        ) {
            switch env.recipients {
            case .classical(let recipients):
                try await env.addressWallet.fundFromAssetLock(
                    amountDuffs: lockValueDuffs,
                    fundingAccountIndex: 0,
                    platformAccountIndex: env.accountIndex,
                    recipients: recipients,
                    signer: signer,
                    onAssetLockBuilt: onAssetLockBuilt,
                    maxFeeDuffs: maxFeeDuffs)
            case .postQuantum(let destinations):
                try await env.addressWallet.fundFromAssetLock(
                    amountDuffs: lockValueDuffs,
                    fundingAccountIndex: 0,
                    platformAccountIndex: env.accountIndex,
                    destinations: destinations,
                    signer: signer,
                    onAssetLockBuilt: onAssetLockBuilt,
                    maxFeeDuffs: maxFeeDuffs)
            }
        }

        applyUpdatedBalances(updated, walletId: env.walletId, context: env.container.mainContext)
        await ShieldedTxLookup.shared.refresh(reason: "platform-fund-completed")
        Task { await self.syncNow() }
    }

    /// Resume a stuck Core → Platform funding whose asset lock is committed
    /// on-chain (Broadcast/IS-locked/CL-locked) but whose address-funding
    /// state transition never landed. Sibling of `fundFromCore` — picks up
    /// the existing outpoint instead of building (and stranding) a second
    /// lock. See `ShieldedTransferCoordinator.resumeAssetLock` for the same
    /// pattern on the shielded route.
    public func resumeFundFromCore(
        outPointTxid: Data,
        outPointVout: UInt32,
        recipientAmountDuffs: UInt64
    ) async throws {
        let env = try resolveFundEnvironment(recipientAmountDuffs: recipientAmountDuffs)
        let signer = KeychainSigner(modelContainer: env.container, network: env.network)

        Self.logger.info("🛰️ PLATFORM-FUND :: resume core → platform vout=\(outPointVout)")

        // Recorded again: the resume credits the own addresses that are next
        // now, and the first try's records may be too old.
        let lock = try? AssetLockRecoveryService.persistedLock(
            txidWire: outPointTxid, vout: outPointVout, in: env.container.mainContext)
        let updated = try await expectingOwnCredits(
            env, recipientAmountDuffs: recipientAmountDuffs,
            lockValueDuffs: lock.flatMap { UInt64(exactly: $0.amountDuffs) }
        ) {
            switch env.recipients {
            case .classical(let recipients):
                try await env.addressWallet.resumeFundFromAssetLock(
                    outPointTxid: outPointTxid,
                    outPointVout: outPointVout,
                    platformAccountIndex: env.accountIndex,
                    recipients: recipients,
                    signer: signer)
            case .postQuantum(let destinations):
                try await env.addressWallet.resumeFundFromAssetLock(
                    outPointTxid: outPointTxid,
                    outPointVout: outPointVout,
                    platformAccountIndex: env.accountIndex,
                    destinations: destinations,
                    signer: signer)
            }
        }

        applyUpdatedBalances(updated, walletId: env.walletId, context: env.container.mainContext)
        await ShieldedTxLookup.shared.refresh(reason: "platform-fund-resume-completed")
        Task { await self.syncNow() }
    }

    /// Runs a Core → Platform top-up with what it credits to the wallet's own
    /// addresses recorded first, so the history does not show it as received.
    private func expectingOwnCredits<Result>(
        _ env: FundFromCoreEnvironment, recipientAmountDuffs: UInt64, lockValueDuffs: UInt64?,
        _ payment: () async throws -> Result
    ) async throws -> Result {
        try await PlatformAddressActivityDAO.shared.expecting(
            OwnPlatformCredit.coreTopUp(
                recipient: env.recipientAddress, remainder: env.remainderAddress,
                recipientAmountDuffs: recipientAmountDuffs, lockValueDuffs: lockValueDuffs),
            walletId: env.walletId, networkRaw: env.network.platformLedgerKey, payment)
    }

    /// Shared readiness + recipient resolution for `fundFromCore` /
    /// `resumeFundFromCore`: one own address receives the requested amount
    /// explicitly, and a second own address receives the remainder/change.
    private func resolveFundEnvironment(
        recipientAmountDuffs: UInt64
    ) throws -> FundFromCoreEnvironment {
        guard isRunning,
              let addressWallet = platformAddressWallet,
              let container = modelContainer,
              let walletId = wallet?.walletId,
              let network = runningNetwork
        else { throw SendError.coordinatorNotReady }

        let recipientCredits = recipientAmountDuffs.multipliedReportingOverflow(by: 1000)
        guard recipientAmountDuffs > 0, !recipientCredits.overflow else {
            throw SendError.invalidAmount
        }

        if try PlatformRecipientPolicy.ownFundingType(verifiedVersion: verifiedProtocolVersion).get() == .postQuantum {
            guard let recipient = postQuantumForm(of: derivedPostQuantumAddresses.nextReceiveAddress),
                  let remainderSlot = OwnPlatformFunds.remainderSlot(among: postQuantumSlots, recipient: recipient.hash),
                  let remainder = postQuantumForms[remainderSlot.hash]
            else { throw SendError.noPlatformReceiveAddress }
            return FundFromCoreEnvironment(
                addressWallet: addressWallet,
                container: container,
                walletId: walletId,
                network: network,
                accountIndex: remainderSlot.accountIndex,
                recipientAddress: recipient.bech32m,
                remainderAddress: remainder.bech32m,
                recipients: .postQuantum([
                    PlatformAddressDestinationFunding(
                        destination: recipient.destination, credits: recipientCredits.partialValue),
                    PlatformAddressDestinationFunding(destination: remainder.destination, credits: nil),
                ]))
        }

        let addressPair = try Self.resolveCoreToPlatformAddressPair(from: derivedAddresses)

        let recipient = ManagedPlatformAddressWallet.FundFromAssetLockRecipient(
            addressType: 0,
            hash: addressPair.recipient.hash,
            credits: recipientCredits.partialValue)
        let remainder = ManagedPlatformAddressWallet.FundFromAssetLockRecipient(
            addressType: 0,
            hash: addressPair.remainder.hash,
            credits: nil)
        return FundFromCoreEnvironment(
            addressWallet: addressWallet,
            container: container,
            walletId: walletId,
            network: network,
            accountIndex: addressPair.remainder.row.accountIndex,
            recipientAddress: addressPair.recipient.row.address,
            remainderAddress: addressPair.remainder.row.address,
            recipients: .classical([recipient, remainder]))
    }

    // MARK: - Paying for an identity

    /// The Platform payment account an identity top-up or registration spends
    /// from, by the balances last read. `nil` when no address holds credits.
    var fundingAccountIndex: UInt32? {
        OwnPlatformFunds.transferAccount(classical: classicalFunds, postQuantum: postQuantumFunds)
    }

    /// Refreshes the balances after an identity was paid for from the
    /// wallet's own addresses: the SDK call returns none of them.
    func syncAfterIdentityFunding() {
        Task { await syncNow() }
    }

    // MARK: - Own addresses by protocol version (docs/adr/0103)

    /// The protocol version the network proved, or `nil` until it has.
    /// A local read of what the SDK has already proved, no query.
    var verifiedProtocolVersion: UInt32? {
        (try? sdk?.protocolVersionInfo())?.verifiedVersion
    }

    private func postQuantumForm(
        of address: DerivedPlatformAddress?
    ) -> ManagedPlatformAddressWallet.P2pqkhAddress? {
        guard let address else { return nil }
        return postQuantumForms.values.first { $0.bech32m == address.address }
    }

    /// The addresses the Receive screen shows for the Platform balance.
    func ownReceiveAddresses(verifiedVersion: UInt32?) -> PlatformRecipientPolicy.OwnReceiveAddresses {
        PlatformRecipientPolicy.ownReceiveAddresses(
            verifiedVersion: verifiedVersion,
            classical: derivedAddresses.nextReceiveAddress?.address,
            postQuantum: derivedPostQuantumAddresses.nextReceiveAddress?.address)
    }

    /// An own address a payment into the Platform balance credits.
    struct OwnFundingAddress: Equatable {
        let bech32m: String
        /// The storage bytes: the type byte and the hash.
        let storageBytes: Data
        let type: PlatformRecipientPolicy.OwnAddressType
    }

    /// The own address to credit on a network at `verifiedVersion`. Throws
    /// `PlatformRecipientPolicy.OwnFundingRefusal.versionUnknown` while the version is
    /// unknown, and `SendError.noPlatformReceiveAddress` when the wallet has
    /// no address of the type yet.
    func ownFundingAddress(verifiedVersion: UInt32?) throws -> OwnFundingAddress {
        switch try PlatformRecipientPolicy.ownFundingType(verifiedVersion: verifiedVersion).get() {
        case .classical:
            guard let address = derivedAddresses.nextReceiveAddress?.address, !address.isEmpty,
                  let storageBytes = AddressTransformer.parseBech32mAddress(address), storageBytes.count == 21
            else { throw SendError.noPlatformReceiveAddress }
            return OwnFundingAddress(bech32m: address, storageBytes: storageBytes, type: .classical)
        case .postQuantum:
            guard let form = postQuantumForm(of: derivedPostQuantumAddresses.nextReceiveAddress)
            else { throw SendError.noPlatformReceiveAddress }
            return OwnFundingAddress(
                bech32m: form.bech32m, storageBytes: form.destination.storageBytes, type: .postQuantum)
        }
    }

    var canClearLocalState: Bool {
        guard !isClearing, !isSyncing, let manager = walletManager,
              SwiftDashSDKHost.shared.manager === manager, modelContainer != nil,
              let session = platformBalanceSession, let network = runningNetwork else { return false }
        return wallet?.walletId == session.scope.walletId
            && platformBalances.isCurrent(session)
            && isSelectedWalletScope(walletId: session.scope.walletId, network: network)
    }

    /// Full local wipe of the platform-address sync state — the Sync Info
    /// screen's "Clear" button. Ported from the SwiftExampleApp
    /// `PlatformBalanceSyncService.clearLocalState` contract:
    ///
    /// 1. Reset the Rust-owned incremental-sync watermark FIRST
    ///    (`resetPlatformAddressSyncState`) — without this, the in-memory
    ///    watermark survives and the next Sync Now resumes incrementally
    ///    (Recent queries only) instead of the full trunk/branch rescan.
    ///    Fail closed: on error, surface it and keep the current display
    ///    rather than showing a false "cleared" state.
    /// 2. Zero the volatile balance/sync fields of this network's
    ///    `PersistentPlatformAddress` rows IN PLACE — never delete them:
    ///    they are durable derivation state the rescan upserts against
    ///    (the balance callback skips rows it can't find, and no
    ///    in-session sync re-emits them).
    /// 3. Delete the network's `PersistentPlatformAddressesSyncState`
    ///    watermark rows outright — pure volatile state, recreated by
    ///    the next sync.
    /// 4. Clear the published display, then re-arm the background loop
    ///    (the Rust reset deliberately leaves it stopped).
    public func clearLocalState() async {
        guard !isClearing else { return }
        guard let manager = walletManager, SwiftDashSDKHost.shared.manager === manager,
              let container = modelContainer, let session = platformBalanceSession,
              wallet?.walletId == session.scope.walletId,
              let network = runningNetwork,
              platformBalances.isCurrent(session),
              isSelectedWalletScope(walletId: session.scope.walletId, network: network) else {
            // Local restoration can precede BLAST. A display-only clear here
            // would resurrect the untouched cache as soon as BLAST starts.
            setLastError(String(localized: "Start Platform sync before clearing its local state", comment: "Platform Clear requires a bound wallet"),
                         log: "clear requested before Platform sync bound a wallet")
            return
        }
        isClearing = true
        defer { isClearing = false }

        do {
            try await manager.resetPlatformAddressSyncState()
        } catch {
            setLastError(
                String(localized: "Failed to reset platform-address sync state: \(error.localizedDescription)", comment: "Sync diagnostics"),
                log: "resetPlatformAddressSyncState failed: \(AppLogMessage.errorSummary(error))")
            Self.logger.error("🛰️ PLATFORM-ADDR :: clear reset failed: \(error)")
            return
        }

        // A wallet/network switch can finish while the native reset awaits.
        // Its destination must never be cleared by this outgoing operation.
        guard walletManager === manager, SwiftDashSDKHost.shared.manager === manager,
              wallet?.walletId == session.scope.walletId, runningNetwork == network,
              platformBalances.isCurrent(session),
              isSelectedWalletScope(walletId: session.scope.walletId, network: network) else { return }
        isRunning = false // The successful native reset leaves its loop stopped.

        do {
            let context = container.mainContext
            let networkRaw = network.rawValue
            // Match local restoration: missing network metadata belongs to
            // this network-specific container and must be cleared as well.
            let wallets = try context.fetch(FetchDescriptor<PersistentWallet>(
                predicate: #Predicate { $0.networkRaw == networkRaw || $0.networkRaw == nil }))
            let walletIds = Set(wallets.map(\.walletId))
            let addresses = try context.fetch(FetchDescriptor<PersistentPlatformAddress>())
            for row in addresses where walletIds.contains(row.walletId) {
                row.balance = 0
                row.nonce = 0
                row.isUsed = false
                row.firstSeenHeight = 0
                row.lastSeenHeight = 0
                row.lastUpdated = Date()
            }
            // The reset keeps these rows, which hold the addresses and which
            // of them were used, and leaves their proven state to the host.
            let postQuantumRows = try context.fetch(FetchDescriptor<PersistentPlatformP2pqkhAddress>(
                predicate: #Predicate { $0.networkRaw == networkRaw }))
            for row in postQuantumRows where walletIds.contains(row.walletId) {
                row.clearProvenState()
            }
            let syncStates = try context.fetch(FetchDescriptor<PersistentPlatformAddressesSyncState>())
            for row in syncStates where row.networkRaw == networkRaw {
                context.delete(row)
            }
            try context.save()
        } catch {
            setLastError(
                String(localized: "Failed to clear persisted platform-address state: \(error.localizedDescription)", comment: "Sync diagnostics"),
                log: "clear persisted platform-address state failed: \(AppLogMessage.errorSummary(error))")
            Self.logger.error("🛰️ PLATFORM-ADDR :: clear persist failed: \(error)")
            return
        }

        detachPlatformSubscriptions()
        clearDisplay(preservingShieldedBalance: true)
        if let walletId = wallet?.walletId, let network = runningNetwork {
            subscribeToPlatformUpdates(manager: manager, walletId: walletId, network: network)
            if let clearedSession = platformBalanceSession {
                // The successful local clear establishes a known zero even
                // offline; do not wait for a network pass to publish it.
                readPlatformBalance(container: container, session: clearedSession, network: network)
            }
        }

        do {
            try manager.startPlatformAddressSync()
            isRunning = true
        } catch {
            isRunning = false
            setLastError(
                String(localized: "startPlatformAddressSync failed after clear: \(error.localizedDescription)", comment: "Platform Sync Status error: the SDK call that failed, then its error"),
                log: "startPlatformAddressSync failed after clear: \(AppLogMessage.errorSummary(error))")
            Self.logger.error("🛰️ PLATFORM-ADDR :: post-clear restart failed: \(error)")
        }
    }

    /// Cancel every subscription/task that writes the published mirrors. Pure
    /// Swift-side teardown (no FFI call), so it is safe to run ahead of the
    /// serialized stop — `performStop` and `prepareForNetworkSwitch` share it
    /// rather than keeping two lists of cancellables in step by hand.
    private func detachPlatformSubscriptions() {
        syncEventCancellable?.cancel()
        syncEventCancellable = nil
        syncStateCancellable?.cancel()
        syncStateCancellable = nil
        platformBalances.detach()
        platformBalanceSession = nil
        isSyncing = false
    }

    private func detachSyncSubscriptions() {
        detachPlatformSubscriptions()
        shieldedEventCancellable?.cancel()
        shieldedEventCancellable = nil
        shieldedSyncStateCancellable?.cancel()
        shieldedSyncStateCancellable = nil
        shieldedFreshnessTask?.cancel()
        shieldedFreshnessTask = nil
        lastFullShieldedSyncAt = nil
    }

    /// Drop the outgoing network's Platform and Shielded balances the moment a
    /// network switch is requested, ahead of the runtime's serialized stop.
    ///
    /// `performStop` only runs once the lifecycle queue reaches it, and BLAST /
    /// shielded events from the previous network keep repainting the mirrors
    /// until then — so the home screen would otherwise show the old network's
    /// funds for the whole transition.
    public func prepareForNetworkSwitch() {
        lifecycleGeneration &+= 1
        // Stop the background identity recovery at its next network step; the
        // switch's teardown (`performStop`) waits for it to finish.
        identityRecoveryRuns.cancel()
        isShieldedRunning = false
        stopShieldedRecoveryMonitoring()
        detachSyncSubscriptions()
        clearDisplay()
    }

    /// Clear the UI counters/display without tearing down the sync loop.
    public func clearDisplay(
        preservingShieldedBalance: Bool = false, preservingPlatformBalance: Bool = false
    ) {
        shieldedReconciliationTask?.cancel()
        shieldedReconciliationTask = nil
        if !preservingPlatformBalance {
            platformBalances.clear()
            platformBalanceSession = nil
            activeAddressCount = 0
            derivedAddresses = []
            derivedPostQuantumAddresses = []
            postQuantumSlots = []
            postQuantumPlatformBalance = 0
            classicalFunds = []
            postQuantumFunds = []
        }
        if !preservingShieldedBalance { shieldedBalances.clear() }
        latestObservedShieldedBalance = shieldedBalance
        isShieldedBalanceReconciling = false
        checkpointHeight = 0
        chainTipHeight = 0
        lastSyncHeight = 0
        lastKnownRecentBlock = 0
        lastSyncBlockTime = nil
        lastSyncTime = nil
        setLastError(nil, log: nil)
        addressWalletStartupError = nil
        addressWalletStartupLogReason = nil
        syncCountSinceLaunch = 0
        totalTrunkQueries = 0
        totalBranchQueries = 0
        totalCompactedQueries = 0
        totalRecentQueries = 0
        totalRecentEntries = 0
        totalCompactedEntries = 0
    }

    // MARK: - Main-actor work

    private func startForCurrentNetworkMainActor() async {
        guard let network = resolveCurrentNetwork() else {
            Self.logger.info("🛰️ PLATFORM-ADDR :: skipping start — unsupported network")
            return
        }
        await performStart(network: network)
    }

    private func performStart(network: Network, identityRecoveryInBackground: Bool = false) async {
        if let manager = walletManager, let walletId = wallet?.walletId,
           runningNetwork == network, SwiftDashSDKHost.shared.manager === manager,
           isSelectedWalletScope(walletId: walletId, network: network) {
            // Platform owns only its own loop. A retry must not stop healthy
            // Shielded, DashPay or DPNS services sharing this manager.
            do {
                if try !manager.isPlatformAddressSyncRunning() { try manager.startPlatformAddressSync() }
                isRunning = true
                setLastError(addressWalletStartupError, log: addressWalletStartupLogReason)
            } catch {
                isRunning = false
                setLastError(
                    String(localized: "startPlatformAddressSync failed: \(error.localizedDescription)", comment: "Platform Sync Status error: the SDK call that failed, then its error"),
                    log: "startPlatformAddressSync failed: \(AppLogMessage.errorSummary(error))")
            }
            shieldedRecovery.request(forceSync: false)
            return
        }

        if walletManager != nil {
            await performStop(deletingPersistedWallet: false)
        }
        lifecycleGeneration &+= 1
        let generation = lifecycleGeneration
#if DASHPAY
        // A wipe drains the recovery runs without a new generation: one that
        // drains them from here on keeps this start from putting a run in
        // the slot (`startBoundRun`), whenever the start reaches it.
        let recoveryAdmission = identityRecoveryRuns.refusals
#endif
        // A shielded stop started by that stop, or by an earlier one, must
        // return before this start restarts the loop, possibly on the same
        // manager: the SDK refuses `startShieldedSync` while one is in flight.
        // A network switch or stop during the wait supersedes this start.
        await awaitPendingShieldedStop()
        guard lifecycleGeneration == generation else { return }

        Self.logger.info("🛰️ PLATFORM-ADDR :: starting for \(network.rawValue, privacy: .public)")

        let manager: PlatformWalletManager
        let resolvedWallet: ManagedPlatformWallet
        do {
            // Platform normally starts after Core, so the SDK already exists
            // and `host.start` returns it. This entry point is the exception:
            // the Storage Explorer's "Start Platform Sync" can reach it with
            // nothing built, and on devnet `SDK.init` would then fetch the
            // quorum service itself and fail as a generic initialization
            // error. Preflighting first reports the actionable devnet error
            // and hands the discovered peers to the SPV start that follows.
            try await SwiftDashSDKSPVCoordinator.shared.preflightPeerDiscoveryIfNeeded(for: network)
            (manager, resolvedWallet) = try await SwiftDashSDKHost.shared.start(network: network)
        } catch {
            guard lifecycleGeneration == generation else { return }
            Self.logger.error("🛰️ PLATFORM-ADDR :: host.start failed: \(error)")
            setLastError(error.localizedDescription, log: "host.start failed: \(AppLogMessage.errorSummary(error))")
            return
        }

        guard lifecycleGeneration == generation, SwiftDashSDKHost.shared.manager === manager,
              isSelectedWalletScope(walletId: resolvedWallet.walletId, network: network) else { return }

        let accountAvailability = resolvePlatformAccountAvailability(
            walletId: resolvedWallet.walletId)
        let addressWallet: ManagedPlatformAddressWallet?
        // Carried to the end rather than returned on: see below.
        var addressWalletError: String?
        var addressWalletLogReason: String?
        do {
            addressWallet = try resolvedWallet.platformAddressWallet()
        } catch {
            addressWallet = nil
            if accountAvailability == .unavailable {
                // A wallet can legitimately have Shielded state without a
                // DIP-17 Platform Payment account. Keep the shared manager
                // alive for Shielded/DashPay and expose a neutral UI state.
                Self.logger.info(
                    "🛰️ PLATFORM-ADDR :: no Platform Payment account; continuing without address wallet")
            } else {
                // Report the failure, but do not abort the start. Shielded,
                // the DashPay sync loop and identity recovery share the
                // manager, not the address wallet, and returning here took all
                // three down with it: a restored wallet that hit this on the
                // one start it gets per session lost its identity — and with
                // it every contact and all contact payment history — until the
                // app was relaunched. `addressWallet` is already an optional
                // the rest of this method handles (the branch above sets it to
                // nil and continues), so the only difference here is that
                // `lastError` explains why the address surfaces are empty.
                Self.logger.error("🛰️ PLATFORM-ADDR :: platformAddressWallet() failed: \(error)")
                addressWalletLogReason = "platformAddressWallet failed: \(AppLogMessage.errorSummary(error))"
                addressWalletError = String(localized: "platformAddressWallet failed: \(error.localizedDescription)", comment: "Platform Sync Status error: the SDK call that failed, then its error")
            }
        }

        // Also covers a direct Platform start without the runtime bootstrap.
        prepareLocalPlatformState(manager: manager, walletId: resolvedWallet.walletId, network: network)
        seedSyncProgressFromPersistedState(manager: manager, walletId: resolvedWallet.walletId)

        await prepareLocalShieldedState(manager: manager, walletId: resolvedWallet.walletId, network: network)

        guard lifecycleGeneration == generation, SwiftDashSDKHost.shared.manager === manager,
              isSelectedWalletScope(walletId: resolvedWallet.walletId, network: network) else { return }

        var platformLoopError: String?
        var platformLoopLogReason: String?
        do {
            if try !manager.isPlatformAddressSyncRunning() {
                try manager.startPlatformAddressSync()
            }
        } catch {
            Self.logger.error("🛰️ PLATFORM-ADDR :: startPlatformAddressSync failed: \(error)")
            platformLoopLogReason = "startPlatformAddressSync failed: \(AppLogMessage.errorSummary(error))"
            platformLoopError = String(localized: "startPlatformAddressSync failed: \(error.localizedDescription)", comment: "Platform Sync Status error: the SDK call that failed, then its error")
        }

        // Shielded ownership only gates its own loop. A missing selection or
        // unsupported shielded network must not disable DashPay/DPNS/Platform.
        if isSelectedWalletScope(walletId: resolvedWallet.walletId, network: network),
           shieldedPreparedManager === manager, shieldedBalances.isBound {
            do {
                if try !manager.isShieldedSyncRunning() { try manager.startShieldedSync() }
                isShieldedRunning = true
                shieldedBalances.recordSyncStarted()
            } catch {
                shieldedBalances.recordSyncStartFailure(error.localizedDescription)
                Self.logger.error("Shielded sync start failed: \(error)")
            }
        }

#if DASHPAY
        // Start the DashPay background sync (contact requests, own + contact
        // profiles, contact info, DashPay payment reconciliation — the Rust
        // coordinator sequences six per-wallet steps each pass, default 15s).
        // Rows land in SwiftData (PersistentDashpayContactRequest /
        // PersistentDashpayContactProfile) via the persister callback, which is
        // what the contacts read model queries (migration row #18). Wallets
        // with no identity get a harmless empty pass — errors are
        // log-and-continue per wallet on the Rust side. Best-effort like the
        // shielded block above: a failure must not abort the BLAST start and
        // must not touch `lastError`.
        do {
            if try !manager.isDashPaySyncRunning() {
                try manager.startDashPaySync()
            }
            Self.logger.info("👥 DASHPAY-SYNC :: started for \(network.rawValue, privacy: .public)")
        } catch {
            Self.logger.error("👥 DASHPAY-SYNC :: startDashPaySync failed: \(error)")
        }

        // Start the recurring DPNS username-marketplace sync (tracks the
        // wallet identities' names with sale state, detects sold/
        // transferred departures, refreshes seller balances). Same
        // best-effort contract as the blocks above; the marketplace
        // screen's pull-to-refresh (`syncDpnsMarketplace`) still works
        // without the loop.
        do {
            if try !manager.isDpnsSyncRunning() {
                try manager.startDpnsSync()
            }
            Self.logger.info("🏷️ DPNS-SYNC :: started for \(network.rawValue, privacy: .public)")
        } catch {
            Self.logger.error("🏷️ DPNS-SYNC :: startDpnsSync failed: \(error)")
        }
#endif

        self.sdk = SwiftDashSDKHost.shared.sdk
        self.modelContainer = SwiftDashSDKHost.shared.modelContainer
        self.walletManager = manager
#if DASHPAY
        // A new binding: asked retries wait for this start's own recovery
        // run, which would cancel one queued before it.
        identityRecoveryRuns.bind()
#endif
        self.wallet = resolvedWallet
        self.platformAddressWallet = addressWallet
        self.platformAccountAvailability = accountAvailability
        self.runningNetwork = network
        // Keep automatic Platform retries eligible while the independently
        // started Shielded/DashPay services retain their manager.
        self.isRunning = platformLoopError == nil
        self.addressWalletStartupError = addressWalletError
        self.addressWalletStartupLogReason = addressWalletLogReason
        setLastError(platformLoopError ?? addressWalletError,
                     log: platformLoopError != nil ? platformLoopLogReason : addressWalletLogReason)

        startShieldedRecoveryMonitoring()
        await subscribeToManager(manager: manager, walletId: resolvedWallet.walletId)
        guard lifecycleGeneration == generation, walletManager === manager,
              isSelectedWalletScope(walletId: resolvedWallet.walletId, network: network) else { return }
        refreshDerivedAddresses()
        deriveOwnPostQuantumAddressesIfDue()

        // Hand the shielded diagnostics monitor the new manager generation.
        // Attach AFTER the state above is committed so the monitor's initial
        // bound-state / notes-synced reads see the running coordinator.
        ShieldedSyncMonitor.shared.attach(
            manager: manager,
            walletId: resolvedWallet.walletId,
            modelContainer: SwiftDashSDKHost.shared.modelContainer)

#if DASHPAY
        // A restored seed can already own a Platform identity even though this
        // install's SwiftData store is empty. Recovery now runs as step 1 of
        // `DashPayContactAddressReadiness`, ahead of Core SPV, because the
        // contacts and contact accounts that depend on it have to exist before
        // the first filter set is built. This call stays as the backstop for
        // the orders that do not go through the SPV coordinator — a Platform
        // sync re-arm, or an SPV start that failed — and is a no-op once the
        // identity has been adopted. When the readiness pass did run in this
        // start it hands its verdict to the coordinator
        // (`recordStartupDiscovery`), and `recoverIfNeeded` skips the repeat
        // discovery for a seed that pass found no identity for.
        //
        // The recovery refreshes DPNS names over DAPI. With
        // `identityRecoveryInBackground` the start returns without waiting for
        // it; `performStop` cancels the task and waits for it, so it never
        // outlives the manager it runs against.
        if let container = SwiftDashSDKHost.shared.modelContainer {
            // Both run in `identityRecoveryRuns`, the awaited one too: a stop,
            // a wipe or a network switch cancels and waits for it, and a
            // retry a waiting login asks for queues behind it.
            //
            // A wipe that drained the runs since this start began refused
            // them, and its deletion may already be running: the start then
            // puts no run in the slot.
            guard let run = identityRecoveryRuns.startBoundRun(admission: recoveryAdmission, {
                await DWSameSeedIdentityRecoveryCoordinator.shared.recoverIfNeeded(
                    wallet: resolvedWallet,
                    modelContainer: container,
                    network: network)
            }) else {
                DWLogger.log("🪪 IDENT-RECOVERY [\(resolvedWallet.walletId.hexEncodedString().prefix(8))] start's run skipped: a stop, wipe or switch came during the start")
                return
            }
            if !identityRecoveryInBackground {
                await withTaskCancellationHandler { await run.value } onCancel: { run.cancel() }
            }
        } else {
            identityRecoveryRuns.allowRetries(ifStillRefusedBy: recoveryAdmission)
        }
#endif

        Self.logger.info("🛰️ PLATFORM-ADDR :: started for \(network.rawValue, privacy: .public)")
    }

    private func performStop(deletingPersistedWallet: Bool, preservingRecovery: Bool = false) async {
        lifecycleGeneration &+= 1
        // A background identity recovery (see `performStart`) holds the wallet
        // it runs against, and on a wipe it could still write identity rows
        // after the deletion below. Let it wind down first; see
        // `cancelAndAwaitIdentityRecovery` for how long that can take.
        // Everything after this point runs without suspending.
        await cancelAndAwaitIdentityRecovery()
        isShieldedRunning = false
        if preservingRecovery {
            shieldedRecovery.suspendForRuntimeRestart()
        } else {
            stopShieldedRecoveryMonitoring()
        }
        // Detach the shielded diagnostics monitor before the manager handles
        // drop, so it never observes a manager whose loops are being torn down.
        ShieldedSyncMonitor.shared.detach()

        // Mirror SwiftExampleApp's delete-wallet sequence
        // (`WalletDetailView.deleteWallet()` + `rebindWalletScopedServices()`):
        //
        //   1. When wiping, delete the `PersistentWallet` row from SwiftData
        //      FIRST. After this, any in-flight BLAST callback that does
        //      `walletNetwork(walletId:)` gets an empty fetch and early-exits,
        //      instead of traversing deeper and hitting refs that will be
        //      dropped by the teardown below.
        //      Plain stops (app restart, wallet-material change, network
        //      switch) must NOT delete the row — that would erase address +
        //      balance history and force a full resync every launch.
        //   2. Cancel Combine subscriptions.
        //   3. `stopPlatformAddressSync()` on the still-alive manager.
        //   4. Drop Swift-side handles. `modelContainer` stays alive through
        //      the reset — the next `performStart` overwrites it, and keeping
        //      it referenced here means SwiftData contexts captured by
        //      Rust-side persister closures don't dangle while tokio winds down.
        if deletingPersistedWallet {
            deletePersistedWalletIfAny()
        }

        detachSyncSubscriptions()

        if let manager = walletManager ?? shieldedPreparedManager {
            do {
                if try manager.isPlatformAddressSyncRunning() {
                    try manager.stopPlatformAddressSync()
                }
                Self.logger.info("🛰️ PLATFORM-ADDR :: stopped")
            } catch {
                Self.logger.error("🛰️ PLATFORM-ADDR :: stopPlatformAddressSync threw: \(error)")
            }
            // Stop the shielded sync loop alongside BLAST so it doesn't outlive
            // the manager. This only starts the stop, so the teardown still
            // runs in one main-actor turn: the SDK's async stop cancels the
            // loop at once and drains a pass in flight off the main thread,
            // and callers that need it finished wait in
            // `awaitPendingShieldedStop()`. Started whenever a manager exists:
            // a direct `syncShieldedNow()` pass runs outside the loop, so
            // `isShieldedSyncRunning()` can miss it.
            startShieldedStop(on: manager)
#if DASHPAY
            // Stop the DashPay sync loop alongside BLAST/shielded so it
            // doesn't outlive the manager (also covers network switch —
            // performStart calls performStop first). Independent do/catch so a
            // DashPay-stop throw can't skip, and isn't skipped by, the stops
            // above.
            do {
                if try manager.isDashPaySyncRunning() {
                    try manager.stopDashPaySync()
                }
                Self.logger.info("👥 DASHPAY-SYNC :: stopped")
            } catch {
                Self.logger.error("👥 DASHPAY-SYNC :: stopDashPaySync threw: \(error)")
            }
#endif
        }

        shieldedPreparedManager = nil
        shieldedBalances.detach()
        walletManager = nil
        wallet = nil
        postQuantumDerivation?.cancel()
        postQuantumDerivation = nil
        discardPostQuantumForms()
        platformAddressWallet = nil
        sdk = nil
        runningNetwork = nil
        isRunning = false
        platformAccountAvailability = .unknown
        clearDisplay(
            preservingShieldedBalance: !deletingPersistedWallet,
            preservingPlatformBalance: !deletingPersistedWallet)
    }

    private func deletePersistedWalletIfAny() {
        guard let container = modelContainer else { return }
        let context = container.mainContext

        if let walletId = wallet?.walletId {
            let walletDescriptor = FetchDescriptor<PersistentWallet>(
                predicate: #Predicate<PersistentWallet> { $0.walletId == walletId })
            do {
                let rows = try context.fetch(walletDescriptor)
                for row in rows {
                    context.delete(row)
                }
                Self.logger.info(
                    "🛰️ PLATFORM-ADDR :: deleted \(rows.count) PersistentWallet row(s) before stop")
            } catch {
                Self.logger.error(
                    "🛰️ PLATFORM-ADDR :: PersistentWallet cleanup threw: \(error)")
            }
        }

        // Drop the BLAST sync watermark too. `PersistentPlatformAddressesSyncState` is a
        // standalone model — no cascade from `PersistentWallet` — and it's
        // keyed per network (`platform-sync:<network>` scope id, one row per
        // network). Leaving it behind makes BLAST resume from the last-known
        // block on the re-created wallet; the trunk/branch/compact rescan
        // that would re-discover balances for the freshly-derived address
        // pool is skipped, and the UI stays at 0 forever.
        if let netRaw = runningNetwork?.rawValue {
            let syncDescriptor = FetchDescriptor<PersistentPlatformAddressesSyncState>(
                predicate: #Predicate<PersistentPlatformAddressesSyncState> { $0.networkRaw == netRaw })
            do {
                let rows = try context.fetch(syncDescriptor)
                for row in rows {
                    context.delete(row)
                }
                Self.logger.info(
                    "🛰️ PLATFORM-ADDR :: deleted \(rows.count) PersistentPlatformAddressesSyncState row(s) for network \(netRaw, privacy: .public)")
            } catch {
                Self.logger.error(
                    "🛰️ PLATFORM-ADDR :: PersistentPlatformAddressesSyncState cleanup threw: \(error)")
            }
        }

        do {
            try context.save()
        } catch {
            Self.logger.error(
                "🛰️ PLATFORM-ADDR :: wipe-cleanup save threw: \(error)")
        }
    }

    // MARK: - Combine subscriptions

    private func subscribeToPlatformUpdates(
        manager: PlatformWalletManager, walletId: Data, network: Network
    ) {
        guard walletManager === manager, SwiftDashSDKHost.shared.manager === manager,
              wallet?.walletId == walletId, runningNetwork == network,
              isSelectedWalletScope(walletId: walletId, network: network) else { return }
        detachPlatformSubscriptions()
        let session = beginPlatformBalanceSession(manager: manager, walletId: walletId, network: network)
        syncStateCancellable = manager.$platformAddressSyncIsSyncing
            .receive(on: RunLoop.main)
            .sink { [weak self, weak manager] syncing in
                guard let self, let manager,
                      self.walletManager === manager,
                      self.platformBalances.isCurrent(session),
                      self.isSelectedWalletScope(walletId: walletId, network: network) else { return }
                self.isSyncing = syncing
            }
        syncEventCancellable = manager.$lastPlatformAddressSyncEvent
            .receive(on: RunLoop.main)
            .sink { [weak self, weak manager] event in
                guard let self, let manager, let event,
                      self.walletManager === manager,
                      self.platformBalances.isCurrent(session),
                      self.isSelectedWalletScope(walletId: walletId, network: network),
                      !self.isClearing else { return }
                self.handleSyncEvent(event, walletId: walletId)
            }
    }

    private func subscribeToManager(manager: PlatformWalletManager, walletId: Data) async {
        shieldedMonitoringStartedAt = Date()
        lastFullShieldedSyncAt = nil

        if let network = runningNetwork {
            subscribeToPlatformUpdates(manager: manager, walletId: walletId, network: network)
        }

        shieldedSyncStateCancellable = manager.$shieldedSyncIsSyncing
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self, weak manager] syncing in
                guard let self, let manager, self.walletManager === manager else { return }
                if !syncing { self.shieldedRecovery.syncDidFinish() }
            }

        // Seed once from whatever the manager already saw (the publisher only
        // fires on new events), then mirror the shielded balance from each
        // completed shielded sync pass. Balance is in credits (1e11/DASH).
        // Cooldown skips carry a zero payload, so they are never a valid seed.
        if let result = manager.lastShieldedSyncEvent?.result(for: walletId),
           result.success,
           !result.skipped,
           !result.cooldownSkip {
            shieldedBalances.accept(credits: result.balance)
            latestObservedShieldedBalance = result.balance
            lastFullShieldedSyncAt = Date()
        }
        // Install the completion subscription before awaiting the initial
        // worker-context read. `await` yields the main actor, so doing the
        // initial read first could let a fast first shielded pass publish in
        // the gap between the seed check above and this subscription.
        shieldedEventCancellable = manager.$lastShieldedSyncEvent
            .receive(on: RunLoop.main)
            .sink { [weak self] event in
                guard let self,
                      self.walletManager === manager,
                      let network = self.runningNetwork,
                      self.isSelectedWalletScope(walletId: walletId, network: network),
                      let result = event?.result(for: walletId) else { return }
                guard result.success, !result.skipped, !result.cooldownSkip else {
                    if !result.success { self.shieldedBalances.markStale() }
                    return
                }
                self.lastFullShieldedSyncAt = Date()
                self.handleShieldedBalanceResult(result, manager: manager)
                Task { @MainActor in
                    await ShieldedTxLookup.shared.refresh(reason: "shielded-sync-completed")
                }
            }

        // Seed the shielded funding-tx → locked-amount map (for the home tx
        // list's "Shielded transfer" rows) from whatever is already
        // persisted. Each completed pass above refreshes it again — a new
        // "to Shielded" transfer's asset lock lands around the same time its
        // note shows up in the balance.
        await ShieldedTxLookup.shared.refresh(reason: "manager-subscribe")

        // Keep a low-overhead guard around the SDK's regular polling. Healthy
        // 60-second passes keep moving `lastFullShieldedSyncAt`, so this task
        // does no extra network work. If the loop stalls or repeatedly fails,
        // one forced pass is requested once the snapshot is 90 seconds old.
        shieldedFreshnessTask?.cancel()
        shieldedFreshnessTask = Task { [weak self, weak manager] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(
                        nanoseconds: UInt64(
                            ShieldedSyncFreshnessPolicy.watchdogInterval * 1_000_000_000))
                } catch {
                    return
                }
                guard let self, let manager else { return }
                self.refreshShieldedIfStale(using: manager)
            }
        }
    }

    private func refreshShieldedIfStale(using manager: PlatformWalletManager) {
        let shouldRefresh = ShieldedSyncFreshnessPolicy.shouldRefreshForWatchdog(
            now: Date(),
            lastFullScanAt: lastFullShieldedSyncAt,
            monitoringStartedAt: shieldedMonitoringStartedAt,
            isSyncing: manager.shieldedSyncIsSyncing,
            refreshInFlight: shieldedRecovery.isRecovering)
        guard shouldRefresh else { return }
        requestShieldedRefresh(using: manager, reason: "stale watchdog")
    }

    func requestShieldedRefresh(
        using manager: PlatformWalletManager,
        reason: String
    ) {
        guard walletManager === manager else { return }
        Self.logger.info("Shielded refresh requested: \(reason, privacy: .public)")
        startShieldedRecoveryMonitoring()
        shieldedRecovery.request()
    }

    /// Run an immediate post-spend readback. If the first pass observes spent
    /// inputs before their change output, `handleShieldedBalanceResult` starts
    /// a bounded retry sequence and keeps the last reliable balance visible.
    func refreshShieldedBalanceAfterSpend(using manager: PlatformWalletManager) {
        Task {
            do {
                try await manager.syncShieldedNow()
            } catch {
                Self.logger.warning(
                    "🛡️ SHIELD :: post-spend sync failed: \(error)")
            }
        }
    }

    private func handleShieldedBalanceResult(
        _ result: ShieldedWalletSyncResult,
        manager: PlatformWalletManager
    ) {
        latestObservedShieldedBalance = result.balance

        if isShieldedBalanceReconciling {
            guard result.balance > 0 else { return }
            finishShieldedBalanceReconciliation(with: result.balance)
            return
        }

        // A spend's nullifier and its change note can become visible in
        // separate Platform reads. Publishing the intermediate zero makes the
        // user's remaining funds appear to vanish. Hold the previous snapshot
        // only when this pass actually discovered newly-spent notes; ordinary
        // zero balances still publish immediately.
        if result.balance == 0, result.newlySpent > 0, shieldedBalance > 0 {
            isShieldedBalanceReconciling = true
            Self.logger.info(
                "🛡️ SHIELD :: holding transient zero after \(result.newlySpent, privacy: .public) newly-spent note(s)")
            scheduleShieldedBalanceReconciliation(using: manager)
            return
        }

        shieldedBalances.accept(credits: result.balance)
    }

    private func scheduleShieldedBalanceReconciliation(using manager: PlatformWalletManager) {
        shieldedReconciliationTask?.cancel()
        shieldedReconciliationTask = Task { [weak self] in
            // The background loop sleeps for 60 seconds. These bounded kicks
            // cover the common Platform-indexing window without leaving a
            // legitimate fully-spent balance stale indefinitely.
            for delayNanos in [UInt64(4_000_000_000), 12_000_000_000, 24_000_000_000] {
                do {
                    try await Task.sleep(nanoseconds: delayNanos)
                } catch {
                    return
                }
                guard let self, self.isShieldedBalanceReconciling else { return }
                do {
                    try await manager.syncShieldedNow()
                } catch {
                    Self.logger.warning(
                        "🛡️ SHIELD :: reconciliation sync failed: \(error)")
                }
            }

            // Combine delivers the completion on the main run loop. Give that
            // delivery one turn before deciding the bounded retries are done.
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard let self, self.isShieldedBalanceReconciling else { return }
            Self.logger.info("🛡️ SHIELD :: reconciliation window ended with zero balance")
            self.finishShieldedBalanceReconciliation(
                with: self.latestObservedShieldedBalance)
        }
    }

    private func finishShieldedBalanceReconciliation(with balance: UInt64) {
        shieldedBalances.accept(credits: balance)
        isShieldedBalanceReconciling = false
        shieldedReconciliationTask?.cancel()
        shieldedReconciliationTask = nil
    }

    private func handleSyncEvent(_ event: PlatformAddressSyncEvent, walletId: Data) {
        guard let result = event.result(for: walletId) else { return }

        if result.success {
            // A healthy address-sync pass says nothing about the address
            // wallet, which failed to resolve at start and stays broken.
            setLastError(addressWalletStartupError, log: addressWalletStartupLogReason)
            if result.checkpointHeight > 0 {
                checkpointHeight = result.checkpointHeight
            }
            if result.newSyncHeight > chainTipHeight {
                chainTipHeight = result.newSyncHeight
            }
            lastSyncHeight = result.newSyncHeight
            lastKnownRecentBlock = result.lastKnownRecentBlock
            if result.newSyncTimestamp > 0 {
                lastSyncBlockTime = Date(timeIntervalSince1970: TimeInterval(result.newSyncTimestamp))
            }

            totalTrunkQueries += result.metrics.trunkQueries
            totalBranchQueries += result.metrics.branchQueries
            totalCompactedQueries += result.metrics.compactedQueries
            totalRecentQueries += result.metrics.recentQueries
            totalRecentEntries += result.metrics.recentEntriesReturned
            totalCompactedEntries += result.metrics.compactedEntriesReturned

            lastSyncTime = Date(timeIntervalSince1970: TimeInterval(event.syncUnixSeconds))
            syncCountSinceLaunch += 1
            SwiftDashSDKHost.shared.protocolCompatibility.refreshIfUnknown()

            // Already on MainActor; avoid a queued read outliving this session.
            refreshDerivedAddresses()
            // Receiving at a post-quantum address makes the wallet want a
            // further one.
            deriveOwnPostQuantumAddressesIfDue()
        } else {
            setLastError(result.errorMessage ?? String(localized: "Platform address sync failed", comment: "Sync diagnostics"),
                         log: "Platform address sync failed")
        }
    }

    /// Derives the wallet's own post-quantum addresses it should hold and
    /// does not. The count is asked first and reads no mnemonic; the
    /// derivation reads it from the keychain for that call. A failure is
    /// logged and the next successful sync pass asks again.
    private func deriveOwnPostQuantumAddressesIfDue() {
        guard postQuantumDerivation == nil, let addressWallet = platformAddressWallet else { return }
        let generation = lifecycleGeneration
        postQuantumDerivation = Task { [weak self] in
            do {
                let missing = try await addressWallet.p2pqkhAddressesToDerive()
                // After a stop or a wallet switch while the count was read,
                // the derivation would read the outgoing wallet's mnemonic.
                let stillCurrent = !Task.isCancelled && self?.lifecycleGeneration == generation
                if missing > 0, stillCurrent {
                    let derived = try await addressWallet.deriveP2pqkhAddresses()
                    Self.logger.info("🛰️ PLATFORM-ADDR :: derived \(derived.count) own post-quantum addresses")
                }
            } catch {
                Self.logger.warning(
                    "🛰️ PLATFORM-ADDR :: own post-quantum address derivation failed: \(AppLogMessage.errorSummary(error))")
            }
            // A stop since then dropped this task and a later start may
            // have put its own in the slot.
            guard let self, self.lifecycleGeneration == generation else { return }
            self.postQuantumDerivation = nil
            self.postQuantumFormsIncomplete = false
            self.refreshDerivedAddresses()
        }
    }

    private var hasEveryPostQuantumForm: Bool {
        postQuantumSlots.allSatisfy { postQuantumForms[$0.hash] != nil }
    }

    /// Reads the forms of the own post-quantum addresses from the wallet's
    /// memory, then reads the balances again so the published list has them.
    private func loadPostQuantumFormsIfDue() {
        guard postQuantumFormsLoad == nil, !postQuantumFormsIncomplete, !hasEveryPostQuantumForm,
              let addressWallet = platformAddressWallet else { return }
        let generation = lifecycleGeneration
        let epoch = postQuantumFormsEpoch
        postQuantumFormsLoad = Task { [weak self] in
            let records = try? await Self.postQuantumRecords(of: addressWallet)
            guard let self, self.lifecycleGeneration == generation,
                  self.postQuantumFormsEpoch == epoch else { return }
            self.postQuantumFormsLoad = nil
            for record in records ?? [] {
                self.postQuantumForms[record.address.hash] = record.address
            }
            self.postQuantumFormsIncomplete = !self.hasEveryPostQuantumForm
            self.refreshDerivedAddresses()
        }
    }

    /// Off the main actor: the read waits for the wallet's lock.
    private nonisolated static func postQuantumRecords(
        of addressWallet: ManagedPlatformAddressWallet
    ) async throws -> [ManagedPlatformAddressWallet.P2pqkhAddressRecord] {
        try addressWallet.p2pqkhAddresses()
    }

    private func setLastError(_ shown: String?, log: String?) {
        lastError = shown
        lastErrorLogReason = log
    }

    private func refreshDerivedAddresses() {
        guard let container = modelContainer,
              let walletId = wallet?.walletId,
              let network = runningNetwork,
              let session = platformBalanceSession,
              isSelectedWalletScope(walletId: walletId, network: network),
              platformBalances.isCurrent(session), !isClearing else { return }

        guard readPlatformBalance(container: container, session: session, network: network) == .available
        else { return }
        loadPostQuantumFormsIfDue()
        // Both types in one pass, so credits moved between them cancel out.
        // A stored address without its form waits for the load, and one that
        // holds credits waits until it has a form: seen later with that
        // balance, it would read as a payment received.
        guard OwnPlatformFunds.activityCanBeObserved(
            slots: postQuantumSlots, hasForm: { postQuantumForms[$0] != nil },
            formsReadFinished: postQuantumFormsIncomplete) else { return }
        PlatformAddressActivityRecorder.observe(
            addresses: derivedAddresses + derivedPostQuantumAddresses, walletId: walletId,
            network: network, container: container)
    }

    private enum LocalPlatformReadOutcome: String {
        case available, unavailable, superseded, failed
    }

    /// Failed reads keep the previous snapshot. Missing wallet/account is a
    /// successful unavailable lookup; an empty address pool is a known zero.
    @discardableResult
    private func readPlatformBalance(
        container: ModelContainer, session: PlatformBalanceController.Session, network: Network
    ) -> LocalPlatformReadOutcome {
        do {
            var snapshot: PlatformBalanceReader.Snapshot?
            let accepted = try platformBalances.read(using: session) {
                snapshot = try PlatformBalanceReader.read(
                    container: container, walletId: session.scope.walletId, network: network)
                return snapshot?.credits
            }
            guard accepted else { return .superseded }
            derivedAddresses = (snapshot?.addresses ?? []).map { row in
                DerivedPlatformAddress(
                    address: row.address, accountIndex: row.accountIndex,
                    addressIndex: row.addressIndex, isUsed: row.isUsed, balance: row.balance)
            }
            activeAddressCount = snapshot?.activeAddressCount ?? 0
            postQuantumPlatformBalance = snapshot?.postQuantumCredits ?? 0
            classicalFunds = snapshot?.classical ?? []
            postQuantumFunds = snapshot?.postQuantum ?? []
            postQuantumSlots = snapshot?.postQuantumSlots ?? []
            derivedPostQuantumAddresses = postQuantumSlots.compactMap { slot in
                postQuantumForms[slot.hash].map {
                    DerivedPlatformAddress(
                        address: $0.bech32m, accountIndex: slot.accountIndex,
                        addressIndex: slot.addressIndex, isUsed: slot.isUsed, balance: slot.balance,
                        isBalanceProven: slot.isBalanceProven)
                }
            }
            return snapshot == nil ? .unavailable : .available
        } catch {
            // Do not log amounts, wallet IDs or database error payloads.
            Self.logger.warning("PLATFORM-BALANCE local read failed; preserving the selected wallet snapshot")
            return .failed
        }
    }

    // MARK: - Seed from persistence

    private func seedSyncProgressFromPersistedState(manager: PlatformWalletManager, walletId: Data) {
        guard let handler = manager.persistence else { return }

        if let state = handler.loadCachedSyncState(walletId: walletId) {
            chainTipHeight = state.syncHeight
            lastSyncHeight = state.syncHeight
            if state.syncTimestamp > 0 {
                lastSyncBlockTime = Date(timeIntervalSince1970: TimeInterval(state.syncTimestamp))
            }
            lastKnownRecentBlock = state.lastKnownRecentBlock
        }
    }

    // MARK: - Helpers

    /// The Platform surfaces live behind Advanced mode, so a wallet that holds
    /// credits with the mode off shows the user nothing and offers no way to
    /// move them. Called with every balance the controller publishes — the
    /// cached one restored at start-up and each fresh read after a sync — and
    /// the policy itself decides whether that is the first funded sighting.
    private func enableAdvancedModeIfFunded(balance: UInt64) {
        DWGlobalOptions.sharedInstance().enableAdvancedMode(forPlatformBalance: balance)
    }

    private func resolvePlatformAccountAvailability(
        walletId: Data
    ) -> PlatformAccountAvailability {
        guard let container = SwiftDashSDKHost.shared.modelContainer else {
            return .unknown
        }

        var descriptor = FetchDescriptor<PersistentWallet>(
            predicate: #Predicate { $0.walletId == walletId })
        descriptor.fetchLimit = 1

        do {
            guard let walletRow = try container.mainContext.fetch(descriptor).first else {
                return PlatformAccountAvailabilityPolicy.resolve(
                    hasWalletRecord: false,
                    hasPlatformPaymentAccount: false)
            }
            return PlatformAccountAvailabilityPolicy.resolve(
                hasWalletRecord: true,
                hasPlatformPaymentAccount: walletRow.accounts.contains { $0.accountType == 14 })
        } catch {
            Self.logger.warning(
                "🛰️ PLATFORM-ADDR :: platform-account availability lookup failed: \(error)")
            return .unknown
        }
    }

    private func resolveCurrentNetwork() -> Network? {
        WalletEnvironment.network
    }

    struct PlatformRecipient {
        let ffiAddressType: UInt8  // 0 = P2PKH, 1 = P2SH
        let hash: Data             // 20 bytes
    }

    struct CoreToPlatformFundingAddress: Equatable {
        let row: DerivedPlatformAddress
        let hash: Data
    }

    struct CoreToPlatformFundingAddressPair: Equatable {
        let recipient: CoreToPlatformFundingAddress
        let remainder: CoreToPlatformFundingAddress
    }

    private struct FundFromCoreEnvironment {
        let addressWallet: ManagedPlatformAddressWallet
        let container: ModelContainer
        let walletId: Data
        let network: Network
        let accountIndex: UInt32
        /// The own address that receives the amount, and the one that
        /// receives what is left of the lock.
        let recipientAddress: String
        let remainderAddress: String
        let recipients: FundRecipients
    }

    /// The own addresses a Core → Platform funding credits, in the form the
    /// SDK call for their type takes.
    private enum FundRecipients {
        case classical([ManagedPlatformAddressWallet.FundFromAssetLockRecipient])
        case postQuantum([PlatformAddressDestinationFunding])
    }

    /// Decode a DIP-0018 bech32m address (HRP `dash`/`tdash`) into the FFI
    /// discriminant + 20-byte hash that `ManagedPlatformAddressWallet`
    /// expects. Per rs-dpp's `address_funds/platform_address.rs`, only
    /// `0xb0` (P2PKH) and `0x80` (P2SH) are valid wire bytes — `0x00`/`0x01`
    /// are storage bytes and must never appear in a `tdash1…`/`dash1…`
    /// string.
    static func parsePlatformRecipient(bech32m: String) -> PlatformRecipient? {
        guard let decoded = Bech32m.decode(bech32m.lowercased()),
              decoded.hrp == "dash" || decoded.hrp == "tdash",
              decoded.data.count == 21
        else { return nil }

        let ffiType: UInt8
        switch decoded.data[0] {
        case 0xb0: ffiType = 0
        case 0x80: ffiType = 1
        default: return nil
        }
        return PlatformRecipient(
            ffiAddressType: ffiType,
            hash: decoded.data.subdata(in: 1..<21))
    }

    static func resolveCoreToPlatformAddressPair(
        from addresses: [DerivedPlatformAddress]
    ) throws -> CoreToPlatformFundingAddressPair {
        let sorted = addresses.sorted {
            ($0.accountIndex, $0.addressIndex) < ($1.accountIndex, $1.addressIndex)
        }
        let decoded = sorted.compactMap { row -> CoreToPlatformFundingAddress? in
            guard let parsed = parsePlatformRecipient(bech32m: row.address),
                  parsed.ffiAddressType == 0
            else { return nil }
            return CoreToPlatformFundingAddress(row: row, hash: parsed.hash)
        }
        let accountIndices = Array(Set(decoded.map { $0.row.accountIndex })).sorted()

        for accountIndex in accountIndices {
            let accountRows = decoded.filter { $0.row.accountIndex == accountIndex }
            let unusedRows = accountRows.filter { !$0.row.isUsed }
            guard let recipient = unusedRows.first ?? accountRows.first else { continue }
            let remainder = (unusedRows + accountRows).first {
                $0.row.address != recipient.row.address && $0.hash != recipient.hash
            }
            if let remainder {
                return CoreToPlatformFundingAddressPair(
                    recipient: recipient,
                    remainder: remainder)
            }
        }

        throw SendError.noPlatformReceiveAddress
    }

}

// MARK: - DerivedPlatformAddress

public struct DerivedPlatformAddress: Identifiable, Equatable, Sendable {
    public let address: String
    public let accountIndex: UInt32
    public let addressIndex: UInt32
    public let isUsed: Bool
    public let balance: UInt64
    /// False while no proof has spoken for the address: `balance` is then 0
    /// because it is not known. Only a post-quantum address can be in that
    /// state.
    public var isBalanceProven = true

    public var id: String { address }
}

// MARK: - SendError

extension PlatformAddressSyncCoordinator {
    public enum SendError: LocalizedError {
        case coordinatorNotReady
        case noFundedAddress
        case addressesUnreadable
        case invalidDestination
        case p2shNotSupported
        case noPlatformReceiveAddress
        case invalidAmount
        case mnemonicUnavailable
        case keyDecodeFailed(String)

        /// Whether the helper throws this case before its SDK call, so it
        /// proves the payment sent nothing. Decided per case: a new case
        /// thrown after the SDK call must answer `false` here.
        public var isRaisedBeforeItsSDKCall: Bool {
            switch self {
            case .coordinatorNotReady, .noFundedAddress, .addressesUnreadable, .invalidDestination,
                 .p2shNotSupported, .noPlatformReceiveAddress, .invalidAmount, .mnemonicUnavailable,
                 .keyDecodeFailed:
                return true
            }
        }

        public var errorDescription: String? {
            switch self {
            case .coordinatorNotReady:
                return String(
                    localized: "Platform sync is not running. Open Sync Info → Platform Sync Status to start it.",
                    comment: "")
            case .noFundedAddress:
                return String(
                    localized: "No funded Platform address has enough balance to cover this amount plus fees.",
                    comment: "")
            case .addressesUnreadable:
                return String(
                    localized: "Your Platform addresses could not be read. Try again.",
                    comment: "A Platform send stopped before it started: the wallet's addresses could not be read")
            case .invalidDestination:
                return String(
                    localized: "Destination address is not a valid Platform bech32m address.",
                    comment: "")
            case .p2shNotSupported:
                return String(
                    localized: "P2SH platform addresses aren't supported yet. Use a P2PKH recipient.",
                    comment: "")
            case .noPlatformReceiveAddress:
                return String(
                    localized: "Could not resolve a destination Platform Payment address",
                    comment: "InternalTransfer")
            case .invalidAmount:
                return String(
                    localized: "The amount is too large to transfer.",
                    comment: "InternalTransfer")
            case .mnemonicUnavailable:
                return String(
                    localized: "Wallet mnemonic is unavailable. Unlock the wallet and try again.",
                    comment: "")
            case .keyDecodeFailed(let reason):
                return String(localized: "Private key could not be decoded: \(reason)", comment: "")
            }
        }
    }
}

// MARK: - Shielded funding-tx lookup

/// Maps an L1 funding-transaction id to the shielded amount it locked,
/// sourced entirely from the SDK's `PersistentAssetLock` store — never from
/// DashSync. Lets the (migration-era, still partly DashSync-driven)
/// transaction list relabel a "to Shielded" funding tx as a *Shielded
/// transfer* and show the real locked amount instead of the zero both
/// DashSync and the SDK's net-change view compute for a self-directed
/// Type-18 asset lock they can't model.
///
/// `PersistentAssetLock` rows are deliberately retained even after the lock
/// is consumed, precisely so a funding tx can be mapped back to its locked
/// amount (see `ManagedAssetLockManager.AssetLockStatus.consumed`). The
/// shielded variant is funding type 5
/// (`FundingType.assetLockShieldedAddressTopUp`).
///
/// Snapshot design: `refresh()` captures the active `ModelContainer` on the
/// main actor, then rebuilds an immutable `[txid: ShieldedLockInfo]` map
/// (amount + status + vout) in a private, worker-thread `ModelContext`.
/// `amountDuffs(forTxidHex:)` / `info(forTxidHex:)` read the finished map under
/// a lock, so the (possibly background) transaction-list builder in
/// `Transaction` never touches SwiftData. Refreshed by
/// `PlatformAddressSyncCoordinator` on wallet start and on each completed
/// shielded sync pass.
final class ShieldedTxLookup {
    static let shared = ShieldedTxLookup()

    /// Funding-type discriminant for `AssetLockShieldedAddressTopUp`
    /// (`ManagedAssetLockManager.FundingType.assetLockShieldedAddressTopUp`).
    private static let shieldedFundingType = 5

    /// `AssetLockAddressTopUp` — the Core → Platform address funding lock.
    private static let platformFundingType = 4

    /// Identity funding locks: 0 = IdentityRegistration, 1 = IdentityTopUp,
    /// 2 = IdentityTopUpNotBound, 3 = IdentityInvitation.
    private static let identityFundingTypes = 0...3

    private static let logger = AppLogger(category: "swift-sdk-migration.shielded-tx-lookup")

    /// Snapshot value for one shielded funding tx: the locked amount plus the
    /// asset lock's current status and funding output index. `statusRaw`
    /// distinguishes a still-pending/stuck shield (1…3 — Broadcast/IS/CL) from
    /// a consumed, successful one (4) and from a chain-final lock whose
    /// Platform-side consumption is unknown (5 — RecoveredFromChain, either
    /// reconstructed during restore or reconciled from an unauthenticated
    /// already-consumed report; neither pending nor done); `vout` + the txid
    /// form the outpoint a recovery resume needs.
    struct ShieldedLockInfo: Sendable, Equatable {
        let amountDuffs: UInt64
        let statusRaw: Int
        let vout: UInt32
        /// 5 = shielded funding, 4 = platform address funding.
        let fundingTypeRaw: Int
        /// Owning wallet. The snapshot spans every wallet in the container —
        /// per-txid lookups don't care (txids are unique), but anything that
        /// ENUMERATES locks must filter, or it hands another wallet's outpoints
        /// to the SDK, which rightly answers "not tracked by this wallet".
        let walletId: Data
        /// The Max drain that built this lock, by the operation id on its
        /// row; nil for a lock no drain built (or a malformed id). Lets
        /// `ShieldedAssetLocksInFlight` treat the lock of a drain that holds its claim as in
        /// flight before the drain's SDK call reports its outpoint.
        let drainOperation: UUID?
    }

    /// Value-only result crossing from the detached SwiftData reader back to
    /// the main actor. Persistent models and `ModelContext` never cross that
    /// boundary.
    struct SnapshotBuildResult: Sendable {
        let map: [String: ShieldedLockInfo]?
        let assetLockCount: Int
        let typesSeen: [Int]
        let uncoveredTxids: [String]
        let errorDescription: String?
        let workerRanOffMain: Bool
    }

    private let lock = NSLock()
    /// txid (display-order hex, lowercased) → locked amount + status + vout.
    private var infoByTxid: [String: ShieldedLockInfo] = [:]
    /// Locks a transfer reported consumed that the published snapshot does
    /// not show as consumed (4) yet. Reads report them as consumed until a
    /// snapshot does.
    private var consumedOverlay: Set<String> = []

    /// Main-actor generation prevents a slow read from an old container (or
    /// an earlier refresh of the same container) from replacing newer state.
    @MainActor private var refreshGeneration: UInt64 = 0

    /// Where `refresh` reads from: the active model container, and the
    /// snapshot built from it off the main actor.
    struct RefreshSource: Sendable {
        let activeContainer: @MainActor @Sendable () -> ModelContainer?
        let buildSnapshot: @Sendable (ModelContainer) async -> SnapshotBuildResult

        /// The running wallet's container, read through SwiftData in a
        /// detached task.
        static let live = RefreshSource(
            activeContainer: { SwiftDashSDKHost.shared.modelContainer },
            buildSnapshot: { container in
                await Task.detached(priority: .utility) {
                    ShieldedTxLookup.buildSnapshot(in: container)
                }.value
            })
    }

    private let source: RefreshSource

    /// Production code uses `shared`; tests build their own lookups.
    init(source: RefreshSource = .live) {
        self.source = source
    }

    /// Locked shielded amount (duffs) for an L1 funding txid, or `nil` if the
    /// txid is not a tracked shielded asset lock. `txidHex` must be
    /// display-order hex (reversed wire bytes), matching the txid component
    /// of `PersistentAssetLock.outPointHex`. Thread-safe; touches no SwiftData.
    func amountDuffs(forTxidHex txidHex: String) -> UInt64? {
        info(forTxidHex: txidHex)?.amountDuffs
    }

    /// Full snapshot entry (locked amount + asset-lock status + funding vout)
    /// for an L1 funding txid, or `nil` if the txid is not a tracked shielded
    /// asset lock. `txidHex` must be display-order hex (reversed wire bytes),
    /// matching the txid component of `PersistentAssetLock.outPointHex`.
    /// Thread-safe; touches no SwiftData.
    func info(forTxidHex txidHex: String) -> ShieldedLockInfo? {
        entry(forTxidHex: txidHex, fundingType: Self.shieldedFundingType)
    }

    /// Same snapshot entry for a Core → Platform (type 4) address-funding
    /// lock — powers the "Platform transfer" rows the way `info` powers the
    /// shielded ones. Thread-safe; touches no SwiftData.
    func platformFundingInfo(forTxidHex txidHex: String) -> ShieldedLockInfo? {
        entry(forTxidHex: txidHex, fundingType: Self.platformFundingType)
    }

    /// Snapshot entry for an identity funding lock (types 0…3 — registration,
    /// top-up, invitation). `fundingTypeRaw` distinguishes the variants.
    /// Thread-safe; touches no SwiftData.
    func identityFundingInfo(forTxidHex txidHex: String) -> ShieldedLockInfo? {
        let key = txidHex.lowercased()
        lock.lock()
        defer { lock.unlock() }
        guard let entry = infoByTxid[key],
              Self.identityFundingTypes.contains(entry.fundingTypeRaw) else { return nil }
        return overlaid(entry, key: key)
    }

    /// The whole snapshot as (display-order hex txid, info) pairs. The caller
    /// owns the policy of which entries mean anything — this is the raw
    /// tracked set. Thread-safe; touches no SwiftData.
    func allEntries() -> [(txidHex: String, info: ShieldedLockInfo)] {
        lock.lock()
        defer { lock.unlock() }
        return infoByTxid.map { (txidHex: $0.key, info: overlaid($0.value, key: $0.key)) }
    }

    private func entry(forTxidHex txidHex: String, fundingType: Int) -> ShieldedLockInfo? {
        let key = txidHex.lowercased()
        lock.lock()
        defer { lock.unlock() }
        guard let entry = infoByTxid[key], entry.fundingTypeRaw == fundingType else { return nil }
        return overlaid(entry, key: key)
    }

    /// Caller holds `lock`.
    private func overlaid(_ entry: ShieldedLockInfo, key: String) -> ShieldedLockInfo {
        guard consumedOverlay.contains(key) else { return entry }
        return ShieldedLockInfo(
            amountDuffs: entry.amountDuffs,
            statusRaw: AssetLockRecoveryService.consumedStatus,
            vout: entry.vout,
            fundingTypeRaw: entry.fundingTypeRaw,
            walletId: entry.walletId,
            drainOperation: entry.drainOperation)
    }

    /// Records that a transfer consumed the asset lock funded by `txidWire`,
    /// before the store and the next snapshot show it: the SDK can flush the
    /// lock's final status after its call returns, and a refresh can be
    /// superseded or fail. Reads report the lock as consumed until a
    /// published snapshot does.
    @MainActor
    func markConsumed(txidWire: Data) {
        let key = Transaction.displayHex(txidWire).lowercased()
        lock.lock()
        let inserted = consumedOverlay.insert(key).inserted
        lock.unlock()
        if inserted {
            NotificationCenter.default.post(name: .shieldedTxLookupDidChange, object: self)
        }
    }

    /// Rebuild the snapshot from the active container's shielded asset-lock
    /// rows. Only container capture and final publication run on the main
    /// actor; all SQLite reads use a private `ModelContext` in a detached task.
    /// A nil container (no wallet running) clears the snapshot; a transient
    /// fetch error leaves the previous one in place.
    @MainActor
    func refresh(reason: String = "explicit") async {
        refreshGeneration &+= 1
        let generation = refreshGeneration
        let refreshID = String(UUID().uuidString.prefix(8))

        guard let container = source.activeContainer() else {
            store([:])
            DWLogger.log(
                "🛡️ SHIELD-TX-REFRESH [\(refreshID)] skipped reason=\(reason) — no model container")
            return
        }

        let started = CFAbsoluteTimeGetCurrent()
        DWLogger.log(
            "🛡️ SHIELD-TX-REFRESH [\(refreshID)] start reason=\(reason) generation=\(generation)")

        let result = await source.buildSnapshot(container)
        let elapsedMS = Int((CFAbsoluteTimeGetCurrent() - started) * 1000)

        guard generation == refreshGeneration,
              source.activeContainer() === container else {
            DWLogger.log(
                "🛡️ SHIELD-TX-REFRESH [\(refreshID)] stale after \(elapsedMS)ms reason=\(reason) offMain=\(result.workerRanOffMain)")
            return
        }

        if let errorDescription = result.errorDescription {
            DWLogger.log(
                "🛡️ SHIELD-TX-REFRESH [\(refreshID)] failed in \(elapsedMS)ms reason=\(reason) offMain=\(result.workerRanOffMain): \(errorDescription)")
            return
        }

        guard let map = result.map else { return }
        store(map)
        DWLogger.log(
            "🛡️ SHIELD-TX-REFRESH [\(refreshID)] finish in \(elapsedMS)ms reason=\(reason) offMain=\(result.workerRanOffMain) rows=\(result.assetLockCount) snapshot=\(map.count) uncovered=\(result.uncoveredTxids.count)")

        if !result.uncoveredTxids.isEmpty {
            Self.logger.error(
                "🛡️ SHIELD-TX :: \(result.uncoveredTxids.count, privacy: .public) asset-lock tx(s) have no PersistentAssetLock row (SDK reconstruction gap?): \(result.uncoveredTxids.joined(separator: ","), privacy: .public)")
        }
        // Diagnostic: if asset locks exist but none matched the shielded
        // funding type, surface the types actually present so a single test
        // run reveals whether the discriminant assumption is wrong.
        if map.isEmpty && result.assetLockCount > 0 {
            Self.logger.info(
                "🛡️ SHIELD-TX :: \(result.assetLockCount, privacy: .public) asset lock(s) present, none funding-type \(Self.shieldedFundingType, privacy: .public); types=\(result.typesSeen, privacy: .public)")
        }
    }

    /// Worker-thread SwiftData pass. Asset locks are a tiny table; fetch all
    /// and filter in Swift rather than fighting `#Predicate` local-capture
    /// rules. The coverage query preserves the former launch diagnostic while
    /// keeping its SQLite work off the main actor as well.
    private static func buildSnapshot(in container: ModelContainer) -> SnapshotBuildResult {
        let workerRanOffMain = !Thread.isMainThread
        do {
            let context = ModelContext(container)
            context.autosaveEnabled = false
            let rows = try context.fetch(FetchDescriptor<PersistentAssetLock>())
            var map: [String: ShieldedLockInfo] = [:]
            let trackedTypes = Array(identityFundingTypes) + [platformFundingType, shieldedFundingType]
            for row in rows where trackedTypes.contains(row.fundingTypeRaw) && row.amountDuffs > 0 {
                // outPointHex == "<txid display hex>:<vout>"; key on the txid,
                // parse the vout after the colon. If one recurs, prefer the
                // most informative status: consumed (4) over recovered (5)
                // over the live pending window (0…3).
                guard let colon = row.outPointHex.firstIndex(of: ":") else { continue }
                let txid = row.outPointHex[..<colon].lowercased()
                guard let vout = UInt32(row.outPointHex[row.outPointHex.index(after: colon)...]) else { continue }
                let info = ShieldedLockInfo(
                    amountDuffs: UInt64(row.amountDuffs),
                    statusRaw: row.statusRaw,
                    vout: vout,
                    fundingTypeRaw: row.fundingTypeRaw,
                    walletId: row.walletId,
                    drainOperation: CoreShieldedDrainRowIdentity(operationIdBytes: row.operationId).operation)
                func rank(_ statusRaw: Int) -> Int {
                    statusRaw == AssetLockRecoveryService.consumedStatus ? .max : statusRaw
                }
                if let existing = map[txid], rank(existing.statusRaw) >= rank(info.statusRaw) { continue }
                map[txid] = info
            }

            // Coverage diagnostic. Every wallet-own asset-lock funding tx is
            // expected to have a store row; uncovered rows indicate an SDK
            // reconstruction gap and render as "Internal Transfer — 0 DASH".
            let assetLockKind = TransactionTypeKind.assetLock.rawValue
            let descriptor = FetchDescriptor<PersistentTransaction>(
                predicate: #Predicate { $0.transactionTypeKind == assetLockKind })
            let coveredTxids = Set(map.keys)
            let uncoveredTxids = try context.fetch(descriptor)
                .map { Transaction.displayHex($0.txid).lowercased() }
                .filter { !coveredTxids.contains($0) }

            return SnapshotBuildResult(
                map: map,
                assetLockCount: rows.count,
                typesSeen: Set(rows.map { $0.fundingTypeRaw }).sorted(),
                uncoveredTxids: uncoveredTxids,
                errorDescription: nil,
                workerRanOffMain: workerRanOffMain)
        } catch {
            return SnapshotBuildResult(
                map: nil,
                assetLockCount: 0,
                typesSeen: [],
                uncoveredTxids: [],
                errorDescription: AppLogMessage.errorSummary(error),
                workerRanOffMain: workerRanOffMain)
        }
    }

    /// Publishes `map` as the snapshot. `refresh` is its only production
    /// caller; tests publish snapshots through it directly.
    @MainActor
    func store(_ map: [String: ShieldedLockInfo]) {
        lock.lock()
        let changed = infoByTxid != map
        infoByTxid = map
        // A snapshot that shows a lock consumed speaks for it itself. A lock
        // missing from the snapshot keeps its mark: an empty snapshot is also
        // what a refresh without a model container stores.
        consumedOverlay = consumedOverlay.filter {
            map[$0]?.statusRaw != AssetLockRecoveryService.consumedStatus
        }
        lock.unlock()
        if changed {
            NotificationCenter.default.post(name: .shieldedTxLookupDidChange, object: self)
        }
    }
}

extension Notification.Name {
    /// Posted on the main actor when what `ShieldedTxLookup` reports changes:
    /// a published snapshot that differs from the previous one, or a lock a
    /// transfer marked consumed. A superseded refresh posts nothing. The
    /// notification's object is the posting lookup.
    static let shieldedTxLookupDidChange = Notification.Name("ShieldedTxLookupDidChange")
}

// MARK: - DerivedPlatformAddress selection

extension Array where Element == DerivedPlatformAddress {
    /// The wallet's own next receive address: lowest-indexed unused address,
    /// falling back to the lowest-indexed overall. Single shared
    /// implementation for the Receive screen, the unshield destination, and
    /// Core → Platform funding.
    var nextReceiveAddress: DerivedPlatformAddress? {
        if let unused = filter({ !$0.isUsed })
            .min(by: { ($0.accountIndex, $0.addressIndex) < ($1.accountIndex, $1.addressIndex) }) {
            return unused
        }
        return self.min(by: { ($0.accountIndex, $0.addressIndex) < ($1.accountIndex, $1.addressIndex) })
    }
}

/// The identity-recovery runs of the bound runtime: the one owner of the
/// task slot. A run that replaces another starts only once that one
/// returned, and cancelling it cancels the one it replaced, so
/// `cancelAndAwait` reaches every run still going. A stop, a wipe or a
/// network switch refuses asked retries; a start that binds a new manager
/// refuses them too, until it has put its own run in the slot.
@MainActor
final class IdentityRecoveryRuns {
    private(set) var task: Task<Void, Never>?
    private(set) var refusesRetries = false
    /// Counts the cancels: each one is a refusal of the asked retries.
    private(set) var refusals = 0

    /// A start's own run: stops the run it replaces, waits for it, then runs.
    @discardableResult
    func startRun(_ run: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        let next = Self.chained(after: task, cancellingIt: true, run)
        task = next
        return next
    }

    /// A retry a waiting reader asked for. Waits for the run in the slot
    /// without stopping it, then runs only if retries are still allowed and
    /// `stillCurrent` holds; otherwise `dropped` tells the reader it did not
    /// run. False when refused now.
    @discardableResult
    func retry(
        stillCurrent: @escaping @MainActor () -> Bool,
        dropped: @escaping @MainActor () -> Void = {},
        _ run: @escaping @MainActor () async -> Void
    ) -> Bool {
        guard !refusesRetries else { return false }
        task = Self.chained(after: task, cancellingIt: false) { [weak self] in
            guard let self, !self.refusesRetries, !Task.isCancelled, stillCurrent() else {
                dropped()
                return
            }
            await run()
        }
        return true
    }

    /// Stops the runs at their next step, without waiting.
    func cancel() {
        refusesRetries = true
        refusals += 1
        task?.cancel()
    }

    /// Cancels every run and waits until each has returned; on return the
    /// slot is empty. The slot is cleared only after its task returns, so a
    /// concurrent caller waits for the same one, and a run put in the slot
    /// meanwhile is waited for too.
    ///
    /// A run checks for cancellation between its steps; a step already
    /// running finishes first. Discovery is a single FFI call covering the
    /// whole gap-limit scan, so this can wait for that entire scan.
    /// Returns which refusal this cancel is.
    @discardableResult
    func cancelAndAwait() async -> Int {
        refusesRetries = true
        refusals += 1
        let refusal = refusals
        while let recovery = task {
            recovery.cancel()
            await recovery.value
            if task == recovery { task = nil }
        }
        return refusal
    }

    /// A start bound a new manager: asked retries are refused until its own
    /// run is in the slot (`startBoundRun`), since that run would cancel a
    /// retry queued before it.
    func bind() {
        refusesRetries = true
    }

    /// The bound start's own run, then the asked retries are allowed again,
    /// queued behind it. Nil, with nothing started, when a stop, a wipe or a
    /// switch cancelled the runs since the start read `refusals` as
    /// `admission`.
    func startBoundRun(admission: Int, _ run: @escaping @MainActor () async -> Void) -> Task<Void, Never>? {
        guard refusals == admission else { return nil }
        let started = startRun(run)
        refusesRetries = false
        return started
    }

    /// Allows the asked retries again only if `refusal` is the last one: a
    /// later cancel (a stop, a network switch) keeps them refused.
    func allowRetries(ifStillRefusedBy refusal: Int) {
        guard refusals == refusal else { return }
        refusesRetries = false
    }

    static func chained(
        after previous: Task<Void, Never>?,
        cancellingIt: Bool,
        _ run: @escaping @MainActor () async -> Void
    ) -> Task<Void, Never> {
        if cancellingIt { previous?.cancel() }
        return Task { @MainActor in
            await withTaskCancellationHandler {
                await previous?.value
            } onCancel: {
                previous?.cancel()
            }
            await run()
        }
    }
}
