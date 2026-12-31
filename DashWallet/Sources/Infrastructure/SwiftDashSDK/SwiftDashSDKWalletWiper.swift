//
//  SwiftDashSDKWalletWiper.swift
//  DashWallet
//
//  Wipes SwiftDashSDK wallet state — full per-wallet deletion (SwiftData
//  rows incl. PersistentTransaction, Rust manager state, and Keychain
//  material) via PlatformWalletManager.deleteWallet. All app wipe entry points
//  call this app-owned boundary directly; no DashSync registry mirror or
//  notification trampoline remains.
//
//  The wipe-side concern lives separately from the create/import-side concerns in
//  SwiftDashSDKWalletCreator.swift, and from the upgrade-time concern
//  in SwiftDashSDKKeyMigrator.swift.
//

import Foundation
import SwiftDashSDK

/// Why a caller is allowed to request a global wallet wipe. Requiring an
/// explicit value keeps phrase-authorized recovery, an honest user-confirmed
/// delete-all action, and setup-time wallet replacement distinguishable at the
/// destructive boundary and in logs.
@objc(DWSwiftDashSDKWalletWipeAuthorization)
enum SwiftDashSDKWalletWipeAuthorization: Int {
    case recoveryFlow
    case confirmedDeleteAll
    case screenshotReplacement
    case debugReset

    fileprivate var removesPin: Bool {
        self != .screenshotReplacement
    }

    var removesMatchingLegacyMnemonicAccounts: Bool {
        self == .recoveryFlow
    }

    var removesAllLegacyMnemonicAccounts: Bool {
        self == .confirmedDeleteAll
    }

    fileprivate var logLabel: String {
        switch self {
        case .recoveryFlow: return "recovery-flow"
        case .confirmedDeleteAll: return "confirmed-delete-all"
        case .screenshotReplacement: return "screenshot-replacement"
        case .debugReset: return "debug-reset"
        }
    }
}

/// Serializes full-wallet wipes and provides a FIFO barrier for callers that
/// must not continue while a wipe is still mutating Keychain/runtime state.
///
final class WalletWipeSerialExecutor {
    private let queue: DispatchQueue
    private var lastWipeSucceeded = true

    init(label: String = "org.dashfoundation.dash.wallet-wiper") {
        queue = DispatchQueue(label: label, qos: .userInitiated)
    }

    func enqueue(_ operation: @escaping () -> Bool) {
        queue.async {
            self.lastWipeSucceeded = operation()
        }
    }

    func notifyWhenIdle(
        on completionQueue: DispatchQueue = .main,
        completion: @escaping (Bool) -> Void
    ) {
        queue.async {
            let succeeded = self.lastWipeSucceeded
            completionQueue.async {
                completion(succeeded)
            }
        }
    }
}

enum SwiftDashSDKWalletDeletionError: LocalizedError {
    case invalidMnemonic
    case managerUnavailable
    case unrecognizedWalletNetwork
    case walletDeletionIncomplete

    var errorDescription: String? {
        switch self {
        case .invalidMnemonic:
            return String(
                localized: "The wallet recovery phrase is invalid. Please try again.",
                comment: "Settings › Security › Wallets: error when the wallet's recovery phrase (the secret list of words) is not valid.")
        case .managerUnavailable:
            return String(
                localized: "The wallet manager is not available. Please try again.",
                comment: "Settings › Security › Wallets: error when the part of the app that manages wallets is not available.")
        case .unrecognizedWalletNetwork:
            return String(
                localized: "The wallet network could not be determined. Please try again.",
                comment: "Settings › Security › Wallets: error when the app could not tell which network (Mainnet or Testnet) the wallet belongs to.")
        case .walletDeletionIncomplete:
            return String(
                localized: "The wallet could not be fully removed. Please try again.",
                comment: "Settings › Security › Wallets: error when a wallet could not be fully deleted from the device.")
        }
    }
}

/// Resolves a Keychain wallet id against the deterministic ids derived from
/// its mnemonic. Wallet ids are network-scoped even when a seed is shared;
/// the mainnet-derived id is also a stable logical identifier for grouping
/// mirrored mainnet/testnet entries without retaining the mnemonic.
enum SwiftDashSDKStoredWalletNetworkResolver {
    struct Resolution {
        let network: Network
        let canonicalMainnetWalletId: Data
    }

    /// The networks a stored wallet id can be scoped to. key-wallet folds a
    /// per-network discriminant into the id digest, so all the ids of one
    /// seed are distinct.
    ///
    /// Not limited to the networks this build can select: a build without
    /// devnet or the local network must still recognize material an internal
    /// build stored, or it would refuse every wipe and recovery.
    static let storableNetworks: [Network] = [.mainnet, .testnet, .devnet, .regtest]

    static func walletIds(for mnemonic: String) throws -> [Network: Data] {
        let mnemonic = Mnemonic.normalizePhrase(mnemonic)
        guard Mnemonic.validate(mnemonic) else {
            throw SwiftDashSDKWalletDeletionError.invalidMnemonic
        }
        var ids: [Network: Data] = [:]
        for network in storableNetworks {
            do {
                ids[network] = try Mnemonic.walletId(for: mnemonic, network: network)
            } catch {
                throw SwiftDashSDKWalletDeletionError.invalidMnemonic
            }
        }
        return ids
    }

    static func resolve(walletId: Data, mnemonic: String) throws -> Resolution {
        let walletIds = try walletIds(for: mnemonic)
        guard let mainnetWalletId = walletIds[.mainnet] else {
            throw SwiftDashSDKWalletDeletionError.unrecognizedWalletNetwork
        }
        for network in storableNetworks {
            if walletIds[network] == walletId {
                return Resolution(network: network, canonicalMainnetWalletId: mainnetWalletId)
            }
        }

        throw SwiftDashSDKWalletDeletionError.unrecognizedWalletNetwork
    }
}

private final class WalletWipeResultAccumulator: @unchecked Sendable {
    private let lock = NSLock()
    private var failureCount = 0

    func recordFailure() {
        lock.lock()
        failureCount += 1
        lock.unlock()
    }

    var succeeded: Bool {
        lock.lock()
        defer { lock.unlock() }
        return failureCount == 0
    }
}

@objc(DWSwiftDashSDKWalletWiper)
final class SwiftDashSDKWalletWiper: NSObject {

    // MARK: - Logging

    private static let logger = AppLogger(category: "swift-sdk-migration.wallet-wiper")

    private static let wipeExecutor = WalletWipeSerialExecutor()

    // MARK: - Public entry point

    /// Starts a full app/SDK-owned wipe for an explicitly identified
    /// authorization path. Whether the PIN is removed is part of that path,
    /// rather than an independently selectable flag: a failed SDK deletion
    /// leaves both wallet material and its authentication state available for
    /// retry. Callers observe completion through `waitForPendingWipe`.
    @objc(wipeWalletWithAuthorization:)
    static func wipeWallet(authorization: SwiftDashSDKWalletWipeAuthorization) {
        logger.notice("global wipe requested; authorization=\(authorization.logLabel, privacy: .public)")
        wipeExecutor.enqueue {
            performWipe(
                removingPin: authorization.removesPin,
                authorization: authorization)
        }
    }

