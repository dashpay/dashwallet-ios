//
//  CoinJoinMoveFundsViewModel.swift
//  DashWallet
//
//  Stage machine behind `CoinJoinMoveFundsSheet` — the post-migration
//  "move your mixed coins" flow. The user picks between
//
//   - Dash Wallet balance — the existing one-hop sweep
//     (`WalletSendService.sweepCoinJoin`), and
//   - Shielded balance — a single CoinJoin-drain asset lock
//     (`ShieldedTransferCoordinator.performAssetLock(funding: .coinJoinDrain)`):
//     every mixed-coin UTXO funds the Type 18 lock directly and the shielded
//     pool receives `lock_value - pool_fee` — no transparent intermediate hop.
//     An asset lock may spend at most 100 inputs (Core / Platform), and its
//     shield transition with an InstantSend proof outgrows Platform's size
//     limit from about 65, so an account holding more than 50 first has its
//     final UTXOs consolidated onto one fresh address of its own CoinJoin
//     account (`CoinJoinShieldPlanner`), one round per attempt, and the drain
//     runs once few enough UTXOs are left and final. Over 50 with 50 or more
//     not final yet stops the move until fewer than 50 are pending.
//
//  Failure posture of the shielded flow: a committed asset lock is resumed on
//  its exact outpoint via `resumeAssetLock` (mirroring the internal transfer
//  confirm sheet's "Try again"); a stuck lock that survives the session is
//  picked up by the home tx list's `ShieldedRecoverySheet` on the next
//  launch. A pre-broadcast failure moves nothing — the coins stay in the
//  CoinJoin account and the popup / Settings / Tools surfaces keep offering
//  the move. The consolidation never leaves the CoinJoin account either: if
//  the app dies, or the drain fails, after a consolidation broadcast, the
//  coins sit on fewer CoinJoin UTXOs and the next attempt plans from them —
//  a drain once few enough are left, another round otherwise.
//

import Combine
import Foundation

private let logger = AppLogger(category: "coinjoin-move-funds-view-model")

@MainActor
final class CoinJoinMoveFundsViewModel: ObservableObject {

    enum Destination: Equatable {
        case wallet
        case shielded
    }

    enum Stage: Equatable {
        /// Destination choice screen.
        case choice
        /// BIP44 sweep in flight.
        case movingToWallet
        /// CoinJoin-drain asset lock in flight; progress detail comes from
        /// `coordinator.phase`.
        case shielding
        case success(Destination)
        /// Shield broadcast accepted but unconfirmed — terminal, non-retryable
        /// (see `ShieldedTransferCoordinator.Phase.submittedUnconfirmed`).
        case submittedUnconfirmed
        /// `destination` picks the retry path: a failed wallet sweep retries
        /// the sweep, a failed shielded flow retries (or resumes) the drain
        /// asset lock. Nil offers no retry: a wallet sweep whose outcome is
        /// unknown may still land.
        case failed(message: String, destination: Destination?)
    }

    @Published private(set) var stage: Stage = .choice

    /// Progress of the steps that run before the coordinator's asset lock
    /// when the CoinJoin account cannot be drained as it stands (more than
    /// `CoinJoinShieldPlanner.consolidationThreshold` UTXOs, or some not final
    /// yet). Nil on the direct path, whose checklist is unchanged.
    enum Preparation: Equatable {
        case authorizing
        case preparingCoins
        /// Preparation finished; the coordinator's phase drives the rest.
        case done
    }

    @Published private(set) var preparation: Preparation?

    /// Active row of the prepared path's five-step checklist (Authorizing,
    /// Preparing your coins, Locking funds, Generating proof, Broadcasting);
    /// nil renders every row pending.
    var preparedChecklistIndex: Int? {
        Self.preparedChecklistIndex(preparation: preparation, phase: coordinator.phase)
    }

    nonisolated static func preparedChecklistIndex(
        preparation: Preparation?, phase: ShieldedTransferCoordinator.Phase
    ) -> Int? {
        switch preparation {
        case nil: return nil
        case .authorizing?: return 0
        case .preparingCoins?: return 1
        case .done?:
            switch phase {
            // `.signing` is the coordinator's preauthorized pass-through.
            case .idle, .signing, .locking: return 2
            case .proving: return 3
            case .broadcasting: return 4
            case .success: return 5
            case .failed, .submittedUnconfirmed: return nil
            }
        }
    }

    /// CoinJoin balance snapshot at presentation time — the sweep zeroes the
    /// live balance mid-flow, but the sheet keeps showing what's being moved.
    let amountDuffs: UInt64

    /// The coins, fee and payout of the move to the Dash Wallet balance, read
    /// when the choice is shown; nil when the coins could not be read. The
    /// move spends exactly these coins.
    @Published private(set) var walletMoveQuote: CoinJoinMoveDestinationPolicy.MoveQuote?

    var walletMoveText: String { CoinJoinMoveDestinationPolicy.transparentMoveText(walletMoveQuote) }
    var canMoveToWallet: Bool { walletMoveQuote?.canMove ?? false }

    let coordinator = ShieldedTransferCoordinator()

