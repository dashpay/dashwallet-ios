//
//  SwiftDashSDKSPVCoordinator.swift
//  DashWallet
//
//  Drives Core SPV (headers / filter headers / filters / masternodes) via
//  `PlatformWalletManager.startSpv/stopSpv/clearSpvStorage`. Mirrors the
//  pattern used in the SwiftDashSDK sample app's `CoreContentView`.
//
//  The coordinator is a thin facade over `SwiftDashSDKHost.shared`, which
//  owns the singleton `PlatformWalletManager` instance shared with the
//  Platform L2 BLAST sync (`PlatformAddressSyncCoordinator`). Two
//  managers would mean two FFI handles and divergent SwiftData
//  persistence, so all sync subsystems consume the host's single instance.
//
//  Public surface is the Combine `@Published` state consumed by
//  `SyncingActivityMonitor` and `SwiftDashSDKSPVStatusScreen` plus the
//  `startAsync(for:preparationsAtStart:)` / `stopAsync(lastError:)` lifecycle driven by
//  `SwiftDashSDKWalletRuntime`'s serial async pipeline.
//
//  The local stand-in types (`SPVSyncState`, `SPVSyncProgress`,
//  `PhaseSubProgress`, etc. below) survived the SDK refactor and are now
//  used as the published shape; we translate from the SDK's
//  `PlatformSpvSyncProgress` into them on every poll tick.
//

import Combine
import Foundation
import SwiftDashSDK
import SwiftData
import UIKit

/// The exact transaction used for an in-process Core SPV restart. It is kept
/// free of SDK types so the stop → start ordering, error propagation and busy
/// state cleanup can be tested with closures.
@MainActor
enum CoreSPVRestartOperation {
    /// `networkSwitchPrepared` is read after the stop: the stop can take tens
    /// of seconds with the main actor free, and a network switch prepared
    /// before or during it owns the next start, on the new network. The
    /// restart then throws `StartError.networkSwitchPending` instead of
    /// starting the outgoing network again.
    static func run(
        setRestarting: (Bool) -> Void,
        stop: () async throws -> Void,
        networkSwitchPrepared: () -> Bool,
        start: () async throws -> Void
    ) async throws {
        setRestarting(true)
        defer { setRestarting(false) }
        try await stop()
        guard !networkSwitchPrepared() else {
            throw SwiftDashSDKSPVCoordinator.StartError.networkSwitchPending
        }
        try await start()
    }
}

/// The SPV coordinator's record of network-switch preparations, kept free of
/// SDK types so its decisions can be tested on their own.
///
/// `prepareForNetworkSwitch()` detaches the outgoing network's subscriptions
/// and clears its balance ahead of the switch's stop. Until a start that
/// began after that preparation consumes it, a failed stop does not re-attach
/// the outgoing manager's subscriptions, and a restart does not start the
/// network it captured before its stop. A start takes a token when it picks
/// its network, before its first await, and gives up, without publishing a
/// balance or starting SPV, when a preparation landed since.
struct NetworkSwitchPreparationGate {
    /// A preparation that no start has consumed yet.
    private(set) var isPending = false
    private var preparations = 0

    mutating func prepare() {
        isPending = true
        preparations &+= 1
    }

    /// Taken by a start when it picks its network, before its first await.
    /// A runtime refresh takes it before its reset.
    func startToken() -> Int { preparations }

    /// Whether a preparation landed after the start that took `token` began.
    func isOvertaken(since token: Int) -> Bool { preparations != token }

    /// Called by a start that was not overtaken, just before it starts SPV.
    mutating func consume() { isPending = false }

    /// Whether a failed stop may re-attach the outgoing manager's
    /// subscriptions.
    var allowsReattachingAfterFailedStop: Bool { !isPending }
}

/// A devnet start's validated configuration and the peers discovered for it,
/// captured BEFORE the SDK is built.
///
/// The managed runtime path builds the SDK itself (`SwiftDashSDKHost.start`)
/// and asks this coordinator to start SPV only afterwards, so a preflight
/// living solely in `performStart` ran after the very construction it exists
/// to front-run: `SDK.init` performs its own `/masternodes` fetch and refuses
/// to build without it, turning an unreachable quorum URL into a generic
/// initialization failure. The runtime therefore preflights, and this value
/// carries the result forward so a full devnet start still performs one
/// app-side discovery fetch.
///
/// Scope and quorum URL travel with the peers because devnet settings can
/// change between a preflight and the start it belongs to: peers discovered
/// for devnet A must never configure a client for devnet B.
struct DevnetStartPreflight: Equatable {
    /// `Network.devnet.persistenceScope` at discovery time — the configured
    /// devnet's identity, not merely `.devnet`.
    let scope: String
    let quorumURL: String
    let peers: [String]

    /// The discovered peers, or nil when this preflight was made for another
    /// devnet configuration and must be discarded rather than reused.
    func peers(forScope scope: String, quorumURL: String) -> [String]? {
        guard self.scope == scope, self.quorumURL == quorumURL, !peers.isEmpty else {
            return nil
        }
        return peers
    }
}

// MARK: - Local stand-ins for SDK surface that consumers still expect

/// Local replacement for the SDK's removed `SPVSyncState`. Shape matches
/// what consumers read.
public enum SPVSyncState {
    case idle
    case waitForEvents
    case waitingForConnections
    case syncing
    case synced
    case error
    case unknown

    public func isComplete() -> Bool { self == .synced }

    /// Caught up with the chain: `.synced`, or dash-spv's steady state once
    /// fully synced, `.waitForEvents` at full progress. `.waitForEvents` is
    /// also the pre-start default, which the progress tells apart.
    public func isCaughtUp(progress: Double) -> Bool {
        self == .synced || (self == .waitForEvents && progress >= 0.999)
    }
}

/// Local replacement for the SDK's removed `SPVSyncProgress`.
public struct SPVSyncProgress {
    public var state: SPVSyncState
    public var percentage: Double
    public var headers: PhaseSubProgress?
    public var filterHeaders: PhaseSubProgress?
    public var filters: PhaseSubProgress?
    public var masternodes: MasternodesSubProgress?

    public static func `default`() -> SPVSyncProgress {
        SPVSyncProgress(
            state: .idle,
            percentage: 0.0,
            headers: nil,
            filterHeaders: nil,
            filters: nil,
            masternodes: nil)
    }
}

public struct PhaseSubProgress {
    public let state: SPVSyncState
    public let percentage: Double
    public let currentHeight: UInt32
    public let targetHeight: UInt32
}

public struct MasternodesSubProgress {
    public let state: SPVSyncState
    public let currentHeight: UInt32
    public let targetHeight: UInt32
    public let diffsProcessed: UInt32
}

// MARK: - SwiftDashSDKSPVCoordinator

@objc(DWSwiftDashSDKSPVCoordinator)
public final class SwiftDashSDKSPVCoordinator: NSObject, ObservableObject {

    // MARK: - Singleton

    public static let shared = SwiftDashSDKSPVCoordinator()

    // MARK: - Logging

    fileprivate static let logger = AppLogger(category: "swift-sdk-migration.spv-coordinator")

    // MARK: - Published state

    @Published public private(set) var progress: Double = 0.0
    @Published public private(set) var state: SPVSyncState = .idle
    @Published public private(set) var tipHeight: UInt32 = 0
    @Published public private(set) var bestPeerHeight: UInt32 = 0
    /// The header tip from the last native progress read, when that read found
    /// the client caught up with a connected peer (`liveSyncedTip`); nil after
    /// any other read, once peers drop, and when the app goes to the background.
    /// Persisted heights, published before any peer answers, never set it.
    @Published public private(set) var liveSyncedTipHeight: UInt32?
    @Published public private(set) var lastError: String? = nil
    /// English reason for `lastError`, for the exported log: `lastError` is shown on screen, so it is localized.
    /// When a stop records the caller's error, this is `String(describing:)` of that error.
    public private(set) var lastErrorLogReason: String?
    @Published public private(set) var syncProgress: SPVSyncProgress = .default()
    @Published public private(set) var isRestarting = false
    @Published public private(set) var isApplyingChainResync = false
    /// Peers the SPV client is currently connected to, classified against
    /// the masternode list (Evonode / Masternode / Normal, or Unknown while
    /// the masternode phase hasn't synced).
    @Published public private(set) var connectedPeers: [PlatformSpvPeerInfo] = []

    // MARK: - Internal state

    private var runningNetwork: Network?

    /// Devnet peers discovered by `preflightDevnetStartIfNeeded(for:)`, held
    /// for the `performStart(for:)` that follows it. Nil when no preflight has
    /// run for the pending start, which is the Core-only restart's case.
    private var devnetPreflight: DevnetStartPreflight?

    private var progressCancellable: AnyCancellable?
    private var progressObservationCancellable: AnyCancellable?
    private var peersCancellable: AnyCancellable?
    private var balanceRefreshCancellable: AnyCancellable?
    private var backgroundCancellable: AnyCancellable?
    private var paymentTipLifetime = ContactPaymentTipLifetime()

