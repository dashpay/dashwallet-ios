//
//  AssetLockRecoveryService.swift
//  DashWallet
//
//  User-initiated retry of a funding asset lock parked in a
//  non-terminal state — built/broadcast but never IS/CL-locked,
//  locked on Core but whose Platform transition never landed (app
//  killed, network drop), or rebuilt from chain by a restore, which
//  loses the local record of whether that transition ever landed.
//  Dispatches by funding type to the SDK's
//  crash-recovery resume entry points, which pick up the EXISTING
//  tracked outpoint and drive whatever stages remain (rebroadcast,
//  IS/CL wait, Platform submit, consume) — no second lock is ever
//  built, so a retry can't strand more funds.
//
//  Routes handled here (the tx-detail "Rebroadcast" button):
//    1/2 — identity top-up (bound / not-bound):
//          `resumeTopUpWithAssetLock` against the wallet's identity.
//    4   — Core → Platform address funding:
//          `ShieldedTransferCoordinator.resumeFundPlatform`.
//    5   — Core → Shielded funding:
//          `ShieldedTransferCoordinator.resumeAssetLock`.
//  Deliberately NOT handled: 0 (identity registration) and
//  3 (invitation) — those locks recover through the Join DashPay
//  registration flow, which owns key preparation and phase UI.
//

import Combine
import Foundation
import SwiftDashSDK
import SwiftData

@MainActor
struct AssetLockRecoveryService {

    /// Where an identity top-up whose network call threw records the error,
    /// and what the coordinator routes are handed for theirs.
    private let failureStore: AssetLockFailureStore
    private let probeStore: AssetLockProbeStore

    init(failureStore: AssetLockFailureStore = .shared, probeStore: AssetLockProbeStore = .shared) {
        self.failureStore = failureStore
        self.probeStore = probeStore
    }

    private static let logger = AppLogger(category: "swift-sdk-migration.asset-lock-recovery")

    enum RecoveryError: LocalizedError {
        case notReady
        case noIdentity
        case unsupportedRoute
        /// The coordinator refused the resume because a running transfer is
        /// consuming, or may be consuming, the lock, or because a removal is
        /// reloading the wallet.
        case inProgress(String)
        /// A coordinator route's terminal failure: the text it showed, and
        /// the typed error behind it (`coordinator.lastFailure`) so the log
        /// and the failure store can name the case.
        case failed(String, underlying: Error? = nil)

        var errorDescription: String? {
            switch self {
            case .notReady:
                return String(localized: "Wallet is not ready",
                    comment: "Transaction details › Retry transfer: error message when a stuck balance transfer cannot be retried because the wallet has not finished loading.")
            case .noIdentity:
                return String(localized: "This wallet has no identity to top up.", comment: "Asset-lock retry: identity top-up with no identity")
            case .unsupportedRoute:
                return String(localized: "This transfer can't be retried from here.", comment: "Asset-lock retry: unsupported funding route")
            case .inProgress(let message), .failed(let message, _):
                return message
            }
        }
    }

    /// Funding routes the tx-detail retry button supports. Pure
    /// predicate, callable off the main actor (`TxDetailModel` derives
    /// rows outside it).
    nonisolated static func supportsRetry(fundingTypeRaw: Int) -> Bool {
        [1, 2, 4, 5].contains(fundingTypeRaw)
    }

    /// `AssetLockStatus::RecoveredFromChain` as it crosses the FFI — a lock
    /// reconstructed from a chain-locked record (a restore, or an
    /// unauthenticated already-consumed report), whose Platform-side
    /// consumption is unknown.
    nonisolated static let recoveredFromChainStatus = 5

    /// `AssetLockStatus::Consumed`: Platform accepted the transition that
    /// spent the lock.
    nonisolated static let consumedStatus = 4

    /// Asset-lock statuses whose transfer has not been shown to be finished,
    /// and which therefore still deserve a retry action. Pure predicate so the
    /// rule is testable without a `TxDetailModel` and its lookups; the view
    /// model calls this rather than owning it, so the service and its tests are
    /// the single source of truth for what a retry is offered on.
    nonisolated static func statusAllowsRetry(_ statusRaw: Int) -> Bool {
        (0...3).contains(statusRaw) || statusRaw == recoveredFromChainStatus
    }

    /// The bulk pass is deliberately narrower than the per-row action.
    ///
    /// Route: type 5 (Core → Shielded) only. It is the route this feature
    /// exists for, and the only one whose resume classifies an already-consumed
    /// lock as a non-failure. A restore rebuilds identity top-ups (1/2) and
    /// Core → Platform address fundings (4) as `RecoveredFromChain` too, but
    /// `resumeTopUpWithAssetLock` surfaces an already-consumed lock as an
    /// opaque consensus rejection and `resumeFundPlatform` flattens every error
    /// into `.failed`. Those locks would therefore fail on every run, never earn
    /// a probe, never leave `pendingRecoveries()` — and, since the snapshot is
    /// dictionary-ordered, could burn the consecutive-failure budget before the
    /// pass reaches a single recoverable shielded lock. They keep their per-row
    /// "Rebroadcast" action, where one failure costs one tap.
    nonisolated static let bulkFundingTypeRaw = 5

    /// Statuses the bulk pass acts on: chain-final on Core, Platform side still
    /// open. 0 and 1 are excluded even though the per-row action offers them —
    /// an unlocked lock re-broadcasts and then blocks on the IS/CL wait, so one
    /// transaction evicted from every mempool can hold "Finishing 3 of 23"
    /// indefinitely with nothing to skip it. Re-broadcasting is a per-row
    /// decision; a batch is not the place to wait on the network.
    nonisolated static func bulkStatusAllowsRecovery(_ statusRaw: Int) -> Bool {
        [2, 3, recoveredFromChainStatus].contains(statusRaw)
    }