    /// The wallet and network the sheet was opened for (its `amountDuffs`
    /// is that wallet's CoinJoin balance). Every Shielded attempt and retry
    /// is pinned to it: a switch while the sheet is up stops the move.
    private let binding = SwiftDashSDKTransactionSender.CoinJoinWalletBinding.current()

    /// Whether this attempt broadcast (or may have broadcast) a
    /// consolidation, so the coins can sit mid-preparation when it stops.
    private var consolidationSent = false

    /// The committed asset lock a retry must resume, kept here because
    /// `coordinator.reset()` clears the coordinator's copy. A failed resume
    /// does not prove the lock consumed, so only `.success` or
    /// `.submittedUnconfirmed` (the shield was submitted) clears it; until
    /// then every retry resumes it, never a fresh drain.
    private var unresumedLock: ShieldedAssetLocksInFlight.OutPoint?

    /// Wire-order txids of this sheet's consolidations whose broadcast outcome
    /// was unknown (they may have reached peers). No new attempt plans until
    /// each one's output is in the CoinJoin account — evidence the wallet
    /// applied it and so shows its inputs as spent. The output stays until a
    /// drain spends it, unlike the transaction record, which the SDK drops
    /// once it is chainlocked.
    private var unobservedConsolidationTxids: [Data] = []

    private var cancellables = Set<AnyCancellable>()

    init(amountDuffs: UInt64) {
        self.amountDuffs = amountDuffs
        self.walletMoveQuote = binding.flatMap { binding in
            SwiftDashSDKWalletSource.onMain { SwiftDashSDKTransactionSender.coinJoinMoveQuote(expecting: binding) }
        }
        // The step checklist reads `coordinator.phase` — republish its
        // changes so SwiftUI re-renders while `stage` itself is stable.
        coordinator.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
    }

    /// The committed asset lock a retry resumes: the coordinator's, or the
    /// one kept across its resets. After a terminal `.success` it still names
    /// the lock that was spent; only the stages before it read this.
    private var committedLock: ShieldedAssetLocksInFlight.OutPoint? {
        coordinator.lastAssetLockOutPoint ?? unresumedLock
    }

    private var hasCommittedLock: Bool { committedLock != nil }

    /// The coordinator stopped at a cancelled PIN prompt, read from its
    /// failure rather than from the text it shows.
    private var coordinatorAuthWasCancelled: Bool {
        guard case .failed = coordinator.phase,
              case ShieldedTransferCoordinator.CoordinatorError.authCancelled? =
                coordinator.lastFailure as? ShieldedTransferCoordinator.CoordinatorError
        else { return false }
        return true
    }

    /// The move's result is unknown but its asset lock is recorded: resuming
    /// it continues this move and cannot pay twice.
    var canResumeUnconfirmedMove: Bool {
        stage == .submittedUnconfirmed && hasCommittedLock && !lockContextGone
            && (coordinator.canResumeUnconfirmedAssetLock || resumeOfUnconfirmedStopped)
    }

    /// A Resume from the unknown-result screen stopped (a cancelled PIN, a
    /// refusal that left the lock held): the first result is still unknown
    /// and the lock is still the way on.
    @Published private var resumeOfUnconfirmedStopped = false
    /// The lock's wallet is no longer the active one: that wallet's recovery
    /// owns it, so this sheet offers no Resume or Try again for it.
    @Published private var lockContextGone = false

    /// `coordinator.reset()` that keeps a committed lock for the retry: the
    /// reset clears the coordinator's copy of the outpoint.
    private func resetCoordinator() {
        unresumedLock = committedLock
        coordinator.reset()
    }

    /// Whether the stage on screen offers the Shielded retry its tap asks for.
    nonisolated static func offersRetry(stage: Stage, canResumeUnconfirmedMove: Bool) -> Bool {
        switch stage {
        case .submittedUnconfirmed: return canResumeUnconfirmedMove
        case .failed(_, let destination): return destination == .shielded
        case .choice, .movingToWallet, .shielding: return true
        // The lock was spent: nothing is left to resume.
        case .success: return false
        }
    }

    /// A fresh drain may follow only a failure Rust allows running again
    /// (`lastFailureMaySendAgain`: nothing was sent, and the call is
    /// retryable). This sheet has no confirmation step, so its Try again is
    /// the same payment run again.
    nonisolated static func mayMoveAfresh(phase: ShieldedTransferCoordinator.Phase, maySendAgain: Bool) -> Bool {
        switch phase {
        case .failed: return maySendAgain
        case .idle: return true
        case .signing, .locking, .proving, .broadcasting, .success, .submittedUnconfirmed: return false
        }
    }

    /// Where a cancelled PIN prompt leaves the sheet: the destination choice,
    /// or — while a committed lock waits for its resume — the Shielded retry,
    /// which resumes it.
    nonisolated static func stageAfterAuthCancel(committedLock: Bool) -> Stage {
        committedLock ? unresumedLockStage : .choice
    }

    /// The Shielded retry offered while a committed lock waits for its
    /// resume; its Try again resumes the lock.
    nonisolated static var unresumedLockStage: Stage {
        .failed(message: unresumedLockMessage, destination: .shielded)
    }

    var isInFlight: Bool {
        switch stage {
        case .movingToWallet, .shielding:
            return true
        default:
            return false
        }
    }