    /// Network whose CoinJoin gap was widened for a one-time recovery scan
    /// during the current run, so a subsequent full sync can mark recovery
    /// complete when nothing remains to recover. `nil` when no widen is active.
    private var coinJoinRecoveryWidenedNetwork: Network?
    /// The wallets widened (and, under a reset intent, rewound) for the
    /// current recovery scan, and the tip the scan was first seen complete
    /// at. Completion is acknowledged only once each wallet's persisted
    /// checkpoint reaches that tip — see `CoinJoinRescanCompletion`.
    private var coinJoinRecoveryWalletIds: [Data] = []
    private var coinJoinRecoveryScanTip: UInt32?

    /// Whether the manager publishers that feed progress, peers and the
    /// balance bridge are currently detached.
    ///
    /// `prepareForNetworkSwitch()` detaches them and clears wallet state
    /// WITHOUT clearing `runningNetwork`, so `isRunning` alone would still
    /// report a usable Core while nothing is feeding it. Readiness has to
    /// consult this too, or a refresh queued between the preparation and the
    /// switch's own rebuild can elide that rebuild and strand the runtime with
    /// no subscriptions and a cleared balance.
    @MainActor
    private(set) var subscriptionsDetached: Bool = false

    /// Network-switch preparations (see `NetworkSwitchPreparationGate`). The
    /// stop's `stopSpv()` await is long enough for a preparation to land in
    /// it, so the stop and the restart check the gate after that await.
    @MainActor
    private var switchPreparation = NetworkSwitchPreparationGate()

    /// The persistence scopes whose `stopSpv()` failed in this process:
    /// `clearChainStoreBeforeStart` leaves such a scope's store delete to a
    /// later launch (see `SPVChainStoreRebuild.StoreClearGate`).
    @MainActor
    private var storeClearGate = SPVChainStoreRebuild.StoreClearGate()

    /// The persistence scope the running client was started on. Kept apart
    /// from `runningNetwork`, whose devnet scope follows the configured devnet
    /// name and can change while that client is still up. Readable so a
    /// `.syncDone` can be attributed to the client that produced it rather
    /// than to the network key, which a switch flips before the outgoing
    /// client's resting snapshot has stopped being delivered.
    @MainActor
    private(set) var runningScope: String?

    @MainActor
    var isRunning: Bool { runningNetwork != nil }

    /// Whether the SDK's SPV client is actually running — not merely whether
    /// this coordinator believes it started one.
    ///
    /// `isRunning` is a Swift-side flag: set when this coordinator starts a
    /// client, cleared when it stops one. A client that dies inside the SDK
    /// never clears it, so `isRunning` alone reports a dead Core as healthy.
    /// Readiness must ask the SDK, or every self-firing trigger — launch, the
    /// sync strip's Retry, "Sync Now", the connectivity-return kick — elides
    /// the very rebuild that would revive it, and the session has no way back.
    /// `isAlreadyRunning(manager:network:)` asks the same question of a manager
    /// the caller already holds; this one resolves the manager from the host.
    @MainActor
    var isSPVClientRunning: Bool {
        guard runningNetwork != nil,
              let manager = SwiftDashSDKHost.shared.manager else { return false }
        return (try? manager.isSpvRunning()) == true
    }

    // MARK: - Init

    private override init() {
        super.init()
    }

    // MARK: - Public lifecycle (async)
    //
    // Invoked by `SwiftDashSDKWalletRuntime`'s single async pipeline,
    // which owns the canonical `currentNetwork` state and serializes
    // start / stop ordering.

    /// `preparationsAtStart` is the `networkSwitchStartToken()` the runtime
    /// took when it resolved `network`, before its reset.
    @MainActor
    func startAsync(for network: Network, preparationsAtStart: Int) async throws {
        switch await performStart(for: network, preparationsAtStart: preparationsAtStart) {
        case .success: return
        case .failure(let error): throw error
        }
    }

    /// The token for a start that picks its network now (see
    /// `NetworkSwitchPreparationGate.startToken()`).
    @MainActor
    func networkSwitchStartToken() -> Int {
        switchPreparation.startToken()
    }

    @MainActor
    func stopAsync(lastError: Error?) async {
        do {
            try await performStop(lastError: lastError, clearBalance: true)
        } catch {
            Self.logger.error("🛰️ SPVCOORD :: stop failed during full reset: \(error)")
        }
    }

    /// Stop only Core SPV, preserving the host, wallet and published balance.
    @MainActor
    func stopCoreAsync() async {
        do {
            try await performStop(lastError: nil, clearBalance: false)
        } catch {
            Self.logger.error("🛰️ SPVCOORD :: Core-only stop failed: \(error)")
        }
    }

    /// Atomically stop and start Core SPV on the manager already owned by the
    /// host. Runtime serialization prevents a second lifecycle request from
    /// entering until this whole transaction completes.
    @MainActor
    func restartAsync() async throws {
        let host = SwiftDashSDKHost.shared
        guard let manager = host.manager,
              host.wallet != nil,
              let network = host.runningNetwork else {
            let error = StartError.runtimeNotRunning
            setLastError(error.localizedDescription, log: AppLogMessage.errorSummary(error))
            throw error
        }

        do {
            try await CoreSPVRestartOperation.run(
                setRestarting: { self.isRestarting = $0 },
                stop: {
                    try await self.performStop(lastError: nil, clearBalance: false)
                },
                networkSwitchPrepared: { self.switchPreparation.isPending },
                start: {
                    switch await self.performStart(
                        manager: manager, for: network,
                        preparationsAtStart: self.switchPreparation.startToken()) {
                    case .success:
                        return
                    case .failure(let error):
                        throw error
                    }
                })
        } catch {
            setLastError(error.localizedDescription, log: "restart failed: \(AppLogMessage.errorSummary(error))")
            Self.logger.error("🛰️ SPVCOORD :: restart failed: \(error)")
            throw error
        }
    }

    // MARK: - Implementation

    /// Whether SPV is already up on `network`, so a repeated start is a no-op.
    ///
    /// One home for the condition: both the pre-start DashPay readiness pass
    /// and the shared start path elide their work on it, and they must agree —
    /// a readiness pass that ran while the start it precedes was elided would
    /// be pure latency.
    @MainActor
    private func isAlreadyRunning(manager: PlatformWalletManager, network: Network) -> Bool {
        (try? manager.isSpvRunning()) == true && runningNetwork == network
    }

    /// Validate the devnet configuration and discover SPV peers BEFORE the
    /// caller builds the SDK.
    ///
    /// `performStart(for:)` does this too, but the managed runtime path calls
    /// `SwiftDashSDKHost.start` first and `startAsync` only after it — so on
    /// that path the SDK build, which fetches the same `/masternodes`
    /// endpoint and cannot construct a devnet SDK without it, failed before
    /// the preflight could report `devnetNotConfigured` or
    /// `devnetPeerDiscoveryFailed`. The runtime calls this ahead of
    /// `host.start`; the peers are kept for the start that follows, so the app
    /// still performs exactly one discovery fetch per start.
    ///
    /// A no-op off devnet and when SPV already runs on this network — the same
    /// elision the start paths make, so a repeated start never pays a
    /// multi-second fetch to reach a guard that returns immediately.
    @MainActor
    func preflightDevnetStartIfNeeded(for network: Network) async throws {
        guard network == .devnet else { return }
        if let manager = SwiftDashSDKHost.shared.manager,
           isAlreadyRunning(manager: manager, network: network) {
            return
        }
        guard DevnetConfiguration.isConfigured,
              let quorumURL = DevnetConfiguration.quorumURL else {
            throw StartError.devnetNotConfigured
        }

        let scope = Network.devnet.persistenceScope
        if devnetPreflight?.peers(forScope: scope, quorumURL: quorumURL) != nil {
            return
        }

        // `discoverActiveMasternodes` blocks on a semaphore for up to ~6 s —
        // parked on a dedicated GCD queue, never on the MainActor or the Swift
        // cooperative pool.
        let discovered = await Self.discoverDevnetMasternodes(quorumURL: quorumURL)

        // Re-entry guard after the multi-second suspension, as at every other
        // devnet discovery site: a network switch meanwhile makes this
        // preflight belong to an abandoned start.
        guard WalletEnvironment.network == network else {
            Self.logger.info("🛰️ SPVCOORD :: devnet preflight superseded during peer discovery")
            throw StartError.superseded
        }
        guard let discovered, !discovered.isEmpty else {
            throw StartError.devnetPeerDiscoveryFailed(quorumURL: quorumURL)
        }

        devnetPreflight = DevnetStartPreflight(
            scope: scope,
            quorumURL: quorumURL,
            peers: discovered.map(\.spvPeer))
        Self.logger.info(
            "🛰️ SPVCOORD :: devnet preflight discovered \(discovered.count, privacy: .public) peer(s) for \(scope, privacy: .public)")
    }