    /// Invoke `completion` on the main queue with the last queued wipe's result
    /// after every wipe enqueued before this call has finished. UI flows use
    /// this barrier before navigating away from a deleting-wallet state.
    @objc(waitForPendingWipeWithCompletion:)
    static func waitForPendingWipe(completion: @escaping (Bool) -> Void) {
        wipeExecutor.notifyWhenIdle(completion: completion)
    }

    // MARK: - Background wipe body

    /// The actual wipe body. Runs on a background `DispatchQueue` —
    /// uses keychain-backed storage only, so it has no `@MainActor`
    /// requirements. Total cost ~10–50 ms (much faster than the
    /// migrator's create path because there's no PBKDF2 or FFI work).
    ///
    /// Idempotent. Reports failure when enumeration or any per-wallet SDK
    /// deletion fails, leaving runtime/registry state available for retry.
    private static func performWipe(
        removingPin: Bool,
        authorization: SwiftDashSDKWalletWipeAuthorization
    ) -> Bool {
        let startedAt = ContinuousClock.now
        // Whatever this wipe leaves behind, the app-level gate's cached view of
        // which networks hold material is about to be wrong.
        defer { WalletEnvironment.invalidateWalletMaterialCache() }
        #if DASHPAY
        // Invitation receipt is suspended by the invitation erase (which runs
        // right after the credit-send ledger's) and stays so until the wipe —
        // registry reset and teardown included — is over.
        defer {
            DispatchQueue.main.async {
                MainActor.assumeIsolated { PendingInvitationStore.shared.resumeReceipt() }
            }
        }
        #endif
        let storage = WalletStorage()
        let walletIdsByNetwork: [Network: Set<Data>]

        if authorization.removesMatchingLegacyMnemonicAccounts {
            do {
                let beforeCleanup = try classifyStoredWallets(storage: storage)
                guard let authorizedMnemonic = soleNormalizedMnemonic(
                    in: beforeCleanup.mnemonics) else {
                    logger.error(
                        "recovery wipe requires exactly one distinct SDK mnemonic; refusing legacy and SDK deletion")
                    return false
                }

                guard eraseCreditSendHistory(), eraseInvitationsBeforeDestruction() else { return false }

                try SwiftDashSDKKeyMigrator.removeLegacyMnemonicAccountsBeforeWipe(
                    matching: authorizedMnemonic)

                // Migration and cleanup share a queue. Re-read SDK state after
                // that barrier so a different seed imported while cleanup was
                // waiting can never be swept by this phrase-authorized flow.
                let afterCleanup = try classifyStoredWallets(storage: storage)
                guard soleNormalizedMnemonic(in: afterCleanup.mnemonics) == authorizedMnemonic else {
                    logger.error(
                        "SDK mnemonic inventory changed during recovery wipe; refusing SDK deletion")
                    return false
                }
                walletIdsByNetwork = afterCleanup.walletIdsByNetwork
            } catch {
                logger.error(
                    "matching legacy mnemonic cleanup failed; refusing SDK wipe: \(error)")
                return false
            }
        } else {
            guard eraseCreditSendHistory(), eraseInvitationsBeforeDestruction() else { return false }

            if authorization.removesAllLegacyMnemonicAccounts {
                do {
                    try SwiftDashSDKKeyMigrator.removeAllLegacyMnemonicAccounts()
                } catch {
                    logger.error(
                        "legacy mnemonic cleanup failed; refusing SDK wipe: \(error)")
                    return false
                }
            }

            // Classify the global Keychain inventory by its network-derived
            // wallet id. Debug and screenshot flows reach this branch without
            // touching legacy DashSync data.
            do {
                walletIdsByNetwork = try classifyStoredWallets(
                    storage: storage).walletIdsByNetwork
            } catch {
                logger.error(
                    "failed to classify wallet inventory: \(error)")
                return false
            }
        }

        // Delete each network through a manager configured with that network's
        // ModelContainer. This clears SwiftData, Rust state, identities, and
        // SDK-owned Keychain material together. The current network is handled
        // last so a failure preparing the inactive network leaves the live
        // wallet untouched.
        //
        // On the wipe queue, every exit from here on signs the wallets the registry names out of CardsRelay once more:
        // a code verification is sent only for the active wallet, so one that read the sign-out count after the
        // deletions' sign-out is ended by it. The success path does it right after the registry reset below, after
        // which no verification for a deleted wallet starts; an exit before that reset does it here.
        var signedOutRegistryWallets = false
        defer {
            if !signedOutRegistryWallets {
                signOutOfCardsRelayFromWipeQueue(walletIds: registryWalletIds())
            }
        }
        guard deleteWalletsFromSDK(walletIdsByNetwork) else {
            let elapsed = startedAt.duration(to: .now)
            logger.error(
                "wallet wipe failed after \(String(describing: elapsed), privacy: .public); preserving runtime and registry for retry")
            return false
        }

        // Every wallet's SDK deletion has succeeded, so no recovery UUID can
        // still be needed. A marker left behind would outlive the wipe; fail
        // before the app-state commit point so a retry, which finds nothing
        // left to delete in the SDK, repeats this cleanup.
        do {
            try CoreShieldedDrainFileStore().clear()
        } catch {
            logger.error(
                "Core drain marker cleanup failed; preserving app state for retry: \(error)")
            return false
        }

        // Platform payments recorded for a wallet no deletion above named
        // (its rows outlived it under an earlier version). Before the commit
        // point for the same reason as the marker: a retry repeats it.
        guard PlatformAddressActivityDAO.shared.deleteAll() else {
            logger.error("Platform activity cleanup failed; preserving app state for retry")
            return false
        }

        // The SDK wallet deletion is now known to have succeeded for every
        // network. Clear every global app-owned store only at this commit
        // point, so a failed wipe preserves a coherent wallet,
        // authentication, metadata, and preferences state for retry.
        DispatchQueue.main.sync {
            if removingPin {
                AuthenticationService.shared.removePin()
            }
            App.shared.cleanUp()
            DWGlobalOptions.sharedInstance().restoreToDefaults()
            DWAppGroupOptions.sharedInstance().restoreToDefaults()
        }

        resetUserDefaultsStoresForWipe()
        // Marker files behind their own lock; safe on this queue too.
        SPVChainStoreRebuild.clearAll()
        // Without this a contested submission outlived the wallet that made it:
        // reset mid-vote, create a new wallet, and the new wallet reported the
        // old one's name as still in voting.
        DWContestedNameStatusService.resetForWipe()
        DWCurrentUserIdentityInfo.resetPendingMainNamesForWipe()

        // Clear every network-scoped active-wallet registry entry only after
        // the network stores and the global SDK Keychain inventory are empty.
        // Every network included: ids are network-scoped, so a surviving
        // DW_ACTIVE_WALLET_ID_2 would point at deleted material. The wallet a
        // devnet or the local network was last entered from is gone too.
        let registryWalletIdsBeforeReset = registryWalletIds()
        for kind in WalletEnvironment.NetworkKind.allCases {
            WalletEnvironment.setActiveWalletId(nil, for: kind)
            WalletEnvironment.setProvisioningSourceWalletId(nil, for: kind)
        }
        signOutOfCardsRelayFromWipeQueue(walletIds: registryWalletIdsBeforeReset)
        signedOutRegistryWallets = true
#if DASHPAY
        // The row reads its registration reports ahead of contest and
        // ownership state, so an old approval or "interrupted" would otherwise
        // come back on a wallet created or restored after the reset. After the
        // registry is emptied: a registration still unwinding writes its
        // report only into the selected wallet's scope, and there is none now.
        UsernamePrefs.clearAllRegistrationRecords()
#endif

        let elapsed = startedAt.duration(to: .now)
        logger.info(
            "wiped SwiftDashSDK wallets across mainnet/testnet in \(String(describing: elapsed), privacy: .public); authorization=\(authorization.logLabel, privacy: .public)")

        // Reset-all also drops the user's TRACKED (wallet-independent)
        // masternodes and their vaulted keys — they survive single-wallet
        // deletion, not a full reset (owner decision 2026-08-24). Runs
        // SYNCHRONOUSLY before the runtime teardown below: the cleanup
        // needs the host's manager and model container, which
        // `handleWalletWiped(completion:)` tears down. This body runs on the wipe
        // executor's background queue, so the main hop cannot deadlock.
        DispatchQueue.main.sync {
            MainActor.assumeIsolated {
                TrackedMasternodeKeyVault.wipeAllTrackedState()
            }
        }

        // Tear down the app-owned runtime now that all wallet material is
        // gone (stops BLAST/SPV, drops the host-owned manager/wallet, clears
        // published wallet state; public chain data is kept so the next
        // wallet on this device skips an expensive resync) — and WAIT for
        // that teardown. Blocking here keeps the wipe executor's queue
        // occupied until the runtime is really down, so `waitForPendingWipe`
        // means "data wiped AND runtime torn down": the wipe HUDs stay up
        // through the teardown, and a wallet created right after their
        // completion can no longer interleave with a still-queued fullReset.
        let teardownFinished = DispatchSemaphore(value: 0)
        SwiftDashSDKWalletRuntime.handleWalletWiped {
            teardownFinished.signal()
        }
        // Defensive off-main check mirroring `deleteWalletsFromSDK` (which
        // already refused main much earlier): waiting here on main would
        // deadlock — and NOT waiting must not report success, because the
        // contract is "data wiped AND runtime torn down", so fail as
        // conservatively as the timeout path below.
        guard !Thread.isMainThread else {
            logger.error("performWipe unexpectedly on the main thread; cannot await runtime teardown — reporting failure")
            return false
        }
        let teardownStarted = CFAbsoluteTimeGetCurrent()
        // Bounded wait: the worst legitimate case is a wedged native
        // teardown (~45 s of Rust join budgets) queued behind a stalled
        // start (~45 s of SDK/DAPI budgets); anything past this deadline
        // is a hang, not a slow path. On expiry give up on WAITING — the
        // teardown itself stays queued and still runs — and report
        // failure rather than success, so no caller treats the wipe as
        // complete while `fullReset` is unfinished (the wipe body is
        // idempotent; a Retry re-enters this barrier behind it).
        if teardownFinished.wait(timeout: .now() + .seconds(180)) == .timedOut {
            logger.error("runtime teardown did not finish within 180s; reporting wipe failure while it completes in the background")
            return false
        }
        let teardownMs = Int((CFAbsoluteTimeGetCurrent() - teardownStarted) * 1000)
        DWLogger.log("🧹 WIPE runtime teardown awaited \(teardownMs)ms")
        return true
    }

