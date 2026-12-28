//
//  UnconfirmedTransactionRemover.swift
//  DashWallet
//
//  Removes never-accepted transactions from local wallet state. Two
//  entry points share the surgery:
//  - `remove(txidWire:)` — the tx-detail "Remove if Not on Network"
//    action for one stuck transaction (a parked asset lock, or any
//    network-dropped send such as a stalled CoinJoin sweep chunk);
//    explorer-checked per the rails below.
//  - `dropAllUnconfirmedAndRescan()` — the Core Sync screen's bulk
//    variant over every mempool-context row of the active wallet; it
//    skips the per-tx explorer check and relies on the filter rescan
//    to restore anything that was actually on-chain.
//
//  There is no removal API at any FFI layer (verified against the
//  pinned rust-dashcore/platform revs: key-wallet has no
//  reorg/rollback/remove path at all, and `untrack_asset_lock` is
//  `pub(crate)` + Built-only). What DOES exist is the restore path:
//  on wallet load the Rust side rehydrates its entire core state from
//  the SwiftData rows (`loadWalletList` → UTXO/tx-record restore
//  buffers), and `spent_outpoints` is documented as "rebuilt from
//  `transactions` during deserialization". So removal is performed on
//  the persistence layer — delete the transaction row, un-mark the
//  TXOs it spent, drop its asset-lock bookmark — followed by a full
//  runtime reload, after which the Rust wallet has never heard of the
//  transaction and its inputs are spendable again.
//  TODO(sdk-remove-tx): replace the persistence surgery with a
//  first-class SDK call once one exists upstream.
//
//  Ordered safety rails:
//    1. The row must exist locally and be unconfirmed (mempool
//       context, no block) — an IS/CL-locked or mined tx is never
//       touched.
//    2. A block explorer is consulted first; if it KNOWS the tx, the
//       removal is refused (the wallet just needs to catch up). If
//       the explorer can't be reached, the removal is refused too —
//       "if not on Blockchain" is a checked claim, never a guess.
//    3. After the reload, the wallet's compact-filter checkpoint is
//       rewound past the transaction's first-seen time
//       (`spvRescanFilters`), so if the explorer was wrong the
//       rescan re-discovers the transaction on-chain and restores it.
//
//  dashpay + dashwallet targets.
//

import Foundation
import SwiftDashSDK
import SwiftData

@MainActor
struct UnconfirmedTransactionRemover {

    private static let logger = AppLogger(category: "swift-sdk-migration.unconfirmed-tx-remover")

    /// What the removal achieved beyond deleting the rows. The rows are gone
    /// in every case; the cases differ in how much of the recovery path behind
    /// them ran, so a caller never has to claim more than actually happened.
    enum RemovalOutcome {
        /// Runtime reloaded and the recovery filter rescan is running.
        case rescanArmed
        /// Runtime reloaded, but the rescan did not arm (no chain tip to
        /// anchor on, or the arm threw). Rescan Filters still works.
        case rescanUnavailable
        /// The reload took Core down and it did not come back — a Core start
        /// failure, which `refresh` still answers with `fullReset`. A Platform
        /// outage alone no longer lands here: it is contained and leaves SPV
        /// running. Rescan Filters refuses while SPV is stopped, so this case
        /// must NOT point the user at it.
        case runtimeStopped
    }

    enum RemovalError: LocalizedError {
        case notReady
        case transactionNotFound
        case confirmedLocally
        case transactionOnChain
        case verificationUnavailable
        /// A transfer is building or consuming an asset lock. A removal
        /// reloads the wallet runtime, which would stop that transfer's SDK
        /// call, so no removal runs meanwhile.
        case transferInProgress
        /// Another removal is still reloading the wallet runtime.
        case removalInProgress