    // MARK: Actions

    /// Destination 1: the existing one-hop sweep into the spendable BIP44
    /// balance. Auth-cancel returns to the choice screen silently. Refused
    /// while this sheet holds a committed Shielded lock: that transfer is
    /// finished by resuming it, not by a sweep of what is left.
    func moveToWallet() async {
        guard !isInFlight else { return }
        guard !hasCommittedLock else {
            Self.logFailure("move to wallet — refused, a committed Shielded lock is not resumed yet")
            stage = Self.unresumedLockStage
            return
        }
        guard let quote = walletMoveQuote, quote.canMove else { return }
        stage = .movingToWallet
        do {
            _ = try await WalletSendService.shared.sweepCoinJoin(quote: quote)
            stage = .success(.wallet)
        } catch {
            if let message = WalletSendService.coinJoinSweepUserMessage(for: error) {
                Self.logFailure("move to wallet — sweep failed: \(WalletSendService.coinJoinSweepLogLine(for: error))")
                let retryable = WalletSendService.isCoinJoinSweepRetryable(error)
                stage = .failed(message: message, destination: retryable ? .wallet : nil)
            } else {
                stage = .choice
            }
        }
    }

    /// Back to the choice with a fresh quote for the move to the Dash Wallet
    /// balance, so a retry is confirmed for the coins that are left.
    func reviewWalletMoveAgain() {
        walletMoveQuote = binding.flatMap { binding in
            SwiftDashSDKWalletSource.onMain { SwiftDashSDKTransactionSender.coinJoinMoveQuote(expecting: binding) }
        }
        stage = .choice
    }

    /// Destination 2: one CoinJoin-drain asset lock — every mixed-coin UTXO
    /// funds the Type 18 lock directly (no transparent hop) and the shielded
    /// pool receives the drained value minus the pool fee.
    ///
    /// When the account holds more UTXOs than one drain may safely spend
    /// (`CoinJoinShieldPlanner.consolidationThreshold`), the final ones are
    /// first consolidated onto one fresh CoinJoin address, which can take
    /// more than one attempt (see `prepareCoinJoinInputs`). Either way the user is asked once, up front;
    /// the plan is made from the UTXO set read after the prompt, so coins that
    /// arrive while it is open are planned for, and the drain runs
    /// `preauthorized`. The move is pinned to `binding`: a wallet or network
    /// switch since the sheet opened stops it.
    func moveToShielded() async {
        guard !isInFlight else { return }
        // A committed lock is resumed, never followed by a second drain.
        if hasCommittedLock {
            preparation = nil
            await retryShielded()
            return
        }
        resumeOfUnconfirmedStopped = false
        lockContextGone = false
        stage = .shielding
        preparation = nil
        consolidationSent = false
        if let message = unobservedConsolidationRefusal() {
            stage = .failed(message: message, destination: .shielded)
            return
        }
        // A prior failed attempt leaves the coordinator terminal; reset so
        // `beginTransfer()` doesn't silently bail.
        if coordinator.phase != .idle {
            resetCoordinator()
        }

        // Read before the prompt only to choose the checklist, and to stop
        // without asking for the PIN when the move can't run anyway.
        let initial = Self.plan(expecting: binding)
        Self.log("move to Shielded — before authorization: \(initial.description)")
        guard initial.state != nil else {
            Self.logFailure("move to Shielded — CoinJoin UTXOs could not be read, or the active wallet changed; stopping")
            stage = .failed(message: Self.genericFailureMessage, destination: .shielded)
            return
        }
        if initial.needsPreparation {
            preparation = .authorizing
        }

        guard await authorizeShieldedMove() else { return }

        let current = Self.plan(expecting: binding)
        Self.log("move to Shielded — after authorization: \(current.description)")
        // An unreadable account must not fall through to the drain: the SDK
        // drain enumerates the account itself and could spend more inputs
        // than one asset lock may carry.
        guard let state = current.state else {
            Self.logFailure("move to Shielded — CoinJoin UTXOs could not be read, or the active wallet changed; stopping")
            preparation = nil
            stage = .failed(message: Self.genericFailureMessage, destination: .shielded)
            return
        }
        guard await prepareForDrain(needed: current.needsPreparation, from: state) else { return }
        await drainToShielded(expecting: state.binding)
    }

    /// Runs the preparation when `needed`, then marks a shown checklist done.
    /// False when the preparation stopped the move (the failure is shown).
    private func prepareForDrain(
        needed: Bool,
        from state: SwiftDashSDKTransactionSender.CoinJoinUtxoState
    ) async -> Bool {
        if needed {
            preparation = .preparingCoins
            if let message = await prepareCoinJoinInputs(state) {
                preparation = nil
                SwiftDashSDKWalletState.shared.refreshCoinJoinBalance()
                stage = .failed(message: message, destination: .shielded)
                return false
            }
        }
        if preparation != nil {
            preparation = .done
        }
        return true
    }