    /// What a resume that did not throw actually established.
    enum Outcome: Equatable {
        /// The transfer finished on Platform during this call.
        case completed
        /// The lock was finished on Platform during this call, to the wallet's
        /// own Shielded address, because nothing recorded where it was going
        /// (`ShieldedResumeRecipient.Source.ownLegacy`). The interrupted
        /// transfer may have been an internal one or a payment, so this is
        /// reported as funds added to the Shielded balance, not as a
        /// completed transfer.
        case addedToOwnShielded
        /// Platform reported the outpoint already spent. That report is not
        /// quorum-authenticated, so it proves the retry has nothing left to
        /// do without proving this particular transfer succeeded — say that
        /// rather than claiming a completion we did not witness.
        case completionUnconfirmed
        /// The transition was accepted but its result could not be read back
        /// (`shieldedSpendUnconfirmed`). Distinct from both of the above: the
        /// transfer may well be settling right now, so this is neither a
        /// completion nor an answer about the outpoint. Re-submitting risks a
        /// double-spend, so the retry is suppressed for this pass and the next
        /// shielded sync is what resolves it.
        case submittedAwaitingSync
    }

    /// Retry the transfer for the tracked lock at (`txidWire`, `vout`).
    /// PIN-gated (directly or inside the transfer coordinator). Throws
    /// `DWIdentityAuthorizer.AuthError.cancelled` when the user backs
    /// out of the PIN prompt — callers treat that as a non-error.
    /// Returns only after the resume ran to completion, which for a
    /// still-unlocked transaction includes the IS/CL wait.
    @discardableResult
    func retry(fundingTypeRaw: Int,
               txidWire: Data,
               vout: UInt32,
               refreshLookup: Bool = true,
               retryUnverifiedConsumption: Bool = true) async throws -> Outcome {
        Self.logger.info("🔁 LOCK-RETRY :: type=\(fundingTypeRaw, privacy: .public) vout=\(vout, privacy: .public)")
        let outcome: Outcome
        switch fundingTypeRaw {
        case 1:
            outcome = try await Self.claimingLock(txidWire: txidWire, vout: vout, consumed: Self.consumesLock) {
                try await retryIdentityTopUp(
                    txidWire: txidWire, vout: vout, retryUnverifiedConsumption: retryUnverifiedConsumption)
            }
        case 2:
            outcome = try await Self.claimingLock(txidWire: txidWire, vout: vout, consumed: Self.consumesLock) {
                try await retryUnboundIdentityTopUp(
                    txidWire: txidWire, vout: vout, retryUnverifiedConsumption: retryUnverifiedConsumption)
            }
        case 4, 5:
            // Both coordinator routes report their outcome through the
            // terminal phase rather than throwing, so the resume call and
            // the phase check stay one pair — a future route added here
            // can't forget the check.
            let coordinator = ShieldedTransferCoordinator(failureStore: failureStore)
            if fundingTypeRaw == 4 {
                // Only an own funding needs the amount its own recipient gets (the lock less the current reserve); a
                // lock that paid someone else resumes to its recorded recipients without it, so the reserve check does
                // not stop it.
                let recipientAmountDuffs = Self.isExternalLock(txidWire: txidWire, vout: vout)
                    ? nil
                    : try Self.coreToPlatformRecipientAmountDuffs(txidWire: txidWire, vout: vout)
                await coordinator.resumeFundPlatform(
                    outPointTxidWire: txidWire,
                    outPointVout: vout,
                    recipientAmountDuffs: recipientAmountDuffs,
                    retryUnverifiedConsumption: retryUnverifiedConsumption)
            } else {
                await coordinator.resumeAssetLock(outPointTxidWire: txidWire, outPointVout: vout,
                                                  retryUnverifiedConsumption: retryUnverifiedConsumption)
            }
            try Self.checkTerminalPhase(coordinator)
            // Branch on the coordinator's typed report, NOT on
            // `.submittedUnconfirmed`: that phase has two producers and only one
            // of them says anything about this outpoint. `shieldedSpendUnconfirmed`
            // means the transition was accepted but its result could not be read
            // back — persisting an already-spent probe for it would report
            // "Already spent" for a transfer that may still be settling, and
            // would suppress the retry that settles it.
            outcome = Self.outcome(
                phase: coordinator.phase,
                report: coordinator.lastResumeReport,
                recipientSource: coordinator.lastResumeRecipientSource)
        default:
            throw RecoveryError.unsupportedRoute
        }
        if refreshLookup {
            await ShieldedTxLookup.shared.refresh(reason: "asset-lock-recovery-completed")
        }
        Self.logger.info(
            "🔁 LOCK-RETRY :: completed type=\(fundingTypeRaw, privacy: .public) outcome=\(String(describing: outcome), privacy: .public)")
        return outcome
    }

    /// What a coordinator resume that ended in `phase` without failing
    /// established.
    static func outcome(phase: ShieldedTransferCoordinator.Phase,
                        report: ShieldedTransferCoordinator.ResumeReport?,
                        recipientSource: ShieldedResumeRecipient.Source?) -> Outcome {
        if phase == .submittedUnconfirmed, report != .alreadyConsumed {
            // The other producer of that phase: accepted, result unread.
            // No probe — nothing here is evidence about the outpoint, and
            // recording one would report "Already spent" for a transfer
            // that may still be settling and suppress the retry that
            // settles it. Reporting `.completed` would be worse still.
            return .submittedAwaitingSync
        }
        if report == .alreadyConsumed {
            // The coordinator records the advisory probe for its captured
            // wallet, including calls made directly by the recovery sheet.
            // Rust retains the nonterminal lock and its recovery proof.
            return .completionUnconfirmed
        }
        // Neither outcome above says where funds went, so the recipient's
        // source matters only for a completion this call witnessed.
        if ShieldedTransferCoordinator.resumePaidOwnBalanceWithoutRecord(phase: phase, source: recipientSource) {
            return .addedToOwnShielded
        }
        return .completed
    }