    @MainActor
    private func performStart(for network: Network, preparationsAtStart: Int) async -> Result<Void, Error> {
        // Checked before `host.start` builds the SDK: an unconfigured devnet
        // would otherwise surface as a cryptic SDK-init failure (the SDK
        // reads the quorum URL itself and can't discover DAPI nodes without
        // it). The shared start path re-checks for the Core-only restart
        // entry, which skips this method.
        if network == .devnet, !DevnetConfiguration.isConfigured {
            return .failure(StartError.devnetNotConfigured)
        }

        let host = SwiftDashSDKHost.shared

        // Devnet peer discovery runs BEFORE `host.start` builds the SDK:
        // `SDK.init` performs its own `/masternodes` fetch against the same
        // quorum URL and refuses to build without it, so a dead quorum
        // service would fail inside `host.start` first and surface as the
        // generic wallet-import error below instead of
        // `devnetPeerDiscoveryFailed`. Probing the endpoint here reports the
        // actionable error before the SDK build gets a chance to wrap it,
        // and the discovered peers are passed through to the shared start
        // path so a full devnet start performs one app-side fetch (the
        // SDK's internal fetch is its own and stays).
        //
        // Skipped when SPV is already up on this network, on the same
        // condition the readiness pass and the shared path elide on: a
        // repeated start must not pay a multi-second fetch (or fail on a
        // transient one) only to reach a guard that returns immediately.
        var discoveredDevnetPeers: [String]? = nil
        if network == .devnet,
           host.manager.map({ isAlreadyRunning(manager: $0, network: network) }) != true {
            guard let quorumURL = DevnetConfiguration.quorumURL else {
                return .failure(StartError.devnetNotConfigured)
            }

            // Peers the runtime's preflight already discovered, for exactly
            // this devnet and quorum URL. Consumed once: a preflight made for
            // another devnet (settings changed in between) reports nil and is
            // dropped in favour of a fresh discovery below.
            let scope = Network.devnet.persistenceScope
            let preflighted = devnetPreflight?.peers(forScope: scope, quorumURL: quorumURL)
            devnetPreflight = nil

            if let preflighted {
                discoveredDevnetPeers = preflighted
            } else {
                // `discoverActiveMasternodes` blocks on a semaphore for up to
                // ~6 s — parked on a dedicated GCD queue, never on the MainActor
                // or the Swift cooperative pool.
                let discovered = await Self.discoverDevnetMasternodes(quorumURL: quorumURL)

                // Re-entry guard after the multi-second suspension, identical
                // to the shared start path's: if the user switched networks
                // meanwhile, starting the abandoned devnet client would revive
                // sync the lifecycle queue is about to tear down.
                guard WalletEnvironment.network == network else {
                    Self.logger.info("🛰️ SPVCOORD :: devnet start superseded during peer discovery")
                    return .failure(StartError.superseded)
                }

                guard let discovered, !discovered.isEmpty else {
                    return .failure(StartError.devnetPeerDiscoveryFailed(quorumURL: quorumURL))
                }
                discoveredDevnetPeers = discovered.map(\.spvPeer)
            }
        }

        let manager: PlatformWalletManager
        let wallet: ManagedPlatformWallet
        do {
            (manager, wallet) = try await host.start(network: network)
        } catch {
            Self.logger.error("🛰️ SPVCOORD :: host.start failed: \(error)")
            return .failure(StartError.walletImport(error))
        }

        // `host.start` can take seconds, and a switch prepared meanwhile
        // overtakes this start before it publishes the outgoing balance.
        if isOvertakenByNetworkSwitch(since: preparationsAtStart) {
            return .failure(StartError.superseded)
        }

        // Publish the persisted balance before any network work. `host.start`
        // has run `loadFromPersistor` (HOST stage 4/4), which hydrates the core
        // wallet's balance from SwiftData, and `coreWallet().balance()` reads
        // that in memory — no SPV client, no peers, no I/O. Without this the
        // home screen sits on 0.00 until the DashPay readiness pass and
        // `startSpv` both complete, and stays there for the whole session when
        // either fails: exactly the offline "wallet shows 0" report.
        refreshBalanceBridge()

#if DASHPAY
        // Startup order: identity → contacts → contact accounts → core sync.
        // A contact's DIP-15 addresses must be watched before the first filter
        // set is built, or a payment in an already-scanned block is invisible
        // until the DIP-15 rescan repairs it. Bounded by its own budget and
        // best-effort throughout: whatever isn't ready in time is left to that
        // rescan, exactly as before this call existed.
        //
        // Deliberately here and not in the shared `performStart(manager:for:)`
        // — a Core-only restart re-enters that one, and it must not pay for a
        // Platform round trip it cannot benefit from.
        //
        // Skipped when SPV is already up on this network: the start that
        // brought it up already ran this pass, and the shared path below
        // elides its own work on the same condition. Without this check a
        // repeated start would wait out the SDK's whole startup budget only
        // to reach a guard that returns immediately.
        if !isAlreadyRunning(manager: manager, network: network) {
            await DashPayContactAddressReadiness.awaitReady(
                manager: manager, wallet: wallet, network: network)
        }
#endif

        return await performStart(
            manager: manager, for: network,
            preparationsAtStart: preparationsAtStart,
            discoveredDevnetPeers: discoveredDevnetPeers)
    }

