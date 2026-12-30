//
//  SwiftDashSDKWalletRuntime.swift
//  DashWallet
//
//  Central owner of the SwiftDashSDK runtime lifecycle. Coordinates network
//  switching, host startup, wallet state clearing, and SPV coordinator
//  start/stop.
//
//  Lifecycle shape: every Obj-C / Swift entrypoint enqueues a single async
//  operation onto an internal task chain that serializes lifecycle work
//  end-to-end. Full runtime rebuilds use `refresh(trigger:)` /
//  `fullReset(lastError:forWipe:)`; Core-only controls use the same queue but
//  call only the SPV coordinator, preserving the host, wallet and BLAST —
//  no `DispatchGroup`, no `Thread.sleep`, no fire-and-forget Tasks
//  inside lifecycle work. Stop order is BLAST → SPV → wallet state →
//  host; start order is host (via SPV) → SPV → BLAST.
//

import Foundation
import SwiftDashSDK

/// Small, testable serial task chain used by the wallet runtime. Keeping the
/// queue independent from the singleton lets lifecycle ordering be regression
/// tested without constructing the SDK/FFI stack.
@MainActor
final class SerialAsyncLifecycleQueue {
    private var currentTask: Task<Void, Never>?

    @discardableResult
    func enqueue(_ operation: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        let previous = currentTask
        let task = Task { @MainActor in
            await previous?.value
            await operation()
        }
        currentTask = task
        return task
    }

    /// Value-returning variant: the operation is one link of the same serial
    /// chain (full barrier semantics — everything enqueued later waits for
    /// it), and its result or error is handed back to the caller through a
    /// continuation. The chain itself stays `Task<Void, Never>`.
    func enqueueAwaitable<T: Sendable>(
        _ operation: @escaping @MainActor () async throws -> T
    ) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            enqueue {
                do {
                    continuation.resume(returning: try await operation())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }
}

/// Which readiness each refresh trigger is allowed to elide a rebuild on.
///
/// Separated from the runtime so the routing can be exercised without a live
/// host, SPV client or BLAST — same shape as `PlatformSyncRearmPolicy`.
struct RuntimeRefreshPolicy {
    /// Whether `trigger` may skip the teardown-and-rebuild.
    ///
    /// `.startIfReady` and `.platformSyncRearm` elide on Core readiness alone:
    /// a launch/foreground kick, the sync strip's Retry and "Sync Now" must
    /// never tear down a running Core sync because Platform is down. The
    /// rebuild's `fullReset` stops SPV, clears the published balance and nils
    /// the host's `modelContainer`, which is what the home transaction list
    /// reads — so eliding on Core is what keeps an offline wallet legible.
    /// `refresh` starts Platform separately in the elided branch, so a degraded
    /// Platform still recovers.
    ///
    /// `.networkDidChange` requires full readiness because its callers run
    /// `prepareForNetworkSwitch()` first, detaching the SPV progress/balance
    /// subscriptions that only a rebuild re-attaches.
    ///
    /// A wallet change never elides: the registry was repointed to a different
    /// wallet on the same network, so a network-equality check would wrongly
    /// elide the rebind. A rows-changed rebuild never elides for the
    /// mirror-image reason — the SwiftData rows were edited behind a runtime
    /// that never stopped, so a runtime that looks ready is exactly the one
    /// still holding the pre-edit in-memory wallet.
    static func shouldSkipRebuild(
        trigger: SwiftDashSDKWalletRuntime.RefreshTrigger,
        isCoreReady: Bool,
        isFullyReady: Bool
    ) -> Bool {
        switch trigger {
        case .walletMaterialChanged, .walletDidChange, .walletRowsChanged:
            return false
        case .startIfReady, .platformSyncRearm:
            return isCoreReady
        case .networkDidChange:
            return isFullyReady
        }
    }

    /// Whether the Platform start behind `trigger` leaves the same-seed
    /// identity recovery running in the background instead of awaiting it.
    ///
    /// The recovery refreshes DPNS names over DAPI, and the refresh that awaits
    /// it is the one a network switch's verdict (and its blocking overlay)
    /// waits for. Only a network change runs it in the background:
    /// `WalletEnvironment.switchToNetwork` has already cleared the
    /// wallet-global DashPay username mirror, so nothing renders another
    /// identity's name while the recovery is still out. The other triggers
    /// await it — on a wallet switch its adopt step
    /// (`reconcileRecoveredIdentity`) repoints that mirror at the selected
    /// wallet before `switchWallet` announces the change.
    static func runsIdentityRecoveryInBackground(
        trigger: SwiftDashSDKWalletRuntime.RefreshTrigger
    ) -> Bool {
        switch trigger {
        case .networkDidChange:
            return true
        case .startIfReady, .walletMaterialChanged, .walletDidChange, .walletRowsChanged, .platformSyncRearm:
            return false
        }
    }
}

/// How the runtime decides that Core, and then the whole runtime, is ready for
/// a network. Separated from the singletons it reads so the composition itself
/// is testable — the terms below are the fix for a real defect, and a policy
/// that only ever sees pre-computed booleans cannot guard them.
struct RuntimeReadinessPolicy {
    /// Core is bound, running, and actually feeding the UI.
    ///
    /// `subscriptionsDetached` is a term because `prepareForNetworkSwitch()`
    /// cancels the progress/peer/balance publishers and clears wallet state
    /// while leaving Core's running flag set. Without it, a refresh queued
    /// between that preparation and the switch's own rebuild elides the
    /// rebuild, the `.networkDidChange` behind it then sees full readiness and
    /// elides too, and the runtime is stranded with no subscriptions and a
    /// cleared balance that no later refresh repairs.
    static func isCoreReady(
        boundNetwork: Network?,
        target: Network,
        hasBoundWallet: Bool,
        isSPVRunning: Bool,
        subscriptionsDetached: Bool
    ) -> Bool {
        boundNetwork == target
            && hasBoundWallet
            && isSPVRunning
            && !subscriptionsDetached
    }

    /// Core ready AND Platform/BLAST running on that same network.
    static func isFullyReady(
        isCoreReady: Bool,
        isBlastRunning: Bool,
        blastNetwork: Network?,
        target: Network
    ) -> Bool {
        isCoreReady && isBlastRunning && blastNetwork == target
    }
}

// MARK: - Lifecycle collaborators

/// The rebuild and teardown steps the queued lifecycle operations compose:
/// one trigger's whole runtime bring-up, the full stop, and the reads that
/// route around them. Production is the runtime itself; the lifecycle tests
/// substitute a recorder so the serial queue, the automatic-preparation
/// admission and the local-store reset ordering run without an SDK, SPV
/// client or BLAST.
@MainActor
protocol WalletRuntimeLifecycleSteps: AnyObject {
    @discardableResult
    func refresh(
        trigger: SwiftDashSDKWalletRuntime.RefreshTrigger,
        runtimeAlreadyStopped: Bool
    ) async -> WalletPreparationFailure?
    func fullReset(lastError: Error?, forWipe: Bool, preservingShieldedRecovery: Bool) async
    func dropLocalStoreDerivedState()
    func clearLocalStoreMaintenanceFlags()
    func selectSolePersistedNetworkIfNeeded(currentNetwork: Network) -> Bool
    func publishActiveWalletDidChange(reason: String)
    func resolveCurrentNetwork() -> Result<Network, SwiftDashSDKWalletRuntime.RuntimeError>
    func isCoreRuntimeReady(for network: Network) -> Bool
}

/// The host's model-container admission a local-store reset takes before
/// the teardown and releases on every exit. Production is `SwiftDashSDKHost`.
@MainActor
protocol WalletLocalStoreResetAdmitting: AnyObject {
    func validateLocalStoreReset() async throws
    func suspendModelContainerOpens() async
    func waitForLocalStoreRelease() async throws
    func resumeModelContainerOpens()
}

extension SwiftDashSDKHost: WalletLocalStoreResetAdmitting {}

/// A balance mirror silenced the moment a network change is observed, ahead
/// of the refresh queued for it. Production is the Core SPV and Platform
/// coordinators.
@MainActor
protocol NetworkSwitchPreparing: AnyObject {
    func prepareForNetworkSwitch()
}

extension SwiftDashSDKSPVCoordinator: NetworkSwitchPreparing {}
extension PlatformAddressSyncCoordinator: NetworkSwitchPreparing {}

extension SwiftDashSDKWalletRuntime {
    /// What a substitute runtime drives instead of the process singletons:
    /// the rebuild steps, the lifecycle phase, the host's reset admission and
    /// the two balance mirrors. Only the lifecycle tests build one; `shared`
    /// drives its own rebuild (`refresh`, `fullReset`, …), which no other
    /// runtime can reach, over `WalletLifecycleTransitionState.shared`,
    /// `SwiftDashSDKHost.shared` and the coordinators.
    struct Collaborators {
        var steps: any WalletRuntimeLifecycleSteps
        var lifecycleState: WalletLifecycleTransitionState
        var host: any WalletLocalStoreResetAdmitting
        var coreMirror: any NetworkSwitchPreparing
        var platformMirror: any NetworkSwitchPreparing
    }
}

@objc(DWSwiftDashSDKWalletRuntime)
@MainActor
final class SwiftDashSDKWalletRuntime: NSObject {
    private static let logger = AppLogger(category: "swift-sdk-migration.wallet-runtime")