    /// History's record of every wallet's Platform and identity sends. Runs
    /// before anything else the wipe destroys and before any SDK deletion:
    /// false when the delete failed, which fails the wipe with nothing
    /// destroyed, so a retry with the same authorization repeats it. Once it
    /// succeeded the rows are gone even when the wipe fails later in the SDK
    /// deletion: the wipe's intent is to erase everything, and a wipe aborted
    /// after the erase leaves the surviving wallets without their History
    /// rows. Each wallet's deletion erases its scope's rows again, so a row
    /// written in between goes too (a failure there is logged, not fatal).
    static func eraseCreditSendHistory(_ creditSends: CreditSendActivityDAO = .shared) -> Bool {
        do {
            try creditSends.deleteAll()
            DWLogger.log("Wallet wipe: credit-send history erased")
            return true
        } catch {
            DWLogger.log(
                "Wallet wipe: credit-send history not erased; nothing destroyed, retry "
                    + "error=\(AppLogMessage.errorSummary(error))")
            return false
        }
    }

    /// Erase every pending DashPay invitation (each holds a voucher key)
    /// before anything else is destroyed except the credit-send ledger, which
    /// `eraseCreditSendHistory` erases just before: once the mnemonics are gone a
    /// phrase-authorized wipe can no longer be retried, and a surviving
    /// pre-onboarding copy would bind to the next wallet. On failure the wipe
    /// stops here with nothing deleted, so a retry repeats it.
    private static func eraseInvitationsBeforeDestruction() -> Bool {
        #if DASHPAY
        var erased = true
        // Suspend receipt first, so no link can be stored again until the
        // wipe is over (`performWipe` resumes it on every exit).
        let erase = {
            erased = MainActor.assumeIsolated {
                PendingInvitationStore.shared.eraseForWipe()
            }
        }
        if Thread.isMainThread { erase() } else { DispatchQueue.main.sync(execute: erase) }
        if !erased {
            logger.error("a pending DashPay invitation could not be removed from the Keychain; refusing the wipe")
        }
        return erased
        #else
        return true
        #endif
    }

    /// Match each SDK-owned Keychain wallet id to the network discriminant
    /// included in its deterministic id. An unknown id is a hard failure:
    /// guessing a manager could recreate the false-success/data-resurrection
    /// bug this classification exists to prevent.
    private static func classifyStoredWallets(
        storage: WalletStorage
    ) throws -> (
        walletIdsByNetwork: [Network: Set<Data>],
        mnemonics: [String]
    ) {
        var walletIdsByNetwork: [Network: Set<Data>] = [:]
        var mnemonics: [String] = []

        for walletId in try storage.listWalletIdsWithMnemonic() {
            let mnemonic = try storage.retrieveMnemonic(for: walletId)
            let resolution = try SwiftDashSDKStoredWalletNetworkResolver.resolve(
                walletId: walletId,
                mnemonic: mnemonic)
            walletIdsByNetwork[resolution.network, default: []].insert(walletId)
            mnemonics.append(mnemonic)
        }

        return (walletIdsByNetwork, mnemonics)
    }

    /// Phrase-authorized recovery may wipe mirrored mainnet/testnet IDs, but
    /// never two different logical seeds. Empty or ambiguous input fails closed.
    static func soleNormalizedMnemonic(in mnemonics: [String]) -> String? {
        let distinct = Set(mnemonics.map(Mnemonic.normalizePhrase))
        guard distinct.count == 1 else { return nil }
        return distinct.first
    }