    /// `preparationsAtStart` is the `switchPreparation` token taken when the
    /// whole start picked its network, before any of its awaits.
    @MainActor
    private func performStart(
        manager: PlatformWalletManager,
        for network: Network,
        preparationsAtStart: Int,
        discoveredDevnetPeers: [String]? = nil
    ) async -> Result<Void, Error> {
        // If SPV is already running on this network, treat it as a
        // success. Mirrors `SwiftDashSDKWalletRuntime.shouldSkipRefresh`'s
        // start-elision intent.
        if isAlreadyRunning(manager: manager, network: network) {
            Self.logger.info("🛰️ SPVCOORD :: already running on \(network.rawValue, privacy: .public)")
            return .success(())
        }

        guard network != .regtest else {
            return .failure(StartError.dataDirectory(HostUnsupportedNetwork(network: network)))
        }

        // The scope the data directory is built from. A devnet's scope
        // follows the configured devnet name, which can change across the
        // awaits below; everything keyed by scope here uses this one.
        let scope = network.persistenceScope
        let dataDir: String
        do {
            dataDir = try makeSPVDataDirectory(for: network).path
        } catch {
            Self.logger.error("🛰️ SPVCOORD :: SPV dataDir failed: \(error)")
            return .failure(StartError.dataDirectory(error))
        }

        // Devnet has no built-in seed nodes: SPV peers are discovered from
        // the quorum-list service's `/masternodes` endpoint, using each
        // masternode's verbatim `address` field (`ip:CoreP2PPort` — moutai
        // reports :20001, so never assume the canonical 29999). The devnet
        // name is mandatory — Core devnet peers drop handshakes whose user
        // agent lacks `devnet.devnet-<name>`. Mainnet/testnet keep today's
        // config byte-for-byte (empty peer override, FFI seed nodes).
        var devnetPeers: [String] = []
        var devnetName: String? = nil
        if network == .devnet {
            guard DevnetConfiguration.isConfigured,
                  let quorumURL = DevnetConfiguration.quorumURL,
                  let name = DevnetConfiguration.devnetName else {
                return .failure(StartError.devnetNotConfigured)
            }
            devnetName = name

            if let discoveredDevnetPeers {
                // Peers discovered pre-flight by `performStart(for:)`, ahead
                // of `host.start` — reuse them instead of fetching
                // `/masternodes` a second time. `host.start` (and the
                // readiness pass) suspended since that discovery, so re-check
                // supersession here just as the fallback below does after its
                // own suspension.
                guard WalletEnvironment.network == network else {
                    Self.logger.info("🛰️ SPVCOORD :: devnet start superseded during host start")
                    return .failure(StartError.superseded)
                }
                devnetPeers = discoveredDevnetPeers
            } else {
                // No pre-flight discovery: the Core-only restart
                // (`restartAsync`) enters this method directly, so it fetches
                // its own peer list here.
                //
                // `discoverActiveMasternodes` blocks on a semaphore for up to
                // ~6 s — parked on a dedicated GCD queue, never on the MainActor
                // or the Swift cooperative pool.
                let discovered = await Self.discoverDevnetMasternodes(quorumURL: quorumURL)

                // Re-entry guard after the multi-second suspension: if the user
                // switched networks meanwhile (the persisted selection moved),
                // starting the abandoned devnet client here would revive sync
                // the lifecycle queue is about to tear down. Mirrors
                // CoreSpvLauncher's `stillCurrent` check.
                guard WalletEnvironment.network == network else {
                    Self.logger.info("🛰️ SPVCOORD :: devnet start superseded during peer discovery")
                    return .failure(StartError.superseded)
                }

                guard let discovered, !discovered.isEmpty else {
                    return .failure(StartError.devnetPeerDiscoveryFailed(quorumURL: quorumURL))
                }
                devnetPeers = discovered.map(\.spvPeer)
            }
        }

        let config = PlatformSpvStartConfig(
            dataDir: dataDir,
            network: network,
            userAgent: nil,
            peers: devnetPeers,
            restrictToConfiguredPeers: !devnetPeers.isEmpty,
            startFromHeight: 0,
            devnetName: devnetName)

        // One-time wide CoinJoin recovery scan: on the first launch (per
        // network) of every wallet, widen the CoinJoin address gap (matching
        // DashSync) and pre-generate the addresses BEFORE startSpv, so the
        // initial filter already covers the full window and scattered mixed
        // coins are found. Reverts to the default gap once the scan completes
        // (a near-empty one-time scan for wallets that never used CoinJoin).
        applyCoinJoinRecoveryGapIfNeeded(for: network)

        // Pending birth-height chain resync: with the store deleted BEFORE
        // startSpv, the client re-anchors at the restored (lowered) birth
        // height and the armed rescan walks the recovered range. Must also
        // run before startSpv so the delete never races the sync loop's
        // segment writes. See `SPVChainResyncMarker` for why this only
        // happens on the launch after the marker was armed.
        //
        // Then the wallets imported, or recreated from the Keychain, since the last
        // start: the store may be anchored above their history. Before
        // startSpv for the same reason.
        let appliedChainResync = await applyPendingChainResyncIfNeeded(
            for: network, scope: scope, dataDir: dataDir, manager: manager)
        let rebuiltForWalletIds = await rebuildChainStoreIfPending(
            for: network, scope: scope, dataDir: dataDir, manager: manager,
            storeAlreadyCleared: appliedChainResync != nil)

        // A start that began after the preparation consumes it.
        if isOvertakenByNetworkSwitch(since: preparationsAtStart) {
            return .failure(StartError.superseded)
        }
        switchPreparation.consume()

        // The rebuild marker has the resync marker's contract (below): it
        // survives a failed startSpv and is consumed only once the client
        // that anchors the rebuilt store is running.
        // The SDK runs the blocking native start off the main actor: opening
        // the SPV store can take many seconds (a one-time storage migration
        // took 14 s on a device), and the blocking overload froze the UI for
        // all of it. The main actor is free for the whole await below.
        do {
            try await SPVChainStoreRebuild.finish(walletIds: rebuiltForWalletIds, scope: scope, afterStarting: {
                try await manager.startSpv(config: config)
            })
        } catch {
            Self.logger.error("🛰️ SPVCOORD :: startSpv failed: \(error)")
            return .failure(StartError.spvClient(error))
        }

        // The resync marker survives a failed startSpv (the store is empty
        // either way; the next launch simply re-applies), and is consumed
        // only once the resynced client is actually running — which it is
        // even when a network switch overtook the start below. Only the
        // marker this start applied is consumed: the main actor was free for
        // the whole await, so the Sync Info screen may have armed a new
        // resync meanwhile, and that one must survive to the next launch.
        if let appliedChainResync,
           SPVChainResyncMarker.clear(applied: appliedChainResync, for: network) {
            Self.logger.info("🛰️ SPVCOORD :: chain resync applied on \(network.rawValue, privacy: .public)")
        }

        // Recorded before the overtake check: the client is running either
        // way, and `performStop` stops a client this coordinator owns.
        runningNetwork = network
        runningScope = scope

        // `prepareForNetworkSwitch()` runs outside the lifecycle queue, so a
        // switch can land during the start's await (the stop has the same
        // check after its own await). Its preparation already detached the
        // subscriptions and cleared the published state; re-attaching here
        // would publish the outgoing network's progress and balance as the
        // new network's. The switch's refresh, queued behind this start,
        // begins with a reset that stops the client just started.
        if isOvertakenByNetworkSwitch(since: preparationsAtStart) {
            Self.logger.info(
                "🛰️ SPVCOORD :: network switch prepared during the start of \(network.rawValue, privacy: .public); leaving it to the switch")
            return .failure(StartError.superseded)
        }

        setLastError(nil, log: nil)
        subscribeToManagerProgress(manager: manager)
        refreshBalanceBridge()

        Self.logger.info("🛰️ SPVCOORD :: started on \(network.rawValue, privacy: .public)")
        return .success(())
    }

    /// Whether a network switch was prepared after a start that recorded
    /// `preparationsAtStart` began. Such a start must not publish a balance or
    /// start SPV: both would belong to the outgoing network.
    @MainActor
    func isOvertakenByNetworkSwitch(since preparationsAtStart: Int) -> Bool {
        guard switchPreparation.isOvertaken(since: preparationsAtStart) else { return false }
        Self.logger.info("🛰️ SPVCOORD :: start superseded by a network switch preparation")
        return true
    }

    /// `isOvertakenByNetworkSwitch(since:)` without the log line: for a caller
    /// that only classifies a `superseded` it already received, after the
    /// start logged the overtake itself.
    @MainActor
    func wasOvertakenByNetworkSwitch(since preparationsAtStart: Int) -> Bool {
        switchPreparation.isOvertaken(since: preparationsAtStart)
    }

    /// Detach every publisher that feeds published state, without touching the
    /// FFI. Shared by `performStop` and `prepareForNetworkSwitch` so the
    /// pre-switch silencing can never drift from the real teardown.
    @MainActor
    private func detachManagerSubscriptions() {
        subscriptionsDetached = true
        progressCancellable?.cancel()
        progressCancellable = nil
        progressObservationCancellable?.cancel()
        progressObservationCancellable = nil
        peersCancellable?.cancel()
        peersCancellable = nil
        balanceRefreshCancellable?.cancel()
        balanceRefreshCancellable = nil
        backgroundCancellable?.cancel()
        backgroundCancellable = nil
    }

    /// Drop the outgoing network's balance the moment a network switch is
    /// requested, ahead of the runtime's serialized stop.
    ///
    /// `performStop` only runs once the lifecycle queue reaches it (after the
    /// seed-migrator wait and the BLAST teardown), and until then the 1 Hz
    /// progress tick keeps re-publishing the previous network's balance — which
    /// the home screen renders as the newly selected network's funds.
    @MainActor
    func prepareForNetworkSwitch() {
        switchPreparation.prepare()
        detachManagerSubscriptions()
        SwiftDashSDKWalletState.shared.clearAllState()
    }

    /// The native SPV stop waits for the client's current sync tick and task
    /// drain. The SDK bounds the client stop at 15 s and the run-loop join at
    /// 15 s plus a 2 s abort grace, about 32 s in all, after first waiting for
    /// any SPV broadcast still awaiting acceptance. It runs off the main thread
    /// through the SDK's async `stopSpv()`. Subscriptions are detached before
    /// that wait, and the runtime's lifecycle queue keeps any start behind
    /// this stop.
    @MainActor
    private func performStop(lastError: Error?, clearBalance: Bool) async throws {
        detachManagerSubscriptions()

        if let manager = SwiftDashSDKHost.shared.manager {
            var stopAttempted = false
            do {
                // `isSpvRunning()` turns false once background sync has failed,
                // while the SDK holds the client until it is stopped, so a
                // client this coordinator started is stopped either way.
                if try (runningNetwork != nil || manager.isSpvRunning()) {
                    stopAttempted = true
                    try await manager.stopSpv()
                }
                Self.logger.info("🛰️ SPVCOORD :: stopped")
            } catch {
                Self.logger.error("🛰️ SPVCOORD :: stopSpv threw: \(error)")
                // A network switch prepared before or during this stop
                // detached the outgoing manager's subscriptions; re-attaching
                // them would publish that network's progress and balance again.
                if switchPreparation.allowsReattachingAfterFailedStop {
                    subscribeToManagerProgress(manager: manager)
                }
                setLastError(error.localizedDescription, log: "stopSpv threw: \(AppLogMessage.errorSummary(error))")
                state = .error
                // A failed `isSpvRunning()` query leaves no client behind.
                // Any throw from `stopSpv()` counts, including one the SDK
                // raises before the native stop: the two are not told apart.
                if stopAttempted,
                   let stopping = runningScope ?? SwiftDashSDKHost.shared.runningNetwork?.persistenceScope {
                    storeClearGate.recordFailedStop(scope: stopping)
                }
                throw StartError.stopSpv(error)
            }
        }

        if clearBalance {
            // Drop the bridge'd balance so a network switch / wipe doesn't
            // leak the previous wallet's value into the next session. A
            // Core-only stop/restart deliberately preserves it.
            SwiftDashSDKWalletState.shared.clearBalance()
        }

        runningNetwork = nil
        runningScope = nil
        coinJoinRecoveryWidenedNetwork = nil
        coinJoinRecoveryWalletIds = []
        coinJoinRecoveryScanTip = nil
        resetPublishedState()
        setLastError(lastError?.localizedDescription, log: lastError.map { AppLogMessage.errorSummary($0) })
    }

    private func setLastError(_ shown: String?, log: String?) {
        lastError = shown
        lastErrorLogReason = log
    }

    // MARK: - CoinJoin recovery (one-time wide gap)