    private static let seedMigratorDoneKey = "swiftSDKKeyMigration.v1.done"
    private static let seedMigratorDeferredKeys = [
        "swiftSDKKeyMigration.v1.deferredMultiWallet",
        "swiftSDKKeyMigration.v1.deferredUnknownChain",
        "swiftSDKKeyMigration.v1.deferredFailure",
    ]
    private static let seedMigratorWaitTimeout: TimeInterval = 30.0
    private static let seedMigratorPollInterval: TimeInterval = 0.1

    static let shared = SwiftDashSDKWalletRuntime()

    /// Counts the active-wallet changes this process published (`publishActiveWalletDidChange`): a wallet switch,
    /// a network switch, a removal, a store reset. Work that spans an await compares it, so a change and its
    /// reversal in between (A → B → A) still reads as a change.
    private(set) static var activeWalletGeneration: UInt64 = 0

    /// Serial gate at the Obj-C/Swift entrypoint boundary. Each entrypoint
    /// pushes its enqueue step through here so that two callers from
    /// different threads (e.g. a wipe and a wallet-material-changed
    /// notification arriving simultaneously) produce a strict FIFO order
    /// of Task creation, not just an order that happens to hold for
    /// MainActor-originated callers.
    private static let entryQueue = DispatchQueue(
        label: "org.dashfoundation.dash.swift-sdk-wallet-runtime.entry",
        qos: .userInitiated)

    private var observerToken: NSObjectProtocol?
    private let lifecycleQueue = SerialAsyncLifecycleQueue()
    /// Nil for `shared`: it drives the process singletons through `OwnSteps`.
    private let collaborators: Collaborators?

    /// The rebuild the queued operations compose. The runtime's own steps are
    /// private: only an operation on `lifecycleQueue` can run them, so a
    /// teardown can never interleave with a queued switch, wipe or reset.
    private lazy var ownSteps: any WalletRuntimeLifecycleSteps = OwnSteps(runtime: self)
    private var steps: any WalletRuntimeLifecycleSteps { collaborators?.steps ?? ownSteps }

    /// The phase the queued operations read and move.
    var lifecycleState: WalletLifecycleTransitionState { collaborators?.lifecycleState ?? .shared }
    private var host: any WalletLocalStoreResetAdmitting { collaborators?.host ?? SwiftDashSDKHost.shared }
    private var coreMirror: any NetworkSwitchPreparing { collaborators?.coreMirror ?? SwiftDashSDKSPVCoordinator.shared }
    private var platformMirror: any NetworkSwitchPreparing {
        collaborators?.platformMirror ?? PlatformAddressSyncCoordinator.shared
    }

    /// `shared`'s rebuild: forwards to the private step methods. Nested so
    /// it can reach them while nothing outside this type can.
    private final class OwnSteps: WalletRuntimeLifecycleSteps {
        private unowned let runtime: SwiftDashSDKWalletRuntime

        init(runtime: SwiftDashSDKWalletRuntime) {
            self.runtime = runtime
        }

        @discardableResult
        func refresh(trigger: RefreshTrigger, runtimeAlreadyStopped: Bool) async -> WalletPreparationFailure? {
            await runtime.refresh(trigger: trigger, runtimeAlreadyStopped: runtimeAlreadyStopped)
        }

        func fullReset(lastError: Error?, forWipe: Bool, preservingShieldedRecovery: Bool) async {
            await runtime.fullReset(
                lastError: lastError, forWipe: forWipe, preservingShieldedRecovery: preservingShieldedRecovery)
        }

        func dropLocalStoreDerivedState() { runtime.dropLocalStoreDerivedState() }

        func clearLocalStoreMaintenanceFlags() { runtime.clearLocalStoreMaintenanceFlags() }

        func selectSolePersistedNetworkIfNeeded(currentNetwork: Network) -> Bool {
            runtime.selectSolePersistedNetworkIfNeeded(currentNetwork: currentNetwork)
        }

        func publishActiveWalletDidChange(reason: String) { runtime.publishActiveWalletDidChange(reason: reason) }

        func resolveCurrentNetwork() -> Result<Network, RuntimeError> { runtime.resolveCurrentNetworkFromEnvironment() }

        func isCoreRuntimeReady(for network: Network) -> Bool { runtime.coreRuntimeIsReady(for: network) }
    }

    /// The network Core is bound to, set once Core SPV has started and BEFORE
    /// Platform/BLAST is asked to start. It means "Core is bound", not
    /// "everything is up" — read it through `isCoreRuntimeReady(for:)` or
    /// `isRuntimeReady(for:)`, never raw.
    private var currentNetwork: Network?

    /// How many times Core opened a wallet in this process, the silent
    /// `.startIfReady` opening included. An active-wallet change published
    /// right after an opening carries its number (`coreOpeningKey`).
    private(set) var coreOpenings = 0
    static let coreOpeningKey = "coreOpening"

    /// Core has a wallet open (it is bound to a network); false from a reset
    /// until the next opening.
    var hasOpenCore: Bool { currentNetwork != nil }

    /// What the last Platform/BLAST start produced for the network Core is
    /// bound to. `.degraded` is the runtime's stable "Core running, Platform
    /// not running" state: refresh elision reads Core readiness only, so the
    /// runtime stays in it instead of rebuilding a healthy Core, and the retry
    /// paths call `startPlatform(for:)` again. Reset by `fullReset`.
    ///
    /// Carries no error text: the concrete BLAST failure lives in
    /// `PlatformAddressSyncCoordinator.lastError`, which is what the Sync Info
    /// screen and the switch-failure detail already read.
    private enum PlatformPhase: Equatable {
        case notStarted
        case running(Network)
        case degraded(Network)

        /// Compact form for the network-switch telemetry line.
        var logLabel: String {
            switch self {
            case .notStarted: return "not-started"
            case .running(let network): return "running(\(network.rawValue))"
            case .degraded(let network): return "degraded(\(network.rawValue))"
            }
        }
    }

    private var platformPhase: PlatformPhase = .notStarted

    private override init() {
        collaborators = nil
        super.init()
    }

    /// A runtime over substitute collaborators, for the lifecycle tests. It
    /// owns a queue of its own but never the real rebuild: `steps` is
    /// required, so a second runtime cannot drive `SwiftDashSDKHost.shared`.
    init(collaborators: Collaborators) {
        self.collaborators = collaborators
        super.init()
    }

    // MARK: - Obj-C / Swift entrypoints
    //
    // All public entrypoints are fire-and-forget at the caller boundary —
    // they push one ordered step through `entryQueue` which then enqueues
    // a single op onto the serial lifecycle task chain.

    @objc(startIfReady)
    nonisolated static func startIfReady() {
        dispatchOnPipeline { shared.enqueueRefresh(trigger: .startIfReady) }
    }

    /// Explicit recovery from a failed database open. Waits for teardown and
    /// retries the whole start on the same serial queue as switches and wipes.
    func retryWalletPreparation() async {
        await enqueueAwaitable {
            let state = self.lifecycleState
            guard case let .failedWalletOpen(shown) = state.phase else { return }
            if let failure = await self.steps.refresh(trigger: .startIfReady, runtimeAlreadyStopped: false) {
                // `prepareWallet` moves the phase the moment the open runs
                // (to the record it classified, or to idle). From a keys card
                // the retry follows the automatic kick's rule: a phase still
                // showing the old record means the open was never reached
                // (the wallet-presence gate refused, or a step before the
                // open failed — the same keychain failure, or no keychain
                // read at all), so the card stays; a phase at idle means the
                // open ran and classified nothing, and the fallback record
                // (`OtherError`, "keys are stored safely") is no card at all,
                // exactly as the kick would leave it. Only a record the open
                // classified replaces the card. A store card keeps today's
                // rule: any returned record replaces it.
                if shown.kind == .keychain {
                    let openNotReached = state.phase == .failedWalletOpen(shown) && state.preparationFailure == shown
                    if openNotReached || state.phase == .idle { return }
                }
                state.fail(.failedWalletOpen(failure))
            }
        }.value
    }