    /// The drain, once any preparation is done, and how it ended.
    private func drainToShielded(expecting pinned: SwiftDashSDKTransactionSender.CoinJoinWalletBinding) async {
        guard !Task.isCancelled else {
            Self.log("move to Shielded — cancelled before the drain")
            let message = consolidationSent ? Self.preparingMessage : Self.genericFailureMessage
            preparation = nil
            stage = .failed(message: message, destination: .shielded)
            return
        }
        // An empty account is reported by the coordinator / SDK preflight
        // exactly as before.
        await DWIdentityAuthorizer.preauthorized { [self] in
            await coordinator.performAssetLock(funding: .coinJoinDrain, expecting: pinned)
        }
        // The coordinator's own cancel check (before any lock is built) after
        // a consolidation: the coins may sit mid-preparation, so say so
        // instead of returning to the choice. Any other failure is reported
        // as usual.
        if Task.isCancelled, consolidationSent, coordinatorAuthWasCancelled {
            Self.log("move to Shielded — cancelled before the drain")
            resetCoordinator()
            preparation = nil
            SwiftDashSDKWalletState.shared.refreshCoinJoinBalance()
            stage = .failed(message: Self.preparingMessage, destination: .shielded)
            return
        }
        finishFromCoordinatorPhase()
    }

    /// Why an earlier consolidation whose outcome was unknown blocks a new
    /// plan, or nil once each of its transactions has an output in the
    /// account (and then it is forgotten).
    private func unobservedConsolidationRefusal() -> String? {
        guard !unobservedConsolidationTxids.isEmpty else { return nil }
        guard let state = binding.flatMap({ SwiftDashSDKTransactionSender.coinJoinUtxoState(expecting: $0) }) else {
            Self.logFailure("move to Shielded — the active wallet changed, or its CoinJoin UTXOs can't be read; stopping")
            return Self.genericFailureMessage
        }
        // Any output counts, final or not: it shows the wallet applied it.
        guard Set(state.entries.map(\.txid)).isSuperset(of: unobservedConsolidationTxids) else {
            Self.log("move to Shielded — an earlier consolidation is not in the wallet yet, not replanning")
            return Self.preparingMessage
        }
        unobservedConsolidationTxids = []
        return nil
    }

    /// Asks for the PIN once for the whole move. False when it was cancelled
    /// (back to the choice) or failed (the failure is shown).
    private func authorizeShieldedMove() async -> Bool {
        do {
            try await DWIdentityAuthorizer().authorize()
            return true
        } catch DWIdentityAuthorizer.AuthError.cancelled {
            Self.log("move to Shielded — authorization cancelled")
            preparation = nil
            stage = .choice
            return false
        } catch {
            Self.logFailure("move to Shielded — authorization failed")
            preparation = nil
            stage = .failed(
                message: ShieldedTransferCoordinator.CoordinatorError.authFailed.errorDescription
                    ?? Self.genericFailureMessage,
                destination: .shielded)
            return false
        }
    }

    /// The CoinJoin account's UTXO snapshot and the planner's verdict on it.
    private struct Plan {
        let state: SwiftDashSDKTransactionSender.CoinJoinUtxoState?
        let step: CoinJoinShieldPlanner.Step?

        var needsPreparation: Bool {
            switch step {
            case .consolidate?, .awaitFinality?, .blockedByPending?: return true
            case .drain?, .nothingToMove?, nil: return false
            }
        }

        var description: String {
            "CoinJoin UTXOs n=\(state?.count ?? -1) final=\(state?.finalCount ?? -1), "
                + "plan=\(step.map { String(describing: $0) } ?? "unknown")"
        }
    }

    /// - Parameter binding: nil state unless it is the active wallet and
    ///   network (also when it is nil: no wallet was bound).
    private static func plan(expecting binding: SwiftDashSDKTransactionSender.CoinJoinWalletBinding?) -> Plan {
        guard let binding else { return Plan(state: nil, step: nil) }
        let state = SwiftDashSDKTransactionSender.coinJoinUtxoState(expecting: binding)
        return Plan(
            state: state,
            step: state.map(Self.step(for:)))
    }

    // MARK: Preparation (more than 50 mixed coins, or coins not yet final)

    /// How long each finality wait lasts — for a consolidation's outputs, or
    /// for not-yet-final CoinJoin UTXOs. InstantSend normally locks within
    /// seconds; past this the attempt stops with a retryable message, or
    /// drains what is final, rather than hold the sheet open. An attempt
    /// waits at most twice: until the pending UTXOs no longer block a
    /// consolidation, and after it.
    static let finalityTimeout: TimeInterval = 180

    /// Consolidate (when over the threshold) and wait for finality. Returns nil when
    /// the account is ready to drain, or the message to show otherwise. Every
    /// step is pinned to `state.binding`, and a cancelled task never returns
    /// nil, so it never reaches the drain.
    ///
    /// One consolidation per attempt: a partial one stops the attempt with a
    /// retryable message, and the next attempt consolidates what is left
    /// together with the outputs already made. The consolidation spends final
    /// UTXOs only; pending ones get the finality window alongside its
    /// outputs, or before it when there are too many to consolidate around.
    ///
    /// - Parameter initial: the UTXO set read after authorization.
    private func prepareCoinJoinInputs(_ initial: SwiftDashSDKTransactionSender.CoinJoinUtxoState) async -> String? {
        do throws(PreparationStop) {
            let state = try await Self.coinJoinStateToPlan(from: initial)
            let consolidationTxids = try await consolidateIfDue(state)
            try await Self.awaitDrainableCoinJoinState(state.binding, consolidationTxids: consolidationTxids)
            return nil
        } catch {
            return error.message
        }
    }