    /// Widen the CoinJoin address gap limit for the one-time recovery scan —
    /// applied on the first launch per network, until the recovery flag is set
    /// (see `CoinJoinRecovery`). Must run BEFORE `startSpv` so the initial
    /// filter covers the wide window. The flag is per network and one SPV
    /// start syncs every wallet the manager holds, so every wallet is widened:
    /// after a local-store reset all of them lost their persisted deep UTXOs,
    /// and the flag set at the end of the scan must not leave an inactive
    /// wallet unscanned. No-op once recovered. Best-effort: a failure is logged
    /// and leaves the flag unset to retry next launch.
    @MainActor
    private func applyCoinJoinRecoveryGapIfNeeded(for network: Network) {
        coinJoinRecoveryWidenedNetwork = nil
        coinJoinRecoveryWalletIds = []
        coinJoinRecoveryScanTip = nil
        guard CoinJoinRecovery.shared.needsWideRecoveryGap(for: network) else { return }

        guard let manager = SwiftDashSDKHost.shared.manager, !manager.wallets.isEmpty else {
            Self.logger.warning("🛰️ SPVCOORD :: coinjoin recovery: no wallets bound — skipping gap widen")
            return
        }

        do {
            // Widen the CoinJoin account's gap limit so the SPV scan re-discovers
            // mixed coins scattered beyond the default gap on BOTH the external
            // `/0/` and internal `/1/` pools. Core clamps to [1, MAX_GAP_LIMIT].
            for wallet in manager.wallets.values {
                try wallet.coreWallet().setGapLimit(
                    accountType: .coinJoin,
                    accountIndex: 0,
                    gapLimit: CoinJoinRecovery.recoveryGapLimit)
            }
            // A pending local-store reset intent: wallet rows that survived an
            // interrupted removal keep their filter checkpoint, and dash-spv
            // resumes at `syncedHeight + 1` however wide the gap is, so the
            // history that lived only in the lost WAL would never be walked.
            // Rewind every wallet to the import floor before `startSpv`; a
            // rewind failure leaves the widened network unset, so the scan's
            // completion cannot finish the intent, and the next start rewinds
            // again.
            if CoinJoinRecovery.shared.isResetRescanPending(for: network) {
                // The persisted checkpoint is lowered with the in-memory one,
                // so the durable acknowledgement below can be met only by a
                // checkpoint the persister writes AFTER this scan — never by a
                // surviving pre-reset row that already sat at the tip. A
                // failed save throws: fail closed, keep the intent, and let
                // the next launch try again.
                let floor = try rewindToImportFloor(
                    walletIds: Array(manager.wallets.keys), network: network, manager: manager)
                Self.logger.info(
                    "🛰️ SPVCOORD :: reset rescan intent pending on \(network.rawValue, privacy: .public) — filter checkpoints rewound to \(floor, privacy: .public) for \(manager.wallets.count, privacy: .public) wallet(s)")
            }
            coinJoinRecoveryWidenedNetwork = network
            coinJoinRecoveryWalletIds = Array(manager.wallets.keys)
            Self.logger.info(
                "🛰️ SPVCOORD :: coinjoin recovery gap widened on \(network.rawValue, privacy: .public) to \(CoinJoinRecovery.recoveryGapLimit, privacy: .public) for \(manager.wallets.count, privacy: .public) wallet(s)")
        } catch {
            // Partial widening or rewinding is not recorded: the flag and the
            // intent stay, and the next launch widens and rewinds every
            // wallet again.
            Self.logger.error(
                "🛰️ SPVCOORD :: coinjoin recovery widen/rewind failed: \(error)")
        }
    }

    // MARK: - Pending chain resync application

    /// Apply a pending birth-height chain resync (see `SPVChainResyncMarker`):
    /// delete the network's SPV store so the upcoming `startSpv` re-anchors at
    /// the restored birth height, and rewind the wallet's live filter
    /// checkpoint to the marker height. The rewind is belt-and-suspenders for
    /// the arming session having re-raised the persisted `syncedHeight` after
    /// the arm (the arming save already rewound the row, which normally feeds
    /// the restore); a rewind failure is logged but doesn't retain the marker.
    ///
    /// Returns the marker that was applied — the caller clears exactly that
    /// one once `startSpv` succeeds, so a resync armed during the start is
    /// not consumed with it. Returns nil (marker retained) when there is
    /// nothing pending, the marker was armed by this process (it must wait
    /// for a launch that restores the lowered birth height into Rust), or the
    /// store was not cleared (see `clearChainStoreBeforeStart`).
    @MainActor
    private func applyPendingChainResyncIfNeeded(
        for network: Network,
        scope: String,
        dataDir: String,
        manager: PlatformWalletManager
    ) async -> SPVChainResyncMarker.Pending? {
        guard let pending = SPVChainResyncMarker.pending(for: network) else { return nil }
        guard !pending.armedByThisSession else {
            Self.logger.info("🛰️ SPVCOORD :: chain resync armed this session — deferred to next launch")
            return nil
        }
        guard await clearChainStoreBeforeStart(scope: scope, dataDir: dataDir, reason: "chain resync") else {
            return nil
        }

        do {
            try manager.spvRescanFilters(walletId: pending.walletId, fromHeight: pending.fromHeight)
        } catch {
            // The wallet may have been wiped since arming (nothing left to
            // rescan; the store delete was the safe direction regardless).
            Self.logger.error("🛰️ SPVCOORD :: chain resync rescan arm failed: \(error)")
        }

        Self.logger.info("🛰️ SPVCOORD :: chain store cleared for resync from height \(pending.fromHeight, privacy: .public)")
        return pending
    }

    /// Rebuild the chain store for wallets imported, or recreated from the
    /// Keychain, since the last start (see
    /// `SPVChainStoreRebuild`): rewind the imported wallets' filter
    /// checkpoints to the import floor and delete the network's SPV store, so
    /// the upcoming `startSpv` anchors at the lowest birth height now loaded.
    /// A wallet added beside a running one is walked by the live filter scan,
    /// from the old anchor, before the start that reaches this method; without
    /// the rewind that scan's checkpoint would hide everything below the
    /// anchor for good.
    ///
    /// Returns the wallet ids the rebuild was applied for — the caller drops
    /// them from the marker once `startSpv` succeeds. A wallet that is not
    /// loaded, or whose rewind failed, is left out and stays pending. Returns
    /// none (marker retained) when nothing is pending, no pending wallet was
    /// rewound, or the store was not cleared (see
    /// `clearChainStoreBeforeStart`); the imported wallets then sync on the
    /// old store, without their older history, until a later start applies
    /// the rebuild.
    ///
    /// The scope's one-time wide CoinJoin scan is left as it is: the rebuilt
    /// scan walks the wallets at whatever gap that scan's own state gives
    /// this start — the default one on a scope where it already completed,
    /// also when it completed on the old store while the rebuild was
    /// deferred.
    @MainActor
    private func rebuildChainStoreIfPending(
        for network: Network,
        scope: String,
        dataDir: String,
        manager: PlatformWalletManager,
        storeAlreadyCleared: Bool
    ) async -> [Data] {
        let floor = SwiftDashSDKHost.importedWalletBirthHeight(for: network)
        let imported = await SPVChainStoreRebuild.apply(
            scope: scope,
            isLoaded: { manager.wallets[$0] != nil },
            rewind: { walletId in
                do {
                    _ = try self.rewindToImportFloor(walletIds: [walletId], network: network, manager: manager)
                    return true
                } catch {
                    DWLogger.log(
                        "SPVCOORD chain store rebuild FAILED scope=\(scope) step=rewind codes=\(WalletPreparationFailure(error: error).codes.joined(separator: ","))")
                    return false
                }
            },
            clearStore: {
                if storeAlreadyCleared { return true }
                return await self.clearChainStoreBeforeStart(
                    scope: scope, dataDir: dataDir, reason: "chain store rebuild")
            })
        guard !imported.isEmpty else { return [] }

        let stillPending = (SPVChainStoreRebuild.pendingWalletIds(scope: scope)?.count ?? 0) - imported.count
        DWLogger.log("SPVCOORD chain store rebuilt scope=\(scope) wallets=\(imported.count) stillPending=\(stillPending) floor=\(floor)")
        return imported
    }

    /// Rewind `walletIds`' filter checkpoints to `network`'s import floor, in
    /// memory and on disk, and return that floor. The rescan API lowers only
    /// the in-memory checkpoint; without the persisted one a launch that
    /// interrupts the scan would resume above the range it was meant to walk.
    /// Before `startSpv` only (see `persistLoweredCheckpoints`).
    @MainActor
    private func rewindToImportFloor(
        walletIds: [Data],
        network: Network,
        manager: PlatformWalletManager
    ) throws -> UInt32 {
        let floor = SwiftDashSDKHost.importedWalletBirthHeight(for: network)
        for walletId in walletIds {
            try manager.spvRescanFilters(walletId: walletId, fromHeight: floor)
        }
        try persistLoweredCheckpoints(for: walletIds, floor: floor)
        return floor
    }