        var errorDescription: String? {
            switch self {
            case .notReady:
                return String(localized: "Wallet is not ready",
                    comment: "Transaction details › Remove transaction: error when the wallet is not loaded yet, so the action cannot run.")
            case .transactionNotFound:
                return String(localized: "This transaction is not in the local wallet.", comment: "Remove never-accepted transaction: no local row")
            case .confirmedLocally:
                return String(localized: "This transaction is confirmed and can't be removed.", comment: "Remove never-accepted transaction: local state says it's on-chain")
            case .transactionOnChain:
                return String(localized: "Transaction is known to the network", comment: "Remove never-accepted transaction: refused because the explorer found it")
            case .verificationUnavailable:
                return String(localized: "Couldn't reach a block explorer to verify the transaction isn't on the blockchain. Check your connection and try again.", comment: "Remove never-accepted transaction: explorer unreachable")
            case .transferInProgress:
                return String(localized: "A transfer is still in progress. Try again when it has finished, or restart the app if it never does.", comment: "Remove never-accepted transaction: refused while a transfer is running")
            case .removalInProgress:
                return ShieldedAssetLocksInFlight.walletReloadingMessage
            }
        }
    }

    /// Minimum compact-filter rescan window, in blocks (~2.5 min each):
    /// at least ~30 hours even for a fresh transaction. There is no
    /// maximum — recovery depth is uncapped and reaches back past the
    /// oldest removed transaction's first appearance, bounded only by
    /// the SDK's wallet birth-height / stored-chain-data floors.
    private static let minRescanBlocks: UInt32 = 720
    /// Extra rewind margin below the transaction's first-seen height
    /// estimate (~1 day), covering clock skew and variable block times.
    private static let rescanMarginBlocks: UInt32 = 576