    // MARK: - Deletion backend

    /// How one network's persisted wallet material is removed.
    ///
    /// The manager case is the normal path and the only one that also drops
    /// the wallet from the native registry. The offline case exists because
    /// building a devnet manager requires an SDK, and a devnet SDK requires
    /// the quorum service: without this, an offline device or a retired
    /// devnet would make locally stored recovery material undeletable. It
    /// deletes exactly what `PlatformWalletManager.deleteWallet` deletes —
    /// identity keychain items, SwiftData rows, then the Keychain key exchange
    /// wrapping key, metadata and mnemonic once no row for the id survives — minus the native
    /// removal, which has no meaning when no native manager holds the wallet.
    private enum DeletionBackend {
        case manager(PlatformWalletManager, isTemporary: Bool)
        case offline(PlatformWalletPersistenceHandler)

        /// Wallet ids the backend itself knows about.
        ///
        /// The offline path reads them from the store it is bound to —
        /// `restorableWalletIds()`, the same network-scoped fetch the SDK's
        /// own loader uses — rather than reporting none. A swept scope's rows
        /// have to be discoverable WITHOUT the shared mnemonic: the phrase is
        /// what the wipe is removing, so a retry after a partial wipe, or a
        /// scope whose ids were never in the Keychain inventory, would
        /// otherwise present as "nothing to delete" and let the wipe report
        /// success over records that are still there.
        @MainActor
        var loadedWalletIds: Set<Data> {
            switch self {
            case .manager(let manager, _): return Set(manager.wallets.keys)
            case .offline(let handler): return Set(handler.restorableWalletIds())
            }
        }

        /// Explicit deletion cannot succeed while a completed migration copy
        /// still contains wallet data, even if the live store is already empty.
        @MainActor
        func deleteCompletedMigrationSnapshots() throws {
            switch self {
            case .manager(let manager, _):
                guard let handler = manager.persistence else {
                    throw SwiftDashSDKWalletDeletionError.managerUnavailable
                }
                try handler.deleteCompletedMigrationSnapshots()
            case .offline(let handler):
                try handler.deleteCompletedMigrationSnapshots()
            }
        }

        /// Remove one wallet's material through this backend.
        ///
        /// `preservingSharedSecrets` keeps the Keychain mnemonic and metadata
        /// even when this store has no row left for the id. The devnet-scoped
        /// mnemonic is shared by every devnet, and the regtest-scoped one by
        /// every local chain, while `walletRowCountAcrossNetworks` counts rows
        /// in ONE ModelContainer — so a sweep of devnet A cannot see devnet B's rows and would drop
        /// the very phrase that names them. Scopes swept ahead of the
        /// authoritative leg pass true; that leg then removes the shared
        /// material once no other scope still holds rows. Only the offline
        /// path honours it, which is sufficient: a manager backend is only
        /// ever the authoritative leg, never a swept scope.
        @MainActor
        func delete(_ walletId: Data, preservingSharedSecrets: Bool = false) throws {
            try deleteCompletedMigrationSnapshots()
            switch self {
            case .manager(let manager, _):
                // Read first: the deletion removes the rows that name them.
                let identityIds = try manager.persistence?.identityIdsForWallet(walletId: walletId) ?? []
                try manager.deleteWallet(walletId: walletId)
                removeContactNameHints(ownerIds: identityIds)
            case .offline(let handler):
                let identityIds = try handler.identityIdsForWallet(walletId: walletId)
                // Keychain before SwiftData, for the same retry-safety reason
                // the SDK's own deletion gives: once the identity rows are
                // gone, the keys they name can no longer be found.
                for identityId in identityIds {
                    try KeychainManager.shared.deleteAllKeychainItems(forIdentityId: identityId)
                }
                try KeychainManager.shared.deleteAllIdentityPrivateKeys(forWalletId: walletId)
                try handler.deleteWalletData(walletId: walletId)
                removeContactNameHints(ownerIds: identityIds)
                guard !preservingSharedSecrets else { return }
                if try handler.walletRowCountAcrossNetworks(walletId: walletId) == 0 {
                    try SwiftDashSDKWalletWiper.deleteSharedSecrets(of: walletId)
                }
            }
        }

        /// The names the app kept for the contacts of the wallet's identities.
        private func removeContactNameHints(ownerIds: [Data]) {
#if DASHPAY
            ContactNameHints.remove(ownerIds: ownerIds, from: .standard)
#endif
        }

        /// Tears down a manager this backend owns. No-op for a borrowed live
        /// manager (the runtime's) and for the offline path, which holds only
        /// the process-cached container.
        func shutDownIfOwned() async {
            if case .manager(let manager, let isTemporary) = self, isTemporary {
                await manager.shutdown()
            }
        }
    }

    /// The backend for `network`, preferring a manager and falling back to
    /// the store-only path.
    ///
    /// The fallback is limited to devnet and the local network on purpose:
    /// mainnet and testnet build their SDK from local parameters, so a failure
    /// there is a real fault and must not be papered over by a weaker deletion
    /// path. A build without the local network has no manager for it at all,
    /// and this is how it deletes what a Debug build left.
    @MainActor
    private static func deletionBackend(for network: Network, forFullWipe: Bool = false) async throws -> DeletionBackend {
        // A shielded stop in flight keeps the SDK's manager registry
        // read-locked for its whole drain (up to 10 s). A temporary manager
        // built below registers there synchronously on the main actor, so it
        // would block the UI until the drain ends.
        await PlatformAddressSyncCoordinator.shared.awaitPendingShieldedStop()
        let host = SwiftDashSDKHost.shared
        let backend: DeletionBackend
        do {
            let (manager, isTemporary) = try await host.managerForWipe(network: network)
            backend = .manager(manager, isTemporary: isTemporary)
        } catch {
            guard network.isDevelopmentNetwork else { throw error }
            logger.error(
                "\(network.networkName, privacy: .public) manager unavailable for deletion (\(error)); deleting its material from the store directly")
            backend = .offline(try await host.storeOnlyPersistenceHandler(for: network))
        }
        if forFullWipe {
            do {
                // Delete All must also remove copies from empty stores. A
                // single-wallet removal waits until membership is established
                // and DeletionBackend.delete runs, before touching snapshots.
                try backend.deleteCompletedMigrationSnapshots()
            } catch {
                await backend.shutDownIfOwned()
                throw error
            }
        }
        return backend
    }