    /// Empty the SPV store at `dataDir` (see `SPVChainStoreRebuild.emptyStore`).
    /// Never performed on MainActor.
    private nonisolated static func resetSPVStore(atPath dataDir: String) async throws {
        try await Task.detached(priority: .userInitiated) {
            let fileManager = FileManager()
            try SPVChainStoreRebuild.emptyStore(
                at: URL(fileURLWithPath: dataDir, isDirectory: true),
                movingInto: fileManager.temporaryDirectory
                    .appendingPathComponent("spv-store-trash", isDirectory: true),
                fileManager: fileManager)
        }.value
    }

    /// Clear `scope`'s chain store at `dataDir` ahead of `startSpv`, for the
    /// birth-height resync and the import rebuild alike. Returns false, with
    /// the store untouched, when this scope's SPV stop failed earlier in this
    /// process (see `storeClearGate`) or the store could not be moved
    /// away.
    @MainActor
    private func clearChainStoreBeforeStart(scope: String, dataDir: String, reason: String) async -> Bool {
        do {
            let cleared = try await storeClearGate.clear(scope: scope) {
                isApplyingChainResync = true
                defer { isApplyingChainResync = false }
                try await Self.resetSPVStore(atPath: dataDir)
            }
            if !cleared {
                DWLogger.log("SPVCOORD \(reason) deferred scope=\(scope) reason=stop-failed")
            }
            return cleared
        } catch {
            DWLogger.log(
                "SPVCOORD \(reason) FAILED scope=\(scope) step=delete codes=\(WalletPreparationFailure(error: error).codes.joined(separator: ","))")
            return false
        }
    }

    /// After a widened recovery scan has completed on the network, mark
    /// recovery complete so future launches revert to the fast default gap —
    /// but only once the recovered rows are durably persisted. One completed
    /// wide scan is sufficient: the deep CoinJoin (4') UTXOs it discovered —
    /// and their address metadata — are persisted and reload on every later
    /// launch independently of the gap limit, so re-widening would only
    /// re-find the same coins. An interrupted scan never completes, so it
    /// safely retries next launch. (Sweeping is the user's separate choice
    /// and no longer drives re-scanning.)
    ///
    /// Completion is the steady-state reading, not only the transient
    /// `.synced` snapshot (`CoinJoinRescanCompletion.networkScanComplete`);
    /// the tip seen then is the bar every wallet's persisted checkpoint must
    /// reach before the flag — and a pending reset intent — are finished.
    @MainActor
    private func maybeCompleteCoinJoinRecovery(state: SPVSyncState, progress: Double, scannedTip: UInt32) {
        guard let network = coinJoinRecoveryWidenedNetwork, network == runningNetwork else { return }
        if coinJoinRecoveryScanTip == nil,
           CoinJoinRescanCompletion.networkScanComplete(
               synced: state == .synced, waitingForEvents: state == .waitForEvents, progress: progress) {
            coinJoinRecoveryScanTip = scannedTip
            Self.logger.info("🛰️ SPVCOORD :: coinjoin recovery scan complete on \(network.rawValue, privacy: .public) at tip \(scannedTip, privacy: .public) — awaiting durable checkpoints")
        }
        acknowledgeCoinJoinRecoveryIfPersisted()
    }

    /// Finish the recovery once every widened wallet's persisted checkpoint
    /// has reached the completed scan's tip. Called from the progress tick
    /// and from every persister commit, since the ticks stop in steady state
    /// while the persister may still be draining the scan's last batches. A
    /// frozen checkpoint (rejected batch) or an unreadable row keeps the flag
    /// and the intent, so the next launch widens and rewinds again.
    @MainActor
    private func acknowledgeCoinJoinRecoveryIfPersisted() {
        guard let network = coinJoinRecoveryWidenedNetwork, network == runningNetwork,
              let tip = coinJoinRecoveryScanTip else { return }
        let checkpoints = persistedCheckpoints(for: coinJoinRecoveryWalletIds)
        guard CoinJoinRescanCompletion.durablyPersisted(scannedTip: tip, persistedCheckpoints: checkpoints) else { return }

        Self.logger.info("🛰️ SPVCOORD :: coinjoin recovery durably persisted on \(network.rawValue, privacy: .public) for \(checkpoints.count, privacy: .public) wallet(s) at tip \(tip, privacy: .public) — marking recovered")
        CoinJoinRecovery.shared.markRecovered(for: network)
        coinJoinRecoveryWidenedNetwork = nil
        coinJoinRecoveryWalletIds = []
        coinJoinRecoveryScanTip = nil
    }

    /// Lower every wallet row's persisted `syncedHeight` to `floor` (never
    /// raising it) in one save on the main context, the same write the SPV
    /// Status screen's birth-height resync performs. Runs before `startSpv`,
    /// so it cannot race the persister's own checkpoint writes.
    @MainActor
    private func persistLoweredCheckpoints(for walletIds: [Data], floor: UInt32) throws {
        guard let container = SwiftDashSDKHost.shared.modelContainer else {
            throw StartError.runtimeNotRunning
        }
        let context = container.mainContext
        var rows: [PersistentWallet] = []
        for walletId in walletIds {
            var descriptor = FetchDescriptor<PersistentWallet>(predicate: #Predicate { $0.walletId == walletId })
            descriptor.fetchLimit = 1
            guard let row = try context.fetch(descriptor).first else {
                throw StartError.runtimeNotRunning
            }
            rows.append(row)
        }
        try SPVChainStoreRebuild.lowerCheckpoints(of: rows, to: floor, checkpoint: \.syncedHeight) {
            if context.hasChanges {
                try context.save()
            }
        }
    }

    /// Each wallet's durable `syncedHeight` from the current network's store,
    /// `nil` where the row cannot be read. A main-context fetch of a handful
    /// of rows, on the same cadence as the balance refresh.
    @MainActor
    private func persistedCheckpoints(for walletIds: [Data]) -> [UInt32?] {
        guard let container = SwiftDashSDKHost.shared.modelContainer else {
            return walletIds.map { _ in nil }
        }
        let context = ModelContext(container)
        return walletIds.map { walletId in
            var descriptor = FetchDescriptor<PersistentWallet>(predicate: #Predicate { $0.walletId == walletId })
            descriptor.fetchLimit = 1
            return (try? context.fetch(descriptor))?.first?.syncedHeight
        }
    }

    @MainActor
    private func subscribeToManagerProgress(manager: PlatformWalletManager) {
        subscriptionsDetached = false
        progressCancellable = manager.$spvProgress
            .receive(on: RunLoop.main)
            .sink { [weak self] platformProgress in
                // `.receive(on: RunLoop.main)` puts us on the main thread,
                // so we can hop into MainActor isolation synchronously to
                // touch the host's `@MainActor` wallet inside applyProgress.
                MainActor.assumeIsolated {
                    self?.applyProgress(platformProgress)
                }
            }
        // A poll already in flight may deliver a read begun before this
        // subscription; its read time says so, and it is refused.
        paymentTipLifetime.invalidate(at: ProcessInfo.processInfo.systemUptime)
        progressObservationCancellable = manager.spvProgressObservations
            .receive(on: RunLoop.main)
            .sink { [weak self] observation in
                MainActor.assumeIsolated {
                    self?.applyPaymentTip(observation)
                }
            }
        peersCancellable = manager.$spvPeers
            .receive(on: RunLoop.main)
            .sink { [weak self] peers in
                MainActor.assumeIsolated {
                    self?.connectedPeers = peers
                    if peers.isEmpty { self?.liveSyncedTipHeight = nil }
                }
            }
        // Leaving the active state clears the tip, and becoming active again
        // is the cutoff, so a read begun while inactive (an interruption, or
        // the moments between entering the foreground and activation) never
        // stamps a payment.
        backgroundCancellable = NotificationCenter.default
            .publisher(for: UIApplication.willResignActiveNotification)
            .merge(with: NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification))
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.paymentTipLifetime.invalidate(at: ProcessInfo.processInfo.systemUptime)
                    self?.liveSyncedTipHeight = nil
                }
            }