    // MARK: - Bulk recovery

    /// One funding lock the bulk pass will act on.
    struct PendingRecovery: Hashable {
        let txidWire: Data
        let vout: UInt32
        let fundingTypeRaw: Int
        /// Status when the pass picked the lock up, for the outcome log line.
        let statusRaw: Int
        /// The Max drain that built the lock, if one did.
        let drainOperation: UUID?
    }

    /// What a bulk pass ended up doing.
    struct BulkOutcome {
        var completed = 0
        /// Finished to the wallet's own Shielded address because nothing
        /// recorded where the lock was going (`Outcome.addedToOwnShielded`).
        var addedToOwnShielded = 0
        var alreadySpent = 0
        /// Submitted, result not yet readable. Neither a win nor a failure —
        /// counted apart so the summary never folds it into "finished".
        var awaitingSync = 0
        /// Skipped because a running transfer is still consuming the lock.
        var inProgress = 0
        /// Nothing was attempted: a removal was reloading the wallet.
        var deferredForReload = false
        var failed = 0
        var cancelled = false
        /// First failure's message, surfaced so a run that mostly failed says
        /// WHY on screen instead of a bare count.
        var firstFailureMessage: String?
        /// Set when the pass gave up early after repeated failures.
        var stoppedAfterRepeatedFailures = false
        /// Set when the batch never started because authentication failed —
        /// distinct from `cancelled`, which means the user backed out.
        var authFailureMessage: String?

        var attempted: Int { completed + addedToOwnShielded + alreadySpent + awaitingSync + failed }

        /// The pass's result line, one part per bucket that is not empty:
        /// "finished", "added to your Shielded balance" and "already spent"
        /// are different facts about the user's money, and only the first two
        /// are completions this pass witnessed. The first failure's text
        /// follows on its own line: a count of failures with no reason is
        /// undiagnosable.
        var summary: String {
            var parts: [String] = []
            if completed > 0 {
                parts.append(String(localized: "\(completed) finished",
                    comment: "Sync status › Unfinished Transfers: part of a comma-separated summary after finishing stuck transfers. %lld = transfers finished."))
            }
            if addedToOwnShielded > 0 {
                parts.append(String(localized: "\(addedToOwnShielded) transfers added to your Shielded balance",
                    comment: "Sync status › Unfinished Transfers: part of a summary; transfers sent to the own Shielded balance (recipient unknown). %lld = count."))
            }
            if alreadySpent > 0 {
                parts.append(String(localized: "\(alreadySpent) already spent",
                    comment: "Sync status › Unfinished Transfers: part of a comma-separated result summary; transfers whose funds were already used. %lld = how many transfers."))
            }
            if awaitingSync > 0 {
                parts.append(String(localized: "\(awaitingSync) waiting for the network",
                    comment: "Sync status › Unfinished Transfers: part of a comma-separated summary; transfers waiting for network confirmation. %lld = count."))
            }
            if inProgress > 0 {
                parts.append(String(format: String(localized: "%d still in progress",
                    comment: "Sync status › Unfinished Transfers: part of a comma-separated summary; transfers still being finished. %d = count."), inProgress))
            }
            if failed > 0 {
                parts.append(String(localized: "\(failed) could not be reached",
                    comment: "Sync status › Unfinished Transfers: part of a comma-separated summary; transfers whose status could not be checked. %lld = count."))
            }
            if cancelled {
                parts.append(String(localized: "stopped early",
                    comment: "Sync status › Unfinished Transfers: part of a comma-separated summary, lowercase; the run of finishing transfers was stopped early."))
            }
            if stoppedAfterRepeatedFailures {
                parts.append(String(localized: "stopped after repeated failures",
                    comment: "Sync status › Unfinished Transfers: part of a comma-separated summary, lowercase; the run stopped because many transfers failed."))
            }
            var summary = parts.isEmpty
                ? String(localized: "Nothing to finish.", comment: "Sync status › Unfinished Transfers: result message when there was no stuck transfer to finish.")
                : parts.joined(separator: ", ")
            if let reason = firstFailureMessage {
                summary += "\n\(reason)"
            }
            return summary
        }
    }

    /// Consecutive failures after which the pass stops. A network refusing one
    /// lock will refuse the next; grinding through dozens of proof builds
    /// against it wastes minutes and tells the user nothing new.
    static let consecutiveFailureLimit = 3

    /// What one lock in the pass turned out to be. Separated from the loop so
    /// the tally and the stop rule are a pure function of the sequence of
    /// results — testable without a wallet, a network or a PIN prompt, which is
    /// the only reason this bookkeeping was previously unpinned.
    enum BulkStep: Equatable {
        case completed
        case addedToOwnShielded
        case alreadySpent
        case awaitingSync
        /// Refused because a running transfer is crediting the lock.
        case inProgress
        case cancelled
        case failed(String)
    }

    /// Fold one step into the running tally. Returns `true` when the pass must
    /// stop — the user cancelled, or the failure run hit
    /// `consecutiveFailureLimit`.
    @discardableResult
    static func apply(_ step: BulkStep,
                      to outcome: inout BulkOutcome,
                      consecutiveFailures: inout Int) -> Bool {
        switch step {
        case .completed:
            consecutiveFailures = 0
            outcome.completed += 1
        case .addedToOwnShielded:
            // A completion this pass witnessed, counted apart for its wording.
            consecutiveFailures = 0
            outcome.addedToOwnShielded += 1
        case .alreadySpent:
            // Not a failure: the pass asked, got an answer, and there is
            // nothing left to do for this lock. It must reset the run for the
            // same reason a completion does.
            consecutiveFailures = 0
            outcome.alreadySpent += 1
        case .awaitingSync:
            // The network took it; only the read-back is missing. Also not a
            // failure, so it resets the run too — a batch of these must not
            // trip the stop rule.
            consecutiveFailures = 0
            outcome.awaitingSync += 1
        case .inProgress:
            // Not a failure, and not an answer about this lock either: the
            // run is left as it was.
            outcome.inProgress += 1
        case .cancelled:
            outcome.cancelled = true
            return true
        case .failed(let message):
            outcome.failed += 1
            consecutiveFailures += 1
            if outcome.firstFailureMessage == nil {
                outcome.firstFailureMessage = message
            }
            if consecutiveFailures >= consecutiveFailureLimit {
                outcome.stoppedAfterRepeatedFailures = true
                return true
            }
        }
        return false
    }