    /// Run synchronous full deletion through the manager belonging to each
    /// network. Manager-persisted ids are unioned with the Keychain inventory
    /// so a previous partial wipe's seedless SwiftData wallet is removed too.
    private static func deleteWalletsFromSDK(
        _ storedWalletIdsByNetwork: [Network: Set<Data>]
    ) -> Bool {
        // `finished.wait()` below blocks this thread until the `@MainActor`
        // task signals it. On the main thread that task could never be
        // scheduled, so the wait would deadlock rather than fail.
        guard !Thread.isMainThread else {
            logger.error("Refusing synchronous wallet deletion on the main thread")
            return false
        }

        let finished = DispatchSemaphore(value: 0)
        let result = WalletWipeResultAccumulator()
        Task { @MainActor in
            // A background identity recovery can still write identity rows and
            // DPNS names for the wallet deleted below. The runtime teardown
            // that would stop it (`handleWalletWiped`) runs only after this
            // deletion, so stop it here first.
            let boundBeforeTheWipe = PlatformAddressSyncCoordinator.shared.boundManagerID
            let wipesRefusal = await PlatformAddressSyncCoordinator.shared.cancelAndAwaitIdentityRecovery()

            let host = SwiftDashSDKHost.shared
            var networks: [Network] = [.mainnet, .testnet]
            // Devnet and the local network join the wipe when this device
            // holds material of theirs: either a Keychain entry scoped to the
            // network, or a persisted store. The store half is what makes a
            // retry safe — a previous attempt may already have removed the
            // shared mnemonic, and an inclusion test reading only the Keychain
            // inventory would then skip the network entirely and let the wipe
            // report success over rows that are still there. Preparing a devnet
            // deletion reaches for the quorum service first, so it stays gated
            // on there being something to delete; when that service is
            // unreachable the deletion still happens, through the store-only
            // backend.
            var developmentScopes: [Network: [String]] = [:]
            for network in Network.developmentNetworks {
                let scopes = network.persistedScopes()
                guard !(storedWalletIdsByNetwork[network] ?? []).isEmpty || !scopes.isEmpty else { continue }
                developmentScopes[network] = scopes
                networks.append(network)
            }
            if let current = host.runningNetwork,
               let currentIndex = networks.firstIndex(of: current) {
                networks.remove(at: currentIndex)
                networks.append(current)
            }

            // Other scopes are swept BEFORE the loop that deletes the
            // configured one, because that loop's leg for the network is what
            // removes the mnemonic its scopes share — and once the phrase is
            // gone, nothing can enumerate the wallets whose rows still sit in
            // another chain's store. Sweeping first means the mnemonic
            // outlives every scope that still needs it to be found.
            // Every stored wallet leaves CardsRelay before anything is deleted, also on a network whose deletion
            // backend cannot be built below and in the other scopes swept next. The sweep and the backends
            // below suspend after this sign-out, so every wallet collected here is signed out again once the
            // deletions are over.
            let storedWalletIds = storedWalletIdsByNetwork.values.reduce(into: Set<Data>()) { $0.formUnion($1) }
            await deleteThenSignOut { deleting in
                deleting.formUnion(storedWalletIds)
                await prepareForDeletion(of: storedWalletIds)

                for (network, scopes) in developmentScopes {
                    deleting.formUnion(await sweepOtherScopes(
                        of: network,
                        scopes: scopes,
                        walletIds: storedWalletIdsByNetwork[network] ?? [],
                        result: result))
                }

                for network in networks {
                    do {
                        let backend = try await deletionBackend(for: network, forFullWipe: true)
                        var walletIds = backend.loadedWalletIds
                        walletIds.formUnion(storedWalletIdsByNetwork[network] ?? [])
                        deleting.formUnion(walletIds)
                        // Signs out the loaded wallets the stored list did not name. Nothing after this step suspends
                        // before the deletions.
                        await prepareForDeletion(of: walletIds.subtracting(storedWalletIds))

                        for walletId in walletIds.sorted(by: {
                            $0.lexicographicallyPrecedes($1)
                        }) {
                            do {
                                try deleteWalletFromSDK(
                                    walletId,
                                    deleteWallet: { id in
                                        try backend.delete(id)
                                    },
                                    leavesDashConnectToWipe: true,
                                    scope: network.persistenceScope)
                                PlatformAddressSyncCoordinator.shared.postQuantumSearch.forget(walletId: walletId)
                            } catch {
                                result.recordFailure()
                                logDeletionFailure(error, walletId: walletId, network: network)
                            }
                        }
                        // A detached per-network manager is owned by this loop:
                        // shut it down deterministically before the next network
                        // (or the post-wipe rebuild) can touch the same
                        // process-cached ModelContainer. The live published
                        // manager (isTemporary == false) is the runtime's to
                        // tear down.
                        await backend.shutDownIfOwned()
                    } catch {
                        result.recordFailure()
                        logger.error(
                            "failed to prepare \(network.networkName, privacy: .public) manager for wipe: \(error)")
                    }
                }
            }

            do {
                let remaining = try WalletStorage().listWalletIdsWithMnemonic()
                if !remaining.isEmpty {
                    result.recordFailure()
                    logger.error(
                        "wallet wipe left \(remaining.count, privacy: .public) SDK mnemonic item(s); reporting failure")
                }
            } catch {
                result.recordFailure()
                logger.error(
                    "failed to verify empty SDK wallet inventory: \(error)")
            }

            if !result.succeeded {
                PlatformAddressSyncCoordinator.shared.allowIdentityRecoveryRetriesAfterAFailedWipe(
                    boundTo: boundBeforeTheWipe, refusal: wipesRefusal)
            }
            finished.signal()
        }
        finished.wait()
        return result.succeeded
    }

    /// The step right before the deletions, on every path that deletes wallets: records the wipe of `walletIds` for
    /// their saved CardsRelay orders (`recordWipe` leaves out a wallet with no recovery phrase), signs them all out of
    /// CardsRelay, then waits for a pending shielded stop (the live manager's synchronous `deleteWallet` throws while
    /// one is in flight). Nothing after it may suspend before the deletions.
    static func prepareForDeletion(of walletIds: Set<Data>,
                                   recordWipe: (Set<Data>) async -> Void,
                                   signOut: (Set<Data>) async -> Void,
                                   awaitShieldedStop: () async -> Void) async {
        await recordWipe(walletIds)
        await signOut(walletIds)
        await awaitShieldedStop()
    }

    private static func prepareForDeletion(of walletIds: Set<Data>) async {
        await prepareForDeletion(
            of: walletIds,
            recordWipe: {
                await DashSpendRepositoryFactory.shared.cardsRelayOrderReconciler.recordWipe(ofWallets: $0)
            },
            signOut: { await signOutOfCardsRelay(walletIds: $0) },
            awaitShieldedStop: { await PlatformAddressSyncCoordinator.shared.awaitPendingShieldedStop() })
    }

    /// Runs a path's deletions, then signs every wallet it collected into `deleting` out of CardsRelay again, also
    /// when the deletions threw. A code verification can complete while the path suspends between its first
    /// sign-out and the deletions; this sign-out ends the session it saved, and `adopt` refuses a verification that
    /// read the sign-out count before it.
    static func deleteThenSignOut<Result>(
        signOut: (Set<Data>) async -> Void,
        delete: (_ deleting: inout Set<Data>) async throws -> Result
    ) async rethrows -> Result {
        var deleting: Set<Data> = []
        do {
            let result = try await delete(&deleting)
            await signOut(deleting)
            return result
        } catch {
            await signOut(deleting)
            throw error
        }
    }