        // Refresh the published balance whenever Rust's persister commits a
        // SwiftData batch (a detected/instant-locked tx writes PersistentTransaction
        // rows → NSManagedObjectContextDidSave). The progress-tick refresh above
        // stops firing once the chain is fully synced (steady state has no ticks),
        // so an incoming payment while synced would otherwise not update the balance
        // until the next foreground/restart. This is the same trigger the home tx
        // list already uses; throttled to coalesce the save storm during sync.
        balanceRefreshCancellable = NotificationCenter.default
            .publisher(for: .NSManagedObjectContextDidSave)
            .throttle(for: .seconds(1), scheduler: RunLoop.main, latest: true)
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.refreshBalanceBridge()
                    // The persister just committed: the recovery scan's rows
                    // may now be durable even though progress ticks stopped.
                    self?.acknowledgeCoinJoinRecoveryIfPersisted()
                }
            }
    }

    @MainActor
    private func applyProgress(_ p: PlatformSpvSyncProgress) {
        // Everything below runs on the main actor, once per progress tick
        // (~1Hz for as long as any sync phase advances), and reaches
        // synchronous FFI and a main-context SwiftData fetch. Nothing here has
        // ever been timed, so a uniform app-wide stutter during sync has no
        // way of being attributed. Measured here rather than assumed.
        // Monotonic: a wall-clock adjustment mid-tick would otherwise turn a
        // fast tick into a fabricated stall, or hide a real one.
        let tickStartedAt = DispatchTime.now()
        defer {
            let heldMs = Int(DispatchTime.now().uptimeNanoseconds - tickStartedAt.uptimeNanoseconds) / 1_000_000
            if heldMs >= 50 {
                Self.logger.warning(
                    "🛰️ SPVCOORD :: progress tick held the main thread \(heldMs, privacy: .public)ms")
            }
        }
        let mappedState = mapState(p.overallState)
        let translated = SPVSyncProgress(
            state: mappedState,
            percentage: p.overallPercentage,
            headers: p.headers.map(mapPhase),
            filterHeaders: p.filterHeaders.map(mapPhase),
            filters: p.filters.map(mapPhase),
            masternodes: p.masternodes.map { sub in
                MasternodesSubProgress(
                    state: mapState(sub.state),
                    currentHeight: sub.currentHeight,
                    targetHeight: sub.targetHeight,
                    diffsProcessed: 0)
            })

        // Best-effort tip / peer-height: the new SDK doesn't expose peer
        // counts or a discrete "best peer" height. Approximate from the
        // headers phase — current = our tip, target = best known.
        let headersCurrent = p.headers?.currentHeight ?? 0
        let headersTarget = p.headers?.targetHeight ?? 0

        // Assign all derived properties together so downstream
        // `combineLatest` consumers (`SyncingActivityMonitor`) see a
        // coherent snapshot.
        syncProgress = translated
        progress = p.overallPercentage
        state = mappedState
        tipHeight = headersCurrent
        bestPeerHeight = max(headersTarget, headersCurrent)
        if mappedState != .error {
            setLastError(nil, log: nil)
        }

        // Piggyback on the deduped 1Hz progress tick to refresh the live
        // balance into `SwiftDashSDKWalletState.shared` for downstream
        // consumers (BalanceModel, SendAmountModel, etc.).
        refreshBalanceBridge()

        // Once a wide recovery scan has fully synced, revert to the fast gap if
        // there's nothing (left) to recover. Runs after the balance refresh so
        // `coinJoinBalanceDuffs` reflects the completed scan.
        maybeCompleteCoinJoinRecovery(
            state: mappedState,
            progress: p.overallPercentage,
            scannedTip: p.filters?.currentHeight ?? headersCurrent)
    }

    /// Pull the latest core-wallet balance via FFI and republish through
    /// `SwiftDashSDKWalletState.shared.applyBalanceOnMainActor(_:)` so the home screen
    /// `BalanceModel` and friends keep working off the same `@Published`
    /// surface they always did. The legacy callback that used to feed this
    /// publisher was removed in the SDK refactor, so the bridge replaces it.
    @MainActor
    private func refreshBalanceBridge() {
        // Timed separately from the tick: this is the FFI half, and knowing
        // which half is expensive decides whether the fix is throttling the
        // tick or moving the read off the main actor.
        let startedAt = DispatchTime.now()
        defer {
            let ms = Int(DispatchTime.now().uptimeNanoseconds - startedAt.uptimeNanoseconds) / 1_000_000
            if ms >= 50 {
                Self.logger.warning(
                    "🛰️ SPVCOORD :: balance bridge held the main thread \(ms, privacy: .public)ms")
            }
        }
        guard let wallet = SwiftDashSDKHost.shared.wallet else {
            SwiftDashSDKWalletState.shared.clearBalance()
            return
        }
        do {
            let core = try wallet.coreWallet().balance()
            let mapped = WalletBalance(
                confirmed: core.confirmed,
                unconfirmed: core.unconfirmed,
                immature: core.immature,
                locked: core.locked)
            if SwiftDashSDKWalletState.shared.balance == nil {
                // First publish after each bind — not once per session:
                // `clearAllState()` restores `nil` on every network switch,
                // wallet switch and wipe, so one support capture can carry
                // several of these. Logged because a "my wallet shows 0"
                // report is answered by whether this line appeared and what it
                // carried.
                // The amount is `.private`: this line ships in release builds
                // and lands in diagnostic captures, where the aggregate balance
                // would be readable without unlocking the wallet. The event and
                // the SPV flag are what answer a "wallet shows 0" report.
                Self.logger.info(
                    "🛰️ SPVCOORD :: first balance published total=\(mapped.total, privacy: .private) spv=\(self.isRunning, privacy: .public)")
            }
            SwiftDashSDKWalletState.shared.applyBalanceOnMainActor(mapped)
        } catch {
            Self.logger.warning(
                "🛰️ SPVCOORD :: balance bridge fetch failed: \(error)")
        }
    }

    /// Sets `liveSyncedTipHeight` from one native progress read. Every read is
    /// delivered, changed or not, with the uptime taken just before it, so a
    /// read begun before the app last left or regained the active state is
    /// refused however late it arrives.
    @MainActor
    private func applyPaymentTip(_ observation: PlatformSpvProgressObservation) {
        let p = observation.progress
        let tip = paymentTipLifetime.tip(
            Self.liveSyncedTip(
                state: mapState(p.overallState), progress: p.overallPercentage,
                hasConnectedPeer: !connectedPeers.isEmpty,
                headersCurrent: p.headers?.currentHeight ?? 0, headersTarget: p.headers?.targetHeight ?? 0),
            readStartedAt: observation.readStartedAtSystemUptime,
            isActive: UIApplication.shared.applicationState == .active)
        if tip != liveSyncedTipHeight { liveSyncedTipHeight = tip }
    }

    /// The header tip from a tick that finds the client caught up, with a
    /// peer connected and no taller header known; nil from any other tick.
    /// An earlier tip is not carried over: a payment started while the client
    /// is behind would be stamped with a height from before it.
    nonisolated static func liveSyncedTip(
        state: SPVSyncState,
        progress: Double,
        hasConnectedPeer: Bool,
        headersCurrent: UInt32,
        headersTarget: UInt32
    ) -> UInt32? {
        guard state.isCaughtUp(progress: progress), hasConnectedPeer,
              headersCurrent > 0, headersCurrent >= headersTarget
        else { return nil }
        return headersCurrent
    }

    private func resetPublishedState() {
        progress = 0.0
        state = .idle
        tipHeight = 0
        bestPeerHeight = 0
        liveSyncedTipHeight = nil
        syncProgress = .default()
        connectedPeers = []
    }

    // MARK: - Mapping

    private func mapState(_ state: PlatformSpvSyncState) -> SPVSyncState {
        switch state {
        case .waitForEvents: return .waitForEvents
        case .waitingForConnections: return .waitingForConnections
        case .syncing: return .syncing
        case .synced: return .synced
        case .error: return .error
        }
    }

    private func mapPhase(_ sub: PlatformSpvSubProgress) -> PhaseSubProgress {
        PhaseSubProgress(
            state: mapState(sub.state),
            percentage: sub.percentage,
            currentHeight: sub.currentHeight,
            targetHeight: sub.targetHeight)
    }

    // MARK: - Filesystem

    /// `documents/SPV/<scope>/`. Scoped by `persistenceScope` rather than the
    /// network name so two devnets keep separate headers and filters — see
    /// the `Network.persistenceScope` doc.
    private func makeSPVDataDirectory(for network: Network) throws -> URL {
        let dir = try WalletLocalStoreRoots.inDocuments().spv
            .appendingPathComponent(network.persistenceScope, isDirectory: true)
        try FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: true)
        return dir
    }

    // MARK: - Errors

    enum StartError: LocalizedError {
        case dataDirectory(Error)
        case spvClient(Error)
        case stopSpv(Error)
        case walletImport(Error)
        case walletIdMismatch
        case runtimeNotRunning
        case devnetNotConfigured
        case devnetPeerDiscoveryFailed(quorumURL: String)
        case superseded
        case networkSwitchPending

        var errorDescription: String? {
            switch self {
            case .dataDirectory(let error):
                return String(localized: "Failed to create SPV data directory: \(error.localizedDescription)",
                    comment: "Core sync (SPV) error, shown when blockchain sync cannot start: the folder for the sync data could not be created. %@ = the system's error text.")
            case .spvClient(let error):
                return String(localized: "Failed to start SPV client: \(error.localizedDescription)",
                    comment: "Core sync (SPV) error: the light blockchain sync client (SPV) failed to start. %@ = the system's error text.")
            case .stopSpv(let error):
                return String(localized: "Failed to stop SPV client: \(error.localizedDescription)",
                    comment: "Core sync (SPV) error: the sync client (SPV, the light blockchain sync) failed to stop. %@ = the system's error text.")
            case .walletImport(let error):
                return String(localized: "Failed to import wallet: \(error.localizedDescription)",
                    comment: "Core sync (SPV) error, shown when blockchain sync cannot start: the wallet could not be loaded into the sync client. %@ = the system's error text.")
            case .walletIdMismatch:
                return String(localized: "Imported wallet ID mismatch", comment: "Core sync (SPV) error: the wallet loaded into the sync client has a different ID than expected.")
            case .runtimeNotRunning:
                return String(localized: "Core SPV cannot restart because the wallet runtime is not running",
                    comment: "Core sync (SPV) error: blockchain sync cannot be restarted because the wallet itself is not running.")
            case .devnetNotConfigured:
                return String(localized: "Devnet is not configured. Set the Quorum URL and Devnet Name in Settings → Devnet Settings.",
                    comment: "Core sync error: the developer network (devnet) is not set up. Quorum URL, Devnet Name = field names; Settings → Devnet Settings = menu.")
            case .devnetPeerDiscoveryFailed(let quorumURL):
                return String(localized: "No devnet peers could be discovered from \(quorumURL)/masternodes. Check the Quorum URL and that the devnet is reachable.",
                    comment: "Core sync error: no devnet peers were found. %@ = the devnet Quorum URL the user entered (a web address). Quorum URL is a field name.")
            case .superseded:
                return String(localized: "The network changed while Core SPV was starting.",
                    comment: "Core sync (SPV) error: the selected network was changed while blockchain sync (SPV) was starting.")
            case .networkSwitchPending:
                return String(localized: "Core SPV was not restarted because a network switch is in progress.",
                    comment: "Core sync (SPV) error: blockchain sync (SPV) was not restarted because the app is switching to another network.")
            }
        }
    }

    private struct HostUnsupportedNetwork: LocalizedError {
        let network: Network
        var errorDescription: String? {
            String(localized: "Platform SDK does not support \(WalletEnvironment.displayName(of: network))",
                comment: "Wallet setup error when the wallet cannot start: the Platform SDK cannot work on this network. %@ = network name (e.g. Mainnet).")
        }
    }
}