    /// The step for a lock whose resume threw anything but a PIN cancel: a
    /// refusal because a transfer started on the lock since the pass checked
    /// it is in progress, anything else a failure.
    static func bulkStep(for error: Error) -> BulkStep {
        if case RecoveryError.inProgress? = error as? RecoveryError { return .inProgress }
        return .failed((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
    }

    /// Every tracked funding lock still worth retrying: a status that is not a
    /// finished transfer, a route this service handles, and no recorded
    /// already-spent probe. Explicit per-transaction recovery can recheck a
    /// previously reported outpoint; bulk recovery skips it to avoid loops.
    ///
    /// Restoring a wallet turns every shielded funding lock into
    /// `RecoveredFromChain` at once, so this is routinely dozens of entries —
    /// which is exactly why they need one action rather than one tap each.
    static func pendingRecoveries() -> [PendingRecovery] {
        pendingRecoveries(activeWalletId: SwiftDashSDKHost.shared.wallet?.walletId,
                          lookup: .shared, registry: .shared)
    }

    /// `pendingRecoveries()` over the given wallet, lookup and registry.
    static func pendingRecoveries(activeWalletId: Data?,
                                  lookup: ShieldedTxLookup,
                                  registry: ShieldedAssetLocksInFlight) -> [PendingRecovery] {
        // The snapshot spans every wallet whose rows live in this container, so
        // the active wallet's id is the first filter: resuming another wallet's
        // outpoint fails with "not tracked by this wallet", and a batch of them
        // reports as a network problem it never was.
        guard let activeWalletId else { return [] }
        return lookup.allEntries().compactMap { entry in
            guard entry.info.walletId == activeWalletId,
                  entry.info.fundingTypeRaw == bulkFundingTypeRaw,
                  bulkStatusAllowsRecovery(entry.info.statusRaw),
                  let txidWire = txidWire(fromDisplayHex: entry.txidHex),
                  !AssetLockProbeStore.shared.contains(txidWire, vout: entry.info.vout),
                  // Still being consumed by a running transfer: not pending
                  // recovery, and resuming it would only be refused.
                  !registry.contains(
                      .init(txidWire: txidWire, vout: entry.info.vout),
                      drainOperation: entry.info.drainOperation)
            else { return nil }
            return PendingRecovery(
                txidWire: txidWire,
                vout: entry.info.vout,
                fundingTypeRaw: entry.info.fundingTypeRaw,
                statusRaw: entry.info.statusRaw,
                drainOperation: entry.info.drainOperation)
        }
    }

    /// Emits on the main queue, once per burst, when `pendingRecoveries()` may answer
    /// differently for the same wallet: `registry` reports a change (a
    /// running transfer or Max drain claimed or released a lock — its attempt
    /// failed, say — or a funding call or removal started or ended), `lookup` published a
    /// changed snapshot or a consumed mark, or `probes` recorded or cleared
    /// an already-spent lock. The wallet runtime binding or switching is not
    /// among them: `SwiftDashSDKHost` publishes neither. The defaults
    /// are the shared instances the list reads; tests pass their own.
    static func pendingRecoveriesChanges(lookup: ShieldedTxLookup = .shared,
                                         registry: ShieldedAssetLocksInFlight = .shared,
                                         probes: AssetLockProbeStore = .shared)
        -> AnyPublisher<Void, Never> {
        let center = NotificationCenter.default
        return registry.objectWillChange
            .merge(with: center.publisher(for: .shieldedTxLookupDidChange, object: lookup).map { _ in },
                   center.publisher(for: AssetLockProbeStore.didChangeNotification, object: probes).map { _ in })
            // A finished transfer releases, ends its funding call and marks
            // its lock consumed in quick succession: one re-read covers them.
            .debounce(for: .milliseconds(50), scheduler: DispatchQueue.main)
            .eraseToAnyPublisher()
    }

    /// Resume every pending lock, gating authentication ONCE for the whole
    /// batch rather than per lock — dozens of PIN prompts is not a flow. The
    /// batch stops early only on an auth cancel; a single lock's failure is
    /// counted and the pass continues, because the locks are independent and
    /// one unreachable outpoint should not strand the rest.
    ///
    /// `progress` is called on the main actor after each lock with the number
    /// finished so far and the total. `registry` gates the pass (its funding
    /// call) and the in-flight skip; each resume is still admitted by the
    /// coordinator on `ShieldedAssetLocksInFlight.shared`.
    func recoverAll(_ pending: [PendingRecovery],
                    registry: ShieldedAssetLocksInFlight = .shared,
                    progress: @MainActor (Int, Int) -> Void = { _, _ in }) async -> BulkOutcome {
        var outcome = BulkOutcome()
        guard !pending.isEmpty else { return outcome }
        // The whole pass, PIN prompt included, counts as activity, so no
        // removal reloads the wallet between one recovery and the next. A
        // pass started during a removal's reload is deferred before the PIN.
        guard registry.beginFundingCall() else {
            DWLogger.log("LOCK-RETRY bulk deferred count=\(pending.count): a removal is reloading the wallet")
            outcome.deferredForReload = true
            return outcome
        }
        defer { registry.endFundingCall() }

        // One gate for the batch: authorize here, then run every resume inside
        // `preauthorized`, whose task-local suppresses only the second prompt
        // for exactly this work — dozens of PIN prompts is not a flow. Any
        // other entry point still gates for itself.
        do {
            try await DWIdentityAuthorizer().authorize()
        } catch DWIdentityAuthorizer.AuthError.cancelled {
            outcome.cancelled = true
            AssetLockRetryLog.logBulkOutcome("outcome=cancelled before the first lock", count: pending.count)
            return outcome
        } catch {
            // Authentication can also time out or fail outright. Reporting
            // that as "Cancelled." blames the user for something they did not
            // do and hides the reason, so it gets its own state.
            outcome.authFailureMessage = (error as? LocalizedError)?.errorDescription
                ?? error.localizedDescription
            DWLogger.log("LOCK-RETRY bulk aborted — authentication failed: \(AppLogMessage.errorSummary(error))")
            return outcome
        }

        let result = await DWIdentityAuthorizer.preauthorized { [self] in
            await runRecoveries(pending, into: outcome, registry: registry, progress: progress)
        }
        // Once for the pass. Each `retry` suppressed its own refresh, and
        // nothing between iterations reads the lookup.
        await ShieldedTxLookup.shared.refresh(reason: "asset-lock-recovery-completed")
        return result
    }

    /// A transfer finished this lock after the list was taken: `lookup` reports it complete, consumed or a proven
    /// Max drain (`AssetLockStatus.isComplete`).
    @MainActor
    static func isReportedComplete(txidWire: Data, in lookup: ShieldedTxLookup = .shared) -> Bool {
        lookup.info(forTxidHex: Transaction.displayHex(txidWire))
            .flatMap { AssetLockStatus(rawValue: $0.statusRaw) }?.isComplete == true
    }

    /// The pass after authorization. Internal for tests, which drive it with
    /// locks that are all in flight, so no resume is called. `registry` gates
    /// the in-flight skip; each resume is still admitted by the coordinator on
    /// `ShieldedAssetLocksInFlight.shared`.
    func runRecoveries(_ pending: [PendingRecovery],
                       into initial: BulkOutcome,
                       registry: ShieldedAssetLocksInFlight,
                       progress: @MainActor (Int, Int) -> Void) async -> BulkOutcome {
        var outcome = initial

        var consecutiveFailures = 0
        DWLogger.log("LOCK-RETRY bulk start count=\(pending.count)")

        for (index, item) in pending.enumerated() {
            let event = "bulk \(index + 1)/\(pending.count)"
            // The list was taken when the screen appeared; a transfer started
            // since then may be consuming this lock, or may have finished it.
            // A resume would only be refused or reported already consumed, and
            // counting that as a failure could stop the pass. A running
            // transfer's new lock is claimed from the moment the SDK builds
            // it, so it is skipped here too.
            if registry.contains(
                .init(txidWire: item.txidWire, vout: item.vout), drainOperation: item.drainOperation) {
                AssetLockRetryLog.logOutcome(
                    "outcome=skipped reason=in-flight",
                    event: event,
                    txidWire: item.txidWire,
                    vout: item.vout,
                    fundingTypeRaw: item.fundingTypeRaw,
                    statusBeforeRaw: item.statusRaw)
                Self.apply(.inProgress, to: &outcome, consecutiveFailures: &consecutiveFailures)
                progress(index + 1, pending.count)
                continue
            }
            if Self.isReportedComplete(txidWire: item.txidWire) {
                AssetLockRetryLog.logOutcome(
                    "outcome=skipped reason=complete-since-listed",
                    event: event,
                    txidWire: item.txidWire,
                    vout: item.vout,
                    fundingTypeRaw: item.fundingTypeRaw,
                    statusBeforeRaw: item.statusRaw)
                progress(index + 1, pending.count)
                continue
            }
            do {
                let result = try await retry(
                    fundingTypeRaw: item.fundingTypeRaw,
                    txidWire: item.txidWire,
                    vout: item.vout,
                    // One refresh for the pass, in `recoverAll`. Per item it is
                    // a full lookup rebuild on top of the one `resumeAssetLock`
                    // already does, and nothing between iterations reads it.
                    refreshLookup: false, retryUnverifiedConsumption: false)
                let step: BulkStep
                switch result {
                case .completed: step = .completed
                case .addedToOwnShielded: step = .addedToOwnShielded
                case .completionUnconfirmed: step = .alreadySpent
                case .submittedAwaitingSync: step = .awaitingSync
                }
                Self.apply(step, to: &outcome, consecutiveFailures: &consecutiveFailures)
                AssetLockRetryLog.logOutcome(
                    "outcome=\(result)",
                    event: event,
                    txidWire: item.txidWire,
                    vout: item.vout,
                    fundingTypeRaw: item.fundingTypeRaw,
                    statusBeforeRaw: item.statusRaw)
            } catch DWIdentityAuthorizer.AuthError.cancelled {
                Self.apply(.cancelled, to: &outcome, consecutiveFailures: &consecutiveFailures)
                AssetLockRetryLog.logOutcome(
                    "outcome=cancelled",
                    event: event,
                    txidWire: item.txidWire,
                    vout: item.vout,
                    fundingTypeRaw: item.fundingTypeRaw,
                    statusBeforeRaw: item.statusRaw)
                return outcome
            } catch {
                // A refusal because a transfer started on it since the check
                // above is in progress, not a failure; the coordinator logged it.
                let step = Self.bulkStep(for: error)
                let stop = Self.apply(step, to: &outcome, consecutiveFailures: &consecutiveFailures)
                if case .failed = step {
                    // A bulk pass that fails is
                    // exactly what a diagnostic export needs to carry, with the
                    // typed error case so a consensus refusal is searchable.
                    AssetLockRetryLog.logFailure(
                        error,
                        event: event,
                        txidWire: item.txidWire,
                        vout: item.vout,
                        fundingTypeRaw: item.fundingTypeRaw,
                        statusBeforeRaw: item.statusRaw)
                }
                if stop {
                    DWLogger.log("LOCK-RETRY bulk stopped after \(consecutiveFailures) consecutive failures")
                    progress(index + 1, pending.count)
                    return outcome
                }
            }
            progress(index + 1, pending.count)
        }

        DWLogger.log("LOCK-RETRY bulk finished completed=\(outcome.completed) addedToOwnShielded=\(outcome.addedToOwnShielded) alreadySpent=\(outcome.alreadySpent) awaitingSync=\(outcome.awaitingSync) inProgress=\(outcome.inProgress) failed=\(outcome.failed)")
        return outcome
    }

    /// Display-order hex ("as shown in the UI") to the 32-byte wire-order txid
    /// the resume entry points expect — the reverse of
    /// `PersistentAssetLock.encodeOutPoint`'s txid encoding.
    ///
    /// Not private: a byte-order slip here makes every bulk resume fail with
    /// "not tracked by this wallet" and the pass reports a network problem it
    /// never had, so it is pinned by a test.
    nonisolated static func txidWire(fromDisplayHex hex: String) -> Data? {
        guard hex.count == 64 else { return nil }
        var display = Data(capacity: 32)
        var idx = hex.startIndex
        while idx < hex.endIndex {
            let next = hex.index(idx, offsetBy: 2)
            guard let byte = UInt8(hex[idx..<next], radix: 16) else { return nil }
            display.append(byte)
            idx = next
        }
        return Data(display.reversed())
    }

    /// The persisted asset-lock row for the outpoint (`txidWire` wire order,
    /// 32 bytes), or `nil` when there is none or `txidWire` is malformed.
    static func persistedLock(txidWire: Data, vout: UInt32, in context: ModelContext) throws -> PersistentAssetLock? {
        guard txidWire.count == 32 else { return nil }
        var outPoint = Data(txidWire)
        var voutLittleEndian = vout.littleEndian
        withUnsafeBytes(of: &voutLittleEndian) { outPoint.append(contentsOf: $0) }
        let outPointHex = PersistentAssetLock.encodeOutPoint(rawBytes: outPoint)
        var descriptor = FetchDescriptor<PersistentAssetLock>(
            predicate: #Predicate<PersistentAssetLock> { row in
                row.outPointHex == outPointHex
            })
        descriptor.fetchLimit = 1
        return try context.fetch(descriptor).first
    }

    /// Whether the lock at the outpoint paid someone else, by the app's record (`ExternalAssetLockRecords`) or by
    /// its row (recipients recorded with it). Such a lock is never resumed to this wallet's own identity or addresses.
    static func isExternalLock(txidWire: Data, vout: UInt32) -> Bool {
        let container = SwiftDashSDKHost.shared.modelContainer
        return isExternalLock(
            walletId: SwiftDashSDKHost.shared.wallet?.walletId, txidWire: txidWire, vout: vout,
            records: .shared, row: container.map { container in
                { try persistedLock(txidWire: txidWire, vout: vout, in: container.mainContext) }
            })
    }

    /// `row` reads the lock's row, nil when there is no store to read. What cannot be read (no wallet, no store, a
    /// read that throws) cannot say the lock is the wallet's own: it counts as external, so no resume pays the wallet.
    static func isExternalLock(
        walletId: Data?, txidWire: Data, vout: UInt32, records: ExternalAssetLockRecords,
        row: (() throws -> PersistentAssetLock?)?
    ) -> Bool {
        guard let walletId, let row else { return true }
        if records.contains(walletId: walletId, txidWire: txidWire, vout: vout) { return true }
        do {
            guard let lock = try row() else { return false }
            return lock.platformAddressRecipients != nil || lock.identityRecipient != nil
        } catch {
            return true
        }
    }

    private static func coreToPlatformRecipientAmountDuffs(
        txidWire: Data,
        vout: UInt32
    ) throws -> UInt64 {
        guard txidWire.count == 32,
              let container = SwiftDashSDKHost.shared.modelContainer,
              let reserveCredits = CoreToPlatformAmountPolicy.currentReserveCredits
        else { throw RecoveryError.notReady }

        guard let lock = try persistedLock(txidWire: txidWire, vout: vout, in: container.mainContext),
              lock.amountDuffs > 0
        else { throw RecoveryError.unsupportedRoute }

        let lockValueDuffs = UInt64(lock.amountDuffs)
        let reserveDuffs = CoreToPlatformAmountPolicy.reserveDuffs(
            reserveCredits: reserveCredits)
        guard lockValueDuffs > reserveDuffs else {
            throw RecoveryError.unsupportedRoute
        }
        return lockValueDuffs - reserveDuffs
    }

    /// Bound identity top-up resume (type 1): the lock's credit output
    /// funds the wallet's own identity; someone else's is a type-2 lock.
    /// `consumeInvitationVoucher` stays false: a generic retry surface
    /// must never silently consume an invitation lock (the SDK resolver
    /// refuses them).
    private func retryIdentityTopUp(
        txidWire: Data, vout: UInt32, retryUnverifiedConsumption: Bool
    ) async throws -> Outcome {
        guard let wallet = SwiftDashSDKHost.shared.wallet else {
            Self.logger.error("🔁 LOCK-RETRY :: top-up aborted — no active wallet")
            throw RecoveryError.notReady
        }
        guard let identityId = DWCurrentUserIdentityInfo.shared.identityId else {
            Self.logger.error("🔁 LOCK-RETRY :: top-up aborted — wallet has no identity")
            throw RecoveryError.noIdentity
        }
        // A lock that paid someone else is never resumed into this wallet's identity.
        guard !Self.isExternalLock(txidWire: txidWire, vout: vout) else {
            DWLogger.log("LOCK-RETRY: bound top-up refused, the lock paid someone else's identity")
            throw RecoveryError.unsupportedRoute
        }
        let walletIdHex = wallet.walletId.map { String(format: "%02x", $0) }.joined()
        try await DWIdentityAuthorizer().authorize()
        let outcome = try await identityTopUpResumeOutcome(
            txidWire: txidWire, vout: vout, walletIdHex: walletIdHex,
            retryUnverifiedConsumption: retryUnverifiedConsumption
        ) {
            // Announced like every other own top-up (ADR-0034), so the watched
            // Identity card raises no Receipt for it. The lock's value is the
            // most it can add.
            if let network = SwiftDashSDKHost.shared.runningNetwork,
               let container = SwiftDashSDKHost.shared.modelContainer,
               let lock = try? Self.persistedLock(txidWire: txidWire, vout: vout, in: container.mainContext),
               lock.amountDuffs > 0 {
                _ = try await IdentityTopUpDidComplete.announcing(
                    walletId: wallet.walletId, network: network, identityId: identityId,
                    suppliedCredits: UInt64(lock.amountDuffs) * PlatformPaymentIdentityFundingPolicy.creditsPerDuff,
                    origin: .holderResume) {
                    try await wallet.resumeTopUpWithAssetLock(
                        identityId: identityId, outPointTxid: txidWire, outPointVout: vout)
                }
            } else {
                // Not announced as IdentityTopUpDidComplete: without the lock row or a network nothing true can be
                // said about its credits. It is still a top-up the holder made.
                _ = try await wallet.resumeTopUpWithAssetLock(
                    identityId: identityId, outPointTxid: txidWire, outPointVout: vout)
                if let network = SwiftDashSDKHost.shared.runningNetwork {
                    IdentityTopUpDidComplete.announceWithoutBalance(
                        walletId: wallet.walletId, network: IdentityShieldedScope.networkKey(network),
                        identityId: identityId, origin: .holderResume)
                }
            }
        }
        DWCurrentUserIdentityInfo.shared.refreshFromSDK()
        return outcome
    }

    /// Whether the resume of an unbound top-up lock (type 2) pays `identityId`: it pays the identity the lock recorded
    /// and nothing else, and refuses a lock that records none (`assetLockRecipientUnknown`). Readers that ask whether
    /// such a lock is an identity's unfinished top-up read it the same way.
    nonisolated static func unboundTopUpResumePays(_ identityId: Data?, recordedIdentity: Data?) -> Bool {
        guard let identityId, let recordedIdentity else { return false }
        return recordedIdentity == identityId
    }

    /// Runs an identity top-up resume while it holds the lock's claim in `registry`, as the coordinator's resumes do
    /// (`beginTransfer`): every surface that resumes (Send's Finish, the details' Retry, Sync Info's recover-all) goes
    /// through `retry`, so a second resume of the same lock is refused as in progress while this one runs.
    /// A resume that ends with the lock consumed (`consumed`) marks it so in `lookup` before the claim goes, as the
    /// coordinator's resumes and the Core sends end (`markInFlightLockConsumed`), so no surface offers to finish it
    /// again before the next snapshot.
    static func claimingLock<T>(
        txidWire: Data, vout: UInt32, registry: ShieldedAssetLocksInFlight = .shared,
        lookup: ShieldedTxLookup = .shared, consumed: (T) -> Bool = { _ in false },
        _ resume: () async throws -> T
    ) async throws -> T {
        let outPoint = ShieldedAssetLocksInFlight.OutPoint(txidWire: txidWire, vout: vout)
        switch registry.admitResume(outPoint, drainOperation: nil) {
        case .walletReloading:
            throw RecoveryError.inProgress(ShieldedAssetLocksInFlight.walletReloadingMessage)
        case .claimedElsewhere:
            DWLogger.log("LOCK-RETRY: identity top-up resume refused, the lock is being consumed by another attempt")
            throw RecoveryError.inProgress(
                ShieldedTransferCoordinator.CoordinatorError.assetLockInFlight.localizedDescription)
        case .admitted:
            break
        }
        defer { registry.release(outPoint) }
        let result = try await resume()
        if consumed(result) { lookup.markConsumed(txidWire: txidWire) }
        return result
    }

    /// Whether a resume's outcome proves the lock consumed: only a transfer this call finished. An "already spent"
    /// report (`completionUnconfirmed`) is unverified: the SDK moves the row to RecoveredFromChain only when a ChainLock
    /// proof arrives in time, else leaves it at its pending status, and the app records the report durably
    /// (`AssetLockProbeStore`). `reading(statusRaw:reportedAlreadySpent:)` reads both as unsettled.
    nonisolated static func consumesLock(_ outcome: Outcome) -> Bool {
        switch outcome {
        case .completed, .addedToOwnShielded: return true
        case .completionUnconfirmed, .submittedAwaitingSync: return false
        }
    }

    /// A funding lock's state, read one way everywhere: consumed (a verified finish, or a proven Max drain), unsettled
    /// (neither paid nor pending: RecoveredFromChain, or Platform reported it already spent, recorded durably in
    /// `AssetLockProbeStore`, whatever status its row still shows), or pending.
    enum LockReading: Equatable {
        case consumed
        case unsettled
        case pending
    }

    nonisolated static func reading(statusRaw: Int, reportedAlreadySpent: Bool) -> LockReading {
        if AssetLockStatus(rawValue: statusRaw)?.isComplete == true { return .consumed }
        if statusRaw == recoveredFromChainStatus || reportedAlreadySpent { return .unsettled }
        return .pending
    }

    /// The reading of the lock at (`txidWire`, `vout`) of `walletId` at `statusRaw`, with the wallet's durable
    /// already-spent reports.
    nonisolated static func reading(statusRaw: Int, walletId: Data, txidWire: Data, vout: UInt32,
                        probes: AssetLockProbeStore = .shared) -> LockReading {
        let walletIdHex = walletId.map { String(format: "%02x", $0) }.joined()
        return reading(statusRaw: statusRaw,
                       reportedAlreadySpent: probes.contains(txidWire, vout: vout, walletIdHex: walletIdHex))
    }

    /// The same reading for a lock's row (`outPointHex` "<display txid>:<vout>").
    nonisolated static func reading(of row: PersistentAssetLock, probes: AssetLockProbeStore = .shared) -> LockReading {
        let parts = row.outPointHex.split(separator: ":")
        guard parts.count == 2, let txidWire = txidWire(fromDisplayHex: String(parts[0])),
              let vout = UInt32(parts[1]) else {
            return reading(statusRaw: row.statusRaw, reportedAlreadySpent: false)
        }
        return reading(statusRaw: row.statusRaw, walletId: row.walletId, txidWire: txidWire, vout: vout, probes: probes)
    }

    /// Unbound identity top-up resume (type 2, a top-up of someone else's identity from Core): the lock pays the
    /// identity its row recorded (dashpay/platform#5931), which the caller does not name, so a recovery never pays
    /// it into this wallet's identity. A lock that records no identity is refused by the SDK
    /// (`assetLockRecipientUnknown`), and logged here.
    private func retryUnboundIdentityTopUp(
        txidWire: Data, vout: UInt32, retryUnverifiedConsumption: Bool
    ) async throws -> Outcome {
        guard let wallet = SwiftDashSDKHost.shared.wallet else { throw RecoveryError.notReady }
        let walletIdHex = wallet.walletId.map { String(format: "%02x", $0) }.joined()
        try await DWIdentityAuthorizer().authorize()
        return try await identityTopUpResumeOutcome(
            txidWire: txidWire, vout: vout, walletIdHex: walletIdHex,
            retryUnverifiedConsumption: retryUnverifiedConsumption
        ) {
            // The identity the lock records, read before the resume: the holder resumed a top-up of it.
            let recipient = SwiftDashSDKHost.shared.modelContainer.flatMap {
                try? Self.persistedLock(txidWire: txidWire, vout: vout, in: $0.mainContext)?.identityRecipient
            }
            do {
                _ = try await wallet.resumeTopUpToRecordedRecipient(outPointTxid: txidWire, outPointVout: vout)
            } catch PlatformWalletError.assetLockRecipientUnknown(let detail, let payment) {
                DWLogger.log("LOCK-RETRY: unbound top-up refused, the lock records no identity to pay")
                throw PlatformWalletError.assetLockRecipientUnknown(detail, payment: payment)
            }
            // Not announced as IdentityTopUpDidComplete: the lock may pay someone else's identity. For the own
            // identity it is a top-up the holder made; another identity's matches no refusal of this wallet.
            if let recipient, let network = SwiftDashSDKHost.shared.runningNetwork {
                IdentityTopUpDidComplete.announceWithoutBalance(
                    walletId: wallet.walletId, network: IdentityShieldedScope.networkKey(network),
                    identityId: recipient, origin: .holderResume)
            }
        }
    }

    /// Classify the network call separately from authorization and readiness refusals.
    func identityTopUpResumeOutcome(
        txidWire: Data, vout: UInt32, walletIdHex: String,
        retryUnverifiedConsumption: Bool = true, submit: () async throws -> Void
    ) async throws -> Outcome {
        if !retryUnverifiedConsumption,
           probeStore.contains(txidWire, vout: vout, walletIdHex: walletIdHex) {
            return .completionUnconfirmed
        }
        do {
            try await submit()
            return .completed
        } catch SDKError.stateTransitionResultUnconfirmed, PlatformWalletError.transactionBroadcastUnconfirmed,
                PlatformWalletError.shieldedSpendUnconfirmed {
            return .submittedAwaitingSync
        } catch PlatformWalletError.assetLockAlreadyConsumed {
            probeStore.record(txid: txidWire, vout: vout, walletIdHex: walletIdHex)
            return .completionUnconfirmed
        } catch {
            failureStore.record(txidWire: txidWire, vout: vout, error: error)
            throw error
        }
    }

    /// Map the transfer coordinator's terminal phase to thrown errors.
    /// `Phase.failed` carries only the display text, so the PIN-cancel is
    /// recognized from the coordinator's typed `lastFailure` — never from
    /// its localized description — and rethrown as `AuthError.cancelled`
    /// so callers keep one cancel contract.
    private static func checkTerminalPhase(_ coordinator: ShieldedTransferCoordinator) throws {
        if let error = terminalError(phase: coordinator.phase, lastFailure: coordinator.lastFailure) {
            throw error
        }
    }

    /// The error `checkTerminalPhase` throws for a coordinator that ended in
    /// `phase` after `lastFailure`, or nil when it did not fail. A refusal
    /// because the lock is in flight, or the wallet is reloading, is
    /// `RecoveryError.inProgress`, which the pass counts as still in
    /// progress, never as a failure.
    static func terminalError(phase: ShieldedTransferCoordinator.Phase, lastFailure: Error?) -> Error? {
        guard case .failed(let message) = phase else { return nil }
        if let failure = lastFailure as? ShieldedTransferCoordinator.CoordinatorError {
            switch failure {
            case .authCancelled:
                return DWIdentityAuthorizer.AuthError.cancelled
            case .assetLockInFlight, .walletReloading:
                return RecoveryError.inProgress(message)
            default:
                break
            }
        }
        return RecoveryError.failed(message, underlying: lastFailure)
    }
}