    /// Pauses the search for post-quantum addresses over the whole path: the manager refuses a deletion while one
    /// runs, and a wait for it right before the deletions would be a step that suspends after the first sign-out.
    @MainActor
    private static func deleteThenSignOut<Result>(
        _ delete: @MainActor (_ deleting: inout Set<Data>) async throws -> Result
    ) async rethrows -> Result {
        try await PlatformAddressSyncCoordinator.shared.postQuantumSearch.withSearchPaused {
            try await deleteThenSignOut(signOut: { await signOutOfCardsRelay(walletIds: $0) }, delete: delete)
        }
    }

    /// The wallets the active-wallet registry names, on every network.
    private static func registryWalletIds() -> Set<Data> {
        Set(WalletEnvironment.NetworkKind.allCases.compactMap { WalletEnvironment.activeWalletId(for: $0) })
    }

    /// `signOutOfCardsRelay` from the wipe's queue, waiting until it is done.
    private static func signOutOfCardsRelayFromWipeQueue(walletIds: Set<Data>) {
        guard !walletIds.isEmpty else { return }
        guard !Thread.isMainThread else {
            logger.error("Refusing the wipe's CardsRelay sign-out wait on the main thread")
            return
        }
        let finished = DispatchSemaphore(value: 0)
        Task { @MainActor in
            await signOutOfCardsRelay(walletIds: walletIds)
            finished.signal()
        }
        finished.wait()
    }

    /// Signs the wallets out of CardsRelay on every network, through the shared client so its in-memory state drops
    /// them too. Awaited: a session that existed when it ran is gone once it returns, and a failed removal is retired
    /// by the store and retried by the launch sweep. A sign-in saved after it returns is not covered, which is why
    /// the deletion paths call it again after their deletions.
    private static func signOutOfCardsRelay(walletIds: Set<Data>) async {
        guard !walletIds.isEmpty else { return }
        let cleanup = await DashSpendRepositoryFactory.shared.cardsRelaySessionCleanup
        for walletId in walletIds {
            await cleanup.signOutEverywhere(walletId: walletId)
        }
    }

    /// Delete the same wallet ids from every store of `network` (a devnet or the
    /// local network) this device holds that is NOT the configured one.
    ///
    /// The loop above walks one `Network`, which resolves to the CURRENT
    /// chain's scope. A device pointed at devnet A and later at devnet B has a
    /// store per devnet, and the mnemonic that names those wallets is shared
    /// across them — so deleting on B removed the mnemonic while A's wallet and
    /// identity rows stayed, unreachable afterwards by anything that enumerates
    /// from the Keychain. The wipe would then pass its final inventory check
    /// and report success over records that are still there.
    ///
    /// Store-only by construction: another chain's DAPI is not reachable (and
    /// not worth reaching) just to delete local rows.
    ///
    /// Returns every wallet id it set out to delete, for the sign-out after the deletions.
    @MainActor
    private static func sweepOtherScopes(
        of network: Network,
        scopes: [String],
        walletIds: Set<Data>,
        result: WalletWipeResultAccumulator
    ) async -> Set<Data> {
        var deleting: Set<Data> = []
        let current = network.persistenceScope
        for scope in scopes where scope != current {
            do {
                let handler = try await SwiftDashSDKHost.shared.storeOnlyPersistenceHandler(
                    for: network,
                    scope: scope)
                let backend = DeletionBackend.offline(handler)
                try backend.deleteCompletedMigrationSnapshots()
                // The Keychain inventory can be empty here — a retry after the
                // shared mnemonic was already removed — so the ids this scope's
                // own store reports are unioned in. A scope's rows are always
                // deletable from the scope itself.
                var scopedWalletIds = backend.loadedWalletIds
                scopedWalletIds.formUnion(walletIds)
                guard !scopedWalletIds.isEmpty else { continue }
                deleting.formUnion(scopedWalletIds)
                // The stored ids were signed out before the sweep; the ones only this scope reports are signed out
                // here. Nothing after this step suspends before the deletions.
                await prepareForDeletion(of: scopedWalletIds.subtracting(walletIds))
                for walletId in scopedWalletIds.sorted(by: { $0.lexicographicallyPrecedes($1) }) {
                    do {
                        // The shared mnemonic is left alone: it still
                        // names rows in the scopes not yet swept, and the
                        // configured scope's own deletion removes it last.
                        try deleteWalletFromSDK(walletId, deleteWallet: {
                            try backend.delete($0, preservingSharedSecrets: true)
                        }, keepsWalletOnAnotherScope: true, leavesDashConnectToWipe: true, scope: scope)
                    } catch {
                        result.recordFailure()
                        logDeletionFailure(error, walletId: walletId, network: network)
                    }
                }
                logger.info("swept scope \(scope, privacy: .public) for \(scopedWalletIds.count, privacy: .public) wallet(s)")
            } catch {
                result.recordFailure()
                logger.error(
                    "failed to open scope \(scope, privacy: .public) for wipe: \(error)")
            }
        }
        return deleting
    }

    private static func logDeletionFailure(
        _ error: Error,
        walletId: Data,
        network: Network
    ) {
        let walletLabel = walletId.prefix(4)
            .map { String(format: "%02x", $0) }
            .joined()
        logger.error(
            "deleteWallet failed for \(network.networkName, privacy: .public)/\(walletLabel, privacy: .public)…: \(error)")
    }