// MARK: - Devnet peer discovery

extension SwiftDashSDKSPVCoordinator {
    /// Dedicated queue parking devnet masternode discovery.
    /// `SDK.discoverActiveMasternodes` waits on a semaphore for up to ~6 s; a
    /// plain GCD queue, never `Task.detached`, keeps that wait off the Swift
    /// cooperative pool — the same constraint `SwiftDashSDKHost.buildSDKOffMain`
    /// documents for SDK construction.
    private nonisolated static let devnetDiscoveryQueue = DispatchQueue(
        label: "org.dashfoundation.dash.devnet-discovery",
        qos: .userInitiated)

    /// The devnet's active masternodes from the quorum service, or nil when
    /// the fetch failed.
    nonisolated static func discoverDevnetMasternodes(
        quorumURL: String
    ) async -> [(spvPeer: String, dapiUrl: String)]? {
        await withCheckedContinuation { continuation in
            devnetDiscoveryQueue.async {
                continuation.resume(returning: SDK.discoverActiveMasternodes(quorumBase: quorumURL))
            }
        }
    }
}

// MARK: - Pending chain resync (birth-height repair)

/// One-shot "clear the SPV chain store and rescan at the next launch"
/// marker, armed by the SPV Status screen when a wallet's birth height is
/// lowered and applied by `SwiftDashSDKSPVCoordinator.performStart`.
///
/// Why a next-launch marker instead of acting immediately: the running Rust
/// wallet's birth height is fed once from `PersistentWallet` when wallets
/// load and has no update FFI, and dash-spv never re-anchors an existing
/// header store (`initialize_genesis_block` returns early when any headers
/// exist). A lowered birth height can therefore only take effect on a launch
/// whose SPV start finds an EMPTY store: the client then anchors at the
/// freshly restored birth height and the filter scan can reach the recovered
/// range. Applying the marker in the session that armed it would delete the
/// store and immediately re-anchor at the stale in-memory birth height,
/// consuming the marker without repairing anything — hence the session guard.
///
/// UserDefaults-backed, per network, one wallet at a time (the repair is a
/// single-wallet diagnostic; arming again overwrites). Follows the
/// `CoinJoinRecovery` pre-start maintenance-flag pattern; lives in this file
/// because `performStart` is its consumer and the SPV Status screen its only
/// producer.
enum SPVChainResyncMarker {

    private static let logger = AppLogger(category: "swift-sdk-migration.spv-chain-resync")

    /// Stable for the lifetime of this process. A marker armed by this
    /// process is only applied by a later one (see type doc).
    private static let sessionId = UUID().uuidString

    struct Pending: Equatable {
        let walletId: Data
        let fromHeight: UInt32
        let armedBySessionId: String

        var armedByThisSession: Bool { armedBySessionId == SPVChainResyncMarker.sessionId }
    }

    private static func key(for network: Network) -> String {
        // `persistenceScope` yields the same "mainnet"/"testnet" strings the
        // old two-way mapping produced, so existing markers keep their keys;
        // each configured devnet gets its own key, matching the per-devnet SPV
        // store the marker deletes.
        key(scope: network.persistenceScope)
    }

    private static func key(scope: String) -> String {
        "spvChainResync.v1.pending.\(scope)"
    }

    /// Arm the marker: `network`'s chain store is deleted before the first
    /// `startSpv` of a later app session, and `walletId`'s filter checkpoint
    /// is rewound to `fromHeight`. Overwrites any pending marker for the
    /// network.
    static func arm(walletId: Data, fromHeight: UInt32, network: Network, defaults: UserDefaults = .standard) {
        defaults.set(
            [
                "walletId": walletId.hexEncodedString(),
                "fromHeight": NSNumber(value: fromHeight),
                "sessionId": sessionId,
            ] as [String: Any],
            forKey: key(for: network))
        logger.info("🛰️ SPV-RESYNC :: armed for \(network.rawValue, privacy: .public) from height \(fromHeight, privacy: .public)")
    }

    /// Drop a pending marker for `walletId` (e.g. the birth height was
    /// raised again before the resync ran, superseding it). No-op when the
    /// pending marker belongs to a different wallet.
    static func disarm(walletId: Data, network: Network) {
        guard let p = pending(for: network), p.walletId == walletId else { return }
        clear(for: network)
        logger.info("🛰️ SPV-RESYNC :: disarmed for \(network.rawValue, privacy: .public)")
    }

    static func pending(for network: Network, defaults: UserDefaults = .standard) -> Pending? {
        guard let dict = defaults.dictionary(forKey: key(for: network)),
              let walletIdHex = dict["walletId"] as? String,
              let walletId = Data(hexString: walletIdHex),
              let fromHeight = (dict["fromHeight"] as? NSNumber)?.uint32Value,
              let armedBySessionId = dict["sessionId"] as? String else {
            return nil
        }
        return Pending(
            walletId: walletId,
            fromHeight: fromHeight,
            armedBySessionId: armedBySessionId)
    }

    static func clear(for network: Network, defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: key(for: network))
    }

    /// Consume `applied`, the marker a start applied, and only that one: a
    /// start suspends for the whole store open, during which the Sync Info
    /// screen can arm a new resync for the same network (overwriting the
    /// marker), and that request must reach the next launch. Returns whether
    /// the marker was cleared; a different pending marker is left in place.
    @discardableResult
    static func clear(applied: Pending, for network: Network, defaults: UserDefaults = .standard) -> Bool {
        guard let current = pending(for: network, defaults: defaults) else { return false }
        guard current == applied else {
            logger.info("🛰️ SPV-RESYNC :: a resync armed during the start stays pending for \(network.rawValue, privacy: .public)")
            return false
        }
        clear(for: network, defaults: defaults)
        return true
    }

    /// Clear every pending marker: the rows and chain data they reference are
    /// gone (wallet wipe or local-store reset), so a stale marker would only
    /// rewind the next fresh sync's checkpoint. Clears every startable
    /// network, mirroring `CoinJoinRecovery.resetRecoveryFlags`.
    static func clearAll() {
        clear(for: .mainnet)
        clear(for: .testnet)
        clear(for: .devnet)
        // Markers armed on devnets other than the one configured now.
        for scope in DevnetConfiguration.persistedDevnetScopes() {
            UserDefaults.standard.removeObject(forKey: key(scope: scope))
        }
    }

    /// Wallet wipe: same as `clearAll`, named for the wiper's call site.
    static func resetForWipe() {
        clearAll()
    }
}

/// Which progress reads may stamp a contact payment: only those the SDK
/// began after the last lifecycle cutoff (leaving or regaining the active
/// state, or subscribing to a manager), and only while the app is active.
/// The read time is the SDK's (`PlatformSpvProgressObservation`), not the
/// delivery time, so a read held up across a cutoff is still refused.
struct ContactPaymentTipLifetime {
    private var invalidatedAt: TimeInterval = 0

    mutating func invalidate(at uptime: TimeInterval) {
        invalidatedAt = max(invalidatedAt, uptime)
    }

    func tip(_ height: UInt32?, readStartedAt: TimeInterval, isActive: Bool) -> UInt32? {
        guard readStartedAt > invalidatedAt, isActive else { return nil }
        return height
    }
}
