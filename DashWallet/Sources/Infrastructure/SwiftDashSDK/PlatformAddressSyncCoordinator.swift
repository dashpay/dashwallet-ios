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
import CoreData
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

#if DASHPAY
/// The coordinator's profile shielded-address store argument: a test passes its own; nil builds the live one.
typealias ProfileShieldedAddressStoreArgument = ProfileShieldedAddressStore?
/// The auto-publisher's dependencies: a test passes its own; nil builds the live ones.
typealias AutoPublishDependenciesArgument = PlatformAddressSyncCoordinator.AutoPublishDependencies?
#else
/// Profiles are a DashPay feature: without it the coordinator holds no profile store.
typealias ProfileShieldedAddressStoreArgument = Void?
typealias AutoPublishDependenciesArgument = Void?
#endif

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
    /// The one published read of the shielded holds: every display and plan of a
    /// shielded balance asks it whether the balance is held.
    @Published private(set) var shieldedHolds: ShieldedHoldState = .none
    @Published public private(set) var activeAddressCount: Int = 0
    @Published public private(set) var derivedAddresses: [DerivedPlatformAddress] = []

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
    /// The wallet the `derivedAddresses` snapshot was read for, set with it; nil while it is empty.
    private(set) var derivedAddressesWalletId: Data?
    private var platformAddressWallet: ManagedPlatformAddressWallet?

    /// Platform's minimum credits for one output of an address-funds transition (`min_output_amount`), from the SDK
    /// at the wallet's protocol version; nil while no address wallet runs.
    var minOutputAmountCredits: UInt64? { try? platformAddressWallet?.minOutputAmount() }
    private var modelContainer: ModelContainer?

    public var swiftDataContainer: ModelContainer? { modelContainer }

    /// Read-only handle to the live SDK wallet manager plus the wallet it was
    /// started for (nil until BLAST starts). The Sync Info diagnostic screens
    /// observe the manager's published sync mirrors (`dashPaySyncIsSyncing`,
    /// `shieldedSyncIsSyncing`, …) through this; lifecycle stays owned here.
    public var platformWalletManager: PlatformWalletManager? { walletManager }
    public var activeWalletId: Data? { wallet?.walletId }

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

    /// Long-lived resolver for the shielded sub-wallet bind in `performStart`.
    /// Stored (not local) because `MnemonicResolver` hands Rust an unretained
    /// pointer, so ARC must own it across the bind — mirrors SwiftExampleApp
    /// holding one `shieldedResolver` for the app lifetime. Reads the mnemonic
    /// from the keychain silently (no biometric prompt).
    private let shieldedResolver: MnemonicResolver
    /// The Shielded balance and the wallet and network it is for; internal so tests restore a scope.
    let shieldedBalances = ShieldedBalanceController()
    /// The active identity's Identity Shielded state for this session. Fed by
    /// `updateIdentityShieldedScope`, `markIdentityShieldedUnresolved` (missing inputs and
    /// `resetIdentityShieldedScopeForWipe`) and `identityShieldedSyncPassFinished`.
    let identityShielded: IdentityShieldedAccountStore
    #if DASHPAY
    /// The automatic write of the active identity's profile shielded address, for this session. Its scope is set on the line that sets `identityShielded`'s. Profiles are a DashPay feature.
    let profileShieldedAddress: ProfileShieldedAddressStore
    /// Publishes the active identity's shielded address on its profile by itself; ticked from the scope,
    /// Identity Shielded's and the store's state, the foreground, the registration status and the end of a
    /// pending Edit Profile save, a credits change of the identity included.
    let profileShieldedAddressAutoPublisher: ProfileShieldedAddressAutoPublisher
    private var autoPublishObservers = Set<AnyCancellable>()
    #endif
    private(set) var identityShieldedPassesSinceKnown = 0
    /// Whether a pass was running when the identity became known: its end is not counted.
    private var identityShieldedSkipsRunningPass = false
    private var identityShieldedFirstReadLogged = false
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

    private override convenience init() {
        let resolver = MnemonicResolver()
        self.init(
            identityShieldedStore: IdentityShieldedAccountStore(
                sdk: SwiftDashSDKIdentityShieldedCalls(
                    manager: { SwiftDashSDKHost.shared.manager }, resolver: resolver)),
            shieldedResolver: resolver)
    }

    /// What the Identity Shielded scope is resolved from: the bound wallet, its network, the SDK manager and the
    /// wallet's identities.
    struct IdentityShieldedScopeInputs {
        let walletId: Data
        let network: String
        let managerInstance: ObjectIdentifier
        let candidates: [IdentityShieldedIdentityCandidate]
    }

    /// Reads the scope's inputs for the coordinator, `nil` when there is no scope to hold; tests bring their own.
    typealias IdentityShieldedScopeInputsRead =
        @MainActor (PlatformAddressSyncCoordinator) -> IdentityShieldedScopeInputs?

    private let identityShieldedScopeInputs: IdentityShieldedScopeInputsRead
    /// The host's wallet and its stored identities while it is the selected wallet on the host's running network,
    /// readable before sync binds (offline included); `nil` otherwise (no wallet yet, or a switch in progress that
    /// may still hold the previous wallet). Tests bring their own.
    typealias LocalIdentityCandidates = (walletId: Data, candidates: [IdentityShieldedIdentityCandidate])

    private let localIdentityCandidates: @MainActor (PlatformAddressSyncCoordinator) -> LocalIdentityCandidates?

    #if DASHPAY
    /// What the auto-publisher is built over besides the profile store; tests bring their own.
    struct AutoPublishDependencies {
        let reader: ProfileShieldedAddressStateReading
        let record: ProfileShieldedAddressPublishRecord
        /// The profile coordinator: its writes and pending saves are another write; a save never carries the address.
        let profileCoordinator: DWProfileUpdateCoordinator
        let hasRegisteredUsername: @MainActor (IdentityShieldedScope) -> Bool
        /// The identity's credits as the app last saw them, and a read of them from Platform that answers the credits
        /// it read, nil when it failed or did not run.
        let identityCredits: @MainActor (IdentityShieldedScope) -> UInt64?
        let readIdentityCredits: @MainActor (IdentityShieldedScope) async -> UInt64?
        let log: (String) -> Void

        init(reader: ProfileShieldedAddressStateReading, record: ProfileShieldedAddressPublishRecord,
             profileCoordinator: DWProfileUpdateCoordinator,
             hasRegisteredUsername: @escaping @MainActor (IdentityShieldedScope) -> Bool,
             identityCredits: @escaping @MainActor (IdentityShieldedScope) -> UInt64? = { _ in nil },
             readIdentityCredits: @escaping @MainActor (IdentityShieldedScope) async -> UInt64? = { _ in nil },
             log: @escaping (String) -> Void = { DWLogger.log($0) }) {
            self.reader = reader
            self.record = record
            self.profileCoordinator = profileCoordinator
            self.hasRegisteredUsername = hasRegisteredUsername
            self.identityCredits = identityCredits
            self.readIdentityCredits = readIdentityCredits
            self.log = log
        }

        /// The host's SDK, the device's record, the app's profile coordinator and the identity's usernames (the
        /// pending contested label is not among them).
        @MainActor
        static func live() -> AutoPublishDependencies {
            AutoPublishDependencies(
                reader: PlatformAddressSyncCoordinator.liveProfileShieldedAddressReader(),
                record: ProfileShieldedAddressPublishRecord(defaults: .standard),
                profileCoordinator: .shared,
                hasRegisteredUsername: { scope in
                    let info = DWCurrentUserIdentityInfo.shared
                    return hasRegisteredUsername(scope: scope, snapshotIdentityId: info.identityId,
                                                 usernames: info.usernames)
                },
                // The one place the app holds the identity's credits, as Platform last answered them this session (no
                // cache); a read that changes them posts `.DWDashPayRegistrationStatusUpdated`, which ticks the
                // auto-publisher.
                identityCredits: { scope in
                    identityCredits(scope: scope, snapshot: DWCurrentUserIdentityInfo.shared.refreshedSnapshot())
                },
                readIdentityCredits: { scope in
                    let host = SwiftDashSDKHost.shared
                    let info = DWCurrentUserIdentityInfo.shared
                    let wallet = host.wallet
                    return await readIdentityCredits(
                        scope: scope, isContextReady: info.isCurrentNetworkContextReady, hostWalletId: wallet?.walletId,
                        hostNetwork: host.runningNetwork,
                        read: { identityId, network in
                            guard let wallet else { return .failure(CancellationError()) }
                            return await info.refreshBalanceFromNetwork(identityId: identityId, wallet: wallet,
                                                                        network: network)
                        },
                        log: { DWLogger.log("AUTO-PUBLISH " + $0) })
                })
        }

        /// A read of the scope's identity credits from Platform runs only while the host's network context is ready and
        /// it runs the scope's wallet and network, and reads the scope's identity: the credits it answered, nil when it
        /// did not run or failed. Why it did not run, or the type of the error it failed with, is logged.
        @MainActor
        static func readIdentityCredits(scope: IdentityShieldedScope, isContextReady: Bool, hostWalletId: Data?,
                                        hostNetwork: Network?,
                                        read: @MainActor (_ identityId: Data, Network) async -> Result<UInt64, Error>,
                                        log: (String) -> Void) async -> UInt64? {
            let skipped: String? = if !isContextReady {
                "contextNotReady"
            } else if hostWalletId != scope.walletId {
                "otherWallet"
            } else if let hostNetwork, IdentityShieldedScope.networkKey(hostNetwork) == scope.network {
                nil
            } else {
                "otherNetwork"
            }
            if let skipped {
                log("creditsRead skipped reason=\(skipped)")
                return nil
            }
            guard let hostNetwork else { return nil }
            switch await read(scope.identityId, hostNetwork) {
            case .success(let credits):
                return credits
            case .failure(let error):
                log("creditsRead failed error=\(type(of: error))")
                return nil
            }
        }

        /// The credits Platform answered this session for the snapshot's identity (never its cached balance), which
        /// count only when the snapshot is of the scope's identity: after a switch of wallet or identity the snapshot
        /// may still hold the one before.
        static func identityCredits(scope: IdentityShieldedScope,
                                    snapshot: DWCurrentUserIdentityInfo.Snapshot) -> UInt64? {
            snapshot.identityId == scope.identityId ? snapshot.networkReadCredits : nil
        }

        /// The identity snapshot's usernames count only when the snapshot is of the scope's identity: after a switch
        /// of wallet or identity the snapshot may still hold the one before.
        static func hasRegisteredUsername(scope: IdentityShieldedScope, snapshotIdentityId: Data?,
                                          usernames: [String]) -> Bool {
            snapshotIdentityId == scope.identityId && !usernames.isEmpty
        }
    }
    #endif

    /// Evaluates the hold predicate for the bound wallet, `nil` when there is none; tests bring their own.
    typealias ShieldedHoldReading = @MainActor (PlatformAddressSyncCoordinator) -> ShieldedHoldRead?

    private let shieldedHoldReading: ShieldedHoldReading
    private let holdClock: () -> Date
    private let holdLog: (String) -> Void
    /// Asks for a shielded sync pass now.
    private let shieldedPassRequest: @MainActor (PlatformAddressSyncCoordinator) -> Void
    /// Waits between the passes asked after an outcome.
    private let outcomeSleep: (TimeInterval) async throws -> Void
    /// Whether a shielded sync pass is running now.
    private let isShieldedPassRunning: @MainActor (PlatformAddressSyncCoordinator) -> Bool
    /// Shielded's (account 0) spendable credits in the SDK's local store for the scope's wallet, which leave out the
    /// notes a running spend reserves; `nil` when it cannot be read.
    typealias ShieldedLocalCreditsRead =
        @MainActor (PlatformAddressSyncCoordinator, ShieldedBalanceController.Scope) async -> UInt64?

    private let shieldedLocalCredits: ShieldedLocalCreditsRead

    init(
        identityShieldedStore: IdentityShieldedAccountStore,
        shieldedResolver: MnemonicResolver = MnemonicResolver(),
        notificationCenter: NotificationCenter = .default,
        identityShieldedScopeInputs: @escaping IdentityShieldedScopeInputsRead = {
            $0.liveIdentityShieldedScopeInputs()
        },
        localIdentityCandidates: @escaping @MainActor (PlatformAddressSyncCoordinator)
            -> LocalIdentityCandidates? = { $0.selectedHostWalletIdentityCandidates() },
        profileShieldedAddressStore: ProfileShieldedAddressStoreArgument = nil,
        autoPublish: AutoPublishDependenciesArgument = nil,
        shieldedHoldReading: ShieldedHoldReading? = nil,
        holdClock: @escaping () -> Date = Date.init,
        holdLog: @escaping (String) -> Void = { DWLogger.log($0) },
        isShieldedPassRunning: @escaping @MainActor (PlatformAddressSyncCoordinator) -> Bool = {
            $0.walletManager?.shieldedSyncIsSyncing ?? false
        },
        shieldedPassRequest: (@MainActor (PlatformAddressSyncCoordinator) -> Void)? = nil,
        outcomeSleep: @escaping (TimeInterval) async throws -> Void = {
            try await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000))
        },
        shieldedLocalCredits: ShieldedLocalCreditsRead? = nil
    ) {
        self.identityShielded = identityShieldedStore
        #if DASHPAY
        let profileStore = profileShieldedAddressStore ?? Self.liveProfileShieldedAddressStore()
        self.profileShieldedAddress = profileStore
        let autoPublish = autoPublish ?? .live()
        let profileCoordinator = autoPublish.profileCoordinator
        self.profileShieldedAddressAutoPublisher = ProfileShieldedAddressAutoPublisher(
            store: profileStore, reader: autoPublish.reader, record: autoPublish.record,
            sources: .init(
                hasRegisteredUsername: autoPublish.hasRegisteredUsername,
                isOtherWriteInFlight: { [weak profileCoordinator] in
                    profileCoordinator?.isWriting == true || profileCoordinator?.savePending == true
                },
                identityCredits: autoPublish.identityCredits,
                readIdentityCredits: autoPublish.readIdentityCredits),
            log: autoPublish.log)
        #endif
        self.shieldedResolver = shieldedResolver
        self.identityShieldedScopeInputs = identityShieldedScopeInputs
        self.localIdentityCandidates = localIdentityCandidates
        self.shieldedHoldReading = shieldedHoldReading ?? { $0.liveShieldedHoldRead() }
        self.holdClock = holdClock
        self.holdLog = holdLog
        self.isShieldedPassRunning = isShieldedPassRunning
        self.shieldedPassRequest = shieldedPassRequest ?? { $0.requestShieldedPass() }
        self.outcomeSleep = outcomeSleep
        self.shieldedLocalCredits = shieldedLocalCredits ?? { await $0.liveShieldedLocalCredits(scope: $1) }
        super.init()
        identityShieldedStore.passRequest = { [weak self] in
            guard let self else { return }
            // The active identity's account can answer now: the hold is evaluated again with it.
            self.evaluateShieldedHolds(trigger: "identity-prepared")
            self.shieldedPassRequest(self)
        }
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
            .sink { [weak self] state in
                guard let self else { return }
                self.shieldedBalanceState = state
                // An available balance whose holds are not read yet is shown held (`unread`).
                self.publishShieldedHolds(held: self.shieldedHolds.held, balanceAvailable: state.isAvailable)
            }
            .store(in: &balanceObservers)
        shieldedBalances.scopeDidChange = { [weak self] scope in self?.shieldedBalanceScopeDidChange(scope) }
        $isShieldedBalanceReconciling
            .sink { [weak self] reconciling in
                guard let self else { return }
                self.publishShieldedHolds(held: self.shieldedHolds.held, reconciling: reconciling)
            }
            .store(in: &balanceObservers)
        Publishers.CombineLatest(shieldedBalances.$lastError, shieldedBalances.$syncStartError)
            .sink { [weak self] restoreError, startError in
                self?.shieldedInitializationError = startError ?? restoreError
            }
            .store(in: &balanceObservers)
        #if DASHPAY
        // Registration confirmed, identity recovered, «Set as Main Identity» and
        // a balance refresh all end in this notification, which
        // `DWCurrentUserIdentityInfo` posts after it dropped its snapshot.
        notificationCenter.publisher(for: .DWDashPayRegistrationStatusUpdated)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refreshIdentityShieldedScope(trigger: "identity-change") }
            .store(in: &balanceObservers)
        #endif
        notificationCenter.publisher(for: SwiftDashSDKWalletState.activeWalletDidChangeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refreshIdentityShieldedScope(trigger: "wallet-change") }
            .store(in: &balanceObservers)
        #if DASHPAY
        observeAutoPublishTicks(identityShieldedStore: identityShieldedStore, profileCoordinator: profileCoordinator,
                                notificationCenter: notificationCenter)
        #endif
    }

    #if DASHPAY
    /// Every source that can change the automatic publish's decision ticks it. A `@Published` value is sent before
    /// it is stored, so the tick runs on the next main-actor turn.
    private func observeAutoPublishTicks(identityShieldedStore: IdentityShieldedAccountStore,
                                         profileCoordinator: DWProfileUpdateCoordinator,
                                         notificationCenter: NotificationCenter) {
        let tick: () -> Void = { [weak publisher = profileShieldedAddressAutoPublisher] in
            Task { @MainActor in publisher?.tick() }
        }
        let store = profileShieldedAddress
        store.$scope.sink { _ in tick() }.store(in: &autoPublishObservers)
        store.$state.sink { _ in tick() }.store(in: &autoPublishObservers)
        identityShieldedStore.$state.sink { _ in tick() }.store(in: &autoPublishObservers)
        profileCoordinator.$savePending.filter { !$0 }.sink { _ in tick() }.store(in: &autoPublishObservers)
        profileCoordinator.$reservation.filter { $0 == nil }.sink { _ in tick() }.store(in: &autoPublishObservers)
        for name in [UIApplication.didBecomeActiveNotification, .DWDashPayRegistrationStatusUpdated] {
            notificationCenter.publisher(for: name).sink { _ in tick() }.store(in: &autoPublishObservers)
        }
        // A completed top-up or the return to the foreground may have raised the credits a refused write waits for.
        for name in [IdentityTopUpDidComplete.name, UIApplication.didBecomeActiveNotification] {
            notificationCenter.publisher(for: name)
                .sink { [weak publisher = profileShieldedAddressAutoPublisher] _ in
                    Task { @MainActor in publisher?.readCreditsIfARefusalWaits() }
                }
                .store(in: &autoPublishObservers)
        }
    }

    /// A reader of the active identity's profile over the host's SDK; the section reads through one of its own.
    static func liveProfileShieldedAddressReader() -> ProfileShieldedAddressReader {
        let host = SwiftDashSDKHost.shared
        return ProfileShieldedAddressReader(
            calls: SwiftDashSDKProfileShieldedAddressCalls(
                manager: { host.manager }, wallet: { host.wallet }, sdk: { host.sdk },
                network: { host.runningNetwork }),
            record: ProfileShieldedAddressPublishRecord(defaults: .standard))
    }

    /// The store over the host's SDK and the profile coordinator.
    private static func liveProfileShieldedAddressStore() -> ProfileShieldedAddressStore {
        ProfileShieldedAddressStore(reader: liveProfileShieldedAddressReader(), writer: DWProfileUpdateCoordinator.shared)
    }
    #endif

    /// Asks the running manager for a shielded sync pass now; the identity's store asks once its account is prepared.
    private func requestShieldedPass() {
        guard let manager = walletManager else { return }
        Task { @MainActor in
            do {
                try await manager.syncShieldedNow()
            } catch {
                DWLogger.log("IDENTITY-SHIELDED pass request failed reason=\(AppLogMessage.errorSummary(error))")
            }
        }
    }

    // MARK: - Shielded holds

    /// The passes asked after the last outcome; cancelled by a new outcome, a wallet switch, a wipe, a stop and a
    /// network switch.
    private var outcomePassesTask: Task<Void, Never>?

    /// A spend that started on `account` of the balance's `scope`: held from its start (`.pending`) until it sent
    /// nothing for certain and a read of the store issued at or after the outcome is applied, or until the second
    /// completed pass of its own scope after its outcome's second (`passesToRelease` counts them down); then its rows
    /// decide.
    private struct ShieldedSpendMark {
        let scope: ShieldedBalanceController.Scope
        let account: UInt32
        /// Sent or not known: completed passes still to count, only those completed after `outcomeSecond`.
        var passesToRelease: Int?
        /// The wall-clock second of the outcome, against which a pass's completion second is compared.
        var outcomeSecond: UInt64?
        /// Sent nothing: the local read issued at the outcome; the mark goes once it, or a later read, is applied.
        var releaseOnRead: UInt64?
    }

    private var shieldedSpendMarks: [UUID: ShieldedSpendMark] = [:]

    /// Reads the holds again and checks a spend from `account` without marking anything: a screen's last check
    /// before the PIN; `beginShieldedSpend` checks again right before the SDK call.
    func checkShieldedSpendNow(account: UInt32, walletId: Data) throws {
        evaluateShieldedHolds(trigger: "spend-check")
        try checkShieldedSpend(account: account, walletId: walletId)
    }

    /// Whether a spend from `account` of `walletId` may start on the published read: refused while the published
    /// holds are not the Shielded balance's own, or the spend's wallet is not the balance's (`.balanceNotRead`), or
    /// while `account` is held.
    func checkShieldedSpend(account: UInt32, walletId: Data) throws {
        guard let balanceScope = shieldedBalances.scope, shieldedHoldScope == balanceScope,
              balanceScope.walletId == walletId else {
            throw ShieldedSpendRefusal.balanceNotRead
        }
        if let reason = shieldedHolds.reason(of: account) { throw ShieldedSpendRefusal.held(reason) }
    }

    /// Reads the holds again, refuses as `checkShieldedSpend` does, and otherwise marks `account` held by this spend
    /// before the SDK call starts, so nothing else plans or starts from it meanwhile.
    func beginShieldedSpend(account: UInt32, walletId: Data) throws -> ShieldedSpendTicket {
        evaluateShieldedHolds(trigger: "spend-start")
        do {
            try checkShieldedSpend(account: account, walletId: walletId)
        } catch {
            DWLogger.log("Shielded spend refused \(IdentityShieldedLog.source(account)): \(error)")
            throw error
        }
        guard let scope = shieldedBalances.scope else { throw ShieldedSpendRefusal.balanceNotRead }
        let ticket = ShieldedSpendTicket(id: UUID(), account: account)
        shieldedSpendMarks[ticket.id] = ShieldedSpendMark(scope: scope, account: account, passesToRelease: nil)
        publishShieldedHolds(held: shieldedHolds.held)
        return ticket
    }

    /// The spend of `ticket` has an outcome. Nothing sent for certain: the mark goes once Shielded's balance is read
    /// from the store (an identity account's at once). Sent or not known: it stays until the second pass completed after
    /// the outcome's second. Either way the sync owner hears the outcome. A mark dropped with its balance's scope is
    /// not looked at again.
    func endShieldedSpend(_ ticket: ShieldedSpendTicket, sentNothing: Bool) {
        guard let mark = shieldedSpendMarks[ticket.id] else { return }
        guard sentNothing else {
            waitForPasses(ticket)
            return
        }
        // Evidence a pass read before this rejection may hold the rejected row, published or not, on any account and
        // whatever other spend marks it: that pass ends no hold from it (AC-17). Counted now, before any read.
        shieldedHoldGrowth &+= 1
        guard mark.account == 0 else {
            // The identity's balance is read again by the outcome (`shieldedSpendOutcome`).
            releaseSentNothing(ticket)
            return
        }
        // The SDK reserved the spend's notes and has released them now. A pass that ran meanwhile reported a balance
        // without them; no pass's balance is applied (`shieldedPassCompleted` reads the store instead). The mark goes
        // once a read of the store issued now or later is applied; a read that fails leaves it to the next trigger
        // (a completed pass, the outcome's passes asked below).
        var marked = mark
        marked.releaseOnRead = readShieldedBalanceLocally()
        shieldedSpendMarks[ticket.id] = marked
        shieldedSpendOutcome()
    }

    /// A spend that sent nothing for certain: its mark goes now, and the sync owner hears the outcome.
    private func releaseSentNothing(_ ticket: ShieldedSpendTicket) {
        guard let mark = shieldedSpendMarks.removeValue(forKey: ticket.id) else { return }
        var releasingPending: Set<UInt32> = []
        // Its own pending row was the only spend on the account: a failed row holds nothing.
        if !shieldedSpendMarks.values.contains(where: { $0.scope == mark.scope && $0.account == mark.account }) {
            releasingPending = [mark.account]
        }
        // Published whether or not the read below finds a wallet to read.
        publishShieldedHolds(held: shieldedHolds.held)
        shieldedSpendOutcome(releasingPending: releasingPending)
    }

    /// A spend that was sent or whose outcome is not known: its mark stays until the second pass completed after
    /// the outcome's second, and the sync owner hears the outcome. Passes are serialized, so the second one started
    /// after the first ended, after the outcome; a pass completed earlier but delivered later is not counted.
    private func waitForPasses(_ ticket: ShieldedSpendTicket) {
        guard var mark = shieldedSpendMarks[ticket.id] else { return }
        mark.passesToRelease = 2
        mark.outcomeSecond = UInt64(max(0, holdClock().timeIntervalSince1970))
        mark.releaseOnRead = nil
        shieldedSpendMarks[ticket.id] = mark
        publishShieldedHolds(held: shieldedHolds.held)
        shieldedSpendOutcome()
    }

    /// Shielded's spendable credits from the SDK's local store, read through the host's manager while it is the bound
    /// one and the scope is the selected wallet's; `nil` otherwise or when the read fails.
    /// A binding change is read again, as the restore's read is; an account with no history proves nothing.
    private func liveShieldedLocalCredits(scope: ShieldedBalanceController.Scope) async -> UInt64? {
        guard let manager = walletManager, SwiftDashSDKHost.shared.manager === manager,
              let network = UInt32(scope.network).flatMap(Network.init(rawValue:)),
              isSelectedWalletScope(walletId: scope.walletId, network: network),
              case .ready(let snapshot)? = try? await ShieldedBalanceController.readLocalSnapshot(
                  load: { try await manager.localShieldedBalanceSnapshot(walletId: scope.walletId) },
                  isBindingChange: { ($0 as? ShieldedLocalBalanceReadError) == .bindingChanged }),
              let account = snapshot.accounts[0]
        else { return nil }
        switch account.source {
        case .noHistory: return nil
        case .restored, .scannedThisSession: return account.spendableCredits
        }
    }

    /// A completed pass of the balance's scope counts down the marks of that scope that wait for passes, and
    /// releases those it was the last pass for, published whether or not the pass's read finds a wallet to read.
    /// Another wallet's passes count nothing for them.
    private func releaseShieldedSpendMarks(completedSecond: UInt64?) {
        guard let scope = shieldedBalances.scope else { return }
        var released = false
        for (id, var mark) in shieldedSpendMarks where mark.scope == scope {
            guard let passes = mark.passesToRelease else { continue }
            // A pass that completed by the outcome's second may have read the balance before the spend landed.
            if let completedSecond, let outcomeSecond = mark.outcomeSecond, completedSecond <= outcomeSecond {
                continue
            }
            if passes <= 1 {
                shieldedSpendMarks[id] = nil
                released = true
            } else {
                mark.passesToRelease = passes - 1
                shieldedSpendMarks[id] = mark
            }
        }
        if released { publishShieldedHolds(held: shieldedHolds.held) }
    }

    /// Local reads of Shielded's balance issued and the last one applied: a read applies only above the last.
    private var issuedShieldedReads: UInt64 = 0
    private var appliedShieldedRead: UInt64 = 0
    /// Completed passes whose own balance read is on screen: a hold figure waits for these (`ShieldedHoldFigureBaseline`).
    private var shieldedReadPassCount = 0

    /// Reads Shielded's (account 0) balance from the SDK's store, which leaves out the notes a running spend reserves,
    /// and applies it unless a later read was applied, the balance's scope changed, or a transient zero is held
    /// (`isShieldedBalanceReconciling`). Applying it releases the sent-nothing marks waiting for this read or an earlier
    /// one. The only way a balance from a pass reaches the screen: a pass's own figure may have been read while a
    /// spend held its notes. Returns the read's number.
    ///
    /// `then` hears whether the balance on screen is now at least as new as this read: true when it was applied, a
    /// later one was, a transient zero is held, or there is no balance to read; false when the read failed or the
    /// scope changed.
    @discardableResult
    func readShieldedBalanceLocally(
        acceptingZero: Bool = false, then: (@MainActor (Bool) -> Void)? = nil
    ) -> UInt64 {
        issuedShieldedReads &+= 1
        let read = issuedShieldedReads
        guard let scope = shieldedBalances.scope else {
            then?(true)
            return read
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            let credits = await self.shieldedLocalCredits(self, scope)
            guard let credits, self.shieldedBalances.scope == scope else {
                then?(false)
                return
            }
            guard read > self.appliedShieldedRead,
                  acceptingZero || !(self.isShieldedBalanceReconciling && credits == 0) else {
                then?(true)
                return
            }
            self.appliedShieldedRead = read
            self.shieldedBalances.accept(credits: credits)
            self.releaseSentNothingMarks(readUpTo: read, scope: scope)
            then?(true)
        }
        return read
    }

    /// Releases the sent-nothing marks of `scope` whose read is `read` or earlier.
    private func releaseSentNothingMarks(readUpTo read: UInt64, scope: ShieldedBalanceController.Scope) {
        let tickets = shieldedSpendMarks.filter {
            $0.value.scope == scope && $0.value.passesToRelease == nil && ($0.value.releaseOnRead.map { $0 <= read } ?? false)
        }
        for (id, mark) in tickets { releaseSentNothing(ShieldedSpendTicket(id: id, account: mark.account)) }
    }

    /// A shielded spend's outcome (confirmed, rejected or unknown), from every route: evaluates the hold now, reads
    /// the identity's balance again, asks for a pass now and 4, 12 and 24 s later. Asking ends no hold: a completed
    /// pass whose evidence was read after every hold published before it, and that finds the notes, does; a pass
    /// whose evidence a newer hold overtook asks for one more itself (`shieldedPassCompleted`).
    func shieldedSpendOutcome(releasingPending: Set<UInt32> = []) {
        evaluateShieldedHolds(trigger: "outcome", releasingPending: releasingPending)
        if identityShielded.scope != nil {
            Task { [identityShielded] in await identityShielded.syncPassFinished() }
        }
        shieldedPassRequest(self)
        outcomePassesTask?.cancel()
        let scope = shieldedHoldScope
        outcomePassesTask = Task { [weak self, outcomeSleep] in
            for wait in [TimeInterval(4), 8, 12] {
                do { try await outcomeSleep(wait) } catch { return }
                guard let self, !Task.isCancelled, self.shieldedHoldScope == scope else { return }
                self.shieldedPassRequest(self)
            }
        }
    }

    /// The wallet and network the published holds were read for: the Shielded balance's (`shieldedBalances.scope`).
    /// Only a change of the balance's scope drops them (`shieldedBalanceScopeDidChange`).
    private var shieldedHoldScope: ShieldedBalanceController.Scope?
    /// Which held figures have a balance read beside them; reset with the holds' wallet.
    private var shieldedHoldFigures = ShieldedHoldFigureBaseline()
    /// Counts the evaluations other than a pass's ending read (a pass whose hold read failed counts here too) that
    /// changed the held set the published read had
    /// (`ShieldedBalanceHoldPredicate.changes`): a new account held, another row on one already held, whatever its
    /// timestamp, or a hold released. A spend that sent nothing for certain counts at its outcome (`endShieldedSpend`),
    /// whether or not a published read held its row (AC-17). A pass's evidence read before such
    /// a change may lack a newer row or still hold the released one, so the pass ends no hold from it and publishes
    /// none of it. A re-publish of the same set (a check before the PIN, a spend's start, a restore, a scope refresh)
    /// and a row that only changed its status are not a change.
    /// Known conservative case: evidence that already saw a row which a non-pass evaluation publishes first during the
    /// pass's balance read is refused too, and that pass asks for one more.
    private var shieldedHoldGrowth: UInt64 = 0
    /// The number (`shieldedPassCount` at its event) of the newest pass that published as ending; an older pass completing
    /// after it publishes nothing from its older evidence.
    private var shieldedHoldPass = 0

    /// Evaluates the hold predicate for the bound wallet and publishes it: at launch and sync start, at each
    /// completed shielded sync pass, and when a transfer's outcome asks. Logs a hold's start, its end with its age
    /// and, for a wallet read the first time, each hold present. No timer ends a hold, and only a completed pass
    /// (`endsHolds`, after it applied its balance) ends one: another trigger can find the notes in the store before
    /// the balance that counts them was read, so a check that read keeps every hold already published with its
    /// figure (`keeping`). A check that could not read keeps the holds and drops every figure, on every trigger: it
    /// cannot tell whether a newer transfer holds the account. A figure is published only beside a balance read taken
    /// after the newest row holding the account (`ShieldedHoldFigureBaseline`). The holds are the Shielded balance's
    /// wallet and network's: a read with nothing to read (no manager yet, a runtime rebuilt for the same wallet)
    /// changes nothing, and only a change of the balance's scope drops them.
    ///
    /// `releasingPending`: accounts whose spend just sent nothing for certain and no other spend marks; their pending
    /// hold is not kept by a non-pass read that no longer holds them (its row failed: a certain rejection holds
    /// nothing, AC-17).
    ///
    /// Returns whether it published an ending read: `endsHolds` with a read that found its wallet and did not fail.
    @discardableResult
    func evaluateShieldedHolds(
        trigger: String, endsHolds: Bool = false, releasingPending: Set<UInt32> = [],
        reading: ShieldedHoldRead?? = nil
    ) -> Bool {
        guard let fresh = reading ?? shieldedHoldReading(self) else { return false }
        let ends = endsHolds && !fresh.readFailed
        let now = holdClock()
        let readScope = ShieldedBalanceController.Scope(walletId: fresh.scope.walletId, network: fresh.scope.network)
        let previous = shieldedHoldScope == readScope ? shieldedHolds.held : nil
        var read = fresh.readFailed
            ? failedHoldRead(fresh, previous: previous ?? [:], now: now, trigger: trigger) : fresh
        if !endsHolds, !read.readFailed {
            let kept = (previous ?? [:]).filter { !(releasingPending.contains($0.key) && $0.value.reason == .pending) }
            read = ShieldedHoldRead(
                scope: read.scope, held: ShieldedBalanceHoldPredicate.keeping(kept, read.held),
                readFailed: read.readFailed)
        }
        if !ends, ShieldedBalanceHoldPredicate.changes(previous, to: read.held) {
            shieldedHoldGrowth &+= 1
        }
        for (account, hold) in read.held.sorted(by: { $0.key < $1.key }) where previous?[account] == nil {
            let source = IdentityShieldedLog.source(account)
            if previous == nil {
                holdLog("SHIELDED-HOLD present \(source) reason=\(hold.reason.logName) "
                    + "age_s=\(Self.ageInSeconds(since: hold.since, now: now)) trigger=\(trigger)")
            } else {
                holdLog("SHIELDED-HOLD start \(source) reason=\(hold.reason.logName) trigger=\(trigger)")
            }
        }
        for (account, hold) in (previous ?? [:]).sorted(by: { $0.key < $1.key }) where read.held[account] == nil {
            holdLog("SHIELDED-HOLD end \(IdentityShieldedLog.source(account)) "
                + "age_s=\(Self.ageInSeconds(since: hold.since, now: now))")
        }
        if readScope != shieldedHoldScope {
            outcomePassesTask?.cancel()
            shieldedHoldFigures = ShieldedHoldFigureBaseline()
        }
        shieldedHoldScope = readScope
        let held = shieldedHoldFigures.publishing(read.held, passCount: shieldedReadPassCount)
        publishShieldedHolds(held: held)
        return ends
    }

    /// A read whose rows or notes could not be fetched: the holds published for the same wallet stay, and every
    /// candidate in `read.held` is held as well.
    private func failedHoldRead(
        _ read: ShieldedHoldRead, previous: [UInt32: ShieldedBalanceHold], now: Date, trigger: String
    ) -> ShieldedHoldRead {
        holdLog("SHIELDED-HOLD read failed trigger=\(trigger)")
        return ShieldedHoldRead(
            scope: read.scope,
            held: ShieldedBalanceHoldPredicate.heldAfterFailedRead(
                previous: previous, candidates: Array(read.held.keys), now: now),
            readFailed: true)
    }

    /// The identity's store follows the published read for its own account only.
    private func applyIdentityShieldedHold(_ holds: ShieldedHoldState) {
        guard let account = identityShielded.accountIndex else { return }
        identityShielded.setHeld(holds.isHeld(account), missingCredits: holds.held[account]?.missingCredits)
    }

    /// The Shielded balance is now for another wallet or network, or for none (a wallet or network switch, a wipe):
    /// the holds of the old one are dropped, and the new one is held as `unread` until its first read (after its
    /// restore, `prepareLocalShieldedState`). Spend marks stay with their own scope, which `publishShieldedHolds`
    /// counts only while it is the balance's: a spend still running when its wallet comes back holds it again.
    private func shieldedBalanceScopeDidChange(_ scope: ShieldedBalanceController.Scope?) {
        if shieldedHoldScope != nil, shieldedHoldScope != scope {
            holdLog("SHIELDED-HOLD dropped reason=balance-scope-changed")
            outcomePassesTask?.cancel()
            outcomePassesTask = nil
            shieldedHoldScope = nil
            shieldedHoldFigures = ShieldedHoldFigureBaseline()
        }
        publishShieldedHolds(held: shieldedHoldScope == nil ? [:] : shieldedHolds.held)
    }

    /// Publishes `held` with the coordinator's other inputs: the transient zero (`reconciling`, given by its sink
    /// before the property stores it), the running spends of the balance's scope, and `unread` while an available
    /// balance (`balanceAvailable`, likewise) has no hold read of its own scope yet.
    private func publishShieldedHolds(
        held: [UInt32: ShieldedBalanceHold], reconciling: Bool? = nil, balanceAvailable: Bool? = nil
    ) {
        let balanceScope = shieldedBalances.scope
        let state = ShieldedHoldState(
            held: held, shieldedReconciling: reconciling ?? isShieldedBalanceReconciling, scope: shieldedHoldScope,
            spending: Set(shieldedSpendMarks.values.filter { $0.scope == balanceScope }.map(\.account)),
            unread: (balanceAvailable ?? shieldedBalanceState.isAvailable) && balanceScope != nil
                && shieldedHoldScope != balanceScope)
        guard state != shieldedHolds else { return }
        shieldedHolds = state
        // After the read is published, so a reader of both sees the hold before the store's Syncing.
        applyIdentityShieldedHold(state)
    }

    private static func ageInSeconds(since: Date, now: Date) -> Int {
        max(0, Int(now.timeIntervalSince(since)))
    }

    /// The bound wallet's holds, from the model container of the running manager, while that wallet is the
    /// selected one on the running network. A paid address is the wallet's when one of its shielded accounts
    /// (Shielded and the registered identities') owns it, asked through History's ownership cache; an account that
    /// cannot answer leaves it unknown, which keeps the hold.
    private func liveShieldedHoldRead() -> ShieldedHoldRead? {
        // The balance's wallet and network, the host's manager and container: a stop keeps the balance, and with it
        // what its holds are read for.
        guard let balanceScope = shieldedBalances.scope,
              let network = UInt32(balanceScope.network).flatMap(Network.init(rawValue:)),
              isSelectedWalletScope(walletId: balanceScope.walletId, network: network),
              let manager = SwiftDashSDKHost.shared.manager,
              let container = SwiftDashSDKHost.shared.modelContainer
        else { return nil }
        let walletId = balanceScope.walletId
        guard let scope = SwiftDashSDKWalletSource.ownershipScope(
                  walletId: walletId, manager: manager, network: network)
        else { return nil }
        let ownership = SwiftDashSDKWalletSource.shieldedAddressOwnership
        return shieldedHoldRead(in: container.mainContext, scope: scope) { address, accounts in
            ownership.owner(of: address, accounts: accounts, scope: scope)
        }
    }

    /// The shielded accounts of `walletId` a paid output is asked about: Shielded, every registered identity's
    /// account of the wallet (main or not: the SDK binds each one whose viewing key it keeps, and scans it), and the
    /// active identity's account once its preparation finished. An account the SDK has not bound answers «not own»
    /// (`ShieldedAddressOwnership.owner`): no scan finds a note on it, so a hold waiting for one would never end.
    func shieldedHoldCandidates(walletId: Data) -> [UInt32] {
        var accounts = [UInt32(0)]
        for account in identityShieldedAccounts(ofWallet: walletId) + (identityShielded.preparedAccountIndex.map { [$0] } ?? [])
            where !accounts.contains(account) {
            accounts.append(account)
        }
        return accounts
    }

    /// One evaluation of the predicate over `context` for `scope`'s wallet; `owner` answers a paid address among
    /// the candidates.
    func shieldedHoldRead(
        in context: ModelContext, scope: ShieldedOwnershipScope,
        owner: (Data, [UInt32]) -> ShieldedAddressOwner
    ) -> ShieldedHoldRead {
        let candidates = shieldedHoldCandidates(walletId: scope.walletId)
        guard let held = ShieldedBalanceHoldPredicate.read(
            in: context, walletId: scope.walletId, candidates: candidates, owner: { owner($0, candidates) })
        else {
            // A failed fetch holds every candidate; `evaluateShieldedHolds` keeps the published holds too.
            return ShieldedHoldRead(
                scope: scope,
                held: ShieldedBalanceHoldPredicate.heldAfterFailedRead(
                    previous: [:], candidates: candidates, now: holdClock()),
                readFailed: true)
        }
        return ShieldedHoldRead(scope: scope, held: held)
    }

    // MARK: - Identity Shielded scope

    private static var launchSpendLogDone = false

    /// Logs, once per process, the pending shielded spends of the first selected, bound wallet whose shielded
    /// sync is started or already running (also when the start fails) while the model container is open.
    private func logUnsettledSpendsOncePerProcess(walletId: Data) {
        guard !Self.launchSpendLogDone, let container = SwiftDashSDKHost.shared.modelContainer else { return }
        Self.launchSpendLogDone = true
        ShieldedTransferCoordinator.logUnsettledSpendsAtLaunch(
            in: container.mainContext, walletId: walletId, now: Date())
    }

    /// Pushes the scope for the bound wallet and its active identity into the store. The scope is nil without a
    /// bound wallet and manager, without the host's own manager, without a running network on which the wallet is
    /// selected, without readable identities, or without an active (registered and main) identity. When the
    /// inputs are missing the selected host wallet's stored identities decide `noIdentity` if none is active, else
    /// the store turns unresolved (a decided scope logs `active identity not resolved trigger=reset`); inputs
    /// without an active identity decide `noIdentity`.
    func refreshIdentityShieldedScope(trigger: String) {
        defer { evaluateShieldedHolds(trigger: trigger) }
        guard let inputs = identityShieldedScopeInputs(self) else {
            if !decideNoIdentityFromStoredIdentities(trigger: trigger) {
                markIdentityShieldedUnresolved(trigger: "reset")
            }
            return
        }
        updateIdentityShieldedScope(walletId: inputs.walletId, network: inputs.network,
                                    candidates: inputs.candidates, managerInstance: inputs.managerInstance,
                                    trigger: trigger)
    }

    /// The live inputs: the bound wallet and manager, only while they are the selected wallet's on the running
    /// network and the host's manager.
    private func liveIdentityShieldedScopeInputs() -> IdentityShieldedScopeInputs? {
        let walletId = wallet?.walletId
        return Self.identityShieldedScopeInputs(
            managers: (bound: walletManager, host: SwiftDashSDKHost.shared.manager), walletId: walletId,
            network: runningNetwork,
            isSelected: { [weak self] in self?.isSelectedWalletScope(walletId: $0, network: $1) ?? false },
            candidates: { [modelContainer] walletId, network in
                #if DASHPAY
                modelContainer.flatMap {
                    DWCurrentUserIdentityInfo.shared.identityShieldedCandidates(
                        walletId: walletId, network: network, container: $0)
                }
                #else
                // Identities are a DashPay feature: without it the wallet has no identity scope.
                nil
                #endif
            })
    }

    /// The scope's inputs, or `nil` without a bound manager, wallet or running network, for a wallet that is not
    /// the selected one on that network, for a manager that is not the host's, or without the wallet's identities.
    static func identityShieldedScopeInputs(
        managers: (bound: AnyObject?, host: AnyObject?), walletId: Data?, network: Network?,
        isSelected: (Data, Network) -> Bool,
        candidates: (_ walletId: Data, _ network: Network) -> [IdentityShieldedIdentityCandidate]?
    ) -> IdentityShieldedScopeInputs? {
        guard let manager = managers.bound, let walletId, let network, isSelected(walletId, network),
              managers.host === manager,
              let candidates = candidates(walletId, network) else { return nil }
        return IdentityShieldedScopeInputs(
            walletId: walletId, network: IdentityShieldedScope.networkKey(network),
            managerInstance: ObjectIdentifier(manager), candidates: candidates)
    }

    /// `storedIdentitiesWallet`: the wallet whose stored identities decided, when there are no scope inputs
    /// (`walletId` is then `nil`); a "no identity" verdict belongs to the wallet it was decided for.
    func updateIdentityShieldedScope(walletId: Data?, network: String?,
                                     candidates: [IdentityShieldedIdentityCandidate],
                                     managerInstance: ObjectIdentifier?, trigger: String = "update",
                                     storedIdentitiesWallet: Data? = nil) {
        let scope = IdentityShieldedScopeResolver.scope(walletId: walletId, network: network, candidates: candidates,
                                                        managerInstance: managerInstance)
        let noIdentityWallet = scope == nil ? (walletId ?? storedIdentitiesWallet) : nil
        // Recorded with or without an identity in scope: the bind scans every identity account of the wallet.
        let walletAccounts = walletId.map { walletId in
            IdentityShieldedWalletAccounts(
                walletId: walletId,
                accounts: candidates.filter(\.isRegistered)
                    .map { IdentityShieldedAccountStore.accountBase + $0.identityIndex }.sorted())
        }
        // Published only on a change: observers of the coordinator redraw on every assignment.
        if walletAccounts != identityShieldedWalletAccounts {
            identityShieldedWalletAccounts = walletAccounts
        }
        guard scope != identityShielded.scope || noIdentityWallet != identityShielded.noIdentityWalletId
            || !identityShielded.isResolved else { return }
        identityShielded.setScope(scope, noIdentityWallet: noIdentityWallet)
        applyIdentityShieldedHold(shieldedHolds)
        #if DASHPAY
        profileShieldedAddress.setScope(scope)
        #endif
        identityShieldedPassesSinceKnown = 0
        identityShieldedSkipsRunningPass = scope != nil && isShieldedPassRunning(self)
        identityShieldedFirstReadLogged = false
        if scope != nil {
            DWLogger.log("IDENTITY-SHIELDED active identity known trigger=\(trigger)")
        } else {
            DWLogger.log("IDENTITY-SHIELDED no active identity trigger=\(trigger)")
        }
    }

    /// The shielded accounts of the registered identities of the open wallet, main or not, whether or not one is
    /// in scope; History asks them whether an own transfer went to or came from one of them (AC-13).
    @Published private(set) var identityShieldedWalletAccounts: IdentityShieldedWalletAccounts?

    func identityShieldedAccounts(ofWallet walletId: Data) -> [UInt32] {
        guard let recorded = identityShieldedWalletAccounts, recorded.walletId == walletId else { return [] }
        return recorded.accounts
    }

    /// Account-0 shielded sync passes that completed a scan this process, with or without an identity in scope;
    /// a failed pass, a skipped pass and a cooldown skip are not counted. At each completed pass History's
    /// ownership cache rechecks the questions it holds unanswered.
    @Published private(set) var shieldedPassCount = 0

    /// Shielded wallet binds that completed this process: a bind binds every identity account of the wallet, so
    /// History's ownership cache asks again what it could not answer.
    @Published private(set) var shieldedBindCount = 0

    /// Called when an account-0 shielded sync pass finished; reads the active
    /// identity's balance once its scope is known.
    func identityShieldedSyncPassFinished(passCounted: Bool = false) async {
        if !passCounted { shieldedPassCount += 1 }
        guard let passScope = identityShielded.scope else { return }
        // The NFR counts passes that started after the identity became known; the one running then is not one.
        if identityShieldedSkipsRunningPass {
            identityShieldedSkipsRunningPass = false
        } else {
            identityShieldedPassesSinceKnown += 1
        }
        await identityShielded.syncPassFinished()
        guard !identityShieldedFirstReadLogged, identityShielded.scope == passScope else { return }
        // The NFR counts passes until a balance is read; a failed read is not one.
        switch identityShielded.state {
        case .syncing, .unresolved, .noIdentity, .unknown, .held(expected: .none):
            return
        case .available, .held(expected: .some):
            identityShieldedFirstReadLogged = true
            DWLogger.log("IDENTITY-SHIELDED balance first read passes=\(identityShieldedPassesSinceKnown)")
        }
    }

    /// A stop, a wipe or a network switch: the identity's scope is reset and the outcome's pass requests stop. The
    /// holds stay with the Shielded balance they were read for; its clear or another wallet's restore drops them.
    func resetIdentityShieldedScopeForWipe() {
        markIdentityShieldedUnresolved(trigger: "reset")
        outcomePassesTask?.cancel()
        outcomePassesTask = nil
    }

    /// Without the scope's inputs the wallet's identity is not known: the store turns unresolved (Home's total is
    /// partial) rather than claiming there is no identity.
    private func markIdentityShieldedUnresolved(trigger: String) {
        identityShieldedWalletAccounts = nil
        #if DASHPAY
        // Not known for a while: the profile's shielded-address change keeps its session (AC-12, OD-23).
        profileShieldedAddress.scopeUnresolved()
        #endif
        guard identityShielded.isResolved else { return }
        identityShielded.markUnresolved()
        identityShieldedPassesSinceKnown = 0
        identityShieldedSkipsRunningPass = false
        identityShieldedFirstReadLogged = false
        DWLogger.log("IDENTITY-SHIELDED active identity not resolved trigger=\(trigger)")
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
        decideNoIdentityFromStoredIdentities(trigger: "local-state")
        let milliseconds = Int((CFAbsoluteTimeGetCurrent() - started) * 1_000)
        let completedAtMilliseconds = Int64(Date().timeIntervalSince1970 * 1_000)
        DWLogger.log("PLATFORM-BALANCE local-read result=\(outcome.rawValue) duration_ms=\(milliseconds) completed_unix_ms=\(completedAtMilliseconds)")
    }

    /// Without scope inputs (before sync binds, offline included): the selected host wallet's stored identities
    /// decide `noIdentity` when none is active, so Home's total does not wait for sync start. A restored wallet
    /// whose identities are not discovered yet has none stored and reads as `noIdentity` until discovery posts its
    /// identity change (accepted, 2026-12-19). Returns whether the store is `noIdentity` from that; an identity
    /// scope already set is kept.
    @discardableResult
    func decideNoIdentityFromStoredIdentities(trigger: String) -> Bool {
        guard identityShielded.scope == nil, let local = localIdentityCandidates(self),
              IdentityShieldedIdentityCandidate.active(in: local.candidates) == nil else { return false }
        updateIdentityShieldedScope(walletId: nil, network: nil, candidates: [], managerInstance: nil,
                                    trigger: trigger, storedIdentitiesWallet: local.walletId)
        return true
    }

    /// The host's wallet and its stored identities, only while it is the selected wallet on the host's network.
    private func selectedHostWalletIdentityCandidates() -> LocalIdentityCandidates? {
        #if DASHPAY
        DWCurrentUserIdentityInfo.shared.hostWalletAndIdentityShieldedCandidates()
        #else
        // Identities are a DashPay feature: without it the host's wallet has no identity, which is known now.
        SwiftDashSDKHost.shared.wallet.map { ($0.walletId, []) }
        #endif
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
            shieldedBindCount += 1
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
        // A local read issued before the restore may land after it with an older figure: a read issued now
        // supersedes it.
        readShieldedBalanceLocally()
        // The accounts are bound now, so ownership can answer: the restored balance's holds are read at once.
        evaluateShieldedHolds(trigger: "restore")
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
        derivedAddressesWalletId = nil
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
        // The coordinator holds this manager, wallet and network (checked above): a dropped scope comes back.
        refreshIdentityShieldedScope(trigger: "shielded-recovery")
    }

    /// Shared lifecycle guard: rejects an obsolete wallet/network after an
    /// await. Shielded binding/readiness is checked separately for its own loop.
    private func isSelectedWalletScope(walletId: Data, network: Network) -> Bool {
        Self.isSelectedWalletScope(walletId: walletId, network: network)
    }

    /// Whether `walletId` on `network` is the wallet and network the user has selected now.
    static func isSelectedWalletScope(walletId: Data, network: Network) -> Bool {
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
                return String(localized: "BLAST start failed: \(message)",
                    comment: "Sync Info › Platform Sync Status: error, the Platform address sync could not start. BLAST = technical name, keep it. %@ = error text.")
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
                setLastError(String(localized: "Platform sync could not be started",
                    comment: "Sync Info › Platform Sync Status: error when the sync of the wallet's Dash Platform addresses could not be started."),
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

    /// Submits a Platform credit transfer to `destination`. Inputs are
    /// auto-selected largest-first by `ManagedPlatformAddressWallet.transfer`
    /// (dashpay/platform#3626) across the account holding the highest-balance
    /// row; change goes to the lowest-indexed unused HD address in that
    /// account (mirrors the Receive screen's selection). The returned
    /// `[UpdatedBalance]` rows are applied to SwiftData as a
    /// belt-and-suspenders alongside the Rust persister.
    public func transfer(
        destination: String,
        amount: UInt64
    ) async throws {
        guard isRunning,
              let addressWallet = platformAddressWallet,
              let container = modelContainer,
              let walletId = wallet?.walletId,
              let network = runningNetwork
        else { throw SendError.coordinatorNotReady }

        // Another network's address is refused before anything is built.
        try Self.requireExternalDestination(destination, on: network)
        guard let recipient = Self.parsePlatformRecipient(bech32m: destination)
        else { throw SendError.invalidDestination }
        // FFI's `PlatformAddressFFI → PlatformAddress` conversion in
        // rs-platform-wallet-ffi only accepts P2PKH; surface a clear error
        // rather than letting Rust emit "Unsupported address type".
        guard recipient.ffiAddressType == 0
        else { throw SendError.p2shNotSupported }

        let context = container.mainContext
        let senderAccountIndex = try highestBalanceAccountIndex(context: context, walletId: walletId)

        let output = ManagedPlatformAddressWallet.TransferOutput(
            addressType: recipient.ffiAddressType,
            hash: recipient.hash,
            credits: amount)

        let signer = KeychainSigner(
            modelContainer: container,
            network: network)

        Self.logger.info(
            "🛰️ PLATFORM-SEND :: → \(destination) :: amount=\(amount, privacy: .private) account=\(senderAccountIndex)")

        // No change routing since the SDK's credit-balance transfer model:
        // the Rust auto-selector partially consumes the last input and the
        // surplus stays on the source address (no change output exists).
        // Every caller passes a destination the user gave (Send), so the
        // ledger reads whose it is.
        let updated = try await Self.recordingTransfer(
            destination: destination, amountCredits: amount, spendingWalletId: walletId,
            destinationOwner: .unknownToSite, ledger: .init(network: network, modelContainer: container)
        ) {
            try await addressWallet.transfer(
                accountIndex: senderAccountIndex,
                outputs: [output],
                signer: signer)
        }

        applyUpdatedBalances(updated, context: context)

        Task { await self.syncNow() }
    }

    /// History's record of a Platform transfer (`CreditSendLedger.recordingExternal`) around `spend`, the transfer's
    /// SDK call, for the wallet that spends: a row unless `destination` is one of that wallet's own addresses, as the
    /// caller knows (`destinationOwner`) or the ledger reads.
    static func recordingTransfer<T>(
        destination: String, amountCredits: UInt64, spendingWalletId: Data,
        destinationOwner: CreditSendDestinationOwner, ledger: CreditSendLedger.Context,
        _ spend: () async throws -> T
    ) async throws -> T {
        let send = CreditSend(
            source: .platform, destinationKind: .platform, destination: destination, amountCredits: amountCredits)
        return try await CreditSendLedger.recordingExternal(
            send, spendingWalletId: spendingWalletId, destinationOwner: destinationOwner, context: ledger, spend)
    }

    /// History's record of a Platform → Core withdrawal (`CreditSendLedger.recordingExternal`) around `spend`, the
    /// withdrawal's SDK call, for the wallet that spends: a row unless `coreAddress` is one of that wallet's own, as
    /// the caller knows (`destinationOwner`) or the ledger reads.
    static func recordingWithdrawal<T>(
        coreAddress: String, amountCredits: UInt64, spendingWalletId: Data,
        destinationOwner: CreditSendDestinationOwner, ledger: CreditSendLedger.Context,
        _ spend: () async throws -> T
    ) async throws -> T {
        let send = CreditSend(
            source: .platform, destinationKind: .core, destination: coreAddress, amountCredits: amountCredits)
        return try await CreditSendLedger.recordingExternal(
            send, spendingWalletId: spendingWalletId, destinationOwner: destinationOwner, context: ledger, spend)
    }

    /// The credits `transfer` can draw on: every funded row of the account
    /// it selects (`highestBalanceAccountIndex`), not the wallet's aggregate.
    public func transferAccountCredits() throws -> UInt64 {
        guard isRunning, let container = modelContainer, let walletId = wallet?.walletId
        else { throw SendError.coordinatorNotReady }
        let context = container.mainContext
        let accountIndex = try highestBalanceAccountIndex(context: context, walletId: walletId)
        let rows = try context.fetch(FetchDescriptor<PersistentPlatformAddress>(
            predicate: #Predicate<PersistentPlatformAddress> { $0.walletId == walletId }))
        return rows.reduce(UInt64(0)) { total, row in
            guard row.accountIndex == accountIndex else { return total }
            let (sum, overflow) = total.addingReportingOverflow(row.balance)
            return overflow ? .max : sum
        }
    }

    /// The credits of the one row a partial `withdrawToCore` spends (the
    /// highest-balance funded address), before the fee it holds back.
    public func withdrawalRowCredits() throws -> UInt64 {
        guard isRunning, let container = modelContainer, let walletId = wallet?.walletId
        else { throw SendError.coordinatorNotReady }
        return try highestBalanceRow(context: container.mainContext, walletId: walletId).balance
    }

    /// Account index holding the highest-balance Platform address — the
    /// account `transfer` spends from.
    private func highestBalanceAccountIndex(context: ModelContext, walletId: Data) throws -> UInt32 {
        try highestBalanceRow(context: context, walletId: walletId).accountIndex
    }

    /// Account the Platform → Core withdrawal and its preflight use: the one
    /// holding the highest cached Platform address balance, or, when every
    /// cached balance is zero, the lowest account that has an address. The
    /// cached balances only choose the account: the SDK reads the real ones
    /// on chain, so a deposit this cache has not recorded yet does not stop
    /// the SDK from being asked. Throws when the wallet has no Platform
    /// address at all.
    private func withdrawalAccountIndex(context: ModelContext, walletId: Data) throws -> UInt32 {
        let rows = try addressRows(context: context, walletId: walletId)
        guard let row = rows.max(by: {
            $0.balance < $1.balance || ($0.balance == $1.balance && $0.accountIndex > $1.accountIndex)
        }) else { throw SendError.noFundedAddress }
        return row.accountIndex
    }

    /// The wallet's Platform address rows. Every spend helper reads them
    /// before its SDK call, so a failed read is a `SendError`: the
    /// coordinator counts every `SendError` as proof that nothing was sent.
    private func addressRows(context: ModelContext, walletId: Data) throws -> [PersistentPlatformAddress] {
        let descriptor = FetchDescriptor<PersistentPlatformAddress>(
            predicate: #Predicate<PersistentPlatformAddress> { $0.walletId == walletId })
        do {
            return try context.fetch(descriptor)
        } catch {
            DWLogger.log("Platform address read failed before a spend (\(type(of: error)))")
            throw SendError.addressesUnreadable
        }
    }

    /// The highest-balance funded Platform address row.
    private func highestBalanceRow(context: ModelContext, walletId: Data) throws -> PersistentPlatformAddress {
        let allRows = try addressRows(context: context, walletId: walletId)
        guard let senderRow = allRows
            .filter({ $0.balance > 0 })
            .max(by: { $0.balance < $1.balance })
        else { throw SendError.noFundedAddress }
        return senderRow
    }

    /// Apply the FFI-reported per-address balances to SwiftData — idempotent
    /// with the Rust persister callback; keeps @Query-bound rows fresh even
    /// if the callback ordering ever changes.
    private func applyUpdatedBalances(
        _ updated: [ManagedPlatformAddressWallet.UpdatedBalance],
        context: ModelContext
    ) {
        for entry in updated {
            let entryHash = entry.hash
            let descriptor = FetchDescriptor<PersistentPlatformAddress>(
                predicate: #Predicate { $0.addressHash == entryHash })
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
    /// derived address, but the shield transition can only spend the suffix
    /// selected by the Rust wallet. Keep that selection rule in the SDK and
    /// expose its exact result to the internal-transfer UI instead of
    /// reimplementing it from `derivedAddresses` here.
    public func preflightShield(
        paymentAccount: UInt32 = 0
    ) async throws -> PlatformWalletManager.ShieldedShieldPreflight {
        guard isRunning,
              let manager = walletManager,
              let walletId = wallet?.walletId
        else { throw SendError.coordinatorNotReady }

        return try await manager.shieldedShieldPreflight(
            walletId: walletId,
            paymentAccount: paymentAccount)
    }

    /// Preflight of a Platform → Core withdrawal of exactly `amountCredits`
    /// from the account `withdrawToCore` spends, at the Core fee rate
    /// `withdrawToCore` pays (`WithdrawalCoreFee.ratePerByte`).
    /// `amountCredits` is what leaves Platform: the Core fee comes out of it.
    /// The SDK chooses the paying addresses and reserves the transition fee;
    /// an amount it cannot withdraw comes back with `canWithdraw == false`,
    /// the SDK's reason and, where it could compute them, the smallest and
    /// largest such amount.
    public func preflightWithdrawal(
        amountCredits: UInt64
    ) async throws -> ManagedPlatformAddressWallet.WithdrawalPreflight {
        guard isRunning,
              let addressWallet = platformAddressWallet,
              let container = modelContainer,
              let walletId = wallet?.walletId
        else { throw SendError.coordinatorNotReady }
        let accountIndex = try withdrawalAccountIndex(
            context: container.mainContext, walletId: walletId)
        return try await addressWallet.preflightWithdrawal(
            accountIndex: accountIndex,
            amountCredits: amountCredits,
            coreFeePerByte: WithdrawalCoreFee.ratePerByte)
    }

    /// Platform → Core withdrawal: `coreAddress` receives `amountCredits`. The withdrawal carries it plus the Core fee
    /// at `WithdrawalCoreFee.ratePerByte` (`WithdrawalCoreFee.grossCredits`), which Platform takes out of what it
    /// withdraws; History records what the recipient receives. The SDK chooses the paying addresses (largest first)
    /// and reserves the transition fee on top; an amount the account cannot meet throws before anything is signed.
    /// The L1 payout arrives asynchronously once the chain processes the withdrawal.
    func withdrawToCore(
        amountCredits: UInt64,
        address coreAddress: String,
        destinationOwner: CreditSendDestinationOwner
    ) async throws {
        guard isRunning,
              let addressWallet = platformAddressWallet,
              let container = modelContainer,
              let walletId = wallet?.walletId,
              let network = runningNetwork
        else { throw SendError.coordinatorNotReady }
        let context = container.mainContext
        let accountIndex = try withdrawalAccountIndex(context: context, walletId: walletId)
        let signer = KeychainSigner(modelContainer: container, network: network)

        Self.logger.info(
            "🛰️ PLATFORM-WITHDRAW :: amount=\(amountCredits, privacy: .private) account=\(accountIndex)")

        let updated = try await Self.recordingWithdrawal(
            coreAddress: coreAddress, amountCredits: amountCredits, spendingWalletId: walletId,
            destinationOwner: destinationOwner, ledger: .init(network: network, modelContainer: container)
        ) {
            try await addressWallet.withdraw(
                accountIndex: accountIndex,
                coreAddress: coreAddress,
                amountCredits: WithdrawalCoreFee.grossCredits(forRecipientCredits: amountCredits),
                coreFeePerByte: WithdrawalCoreFee.ratePerByte,
                signer: signer)
        }

        applyUpdatedBalances(updated, context: context)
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

        let updated = try await env.addressWallet.fundFromAssetLock(
            amountDuffs: lockValueDuffs,
            fundingAccountIndex: 0,
            platformAccountIndex: env.accountIndex,
            recipients: env.recipients,
            signer: signer,
            onAssetLockBuilt: onAssetLockBuilt,
            maxFeeDuffs: maxFeeDuffs)

        applyUpdatedBalances(updated, context: env.container.mainContext)
        await ShieldedTxLookup.shared.refresh(reason: "platform-fund-completed")
        Task { await self.syncNow() }
    }

    /// Pay someone else's Platform address (P2PKH `recipientHash`) from Core: the lock pays `recipientAmountDuffs`
    /// to it and the rest to one of this wallet's addresses, at a miner fee no higher than `maxFeeDuffs`. The SDK records the recipients with the lock before it
    /// is broadcast, so an interrupted payment resumes only to them (dashpay/platform#5930, Swift in #6272).
    public func fundExternalFromCore(
        recipientHash: Data,
        recipientAmountDuffs: UInt64,
        lockValueDuffs: UInt64,
        maxFeeDuffs: UInt64,
        onAssetLockBuilt: AssetLockBuiltHandler? = nil
    ) async throws {
        let env = try resolveFundEnvironment(recipientAmountDuffs: recipientAmountDuffs)
        let signer = KeychainSigner(modelContainer: env.container, network: env.network)
        guard let own = env.recipients.first(where: { $0.credits != nil }),
              let remainder = env.recipients.first(where: { $0.credits == nil })
        else { throw SendError.invalidAmount }
        let destinations = [
            PlatformAddressDestinationFunding(
                destination: PlatformAddressDestination(storageBytes: Data([0]) + recipientHash), credits: own.credits),
            PlatformAddressDestinationFunding(
                destination: PlatformAddressDestination(storageBytes: Data([remainder.addressType]) + remainder.hash),
                credits: nil),
        ]

        DWLogger.log("PLATFORM-FUND: core to another Platform address, lock=\(lockValueDuffs)")

        let updated = try await env.addressWallet.fundFromAssetLockExternal(
            amountDuffs: lockValueDuffs,
            fundingAccountIndex: 0,
            platformAccountIndex: env.accountIndex,
            destinations: destinations,
            signer: signer,
            onAssetLockBuilt: onAssetLockBuilt,
            maxFeeDuffs: maxFeeDuffs)

        applyUpdatedBalances(updated, context: env.container.mainContext)
        await ShieldedTxLookup.shared.refresh(reason: "platform-fund-external-completed")
        Task { await self.syncNow() }
    }

    /// Resume a stuck Core → Platform funding whose asset lock is committed
    /// on-chain (Broadcast/IS-locked/CL-locked) but whose address-funding
    /// state transition never landed. Sibling of `fundFromCore` — picks up
    /// the existing outpoint instead of building (and stranding) a second
    /// lock. See `ShieldedTransferCoordinator.resumeAssetLock` for the same
    /// pattern on the shielded route.
    ///
    /// A resume never pays a recipient the lock was not built for
    /// (`fundResumeTarget`): a lock that recorded its recipients pays exactly
    /// them; one the wallet or the app records as a payment to someone else,
    /// but that records none now, is refused; only a lock nothing marks as
    /// external is the wallet's own funding, paid to its own pair for
    /// `recipientAmountDuffs` (nil when that amount cannot be read, which
    /// refuses the own resume).
    public func resumeFundFromCore(
        outPointTxid: Data,
        outPointVout: UInt32,
        recipientAmountDuffs: UInt64?
    ) async throws {
        guard isRunning, let addressWallet = platformAddressWallet, let container = modelContainer,
              let network = runningNetwork, let wallet = SwiftDashSDKHost.shared.wallet
        else { throw SendError.coordinatorNotReady }
        let signer = KeychainSigner(modelContainer: container, network: network)

        Self.logger.info("🛰️ PLATFORM-FUND :: resume core → platform vout=\(outPointVout)")

        // Whether the lock's own row records recipients: nil when there is no row or it cannot be read.
        let rowRecordsRecipients: Bool? = (try? AssetLockRecoveryService.persistedLock(
            txidWire: outPointTxid, vout: outPointVout, in: container.mainContext))?
            .map { $0.platformAddressRecipients != nil }
        // The read waits for the wallet's state, so it runs off the main actor.
        let recorded = await Task.detached {
            Self.recordedRecipients(rowRecordsRecipients: rowRecordsRecipients) {
                try wallet.assetLockPlatformAddressRecipients(txid: outPointTxid, vout: outPointVout)
            }
        }.value
        // The app's record or the lock's row; a row that cannot be read counts as external.
        let knownExternal = AssetLockRecoveryService.isExternalLock(
            walletId: wallet.walletId, txidWire: outPointTxid, vout: outPointVout, records: .shared,
            row: { try AssetLockRecoveryService.persistedLock(
                txidWire: outPointTxid, vout: outPointVout, in: container.mainContext) })

        let updated: [ManagedPlatformAddressWallet.UpdatedBalance]
        switch try Self.fundResumeTarget(recorded: recorded, knownExternal: knownExternal) {
        case .recordedRecipients:
            DWLogger.log("PLATFORM-FUND: resume to the recorded recipients of another Platform address")
            updated = try await addressWallet.resumeFundFromAssetLockToRecordedRecipients(
                outPointTxid: outPointTxid, outPointVout: outPointVout, signer: signer)
        case .ownAddresses:
            guard let recipientAmountDuffs else { throw SendError.invalidAmount }
            let env = try resolveFundEnvironment(recipientAmountDuffs: recipientAmountDuffs)
            updated = try await env.addressWallet.resumeFundFromAssetLock(
                outPointTxid: outPointTxid,
                outPointVout: outPointVout,
                platformAccountIndex: env.accountIndex,
                recipients: env.recipients,
                signer: signer)
        }

        applyUpdatedBalances(updated, context: container.mainContext)
        await ShieldedTxLookup.shared.refresh(reason: "platform-fund-resume-completed")
        Task { await self.syncNow() }
    }

    /// Whom a resumed Core → Platform lock pays.
    enum FundResumeTarget: Equatable {
        /// The recipients the lock recorded: a payment to someone else.
        case recordedRecipients
        /// This wallet's own address pair: an own funding.
        case ownAddresses
    }

    /// What the wallet answered about the recipients a lock recorded.
    enum RecordedRecipients: Equatable {
        case recorded
        /// The wallet has none, and the lock's own row records none either.
        case none
        /// Nothing is known about the lock's recipients now: the read threw, or the wallet has none (not found, or
        /// not loaded yet) while the lock's row records some or cannot be read.
        case unreadable
    }

    /// The wallet's answer, read with the lock's row (`rowRecordsRecipients`, nil when there is no row or it cannot
    /// be read): the SDK's nil means "not found or not readable now", never "records none", so a lock records none
    /// only when the wallet has none and its row records none too. A throwing read is unreadable.
    nonisolated static func recordedRecipients(
        rowRecordsRecipients: Bool?, _ read: () throws -> [PlatformAddressDestinationFunding]?
    ) -> RecordedRecipients {
        let recipients: [PlatformAddressDestinationFunding]?
        do {
            recipients = try read()
        } catch {
            return .unreadable
        }
        if let recipients, !recipients.isEmpty { return .recorded }
        return rowRecordsRecipients == false ? .none : .unreadable
    }

    /// `recorded`: the wallet's answer about the lock's recipients. `knownExternal`: the app's record
    /// (`ExternalAssetLockRecords`) or the lock's row says it paid someone else. Refused, with nothing sent, when the
    /// read is unavailable, and when a lock known to pay someone else records no recipients now.
    nonisolated static func fundResumeTarget(
        recorded: RecordedRecipients, knownExternal: Bool
    ) throws -> FundResumeTarget {
        switch recorded {
        case .unreadable:
            DWLogger.log("PLATFORM-FUND: resume refused, the lock's recorded recipients could not be read")
            throw SendError.recordedRecipientsUnreadable
        case .recorded:
            return .recordedRecipients
        case .none:
            guard !knownExternal else {
                DWLogger.log("PLATFORM-FUND: resume refused, a payment to someone else's address records no recipients")
                throw SendError.externalLockWithoutRecipients
            }
            return .ownAddresses
        }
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
              let network = runningNetwork
        else { throw SendError.coordinatorNotReady }

        let addressPair = try Self.resolveCoreToPlatformAddressPair(from: derivedAddresses)
        let recipientCredits = recipientAmountDuffs.multipliedReportingOverflow(by: 1000)
        guard recipientAmountDuffs > 0, !recipientCredits.overflow else {
            throw SendError.invalidAmount
        }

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
            network: network,
            accountIndex: addressPair.remainder.row.accountIndex,
            recipients: [recipient, remainder])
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
                String(localized: "Failed to reset platform-address sync state: \(error.localizedDescription)",
                    comment: "Sync Info › Platform Sync Status: error when resetting the Platform address sync failed. %@ = the underlying error's text."),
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
            let syncStates = try context.fetch(FetchDescriptor<PersistentPlatformAddressesSyncState>())
            for row in syncStates where row.networkRaw == networkRaw {
                context.delete(row)
            }
            try context.save()
        } catch {
            setLastError(
                String(localized: "Failed to clear persisted platform-address state: \(error.localizedDescription)",
                    comment: "Sync Info › Platform Sync Status: error when the saved Platform address sync data could not be deleted. %@ = the underlying error's text."),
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
                String(localized: "startPlatformAddressSync failed after clear: \(error.localizedDescription)",
                    comment: "Sync Info › Platform Sync Status: technical error after a reset; startPlatformAddressSync is a function name, keep it. %@ = error text."),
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
        resetIdentityShieldedScopeForWipe()
        #if DASHPAY
        // A network switch ends the profile's shielded-address session (AC-12, OD-23).
        profileShieldedAddress.endSession(reason: "networkSwitch")
        #endif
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
            derivedAddressesWalletId = nil
        }
        if !preservingShieldedBalance { shieldedBalances.clear() }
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
                    String(localized: "startPlatformAddressSync failed: \(error.localizedDescription)",
                        comment: "Sync Info › Platform Sync Status: technical error; startPlatformAddressSync is a function name, keep it. %@ = the underlying error's text."),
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
            try await SwiftDashSDKSPVCoordinator.shared.preflightDevnetStartIfNeeded(for: network)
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
                addressWalletError = String(localized: "platformAddressWallet failed: \(error.localizedDescription)",
                    comment: "Sync Info › Platform Sync Status: technical error; platformAddressWallet is a function name, keep it. %@ = the underlying error's text.")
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
            platformLoopError = String(localized: "startPlatformAddressSync failed: \(error.localizedDescription)",
                comment: "Sync Info › Platform Sync Status: technical error; startPlatformAddressSync is a function name, keep it. %@ = the underlying error's text.")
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
            logUnsettledSpendsOncePerProcess(walletId: resolvedWallet.walletId)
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

        // The scope is read from the manager, wallet and network just set: refreshed before them it would drop.
        // Every start refreshes it, shielded bound or not, as every other trigger does: the identity's rows on
        // More follow the identity, and an unbound account reads as not read yet (owner, 2026-12-19).
        refreshIdentityShieldedScope(trigger: "sync-start")

        startShieldedRecoveryMonitoring()
        await subscribeToManager(manager: manager, walletId: resolvedWallet.walletId)
        guard lifecycleGeneration == generation, walletManager === manager,
              isSelectedWalletScope(walletId: resolvedWallet.walletId, network: network) else { return }
        refreshDerivedAddresses()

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
        resetIdentityShieldedScopeForWipe()
        #if DASHPAY
        if deletingPersistedWallet {
            // A wipe ends the profile's shielded-address session, even if the same wallet comes back (AC-12).
            profileShieldedAddress.endSession(reason: "wipe")
        }
        #endif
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

        // A pass the manager already completed seeds the balance through a read of the store, never with its own
        // figure, which may have been read while a spend held its notes. Cooldown skips carry a zero payload.
        if let result = manager.lastShieldedSyncEvent?.result(for: walletId),
           result.success,
           !result.skipped,
           !result.cooldownSkip {
            lastFullShieldedSyncAt = Date()
            readShieldedBalanceLocally()
        }
        // Install the completion subscription before awaiting the initial
        // worker-context read. `await` yields the main actor, so doing the
        // initial read first could let a fast first shielded pass publish in
        // the gap between the seed check above and this subscription.
        shieldedEventCancellable = Self.newShieldedSyncEvents(manager.$lastShieldedSyncEvent)
            .receive(on: RunLoop.main)
            .sink { [weak self] event in
                guard let self else { return }
                let result = event?.result(for: walletId)
                let facts = Self.syncEventFacts(
                    managers: (bound: self.walletManager, event: manager), walletId: walletId,
                    network: self.runningNetwork,
                    isSelected: { self.isSelectedWalletScope(walletId: $0, network: $1) },
                    result: result.map {
                        .init(success: $0.success, skipped: $0.skipped, cooldownSkip: $0.cooldownSkip)
                    },
                    completedSecond: event?.syncUnixSeconds)
                self.handleShieldedSyncEvent(facts) {
                    guard let result else { return }
                    self.handleShieldedBalanceResult(result, manager: manager)
                    Task { @MainActor in
                        await ShieldedTxLookup.shared.refresh(reason: "shielded-sync-completed")
                    }
                }
            }

        // Seed the shielded funding-tx → locked-amount map (for the home tx
        // list's "Shielded transfer" rows) from whatever is already
        // persisted. Each completed pass above refreshes it again — a new
        // "to Shielded" transfer's asset lock lands around the same time its
        // note shows up in the balance.
        ShieldedTxLookup.shared.refreshOnAssetLockSaves()
        // A wallet start or switch (a network switch and a wipe start the wallet again): no answer of another wallet
        // or store carries over.
        ShieldedTxLookup.shared.resetCachedAnswers()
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

    /// What a shielded sync event is for the coordinator: whether it is for the manager, wallet and network it
    /// runs, and how the pass ended.
    struct ShieldedSyncEventFacts {
        struct Result {
            let success: Bool
            let skipped: Bool
            let cooldownSkip: Bool
        }

        let isCurrent: Bool
        let result: Result?
        /// The second the pass completed (`ShieldedSyncEvent.syncUnixSeconds`); nil when not known.
        var completedSecond: UInt64?
    }

    enum ShieldedSyncEventRouting: Equatable {
        case ignore
        case failedPass
        case completedPass
    }

    /// The events a pass raises after the subscription: `@Published` replays the event the manager already holds,
    /// which the seed above has read and which completed before now. Counted as a pass it would count down a spend's
    /// mark with no pass after the spend (a stop and start keeps the marks).
    static func newShieldedSyncEvents<P: Publisher>(_ events: P) -> AnyPublisher<P.Output, Never>
        where P.Failure == Never {
        events.dropFirst().eraseToAnyPublisher()
    }

    /// A pass of the coordinator's own wallet that scanned counts as completed; a failed one marks the balance
    /// stale; a skipped pass, a cooldown skip, another wallet's or another manager's event is ignored.
    static func routing(of facts: ShieldedSyncEventFacts) -> ShieldedSyncEventRouting {
        guard facts.isCurrent, let result = facts.result else { return .ignore }
        guard result.success else { return .failedPass }
        return result.skipped || result.cooldownSkip ? .ignore : .completedPass
    }

    /// Acts on an event's facts: a completed pass applies its balance (`applyBalance`), records the time of the
    /// last full shielded sync, counts the pass and reads the active identity's balance; a failed pass marks the
    /// balance stale; anything else is ignored.
    func handleShieldedSyncEvent(_ facts: ShieldedSyncEventFacts, applyBalance: () -> Void) {
        let routing = Self.routing(of: facts)
        // The pass that was running when the identity became known ends here however it ended; a completed one is
        // skipped by the identity's pass count itself, any other end clears the skip so no later pass is skipped.
        if facts.isCurrent, facts.result != nil, routing != .completedPass {
            identityShieldedSkipsRunningPass = false
        }
        switch routing {
        case .ignore:
            return
        case .failedPass:
            shieldedBalances.markStale()
        case .completedPass:
            applyBalance()
            shieldedPassCompleted(completedSecond: facts.completedSecond)
        }
    }

    /// The facts of an event raised by `managers.event` for `walletId`: current only while that manager is the
    /// bound one and the wallet is the selected one on the running network.
    static func syncEventFacts(
        managers: (bound: AnyObject?, event: AnyObject), walletId: Data, network: Network?,
        isSelected: (Data, Network) -> Bool, result: ShieldedSyncEventFacts.Result?, completedSecond: UInt64? = nil
    ) -> ShieldedSyncEventFacts {
        let isCurrent = managers.bound === managers.event && network.map { isSelected(walletId, $0) } == true
        return ShieldedSyncEventFacts(isCurrent: isCurrent, result: result, completedSecond: completedSecond)
    }

    /// A completed shielded sync pass: records its time, counts the pass, evaluates the hold and, when a scope is
    /// set, reads the active identity's balance.
    func shieldedPassCompleted(completedSecond: UInt64? = nil) {
        lastFullShieldedSyncAt = Date()
        // Counted before the hold is evaluated: History's ownership cache rechecks its held questions on this
        // count (`HomeViewModel.ownershipReloads`, delivered synchronously), so the hold reads their new answers.
        shieldedPassCount += 1
        // The pass's own balance is read from the store first: it ends holds and counts marks only beside it. A read
        // that fails leaves both to a later pass, and the balance on screen stays held. The rows and notes that may
        // end a hold are read before the balance, so the evidence is never newer than the balance beside it.
        // A change another evaluation publishes while the balance is read (a transfer's outcome, a newer row, a
        // pending hold released) is not in that evidence (`shieldedHoldGrowth`): such a pass ends no hold, publishes
        // none of its evidence and asks for one more. A balance read that
        // fails asks for nothing: the hold is left to the next pass, from any source. Passes are ordered by their
        // number: one completing after a newer pass ended holds publishes nothing from its older evidence.
        let pass = shieldedPassCount
        let holdReading = shieldedHoldReading(self)
        let growthAtRead = shieldedHoldGrowth
        readShieldedBalanceLocally { [weak self] fresh in
            guard let self else { return }
            guard fresh else {
                self.evaluateShieldedHolds(trigger: "sync-pass-unread")
                return
            }
            self.shieldedReadPassCount += 1
            self.releaseShieldedSpendMarks(completedSecond: completedSecond)
            guard pass >= self.shieldedHoldPass else { return }
            guard self.shieldedHoldGrowth == growthAtRead else {
                self.evaluateShieldedHolds(trigger: "sync-pass-overtaken")
                // If a pass is already running the SDK drops this request. When that pass completes, its evidence is
                // newer: it ends the hold or asks again. When it fails, is skipped by its cooldown or is cut short, the
                // hold waits for the next pass from any source (#1810).
                self.shieldedPassRequest(self)
                return
            }
            // Only a pass that published an ending read orders the passes: one with no read or a failed read ended
            // nothing, and an older pass's evidence may still end the hold.
            if self.evaluateShieldedHolds(trigger: "sync-pass", endsHolds: true, reading: .some(holdReading)) {
                self.shieldedHoldPass = pass
            }
        }
        Task { @MainActor in
            await self.identityShieldedSyncPassFinished(passCounted: true)
        }
    }

    private func handleShieldedBalanceResult(
        _ result: ShieldedWalletSyncResult,
        manager: PlatformWalletManager
    ) {
        if isShieldedBalanceReconciling {
            // A positive balance ends the transient zero; so does a zero after its window ended without a read.
            guard result.balance > 0 || shieldedReconciliationTask == nil else { return }
            finishShieldedBalanceReconciliation()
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
        // The balance itself is read from the store when the pass completes (`shieldedPassCompleted`).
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
            self.finishShieldedBalanceReconciliation()
        }
    }

    /// Ends the transient-zero hold once the balance is read from the store again, a zero included: until then the
    /// earlier balance stays held. A read that fails leaves the hold to the next pass.
    private func finishShieldedBalanceReconciliation() {
        readShieldedBalanceLocally(acceptingZero: true) { [weak self] fresh in
            guard let self, fresh else { return }
            self.isShieldedBalanceReconciling = false
        }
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

            // Already on MainActor; avoid a queued read outliving this session.
            refreshDerivedAddresses()
        } else {
            setLastError(result.errorMessage ?? String(localized: "Platform address sync failed",
                comment: "Sync Info › Platform Sync Status: error when a sync of the wallet's Dash Platform addresses failed."),
                         log: "Platform address sync failed")
        }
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

        if readPlatformBalance(container: container, session: session, network: network) == .available {
            PlatformAddressActivityRecorder.observe(
                addresses: derivedAddresses, walletId: walletId,
                network: network, container: container)
        }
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
            derivedAddressesWalletId = session.scope.walletId
            activeAddressCount = snapshot?.activeAddressCount ?? 0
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
        let network: Network
        let accountIndex: UInt32
        let recipients: [ManagedPlatformAddressWallet.FundFromAssetLockRecipient]
    }

    /// Decode a DIP-0018 bech32m address (HRP `dash`/`tdash`) into the FFI
    /// discriminant + 20-byte hash that `ManagedPlatformAddressWallet`
    /// expects. Per rs-dpp's `address_funds/platform_address.rs`, only
    /// `0xb0` (P2PKH) and `0x80` (P2SH) are valid wire bytes — `0x00`/`0x01`
    /// are storage bytes and must never appear in a `tdash1…`/`dash1…`
    /// string. Decoded by `DashAddressClassifier.decodeBech32m`, the one decoder the Address screen uses too, so a
    /// text it refuses (mixed case, another HRP) is refused here.
    static func parsePlatformRecipient(bech32m: String) -> PlatformRecipient? {
        guard case .platform(let isScript, let hash)? = DashAddressClassifier.decodeBech32m(bech32m)?.form else {
            return nil
        }
        return PlatformRecipient(ffiAddressType: isScript ? 1 : 0, hash: hash)
    }

    /// Throws `invalidDestination` unless the bech32m HRP of `destination` names `network` (`dash` on mainnet,
    /// `tdash` on any other network), so `transfer` never pays another network's address.
    static func requireExternalDestination(_ destination: String, on network: Network) throws {
        guard DashAddressClassifier.decodeBech32m(destination)?.isMainnet == (network == .mainnet) else {
            throw SendError.invalidDestination
        }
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
        /// A Core → Platform lock's recorded recipients could not be read, so its resume did not start.
        case recordedRecipientsUnreadable
        /// A lock the wallet or the app records as a payment to someone else records no recipients now, so its
        /// resume would pay this wallet instead: refused.
        case externalLockWithoutRecipients

        /// Whether the helper throws this case before its SDK call, so it
        /// proves the payment sent nothing. Decided per case: a new case
        /// thrown after the SDK call must answer `false` here. A case with no
        /// throw site proves nothing (`mnemonicUnavailable`, `keyDecodeFailed`:
        /// a signer failure would come from inside the SDK call), so it answers
        /// `false` until a throw site before the SDK call is shown.
        public var isRaisedBeforeItsSDKCall: Bool {
            switch self {
            case .coordinatorNotReady, .noFundedAddress, .addressesUnreadable, .invalidDestination,
                 .p2shNotSupported, .noPlatformReceiveAddress, .invalidAmount, .recordedRecipientsUnreadable,
                 .externalLockWithoutRecipients:
                return true
            case .mnemonicUnavailable, .keyDecodeFailed:
                return false
            }
        }

        public var errorDescription: String? {
            switch self {
            case .coordinatorNotReady:
                return String(
                    localized: "Platform sync is not running. Open Sync Info → Platform Sync Status to start it.",
                    comment: "Send from Platform: error when the Platform sync is not running. Sync Info and Platform Sync Status name a menu screen and its section.")
            case .noFundedAddress:
                return String(
                    localized: "No funded Platform address has enough balance to cover this amount plus fees.",
                    comment: "Send from Platform: error when none of the wallet's Platform addresses holds enough Dash for the amount and the fees.")
            case .addressesUnreadable:
                return String(
                    localized: "Your Platform addresses could not be read. Try again.",
                    comment: "A Platform send stopped before it started: the wallet's addresses could not be read")
            case .invalidDestination:
                return String(
                    localized: "Destination address is not a valid Platform bech32m address.",
                    comment: "Send from Platform: error when the recipient is not a valid Dash Platform address; bech32m is the address format's name, keep it.")
            case .p2shNotSupported:
                return String(
                    localized: "P2SH platform addresses aren't supported yet. Use a P2PKH recipient.",
                    comment: "Send from Platform: error for a recipient of a kind not supported yet; P2SH and P2PKH are address type names, keep them.")
            case .noPlatformReceiveAddress:
                return String(
                    localized: "Could not resolve a destination Platform Payment address",
                    comment: "Internal transfer: error when the wallet could not find its own Dash Platform address to send the funds to.")
            case .invalidAmount:
                return String(
                    localized: "The amount is too large to transfer.",
                    comment: "Send from Platform: error when the entered amount is larger than a transfer can carry.")
            case .mnemonicUnavailable:
                return String(
                    localized: "Wallet mnemonic is unavailable. Unlock the wallet and try again.",
                    comment: "Send from Platform: error when the wallet's recovery phrase cannot be read; the user should unlock the wallet.")
            case .recordedRecipientsUnreadable:
                return String(
                    localized: "The payment's recipient could not be read yet. Nothing was sent. Try again in a moment.",
                    comment: "Finishing a Core payment to a Platform address stopped before it started")
            case .externalLockWithoutRecipients:
                return String(
                    localized: "This payment went to someone else's Platform address, but its lock no longer says whose. It was not finished, and nothing was sent.",
                    comment: "Finishing a Core payment to someone else's Platform address was refused")
            case .keyDecodeFailed(let reason):
                return String(localized: "Private key could not be decoded: \(reason)",
                    comment: "Send from Platform: error when a private key could not be read. %@ = the reason, a technical text.")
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
    /// `AssetLockFundingType::IdentityTopUpNotBound`: a top-up that records the identity it pays, which need not be
    /// one of the wallet's.
    private static let unboundIdentityTopUpFundingType = 2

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
        /// The 43-byte Orchard recipient a shielded funding (type 5) was built
        /// to pay (`PersistentAssetLock.shieldedRecipientRaw43`); nil for other
        /// types and for locks tracked before the SDK recorded it.
        var recipientRaw43: Data? = nil
        /// The 32-byte identity an unbound identity top-up (type 2) records it pays
        /// (`PersistentAssetLock.identityRecipient`); nil for other types.
        var identityRecipient: Data?
        /// A Platform-address funding (type 4) that recorded its recipients, which the SDK does only for
        /// `fundFromAssetLockExternal`.
        var hasPlatformAddressRecipients: Bool = false
        /// Whose the recorded recipient is (`resolvingRecipients`). Nil for a
        /// lock without a recorded recipient (tracked before the SDK recorded
        /// it) and for other types, which keep the Internal Transfer reading.
        var recipient: Recipient? = nil

        /// Own, someone else's, or not decidable now. Only a proven external
        /// recipient reads as a send; an undecided one reads as an own lock
        /// (`Transaction.shieldedRecipientAddress`). The address is the
        /// recipient's display form.
        enum Recipient: Equatable, Sendable {
            case own
            case external(address: String)
            /// Someone else's by this app's record (`ExternalAssetLockRecords`), whose recipient cannot be read now:
            /// a send to someone unnamed. `neverFinishes`: the lock records no recipient, so every resume refuses it
            /// for good (`assetLockRecipientUnknown`, `externalLockWithoutRecipients`); false while only the read of
            /// its recorded recipients failed.
            case externalUnnamed(neverFinishes: Bool)
            case undecided(address: String)
        }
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
    /// Decided ownership answers by wallet id + recipient: an address's owner
    /// never changes, so each costs one blocking SDK check, not one per refresh.
    /// Only a decided answer is kept (an undecided one is asked again), and
    /// every answer is dropped with the wallet or store it came from
    /// (`resetCachedAnswers`).
    @MainActor private var ownRecipientAnswers: [Data: Bool] = [:]
    /// The recipients each Platform-address funding recorded, by outpoint (txid display hex and vout): the SDK
    /// writes them with the lock and never changes them, so each lock is read once. Dropped with the answers above.
    @MainActor private var recordedPlatformRecipientsByOutPoint: [String: [Data]] = [:]
    /// Outpoints whose recipients read answered nil (not found, or not readable now): not read again until a lock is
    /// saved or the answers are reset (a wallet start or switch, a store change, a removal of history).
    @MainActor private var unreadablePlatformRecipients: Set<String> = []
    /// Outpoints whose recipients read is running: never started twice.
    @MainActor private var platformRecipientReadsInFlight: Set<String> = []
    /// Bumped with every reset of the answers: a read that started before a reset keeps nothing.
    @MainActor private var answersEpoch: UInt64 = 0
    /// The one refresh scheduled after a recipients read finished, not yet started.
    @MainActor private var pendingRecipientsRefresh: Task<Void, Never>?
    /// The container the cached answers were read for.
    @MainActor private var answersContainer: ObjectIdentifier?

    /// Where `refresh` reads from: the active model container, and the
    /// snapshot built from it off the main actor.
    struct RefreshSource: Sendable {
        let activeContainer: @MainActor @Sendable () -> ModelContainer?
        let buildSnapshot: @Sendable (ModelContainer) async -> SnapshotBuildResult
        /// Whether a shielded lock's recorded recipient is one of the wallet's
        /// own Orchard addresses; nil when that cannot be told now.
        var isOwnShieldedRecipient: @MainActor @Sendable (_ walletId: Data, _ raw43: Data) -> Bool? = { _, _ in nil }
        var isMainnet: @MainActor @Sendable () -> Bool = { WalletEnvironment.isMainnet }
        /// Whether an identity is one this wallet manages; nil when that cannot be told now.
        var isOwnIdentity: @MainActor @Sendable (_ walletId: Data, _ identityId: Data) -> Bool? = { _, _ in nil }
        /// The recipients with an explicit amount that a Platform-address funding recorded, as storage bytes (type +
        /// hash); nil when they cannot be read now. Read off the main actor: the SDK's read waits for the wallet.
        var platformRecipients: @Sendable (_ txidHex: String, _ vout: UInt32) async -> [Data]? = { _, _ in nil }
        /// Whether this app built the lock to pay someone else (`ExternalAssetLockRecords`): what decides a recorded
        /// recipient the wallet's store has no row for.
        var builtToPaySomeoneElse: @MainActor @Sendable (_ walletId: Data, _ txidWire: Data, _ vout: UInt32) -> Bool = {
            _, _, _ in false
        }
        /// Whether a Platform address (storage bytes) is one of this wallet's; nil when that cannot be told now.
        var isOwnPlatformAddress: @MainActor @Sendable (_ walletId: Data, _ storageBytes: Data) -> Bool? = { _, _ in
            nil
        }
        /// The running wallet: only its own locks' recorded recipients can be read (the SDK reads the wallet's state).
        /// Nil reads every lock's.
        var activeWalletId: @MainActor @Sendable () -> Data? = { nil }

        /// The running wallet's container, read through SwiftData in a
        /// detached task.
        static let live = RefreshSource(
            activeContainer: { SwiftDashSDKHost.shared.modelContainer },
            buildSnapshot: { container in
                await Task.detached(priority: .utility) {
                    ShieldedTxLookup.buildSnapshot(in: container)
                }.value
            },
            isOwnShieldedRecipient: { walletId, raw43 in
                guard let manager = SwiftDashSDKHost.shared.manager else { return nil }
                return (try? manager.isOwnShieldedAddress(walletId: walletId, raw43: raw43)) ?? nil
            },
            // A row decides: one of this wallet's, or another wallet's. No row (the store has not read the
            // identity, or it is someone else's) is undecided.
            isOwnIdentity: { walletId, identityId in
                guard let container = SwiftDashSDKHost.shared.modelContainer else { return nil }
                var descriptor = FetchDescriptor<PersistentIdentity>(
                    predicate: #Predicate { $0.identityId == identityId })
                descriptor.fetchLimit = 1
                guard let row = (try? container.mainContext.fetch(descriptor))?.first,
                      let owner = row.wallet?.walletId else { return nil }
                return owner == walletId
            },
            platformRecipients: { txidHex, vout in
                guard let wallet = await MainActor.run(body: { SwiftDashSDKHost.shared.wallet }),
                      let display = Data(hex: txidHex), display.count == 32,
                      let recipients = try? wallet.assetLockPlatformAddressRecipients(
                          txid: Data(display.reversed()), vout: vout)
                else { return nil }
                return recipients.filter { $0.credits != nil }.map(\.destination.storageBytes)
            },
            builtToPaySomeoneElse: { walletId, txidWire, vout in
                ExternalAssetLockRecords.shared.contains(walletId: walletId, txidWire: txidWire, vout: vout)
            },
            // As for an identity: only a row decides. The wallet's rows are P2PKH (type byte 0); another type with
            // the same hash is not one of them.
            isOwnPlatformAddress: { walletId, storageBytes in
                guard let container = SwiftDashSDKHost.shared.modelContainer, storageBytes.count == 21 else {
                    return nil
                }
                guard storageBytes.first == 0 else { return false }
                let hash = Data(storageBytes.dropFirst())
                var descriptor = FetchDescriptor<PersistentPlatformAddress>(
                    predicate: #Predicate { $0.addressHash == hash })
                descriptor.fetchLimit = 1
                guard let row = (try? container.mainContext.fetch(descriptor))?.first else { return nil }
                return row.walletId == walletId
            },
            activeWalletId: { SwiftDashSDKHost.shared.wallet?.walletId })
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
            drainOperation: entry.drainOperation,
            recipientRaw43: entry.recipientRaw43,
            identityRecipient: entry.identityRecipient,
            hasPlatformAddressRecipients: entry.hasPlatformAddressRecipients,
            recipient: entry.recipient)
    }

    /// The save observer `refreshOnAssetLockSaves` installed, and the center it is on.
    @MainActor private var assetLockSaveObserver: (center: NotificationCenter, token: NSObjectProtocol)?

    /// Re-reads the snapshot whenever a SwiftData save touches an asset-lock row. The SDK saves a lock, with the
    /// recipient it pays, before it broadcasts the funding transaction, so History reads a Core payment to someone
    /// else as Sent from the lock's own save instead of from the next shielded sync, which was the only refresh that
    /// read a new lock of those routes. A burst of saves (a sync writing many locks) is coalesced: the first save
    /// schedules one refresh `coalescingDelay` later, which every save until then joins, so the burst publishes one
    /// snapshot. A refresh that runs reads each lock's recorded recipients only once (`platformRecipients`).
    /// Idempotent.
    @MainActor
    func refreshOnAssetLockSaves(from center: NotificationCenter = .default, coalescingDelay: Duration = .milliseconds(250)) {
        guard assetLockSaveObserver == nil else { return }
        // The lookup guards its state itself (the lock, the main actor), so a weak reference may cross threads.
        struct WeakLookup: @unchecked Sendable { weak var lookup: ShieldedTxLookup? }
        let weakSelf = WeakLookup(lookup: self)
        let saved = Notification.Name.NSManagedObjectContextDidSave
        let token = center.addObserver(forName: saved, object: nil, queue: nil) { notification in
            // Inspected on the posting thread: the userInfo object sets belong to it.
            guard Self.saveTouchesAssetLocks(notification) else { return }
            Task { @MainActor in
                weakSelf.lookup?.scheduleSaveRefresh(after: coalescingDelay)
            }
        }
        assetLockSaveObserver = (center, token)
    }

    /// The one save-driven refresh scheduled and not yet started.
    @MainActor private var pendingSaveRefresh: Task<Void, Never>?

    @MainActor
    private func scheduleSaveRefresh(after delay: Duration) {
        guard pendingSaveRefresh == nil else { return }
        pendingSaveRefresh = Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            guard let self else { return }
            self.pendingSaveRefresh = nil
            guard !Task.isCancelled else { return }
            await self.refresh(reason: "asset-lock-saved")
        }
    }

    @MainActor
    func stopRefreshingOnAssetLockSaves() {
        pendingSaveRefresh?.cancel()
        pendingSaveRefresh = nil
        guard let observer = assetLockSaveObserver else { return }
        observer.center.removeObserver(observer.token)
        assetLockSaveObserver = nil
    }

    /// Whether a SwiftData save inserted, changed or deleted an asset-lock row. Fails closed: a save it cannot
    /// inspect is left to the other refresh triggers.
    static func saveTouchesAssetLocks(_ notification: Notification) -> Bool {
        guard let userInfo = notification.userInfo else { return false }
        return [NSInsertedObjectsKey, NSUpdatedObjectsKey, NSDeletedObjectsKey].contains { key in
            (userInfo[key] as? Set<NSManagedObject>)?
                .contains { $0.entity.name == assetLockEntityName } ?? false
        }
    }

    private static let assetLockEntityName = String(describing: PersistentAssetLock.self)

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

        guard let built = result.map else { return }
        if answersContainer != ObjectIdentifier(container) {
            clearCachedAnswers()
            answersContainer = ObjectIdentifier(container)
        }
        // One cache for every recorded recipient: the keys cannot collide, as a raw Orchard address (43 bytes), an
        // identity id (32) and a Platform address (21) differ in length.
        func cachedOwnership(_ walletId: Data, _ recipient: Data, _ ask: @MainActor (Data, Data) -> Bool?) -> Bool? {
            let key = walletId + recipient
            if let known = ownRecipientAnswers[key] { return known }
            let answer = ask(walletId, recipient)
            if let answer { ownRecipientAnswers[key] = answer }
            return answer
        }
        let mainnet = source.isMainnet()
        let shieldedResolved = Self.resolvingRecipients(of: built, mainnet: mainnet) { walletId, raw43 in
            cachedOwnership(walletId, raw43, source.isOwnShieldedRecipient)
        }
        // Each lock's recipients are read once (the SDK never changes them), off this refresh: it publishes with what
        // is known now, so a burst of refreshes never waits on a read, and the stale-snapshot guard above is the last
        // suspension. A lock of another wallet is never read (the SDK reads only the running wallet's), and one that
        // answered nil is read again only after a lock save or a reset.
        if reason == "asset-lock-saved" { unreadablePlatformRecipients = [] }
        let activeWalletId = source.activeWalletId()
        for (txidHex, info) in shieldedResolved
        where info.fundingTypeRaw == Self.platformFundingType && info.hasPlatformAddressRecipients {
            let key = "\(txidHex):\(info.vout)"
            guard recordedPlatformRecipientsByOutPoint[key] == nil, !platformRecipientReadsInFlight.contains(key),
                  !unreadablePlatformRecipients.contains(key),
                  activeWalletId.map({ $0 == info.walletId }) ?? true else { continue }
            readPlatformRecipients(txidHex: txidHex, vout: info.vout, key: key)
        }
        let recorded = recordedPlatformRecipientsByOutPoint
        let map = Self.resolvingIdentityAndPlatformRecipients(
            of: shieldedResolved,
            mainnet: mainnet,
            isOwnIdentity: { cachedOwnership($0, $1, source.isOwnIdentity) },
            platformRecipients: { txidHex, vout in recorded["\(txidHex):\(vout)"] },
            isOwnPlatformAddress: { cachedOwnership($0, $1, source.isOwnPlatformAddress) },
            builtToPaySomeoneElse: { txidHex, info in
                guard let display = Data(hex: txidHex), display.count == 32 else { return false }
                return source.builtToPaySomeoneElse(info.walletId, Data(display.reversed()), info.vout)
            })
        store(map)
        let external = map.values.filter {
            switch $0.recipient {
            case .external?, .externalUnnamed?: return true
            case .own?, .undecided?, nil: return false
            }
        }.count
        DWLogger.log(
            "🛡️ SHIELD-TX-REFRESH [\(refreshID)] finish in \(elapsedMS)ms reason=\(reason) "
                + "offMain=\(result.workerRanOffMain) rows=\(result.assetLockCount) snapshot=\(map.count) "
                + "external=\(external) uncovered=\(result.uncoveredTxids.count)")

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
                    drainOperation: CoreShieldedDrainRowIdentity(operationIdBytes: row.operationId).operation,
                    recipientRaw43: row.fundingTypeRaw == shieldedFundingType ? row.shieldedRecipientRaw43 : nil,
                    identityRecipient: row.fundingTypeRaw == unboundIdentityTopUpFundingType
                        ? row.identityRecipient : nil,
                    hasPlatformAddressRecipients: row.fundingTypeRaw == platformFundingType
                        && row.platformAddressRecipients != nil)
                func rank(_ statusRaw: Int) -> Int {
                    AssetLockStatus(rawValue: statusRaw)?.isComplete == true ? .max : statusRaw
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

    /// Sets `recipient` on every shielded lock with a recorded recipient from
    /// what `isOwn` answers: own (true), someone else's (false) or undecided
    /// (nil). A lock without a recorded recipient (tracked before the SDK
    /// recorded it) keeps no answer and the Internal Transfer reading.
    @MainActor
    static func resolvingRecipients(
        of map: [String: ShieldedLockInfo],
        mainnet: Bool,
        isOwn: (_ walletId: Data, _ raw43: Data) -> Bool?
    ) -> [String: ShieldedLockInfo] {
        map.mapValues { info in
            guard info.fundingTypeRaw == shieldedFundingType, let raw43 = info.recipientRaw43,
                  let address = Bech32m.shieldedDisplayAddress(raw43: raw43, mainnet: mainnet) else { return info }
            var resolved = info
            resolved.recipient = recipient(address: address, isOwn: isOwn(info.walletId, raw43))
            return resolved
        }
    }

    /// The same rule as `resolvingRecipients` for the other locks that record whom they pay: an unbound identity
    /// top-up (type 2) and a Platform-address funding that recorded its recipients (type 4, the address with the
    /// explicit amount). Own, someone else's or undecided by the wallet's answer; a lock whose recipient was not
    /// recorded, or whose recorded Platform recipients cannot be read now, is someone else's unnamed when this app built
    /// it to pay someone else, and keeps no answer otherwise.
    @MainActor
    static func resolvingIdentityAndPlatformRecipients(
        of map: [String: ShieldedLockInfo],
        mainnet: Bool,
        isOwnIdentity: (_ walletId: Data, _ identityId: Data) -> Bool?,
        platformRecipients: (_ txidHex: String, _ vout: UInt32) -> [Data]?,
        isOwnPlatformAddress: (_ walletId: Data, _ storageBytes: Data) -> Bool?,
        builtToPaySomeoneElse: (_ txidHex: String, _ info: ShieldedLockInfo) -> Bool = { _, _ in false }
    ) -> [String: ShieldedLockInfo] {
        var resolved = map
        // A recipient the wallet's store cannot decide is someone else's only when this app built the lock to pay
        // someone else; otherwise it stays undecided (and reads as an own lock).
        func decided(_ isOwn: Bool?, _ txidHex: String, _ info: ShieldedLockInfo) -> Bool? {
            isOwn ?? (builtToPaySomeoneElse(txidHex, info) ? false : nil)
        }
        for (txidHex, info) in map where info.recipient == nil {
            if info.fundingTypeRaw == unboundIdentityTopUpFundingType,
               let identityId = info.identityRecipient, identityId.count == 32 {
                resolved[txidHex]?.recipient = recipient(
                    address: ScriptAddressCodec.base58Encode(identityId),
                    isOwn: decided(isOwnIdentity(info.walletId, identityId), txidHex, info))
            } else if info.fundingTypeRaw == platformFundingType, info.hasPlatformAddressRecipients,
                      let storage = platformRecipients(txidHex, info.vout)?.first,
                      let address = Bech32m.bech32mPayload(fromStorageBytes: storage)
                          .flatMap({ Bech32m.encode(hrp: Bech32m.platformHrp(mainnet: mainnet), data: $0) }) {
                resolved[txidHex]?.recipient = recipient(
                    address: address, isOwn: decided(isOwnPlatformAddress(info.walletId, storage), txidHex, info))
            } else if info.fundingTypeRaw == unboundIdentityTopUpFundingType || info.fundingTypeRaw == platformFundingType,
                      builtToPaySomeoneElse(txidHex, info) {
                // This app built the lock to pay someone else, and whom cannot be read now: still a send, never own.
                // It never finishes when its row records no recipient (no identity, no Platform recipients), as the
                // resume reads it (`fundResumeTarget`); a row that records recipients the wallet cannot read now
                // may still finish.
                let rowRecordsRecipients = info.fundingTypeRaw == platformFundingType && info.hasPlatformAddressRecipients
                resolved[txidHex]?.recipient = .externalUnnamed(neverFinishes: !rowRecordsRecipients)
            }
        }
        return resolved
    }

    /// Drops every cached ownership answer and recorded-recipient read: at a wallet start or switch (which also
    /// follows a network switch and a wipe), when the lookup reads another store, and after a removal of history.
    @MainActor
    func resetCachedAnswers() {
        clearCachedAnswers()
        // A refresh still running read for the old wallet or store: it must not publish, nor cache what it read.
        refreshGeneration &+= 1
    }

    @MainActor
    private func clearCachedAnswers() {
        ownRecipientAnswers = [:]
        recordedPlatformRecipientsByOutPoint = [:]
        unreadablePlatformRecipients = []
        platformRecipientReadsInFlight = []
        answersEpoch &+= 1
    }

    /// Reads a Platform-address funding's recorded recipients off the refresh: the refresh that asked publishes with
    /// what is known now, and a read that answers is kept, whatever refresh asked for it (the SDK never changes them),
    /// then one coalesced refresh publishes it. A nil answer is remembered (`unreadablePlatformRecipients`).
    @MainActor
    private func readPlatformRecipients(txidHex: String, vout: UInt32, key: String) {
        platformRecipientReadsInFlight.insert(key)
        let epoch = answersEpoch
        let read = source.platformRecipients
        Task { @MainActor [weak self] in
            let answer = await read(txidHex, vout)
            guard let self, epoch == self.answersEpoch else { return }
            self.platformRecipientReadsInFlight.remove(key)
            guard let answer else {
                self.unreadablePlatformRecipients.insert(key)
                return
            }
            self.recordedPlatformRecipientsByOutPoint[key] = answer
            self.scheduleRecipientsRefresh()
        }
    }

    @MainActor
    private func scheduleRecipientsRefresh() {
        guard pendingRecipientsRefresh == nil else { return }
        pendingRecipientsRefresh = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(50))
            guard let self else { return }
            self.pendingRecipientsRefresh = nil
            await self.refresh(reason: "recorded-recipients-read")
        }
    }

    private static func recipient(address: String, isOwn: Bool?) -> ShieldedLockInfo.Recipient {
        switch isOwn {
        case true?: return .own
        case false?: return .external(address: address)
        case nil: return .undecided(address: address)
        }
    }

    /// Publishes `map` as the snapshot. `refresh` is its only production
    /// caller; tests publish snapshots through it directly.
    @MainActor
    func store(_ map: [String: ShieldedLockInfo]) {
        lock.lock()
        let changed = infoByTxid != map
        infoByTxid = map
        // A snapshot that shows a lock complete (consumed, or a proven Max
        // drain) speaks for it itself. A lock missing from the snapshot keeps
        // its mark: an empty snapshot is also what a refresh without a model
        // container stores.
        consumedOverlay = consumedOverlay.filter {
            map[$0].flatMap { AssetLockStatus(rawValue: $0.statusRaw) }?.isComplete != true
        }
        lock.unlock()
        if changed {
            NotificationCenter.default.post(name: .shieldedTxLookupDidChange, object: self)
        }
    }
}

extension Bech32m {
    /// A 43-byte raw Orchard address in its DIP-0018 display form: HRP
    /// `dash` on mainnet and `tdash` elsewhere (devnet uses the testnet
    /// encoding), payload = 0x10 type byte + the raw bytes. Nil for any other
    /// length.
    static func shieldedDisplayAddress(raw43: Data, mainnet: Bool) -> String? {
        guard raw43.count == 43 else { return nil }
        return encode(hrp: platformHrp(mainnet: mainnet), data: Data([0x10]) + raw43)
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