    /// Delete every SDK representation (mainnet/testnet, plus devnet and the
    /// local network when one is stored) of one recovery phrase.
    /// Legacy cleanup runs first on the migrator's serial queue, so an import
    /// that was already in flight is visible to the managers prepared below.
    /// The live network is deleted last, preserving its mnemonic for Retry if
    /// inactive-network deletion fails.
    @MainActor
    static func deleteLogicalWallet(mnemonic phrase: String) async throws {
        let mnemonic = Mnemonic.normalizePhrase(phrase)
        guard Mnemonic.validate(mnemonic) else {
            throw SwiftDashSDKWalletDeletionError.invalidMnemonic
        }
        // Same reason the full wipe invalidates: removing one wallet changes
        // which networks still hold material, and the app-level gate caches
        // that answer for the process. Without this, removing the only
        // selectable wallet on an install that also carries other material
        // leaves `hasWallet` reporting true until the next launch — the
        // `walletNotFound` dead end the gate exists to prevent. On `defer`
        // because a partial deletion changes the answer too.
        defer { WalletEnvironment.invalidateWalletMaterialCache() }

        let walletIds = try SwiftDashSDKStoredWalletNetworkResolver.walletIds(
            for: mnemonic)
        guard walletIds.count == SwiftDashSDKStoredWalletNetworkResolver.storableNetworks.count else {
            throw SwiftDashSDKWalletDeletionError.unrecognizedWalletNetwork
        }

        try await SwiftDashSDKKeyMigrator.removeLegacyMnemonicAccounts(
            matching: mnemonic)

        let storage = WalletStorage()
        let storedWalletIds = Set(try storage.listWalletIdsWithMnemonic())
        let host = SwiftDashSDKHost.shared
        var networks: [Network] = [.mainnet, .testnet]
        // Same conditional legs as the full wipe: only when this phrase's id
        // scoped to a devnet or the local network is actually stored is a
        // manager for it worth (and safe to require) building.
        networks += Network.developmentNetworks.filter { network in
            walletIds[network].map(storedWalletIds.contains) == true
        }
        if let current = host.runningNetwork ?? WalletEnvironment.network,
           let currentIndex = networks.firstIndex(of: current) {
            networks.remove(at: currentIndex)
            networks.append(current)
        }

        struct PendingDeletion {
            let network: Network
            let walletId: Data
            let backend: DeletionBackend
            /// The persistence scope whose rows `backend` deletes.
            let scope: String
            /// True for the extra scopes swept ahead of the configured one:
            /// they must not remove the mnemonic the scopes share, which
            /// still names the rows the authoritative leg is about to delete.
            var preservesSharedSecrets: Bool = false
        }

        var deletions: [PendingDeletion] = []

        // Detached managers are owned by this function; shut them down
        // deterministically on both the success and every failure path (a
        // manager-preparation or deletion throw would otherwise leave
        // teardown to the fire-and-forget deinit fallback, racing any
        // follow-up rebuild over the same process-cached ModelContainer).
        func shutDownTemporaryManagers() async {
            for deletion in deletions {
                await deletion.backend.shutDownIfOwned()
            }
            deletions.removeAll()
        }

        // The sign-out after the deletions runs once the deleted wallets are no longer active, so no code
        // verification for them can start after it.
        try await deleteThenSignOut { deleting in
            do {
                for network in networks {
                    guard let walletId = walletIds[network] else { continue }
                    // Every OTHER devnet (or local chain) this device holds a
                    // store for, for the same reason the full wipe sweeps them:
                    // the network-scoped mnemonic is shared across them, so
                    // removing it while another chain's rows survive leaves
                    // records nothing can enumerate afterwards. Store-only —
                    // another chain's DAPI is neither reachable nor needed to
                    // delete local rows.
                    if network.isDevelopmentNetwork {
                        let current = network.persistenceScope
                        for scope in network.persistedScopes() where scope != current {
                            let handler = try await SwiftDashSDKHost.shared.storeOnlyPersistenceHandler(
                                for: network,
                                scope: scope)
                            deletions.append(PendingDeletion(
                                network: network,
                                walletId: walletId,
                                backend: .offline(handler),
                                scope: scope,
                                preservesSharedSecrets: true))
                        }
                    }
                    let backend = try await deletionBackend(for: network)
                    if storedWalletIds.contains(walletId) || backend.loadedWalletIds.contains(walletId) {
                        deletions.append(PendingDeletion(
                            network: network,
                            walletId: walletId,
                            backend: backend,
                            scope: network.persistenceScope))
                    } else {
                        // Built a detached manager only to find nothing to delete on
                        // this network — shut it down now rather than leaving it to
                        // the deinit fallback.
                        await backend.shutDownIfOwned()
                    }
                }

                // Every deleted id: a deletion that keeps the shared secrets still removes the wallet from its store.
                // Nothing after this step suspends before the deletions.
                deleting = Set(deletions.map(\.walletId))
                await prepareForDeletion(of: deleting)
                for deletion in deletions {
                    try deleteWalletFromSDK(
                        deletion.walletId,
                        deleteWallet: { walletId in
                            try deletion.backend.delete(
                                walletId,
                                preservingSharedSecrets: deletion.preservesSharedSecrets)
                        },
                        keepsWalletOnAnotherScope: deletion.preservesSharedSecrets,
                        scope: deletion.scope)
                    if !deletion.preservesSharedSecrets {
                        PlatformAddressSyncCoordinator.shared.postQuantumSearch.forget(walletId: deletion.walletId)
                    }

                    let kind = WalletEnvironment.networkKind(for: deletion.network)
                    if WalletEnvironment.activeWalletId(for: kind) == deletion.walletId {
                        WalletEnvironment.setActiveWalletId(nil, for: kind)
                    }
                }
            } catch {
                await shutDownTemporaryManagers()
                throw error
            }
            await shutDownTemporaryManagers()
        }

        let remaining = Set(try storage.listWalletIdsWithMnemonic())
        guard walletIds.values.allSatisfy({ !remaining.contains($0) }) else {
            throw SwiftDashSDKWalletDeletionError.walletDeletionIncomplete
        }

        // Last: the wallet is gone, and a failure here is repeated by the reconciler and never fails the removal.
        await DashSpendRepositoryFactory.shared.cardsRelayOrderReconciler
            .deleteOrders(ofWallets: Set(walletIds.values))
    }

    /// What the Keychain holds once per wallet, for the deletion that has no
    /// SDK manager to do it: the key that wraps the wallet's key exchange
    /// secrets, its metadata and its mnemonic. The mnemonic goes last, so it
    /// stays available for a retry.
    static func deleteSharedSecrets(of walletId: Data) throws {
        let storage = WalletStorage()
        try KeychainKeyExchangeWrappingKeyStorage().deleteWrappingKey(walletId: walletId)
        try storage.deleteMetadata(for: walletId)
        try storage.deleteMnemonic(for: walletId)
    }

    /// The full wipe's reset of the app stores kept in UserDefaults. These
    /// stores use UserDefaults + locks and are safe on the wipe queue. The
    /// retired CrowdNode keys go here too, so a wipe doesn't depend on the
    /// activation cleanup having run.
    static func resetUserDefaultsStoresForWipe() {
        RetiredCrowdNodeDefaults.removeAll(from: .standard)
        CoinJoinRecovery.shared.resetForWipe()
        CoinJoinWithdrawalStore.shared.resetForWipe()
        ShieldedWithdrawalStore.shared.resetForWipe()
        AssetLockProbeStore.shared.resetForWipe()
        AssetLockFailureStore.shared.resetForWipe()
        ExternalAssetLockRecords.shared.resetForWipe()
        DashConnectStores.removeAllWallets(in: .standard)
        SPVChainResyncMarker.resetForWipe()
#if DASHPAY
        ContactNameHints.removeAll(from: .standard)
#endif
    }