    /// Ends a preparation attempt with the message to show.
    private struct PreparationStop: Error {
        let message: String
    }

    /// The UTXO set to plan from: `initial`, or — when too many UTXOs are
    /// pending to consolidate around — a read made after they no longer block
    /// it, or after `finalityTimeout`. They normally lock within seconds; the
    /// state returned after a timeout is still blocked, and `consolidateIfDue`
    /// stops the attempt on it.
    private static func coinJoinStateToPlan(
        from initial: SwiftDashSDKTransactionSender.CoinJoinUtxoState
    ) async throws(PreparationStop) -> SwiftDashSDKTransactionSender.CoinJoinUtxoState {
        if let refusal = await Self.preparationRefusal(for: initial) { throw PreparationStop(message: refusal) }
        guard Self.step(for: initial).isBlockedByPending else { return initial }
        guard let waited = await Self.waitForCoinJoinUtxos(initial.binding, until: { !Self.step(for: $0).isBlockedByPending })
        else { throw PreparationStop(message: Self.genericFailureMessage) }
        guard !Self.step(for: waited.state).isBlockedByPending else { return waited.state }
        // The wait can outlast the checks above: let sync settle, then plan
        // from, and check, a read made after it.
        if let refusal = await Self.syncRefusal(waitingUpTo: Self.syncSettleTimeout) { throw PreparationStop(message: refusal) }
        guard let fresh = SwiftDashSDKTransactionSender.coinJoinUtxoState(expecting: waited.state.binding) else {
            Self.logFailure("move to Shielded — the active wallet changed, or CoinJoin UTXOs could not be read")
            throw PreparationStop(message: Self.genericFailureMessage)
        }
        if let refusal = Self.onlineRefusal(for: fresh) { throw PreparationStop(message: refusal) }
        return fresh
    }

    /// The consolidation's txids when `state` calls for one, else empty.
    private func consolidateIfDue(_ state: SwiftDashSDKTransactionSender.CoinJoinUtxoState) async throws(PreparationStop) -> [Data] {
        switch Self.step(for: state) {
        case .blockedByPending(let pending):
            Self.log("move to Shielded — n=\(state.count) with \(pending) not final, too many to consolidate around; stopping")
            throw PreparationStop(message: Self.unconfirmedMessage)
        case .consolidate:
            return try await consolidate(state)
        case .awaitFinality, .drain, .nothingToMove:
            return []
        }
    }

    /// Sweeps the final UTXOs of `state` onto a fresh CoinJoin address and
    /// returns the txids. Stops the attempt unless every chunk was accepted.
    private func consolidate(_ state: SwiftDashSDKTransactionSender.CoinJoinUtxoState) async throws(PreparationStop) -> [Data] {
        guard let address = SwiftDashSDKTransactionSender.unusedCoinJoinAddress(for: state.binding) else {
            Self.logFailure("move to Shielded — no unused CoinJoin address for the consolidation")
            throw PreparationStop(message: Self.genericFailureMessage)
        }
        let chunks = SwiftDashSDKTransactionSender.balancedChunks(
            Array(repeating: 0, count: state.finalCount),
            maxPerChunk: SwiftDashSDKTransactionSender.maxInputsPerSweep
        ).map(\.count)
        Self.log("move to Shielded — consolidating \(state.finalCount) final of n=\(state.count) CoinJoin UTXOs into \(chunks.count) tx(s) \(chunks)")
        guard !Task.isCancelled else {
            Self.log("move to Shielded — cancelled before the consolidation")
            throw PreparationStop(message: Self.genericFailureMessage)
        }
        let outcome: SwiftDashSDKTransactionSender.CoinJoinSweepOutcome
        do {
            // Off the main actor so the checklist renders first; the
            // sender hops back to main for the SDK calls themselves.
            let binding = state.binding
            let outpoints = state.finalOutpoints
            outcome = try await Task.detached(priority: .userInitiated) {
                try SwiftDashSDKTransactionSender.sweepCoinJoin(
                    to: address, expecting: binding, outpoints: outpoints)
            }.value
        } catch let error as SwiftDashSDKTransactionSender.CoinJoinSweepUnknownError {
            // The broadcasts may have reached peers. The wallet applies a
            // transaction before waiting for them, which spends its inputs
            // locally; the next attempt waits until their outputs show.
            consolidationSent = true
            unobservedConsolidationTxids = error.unknownTxids
            Self.logFailure("move to Shielded — consolidation outcome unknown")
            throw PreparationStop(message: Self.preparingMessage)
        } catch {
            Self.logFailure("move to Shielded — consolidation failed, nothing accepted: \(WalletSendService.logSummary(of: error))")
            throw PreparationStop(message: Self.genericFailureMessage)
        }
        unobservedConsolidationTxids = outcome.unknownTxids
        consolidationSent = !outcome.txids.isEmpty
        // Counts only: a txid leads to the consolidation address.
        let failure = outcome.firstFailure.map { ", one: \(WalletSendService.logSummary(of: $0))" } ?? ""
        Self.log("move to Shielded — consolidation broadcast \(outcome.txids.count) tx(s), \(outcome.failedChunkCount) failed\(failure)")
        // A chunk that failed may still have reached peers (an unconfirmed
        // broadcast), and the wallet may not show its inputs as spent yet; a
        // drain now could spend them a second time. Stop here; the next
        // attempt plans from the UTXO set as the wallet reads it then.
        if outcome.isPartial {
            Self.logFailure("move to Shielded — partial consolidation, stopping before the drain")
            throw PreparationStop(message: Self.partialPreparationMessage)
        }
        guard !outcome.txids.isEmpty else {
            Self.logFailure("move to Shielded — consolidation produced no transaction")
            throw PreparationStop(message: Self.genericFailureMessage)
        }
        return outcome.txids
    }