    /// - Returns: how far past the row deletion the removal got. Anything
    ///   other than `.rescanArmed` means the safety net didn't start, and
    ///   `.runtimeStopped` additionally means the wallet runtime is down —
    ///   the caller must say so rather than pointing at Rescan Filters,
    ///   which refuses while SPV is stopped.
    @discardableResult
    func remove(txidWire: Data) async throws -> RemovalOutcome {
        guard let container = SwiftDashSDKHost.shared.modelContainer,
              let network = WalletEnvironment.network,
              let walletId = WalletEnvironment.activeWalletId(for: WalletEnvironment.networkKind) else {
            throw RemovalError.notReady
        }
        let displayTxid = Transaction.displayHex(txidWire)

        // 1. Local sanity — refuse anything the local store believes is
        //    past the mempool (context 0 = mempool; 1…3 = IS/inBlock/CL).
        let context = container.mainContext
        var descriptor = FetchDescriptor<PersistentTransaction>(
            predicate: #Predicate { $0.txid == txidWire })
        descriptor.fetchLimit = 1
        guard let row = try context.fetch(descriptor).first else {
            throw RemovalError.transactionNotFound
        }
        guard row.context == 0, row.blockHeight == 0 else {
            throw RemovalError.confirmedLocally
        }
        // Refused early, before the explorer is asked, by the same rule the
        // admission below applies.
        if let refusal = Self.refusal(ShieldedAssetLocksInFlight.shared.removalAdmission) {
            throw refusal
        }

        // 2. The claim in the button title is checked, not assumed: a
        //    transaction the explorer knows (mempool or mined) is never
        //    removed, and an unreachable explorer refuses the removal.
        if try await Self.explorerKnowsTransaction(displayTxid: displayTxid, network: network) {
            Self.logger.notice("🗑️ TX-REMOVE :: refused — explorer reports \(displayTxid, privacy: .public) on the network")
            throw RemovalError.transactionOnChain
        }

        // 3. The explorer check suspended the main actor, so nothing from
        //    step 1 is trusted anymore: a filter match can have confirmed
        //    the transaction, or the active wallet can have switched.
        //    Re-resolve and re-validate everything before touching rows.
        guard WalletEnvironment.activeWalletId(for: WalletEnvironment.networkKind) == walletId else {
            throw RemovalError.notReady
        }
        guard let freshRow = try context.fetch(descriptor).first else {
            throw RemovalError.transactionNotFound
        }
        guard freshRow.context == 0, freshRow.blockHeight == 0 else {
            throw RemovalError.confirmedLocally
        }
        guard SwiftDashSDKWalletSource.isWalletMember(freshRow, walletId: walletId) else {
            throw RemovalError.transactionNotFound
        }
        // A transfer or another removal may have started while the explorer
        // was asked. From here until the reload has finished no registry
        // transfer may start (see `ShieldedAssetLocksInFlight.beginRemoval`).
        try Self.admitRemoval()
        defer { ShieldedAssetLocksInFlight.shared.endRemoval() }
        let firstSeen: UInt64 = freshRow.firstSeen

        // 4. Persistence surgery, then the shared reload + rescan +
        //    cache-refresh tail.
        Self.excise(freshRow, in: context)
        try Self.deleteAssetLockBookmarks(forDisplayTxids: [displayTxid], walletId: walletId, in: context)
        try context.save()
        Self.logger.notice("🗑️ TX-REMOVE :: deleted \(displayTxid, privacy: .public)")

        return await Self.finishRemoval(
            txidsWire: [txidWire], walletId: walletId, oldestFirstSeen: firstSeen)
    }

    /// Bulk diagnostic for the Core Sync screen: drop EVERY unconfirmed
    /// (mempool-context, no block) transaction of the active wallet, free
    /// the TXOs they tried to spend, and rescan recent filters back past
    /// the oldest dropped transaction. Unlike `remove(txidWire:)` there is
    /// no per-transaction explorer check — the rescan is the safety rail:
    /// a dropped transaction that IS on the blockchain is re-matched and
    /// restored by it. Nothing is sent to the network.
    ///
    /// - Returns: how many transactions were dropped (0 = nothing to drop;
    ///   no reload or rescan runs, so the outcome is `.rescanUnavailable`),
    ///   and how far the removal tail got. `.runtimeStopped` after a
    ///   non-zero drop means the wallet runtime is down, so the caller must
    ///   not offer Rescan Filters as the remedy.
    func dropAllUnconfirmedAndRescan() async throws -> (dropped: Int, outcome: RemovalOutcome) {
        guard let container = SwiftDashSDKHost.shared.modelContainer,
              let walletId = WalletEnvironment.activeWalletId(for: WalletEnvironment.networkKind) else {
            throw RemovalError.notReady
        }
        // The reload below would stop a running transfer's SDK call, and its
        // lock's transaction is among the mempool-context rows dropped here.
        // Until the reload has finished no registry transfer may start (see
        // `ShieldedAssetLocksInFlight.beginRemoval`).
        try Self.admitRemoval()
        defer { ShieldedAssetLocksInFlight.shared.endRemoval() }
        let context = container.mainContext
        let rows = try Self.unconfirmedRows(in: context, walletId: walletId)
        guard !rows.isEmpty else { return (dropped: 0, outcome: .rescanUnavailable) }

        var oldestFirstSeen = UInt64.max
        var displayTxids: [String] = []
        var txidsWire: [Data] = []
        for row in rows {
            oldestFirstSeen = min(oldestFirstSeen, row.firstSeen)
            displayTxids.append(Transaction.displayHex(row.txid))
            txidsWire.append(row.txid)
            Self.excise(row, in: context)
        }
        try Self.deleteAssetLockBookmarks(forDisplayTxids: displayTxids, walletId: walletId, in: context)
        try context.save()
        Self.logger.notice("🗑️ TX-REMOVE :: bulk-dropped \(rows.count, privacy: .public) unconfirmed tx(s): \(displayTxids.joined(separator: ","), privacy: .public)")

        let outcome = await Self.finishRemoval(
            txidsWire: txidsWire, walletId: walletId, oldestFirstSeen: oldestFirstSeen)
        return (dropped: rows.count, outcome: outcome)
    }

    /// Holds the runtime reload for this removal (`beginRemoval`); the
    /// caller releases it with `endRemoval` once the reload has finished.
    private static func admitRemoval() throws {
        if let refusal = refusal(ShieldedAssetLocksInFlight.shared.beginRemoval()) {
            throw refusal
        }
    }

    private static func refusal(_ admission: ShieldedAssetLocksInFlight.RemovalAdmission) -> RemovalError? {
        switch admission {
        case .admitted: return nil
        case .transferActive: return .transferInProgress
        case .removalHeld: return .removalInProgress
        }
    }

    /// The active wallet's unconfirmed (mempool-context, no block) rows —
    /// exactly what `dropAllUnconfirmedAndRescan` would remove. Membership
    /// is relationship-based (`SwiftDashSDKWalletSource.isWalletMember`),
    /// so call on the main context's thread.
    static func unconfirmedRows(in context: ModelContext, walletId: Data) throws -> [PersistentTransaction] {
        try context.fetch(FetchDescriptor<PersistentTransaction>(
            predicate: #Predicate { $0.context == 0 && $0.blockHeight == 0 }))
            .filter { SwiftDashSDKWalletSource.isWalletMember($0, walletId: walletId) }
    }

    /// Count variant of `unconfirmedRows` for UI display; 0 when no wallet
    /// is bound or the fetch fails.
    static func unconfirmedCount() -> Int {
        guard let container = SwiftDashSDKHost.shared.modelContainer,
              let walletId = WalletEnvironment.activeWalletId(for: WalletEnvironment.networkKind) else {
            return 0
        }
        return (try? unconfirmedRows(in: container.mainContext, walletId: walletId).count) ?? 0
    }

    /// Persistence surgery for one row. Inputs first: the `.nullify`
    /// inverse on `PersistentTransaction.inputs` only clears the
    /// relationship — the denormalized `isSpent` column must be flipped
    /// explicitly or the restore buffer would keep excluding these TXOs
    /// from the spendable set. Deleting the row then cascades its own
    /// outputs and unresolved pending-input placeholders. The caller
    /// saves the context.
    private static func excise(_ row: PersistentTransaction, in context: ModelContext) {
        for spent in row.inputs {
            spent.isSpent = false
            spent.spendingTransaction = nil
            spent.spendingInputIndex = nil
            spent.lastUpdated = Date()
        }
        context.delete(row)
    }

    /// Delete the asset-lock bookmarks (any vout of the given txids): the
    /// rows that make launch-time recovery re-track and re-broadcast a
    /// lock. Tiny table — fetch by wallet and filter in Swift, same as
    /// ShieldedTxLookup. The caller saves the context.
    private static func deleteAssetLockBookmarks(
        forDisplayTxids displayTxids: [String], walletId: Data, in context: ModelContext
    ) throws {
        let prefixes = displayTxids.map { $0.lowercased() + ":" }
        let locks = try context.fetch(FetchDescriptor<PersistentAssetLock>(
            predicate: PersistentAssetLock.predicate(walletId: walletId)))
        for lock in locks {
            let outPoint = lock.outPointHex.lowercased()
            if prefixes.contains(where: { outPoint.hasPrefix($0) }) {
                context.delete(lock)
            }
        }
    }

    /// Shared removal tail, after the rows are deleted and saved:
    /// app-side metadata cleanup, full runtime reload, filter rescan,
    /// and cache refresh. The rescan is the recovery step that restores a
    /// wrongly-removed on-chain transaction, so anything short of
    /// `.rescanArmed` is surfaced instead of claiming a complete recovery.
    private static func finishRemoval(
        txidsWire: [Data], walletId: Data, oldestFirstSeen: UInt64
    ) async -> RemovalOutcome {
        // App-side metadata (tax category override) this wallet keeps under
        // the same hash — a fresh install knows nothing about a removed tx.
        // A row from before wallets were told apart stays: another wallet
        // that holds the transaction may still read it.
        for txidWire in txidsWire {
            TransactionMetadataDAOImpl.shared.delete(dto: TransactionMetadata(txHash: txidWire, walletId: walletId))
        }

        // How deep the recovery rescan reaches is decided HERE, before the
        // reload, because the reload stops SPV and `resetPublishedState`
        // zeroes the coordinator's `tipHeight`; the restarted client only
        // re-seeds it on a later progress tick, so a post-reload read finds 0
        // and arms nothing. Anchoring on the pre-reload tip is the safe
        // direction — the tip only advances, so the older value rewinds
        // deeper, never shallower.
        //
        // The window reaches back past the OLDEST removed transaction's first
        // appearance — uncapped in depth, because this is the step that
        // restores a removed tx that actually IS mined (the bulk path never
        // explorer-checked, and the single path's explorer can be wrong). The
        // SDK floors the rescan at the wallet's birth height and the locally
        // stored chain data; a row with no usable first-seen time rescans from
        // the floor.
        let tip = SwiftDashSDKSPVCoordinator.shared.tipHeight
        let rescanFromHeight: UInt32? = {
            guard tip > 0 else { return nil }
            let ageSeconds = max(0, Date().timeIntervalSince1970 - TimeInterval(oldestFirstSeen))
            let ageBlocks = UInt32(clamping: Int(ageSeconds / 150)) + rescanMarginBlocks
            let blocksBack = max(minRescanBlocks, ageBlocks)
            return tip > blocksBack ? tip - blocksBack : 1
        }()

        // Full runtime reload — the same serialized stop → load → start
        // lifecycle a network switch runs. The reloaded Rust wallet
        // rebuilds its tx set, UTXOs and spent_outpoints from the rows as
        // they now are, and dash-spv's mempool tracker (which kept
        // rebroadcasting) restarts without the removed transactions.
        await SwiftDashSDKWalletRuntime.shared.reloadAfterWalletRowsChanged()

        // Did the reload actually bring Core back? Core readiness is the right
        // question, not full readiness: the rows are already deleted and stay
        // deleted, and what this decides is which remedy the caller can
        // honestly offer — Rescan Filters refuses while SPV is stopped, and
        // cares about nothing else. `refresh` now contains a Platform start
        // failure instead of running `fullReset`, so a Platform outage, which
        // has nothing to do with the Core-side row the user just repaired,
        // leaves SPV running and the rescan armable. Asking `isRuntimeReady`
        // here would report the wallet stopped and withhold the rescan that
        // this type calls the only on-chain safety check the dropped
        // transactions ever get.
        let runtimeReady = WalletEnvironment.network
            .map { SwiftDashSDKWalletRuntime.shared.isCoreRuntimeReady(for: $0) } ?? false

        let outcome: RemovalOutcome
        if !runtimeReady {
            outcome = .runtimeStopped
            logger.error("🗑️ TX-REMOVE :: runtime did not come back after the reload — rows deleted, wallet stopped")
        } else if let fromHeight = rescanFromHeight, let manager = SwiftDashSDKHost.shared.manager {
            // Rewind the compact-filter checkpoint on the manager the reload
            // just built — the previous instance died with the old runtime.
            do {
                try manager.spvRescanFilters(walletId: walletId, fromHeight: fromHeight)
                outcome = .rescanArmed
                logger.notice("🗑️ TX-REMOVE :: filter rescan armed from height \(fromHeight, privacy: .public) (tip \(tip, privacy: .public))")
            } catch {
                outcome = .rescanUnavailable
                logger.error("🗑️ TX-REMOVE :: filter rescan arm failed: \(error)")
            }
        } else if rescanFromHeight == nil {
            outcome = .rescanUnavailable
            logger.error("🗑️ TX-REMOVE :: filter rescan skipped — no chain tip when the removal started")
        } else {
            outcome = .rescanUnavailable
            logger.error("🗑️ TX-REMOVE :: filter rescan skipped — no manager after the reload")
        }

        // App caches that mirror the deleted rows.
        ShieldedTxLookup.shared.resetCachedAnswers()
        await ShieldedTxLookup.shared.refresh(reason: "transaction-removal-completed")
        return outcome
    }

    /// One GET against the network's Insight API. 200 = the explorer
    /// knows the tx (mempool or mined); 404 = it doesn't; anything else
    /// (including transport failure) refuses the removal rather than
    /// guessing.
    private static func explorerKnowsTransaction(displayTxid: String, network: Network) async throws -> Bool {
        guard let result = await InsightExplorerAPI.transaction(displayTxid: displayTxid, network: network) else {
            throw RemovalError.verificationUnavailable
        }
        switch result.statusCode {
        case 200: return true
        case 404: return false
        default: throw RemovalError.verificationUnavailable
        }
    }
}