    /// Full per-wallet SwiftDashSDK deletion of a single wallet: the Rust
    /// manager state + this wallet's SwiftData rows and Keychain mnemonic via
    /// `PlatformWalletManager.deleteWallet(walletId:)`. Before it, while a
    /// failure still leaves the wallet for a retry, the wallet's pending
    /// invitation and its credit-send History rows on `scope` are erased; the
    /// rest of the app-side cleanup runs only after the SDK operation
    /// succeeds. On failure the error is propagated and no further
    /// destructive cleanup runs.
    ///
    /// The single per-wallet deletion primitive shared by the full wipe
    /// (`deleteWalletsFromSDK`) and the Wallets screen's per-wallet Remove
    /// flow (`WalletsViewModel`) — one body, not a copy on each side
    /// (guardrail #1). Callers own their own registry/runtime bookkeeping
    /// (the wipe tears the runtime down; the remove flow rebinds via
    /// `switchWallet` before deleting the active wallet).
    @MainActor
    static func deleteWalletFromSDK(
        _ walletId: Data,
        deleteWallet: (@MainActor (Data) throws -> Void)? = nil,
        clearAppState: (@MainActor (Data) -> Void)? = nil,
        keepsWalletOnAnotherScope: Bool = false,
        leavesDashConnectToWipe: Bool = false,
        scope: String,
        drainStore: CoreShieldedDrainFileStore = CoreShieldedDrainFileStore(),
        platformActivity: PlatformAddressActivityDAO = .shared,
        transactionMetadata: TransactionMetadataDAOImpl = .shared,
        creditSends: CreditSendActivityDAO = .shared
    ) throws {
        let deleteWallet = deleteWallet ?? { walletId in
            guard let manager = SwiftDashSDKHost.shared.manager else {
                throw SwiftDashSDKWalletDeletionError.managerUnavailable
            }
            try manager.deleteWallet(walletId: walletId)
        }

#if DASHPAY
        // First, while a failure still leaves the wallet intact for a retry:
        // a pending invitation held for this wallet carries a voucher key.
        let removedWalletHex = walletId.hexEncodedString()
        guard PendingInvitationStore.shared.removeAll(walletIdHex: removedWalletHex) else {
            logger.error("a pending DashPay invitation of the wallet could not be deleted; refusing the removal")
            throw SwiftDashSDKWalletDeletionError.walletDeletionIncomplete
        }
#endif

        // Also before the SDK deletion, fail-closed like the full wipe:
        // History's record of the wallet's Platform and identity sends on this
        // scope. A delete that fails refuses the removal with nothing
        // destroyed, so it can be retried; an SDK deletion that then fails
        // leaves the wallet without those rows. Inside the full wipe
        // (`leavesDashConnectToWipe`) the wipe erased every row first, so a
        // failure here is logged and does not fail the wipe.
        do {
            try creditSends.delete(walletId: walletId, scope: scope)
        } catch {
            DWLogger.log(
                "Wallet removal: credit-send history not erased scope=\(scope) "
                    + "error=\(AppLogMessage.errorSummary(error))")
            if !leavesDashConnectToWipe {
                throw SwiftDashSDKWalletDeletionError.walletDeletionIncomplete
            }
        }

        // Then, still before the SDK deletion: the Platform payments recorded
        // for the wallet and the balances they were measured from. Left
        // behind, the rows would come back with the phrase, and nothing
        // could retry the delete once the wallet is gone. A delete that fails
        // refuses the removal, for a retry. If the SDK deletion below then
        // fails, the wallet stays without them and its next finished sync pass
        // is the new baseline. One wallet id covers every devnet scope it has
        // rows in, so a store-only sweep of one scope leaves them to the
        // deletion that removes the wallet itself.
        if !keepsWalletOnAnotherScope {
            guard platformActivity.deleteAll(walletId: walletId) else {
                logger.error("the wallet's Platform activity could not be deleted; refusing the removal")
                throw SwiftDashSDKWalletDeletionError.walletDeletionIncomplete
            }
        }

        do {
            try deleteWallet(walletId)
        } catch {
            logger.error("deleteWallet failed: \(error)")
            throw error
        }

        // Clear this wallet's per-wallet app-side state that lives outside the
        // SDK/SwiftData/Keychain teardown above: the retired CrowdNode keys
        // and the CoinJoin and shielded withdrawal tag sets are UserDefaults,
        // keyed by walletId hex.
        // Done here (not in the UI) so BOTH the per-wallet Remove flow and the
        // full wipe's per-wallet loop clear them — one shared deletion primitive
        // (guardrail #1). Hex must match `WalletEnvironment.activeWalletIdHex`
        // (lowercase, %02x). Idempotent; UserDefaults-only, so thread-agnostic.
        if let clearAppState {
            clearAppState(walletId)
        } else {
            let walletIdHex = walletId.map { String(format: "%02x", $0) }.joined()
            RetiredCrowdNodeDefaults.removePerWalletKeys(forWalletIdHex: walletIdHex)
            CoinJoinWithdrawalStore.shared.clearForWallet(walletIdHex: walletIdHex)
            ShieldedWithdrawalStore.shared.clearForWallet(walletIdHex: walletIdHex)
            // The full wipe can continue after another scope's deletion fails.
            // Clear only this successfully deleted scope, regardless of order.
            // A failure does not fail the removal: the SDK deletion above has
            // committed, so a retry finds nothing to delete and never gets
            // back here. The leftover marker names an operation the SDK no
            // longer records, and its first status read returns `notSent`,
            // which removes it. The full wipe clears the whole directory and
            // fails until that succeeds.
            do { try drainStore.clear(context: .init(walletId: walletId, networkScope: scope)) }
            catch {
                logger.error(
                    "Core drain marker cleanup failed: \(error)")
            }
            AssetLockProbeStore.shared.clearForWallet(walletIdHex: walletIdHex)
            // DashConnect connection history, intents and legacy grants of
            // the wallet on every network scope. One wallet id covers every
            // devnet scope, so a store-only sweep of one scope leaves them
            // to the deletion that removes the wallet itself. The full wipe
            // (`leavesDashConnectToWipe`) goes on after a scope's deletion
            // fails, so it leaves them to its commit point, which removes
            // them only once every deletion succeeded. Local only: the keys
            // given on Platform stay.
            if !keepsWalletOnAnotherScope && !leavesDashConnectToWipe {
                DashConnectStores.removeAll(walletIdHex: walletIdHex, in: .standard)
            }
            // One wallet id covers every devnet scope it has rows in, so
            // only the rebuild pending on the scope whose rows were just
            // deleted is dropped; the wallet's other scopes keep theirs.
            SPVChainStoreRebuild.finish(walletIds: [walletId], scope: scope)
        }

        // Per-wallet identity bookkeeping, not app-state cleanup: it runs on
        // every deletion regardless of the injected `clearAppState` seam.
        // walletIds are deterministic per mnemonic+network, so the same
        // phrase re-imported later must inherit neither the generated-wallet
        // marker (a short probe budget on an imported seed) nor this
        // wallet's settled identity-recovery context (a backstop that never
        // runs).
        GeneratedWalletIdentityMarker.clear(walletId: walletId)
        // Nor its tax categories and memos. Only now: the user set them, so a
        // removal that failed above must leave them.
        if !keepsWalletOnAnotherScope {
            transactionMetadata.removeWallet(walletId)
        }
#if DASHPAY
        // Nor its username registration reports (in-flight, completed, lost,
        // failed instant name) and form drafts, which would resurface under
        // the same keys. One wallet id covers every devnet scope it has rows
        // in, so a store-only sweep of one scope leaves them to the deletion
        // that removes the wallet itself.
        if !keepsWalletOnAnotherScope {
            UsernamePrefs.clearRegistrationRecords(walletIdHex: walletId.hexEncodedString())
        }
        DWSameSeedIdentityRecoveryCoordinator.shared.forgetWallet(walletId: walletId)
#endif
    }
}