    /// Waits until every CoinJoin UTXO is final — the drain builder spends
    /// final inputs only — and, after a consolidation, at least until its
    /// outputs are back in the account and final. Returns when the account
    /// is ready to drain.
    private static func awaitDrainableCoinJoinState(
        _ binding: SwiftDashSDKTransactionSender.CoinJoinWalletBinding,
        consolidationTxids txids: [Data]
    ) async throws(PreparationStop) {
        // Once a consolidation is out, its coins are mid-preparation.
        let stop = { (message: String) in PreparationStop(message: txids.isEmpty ? message : Self.preparingMessage) }
        guard await Self.waitForCoinJoinUtxos(binding, until: { Self.isDrainable($0, consolidationTxids: txids) }) != nil
        else { throw stop(Self.genericFailureMessage) }
        // The coordinator refuses the drain off .syncDone, and the block that
        // ended the wait can briefly take the monitor out of it. Plan from a
        // read made after that settles.
        if let refusal = await Self.syncRefusal(waitingUpTo: Self.syncSettleTimeout) { throw stop(refusal) }
        guard let after = SwiftDashSDKTransactionSender.coinJoinUtxoState(expecting: binding) else {
            Self.logFailure("move to Shielded — the active wallet changed, or CoinJoin UTXOs could not be read")
            throw stop(Self.genericFailureMessage)
        }
        // Not through `stop`: `drainRefusal` picks its message from the
        // consolidation's txids itself.
        if let refusal = Self.drainRefusal(after, consolidationTxids: txids) {
            throw PreparationStop(message: refusal)
        }
        guard !Task.isCancelled else {
            Self.log("move to Shielded — cancelled before the drain")
            throw stop(Self.genericFailureMessage)
        }
    }

    /// What ends the finality wait: the consolidation settled, and every
    /// UTXO final — or over the threshold, where another round is due
    /// whatever the pending ones do.
    nonisolated private static func isDrainable(
        _ state: SwiftDashSDKTransactionSender.CoinJoinUtxoState, consolidationTxids txids: [Data]
    ) -> Bool {
        // An output not in the account yet is not counted as pending.
        CoinJoinShieldPlanner.consolidationSettled(consolidationTxids: txids, utxos: state.txidFinality)
            && (state.count > CoinJoinShieldPlanner.consolidationThreshold || state.finalCount == state.count)
    }

    /// Why `after`, the read made after the finality wait, can't be drained
    /// now, or nil.
    private static func drainRefusal(
        _ after: SwiftDashSDKTransactionSender.CoinJoinUtxoState,
        consolidationTxids txids: [Data]
    ) -> String? {
        if !Self.isDrainable(after, consolidationTxids: txids) {
            if !CoinJoinShieldPlanner.consolidationSettled(consolidationTxids: txids, utxos: after.txidFinality) {
                // The consolidated coins are safe on their CoinJoin address;
                // a later attempt drains them once they are final.
                return Self.preparingMessage
            }
            // A settled consolidation output is final, so only the direct
            // path can have none.
            if after.finalCount == 0 {
                return Self.unconfirmedMessage
            }
            // Some coins still unconfirmed: drain what is final, exactly as
            // before this preparation existed. The rest stays in the CoinJoin
            // account for a later move.
        }
        let afterStep = Self.step(for: after)
        switch afterStep {
        case .consolidate, .blockedByPending:
            // Another consolidation round is due (its outputs plus the pending
            // UTXOs are still over the threshold), or coins arrived during the
            // wait. A consolidated attempt resumes from its outputs next time.
            Self.log("move to Shielded — n=\(after.count) final=\(after.finalCount) after the wait, over the threshold; stopping")
            // The next round can run at once unless pending coins block it.
            if txids.isEmpty {
                return afterStep.isBlockedByPending ? Self.unconfirmedMessage : Self.genericFailureMessage
            }
            return afterStep.isBlockedByPending ? Self.preparingMessage : Self.partialPreparationMessage
        case .nothingToMove:
            return Self.genericFailureMessage
        case .drain, .awaitFinality:
            return nil
        }
    }

    /// How long a wait that just ended gives the sync monitor to settle back
    /// to `.syncDone`.
    static let syncSettleTimeout: TimeInterval = 30