    /// The operation either lost admission, reopened successfully, or left a
    /// fresh failure card. Deletion errors throw and restore the original card.
    enum LocalStoreResetOutcome: Equatable {
        case skipped
        case reset
        case failed(WalletPreparationFailure)
    }

    /// Stop all store users, delete local stores in interruption-safe order,
    /// and rebuild from the keychain. The lifecycle reservation spans every
    /// suspension, including the reopen; PIN authorization belongs to the UI.
    func resetLocalStoresAndRetry(
        resetter: (any WalletLocalStoreResetting)? = nil
    ) async throws -> LocalStoreResetOutcome {
        try await lifecycleQueue.enqueueAwaitable {
            let state = self.lifecycleState
            let originalPhase = state.phase
            guard let failure = state.localStoreRecoveryFailure,
                  failure.canResetLocalData,
                  state.tryBegin(.resettingLocalStores) else {
                DWLogger.log("🧹 STORE-RESET skipped: phase=\(state.phase.logLabel)")
                return .skipped
            }
            let started = CFAbsoluteTimeGetCurrent()
            DWLogger.log("🧹 STORE-RESET begin codes=\(failure.codes.joined(separator: ","))")
            let host = self.host
            let steps = self.steps
            // Every exit releases admission; until then no off-queue caller
            // may open a container over a directory being removed.
            defer { host.resumeModelContainerOpens() }
            let report: WalletLocalStoreResetReport
            do {
                try await host.validateLocalStoreReset()
                await host.suspendModelContainerOpens()
                await steps.fullReset(lastError: nil, forWipe: false, preservingShieldedRecovery: false)
                steps.dropLocalStoreDerivedState()
                try await host.waitForLocalStoreRelease()
                let activeResetter: any WalletLocalStoreResetting =
                    try resetter ?? WalletLocalStoreResetter(roots: .inDocuments())
                report = try await activeResetter.resetAllScopes()
                // Only after every store is gone: a resync marker kept over a
                // deleted store merely rewinds a fresh checkpoint, while one
                // lost over a surviving store drops its repair. An interrupted
                // deletion is covered by the resetter's durable per-scope
                // rescan intent, honored by `CoinJoinRecovery` until that
                // scope's wide scan completes.
                steps.clearLocalStoreMaintenanceFlags()
            } catch {
                state.restoreAfterLocalStoreReset(phase: originalPhase, failure: failure)
                throw error
            }
            host.resumeModelContainerOpens()
            if case .success(let network) = steps.resolveCurrentNetwork() {
                _ = steps.selectSolePersistedNetworkIfNeeded(currentNetwork: network)
            }
            let restartFailure = await steps.refresh(trigger: .startIfReady, runtimeAlreadyStopped: true)
            if let restartFailure {
                state.fail(.failedWalletOpen(restartFailure))
            } else {
                state.finish()
            }
            steps.publishActiveWalletDidChange(reason: "local-stores-reset")
            let ms = Int((CFAbsoluteTimeGetCurrent() - started) * 1000)
            DWLogger.log("🧹 STORE-RESET done scopes=\(report.scopes.joined(separator: ",")) verdict=\(state.phase.logLabel) in \(ms)ms")
            return restartFailure.map(LocalStoreResetOutcome.failed) ?? .reset
        }
    }

    /// Drop every in-memory handle or memo derived from the store directories
    /// the reset is about to delete. Runs after `fullReset`, so no manager
    /// holds a store: a cached `ModelContainer` kept past this point would
    /// hand the next start the unlinked inode instead of the fresh file.
    private func dropLocalStoreDerivedState() {
        PlatformAddressSyncCoordinator.shared.dropRetainedModelContainer()
        // The identity rows live in the deleted store; the same call the
        // devnet chain change makes between teardown and rebuild.
        DWCurrentUserIdentityInfo.shared.resetForWalletRemoval()
#if DASHPAY
        // Same-seed identity recovery settles a (wallet, network) once per
        // process; the rebuilt store has no identity rows, so every persisted
        // wallet gets its attempt back — the treatment a phrase removed and
        // re-imported in one session gets.
        do {
            for walletId in try SwiftDashSDKHost.persistedWalletIds() {
                DWSameSeedIdentityRecoveryCoordinator.shared.forgetWallet(walletId: walletId)
            }
        } catch {
            DWLogger.log("🧹 STORE-RESET keychain id enumeration failed; identity recovery memo kept: \(WalletPreparationFailure(error: error).codes.joined(separator: ","))")
        }
#endif
    }

    /// The one-time CoinJoin wide-gap scan flags, every pending birth-height
    /// resync marker and every pending import rebuild describe the stores that
    /// are now gone. Runs only after a complete deletion.
    private func clearLocalStoreMaintenanceFlags() {
        CoinJoinRecovery.shared.resetRecoveryFlags()
        SPVChainResyncMarker.clearAll()
        SPVChainStoreRebuild.clearAll()
    }

    /// Connectivity-return recovery, used by `SyncingActivityMonitor` when the
    /// path flips back to online.
    ///
    /// Separate from `startIfReady()` because the lifecycle phase has to hold
    /// until the op actually runs, not merely when it is queued: this hops
    /// through `entryQueue` and then waits its turn on the serial lifecycle
    /// queue, and a network switch can begin AND fail in that window. Rebuilding
    /// then would heal the runtime with nothing calling `finish()`, leaving a
    /// blocking failure card over a working wallet. The phase is therefore
    /// re-read on the lifecycle queue, where an interactive transition either
    /// owns the runtime or does not.
    nonisolated static func startIfReadyWhenLifecycleIdle() {
        dispatchOnPipeline {
            shared.enqueue {
                // Idle, or a keys card: that card leaves automatic preparation
                // on (unless one of its flows holds the window), and
                // connectivity returning is one of the kicks meant to clear
                // it. Every interactive transition still owns the runtime.
                let state = shared.lifecycleState
                let admitted: Bool
                switch state.phase {
                case .idle: admitted = true
                case .failedWalletOpen: admitted = state.allowsAutomaticWalletPreparation
                default: admitted = false
                }
                guard admitted else {
                    state.recordDeferredAutomaticPreparation()
                    Self.logger.info(
                        "🧭 RUNTIME :: connectivity-return kick skipped — a lifecycle transition owns the runtime")
                    return
                }
                await shared.refresh(trigger: .startIfReady)
            }
        }
    }

    @objc(stop)
    nonisolated static func stop() {
        dispatchOnPipeline { shared.enqueueFullReset(lastError: nil, forWipe: false) }
    }

    /// Apply a devnet configuration change as one lifecycle operation.
    ///
    /// A start reads the devnet values at several points — SDK construction
    /// (quorum URL), the Platform/SPV/shielded store directories
    /// (`Network.persistenceScope`, from the devnet name) and SPV peer
    /// discovery — with suspensions in between. Writing them from Devnet
    /// Settings while a start was suspended let one start mix two devnets'
    /// values. Here `apply` runs on the serial lifecycle queue, after every op
    /// already queued has finished; when `restartIfRunningOnDevnet` is set and
    /// the wallet runs on devnet, it runs between a full teardown and the
    /// rebuild, so each start sees one configuration. Returns once the whole
    /// operation, rebuild included, has run.
    @MainActor
    static func applyDevnetConfiguration(
        restartIfRunningOnDevnet: Bool,
        _ apply: @escaping @MainActor () -> Void
    ) async {
        await shared.enqueueAwaitable {
            let restart = restartIfRunningOnDevnet && WalletEnvironment.isDevnet
            if restart {
                await shared.fullReset(lastError: nil, forWipe: false)
                // A changed chain is a wallet-context transition, not a
                // restart of the same one. The identity mirror is keyed by
                // `Network`, which is `.devnet` for every devnet, so its
                // cached snapshot cannot tell A from B: after registering a
                // username on A, a fresh B — where that identity does not
                // exist — would keep presenting A's identity, username and
                // registration state. Cleared between the teardown and the
                // rebuild, so nothing reads A's snapshot while B binds.
                DWCurrentUserIdentityInfo.shared.resetForWalletRemoval()
            }
            apply()
            if restart {
                await shared.refresh(trigger: .startIfReady)
                // Published once the destination wallet is bound (or the start
                // failed and none is). `refresh` publishes only for the
                // material/network/rows triggers, and a devnet→devnet restart
                // is none of them — without this, consumers that cache per
                // active wallet (contacts, home, the identity banner) keep the
                // snapshot they loaded on A.
                shared.publishActiveWalletDidChange(reason: "devnet-chain-changed")
            }
        }.value
    }