    /// Nil once the sync monitor reads `.syncDone` (polled for up to
    /// `timeout`), else the not-synced message, or the generic one when the
    /// task is cancelled.
    private static func syncRefusal(waitingUpTo timeout: TimeInterval) async -> String? {
        let deadline = Date().addingTimeInterval(timeout)
        while SyncingActivityMonitor.shared.state != .syncDone {
            if Task.isCancelled {
                log("move to Shielded — cancelled while waiting for sync")
                return genericFailureMessage
            }
            guard Date() < deadline else {
                logFailure("move to Shielded — preparation refused, chain not synced")
                return ShieldedTransferCoordinator.CoordinatorError.coinJoinDrainRequiresSync.errorDescription
                    ?? genericFailureMessage
            }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
        return nil
    }

    nonisolated private static func step(
        for state: SwiftDashSDKTransactionSender.CoinJoinUtxoState
    ) -> CoinJoinShieldPlanner.Step {
        CoinJoinShieldPlanner.nextStep(utxoCount: state.count, finalCount: state.finalCount)
    }

    /// Why the preparation can't run now, or nil. The sync check is the one
    /// the coordinator makes for the drain: a scan that restarted while the
    /// prompt was open could still be discovering UTXOs, so the plan could
    /// miss some. A consolidation also needs the network.
    private static func preparationRefusal(for state: SwiftDashSDKTransactionSender.CoinJoinUtxoState) async -> String? {
        if let refusal = await syncRefusal(waitingUpTo: 0) { return refusal }
        return onlineRefusal(for: state)
    }

    private static func onlineRefusal(for state: SwiftDashSDKTransactionSender.CoinJoinUtxoState) -> String? {
        guard state.count > CoinJoinShieldPlanner.consolidationThreshold else { return nil }
        do {
            try WalletSendService.ensureOnline()
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    /// Polls the CoinJoin UTXO set until `isDone` holds or `finalityTimeout`
    /// passes, and logs how it ended. Nil when cancelled, or when the active
    /// wallet changed or its UTXOs could not be read.
    private static func waitForCoinJoinUtxos(
        _ binding: SwiftDashSDKTransactionSender.CoinJoinWalletBinding,
        until isDone: @escaping (SwiftDashSDKTransactionSender.CoinJoinUtxoState) -> Bool
    ) async -> (state: SwiftDashSDKTransactionSender.CoinJoinUtxoState, satisfied: Bool)? {
        let waitStart = Date()
        let result: (state: SwiftDashSDKTransactionSender.CoinJoinUtxoState, satisfied: Bool)?
        do {
            result = try await SwiftDashSDKTransactionSender.waitForCoinJoinUtxoState(
                binding: binding, timeout: finalityTimeout, until: isDone)
        } catch {
            log("move to Shielded — cancelled while waiting for finality")
            return nil
        }
        guard let result else {
            Self.logFailure("move to Shielded — the active wallet changed, or CoinJoin UTXOs could not be read")
            return nil
        }
        let waitedSeconds = Int(Date().timeIntervalSince(waitStart).rounded())
        Self.log(
            "move to Shielded — finality wait \(result.satisfied ? "settled" : "timed out") after \(waitedSeconds)s "
                + "(cap \(Int(Self.finalityTimeout))s): n=\(result.state.count) final=\(result.state.finalCount)")
        return result
    }

    private static var partialPreparationMessage: String {
        String(
            localized: "Some of your mixed coins were prepared. Please try again to move them to your Shielded balance.",
            comment: "CoinJoin")
    }

    private static var preparingMessage: String {
        String(
            localized: "Your mixed coins are being prepared for the Shielded balance. Please try again in a few minutes.",
            comment: "CoinJoin")
    }

    nonisolated private static var unresumedLockMessage: String {
        String(
            localized: "Your mixed coins are locked for the Shielded balance. Please try again to finish moving them.",
            comment: "CoinJoin")
    }

    private static var unconfirmedMessage: String {
        String(
            localized: "Not all of your mixed coins are confirmed yet. Please try again in a few minutes.",
            comment: "CoinJoin")
    }

    private static var genericFailureMessage: String {
        String(localized: "Couldn't move your CoinJoin funds. Please try again.", comment: "CoinJoin")
    }

    /// Exported-log line.
    private static func log(_ message: String) {
        DWLogger.log("🛡️ COINJOIN-SHIELD :: \(message)", className: "CoinJoinMoveFundsViewModel")
    }

    /// Exported-log line of a failed move: the user started it.
    private static func logFailure(_ message: String) {
        logger.error("🛡️ COINJOIN-SHIELD :: \(message, privacy: .public)")
    }

    /// "Try again" from a failed shielded attempt. Mirrors
    /// `InternalTransferConfirmSheet.tryAgain`: a committed asset lock is
    /// RESUMED on its exact outpoint (building a second lock would strand the
    /// first); otherwise a fresh drain build runs — a pre-broadcast failure
    /// left the CoinJoin account untouched.
    func retryShielded() async {
        guard !isInFlight else { return }
        // A Resume from the unknown-result screen: whatever stops it, the
        // first result stays unknown, so the sheet keeps saying so.
        let continuesUnconfirmed = stage == .submittedUnconfirmed
        // A tap that outlived its button: the screen no longer offers it.
        if hasCommittedLock, !Self.offersRetry(stage: stage, canResumeUnconfirmedMove: canResumeUnconfirmedMove) {
            DWLogger.log("CoinJoin move: Resume not started, this screen no longer offers it")
            return
        }
        if let op = committedLock {
            guard let binding, binding == SwiftDashSDKTransactionSender.CoinJoinWalletBinding.current() else {
                Self.logFailure("move to Shielded — resume refused, the active wallet changed")
                // Gone only when another wallet is active: that wallet's
                // recovery owns the lock, so no Resume or Try again here. No
                // wallet bound for a moment passes: the button stays.
                let gone = binding != nil && SwiftDashSDKTransactionSender.CoinJoinWalletBinding.current() != nil
                DWLogger.log("CoinJoin move: Resume not started, the lock's wallet is \(gone ? "not active" : "unavailable")")
                if gone {
                    lockContextGone = true
                    resumeOfUnconfirmedStopped = false
                }
                // The committed lock may still pay from its own wallet: say so
                // rather than invite another try. No wallet bound for a moment
                // leaves the screen as it is, its text and its Try again.
                if gone, !continuesUnconfirmed {
                    stage = .failed(message: PossibleSendText.message, destination: nil)
                }
                return
            }
            stage = .shielding
            resetCoordinator()
            // Resume re-authorizes on its own (fresh user action).
            await coordinator.resumeAssetLock(
                outPointTxidWire: op.txidWire, outPointVout: op.vout, expecting: binding,
                retryUnverifiedConsumption: true)
            switch coordinator.phase {
            case .success, .submittedUnconfirmed:
                unresumedLock = nil
                resumeOfUnconfirmedStopped = false
            case .idle, .signing, .locking, .proving, .broadcasting, .failed:
                if continuesUnconfirmed {
                    unresumedLock = op
                    // Only where resuming the lock again is still the way on.
                    resumeOfUnconfirmedStopped = coordinator.resumeNext?.allowsAnotherResume ?? true
                    SwiftDashSDKWalletState.shared.refreshCoinJoinBalance()
                    stage = .submittedUnconfirmed
                    return
                }
            }
            finishFromCoordinatorPhase()
            return
        }
        // No committed lock to resume: plan afresh from the UTXO set as it is
        // now, a consolidation that already landed included. Only where Rust
        // allows running the drain again; any other failure offers no retry.
        guard Self.mayMoveAfresh(phase: coordinator.phase, maySendAgain: coordinator.lastFailureMaySendAgain)
        else {
            DWLogger.log("CoinJoin move: Try again refused, the last failure may have sent or is not retryable")
            return
        }
        resetCoordinator()
        await moveToShielded()
    }

    private func finishFromCoordinatorPhase() {
        // The drain consumed (or may have consumed) the CoinJoin balance —
        // re-tally so the popup/Settings surfaces self-clear without waiting
        // for the next SPV balance event. Also correct for failures: the
        // re-tally just reads the SDK's current UTXO set.
        SwiftDashSDKWalletState.shared.refreshCoinJoinBalance()
        switch coordinator.phase {
        case .success:
            stage = .success(.shielded)
        case .submittedUnconfirmed:
            stage = .submittedUnconfirmed
        case .failed(let message):
            // A cancelled PIN prompt is a user decision, not an error —
            // return to the destination choice (mirrors the wallet leg's
            // auth-cancel handling). Message-compare against the same
            // localized source the coordinator maps the cancel to.
            // A committed lock still waits for its resume, so the sheet
            // stays on the retry instead of offering the destinations again.
            if coordinatorAuthWasCancelled {
                resetCoordinator()
                stage = Self.stageAfterAuthCancel(committedLock: hasCommittedLock)
            } else {
                // A committed lock is resumed where that is still the way on;
                // without one, a fresh move only where Rust allows it.
                // A failure before any resume (nil) keeps the committed lock's retry.
                let retryable = hasCommittedLock
                    ? (coordinator.resumeNext?.allowsAnotherResume ?? true)
                    : Self.mayMoveAfresh(phase: coordinator.phase, maySendAgain: coordinator.lastFailureMaySendAgain)
                // After a failure that may have sent, say so (#1615).
                stage = .failed(
                    message: PossibleSendText.failure(message, sentNothing: coordinator.lastFailureSentNothing),
                    destination: retryable ? .shielded : nil)
            }
        default:
            // The coordinator's single-flight gate refused the call (phase
            // wasn't idle). Surface a retryable failure rather than hang.
            stage = .failed(message: Self.genericFailureMessage, destination: .shielded)
        }
    }
}

#if DEBUG
extension CoinJoinMoveFundsViewModel {

    /// Preview-only constructor: builds the model and forces it to `stage`.
    ///
    /// `stage` is `private(set)`, so this has to live in the same file as the
    /// property rather than beside the previews that use it.
    /// `resumable`: an unknown result whose lock may be resumed.
    static func preview(amountDuffs: UInt64, stage: Stage, resumable: Bool = false) -> CoinJoinMoveFundsViewModel {
        let model = CoinJoinMoveFundsViewModel(amountDuffs: amountDuffs)
        model.stage = stage
        if resumable {
            model.unresumedLock = .init(txidWire: Data(repeating: 1, count: 32), vout: 0)
            model.resumeOfUnconfirmedStopped = true
        }
        return model
    }
}
#endif