    /// Stop only Core SPV. The host, wallet, published balance and Platform
    /// sync services stay alive so a later Core restart does not rebuild the
    /// shared SDK runtime.
    @objc(stopCoreSPV)
    nonisolated static func stopCoreSPV() {
        dispatchOnPipeline { shared.enqueueStopCoreSPV() }
    }

    /// Redial Core SPV peers on the existing PlatformWalletManager. This is
    /// deliberately separate from `startIfReady`, whose job is a complete
    /// runtime refresh after network/wallet material changes.
    @objc(restartCoreSPV)
    nonisolated static func restartCoreSPV() {
        dispatchOnPipeline { shared.enqueueRestartCoreSPV() }
    }

    @objc(startObservingNetworkChanges)
    nonisolated static func startObservingNetworkChanges() {
        dispatchOnPipeline { shared.installNetworkObserver() }
    }

    @objc(handleWalletMaterialChanged)
    nonisolated static func handleWalletMaterialChanged() {
        // The app-level wallet gate caches which networks the stored phrases
        // belong to (deriving that is expensive); material changing is exactly
        // when the answer can change.
        WalletEnvironment.invalidateWalletMaterialCache()
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .swiftDashSDKWalletMaterialDidChange, object: nil)
        }
        dispatchOnPipeline {
            PlatformAddressSyncCoordinator.shared.invalidateBalancesIfSelectionChanged()
            shared.enqueueRefresh(trigger: .walletMaterialChanged)
        }
    }

    /// Tear down the runtime after a completed wipe and report when that
    /// teardown has actually finished: `completion` fires (on the MainActor)
    /// only after the enqueued `fullReset(forWipe: true)` — BLAST stop, SPV
    /// stop, cleared wallet state, and the host's native shutdown — has
    /// returned. The wiper blocks its serial queue on this completion, so
    /// `waitForPendingWipe`'s barrier means "data wiped AND runtime torn
    /// down", not "teardown merely scheduled".
    nonisolated static func handleWalletWiped(completion: @escaping @Sendable () -> Void) {
        dispatchOnPipeline {
            shared.enqueue {
                await shared.fullReset(lastError: nil, forWipe: true)
                completion()
            }
        }
    }

    /// Rebuild the shared runtime through the same serialized lifecycle used
    /// at launch and after wallet recovery, then return only when Platform
    /// sync is bound again (or the start has failed). Sync Info uses this to
    /// turn "Sync Now" into a real in-session recovery action after Stop or a
    /// recover-time binding race; `BackgroundRefreshCoordinator` reuses it as
    /// the awaitable bring-up of its bounded background sync.
    func rearmPlatformSync(if shouldStart: @escaping @MainActor () -> Bool = { true }) async {
        let task = enqueueAwaitable { [weak self] in
            // A queued recovery must not undo a later Stop or wallet wipe.
            guard shouldStart() else { return }
            await self?.steps.refresh(trigger: .platformSyncRearm, runtimeAlreadyStopped: false)
        }
        await task.value
    }

    /// Awaitable counterpart of `stop()`: the same full teardown
    /// (`fullReset` — BLAST → SPV → wallet state → host) as one link of the
    /// serial lifecycle chain, returning only after the host's native
    /// shutdown has completed and logged its shutdown metrics.
    /// `BackgroundRefreshCoordinator` uses this after a background-launch
    /// sync so persistence is flushed before the task reports completion and
    /// the process suspends.
    func stopAndAwaitTeardown() async {
        let task = enqueueAwaitable { [weak self] in
            await self?.fullReset(lastError: nil, forWipe: false)
        }
        await task.value
    }

    /// Rebuild the shared runtime after the SwiftData rows it loaded from were
    /// edited underneath it, and return once that rebuild has settled (started,
    /// or failed back to a stopped runtime).
    ///
    /// Runs the same serialized stop → load → start the lifecycle queue drives
    /// for a network or wallet switch: on load the Rust wallet rehydrates its
    /// tx set, UTXOs and `spent_outpoints` from the rows as they now are, and
    /// dash-spv's mempool tracker restarts without the deleted transactions.
    ///
    /// `.walletRowsChanged` is never elided by `shouldSkipRefresh`: a runtime
    /// that still looks ready is precisely the one holding the pre-edit state
    /// this call exists to discard.
    func reloadAfterWalletRowsChanged() async {
        await awaitRefresh(trigger: .walletRowsChanged)
    }

    /// Restart Core SPV to dial a fresh peer set ("sync too slow? change
    /// peers"). Shares the exact Core-only restart operation with the
    /// diagnostics screen.
    /// Peer selection is seed-random — a redial of a previous peer is
    /// possible (no exclude-list in the SDK yet).
    @objc(rotatePeers)
    nonisolated static func rotatePeers() {
        restartCoreSPV()
    }

    // MARK: - Runtime network switching

    /// Interactive network switch: the single owner of the runtime rebuild.
    ///
    /// Strict sequence — `stop old runtime → await native teardown off-main →
    /// start new runtime → ready` — driven by exactly ONE `refresh` on the
    /// serial lifecycle chain. The `DWCurrentNetworkDidChange` post carries a
    /// `.managedSwitch` source so the runtime observer skips its own
    /// lifecycle reaction (UI listeners like DWRootModel behave as always);
    /// external key writers keep the observer-driven path.
    ///
    /// A no-op requires an actually-ready runtime (`isRuntimeReady`), not
    /// just a matching persisted key — a matching key over a dead runtime
    /// runs the full rebuild (self-heal).
    ///
    /// MUST NOT be called from within a lifecycle operation on
    /// `lifecycleQueue` (`refresh`/`fullReset` bodies): it awaits its own
    /// enqueued op, so a call from inside the chain would self-await and
    /// deadlock the queue. UI entry points and coordinators outside the
    /// chain are the intended callers.
    @MainActor
    func switchNetwork(to kind: WalletEnvironment.NetworkKind) async throws {
        // Devnet needs its coordinates before anything is torn down: failing
        // here leaves the current runtime untouched with a message the
        // Settings UI can show, instead of driving the overlay into a failed
        // switch for a start that could never succeed. (The SPV coordinator
        // re-checks this at start time for the config-cleared-while-on-devnet
        // case.)
        if kind == .devnet, !DevnetConfiguration.isConfigured {
            throw SwitchError.devnetNotConfigured
        }
        let targetNetwork: Network = sdkNetwork(for: kind)
        // No-op check stays BEFORE the admission gate (read-only, never
        // consumes the gate); the gate itself rejects when ANY interactive
        // lifecycle operation — network switch, wallet switch, or removal —
        // is in flight, replacing the old network-only `.switching` guard.
        if WalletEnvironment.networkKind == kind, isRuntimeReady(for: targetNetwork) {
            // A failure card toward this very target is now obsolete: the
            // runtime is bound and running on the network the user asked for,
            // so the switch they retried has effectively completed. Without
            // this, Retry reaches the no-op, returns without touching the
            // transition state, and the blocking card can never be dismissed —
            // whatever healed the runtime in the meantime.
            if case .failedNetworkSwitch(_, let failedTarget, _) =
                self.lifecycleState.phase, failedTarget == kind {
                Self.logger.info("🧭 RUNTIME :: switchNetwork — runtime already ready on the failed target; finishing the transition")
                self.lifecycleState.finish()
                return
            }
            Self.logger.info("🧭 RUNTIME :: switchNetwork — already on \(String(describing: kind), privacy: .public) with a ready runtime; no-op")
            return
        }

        // A Retry / Switch Back begins from the failure card, where the
        // persisted key already points at the FAILED target — carry the
        // network that was really active when the saga began, so the card
        // keeps offering a way back across repeated failed attempts.
        let from: WalletEnvironment.NetworkKind
        if case let .failedNetworkSwitch(savedFrom, _, _) = self.lifecycleState.phase {
            from = savedFrom
        } else {
            from = WalletEnvironment.networkKind
        }
        guard self.lifecycleState.tryBegin(.switchingNetwork(from: from, to: kind)) else {
            throw SwitchError.switchInProgress
        }
        // Record which wallet devnet is being entered FROM before the network
        // key moves. The transition phase carries the same fact, but only in
        // memory: this switch persists the selection and then awaits peer
        // discovery and a full runtime start, and a termination inside that
        // window would otherwise relaunch on devnet with no source wallet.
        // See `WalletEnvironment.devnetProvisioningSourceWalletId`.
        if kind == .devnet, from != .devnet {
            WalletEnvironment.devnetProvisioningSourceWalletId =
                WalletEnvironment.activeWalletId(for: from)
        }
        let transitionID = String(UUID().uuidString.prefix(8))
        let started = CFAbsoluteTimeGetCurrent()
        // Thread stamp deliberately absent: this method is MainActor-bound
        // (always main); the off-main proof for the blocking teardown is the
        // shutdown metrics' `ranOffMainThread` in the HOST shutdown line.
        DWLogger.log("🔀 NETSWITCH [\(transitionID)] start \(from) → \(kind)")

        // Owned here for managed switches (the observer skips them): silence
        // and zero the published balance mirrors before anything else renders
        // the old network's funds as the new one's.
        SwiftDashSDKSPVCoordinator.shared.prepareForNetworkSwitch()
        PlatformAddressSyncCoordinator.shared.prepareForNetworkSwitch()

        // Skip the key write when it already matches (a dead runtime on the
        // right network heals via the refresh alone); `switchToNetwork`
        // would early-return without posting in that case anyway.
        if WalletEnvironment.networkKind != kind {
            WalletEnvironment.switchToNetwork(kind, source: .managedSwitch(transitionID: transitionID))
        }

        await enqueueAwaitable { [weak self] in
            await self?.refresh(trigger: .networkDidChange)
        }.value

        let ms = Int((CFAbsoluteTimeGetCurrent() - started) * 1000)
        // The switch's verdict is Core: the destination host, wallet, balance
        // and transaction list are what the user switched for. A Platform
        // outage must not raise a blocking, Retry-only failure card over a
        // runtime that works — a degraded Platform is reported by the Sync Info
        // screen (`PlatformAddressSyncCoordinator.lastError`), not here. The
        // no-op check above stays on full readiness, so an explicit tap on the
        // already-selected network still self-heals through a full rebuild.
        if isCoreRuntimeReady(for: targetNetwork) {
            self.lifecycleState.finish()
            DWLogger.log("🔀 NETSWITCH [\(transitionID)] ready in \(ms)ms platform=\(platformPhase.logLabel)")
        } else {
            let spv = SwiftDashSDKSPVCoordinator.shared
            let platform = PlatformAddressSyncCoordinator.shared
            let detail = spv.lastError ?? platform.lastError
            // `detail` is shown, so it is localized; the exported log gets the English reason.
            let logReason = spv.lastError != nil ? spv.lastErrorLogReason : platform.lastErrorLogReason
            self.lifecycleState.fail(.failedNetworkSwitch(from: from, target: kind, message: detail))
            Self.logger.error("🔀 NETSWITCH [\(transitionID, privacy: .public)] FAILED after \(ms)ms: \(logReason ?? "runtime did not become ready", privacy: .public)")
            throw SwitchError.startFailed(detail, logReason: logReason)
        }
    }

    // MARK: - Runtime wallet switching

    /// Switch the active wallet (same network) to `walletId` at runtime.
    ///
    /// Reuses the exact stop → clear → load → start sequence a network switch
    /// runs (`refresh`), the only difference being that the network is
    /// unchanged and the active-wallet registry is repointed first: after
    /// `WalletEnvironment.setActiveWalletId`, the host's Phase-0
    /// `resolveActiveWallet` binds `walletId` when it rebuilds. On success the
    /// new wallet is bound and its balance seeded, and
    /// `activeWalletDidChangeNotification` has been posted.
    ///
    /// Validation runs synchronously on the main actor before any teardown:
    /// the target must be a persisted wallet on the current network (its
    /// mnemonic present in `WalletStorage`), or the call throws without
    /// touching the running runtime. Switching to the already-active wallet is
    /// a success no-op.
    @MainActor
    func switchWallet(to walletId: Data) async throws {
        let network = try validateSwitchTarget(walletId)

        let kind = registryNetworkKind(for: network)
        if WalletEnvironment.activeWalletId(for: kind) == walletId,
           SwiftDashSDKHost.shared.wallet?.walletId == walletId {
            Self.logger.info("🧭 RUNTIME :: switchWallet — target already active; no-op")
            return
        }

        PlatformAddressSyncCoordinator.shared.prepareForNetworkSwitch()
        WalletEnvironment.setActiveWalletId(walletId, for: kind)

        // Same stop/clear/load/start sequence as a network switch, enqueued on
        // the serial lifecycle chain so it can't interleave with a concurrent
        // refresh/wipe. `.walletDidChange` never elides the refresh.
        await enqueueAwaitable { [weak self] in
            await self?.refresh(trigger: .walletDidChange)
        }.value

        guard SwiftDashSDKHost.shared.wallet?.walletId == walletId else {
            throw SwitchError.bindFailed
        }

        publishActiveWalletDidChange(reason: "wallet-switch")
    }

    /// Additive wallet provisioning (`SwiftDashSDKHost.addWallet`) as ONE
    /// link of the serial lifecycle chain, so a queued `refresh`/`fullReset`
    /// can never interleave with the multi-network create. Like
    /// `switchNetwork(to:)`, this MUST NOT be called from within a lifecycle
    /// operation already running on the chain — it awaits its own enqueued
    /// op and would self-await-deadlock the queue. The add flow's post-add
    /// `switchWallet` is deliberately a SECOND, sequential chain op (the
    /// caller awaits this method first), never nested inside it.
    @MainActor
    func performAddWallet(mnemonic: String, isImported: Bool) async throws
        -> SwiftDashSDKHost.AddWalletResult {
        try await lifecycleQueue.enqueueAwaitable {
            try await SwiftDashSDKHost.shared.addWallet(
                mnemonic: mnemonic,
                isImported: isImported)
        }
    }

    /// Validate that `walletId` is a switchable target on the current network:
    /// the network must be SDK-supported and a mnemonic for `walletId` must be
    /// persisted in `WalletStorage` — the same keychain surface the host loads
    /// and recovers wallets from. Returns the resolved `Network` for the
    /// caller's registry write. Throws (leaving the runtime untouched) on an
    /// unsupported network or an unknown/missing walletId.
    @MainActor
    private func validateSwitchTarget(_ walletId: Data) throws -> Network {
        let network: Network
        switch resolveCurrentNetwork() {
        case .failure:
            throw SwitchError.unsupportedNetwork
        case .success(let resolved):
            network = resolved
        }

        let persistedIds = SwiftDashSDKHost.persistedMnemonics().map { $0.walletId }
        guard persistedIds.contains(walletId) else {
            throw SwitchError.unknownWallet
        }
        return network
    }

    /// `WalletEnvironment.NetworkKind` for the SDK `Network`. Every network
    /// the runtime can run (mainnet/testnet/devnet) has a registry key;
    /// `.regtest` never reaches a persisted wallet (the host rejects it), so
    /// the `default` maps to `.testnet` defensively to keep the return
    /// non-optional.
    private func registryNetworkKind(for network: Network) -> WalletEnvironment.NetworkKind {
        WalletEnvironment.networkKind(for: network)
    }

    /// The SDK `Network` for an app `NetworkKind` — the inverse of
    /// `registryNetworkKind(for:)`; total over the three selectable kinds.
    private func sdkNetwork(for kind: WalletEnvironment.NetworkKind) -> Network {
        switch kind {
        case .mainnet: return .mainnet
        case .testnet: return .testnet
        case .devnet: return .devnet
        }
    }

    /// Push one ordered step from any thread into the MainActor lifecycle.
    /// `entryQueue` serializes Task creation; the MainActor then processes
    /// the enqueue calls in the order their Tasks were created. The block
    /// itself only touches the lifecycle queue (synchronous), so no
    /// `await` boundaries open up inside it for reordering.
    nonisolated private static func dispatchOnPipeline(
        _ block: @escaping @Sendable @MainActor () -> Void
    ) {
        entryQueue.async {
            Task { @MainActor in block() }
        }
    }

    // MARK: - Serial lifecycle pipeline

    /// Append a lifecycle operation to the serial task chain. Every new op
    /// awaits the previous task before running, so two callers in quick
    /// succession (for example two peer-rotation requests) are processed
    /// strictly in order.
    func enqueue(_ op: @escaping @MainActor () async -> Void) {
        lifecycleQueue.enqueue(op)
    }

    /// Same serial-chain append as `enqueue`, but returns the appended task so
    /// an awaiting caller (`switchWallet`) can block until its own op — and
    /// every op enqueued before it — has completed. Preserves the FIFO
    /// ordering `enqueue` provides: the returned task awaits the previous
    /// lifecycle task before running.
    @discardableResult
    func enqueueAwaitable(_ op: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        lifecycleQueue.enqueue(op)
    }

    func enqueueRefresh(trigger: RefreshTrigger) {
        let state = lifecycleState
        enqueue { [weak self] in
            // Automatic kicks (including material-change notifications) must
            // leave Help and its unsent draft intact. Re-read on the serial
            // queue: opening may have failed since this kick was enqueued.
            guard state.allowsAutomaticWalletPreparation else {
                // A keys card under one of its own flows: replayed on release.
                state.recordDeferredAutomaticPreparation()
                return
            }
            await self?.steps.refresh(trigger: trigger, runtimeAlreadyStopped: false)
        }
    }

    /// Awaiting sibling of `enqueueRefresh`: appends the same single
    /// `refresh(trigger:)` op to the serial chain and returns only once it —
    /// and every op queued ahead of it — has finished. Callers that must
    /// observe the rebuilt runtime go through here.
    private func awaitRefresh(trigger: RefreshTrigger) async {
        await enqueueAwaitable { [weak self] in
            await self?.refresh(trigger: trigger)
        }.value
    }

    private func enqueueFullReset(lastError: Error?, forWipe: Bool) {
        enqueue { [weak self] in
            await self?.fullReset(lastError: lastError, forWipe: forWipe)
        }
    }

    private func enqueueStopCoreSPV() {
        enqueue {
            await SendInFlight.closeForRuntimeStop()
            defer { SendInFlight.reopenAfterRuntimeStop() }
            await SwiftDashSDKSPVCoordinator.shared.stopCoreAsync()
        }
    }

    private func enqueueRestartCoreSPV() {
        enqueue {
            await SendInFlight.closeForRuntimeStop()
            defer { SendInFlight.reopenAfterRuntimeStop() }
            do {
                try await SwiftDashSDKSPVCoordinator.shared.restartAsync()
            } catch {
                Self.logger.error("🧭 RUNTIME :: Core SPV restart failed: \(error)")
            }
        }
    }

    // MARK: - Core lifecycle

    @discardableResult
    private func refresh(trigger: RefreshTrigger, runtimeAlreadyStopped: Bool = false) async -> WalletPreparationFailure? {
        Self.logger.info("🧭 RUNTIME :: refreshing runtime for \(trigger.rawValue, privacy: .public)")

        guard await waitForSeedMigratorIfNeeded() else {
            await fullReset(lastError: RuntimeError.keyMigrationIncomplete, forWipe: false)
            return WalletPreparationFailure(error: RuntimeError.keyMigrationIncomplete)
        }

        // Taken in the same main-actor step that resolves the network, before
        // any await: a network switch prepared from here on overtakes this
        // refresh's Core start (see `NetworkSwitchPreparationGate`).
        let preparationsAtStart = SwiftDashSDKSPVCoordinator.shared.networkSwitchStartToken()
        switch resolveCurrentNetwork() {
        case .failure(let error):
            await fullReset(lastError: error, forWipe: false)
            return WalletPreparationFailure(error: error)
        case .success(let network):
            if shouldSkipRefresh(for: network, trigger: trigger) {
                Self.logger.info("🧭 RUNTIME :: refresh is already satisfied for \(network.rawValue, privacy: .public)")
                // Core is up, so the rebuild is elided — but Platform may be
                // down from a degraded start or a stop issued out of band.
                // Bring it up here so a launch/foreground kick, the sync
                // strip's Retry and "Sync Now" all recover Platform without
                // taking a working Core sync down with it.
                await startPlatformIfNotRunning(for: network)
                return nil
            }

            if !runtimeAlreadyStopped {
                await fullReset(lastError: nil, forWipe: false, preservingShieldedRecovery: true)
            }

            // The reset awaits the SPV stop and the host teardown. A network
            // switch prepared meanwhile queued its own refresh behind this
            // one, and the next start belongs to that refresh: `network` may
            // no longer be the selected network.
            if SwiftDashSDKSPVCoordinator.shared.isOvertakenByNetworkSwitch(since: preparationsAtStart) {
                Self.logger.info(
                    "🧭 RUNTIME :: network switch prepared during the reset; leaving the start of \(network.rawValue, privacy: .public) to its refresh")
                return nil
            }

            // A reinstall clears the selected-network UserDefaults key but
            // preserves SDK mnemonics. If every stored wallet belongs to the
            // other supported network, select that network instead of replaying
            // its seed through the current manager.
            if trigger == .walletMaterialChanged,
               selectSolePersistedNetworkIfNeeded(currentNetwork: network) {
                return nil
            }

            // Gate on SDK presence, not DashSync's hasAWallet (C6-A): the
            // runtime consumes the SDK wallet, and every SDK-wallet writer
            // re-triggers a refresh (the creator's and migrator's
            // handleWalletMaterialChanged) — and the migrator is awaited
            // above, so a legacy-upgrade launch has its mnemonic by this line.
            guard WalletEnvironment.hasSDKWallet else {
                PlatformAddressSyncCoordinator.shared.stopShieldedRecoveryMonitoring()
                Self.logger.info("🧭 RUNTIME :: no SDK wallet persisted; leaving runtime stopped for \(network.rawValue, privacy: .public)")
                return WalletPreparationFailure(error: RuntimeError.walletUnavailable)
            }

            // Core and Platform start in separate `do/catch` blocks on
            // purpose. A shared one made a Platform failure run `fullReset`,
            // which stops Core SPV, clears the published balance and nils the
            // host's `modelContainer` — the SwiftData handle the home
            // transaction list reads. Offline that turned a reachable Platform
            // outage into an empty wallet with no retry.
            do {
                // Devnet preflight BEFORE the SDK is built. `SDK.init` fetches
                // the same `/masternodes` endpoint and refuses to construct a
                // devnet SDK without it, so an unset or unreachable quorum URL
                // would otherwise fail inside `host.start` and surface as the
                // generic wallet-import error rather than the actionable
                // devnet one. The peers it discovers are handed to the SPV
                // start below instead of being fetched twice.
                try await SwiftDashSDKSPVCoordinator.shared.preflightDevnetStartIfNeeded(for: network)
                WalletLifecycleOverlayPresenter.shared.ensureActive()
                let (manager, wallet) = try await self.lifecycleState.prepareWallet {
                    try await SwiftDashSDKHost.shared.start(network: network)
                } failure: { SwiftDashSDKHost.preparationFailure(forStartError: $0) }
                PlatformAddressSyncCoordinator.shared.prepareLocalPlatformState(
                    manager: manager, walletId: wallet.walletId, network: network)
                await PlatformAddressSyncCoordinator.shared.prepareLocalShieldedState(
                    manager: manager, walletId: wallet.walletId, network: network)
                try await SwiftDashSDKSPVCoordinator.shared.startAsync(
                    for: network, preparationsAtStart: preparationsAtStart)
            } catch SwiftDashSDKSPVCoordinator.StartError.superseded
                where SwiftDashSDKSPVCoordinator.shared.wasOvertakenByNetworkSwitch(since: preparationsAtStart) {
                // A network switch prepared while the Core start awaited the
                // SDK. The switch's own refresh is queued behind this one and
                // begins with a reset that stops whatever this start brought
                // up; a reset here would stop it a second time and surface a
                // failure the switch immediately overwrites. Same quiet exit
                // as a switch prepared during the reset above. Only that
                // overtake takes it: a `superseded` from the devnet guards
                // (the network key moved with no preparation and no refresh
                // queued) falls through to the reset below, or the runtime
                // would stay half-built with nothing left to tear it down.
                Self.logger.info(
                    "🧭 RUNTIME :: network switch prepared during the Core start; leaving \(network.rawValue, privacy: .public) to its refresh")
                return nil
            } catch {
                Self.logger.error("🧭 RUNTIME :: Core start failed: \(error)")
                let failure = self.lifecycleState.preparationFailure ?? WalletPreparationFailure(error: error)
                // Only a record the open classified names a category:
                // the fallback for anything else (SPV start, devnet preflight)
                // bridges to OtherError codes and would mislabel the cause.
                if let classified = self.lifecycleState.preparationFailure {
                    DWLogger.log("RUNTIME Core start failed category=\(classified.kind.rawValue) codes=\(classified.codes.joined(separator: ","))")
                } else {
                    DWLogger.log("RUNTIME Core start failed outside the wallet open codes=\(failure.codes.joined(separator: ","))")
                }
                await fullReset(lastError: error, forWipe: false)
                return failure
            }

            // Core owns `currentNetwork`, and it is recorded before Platform is
            // asked to start: a Platform failure must leave a runtime that
            // still reports itself bound to `network` (`isCoreRuntimeReady`),
            // or every later `startIfReady` would rebuild a healthy Core.
            currentNetwork = network
            coreOpenings += 1
            PlatformAddressSyncCoordinator.shared.startShieldedRecoveryMonitoring()

            // Published before the Platform start for the same reason: every
            // consumer keys off the host's bound wallet and `modelContainer`,
            // both established by Core. The same walletId can exist on both
            // networks, but its SwiftData container and identity set are
            // network-scoped, so identity/banner consumers re-read destination
            // state instead of the cleared transition mirror.
            if trigger == .walletMaterialChanged {
                publishActiveWalletDidChange(reason: "wallet-started", afterCoreOpening: true)
            } else if trigger == .networkDidChange {
                publishActiveWalletDidChange(reason: "network-changed", afterCoreOpening: true)
            } else if trigger == .walletRowsChanged {
                // A rows-changed rebuild rebinds the wallet just like the two
                // above, and it can resolve a network key that an interactive
                // switch has ALREADY flipped while its own refresh is still
                // queued behind this one. That switch's refresh then finds the
                // destination runtime ready and elides, taking its
                // "network-changed" publish with it — so publish here too, or
                // consumers that listen only for this notification
                // (SwiftDashSDKContactsService) keep a pre-switch snapshot.
                publishActiveWalletDidChange(reason: "wallet-rows-changed", afterCoreOpening: true)
            }

            await startPlatform(
                for: network,
                identityRecoveryInBackground: RuntimeRefreshPolicy.runsIdentityRecoveryInBackground(trigger: trigger))
        }
        return nil
    }

    /// Start Platform/BLAST for `network` and record the verdict in
    /// `platformPhase`. A Platform failure is contained here: the host, Core
    /// SPV, the published balance and the SwiftData handles the home
    /// transaction list reads all stay up. See
    /// `RuntimeRefreshPolicy.runsIdentityRecoveryInBackground` for
    /// `identityRecoveryInBackground`.
    private func startPlatform(for network: Network, identityRecoveryInBackground: Bool = false) async {
        do {
            try await PlatformAddressSyncCoordinator.shared.startAsync(
                for: network,
                identityRecoveryInBackground: identityRecoveryInBackground)
            platformPhase = .running(network)
        } catch {
            platformPhase = .degraded(network)
            Self.logger.error(
                "🧭 RUNTIME :: Platform start failed; Core stays up: \(error)")
        }
    }

    /// Start Platform/BLAST unless it already runs on `network`. The retry
    /// entry point for a runtime sitting in `.degraded` and for a BLAST stopped
    /// out of band (the Sync Info screen) — neither may rebuild Core.
    private func startPlatformIfNotRunning(for network: Network) async {
        let blast = PlatformAddressSyncCoordinator.shared
        guard !(blast.isRunning && blast.runningNetwork == network) else { return }
        await startPlatform(for: network)
    }

    /// Deterministic teardown: BLAST → SPV → wallet state → host.
    /// Both BLAST and Core SPV consume `SwiftDashSDKHost.shared`; releasing
    /// the FFI handle while either tokio task is still running would be a
    /// use-after-free, so the host stop happens strictly after both
    /// coordinators have settled. The BLAST stop only starts the shielded
    /// sync stop, which drains a pass in flight off the main thread while SPV
    /// stops; it is awaited before the host stop.
    private func fullReset(
        lastError: Error?, forWipe: Bool, preservingShieldedRecovery: Bool = false
    ) async {
        // The first stop step already ends what a waiting send needs (SPV), so the send finishes
        // before any of them, and none starts until the reset is done.
        await SendInFlight.closeForRuntimeStop()
        defer { SendInFlight.reopenAfterRuntimeStop() }
        if forWipe {
            await PlatformAddressSyncCoordinator.stopForWipeAsync()
        } else {
            await PlatformAddressSyncCoordinator.shared.stopAsync(preservingRecovery: preservingShieldedRecovery)
        }
        await SwiftDashSDKSPVCoordinator.shared.stopAsync(lastError: lastError)
        await PlatformAddressSyncCoordinator.shared.awaitPendingShieldedStop()
        SwiftDashSDKWalletState.shared.clearAllState()
        // Blocking native teardown runs off-main inside stopAsync; this only
        // suspends. The shutdown metrics are logged by the host (DWLogger)
        // so switch telemetry survives into diagnostic exports.
        await SwiftDashSDKHost.shared.stopAsync()
        currentNetwork = nil
        platformPhase = .notStarted
#if DASHPAY
        // A readiness verdict belongs to the start that produced it. The
        // coordinator's settled contexts stay: they are per process.
        DWSameSeedIdentityRecoveryCoordinator.shared.clearStartupVerdicts()
#endif
        if forWipe {
            DWCurrentUserIdentityInfo.shared.resetForWalletRemoval()
            publishActiveWalletDidChange(reason: "wallet-removed")
        }
    }

    // MARK: - Helpers

    /// `afterCoreOpening`: published right after Core opened the wallet; the
    /// notification carries that opening's number.
    private func publishActiveWalletDidChange(reason: String, afterCoreOpening: Bool = false) {
        Self.activeWalletGeneration &+= 1
        let walletId = SwiftDashSDKHost.shared.wallet?.walletId.hexEncodedString() ?? "none"
        NotificationCenter.default.post(
            name: SwiftDashSDKWalletState.activeWalletDidChangeNotification,
            object: nil,
            userInfo: afterCoreOpening ? [Self.coreOpeningKey: coreOpenings] : nil)
        Self.logger.info(
            "🧭 RUNTIME :: active-wallet change reason=\(reason, privacy: .public) wallet=\(walletId.prefix(8), privacy: .public)")
    }

    private func selectSolePersistedNetworkIfNeeded(currentNetwork: Network) -> Bool {
        guard let storedNetworks = try? SwiftDashSDKHost.persistedSDKWalletNetworks(),
              !storedNetworks.contains(currentNetwork),
              storedNetworks.count == 1,
              let storedNetwork = storedNetworks.first else {
            return false
        }

        let kind = registryNetworkKind(for: storedNetwork)
        Self.logger.info(
            "🧭 RUNTIME :: selecting sole persisted wallet network \(storedNetwork.networkName, privacy: .public)")
        return WalletEnvironment.switchToNetwork(kind)
    }

    private func shouldSkipRefresh(for network: Network, trigger: RefreshTrigger) -> Bool {
        RuntimeRefreshPolicy.shouldSkipRebuild(
            trigger: trigger,
            isCoreReady: isCoreRuntimeReady(for: network),
            isFullyReady: isRuntimeReady(for: network))
    }

    /// Whether Core is bound, running and actually feeding the UI for
    /// `network`: the host has a bound wallet, Core SPV runs on the network the
    /// runtime last brought up, and its manager subscriptions are attached.
    ///
    /// This is what decides whether a refresh may be elided. Platform/BLAST is
    /// deliberately excluded: a Platform outage must not make a healthy Core
    /// runtime look rebuildable, because the rebuild's `fullReset` stops SPV,
    /// clears the published balance and nils the host's `modelContainer` —
    /// which is what the home transaction list reads.
    ///
    /// `subscriptionsDetached` is part of it because `prepareForNetworkSwitch()`
    /// detaches the progress/peer/balance publishers and clears wallet state
    /// while leaving Core's running flag set. Without this term, a refresh
    /// queued between that preparation and the switch's own rebuild would elide
    /// the rebuild, and the `.networkDidChange` behind it would then see "full
    /// readiness" and elide too — stranding the runtime with no subscriptions
    /// and a cleared balance that no later refresh repairs.
    func isCoreRuntimeReady(for network: Network) -> Bool {
        steps.isCoreRuntimeReady(for: network)
    }

    private func coreRuntimeIsReady(for network: Network) -> Bool {
        let spv = SwiftDashSDKSPVCoordinator.shared
        return RuntimeReadinessPolicy.isCoreReady(
            boundNetwork: currentNetwork,
            target: network,
            hasBoundWallet: SwiftDashSDKHost.shared.wallet != nil,
            isSPVRunning: spv.isSPVClientRunning,
            subscriptionsDetached: spv.subscriptionsDetached)
    }

    /// Core ready AND BLAST running on that same network — a persisted network
    /// key alone never counts as "ready". Used by `switchNetwork(to:)`'s no-op
    /// check and by the `.networkDidChange` refresh elision.
    ///
    /// Consulting live coordinator state matters beyond switches too:
    /// external callers (PlatformSyncStatusScreen, StorageExplorerUnavailableView,
    /// the Platform send path) can mutate BLAST without touching
    /// `currentNetwork`, and skipping a refresh after an out-of-band BLAST
    /// stop would leave the user without the sync they triggered.
    func isRuntimeReady(for network: Network) -> Bool {
        let blast = PlatformAddressSyncCoordinator.shared
        return RuntimeReadinessPolicy.isFullyReady(
            isCoreReady: isCoreRuntimeReady(for: network),
            isBlastRunning: blast.isRunning,
            blastNetwork: blast.runningNetwork,
            target: network)
    }

    /// Internal, not private: reused by `TransactionObserver`'s row scanner
    /// to render decoded addresses for the active network — reuse, not a
    /// copy, per the repo's no-copy-then-adapt guardrail.
    func resolveCurrentNetwork() -> Result<Network, RuntimeError> {
        steps.resolveCurrentNetwork()
    }

    private func resolveCurrentNetworkFromEnvironment() -> Result<Network, RuntimeError> {
        guard let network = WalletEnvironment.network else {
            return .failure(.unsupportedCurrentNetwork("devnet"))
        }
        return .success(network)
    }

    private func waitForSeedMigratorIfNeeded() async -> Bool {
        let defaults = UserDefaults.standard
        if defaults.string(forKey: Self.seedMigratorDoneKey) != nil {
            return true
        }

        // A persisted SDK wallet is runnable material regardless of the
        // migrator's state. Gating on the sentinel here stranded users who
        // restored a wallet while the migrator kept failing without a
        // terminal flag: every refresh waited the full timeout, gave up,
        // and left the runtime stopped — main UI with an empty Wallets
        // screen and refused imports. A late successful migration still
        // lands through `handleWalletMaterialChanged`.
        if WalletEnvironment.hasSDKWallet {
            Self.logger.info("🧭 RUNTIME :: SDK wallet already persisted; not blocking on key migrator")
            return true
        }

        let deadline = Date().addingTimeInterval(Self.seedMigratorWaitTimeout)
        let sleepNanos = UInt64(Self.seedMigratorPollInterval * 1_000_000_000)
        while defaults.string(forKey: Self.seedMigratorDoneKey) == nil {
            if Self.seedMigratorDeferredKeys.contains(where: { defaults.object(forKey: $0) != nil }) {
                Self.logger.warning("🧭 RUNTIME :: key migrator deferred; continuing runtime refresh without migrated wallet material")
                return true
            }
            if Date() >= deadline {
                Self.logger.error("🧭 RUNTIME :: key migrator did not complete within \(Self.seedMigratorWaitTimeout, privacy: .public)s")
                return false
            }
            try? await Task.sleep(nanoseconds: sleepNanos)
        }

        return true
    }

    func handleObservedNetworkChange() {
        // The automatic refresh may be refused after a database-open failure.
        // Refuse its immediate side effects too, without detaching the runtime.
        guard self.lifecycleState.allowsAutomaticWalletPreparation else { return }
        // Silence all balance mirrors immediately so the previous network's
        // funds never render as the new one's while the refresh is queued.
        coreMirror.prepareForNetworkSwitch()
        platformMirror.prepareForNetworkSwitch()
        // The queue checks admission again: an earlier open can still fail
        // before this notification reaches the head of the queue.
        enqueueRefresh(trigger: .networkDidChange)
    }

    private func installNetworkObserver() {
        guard observerToken == nil else { return }

        observerToken = NotificationCenter.default.addObserver(
            forName: NSNotification.Name.DWCurrentNetworkDidChange,
            object: nil,
            queue: nil
        ) { note in
            // A managed switch (`switchNetwork(to:)`) owns BOTH the mirror
            // zeroing and the single lifecycle refresh — reacting here would
            // double-drive the lifecycle and, after a failed switch, retry
            // the rebuild behind the transition state machine's back.
            // External writers (recovery, sole-network selection) still get
            // the full observer behavior below.
            guard !WalletEnvironment.isManagedSwitchNotification(note) else { return }
            Task { @MainActor in
                Self.shared.handleObservedNetworkChange()
            }
        }

        Self.logger.info("🧭 RUNTIME :: registered DWCurrentNetworkDidChangeNotification observer")
    }

    /// Internal (was private) so `RuntimeRefreshPolicy` can be exercised
    /// directly from the lifecycle tests — the routing it encodes is the part
    /// of this file most likely to regress.
    enum RefreshTrigger: String {
        case startIfReady
        case networkDidChange
        case walletMaterialChanged
        case walletDidChange
        case walletRowsChanged
        case platformSyncRearm
    }

    enum RuntimeError: LocalizedError {
        case unsupportedCurrentNetwork(String)
        case keyMigrationIncomplete
        case walletUnavailable

        var errorDescription: String? {
            switch self {
            case .unsupportedCurrentNetwork(let name):
                return String(localized: "SwiftDashSDK runtime does not support \(name)",
                    comment: "Wallet runtime error: the wallet engine (SwiftDashSDK, technical name) cannot work on this network. %@ = network name (e.g. Mainnet).")
            case .keyMigrationIncomplete:
                return String(localized: "Key migration has not completed.",
                    comment: "Wallet runtime error: the wallet cannot start because moving the keys from the previous app version has not finished.")
            case .walletUnavailable:
                return String(localized: "The stored wallet could not be read.", comment: "Wallet runtime error: the wallet saved on this device could not be read.")
            }
        }
    }

    /// Failure modes of `switchWallet(to:)` / `switchNetwork(to:)`. Surfaced
    /// to the caller rather than logged-and-swallowed so a UI switch flow can
    /// report why it failed.
    enum SwitchError: LocalizedError, CustomStringConvertible {
        /// The current network isn't SDK-supported.
        case unsupportedNetwork
        /// Devnet was requested without a quorum URL + devnet name
        /// (`DevnetConfiguration.isConfigured` is false). Thrown before any
        /// teardown, so the running network is untouched.
        case devnetNotConfigured
        /// No mnemonic is persisted in `WalletStorage` for the target walletId.
        case unknownWallet
        /// The stop/clear/load/start sequence ran but the host did not bind the
        /// requested wallet (e.g. its rows failed to load).
        case bindFailed
        /// Another interactive lifecycle operation (network switch, wallet
        /// switch, or removal) already holds the admission gate; the
        /// transition state machine admits one at a time.
        case switchInProgress
        /// The switch's teardown+rebuild ran but the destination runtime did
        /// not come up ready; carries the coordinators' last error when one
        /// was recorded: the shown (localized) text and its English log reason.
        case startFailed(String?, logReason: String?)

        var errorDescription: String? {
            switch self {
            case .unsupportedNetwork:
                return String(localized: "Cannot switch wallet: the current network is not supported.",
                    comment: "Settings › Wallets: error when switching to another wallet; the network currently selected is not supported.")
            case .devnetNotConfigured:
                return String(
                    localized: "Devnet is not configured. Enter a Quorum URL and Devnet Name in Settings → Devnet Settings first.",
                    comment: "Settings › Wallets: error, devnet (developer network) not set up. Quorum URL, Devnet Name = field names; Settings → Devnet Settings = menu.")
            case .unknownWallet:
                return String(localized: "Cannot switch wallet: no wallet with that id is stored on this network.",
                    comment: "Settings › Wallets: error when switching to another wallet that is not stored on the current network. ID = the wallet's identifier.")
            case .bindFailed:
                return String(localized: "Switching wallet failed: the new wallet could not be loaded.",
                    comment: "Settings › Wallets: error when switching to another wallet and the chosen wallet could not be loaded.")
            case .switchInProgress:
                return String(localized: "Another wallet operation is already in progress.",
                    comment: "Wallet switch, delete or wipe: error when another wallet operation is still running.")
            case .startFailed(let detail, _):
                let base = String(
                    localized: "Switching networks failed: the runtime did not start.",
                        comment: "Settings › Network: error when switching networks and the wallet did not start on the new network.")
                guard let detail, !detail.isEmpty else { return base }
                return base + " (\(detail))"
            }
        }

        /// English, for the exported log: `errorDescription` is localized.
        var description: String {
            switch self {
            case .unsupportedNetwork: return "unsupportedNetwork"
            case .devnetNotConfigured: return "devnetNotConfigured"
            case .unknownWallet: return "unknownWallet"
            case .bindFailed: return "bindFailed"
            case .switchInProgress: return "switchInProgress"
            case .startFailed(_, let logReason): return "startFailed(\(logReason ?? "runtime did not become ready"))"
            }
        }
    }
}
