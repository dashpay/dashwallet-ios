//
//  ShieldedTransferCoordinator.swift
//  DashWallet
//
//  Drives a single user-initiated transfer: the six internal
//  InternalTransferRoute legs between the wallet's own balances, plus the
//  external Send routes (the withdraw/unshield/platform-withdraw legs with a
//  recipient destination override, shielded → shielded `shieldedTransfer`,
//  and platform → platform `PlatformSendExecutor.transfer`):
//   - PIN/biometric gate via `DWIdentityAuthorizer`.
//   - Shielded-centric legs call `PlatformWalletManager` directly:
//       * Core → Shielded   `shieldedFundFromAssetLock` (Type 18 lock,
//         Halo 2 proof); Platform → Shielded `shieldedShield` (Type 15);
//       * Shielded → Core   `shieldedWithdraw`; Shielded → Platform
//         `shieldedUnshield`.
//   - Core ↔ Platform legs go through `PlatformAddressSyncCoordinator`
//     (the app's platform address-wallet seam): `fundFromCore` (asset-lock
//     address top-up) and `withdrawToCore` (withdrawal of a chosen amount).
//   - Publishes a stage `phase` so the confirm sheet can show a multi-step
//     progress checklist. For the asset-lock route, real stage transitions
//     are mirrored from `PersistentAssetLock.statusRaw` (0/1 → .locking,
//     2/3 → .proving, 4 → .broadcasting) — same polling pattern as
//     `DWIdentityRegistrationCoordinator.startAssetLockPolling`.
//   - Every spend outcome (success, unknown, rejection) tells the sync owner
//     (`shieldedSpendOutcome()`), which evaluates the hold, reads the
//     balances again and asks for passes.
//
//  Scope of this v1:
//   - `fundingAccountIndex`, `shieldedAccount`, `paymentAccount` all pinned
//     to 0 (single-account wallet). Mirrors `DWIdentityRegistrationCoordinator
//     .defaultAccountIndex`.
//   - The internal legs' shielded recipient is the wallet's own default
//     Orchard address — resolved once via
//     `PlatformWalletManager.shieldedDefaultAddress(...)`. The Send screen's
//     external legs pass the recipient's address/raw bytes instead.
//   - No mid-call cancellation. The FFI doesn't expose it; the sheet
//     disables drag-dismiss + Cancel while a transfer is in flight.
//

import Combine
import Foundation
import os
import SwiftData
import SwiftDashSDK

/// How many Orchard actions the app may put in one shielded transition.
///
/// Consensus allows 16 (`system_limits.max_shielded_transition_actions`), but
/// the 20 KiB `system_limits.max_state_transition_size` binds first: the Halo 2
/// proof grows ~2,681 bytes per action. Platform's
/// `seed_pool_batch_fits_max_state_transition_size` test measures 2 actions →
/// 8,294 B, 6 → 19,018 B, 7 → 21,699 B — and the 7-action bundle is rejected,
/// which reaches the app as "State Transition exceeds maximum size of 20480
/// bytes" from DAPI's broadcast check. Rust's pool seeder pins the same bound
/// as `MAX_ACTIONS_PER_BATCH` in `rs-platform-wallet/src/wallet/shielded/seed_pool.rs`.
///
/// Spending more notes than this needs a second transition, which the sweep
/// planner reports as `ShieldedSweepPlan.remainingCredits`.
enum ShieldedActionBudget {
    static let maxActionsPerTransition = 6
}

/// A note-aware full-balance spend plan. Unlike the amount screens' normal
/// affordability reserve, a sweep prices the fee from the notes that will
/// actually enter the Orchard bundle. That keeps a one-note withdrawal from
/// reserving the worst-case fee for a full
/// `ShieldedActionBudget.maxActionsPerTransition` bundle and returning the
/// difference as a persistent change note.
struct ShieldedSweepPlan: Equatable {
    let amountCredits: UInt64
    let feeCredits: UInt64
    let inputCredits: UInt64
    /// Funds that necessarily stay in the pool after this bundle. Normally
    /// zero; non-zero when the notes do not all fit, or when some are worth
    /// less than the fee of the action that would spend them.
    let remainingCredits: UInt64
    /// What a FOLLOW-UP sweep of the leftover notes could actually pay out,
    /// once its own fee is deducted. Zero when the leftovers are dust: they
    /// cost more to spend than they carry, so no later sweep can move them
    /// and telling the user to retry would loop forever.
    let followUpCredits: UInt64
}

struct ShieldedSweepCandidate: Equatable {
    let amountCredits: UInt64
    let inputCredits: UInt64
    let feeCredits: UInt64
    let noteCount: Int
}

/// Pure counterpart of Rust's largest-first shielded note selector. Keeping
/// prefix optimization separate from SwiftData makes the dust/action-fee edge
/// cases deterministic and regression-testable.
enum ShieldedSweepPlanner {
    static func bestCandidate(
        noteValues: [UInt64],
        maxActions: Int = ShieldedActionBudget.maxActionsPerTransition,
        feeForActions: (Int) -> UInt64?
    ) -> ShieldedSweepCandidate? {
        guard maxActions > 0 else { return nil }

        let values = noteValues.sorted(by: >).prefix(maxActions)
        var prefixInput: UInt64 = 0
        var best: ShieldedSweepCandidate?

        for (offset, value) in values.enumerated() {
            let next = prefixInput.addingReportingOverflow(value)
            guard !next.overflow else { return nil }
            prefixInput = next.partialValue

            let noteCount = offset + 1
            guard let fee = feeForActions(max(noteCount, 2)),
                  prefixInput > fee
            else { continue }

            let candidate = ShieldedSweepCandidate(
                amountCredits: prefixInput - fee,
                inputCredits: prefixInput,
                feeCredits: fee,
                noteCount: noteCount)

            // Keep the earlier/smaller prefix on a tie. Rust will stop at that
            // prefix too, and the payout is identical without an extra action.
            if let currentBest = best {
                if candidate.amountCredits > currentBest.amountCredits {
                    best = candidate
                }
            } else {
                best = candidate
            }
        }

        return best
    }

    /// The sweep plan of the persisted unspent `noteValues` (largest first)
    /// once nothing is pending: `.ready` with the exact plan; waiting while
    /// `publishedBalance` does not describe the same notes; insufficient for
    /// the fee when the smallest bundle prices but no note prefix pays more
    /// than its fee; unavailable for an empty or overflowing set, an unpriced
    /// fee, or a plan revalidation refuses.
    static func availability(
        noteValues: [UInt64],
        publishedBalance: UInt64,
        feeForActions: (Int) -> UInt64?
    ) -> ShieldedSweepAvailability {
        guard !noteValues.isEmpty else { return .unavailable }
        let allCredits = noteValues.reduce(into: UInt64(0)) { partial, value in
            let (sum, overflow) = partial.addingReportingOverflow(value)
            partial = overflow ? UInt64.max : sum
        }
        guard allCredits != UInt64.max else { return .unavailable }
        let best = bestCandidate(noteValues: noteValues, feeForActions: feeForActions)
        let exact = best.flatMap {
            revalidate(
                noteValues: noteValues, amountCredits: $0.amountCredits, feeForActions: feeForActions)
        }
        if best != nil, exact == nil { return .unavailable }

        // Persisted notes and the published balance must describe the same
        // snapshot. A mismatch is the post-spend indexing window; do not build
        // a Max plan from stale inputs Rust may already have reserved/spent.
        guard publishedBalance == allCredits else {
            return .waitingForConfirmation(publishedBalance)
        }
        // No candidate: with the smallest bundle priced, no note prefix pays
        // more than its fee; unpriced, the fee is unknown.
        guard let exact else {
            return feeForActions(2) == nil ? .unavailable : .insufficientForFee
        }

        // What a follow-up sweep of the untouched notes could pay out. The
        // planner drops a note whose value is below the fee of the action that
        // would carry it, so a leftover is not automatically sendable later —
        // price it instead of assuming.
        let leftovers = Array(noteValues.dropFirst(exact.noteCount))
        let followUpCredits = bestCandidate(
            noteValues: leftovers,
            feeForActions: feeForActions)?.amountCredits ?? 0

        return .ready(
            ShieldedSweepPlan(
                amountCredits: exact.amountCredits,
                feeCredits: exact.feeCredits,
                inputCredits: exact.inputCredits,
                remainingCredits: allCredits - exact.inputCredits,
                followUpCredits: followUpCredits))
    }

    /// Re-run Rust's iterative selection for the chosen amount and require an
    /// exact spend (`inputs == amount + fee`). A best-prefix plan should never
    /// create change; failing closed here protects against policy drift.
    static func revalidate(
        noteValues: [UInt64],
        amountCredits: UInt64,
        maxActions: Int = ShieldedActionBudget.maxActionsPerTransition,
        feeForActions: (Int) -> UInt64?
    ) -> ShieldedSweepCandidate? {
        let values = noteValues.sorted(by: >)
        guard let initialFee = feeForActions(2) else { return nil }
        var feeEstimate = initialFee

        for _ in 0..<6 {
            let required = amountCredits.addingReportingOverflow(feeEstimate)
            guard !required.overflow else { return nil }

            var accumulated: UInt64 = 0
            var count = 0
            for value in values {
                let next = accumulated.addingReportingOverflow(value)
                guard !next.overflow else { return nil }
                accumulated = next.partialValue
                count += 1
                if accumulated >= required.partialValue { break }
            }
            guard accumulated >= required.partialValue, count <= maxActions,
                  let exactFee = feeForActions(max(count, 2))
            else { return nil }

            let exactRequired = amountCredits.addingReportingOverflow(exactFee)
            guard !exactRequired.overflow else { return nil }
            if accumulated >= exactRequired.partialValue {
                guard accumulated == exactRequired.partialValue else {
                    return nil
                }
                return ShieldedSweepCandidate(
                    amountCredits: amountCredits,
                    inputCredits: accumulated,
                    feeCredits: exactFee,
                    noteCount: count)
            }
            feeEstimate = exactFee
        }

        return nil
    }
}

/// The most one shielded transition can carry from Shielded's stored notes.
enum ShieldedSpendCeiling: Equatable {
    /// Every fee the planner asked for was read: no amount above it fits.
    case known(UInt64)
    /// A fee could not be read: at least this fits, and a larger amount may or may not.
    case atLeast(UInt64)
    /// No unspent note is stored.
    case noNotes
    /// The notes could not be read, or no fee was read for any prefix that might fit.
    case unreadable
}

/// One read of the pool's sweep for a Max tap, with the fee kind it was read for.
typealias ShieldedSweepForMax = (feeKind: PlatformWalletManager.ShieldedFeeKind, availability: ShieldedSweepAvailability)

enum ShieldedSweepAvailability: Equatable {
    case ready(ShieldedSweepPlan)
    /// A previous outgoing activity is still pending, so persisted notes can
    /// temporarily include inputs that Rust has reserved in memory.
    case waitingForConfirmation(UInt64)
    /// The fee priced, but no note prefix pays more than the fee of spending
    /// it: nothing is left to send.
    case insufficientForFee
    /// No plan: Shielded is held or not read, the pool or the fee could not be read or priced, or the
    /// notes cannot fund a sweep.
    case unavailable
}

@MainActor
final class ShieldedTransferCoordinator: ObservableObject {

    enum Phase: Equatable {
        case idle
        case signing
        case locking
        case proving
        case broadcasting
        case success
        /// Broadcast was accepted by relay but its result couldn't be
        /// confirmed (SDK `shieldedSpendUnconfirmed`). Terminal + NON-retryable:
        /// re-submitting risks a double-spend / wasted fee. The effect lands via
        /// the next shielded sync.
        case submittedUnconfirmed
        case failed(String)

        /// Work is running: the sheet must stay up and a tap must not start a
        /// second attempt.
        var isInFlight: Bool {
            switch self {
            case .signing, .locking, .proving, .broadcasting: return true
            case .idle, .success, .submittedUnconfirmed, .failed: return false
            }
        }
    }

    enum Source {
        case core
        case platform
    }

    @Published private(set) var phase: Phase = .idle {
        didSet {
            if !phase.isInFlight {
                releaseInFlightOutPoint()
            }
        }
    }

    /// The typed error behind the current `.failed(_)` phase. `Phase`
    /// carries only display text (that's what the confirm sheets render), so
    /// programmatic callers that must branch on the *kind* of failure —
    /// `AssetLockRecoveryService` telling a PIN cancel from a real error —
    /// read the error itself here rather than matching localized strings.
    /// Cleared when a transfer starts and on `reset()`.
    private(set) var lastFailure: Error?
    /// Whether `lastFailure` proves this payment sent nothing
    /// (`failureProvesNothingSent`). False while there is no failure.
    private(set) var lastFailureSentNothing = false
    /// Whether the payment may be sent again after `lastFailure`
    /// (`failureAllowsSendingAgain`). False while there is no failure.
    private(set) var lastFailureMaySendAgain = false
    /// Set just before this attempt's SDK spend call (`beginLockCall` on the
    /// asset-lock routes); cleared when an attempt begins.
    private(set) var spendCalled = false
    /// Set while an asset lock built for this payment holds its coins: from
    /// the start of a resume, and once a fresh build reported its lock.
    /// Cleared when an attempt begins.
    private var lockHeld = false

    /// The lock to re-check after combining coins when the current failure is
    /// the asset-lock input limit (`CoreCoinConsolidationSheet`); nil otherwise.
    var inputLimitCheck: AssetLockInputLimit.Check? {
        lastFailure.flatMap(AssetLockInputLimit.check(for:))
    }

    /// The miner fee the SDK reported when the current failure refused a lock
    /// over its confirmed fee ceiling; nil otherwise.
    var raisedAssetLockFeeDuffs: UInt64? {
        guard case CoordinatorError.assetLockFeeRose(let feeDuffs)? = lastFailure else { return nil }
        return feeDuffs
    }

    /// The lock a BIP44 Core → Shielded transfer builds for the recipient to receive `recipientAmountDuffs`: the
    /// amount inflated by the Type-18 pool fee. nil for a zero amount, a pool fee that cannot be read, or overflow.
    static func bip44LockValueDuffs(recipientAmountDuffs: UInt64) -> UInt64? {
        guard recipientAmountDuffs > 0, let poolFeeCredits = CoreToShieldedAmountPolicy.poolFeeCredits else {
            return nil
        }
        return CoreToShieldedAmountPolicy.lockValueDuffs(forAmountDuffs: recipientAmountDuffs, poolFeeCredits: poolFeeCredits)
    }

    /// The input check for a Core → Shielded lock of `lockValueDuffs`.
    static func shieldInputCheck(lockValueDuffs: UInt64) -> AssetLockInputLimit.Check {
        AssetLockInputLimit.Check(amountDuffs: lockValueDuffs, inputBudget: AssetLockInputPolicy.platformInputBudget)
    }

    /// What a resume established beyond its terminal phase. `.submittedUnconfirmed`
    /// has two producers — `alreadyConsumedAssetLockResumePhase` (Platform says
    /// this outpoint is already spent) and `handleSpendError`
    /// (`shieldedSpendUnconfirmed`: the transition was accepted but its result
    /// could not be read back) — and only the first is evidence about the
    /// outpoint. Callers that persist a verdict, such as
    /// `AssetLockRecoveryService` writing an already-spent probe, must branch on
    /// this rather than on the phase, which cannot tell the two apart.
    /// Cleared when a transfer starts and on `reset()`.
    private(set) var lastResumeReport: ResumeReport?

    /// The distinctions a terminal phase flattens away.
    enum ResumeReport: Equatable {
        /// Platform reported this exact outpoint already consumed. Not
        /// quorum-authenticated, so it proves there is nothing left to retry
        /// without proving this transfer is what spent it.
        case alreadyConsumed
    }

    /// Which record decided the recipient of the resume this coordinator ran
    /// (`ShieldedResumeRecipient.Source`); nil before the recipient is decided
    /// and for a resume refused before that. Cleared when a transfer starts
    /// and on `reset()`.
    private(set) var lastResumeRecipientSource: ShieldedResumeRecipient.Source?

    /// The resume finished on Platform and paid the wallet's own Shielded
    /// address because nothing recorded where its lock was going. A surface
    /// that cannot know what the interrupted transfer was for reports this as
    /// funds added to the Shielded balance, not as a completed transfer.
    var resumePaidOwnBalanceWithoutRecord: Bool {
        Self.resumePaidOwnBalanceWithoutRecord(phase: phase, source: lastResumeRecipientSource)
    }

    nonisolated static func resumePaidOwnBalanceWithoutRecord(phase: Phase, source: ShieldedResumeRecipient.Source?) -> Bool {
        phase == .success && source == .ownLegacy
    }

    private static let logger = AppLogger(category: "swift-sdk-migration.shielded-transfer")

    /// Matches `PersistentAssetLock.fundingTypeRaw` for
    /// `AssetLockShieldedAddressTopUp` (see
    /// `rs-platform-wallet-ffi/src/asset_lock_persistence.rs`).
    static let shieldedAssetLockFundingType: Int = 5

    /// `PersistentAssetLock.fundingTypeRaw` for `AssetLockAddressTopUp` —
    /// the Core → Platform address-funding lock (same Rust source).
    private static let addressAssetLockFundingType: Int = 4

    /// Same 0.5 s cadence as `DWIdentityRegistrationCoordinator` — enough
    /// for the four observable transitions (Built → Broadcast → IS/CL →
    /// Consumed) without burning CPU.
    private static let assetLockPollInterval: TimeInterval = 0.5

    private var lastAssetLockContext: CoreShieldedDrainContext?

    /// The PIN / biometric gate every spending route runs before it builds
    /// anything. Injected so a test can stop a route there.
    private let authorizeUser: @MainActor () async throws -> Void
    private var assetLockPollingTask: Task<Void, Never>?

    /// Where a resume whose network call threw records the error as the
    /// lock's last failure. Injected so a test reads what it wrote without
    /// touching the shared store.
    private let failureStore: AssetLockFailureStore

    /// The SDK calls the shielded spends make. `nil` = the live adapter over
    /// the host's manager; a test injects a fake so a route is observed
    /// without the host, and then no post-spend resync runs.
    private let spendSDK: ShieldedSpendSDK?

    /// The manager and network a send would run on, as the confirm-time scope check compares them.
    struct LiveSpendScope: Equatable {
        let managerInstance: ObjectIdentifier
        let network: String
    }

    /// For an injected spend SDK, which has no host manager or network: what the scope check reads as live.
    /// `nil` leaves both unchecked.
    private let injectedLiveSpendScope: LiveSpendScope?

    /// The Identity Shielded store a reviewed plan's scope is re-checked against;
    /// `nil` = the app's own (`PlatformAddressSyncCoordinator.shared.identityShielded`).
    private let injectedIdentityShieldedStore: IdentityShieldedAccountStore?

    /// The payer's scope now, which a reviewed contact payment's is re-checked against.
    private let readPayerScope: @MainActor () -> PayerScope?

    /// Tells the sync owner a spend has an outcome; `nil` = the live sync owner (`shieldedSpendOutcome`).
    private let spendOutcome: (@MainActor () -> Void)?

    /// Where every shielded spend starts and ends (`runShieldedSpend`); `nil` = the live sync owner.
    private let injectedSpendGate: ShieldedSpendGate?
    private var spendGate: ShieldedSpendGate { injectedSpendGate ?? PlatformAddressSyncCoordinator.shared }

    /// Reviews that are in flight or already consumed: one review submits at most once.
    private var submittedReviewIds: Set<UUID> = []

    init(
        failureStore: AssetLockFailureStore = .shared,
        authorize: (@MainActor () async throws -> Void)? = nil,
        spendSDK: ShieldedSpendSDK? = nil,
        liveSpendScope: LiveSpendScope? = nil,
        identityShieldedStore: IdentityShieldedAccountStore? = nil,
        payerScope: (@MainActor () -> PayerScope?)? = nil,
        spendOutcome: (@MainActor () -> Void)? = nil,
        spendGate: ShieldedSpendGate? = nil
    ) {
        self.spendOutcome = spendOutcome
        injectedSpendGate = spendGate
        self.failureStore = failureStore
        self.spendSDK = spendSDK
        injectedLiveSpendScope = liveSpendScope
        injectedIdentityShieldedStore = identityShieldedStore
        readPayerScope = payerScope ?? { PayerScope.current() }
        let authorizer = DWIdentityAuthorizer()
        authorizeUser = authorize ?? { try await authorizer.authorize() }
    }

    /// Outpoint (wire-order txid + vout) of the asset lock the most recent
    /// `performAssetLock` or `performWalletDrain` built, as the SDK reported
    /// it, so a failed attempt's "Try again" can RESUME the existing lock
    /// instead of building a second one. Set when a fresh attempt fails,
    /// unless its broadcast was definitely rejected, and when a resume of a
    /// lock is refused (another attempt has it, or a removal is reloading the
    /// wallet). A Max drain records the outpoint it reported too, but its
    /// screens resume a drain from its marker, not from here. Cleared on
    /// `reset()` and at the start of a fresh attempt. A fresh Core → Platform
    /// attempt never sets it.
    private(set) var lastAssetLockOutPoint: ShieldedAssetLocksInFlight.OutPoint?
    /// The one step every asset-lock call takes right before its SDK lock call (the Max drain, the Core to Shielded
    /// and the Core to Platform lock): from here on a failure may have built a lock, so it proves nothing sent only by
    /// the class Rust gave it (`spendCalled`, `failureProvesNothingSent`).
    func beginLockCall() {
        spendCalled = true
        phase = .locking
    }

    /// The lock this coordinator has registered in `ShieldedAssetLocksInFlight`.
    private var inFlightOutPoint: ShieldedAssetLocksInFlight.OutPoint?

    // MARK: - Errors

    enum CoordinatorError: LocalizedError {
        case noWallet
        case noNetwork
        case noModelContainer
        case noManager
        case noShieldedAddress
        case noReceiveAddress
        case noPlatformAddress
        case authCancelled
        case authFailed
        case shieldedBalanceUnavailable
        case shieldedPoolFeeUnavailable
        case addressFundingFeeUnavailable
        case platformShieldCapacityChanged(maxShieldableCredits: UInt64?)
        /// A spend waits for an earlier payment: a sweep's earlier spend still confirming (the credits, nil when not
        /// known: the external send's Max at spend), or an SDK refusal another payment may have caused, raised before
        /// this attempt's spend call (`handleFailure`). Nothing was sent; it may be sent again.
        case shieldedSweepWaiting(UInt64?)
        case shieldedSweepChanged
        case shieldedAmountExceedsBundle(UInt64)
        /// A withdrawal to Core above Platform's maximum withdrawal (`IdentityWithdrawViewModel.maximumWithdrawalCredits`).
        case withdrawalAboveMaximum
        /// A withdrawal to Core below Platform's minimum withdrawal (`IdentityWithdrawViewModel.minimumWithdrawalCredits`).
        case withdrawalBelowMinimum
        case coinJoinDrainRequiresSync
        /// Another attempt is still consuming this asset lock — typically a
        /// transfer waiting for its ChainLock. A second resume would race it.
        case assetLockInFlight
        /// A removed transaction is being dropped and the wallet runtime
        /// reloaded; a transfer started meanwhile would be stopped by it.
        case walletReloading
        /// A Max drain's lock whose recipient cannot be established.
        case drainRecipientUnknown
        /// A Max drain's marker could not be read right now.
        case drainRecipientUnavailable
        /// The store has no row for the lock a resume names (yet: a restore's batched drain can write it later).
        case assetLockRowMissing
        /// A resume named a different recipient than the one its lock was
        /// built for. Nothing was sent; the lock stays tracked.
        case resumeRecipientMismatch
        /// An external Max would now sweep more than the user confirmed.
        case drainBalanceChanged
        /// An external Max drain's preview could not be read again before its lock
        /// (`CoreShieldedDrainService.previewAgain`): the Max is not confirmed.
        case drainPreviewUnreadable(Error)
        /// The SDK's Platform-to-shielded capacity preflight threw before the
        /// proof was built: nothing was authorized or sent.
        case platformShieldPreflightFailed(Error)
        /// The asset lock's build would pay a higher miner fee than the one
        /// confirmed. Nothing was sent; the next confirmation shows this fee.
        case assetLockFeeRose(feeDuffs: UInt64)
        /// An amount-based route was given a source account the SDK does not
        /// spend by amount. Nothing was read or sent.
        case unsupportedSourceAccount
        case transferFailed(Error)

        var errorDescription: String? {
            switch self {
            case .noWallet:
                return String(localized: "Wallet is not ready for transfer", comment: "Internal transfer: error when the wallet is not loaded yet, so the transfer cannot start.")
            case .noNetwork:
                return String(localized: "Network is not configured", comment: "Internal transfer: error when the app has no Dash network (mainnet or testnet) set up.")
            case .noModelContainer:
                return String(localized: "Storage is not configured", comment: "Internal transfer: error when the app's local data storage is not set up.")
            case .noManager:
                return String(localized: "Platform wallet manager unavailable",
                    comment: "Internal transfer: error when the part of the app that manages Dash Platform wallets is not available.")
            case .noShieldedAddress:
                return String(localized: "Shielded address is not bound for this wallet",
                    comment: "Internal transfer: error when this wallet has no private (shielded) address set up yet.")
            case .noReceiveAddress:
                return String(localized: "Could not resolve a destination wallet address",
                    comment: "Internal transfer: error when the wallet could not find its own address to send the funds to.")
            case .noPlatformAddress:
                return String(localized: "Could not resolve a destination Platform Payment address",
                    comment: "Internal transfer: error when the wallet could not find its own Dash Platform address to send the funds to.")
            case .authCancelled:
                return String(localized: "Authentication cancelled",
                    comment: "Error message when the user cancelled the PIN or Face ID / Touch ID prompt, so the action did not run.")
            case .authFailed:
                return String(localized: "Authentication failed", comment: "Error message when the PIN or Face ID / Touch ID check failed, so the action did not run.")
            case .shieldedBalanceUnavailable:
                return String(localized: "Shielded balance is unavailable. Try again after syncing.", comment: "Shielded transfer requires a known balance")
            case .shieldedPoolFeeUnavailable:
                return String(
                    localized: "There was an error, please try again later",
                    comment: "Internal transfer: error when the network fee for moving Core funds to the Shielded balance could not be calculated.")
            case .addressFundingFeeUnavailable:
                return String(
                    localized: "There was an error, please try again later",
                    comment: "Internal transfer: error when the network fee for moving Core funds to the Platform balance could not be calculated.")
            case .platformShieldCapacityChanged(let maxShieldableCredits):
                guard let maxShieldableCredits else {
                    return String(
                        localized: "Your available Platform balance changed, but the new maximum could not be checked. Return to the amount and try again.",
                        comment: "Platform Shield capacity changed but refresh failed")
                }
                let maximum = (maxShieldableCredits / 1000)
                    .formattedDashAmountWithoutCurrencySymbol
                return String(localized: "Your available Platform balance changed. The new maximum is \(maximum) DASH. Review and confirm the transfer again.",
                    comment: "Internal transfer › Confirm: error when the available Platform balance changed before authorization. %@ = the new maximum, a number of Dash.")
            case .shieldedSweepWaiting(let credits?):
                let formatted = (credits / 1000).formattedDashAmountWithoutCurrencySymbol
                return String(localized: "\(formatted) DASH is still confirming. Try again once it settles.",
                    comment: "Internal transfer: error when some private (Shielded) funds are not confirmed yet. %@ = their amount, a number of Dash.")
            case .shieldedSweepWaiting(nil):
                return NotSentReason.earlierPaymentPending.localizedMessage
            case .shieldedSweepChanged:
                return String(
                    localized: "Your Shielded balance changed. Close this confirmation and tap Max again.",
                    comment: "Shielded sweep changed before submit")
            // A ceiling below one duff carries no amount: the notes cannot pay their fee.
            case .shieldedAmountExceedsBundle(let ceiling) where ceiling < PlatformPaymentIdentityFundingPolicy.creditsPerDuff:
                return InternalTransferViewModel.feeReserveExceedsBalanceMessage(.shielded)
            case .shieldedAmountExceedsBundle(let ceiling):
                let formatted = (ceiling / 1000).formattedDashAmountWithoutCurrencySymbol
                return String(localized: "Your Shielded balance is split across notes, and at most \(formatted) DASH of it can be sent in one transaction.",
                    comment: "Internal transfer › Confirm: error, amount above one Shielded transaction's limit; notes = pieces of the balance. %@ = maximum (Dash).")
            case .withdrawalAboveMaximum:
                return IdentityWithdrawViewModel.maximumWithdrawalMessage
            case .withdrawalBelowMinimum:
                return IdentityWithdrawViewModel.minimumWithdrawalMessage
            case .coinJoinDrainRequiresSync:
                return String(
                    localized: "Your wallet is still syncing. Moving your mixed coins to Shielded will be available once it finishes.",
                    comment: "CoinJoin drain blocked while the chain is syncing")
            case .assetLockInFlight:
                return String(
                    localized: "This transfer is still in progress. Check its status again in a few minutes.",
                    comment: "A resume was refused because the same transfer is still running")
            case .walletReloading:
                return ShieldedAssetLocksInFlight.walletReloadingMessage
            case .drainRecipientUnknown:
                return String(
                    localized: "This transfer was started by a Max operation this app can no longer identify, so it cannot be finished from here. Your funds remain locked and safe.",
                    comment: "InternalTransfer recovery: drain recipient unknown")
            case .drainRecipientUnavailable:
                return String(localized: "Wallet unavailable. Try again.", comment: "Internal transfer: error when the wallet that should receive the funds is not available.")
            case .assetLockRowMissing:
                return String(
                    localized: "This transfer's record is not on this device yet. Try again later; your funds remain locked.",
                    comment: "InternalTransfer recovery: no stored row for the asset lock")
            case .resumeRecipientMismatch:
                return String(
                    localized: "This transfer can only be finished to the recipient it was started with. Nothing was sent. Your funds remain locked and safe.",
                    comment: "InternalTransfer recovery: resume recipient differs from the recorded one")
            case .drainBalanceChanged:
                return String(
                    localized: "Your Core balance changed after you reviewed this transfer. Go back and tap Max again.",
                    comment: "Send: external Max drain, balance grew before confirm")
            case .assetLockFeeRose(let feeDuffs):
                let fee = feeDuffs.formattedDashAmountWithoutCurrencySymbol
                return String(
                    localized: "The network fee for this transfer is now \(fee) DASH. Nothing was sent. Review the transfer and confirm it again.",
                    comment: "Internal transfer › Confirm: error when the network fee rose after the user confirmed, so nothing was sent. %@ = the new fee, a number of Dash.")
            case .unsupportedSourceAccount:
                return String(
                    localized: "This balance can't be sent from here yet. Nothing was sent.",
                    comment: "Shielded send refused: the source account is not spent by amount")
            case .drainPreviewUnreadable(let underlying), .platformShieldPreflightFailed(let underlying),
                 .transferFailed(let underlying):
                return underlying.localizedDescription
            }
        }
    }

    // MARK: - Full-balance shielded sweep

    /// Builds the Max plan from the active wallet's persisted unspent notes.
    /// The Rust selector is largest-first and the app caps a transition at
    /// `ShieldedActionBudget.maxActionsPerTransition` actions, so the first
    /// bundle consumes at most that many of the largest notes. Any remainder is
    /// reported to the amount screen instead of being left behind silently.
    ///
    /// Only account 0 (Shielded): the readiness gate and the published balance it compares against are
    /// Shielded's, so a nonzero account answers `.unavailable`. An identity account plans through the SDK's
    /// spend plan instead (ADR-0106).
    static func sweepAvailability(
        feeKind: PlatformWalletManager.ShieldedFeeKind,
        account: UInt32
    ) -> ShieldedSweepAvailability {
        guard account == 0 else { return .unavailable }
        guard let wallet = SwiftDashSDKHost.shared.wallet,
              let modelContainer = SwiftDashSDKHost.shared.modelContainer
        else { return .unavailable }
        let balanceCoordinator = PlatformAddressSyncCoordinator.shared
        return sweepAvailability(
            holds: balanceCoordinator.shieldedHolds, balance: balanceCoordinator.shieldedBalanceState,
            noteValues: {
                unspentNoteValues(in: modelContainer.mainContext, walletId: wallet.walletId, account: account)
            },
            feeForActions: { actionCount in
                try? SwiftDashSDKHost.shared.manager?.estimateShieldedFee(kind: feeKind, numActions: actionCount)
            })
    }

    /// The Max plan of Shielded (account 0) from its unspent `noteValues`: `.unavailable` while the sync owner's
    /// one published hold holds Shielded (a pending transfer, notes not scanned yet, develop's transient zero), and
    /// then no note is read; `.unavailable` too while the notes do not add up to the published balance (a sync that
    /// found a transfer's outputs before it marked the notes it spent). Otherwise the planner's answer
    /// (`ShieldedSweepPlanner.availability`): the plan, too little for the fee, or unavailable.
    static func sweepAvailability(
        holds: ShieldedHoldState, balance: ShieldedBalanceState, noteValues readNoteValues: () -> [UInt64],
        feeForActions: (Int) -> UInt64?
    ) -> ShieldedSweepAvailability {
        guard balance.isAvailable, !holds.isHeld(0) else { return .unavailable }

        let noteValues = readNoteValues()
        let allCredits = noteValues.reduce(into: UInt64(0)) { partial, value in
            let (sum, overflow) = partial.addingReportingOverflow(value)
            partial = overflow ? UInt64.max : sum
        }
        guard let published = balance.credits, allCredits == published else { return .unavailable }
        return ShieldedSweepPlanner.availability(
            noteValues: noteValues, publishedBalance: published, feeForActions: feeForActions)
    }

    /// Whether a spend from the active wallet's account 0 must wait, the one reading every check before the PIN
    /// asks (Send's funding limit, its Max, Confirm's checks before the prompt): the sync owner's one published hold
    /// first (`checkShieldedSpendNow`), then the app's records of an earlier pending spend or a reconciling balance
    /// (`.waiting` with the published Shielded balance: the persisted notes may then include inputs Rust has reserved
    /// in memory). `.unknown` when the holds are not read for this wallet yet or the records cannot be read (no
    /// wallet or store open, a failed fetch).
    static func spendWaitingForConfirmation() -> ShieldedSpendWaiting {
        guard let wallet = SwiftDashSDKHost.shared.wallet,
              let modelContainer = SwiftDashSDKHost.shared.modelContainer
        else { return .unknown }
        let walletId = wallet.walletId
        let balanceCoordinator = PlatformAddressSyncCoordinator.shared
        let holdRefusal: ShieldedSpendRefusal?
        do {
            try balanceCoordinator.checkShieldedSpendNow(account: 0, walletId: walletId)
            holdRefusal = nil
        } catch let refusal as ShieldedSpendRefusal {
            holdRefusal = refusal
        } catch {
            holdRefusal = .balanceNotRead
        }
        let pendingDescriptor = FetchDescriptor<PersistentShieldedActivity>(
            predicate: #Predicate {
                $0.walletId == walletId && $0.accountIndex == 0 && $0.status == 0
            })
        let hasPendingSpend = (try? modelContainer.mainContext.fetch(pendingDescriptor))
            .map { rows in rows.contains { !$0.spentNullifiers.isEmpty } }
        return spendWaiting(
            holdRefusal: holdRefusal, hasPendingSpend: hasPendingSpend,
            reconciling: balanceCoordinator.isShieldedBalanceReconciling,
            publishedBalance: balanceCoordinator.shieldedBalance)
    }

    /// `spendWaitingForConfirmation` over what it read: a held account 0 waits whatever the records say; holds not
    /// read for this wallet, or records not read, are not known; otherwise a pending spend or a reconciling balance
    /// waits.
    nonisolated static func spendWaiting(
        holdRefusal: ShieldedSpendRefusal?, hasPendingSpend: Bool?, reconciling: Bool, publishedBalance: UInt64
    ) -> ShieldedSpendWaiting {
        switch holdRefusal {
        case .some(.held(.pending)), .some(.held(.awaitingScan)): return .waiting(publishedBalance)
        case .some(.balanceNotRead): return .unknown
        case .none: break
        }
        guard let hasPendingSpend else { return .unknown }
        return hasPendingSpend || reconciling ? .waiting(publishedBalance) : .clear
    }

    /// A pending spend is an activity row whose outcome is not settled (status 0) and that carries
    /// the nullifiers of the notes it reserved.
    private static func pendingSpendRows(in context: ModelContext, walletId: Data) -> [PersistentShieldedActivity] {
        let descriptor = FetchDescriptor<PersistentShieldedActivity>(
            predicate: #Predicate { $0.walletId == walletId && $0.status == 0 })
        return ((try? context.fetch(descriptor)) ?? []).filter { !$0.spentNullifiers.isEmpty }
    }

    /// Every pending spend of the wallet, on any of its accounts. Read from the activity rows: the
    /// SDK settles a row in place, so a row that is no longer pending is settled.
    static func pendingShieldedSpends(in context: ModelContext, walletId: Data) -> [PendingShieldedSpend] {
        pendingSpendRows(in: context, walletId: walletId).map {
            PendingShieldedSpend(account: $0.accountIndex, kindTag: $0.kindTag, createdAtMs: $0.createdAtMs)
        }
    }

    /// One line per pending spend with its kind, source and age in whole hours; nothing else, and nothing is sent.
    static func logUnsettledSpendsAtLaunch(
        in context: ModelContext, walletId: Data, now: Date,
        log: (String) -> Void = { DWLogger.log($0) }
    ) {
        for spend in pendingShieldedSpends(in: context, walletId: walletId) {
            log("Pending shielded spend at launch: kind=\(spend.kindTag) \(IdentityShieldedLog.source(spend.account)) "
                + "age=\(spend.ageInWholeHours(now: now))h")
        }
    }

    /// Values of `account`'s unspent notes, largest first; empty when they cannot be read, which plans nothing.
    static func unspentNoteValues(in context: ModelContext, walletId: Data, account: UInt32) -> [UInt64] {
        unspentNoteValuesIfRead(in: context, walletId: walletId, account: account) ?? []
    }

    /// Values of `account`'s unspent notes, largest first; `nil` when the fetch fails.
    static func unspentNoteValuesIfRead(in context: ModelContext, walletId: Data, account: UInt32) -> [UInt64]? {
        let noteDescriptor = FetchDescriptor<PersistentShieldedNote>(
            predicate: PersistentShieldedNote.unspentPredicate(walletId: walletId))
        guard let notes = try? context.fetch(noteDescriptor) else { return nil }
        return notes
            .filter { $0.accountIndex == account }
            .map(\.value)
            .sorted(by: >)
    }

    /// Largest amount the recipient can receive from ONE transition: the best
    /// payout `ShieldedActionBudget` notes of the stored note set can carry
    /// (`recipientCredits(ofSpend:feeKind:)`). A larger amount needs more notes
    /// than the 20 KiB state-transition limit admits, so it would be rejected
    /// at broadcast after the proof was built. Read from the notes and the fee
    /// estimates only, whatever holds Shielded or Max can plan; while the notes
    /// do not match the published balance it is an upper bound.
    static func oneTransactionCeiling(
        feeKind: PlatformWalletManager.ShieldedFeeKind, account: UInt32
    ) -> ShieldedSpendCeiling {
        guard let wallet = SwiftDashSDKHost.shared.wallet,
              let modelContainer = SwiftDashSDKHost.shared.modelContainer,
              let manager = SwiftDashSDKHost.shared.manager,
              let noteValues = unspentNoteValuesIfRead(
                  in: modelContainer.mainContext, walletId: wallet.walletId, account: account)
        else { return .unreadable }
        return oneTransactionCeiling(noteValues: noteValues, feeKind: feeKind) { actionCount in
            try? manager.estimateShieldedFee(kind: feeKind, numActions: actionCount)
        }
    }

    /// The ceiling over `noteValues`: no notes; unreadable without a fee estimate; else the best candidate's payout,
    /// or 0 when no note covers the fee of the action that would carry it.
    static func oneTransactionCeiling(
        noteValues: [UInt64], feeKind: PlatformWalletManager.ShieldedFeeKind, feeForActions: (Int) -> UInt64?
    ) -> ShieldedSpendCeiling {
        guard !noteValues.isEmpty else { return .noNotes }
        // A fee the planner asked for and could not read: a prefix it skipped may carry more than the best one read.
        var unreadFee = false
        let best = ShieldedSweepPlanner.bestCandidate(noteValues: noteValues) { actionCount in
            let fee = feeForActions(actionCount)
            if fee == nil { unreadFee = true }
            return fee
        }
        guard let best else { return unreadFee ? .unreadable : .known(0) }
        let credits = recipientCredits(ofSpend: best.amountCredits, feeKind: feeKind)
        return unreadFee ? .atLeast(credits) : .known(credits)
    }

    /// The ceiling for a screen's amount check, never above `maximumSpendCredits` on a withdrawal (0 when no note
    /// pays its fee); `nil` while it is not known (the screen falls back to its balance envelope, and the coordinator
    /// checks again before the PIN).
    static func spendCeilingCredits(
        feeKind: PlatformWalletManager.ShieldedFeeKind,
        account: UInt32
    ) -> UInt64? {
        switch oneTransactionCeiling(feeKind: feeKind, account: account) {
        case .known(let credits): return min(credits, maximumSpendCredits(feeKind: feeKind) ?? .max)
        case .atLeast, .noNotes, .unreadable: return nil
        }
    }

    /// The new Send's one-transition ceiling for `feeKind` from Shielded: the sweep's answer (`ceilingCredits(of:)`),
    /// so it is nil, and Send's funding limit unread, whenever the published balance is not available, account 0 is
    /// held, or the stored notes do not add up to the published balance. The older screens keep
    /// `spendCeilingCredits`, which reads the notes whatever holds Shielded.
    static func sendSpendCeilingCredits(feeKind: PlatformWalletManager.ShieldedFeeKind) -> UInt64? {
        sendCeilingCredits(
            availability: sweepAvailability(feeKind: feeKind, account: 0),
            notesCeiling: oneTransactionCeiling(feeKind: feeKind, account: 0), feeKind: feeKind)
    }

    /// `sendSpendCeilingCredits` over what it read: the sweep's ceiling, but none while a fee estimate the notes'
    /// ceiling asked for could not be read (the sweep then skips the prefix that fee was for, and its figure is only
    /// a lower bound).
    nonisolated static func sendCeilingCredits(
        availability: ShieldedSweepAvailability, notesCeiling: ShieldedSpendCeiling,
        feeKind: PlatformWalletManager.ShieldedFeeKind
    ) -> UInt64? {
        switch notesCeiling {
        case .atLeast, .unreadable: return nil
        case .known, .noNotes: return ceilingCredits(of: availability, feeKind: feeKind)
        }
    }

    /// The one-transition ceiling a sweep answer gives, in what the recipient
    /// receives (`recipientCredits(ofSpend:feeKind:)`): the plan's payout, which
    /// is by construction the best `ShieldedActionBudget` notes can do, never
    /// above `maximumSpendCredits`; 0 for a pool whose notes cannot pay their
    /// fee (no typed amount is fundable); nil while the notes cannot establish
    /// one (an earlier spend confirming, reconciling, unread or unpriced) — the
    /// old screens then fall back to their balance envelope.
    nonisolated static func ceilingCredits(
        of availability: ShieldedSweepAvailability,
        feeKind: PlatformWalletManager.ShieldedFeeKind
    ) -> UInt64? {
        switch availability {
        case .ready(let plan):
            return min(recipientCredits(ofSpend: plan.amountCredits, feeKind: feeKind),
                       maximumSpendCredits(feeKind: feeKind) ?? .max)
        case .insufficientForFee: return 0
        case .waitingForConfirmation, .unavailable: return nil
        }
    }

    /// The amounts one Shielded spend of `feeKind` may carry whatever the notes
    /// hold: a withdrawal to Core Platform's withdrawal range
    /// (`IdentityWithdrawViewModel.withdrawalCreditsRange`); nil for the kinds
    /// Platform does not bound per transition.
    nonisolated static func spendRange(
        feeKind: PlatformWalletManager.ShieldedFeeKind
    ) -> ClosedRange<UInt64>? {
        switch feeKind {
        case .withdrawal:
            return IdentityWithdrawViewModel.withdrawalCreditsRange
        case .transfer, .unshield, .shieldFromIdentity, .identityTopUpFromPool, .tokenPurchaseFromPool:
            return nil
        }
    }

    /// The most one Shielded spend of `feeKind` may carry: the top of `spendRange`.
    nonisolated static func maximumSpendCredits(
        feeKind: PlatformWalletManager.ShieldedFeeKind
    ) -> UInt64? {
        spendRange(feeKind: feeKind)?.upperBound
    }

    /// What the recipient of a spend of `amountCredits` from the pool
    /// receives: a withdrawal pays the Core fee out of the amount
    /// (`WithdrawalCoreFee`); every other kind delivers the amount.
    nonisolated static func recipientCredits(
        ofSpend amountCredits: UInt64,
        feeKind: PlatformWalletManager.ShieldedFeeKind
    ) -> UInt64 {
        switch feeKind {
        case .withdrawal:
            return WithdrawalCoreFee.recipientCredits(fromGrossCredits: amountCredits)
        case .transfer, .unshield, .shieldFromIdentity, .identityTopUpFromPool, .tokenPurchaseFromPool:
            return amountCredits
        }
    }

    /// Refuses a spend from Shielded while it is held or its holds are not read yet (AC-17), before the PIN, for every
    /// route and amount, Max included; `runShieldedSpend` checks again right before the SDK call.
    private func rejectIfShieldedHeld(account: UInt32, walletId: Data) -> Bool {
        do {
            try spendGate.checkShieldedSpendNow(account: account, walletId: walletId)
            return false
        } catch {
            DWLogger.log("Shielded spend refused before authorization: \(error)")
            handleFailure(error)
            return true
        }
    }

    /// Whether the live SDK spends `account` by amount: Shielded (account 0)
    /// only. Identity Shielded is spent only through the reviewed plan
    /// (`sendReviewedPlan`, ADR-0106).
    static func liveSpendsByAmount(from account: UInt32) -> Bool {
        account == 0
    }

    /// Throws `unsupportedSourceAccount` when `sdk` does not spend `account`
    /// by amount. The amount-based routes call it before any availability
    /// read, address read, authorization or spend, and their catch hands the
    /// error to `handleFailure`, so nothing is sent.
    private func refuseUnsupportedSourceAccount(_ account: UInt32, route: String, sdk: ShieldedSpendSDK) throws {
        guard !sdk.spendsByAmount(from: account) else { return }
        DWLogger.log(
            "Shielded \(route) \(IdentityShieldedLog.source(account)): source account not supported, nothing sent")
        throw CoordinatorError.unsupportedSourceAccount
    }

    /// Why `credits` (what the recipient receives) cannot go in one Shielded spend of `feeKind` whatever the
    /// notes: on a withdrawal to Core, outside Platform's withdrawal range in recipient terms
    /// (`IdentityWithdrawViewModel.withdrawalCreditsRange`, below its minimum or
    /// above `maximumSpendCredits`); nil within it, for a kind with no range, or
    /// with no Shielded kind (the old screens pass nil for a route that spends
    /// no notes). The range check the old screens' Max and amount checks, Send's
    /// Max planner and this coordinator make; preparation and the Identity
    /// dispatch read the same range (`ExternalSendExecutor.withdrawalCreditsRange`),
    /// and the ceiling readers its top (`maximumSpendCredits`).
    nonisolated static func withdrawalRangeError(
        _ credits: UInt64,
        feeKind: PlatformWalletManager.ShieldedFeeKind?
    ) -> CoordinatorError? {
        guard let feeKind, let range = spendRange(feeKind: feeKind), !range.contains(credits) else { return nil }
        return credits < range.lowerBound ? .withdrawalBelowMinimum : .withdrawalAboveMaximum
    }

    /// Fails closed when `amountCredits` is outside the withdrawal range
    /// (`withdrawalRangeError`), on a sweep and a typed amount alike.
    private func rejectIfOutsideWithdrawalRange(
        _ amountCredits: UInt64,
        feeKind: PlatformWalletManager.ShieldedFeeKind
    ) -> Bool {
        guard let error = Self.withdrawalRangeError(amountCredits, feeKind: feeKind) else { return false }
        handleFailure(error)
        return true
    }

    /// Fails closed when a non-sweep amount (what the recipient receives) is outside the withdrawal range or
    /// needs more notes than one transition can carry. The amount screens check this too, but the guard
    /// belongs here as well: it is the last point before authorization and
    /// proof generation, and it covers callers that never ran that check.
    private func rejectIfAboveSpendCeiling(
        _ amountCredits: UInt64,
        feeKind: PlatformWalletManager.ShieldedFeeKind,
        account: UInt32,
        sdk: ShieldedSpendSDK
    ) -> Bool {
        if rejectIfOutsideWithdrawalRange(amountCredits, feeKind: feeKind) { return true }
        if spendSDK == nil {
            guard PlatformAddressSyncCoordinator.shared.shieldedBalanceState.isAvailable else {
                handleFailure(CoordinatorError.shieldedBalanceUnavailable)
                return true
            }
        }
        switch sdk.oneTransactionCeiling(feeKind: feeKind, account: account) {
        case .known(let ceiling):
            guard amountCredits > ceiling else { return false }
            handleFailure(CoordinatorError.shieldedAmountExceedsBundle(ceiling))
        case .atLeast(let carried):
            // A known prefix carries the amount: it goes. Above it the answer needs the fee that was not read.
            guard amountCredits > carried else { return false }
            handleFailure(CoordinatorError.shieldedBalanceUnavailable)
        case .noNotes, .unreadable:
            // No note set to carry the amount, or none that could be read: nothing is sent, the holder retries.
            handleFailure(CoordinatorError.shieldedBalanceUnavailable)
        }
        return true
    }

    // MARK: - Reviewed Identity Shielded plan

    /// Why a reviewed send cannot go, as its outcome.
    struct ReviewedSendRefusal: Error {
        let outcome: IdentityShieldedSendOutcome
    }

    /// The SDK and destination address a reviewed send goes through: the store's scope is still the review's
    /// (`.staleScope`), the host's live wallet, manager and network resolve (the wallet not running,
    /// `.refused(.balanceNotRead)`, which leaves the review confirmable) and match the review (`.staleScope`), and the
    /// destination account has its default address (`.rejected` when it has none; a failed read is
    /// `.refused(.balanceNotRead)`, the review stays confirmable). Each refusal is logged.
    private func reviewedSendTarget(
        _ review: IdentityShieldedReview, line: String
    ) -> Result<(ShieldedSpendSDK, Data), ReviewedSendRefusal> {
        let store = injectedIdentityShieldedStore ?? PlatformAddressSyncCoordinator.shared.identityShielded
        guard store.scope == review.scope else {
            DWLogger.log("\(line) refused, scope changed since review")
            return .failure(ReviewedSendRefusal(outcome: .staleScope))
        }
        let environment: SpendEnvironment
        do {
            environment = try resolveSpendEnvironment()
        } catch {
            DWLogger.log("\(line) refused, wallet not running: \(AppLogMessage.errorSummary(error))")
            return .failure(ReviewedSendRefusal(outcome: .refused(.balanceNotRead)))
        }
        do {
            // The store's scope arrives by notification; the wallet and manager the send uses are read live.
            guard Self.matchesReviewedScope(
                review, walletId: environment.sdk.walletId, managerInstance: environment.liveScope?.managerInstance,
                network: environment.liveScope?.network) else {
                DWLogger.log("\(line) refused, live wallet differs from the review")
                return .failure(ReviewedSendRefusal(outcome: .staleScope))
            }
            guard let address = try environment.sdk.shieldedDefaultAddress(account: review.destinationAccount),
                  address.count == 43
            else {
                DWLogger.log("\(line) refused, no destination address")
                return .failure(ReviewedSendRefusal(outcome: .rejected))
            }
            return .success((environment.sdk, address))
        } catch {
            // A failed read proves nothing about the destination: nothing was sent and the review stays confirmable.
            DWLogger.log("\(line) refused, destination unavailable: \(AppLogMessage.errorSummary(error))")
            return .failure(ReviewedSendRefusal(outcome: .refused(.balanceNotRead)))
        }
    }

    /// Sends the plan the holder reviewed, from `review.sourceAccount` to the default address of
    /// `review.destinationAccount`: the one-submit and in-flight guard (`.busy`), the held-source gate, and
    /// `reviewedSendTarget` — the scope against the store (`.staleScope`), the host's live manager, wallet, running
    /// network and model container (`.refused(.balanceNotRead)` when one is missing, the review stays confirmable),
    /// their match with the review (`.staleScope`) and the destination's default address (`.rejected` when it is
    /// missing, `.refused(.balanceNotRead)` when its read fails) — all before the PIN / biometric check (`.authCancelled`), and the target again after
    /// it, then the SDK's
    /// plan-bound transfer once: `.confirmed`; `.planChanged` when the notes moved (nothing sent); `.rejected`
    /// when the error proves nothing was sent; otherwise `.unknown`. Never retries. The send runs through the sync
    /// owner's gate (`runShieldedSpend`), which hears every outcome and reads the balances again.
    func sendReviewedPlan(_ review: IdentityShieldedReview) async -> IdentityShieldedSendOutcome {
        let line = "Identity shielded send \(IdentityShieldedLog.source(review.sourceAccount)):"
        guard !phase.isInFlight, submittedReviewIds.insert(review.id).inserted else {
            DWLogger.log("\(line) refused, busy")
            return .busy
        }
        // A held source, and a wallet that does not run, are refused before the PIN, as every route's are (AC-17):
        // nothing could be sent, and the review stays confirmable. The gate checks again at the send.
        do {
            guard let walletId = spendSDK?.walletId ?? SwiftDashSDKHost.shared.wallet?.walletId else {
                throw ShieldedSpendRefusal.balanceNotRead
            }
            try spendGate.checkShieldedSpendNow(account: review.sourceAccount, walletId: walletId)
        } catch {
            submittedReviewIds.remove(review.id)
            DWLogger.log("\(line) refused before authorization, \(error)")
            return (error as? ShieldedSpendRefusal).map(IdentityShieldedSendOutcome.refused) ?? .busy
        }
        // A scope, wallet or destination that already rules the send out is refused before the PIN as well, with
        // the outcome it has after the PIN.
        if case .failure(let refusal) = reviewedSendTarget(review, line: "\(line) before authorization") {
            if case .refused = refusal.outcome { submittedReviewIds.remove(review.id) }
            return refusal.outcome
        }
        // A route's own outcome on this coordinator (a submitted or failed transfer) stays when the review ends.
        let routePhase = phase
        phase = .signing
        defer { phase = routePhase }

        do {
            try await authorize()
        } catch {
            // A refused check sends nothing and leaves the review confirmable again.
            submittedReviewIds.remove(review.id)
            DWLogger.log("\(line) refused, authorization not given")
            return .authCancelled
        }

        // Checked again after the PIN: the scope or the wallet can change while it is asked.
        let sdk: ShieldedSpendSDK
        let recipient: Data
        switch reviewedSendTarget(review, line: line) {
        case .success(let target):
            (sdk, recipient) = target
        case .failure(let refusal):
            if case .refused = refusal.outcome { submittedReviewIds.remove(review.id) }
            return refusal.outcome
        }

        phase = .broadcasting
        DWLogger.log("\(line) sending")
        let outcome: IdentityShieldedSendOutcome
        var deciding = ""
        do {
            try await runShieldedSpend(account: review.sourceAccount, walletId: sdk.walletId, gate: spendGate) {
                // Marks the attempt's SDK spend call (`SpendFailureProof`); the outcome is this send's own, read
                // below with the same proof, and the route's stored outcome stays.
                spendCalled = true
                return try await sdk.shieldedTransfer(
                    account: review.sourceAccount, recipientRaw43: recipient, plan: review.plan)
            }
            outcome = .confirmed
        } catch let refusal as ShieldedSpendRefusal {
            // The sync owner refused before the SDK call: a transfer holds the source, nothing was sent, and the
            // review stays confirmable.
            submittedReviewIds.remove(review.id)
            DWLogger.log("\(line) refused, \(refusal)")
            return .refused(refusal)
        } catch PlatformWalletError.shieldedPlanChanged {
            outcome = .planChanged
        } catch {
            outcome = Self.provesNothingWasSent(error) ? .rejected : .unknown
            deciding = ": \(AppLogMessage.errorSummary(error))"
        }
        // The sync owner heard the outcome from `runShieldedSpend`: the balances it touched are read again.
        DWLogger.log("\(line) settled \(outcome)\(deciding)")
        return outcome
    }

    /// Whether a failed reviewed send proves nothing moved: Rust's class of the failure (`delivery == .notSent`), the
    /// same proof the sync owner's gate reads for the hold (`SpendFailureProof`), never a list of error cases. Every
    /// other error, `shieldedSpendUnconfirmed` and `transactionBroadcastUnconfirmed` included, leaves it unknown
    /// whether money moved (AC-16, AC-10).
    static func provesNothingWasSent(_ error: Error) -> Bool {
        SpendFailureProof.sentNothing(error, afterSpendCall: true)
    }

    /// Sends a reviewed contact payment as the SDK's plan-bound tip, through the steps of a reviewed Identity
    /// Shielded plan (`sendReviewedPlan`): the in-flight guard (`.busy`) and the one-submit guard
    /// (`.alreadySubmitted`), the held-source gate (`.refused`, the review stays confirmable) and the scope check
    /// (`contactPaymentSDK`: the payer's scope and the live wallet, manager and network against the review,
    /// `.staleScope`, also when the wallet does not run), all before the PIN / biometric check (`.authCancelled`),
    /// and the scope again after it; then exactly one tip of the reviewed plan to the reviewed recipient, with no
    /// memo, through the sync owner's gate (`runShieldedSpend`). `.sent` when the SDK returns; `.refused` when the
    /// gate refused before the SDK call; otherwise the SDK's error unchanged, for the outcome table to read. Never
    /// retries.
    func sendContactPayment(_ review: ContactPaymentReview) async -> ContactPaymentSendOutcome {
        let line = "Contact payment \(ContactPaymentLog.source(review.source)):"
        guard !phase.isInFlight else {
            DWLogger.log("\(line) refused, busy")
            return .busy
        }
        guard submittedReviewIds.insert(review.id).inserted else {
            DWLogger.log("\(line) refused, already submitted")
            return .alreadySubmitted
        }
        // A held source, and a wallet that does not run, are refused before the PIN, as every route's are: nothing
        // could be sent, and the review stays confirmable. The gate checks again at the send.
        if let refusal = contactPaymentGateRefusal(review, line: line) {
            submittedReviewIds.remove(review.id)
            return refusal
        }
        // A scope that already rules the payment out is refused before the PIN as well.
        guard contactPaymentSDK(review, line: "\(line) before authorization") != nil else { return .staleScope }
        // A route's own outcome on this coordinator (a submitted or failed transfer) stays when the payment ends.
        let routePhase = phase
        phase = .signing
        defer { phase = routePhase }

        do {
            try await authorize()
        } catch {
            // A refused check sends nothing and leaves the review confirmable again.
            submittedReviewIds.remove(review.id)
            DWLogger.log("\(line) refused, authorization not given")
            return .authCancelled
        }

        // Checked again after the PIN: the scope or the wallet can change while it is asked.
        guard let sdk = contactPaymentSDK(review, line: line) else { return .staleScope }

        phase = .broadcasting
        DWLogger.log("\(line) sending")
        let outcome: ContactPaymentSendOutcome
        do {
            // The one proof decides the hold (`SpendFailureProof`): a refusal another payment causes keeps the source
            // held until a pass, since that payment may be this same one (owner, 2026-12-21).
            try await runShieldedSpend(account: review.sourceAccount, walletId: sdk.walletId, gate: spendGate) {
                // Marks the attempt's SDK spend call (`SpendFailureProof`); the outcome is this payment's own, read
                // by the outcome table, and the route's stored outcome stays.
                spendCalled = true
                try await sdk.shieldedTip(review)
            }
            outcome = .sent
            DWLogger.log("\(line) settled sent")
        } catch let refusal as ShieldedSpendRefusal {
            // The sync owner refused before the SDK call: nothing was sent, and the review stays confirmable.
            submittedReviewIds.remove(review.id)
            DWLogger.log("\(line) refused, \(refusal)")
            return .refused(refusal)
        } catch {
            outcome = .failed(error as? PlatformWalletError ?? .unknown(AppLogMessage.errorSummary(error)))
            DWLogger.log("\(line) settled failed: \(AppLogMessage.errorSummary(error))")
        }
        // The sync owner heard the outcome from `runShieldedSpend`: the balances it touched are read again.
        return outcome
    }

    /// The refusals `sendContactPayment` answers before its PIN, asked without sending or marking anything: another
    /// send of this coordinator running, this review submitted already, a held or unread source or a wallet that does
    /// not run, a scope that rules the payment out. nil when none applies now. Confirm's Send asks them before its
    /// prompt, through the runner's door (`InternalTransferRunner.contactPaymentRefusal`).
    func contactPaymentRefusal(_ review: ContactPaymentReview) -> ContactPaymentSendOutcome? {
        let line = "Contact payment \(ContactPaymentLog.source(review.source)): before Confirm's prompt"
        guard !phase.isInFlight else {
            DWLogger.log("\(line), refused, busy")
            return .busy
        }
        guard !submittedReviewIds.contains(review.id) else {
            DWLogger.log("\(line), refused, already submitted")
            return .alreadySubmitted
        }
        if let refusal = contactPaymentGateRefusal(review, line: line) { return refusal }
        guard contactPaymentSDK(review, line: line) != nil else { return .staleScope }
        return nil
    }

    /// The sync owner's last check before the PIN (`checkShieldedSpendNow`) for the review's paying account: a held or
    /// unread source, or no running wallet, as `.refused`. Marks nothing.
    private func contactPaymentGateRefusal(_ review: ContactPaymentReview, line: String) -> ContactPaymentSendOutcome? {
        do {
            guard let walletId = spendSDK?.walletId ?? SwiftDashSDKHost.shared.wallet?.walletId else {
                throw ShieldedSpendRefusal.balanceNotRead
            }
            try spendGate.checkShieldedSpendNow(account: review.sourceAccount, walletId: walletId)
            return nil
        } catch {
            DWLogger.log("\(line) refused before authorization, \(AppLogMessage.errorSummary(error))")
            return (error as? ShieldedSpendRefusal).map(ContactPaymentSendOutcome.refused) ?? .busy
        }
    }

    /// The spend SDK a reviewed contact payment goes through: the payer's scope is still the review's, and the host's
    /// live wallet, manager and network resolve and match the review. nil, logged, otherwise.
    private func contactPaymentSDK(_ review: ContactPaymentReview, line: String) -> ShieldedSpendSDK? {
        guard review.scope.stillHolds(in: readPayerScope()) else {
            DWLogger.log("\(line) refused, scope changed since review")
            return nil
        }
        let environment: SpendEnvironment
        do {
            environment = try resolveSpendEnvironment()
        } catch {
            DWLogger.log("\(line) refused, wallet not running: \(AppLogMessage.errorSummary(error))")
            return nil
        }
        // The payer's scope is read from the app's wallet state; the wallet and manager the send uses are read live.
        guard Self.matchesContactPaymentScope(
            review, walletId: environment.sdk.walletId, managerInstance: environment.liveScope?.managerInstance,
            network: environment.liveScope?.network) else {
            DWLogger.log("\(line) refused, live wallet differs from the review")
            return nil
        }
        return environment.sdk
    }

    /// The live wallet, manager and network are the ones the contact payment was reviewed in.
    static func matchesContactPaymentScope(
        _ review: ContactPaymentReview, walletId: Data, managerInstance: ObjectIdentifier?, network: String?
    ) -> Bool {
        walletId == review.scope.walletId
            && (managerInstance.map { $0 == review.scope.managerInstance } ?? true)
            && (network.map { $0 == review.scope.network } ?? true)
    }

    /// The live wallet, manager and network, and the review's identity account, all belong to the reviewed
    /// scope. Shielded is account 0; the other side is the scope identity's account. The manager and network
    /// are `nil` only for an injected spend SDK created without a `liveSpendScope`; then neither is checked.
    static func matchesReviewedScope(
        _ review: IdentityShieldedReview, walletId: Data, managerInstance: ObjectIdentifier?, network: String?
    ) -> Bool {
        let identityAccount = IdentityShieldedAccountStore.accountBase + review.scope.identityIndex
        let accounts = [review.sourceAccount, review.destinationAccount]
        return walletId == review.scope.walletId
            && (managerInstance.map { $0 == review.scope.managerInstance } ?? true)
            && (network.map { $0 == review.scope.network } ?? true)
            && accounts.contains(0) && accounts.contains(identityAccount)
    }

    /// The Core fee rate, in duffs per byte, of a shielded withdrawal the external send plans with the SDK: its plan
    /// is made at this rate and the withdrawal runs at the same one, the rate every withdrawal pays (`WithdrawalCoreFee`).
    nonisolated static var withdrawalCoreFeePerByte: UInt32 { WithdrawalCoreFee.ratePerByte }

    /// What a spend of `feeKind` carries for its recipient to receive `recipientCredits`: a withdrawal adds the Core
    /// fee (`WithdrawalCoreFee`); every other kind carries the amount. The inverse of `recipientCredits(ofSpend:)`.
    nonisolated static func spendCredits(
        forRecipientCredits recipientCredits: UInt64,
        feeKind: PlatformWalletManager.ShieldedFeeKind
    ) -> UInt64 {
        switch feeKind {
        case .withdrawal:
            return WithdrawalCoreFee.grossCredits(forRecipientCredits: recipientCredits)
        case .transfer, .unshield, .shieldFromIdentity, .identityTopUpFromPool, .tokenPurchaseFromPool:
            return recipientCredits
        }
    }

    /// The credits a Shielded spend from `account` submits; `amountCredits` is what the recipient receives. With an SDK
    /// plan the SDK checks the plan against the notes when it spends, so the planned amount (`ShieldedSpendPlan.amount`,
    /// which for a withdrawal carries the Core fee) is submitted as is. A sweep (a Max) goes only while it is still the
    /// whole sweep (`sweepRefusalAtSpend`), re-planned for the withdrawal's destination `toCoreAddress`. nil after the
    /// failure is reported.
    private func submittableAmount(
        _ amountCredits: UInt64,
        sweepAll: Bool,
        feeKind: PlatformWalletManager.ShieldedFeeKind,
        account: UInt32,
        sdk: ShieldedSpendSDK,
        plan: ShieldedSpendPlan?,
        toCoreAddress: String? = nil
    ) async -> UInt64? {
        guard let plan else {
            return submittableAmount(amountCredits, sweepAll: sweepAll, feeKind: feeKind, account: account, sdk: sdk)
        }
        guard sweepAll else { return plan.amount }
        // TODO(shielded-sweep-at-spend): a note that arrives between this re-plan and the spend's own note lock is
        // still left out of the Max; a sweep flag on the SDK's planned spend, checked under that lock, would close it.
        if let refusal = await Self.sweepRefusal(
            plan: plan, toCoreAddress: toCoreAddress, sdk: sdk, account: account) {
            handleFailure(refusal)
            return nil
        }
        return plan.amount
    }

    /// Why the sweep `plan` is no longer sent now (`sweepRefusalAtSpend`), re-planned over `manager`'s account 0 at
    /// the plan's own kind and Core fee rate, a withdrawal for its destination `toCoreAddress` as it was planned
    /// (`LiveShieldedSpendPlanner`). The one reading of a Shielded Max: `submittableAmount` runs it at spend, and the
    /// external send runs it before Confirm's prompt (`LiveShieldedPlatformSend.refusalBeforeSend`).
    static func sweepRefusal(
        plan: ShieldedSpendPlan, toCoreAddress: String?, sdk: ShieldedSpendSDK, account: UInt32
    ) async -> Error? {
        await sweepRefusalAtSpend(plannedDigest: plan.digest, isSpendWaiting: { Self.spendWaitingForConfirmation() }) {
            switch plan.kind {
            case .withdrawal:
                guard let toCoreAddress else { throw ShieldedSpendPlanRefused(reason: .failed) }
                return try await sdk.shieldedPlanWithdrawal(
                    account: account, toCoreAddress: toCoreAddress, amount: .sweepAll,
                    coreFeePerByte: plan.coreFeePerByte).digest
            case .transfer, .unshield, .identityTopUp:
                return try await sdk.shieldedPlanSpend(
                    account: account, kind: plan.kind, amount: .sweepAll, coreFeePerByte: nil).digest
            }
        }
    }

    /// `sweepRefusal` on the host's manager, for the main Shielded account the new Send spends from.
    static func sweepRefusal(
        plan: ShieldedSpendPlan, toCoreAddress: String?, manager: PlatformWalletManager, walletId: Data
    ) async -> Error? {
        await sweepRefusal(
            plan: plan, toCoreAddress: toCoreAddress, sdk: LiveShieldedSpendSDK(manager: manager, walletId: walletId),
            account: 0)
    }

    /// Why a planned sweep is no longer sent at spend, or nil when it still is. An earlier spend still confirming waits
    /// (`shieldedSweepWaiting`, no amount), without asking the SDK. Otherwise a fresh `.sweepAll` plan (`replan`) must
    /// select the same notes (`plannedDigest`): another selection, or notes the SDK reads as changed (short, too many,
    /// out of range, changed), is a Max not confirmed (`shieldedSweepChanged`), which Send plans again. Any other
    /// refusal of that plan is not sent, as only a plan ran (`ShieldedSpendPlanRefused`: a recovery to finish, or a
    /// failure with Retry), and an earlier payment that blocks it waits.
    nonisolated static func sweepRefusalAtSpend(
        plannedDigest: Data, isSpendWaiting: @MainActor () -> ShieldedSpendWaiting, replan: () async throws -> Data
    ) async -> Error? {
        switch await isSpendWaiting() {
        case .clear:
            break
        case .waiting:
            DWLogger.log("Shielded Max at spend: an earlier spend still confirms")
            return CoordinatorError.shieldedSweepWaiting(nil)
        case .unknown:
            DWLogger.log("Shielded Max at spend: earlier spends cannot be read; Retry")
            return ShieldedSpendPlanRefused(reason: .failed)
        }
        do {
            guard try await replan() == plannedDigest else {
                DWLogger.log("Shielded Max at spend: the sweep selects other notes")
                return CoordinatorError.shieldedSweepChanged
            }
            DWLogger.log("Shielded Max at spend: the sweep still selects the planned notes")
            return nil
        } catch {
            let refusal = ShieldedRefusal.read(error, earlierSpendWaiting: await isSpendWaiting())
            DWLogger.log("Shielded Max at spend: re-plan refused refusal=\(refusal) cause=\(SendDecision.errorName(error))")
            switch refusal {
            case .earlierPaymentPending, .blockedByAnotherPayment:
                return CoordinatorError.shieldedSweepWaiting(nil)
            case .notesShort, .tooManyNotes, .outsideWithdrawalRange, .planChanged:
                return CoordinatorError.shieldedSweepChanged
            // Only a plan ran: nothing was dispatched.
            case .needsRecovery:
                return ShieldedSpendPlanRefused(reason: .needsRecovery)
            case .permanent:
                return ShieldedSpendPlanRefused(reason: .shieldedNeedsUpdate)
            // `recipientShortOfLink` is the app's own reading of a link at Continue; `read` never returns it.
            case .unreadable, .recipientShortOfLink:
                return ShieldedSpendPlanRefused(reason: .failed)
            }
        }
    }

    /// The credits a Shielded spend submits, `amountCredits` being what the recipient receives: on a sweep, the plan
    /// re-priced against the notes as they stand now, whose recipient must still receive `amountCredits` within the
    /// withdrawal range; otherwise `amountCredits` within the one-transition ceiling, carried with a withdrawal's Core
    /// fee (`spendCredits(forRecipientCredits:feeKind:)`). nil after the failure is reported, before authorization.
    private func submittableAmount(
        _ amountCredits: UInt64,
        sweepAll: Bool,
        feeKind: PlatformWalletManager.ShieldedFeeKind,
        account: UInt32,
        sdk: ShieldedSpendSDK
    ) -> UInt64? {
        guard sweepAll else {
            return rejectIfAboveSpendCeiling(amountCredits, feeKind: feeKind, account: account, sdk: sdk)
                ? nil : Self.spendCredits(forRecipientCredits: amountCredits, feeKind: feeKind)
        }
        switch sdk.sweepAvailability(feeKind: feeKind, account: account) {
        case .ready(let plan) where Self.recipientCredits(ofSpend: plan.amountCredits, feeKind: feeKind) == amountCredits:
            return rejectIfOutsideWithdrawalRange(amountCredits, feeKind: feeKind) ? nil : plan.amountCredits
        case .waitingForConfirmation(let credits):
            handleFailure(CoordinatorError.shieldedSweepWaiting(credits))
            return nil
        case .ready, .insufficientForFee, .unavailable:
            handleFailure(CoordinatorError.shieldedSweepChanged)
            return nil
        }
    }

    // MARK: - Public API

    /// Whole eligible-wallet intent. Correlation uses this call's durable UUID,
    /// never the newest asset lock or a timestamp shared with another caller.
    /// `recipient` is written into that marker before dispatch. The SDK also
    /// records it on the lock's row before broadcast; a resume reads the
    /// marker's only for a row the SDK tracked before it recorded recipients.
    func performWalletDrain(_ confirmation: CoreShieldedDrainConfirmation, recipient: CoreShieldedDrainRecipient = .ownWallet) async {
        guard beginTransfer() else { return }
        lastAssetLockOutPoint = nil
        Self.logger.info("🛡️ SHIELD-TX :: wallet drain external=\(recipient.isExternal)")
        // As in `performAssetLock`: activity from here on, so a removal cannot
        // reload the runtime while this drain authorizes and builds its lock.
        guard ShieldedAssetLocksInFlight.shared.beginFundingCall() else {
            handleFailure(CoordinatorError.walletReloading)
            return
        }
        defer { ShieldedAssetLocksInFlight.shared.endFundingCall() }
        let service = CoreShieldedDrainService()
        let env: Environment
        let operation: CoreShieldedDrainOperation
        do {
            try await authorize()
            _ = try service.manager(for: confirmation.context)
            guard SyncingActivityMonitor.shared.state == .syncDone else {
                throw CoreShieldedDrainService.ServiceError.requiresSync
            }
            guard try await service.pending(confirmation.context) == nil else {
                throw CoreShieldedDrainFileStore.StoreError.pendingOperation
            }
            let manager = try service.manager(for: confirmation.context)
            guard SyncingActivityMonitor.shared.state == .syncDone else {
                throw CoreShieldedDrainService.ServiceError.requiresSync
            }
            if recipient.isExternal {
                // The drain sweeps whatever is eligible when it builds. For
                // the wallet's own address any excess is harmless; for a third
                // party it is money the user never saw on the confirm sheet.
                // This re-read refuses growth that happened before it; it does
                // not bind the SDK's own input selection that follows.
                // TODO(drain-balance-cap): pass the confirmed candidate balance
                // as a limit the SDK enforces on the inputs it selects, once
                // the drain accepts one (dashpay/platform#5607).
                // The shared re-read (`CoreShieldedDrainService.previewAgain`): a changed wallet, network or manager
                // is `contextChanged` here ("Select Max again"), a failed read a Max not confirmed
                // (`drainPreviewUnreadable`, worded as the read's own error).
                let preview = try await CoreShieldedDrainService.previewAgain(
                    begunWith: manager,
                    read: { try await manager.shieldedWalletDrainPreview(walletId: confirmation.context.walletId) },
                    currentManager: { try service.manager(for: confirmation.context) },
                    contextChanged: CoreShieldedDrainService.ServiceError.contextChanged,
                    logPrefix: "Shielded drain")
                guard Self.drainStillMatches(preview, confirmation) else {
                    throw CoordinatorError.drainBalanceChanged
                }
            }
            // No cancellation check, unlike `performAssetLock`'s `executionRefusal`: every caller starts a drain in a
            // task it never stores or cancels (Confirm, the old Send, Internal Transfer).
            // TODO(drain-cancel, dashwallet-ios#1668): once a caller can cancel a drain, refuse a cancelled task
            // before the executor's confirmation read (`LiveCoreTwoStepSend.drainConfirmation`) and here, and decide how
            // `CoreShieldedDrainService.previewAgain` reads a cancellation (today a Max not confirmed).
            env = try resolveEnvironment()
            operation = try service.prepare(confirmation.context, recipient: recipient)
        } catch {
            handleFailure(error)
            return
        }

        // The drain reports no built lock, only its outpoint once it returns,
        // while the lock's row carries the operation id from the moment it is
        // persisted. Claimed by that id for the whole call, so no surface
        // offers to finish, and no resume starts on, a lock still waiting for
        // its proof. A completed drain keeps the claim until the lock's row
        // reads as no longer pending (`releaseDrainClaim`).
        var completed = false
        ShieldedAssetLocksInFlight.shared.claimDrain(operation.id)
        defer { Self.releaseDrainClaim(operation.id, completed: completed) }

        beginLockCall()
        let result = await env.manager.shieldedFundFromWalletDrain(
            walletId: env.walletId, operationId: operation.id,
            recipientRaw43: Self.drainRecipientRaw43(operation.recipient, ownAddress: env.shieldedRecipient),
            minimumLockDuffs: confirmation.estimatedLockDuffs)
        if let outpoint = result.outpoint {
            lastAssetLockOutPoint = .init(txidWire: outpoint.txidWire, vout: outpoint.vout)
        }
        // Not marked consumed in `ShieldedTxLookup`, unlike a fresh
        // `performAssetLock`: a drain's `.completed` may rest on an
        // unauthenticated "already consumed" report, and a consumed mark would
        // hide the lock from every recovery surface for the session.
        if case .completed = result.drainVerdict { completed = true }
        do {
            try service.settle(operation, outcome: result)
        } catch {
            // The result may be successful but cleanup failed. Keep the marker
            // and resolve it by UUID before allowing another drain.
            phase = .submittedUnconfirmed
            await ShieldedTxLookup.shared.refresh(reason: "wallet-drain-settle-failed")
            NotificationCenter.default.post(name: .swiftDashSDKTransactionProjectionDidChange, object: nil)
            scheduleShieldedResync(manager: env.manager)
            return
        }
        switch result.drainVerdict {
        case .notSent:
            handleFailure(
                Self.drainNotSentFailure(result.error), sentNothing: Self.drainNotSentProvesNothingSent(result.error),
                maySendAgain: result.error.map(Self.sdkAllowsRunningAgain) ?? true)
            return
        case .pending:
            phase = .submittedUnconfirmed
        case .completed:
            phase = .broadcasting
            phase = .success
        }
        await ShieldedTxLookup.shared.refresh(reason: "wallet-drain-settled")
        NotificationCenter.default.post(name: .swiftDashSDKTransactionProjectionDidChange, object: nil)
        scheduleShieldedResync(manager: env.manager)
    }

    /// Route 1: BIP44 Core UTXOs → asset-lock → Type 18 shield.
    /// Stages: `.signing → .locking → .proving → .broadcasting → .success`.
    /// The intermediate stages are polled from `PersistentAssetLock.statusRaw`;
    /// the SDK returns `Void` only on `Consumed`/success.
    ///
    /// Which balance funds the asset lock.
    enum AssetLockFundingSource: Equatable {
        /// Amount the shielded recipient receives, coin-selected from the
        /// BIP44 spendable balance — the historical route behind the internal
        /// transfer and Send. The coordinator locks this plus the Type-18
        /// pool fee on top. `maxFeeDuffs` is the lock's miner fee the user
        /// confirmed: the SDK refuses a build that pays more, and `nil` fails
        /// closed.
        case bip44(recipientAmountDuffs: UInt64, maxFeeDuffs: UInt64?)
        /// Whole-balance drain of the CoinJoin account: every mixed-coin
        /// UTXO funds the lock directly (lock value = Σ inputs − L1 fee,
        /// computed SDK-side) — the post-migration "move mixed coins to
        /// Shielded" path. No transparent intermediate hop.
        case coinJoinDrain
    }

    /// Why the transfer must stop after the prompt, before anything is built
    /// or broadcast, or nil.
    private func executionRefusal(
        funding: AssetLockFundingSource,
        expecting binding: SwiftDashSDKTransactionSender.CoinJoinWalletBinding?,
        env: Environment
    ) -> Error? {
        // After the prompt, so a switch while it was open is caught too; the
        // sync gate below then reads the pinned wallet's state.
        guard isStillBound(binding, env: env) else {
            Self.logger.error("🛡️ SHIELD-TX :: asset lock refused — the active wallet changed")
            return CoordinatorError.noWallet
        }

        // A cancelled task stops here, before anything is built or broadcast.
        // Reported as a cancel: the caller went away, nothing failed.
        if Task.isCancelled {
            Self.logger.error("🛡️ SHIELD-TX :: asset lock refused — task cancelled")
            return CoordinatorError.authCancelled
        }

        // Re-check at the execution boundary, not only where the surface was
        // offered. The drain is whole-account and its value is computed
        // SDK-side, so a scan that restarted while the sheet or the PIN prompt
        // was open would lock a UTXO set the user never saw. The BIP44 route
        // carries an explicit amount and its own screens gate on
        // `isChainSynced`, so this is the drain's check alone.
        if case .coinJoinDrain = funding,
           SyncingActivityMonitor.shared.state != .syncDone {
            Self.logger.error("🛡️ SHIELD-TX :: coinjoin drain refused — chain not synced")
            return CoordinatorError.coinJoinDrainRequiresSync
        }
        return nil
    }

    /// `recipientRaw43` nil = the wallet's own default Orchard address (the
    /// internal transfer); an external Send passes the recipient's raw
    /// 43-byte payload. The recipient receives exactly `recipientAmountDuffs`:
    /// the coordinator inflates the lock by the Type-18 pool fee, which the
    /// SDK then subtracts back out (`shield_amount = lock − pool_fee`).
    func performAssetLock(
        recipientAmountDuffs: UInt64, recipientRaw43 recipientOverride: Data? = nil, maxFeeDuffs: UInt64?
    ) async {
        await performAssetLock(
            funding: .bip44(recipientAmountDuffs: recipientAmountDuffs, maxFeeDuffs: maxFeeDuffs),
            recipientRaw43: recipientOverride)
    }

    /// Funding-parameterized form of `performAssetLock(recipientAmountDuffs:)`
    /// — same stages, polling, and resume semantics for both funding sources
    /// (a stuck lock resumes by outpoint regardless of what funded it).
    /// - Parameter binding: When set, the transfer fails unless this is still
    ///   the active wallet and network (the CoinJoin move pins the wallet it
    ///   was authorized for).
    func performAssetLock(
        funding: AssetLockFundingSource,
        recipientRaw43 recipientOverride: Data? = nil,
        expecting binding: SwiftDashSDKTransactionSender.CoinJoinWalletBinding? = nil
    ) async {
        guard beginTransfer() else { return }
        lastAssetLockOutPoint = nil
        Self.logger.info("🛡️ SHIELD-TX :: asset-lock route funding=\(AppLogMessage.caseName(of: funding) ?? "-", privacy: .public) external=\(recipientOverride != nil)")

        // The single fee-on-top point: the BIP44 form carries the amount the
        // recipient must receive, and the lock is inflated by the pool fee
        // here so the SDK's `shield_amount = lock − pool_fee` lands back on
        // exactly that amount. Fails closed — a missing fee estimate, a zero
        // amount, or overflow must never submit an un-inflated lock. The
        // CoinJoin drain's lock value is computed SDK-side, which preflights
        // it against the pool fee before broadcasting.
        let bip44LockValueDuffs: UInt64?
        let bip44MaxFeeDuffs: UInt64?
        if case .bip44(let recipientAmountDuffs, let maxFeeDuffs) = funding {
            guard maxFeeDuffs != nil,
                  let lockDuffs = Self.bip44LockValueDuffs(recipientAmountDuffs: recipientAmountDuffs)
            else {
                handleFailure(CoordinatorError.shieldedPoolFeeUnavailable)
                return
            }
            bip44LockValueDuffs = lockDuffs
            bip44MaxFeeDuffs = maxFeeDuffs
            Self.logger.info("🛡️ SHIELD-TX :: fee-on-top lock recipient=\(recipientAmountDuffs, privacy: .private) lock=\(lockDuffs, privacy: .private)")
        } else {
            bip44LockValueDuffs = nil
            bip44MaxFeeDuffs = nil
        }

        let env: Environment
        do {
            env = try resolveEnvironment()
        } catch {
            handleFailure(error)
            return
        }
        // Counts as activity from here on, so a removal cannot reload the
        // runtime while this attempt authorizes and builds its lock.
        guard ShieldedAssetLocksInFlight.shared.beginFundingCall() else {
            handleFailure(CoordinatorError.walletReloading)
            return
        }
        defer { ShieldedAssetLocksInFlight.shared.endFundingCall() }

        // Before the prompt: a lock over the input limit is never built, so
        // it asks for nothing (`AssetLockInputPolicy`).
        let inputCheck = bip44LockValueDuffs.map(Self.shieldInputCheck(lockValueDuffs:))
        if let inputCheck {
            do {
                try AssetLockInputLimit.requireFits(inputCheck)
            } catch {
                handleFailure(error)
                return
            }
        }

        do {
            try await authorize()
        } catch {
            handleFailure(error)
            return
        }

        if let refusal = executionRefusal(funding: funding, expecting: binding, env: env) {
            handleFailure(refusal)
            return
        }

        lastAssetLockContext = CoreShieldedDrainContext(walletId: env.walletId, networkScope: env.network.persistenceScope)
        beginLockCall()
        let (newLock, onAssetLockBuilt) = beginNewAssetLock(modelContainer: env.modelContainer)

        do {
            let recipient = ShieldedFundFromAssetLockRecipient(
                recipientRaw43: recipientOverride ?? env.shieldedRecipient,
                credits: nil)
            switch funding {
            case .bip44:
                guard let lockValueDuffs = bip44LockValueDuffs, let inputCheck else {
                    // Unreachable: the entry guard derives it for every .bip44.
                    throw CoordinatorError.shieldedPoolFeeUnavailable
                }
                try await AssetLockInputLimit.mappingRefusal(inputCheck) {
                    try await env.manager.shieldedFundFromAssetLock(
                        walletId: env.walletId,
                        fundingAccountIndex: 0,
                        amountDuffs: lockValueDuffs,
                        recipients: [recipient],
                        onAssetLockBuilt: onAssetLockBuilt,
                        maxFeeDuffs: bip44MaxFeeDuffs)
                }
            case .coinJoinDrain:
                try await env.manager.shieldedFundFromCoinJoinDrain(
                    walletId: env.walletId,
                    recipients: [recipient],
                    onAssetLockBuilt: onAssetLockBuilt)
            }
        } catch {
            // Records the built lock's outpoint, so "Try again" RESUMES the
            // lock instead of building a second one.
            finishNewAssetLock(newLock, armingRetryAfter: error)
            if let lockDuffs = bip44LockValueDuffs, handleFeeAboveCeiling(error, lockDuffs: lockDuffs) { return }
            handleSpendError(error, manager: env.manager)
            return
        }

        finishNewAssetLock(newLock)
        Self.logger.info("🛡️ SHIELD-TX :: asset-lock route completed")
        // The success phase releases the lock's claim. The lookup reports the
        // lock as consumed until a snapshot shows it consumed, so the Home row
        // and the details do not offer to finish it in between.
        markInFlightLockConsumed()
        phase = .success
        await ShieldedTxLookup.shared.refresh(reason: "shield-transfer-completed")
        NotificationCenter.default.post(
            name: .swiftDashSDKTransactionProjectionDidChange,
            object: nil)
        scheduleShieldedResync(manager: env.manager)
    }

    /// Resume a stuck "to Shielded" transfer whose asset lock is already
    /// tracked (built, broadcast or locked) but whose shield state transition
    /// never landed. Picks up the existing outpoint and drives the remaining stages
    /// via `shieldedResumeFundFromAssetLock` — instead of building a SECOND
    /// asset lock (which is what a fresh `performAssetLock` would do, stranding
    /// the first). The recipient is the one the original attempt was built
    /// for, resolved by `ShieldedResumeRecipient`: the recipient the SDK
    /// recorded on the lock's row, or — for a row with no recorded recipient
    /// — the Max drain marker's, the caller's `recipientRaw43`, or the
    /// wallet's own default shielded address
    /// (`lastResumeRecipientSource` says which). The
    /// SDK re-derives an identical `shield_amount` from the on-chain lock
    /// value, so a resume cannot desync funds and is safe to retry.
    /// Re-authorizes — this moves real funds.
    ///
    /// Used by both confirm sheets' "Try again" (in-session) and the
    /// home-screen recovery sheet (after relaunch).
    /// - Parameters:
    ///   - recipientOverride: the recipient the calling surface knows; it
    ///     must agree with the recorded one, or the resume is refused.
    ///   - binding: as for `performAssetLock(funding:recipientRaw43:expecting:)`.
    func resumeAssetLock(
        outPointTxidWire: Data,
        outPointVout: UInt32,
        recipientRaw43 recipientOverride: Data? = nil,
        expecting binding: SwiftDashSDKTransactionSender.CoinJoinWalletBinding? = nil,
        expectedDrainContext: CoreShieldedDrainContext? = nil,
        retryUnverifiedConsumption: Bool = false
    ) async {
        // Read before the resume moves it, for the outcome lines below.
        let lockInfo = ShieldedTxLookup.shared
            .info(forTxidHex: AssetLockFailureStore.displayHex(txidWire: outPointTxidWire))
        let statusBeforeRaw = lockInfo?.statusRaw
        // A lock another attempt is consuming, or a wallet reload, refuses
        // this resume at the gate and leaves an outcome line. A plain double
        // tap (phase not idle) does not.
        guard beginTransfer(
            consuming: outPointTxidWire, vout: outPointVout,
            drainOperation: lockInfo?.drainOperation,
            onRefusal: { refusal in
                Self.logGateRefusal(
                    refusal, event: "resume", txidWire: outPointTxidWire, vout: outPointVout,
                    fundingTypeRaw: Self.shieldedAssetLockFundingType, statusBeforeRaw: statusBeforeRaw)
            }) else { return }
        Self.logger.info("🛡️ SHIELD-TX :: resume asset-lock vout=\(outPointVout) external=\(recipientOverride != nil)")

        // Every attempt past the single-flight gate leaves one outcome line.
        // The confirm sheets, the recovery sheet and the CoinJoin move call
        // this directly, with no service-level logger behind them, so a
        // refusal before the resume call is logged here too. Only an error
        // from the resume call itself is stored as the lock's last failure: a
        // refusal (no wallet, PIN timeout, wallet switched) says nothing about
        // the lock and must not overwrite the failure that does. A cancelled
        // PIN prompt is an outcome, not a failure.
        func logResumeOutcome(_ result: String) {
            AssetLockRetryLog.logOutcome(
                result,
                prefix: AssetLockRetryLog.shieldPrefix,
                event: "resume",
                txidWire: outPointTxidWire,
                vout: outPointVout,
                fundingTypeRaw: Self.shieldedAssetLockFundingType,
                statusBeforeRaw: statusBeforeRaw)
        }
        func recordResumeFailure(_ error: Error) {
            AssetLockRetryLog.recordFailure(
                error,
                prefix: AssetLockRetryLog.shieldPrefix,
                event: "resume",
                txidWire: outPointTxidWire,
                vout: outPointVout,
                fundingTypeRaw: Self.shieldedAssetLockFundingType,
                statusBeforeRaw: statusBeforeRaw,
                store: failureStore)
        }
        func failBeforeResume(_ error: Error) {
            if case CoordinatorError.authCancelled = error {
                logResumeOutcome("outcome=cancelled")
            } else {
                AssetLockRetryLog.logRefusal(
                    error,
                    prefix: AssetLockRetryLog.shieldPrefix,
                    event: "resume",
                    txidWire: outPointTxidWire,
                    vout: outPointVout,
                    fundingTypeRaw: Self.shieldedAssetLockFundingType,
                    statusBeforeRaw: statusBeforeRaw)
            }
            handleFailure(error)
        }

        let env: Environment
        do {
            env = try resolveEnvironment()
        } catch {
            failBeforeResume(error)
            return
        }

        // Capture the runtime's wallet before any suspension. Both the recovery
        // sheet and the bulk service enter here; neither may lose this advisory
        // result when its presenter closes or file it under a newly active wallet.
        let probeWalletIdHex = env.walletId.map { String(format: "%02x", $0) }.joined()
        if !retryUnverifiedConsumption,
           AssetLockProbeStore.shared.contains(outPointTxidWire, vout: outPointVout, walletIdHex: probeWalletIdHex) {
            logResumeOutcome("outcome=skippedConsumedReport")
            lastResumeReport = .alreadyConsumed
            phase = .submittedUnconfirmed
            return
        }

        // Every resume's recipient is decided here, whichever surface asked,
        // before the PIN prompt so a refusal asks for nothing. The SDK pays
        // only the recipient it recorded on the row; a row with no recorded
        // recipient falls back to the Max drain marker, the caller's
        // recipient, then the wallet's own address (`ShieldedResumeRecipient`).
        let row: ResumeRow
        switch Self.resumeRowLookup(
            outPointTxidWire: outPointTxidWire, vout: outPointVout,
            walletId: env.walletId, in: env.modelContainer) {
        case .found(let found):
            row = found
        case .missing:
            // No row for this lock now. After a restore a row can land later (the persister's batched drain), so the
            // transaction details may try again; the held-lock sheet sends the holder there.
            failBeforeResume(CoordinatorError.assetLockRowMissing)
            return
        case .unreadable:
            failBeforeResume(CoordinatorError.drainRecipientUnavailable)
            return
        }
        Self.logger.info("🛡️ SHIELD-TX :: resume drain row=\(String(describing: row.identity), privacy: .public) recorded=\(row.recordedRecipientRaw43 != nil)")
        // The gate read the drain id from the lookup snapshot, which can lag
        // the row; the row read here is authoritative.
        if case .operation(let id) = row.identity,
           ShieldedAssetLocksInFlight.shared.isDrainClaimed(id) {
            Self.logger.info("🛡️ SHIELD-TX :: resume refused vout=\(outPointVout): the Max drain that built the lock still holds it")
            lastAssetLockOutPoint = .init(txidWire: outPointTxidWire, vout: outPointVout)
            Self.logGateRefusal(
                .assetLockInFlight, event: "resume", txidWire: outPointTxidWire, vout: outPointVout,
                fundingTypeRaw: Self.shieldedAssetLockFundingType, statusBeforeRaw: statusBeforeRaw)
            handleFailure(CoordinatorError.assetLockInFlight)
            return
        }
        // A Max lock's resume holds the Max operation's claim, as a new Max
        // does, so no other attempt starts on it. Every return before
        // `finishResumedAssetLock` hands the claim over releases it at once.
        var drainClaim: UUID?
        if case .operation(let id) = row.identity {
            ShieldedAssetLocksInFlight.shared.claimDrain(id)
            drainClaim = id
        }
        defer { if let drainClaim { Self.releaseDrainClaim(drainClaim, completed: false) } }
        var markerContext: CoreShieldedDrainContext?
        let resolution = row.recipient(
            marker: {
                let (lookup, context) = CoreShieldedDrainService().markerLookup()
                markerContext = context
                return lookup
            },
            callerRaw43: recipientOverride,
            ownRaw43: env.shieldedRecipient)
        let recipientRaw43: Data
        switch resolution {
        case .pay(let raw43, let source):
            Self.logger.info("🛡️ SHIELD-TX :: resume recipient=\(source.rawValue, privacy: .public)")
            lastResumeRecipientSource = source
            recipientRaw43 = raw43
        case .refuse(let refusal):
            Self.logger.error("🛡️ SHIELD-TX :: resume refused — recipient \(String(describing: refusal), privacy: .public)")
            switch refusal {
            case .mismatch: failBeforeResume(CoordinatorError.resumeRecipientMismatch)
            case .drainRecipientUnknown: failBeforeResume(CoordinatorError.drainRecipientUnknown)
            case .drainRecipientUnavailable: failBeforeResume(CoordinatorError.drainRecipientUnavailable)
            }
            return
        }
        // A drain row is resumed only while the wallet and network it was
        // resolved under are still active; checked again after the PIN.
        var drainContext = expectedDrainContext
        if row.identity != .none, drainContext == nil {
            drainContext = markerContext ?? (try? CoreShieldedDrainService.currentContext())
            guard drainContext != nil else {
                failBeforeResume(CoordinatorError.drainRecipientUnavailable)
                return
            }
        }

        do {
            try await authorize()
        } catch {
            failBeforeResume(error)
            return
        }

        guard isStillBound(binding, env: env) else {
            Self.logger.error("🛡️ SHIELD-TX :: resume refused — the active wallet changed")
            failBeforeResume(CoordinatorError.noWallet)
            return
        }

        if let drainContext {
            do {
                _ = try CoreShieldedDrainService().manager(for: drainContext)
            } catch {
                failBeforeResume(error)
                return
            }
        }

        // The lock already exists — the SDK re-broadcasts or waits for it if
        // needed, then the Orchard proof + the shield ST remain, so jump
        // straight to .proving (no .locking stage and no asset-lock polling:
        // there's no new lock to track).
        phase = .proving

        let terminalPhase: Phase
        do {
            let recipient = ShieldedFundFromAssetLockRecipient(
                recipientRaw43: recipientRaw43,
                credits: nil)
            try await env.manager.shieldedResumeFundFromAssetLock(
                walletId: env.walletId,
                outPointTxid: outPointTxidWire,
                outPointVout: outPointVout,
                recipients: [recipient])
            terminalPhase = .success
            logResumeOutcome("outcome=completed")
        } catch {
            guard let mappedPhase = Self.alreadyConsumedAssetLockResumePhase(for: error) else {
                // An ambiguous submission is not a proven failure of this lock.
                switch error {
                case PlatformWalletError.shieldedSpendUnconfirmed,
                     SDKError.stateTransitionResultUnconfirmed,
                     PlatformWalletError.transactionBroadcastUnconfirmed:
                    logResumeOutcome("outcome=submittedUnconfirmed")
                default:
                    recordResumeFailure(error)
                }
                handleSpendError(error, manager: env.manager)
                return
            }
            logResumeOutcome("outcome=alreadyConsumed")
            // A DAPI endpoint reported this exact outpoint as consumed, but
            // rejection responses are not quorum-authenticated. Rust records
            // consumption-unknown (RecoveredFromChain) only when a ChainLock
            // proof arrives in time, else keeps the pending status; the probe
            // below is the durable record either way, so suppress bulk retries
            // without claiming verified success.
            // A later explicit action can authorize another probe of this outpoint.
            terminalPhase = mappedPhase
            lastResumeReport = .alreadyConsumed
            AssetLockProbeStore.shared.record(txid: outPointTxidWire, vout: outPointVout, walletIdHex: probeWalletIdHex)
            Self.logger.info("🛡️ SHIELD-TX :: resume found asset lock reported consumed — completion remains unconfirmed")
        }

        Self.logger.info("🛡️ SHIELD-TX :: resume completed")
        // Hands the Max operation's claim over, so the deferred release
        // above no longer applies.
        finishResumedAssetLock(terminalPhase, drainOperation: drainClaim)
        drainClaim = nil
        await ShieldedTxLookup.shared.refresh(reason: "shield-transfer-resume-completed")
        NotificationCenter.default.post(
            name: .swiftDashSDKTransactionProjectionDidChange,
            object: nil)
        scheduleShieldedResync(manager: env.manager)
    }

    /// The bookkeeping after the resume call returned with `terminalPhase`.
    /// The single call covered proof + submit, so it advances through
    /// `.broadcasting` and the step checklist completes (as in
    /// `performShield`). A lock without a Max operation is marked consumed
    /// on a verified success only (as in `performAssetLock`). A Max lock
    /// (`drainOperation`, whose claim the resume holds) is never marked: its
    /// success may rest on an unauthenticated "already consumed" report, and
    /// its row ends at DrainCompleted, which never retires the mark. Its
    /// claim is released as a new Max's is (`releaseDrainClaim`).
    func finishResumedAssetLock(_ terminalPhase: Phase, drainOperation: UUID?, lookup: ShieldedTxLookup = .shared) {
        phase = .broadcasting
        if let drainOperation {
            Self.releaseDrainClaim(drainOperation, completed: terminalPhase == .success, lookup: lookup)
        } else if terminalPhase == .success {
            markInFlightLockConsumed(in: lookup)
        }
        phase = terminalPhase
    }

    /// Both a local `Consumed` tombstone and a remote already-consumed report
    /// arrive through this typed error. Neither proves that this particular
    /// shield completed, so both suppress retry without claiming success.
    static func alreadyConsumedAssetLockResumePhase(for error: Error) -> Phase? {
        if case PlatformWalletError.assetLockAlreadyConsumed = error {
            return .submittedUnconfirmed
        }
        return nil
    }

    /// What a resume reads from the SDK row of the lock it resumes.
    struct ResumeRow: Equatable {
        /// What the row says about the Max drain that built it.
        let identity: CoreShieldedDrainRowIdentity
        /// The recipient the SDK recorded before broadcasting the lock;
        /// `nil` for a row tracked before the SDK recorded recipients.
        let recordedRecipientRaw43: Data?

        /// The recipient a resume of this lock pays, or why it refuses (`ShieldedResumeRecipient`).
        func recipient(
            marker: () -> CoreShieldedDrainMarkerLookup,
            callerRaw43: Data?,
            ownRaw43: Data
        ) -> ShieldedResumeRecipient {
            ShieldedResumeRecipient.resolve(
                recordedRaw43: recordedRecipientRaw43,
                row: identity,
                marker: marker,
                callerRaw43: callerRaw43,
                ownRaw43: ownRaw43)
        }
    }

    /// The SDK row for this outpoint. `nil` when the row cannot be read or is
    /// missing: unknown is not "no drain" and not "no recipient". Every resume
    /// surface found its lock through this store, so a missing row is never a
    /// legitimate own-address resume. The row must belong to the wallet doing
    /// the resume: the store holds every wallet's locks, and another wallet's
    /// row would be read against this wallet's marker and address.
    static func resumeRow(
        outPointTxidWire: Data,
        vout: UInt32,
        walletId: Data,
        in modelContainer: ModelContainer
    ) -> ResumeRow? {
        guard case .found(let row) = resumeRowLookup(
            outPointTxidWire: outPointTxidWire, vout: vout, walletId: walletId, in: modelContainer)
        else { return nil }
        return row
    }

    /// A lock's resume row: found, missing (the store has none for it now; after a restore the persister's batched
    /// drain can still write it), or unreadable (the fetch failed).
    enum ResumeRowLookup {
        case found(ResumeRow)
        case missing
        case unreadable
    }

    static func resumeRowLookup(
        outPointTxidWire: Data,
        vout: UInt32,
        walletId: Data,
        in modelContainer: ModelContainer
    ) -> ResumeRowLookup {
        let outPointHex = outPointTxidWire.reversed().map { String(format: "%02x", $0) }.joined() + ":\(vout)"
        var descriptor = FetchDescriptor<PersistentAssetLock>(
            predicate: #Predicate { row in row.outPointHex == outPointHex && row.walletId == walletId })
        descriptor.fetchLimit = 1
        do {
            guard let row = try modelContainer.mainContext.fetch(descriptor).first else {
                logger.error("🛡️ SHIELD-TX :: asset-lock row missing for resume")
                return .missing
            }
            return .found(ResumeRow(
                identity: CoreShieldedDrainRowIdentity(operationIdBytes: row.operationId),
                recordedRecipientRaw43: row.shieldedRecipientRaw43))
        } catch {
            logger.error("🛡️ SHIELD-TX :: asset-lock row unreadable \(error)")
            return .unreadable
        }
    }

    /// The Orchard payload a drain pays: the marker's external recipient, or
    /// the wallet's own address.
    nonisolated static func drainRecipientRaw43(_ recipient: CoreShieldedDrainRecipient, ownAddress: Data) -> Data {
        recipient.externalRaw43 ?? ownAddress
    }

    /// Whether a fresh preview still describes what the user confirmed: an
    /// external drain must sweep exactly the confirmed candidate balance and
    /// pay the recipient exactly the confirmed amount, so neither the payout
    /// nor the fee differs from the confirm sheet.
    nonisolated static func drainStillMatches(_ preview: WalletDrainPreview, _ confirmation: CoreShieldedDrainConfirmation) -> Bool {
        preview.status != .insufficientFunds
            && preview.candidateBalanceDuffs == confirmation.candidateBalanceDuffs
            && preview.estimatedRecipientCredits == confirmation.estimatedRecipientCredits
    }

    /// Starts tracking the new asset lock of a fresh-build attempt: starts the
    /// status poll and returns the capture it reads with the handler the
    /// funding call reports the built lock to. The handler claims the lock in
    /// `ShieldedAssetLocksInFlight` the moment the SDK reports it, before the
    /// lock's row is persisted, so no surface shows this attempt's lock as an
    /// unclaimed stuck one.
    private func beginNewAssetLock(
        modelContainer: ModelContainer
    ) -> (NewAssetLockCapture, AssetLockBuiltHandler) {
        let capture = NewAssetLockCapture(initialState: nil)
        startAssetLockPolling(modelContainer: modelContainer, capture: capture)
        let handler: AssetLockBuiltHandler = { built in
            let key = ShieldedAssetLocksInFlight.OutPoint(txidWire: built.txid, vout: built.vout)
            ShieldedAssetLocksInFlight.shared.claimBuiltLock(key)
            capture.withLock { $0 = key }
        }
        return (capture, handler)
    }

    /// Ends the status poll of a fresh-build attempt whose funding call
    /// returned and takes over the claim its handler made, so the terminal
    /// phase releases it. After a failure (`armingRetryAfter` set) it also
    /// records the lock's outpoint for "Try again", unless the broadcast was
    /// definitely rejected, which removes the lock again. A lock the SDK kept
    /// stays tracked even when its row could not be saved, so the outpoint is
    /// recorded without reading the row.
    func finishNewAssetLock(_ capture: NewAssetLockCapture, armingRetryAfter failure: Error? = nil) {
        stopAssetLockPolling()
        guard let key = capture.withLock({ $0 }) else { return }
        // A built lock holds the payment's coins unless its broadcast was
        // definitely rejected, which removes it again.
        if failure.map(Self.keepsLockForRetry) ?? true { lockHeld = true }
        // A fresh build starts from `beginTransfer()`, which claims nothing,
        // and the terminal phase clears `inFlightOutPoint`, so another claim
        // here means the coordinator was reused while a funding call ran.
        guard inFlightOutPoint == nil else {
            assertionFailure("built asset lock arrived while another lock is claimed")
            DWLogger.log("SHIELD-TX built asset lock vout=\(key.vout) arrived while another lock is claimed")
            ShieldedAssetLocksInFlight.shared.release(key)
            return
        }
        inFlightOutPoint = key
        if let failure, Self.keepsLockForRetry(after: failure) {
            lastAssetLockOutPoint = key
        }
    }

    /// The failure a refusal another payment may have caused reads as when it came before this attempt's spend call
    /// and no lock of it is held, on every route and screen (Roman, 2026-12-21): an earlier payment is still being
    /// processed, nothing was sent, and it may be sent again (`shieldedSweepWaiting(nil)`, read as
    /// `NotSentReason.earlierPaymentPending`); the Shielded recovery codes say a recovery is to finish
    /// (`ShieldedSpendPlanRefused(.needsRecovery)`). nil for any other error: it stays as it came, and so does one
    /// the wallet classes as a payment that may have left or a lock it holds (`delivery` other than `.notSent`), whose
    /// class and outpoint the readers after it need.
    static func blockedBeforeSpend(_ error: Error, spendCalled: Bool, lockHeld: Bool) -> Error? {
        guard !spendCalled, !lockHeld,
              let refusal = AssetLockInputLimit.innermost(error) as? PlatformWalletError,
              refusal.mayBeBlockedByAnotherPayment,
              refusal.delivery.map({ $0 == .notSent }) ?? true else { return nil }
        // The blocking codes (`PlatformWalletError.isNamedBlockedByAnotherPayment`, the fold codes): only the two
        // recovery codes read otherwise.
        if case .shieldedRecoveryCorrupted = refusal { return ShieldedSpendPlanRefused(reason: .needsRecovery) }
        if case .shieldedRecoveryKeysRequired = refusal { return ShieldedSpendPlanRefused(reason: .needsRecovery) }
        return CoordinatorError.shieldedSweepWaiting(nil)
    }

    /// Whether a drain the wallet reports not sent proved it: its own verdict does, unless the wallet classes its error
    /// as a payment that may have left (a resumed lock), or another payment may have caused the refusal; those prove
    /// nothing, as everywhere (`SpendFailureProof`).
    nonisolated static func drainNotSentProvesNothingSent(_ error: Error?) -> Bool {
        guard let rust = error.flatMap(SpendFailureProof.rustClass(of:)) else { return true }
        let classedSent = rust.delivery.map { $0 != .notSent } ?? false
        return !classedSent && !rust.mayBeBlockedByAnotherPayment
    }

    /// The failure a drain the wallet reports not sent ends with. More final
    /// coins than one lock may spend: the preview warns of it, and the shared
    /// sheet offers to combine them, unless the wallet classes the refusal as
    /// a payment that may have left (it keeps its class for the outcome). The
    /// drain's own verdict proves nothing was sent, so an unclassified refusal
    /// is the input limit here.
    nonisolated static func drainNotSentFailure(_ error: Error?) -> Error {
        guard let error else { return CoreShieldedDrainService.ServiceError.unavailable }
        guard case PlatformWalletError.assetLockTooManyInputs = AssetLockInputLimit.innermost(error),
              let refusal = AssetLockInputLimit.innermost(error) as? PlatformWalletError
        else { return error }
        switch refusal.delivery {
        case .notSent?, nil:
            return AssetLockInputLimit.TooManyInputsError(
                check: .drain(inputBudget: AssetLockInputPolicy.platformInputBudget), delivery: refusal.delivery)
        case .maybeSent?, .lockHeld?:
            return error
        }
    }

    /// Whether a fresh build's lock is still there after `failure`: every
    /// failure except a definite broadcast rejection, which removes it again.
    static func keepsLockForRetry(after failure: Error) -> Bool {
        if case PlatformWalletError.transactionBroadcastRejected = failure { return false }
        return true
    }

    /// Route 2: DIP-17 transparent Platform Payment credits → Type 15 shield.
    /// Stages: `.signing → .proving → .broadcasting → .success`. No
    /// intermediate signals from the FFI — `.proving` covers the whole opaque
    /// ~30 s call; on return we jump to `.success`.
    ///
    /// `recipientRaw43` nil = the wallet's own pool (the internal
    /// transfer); an external Send passes the recipient's raw 43-byte
    /// Orchard address and the note funds THAT wallet's pool instead
    /// (`shieldedShieldToRecipient`). Capacity preflight and fees are
    /// identical — the recipient does not change input selection.
    func performShield(amountCredits: UInt64, recipientRaw43: Data? = nil) async {
        guard beginTransfer() else { return }
        Self.logger.info("🛡️ SHIELD-TX :: shield route amount=\(amountCredits, privacy: .private) credits external=\(recipientRaw43 != nil)")

        let env: Environment
        do {
            env = try resolveEnvironment()
        } catch {
            handleFailure(error)
            return
        }

        // Revalidate the frozen confirmation amount against the same Rust
        // selector immediately before asking for authentication or building a
        // proof. The form's cached preflight can become stale while Confirm is
        // open, but the confirmed amount must never be reduced silently.
        if let refusal = await Self.shieldCapacityRefusal(amountCredits: amountCredits) {
            handleFailure(refusal)
            return
        }

        do {
            try await authorize()
        } catch {
            handleFailure(error)
            return
        }

        phase = .proving
        spendCalled = true

        let signer = KeychainSigner(
            modelContainer: env.modelContainer,
            network: env.network)

        do {
            if let recipientRaw43 {
                try await env.manager.shieldedShieldToRecipient(
                    walletId: env.walletId,
                    shieldedAccount: 0,
                    paymentAccount: 0,
                    recipientRaw43: recipientRaw43,
                    amount: amountCredits,
                    addressSigner: signer)
            } else {
                try await env.manager.shieldedShield(
                    walletId: env.walletId,
                    shieldedAccount: 0,
                    paymentAccount: 0,
                    amount: amountCredits,
                    addressSigner: signer)
            }
        } catch {
            if case PlatformWalletError.shieldedInsufficientBalance = error {
                handleFailure(
                    CoordinatorError.platformShieldCapacityChanged(maxShieldableCredits: nil),
                    sentNothing: SpendFailureProof.sentNothing(error, afterSpendCall: spendCalled),
                    maySendAgain: Self.sdkAllowsRunningAgain(error))
                // The rejection came from live Platform state while the
                // preflight reads cache, so another immediate preflight would
                // only repeat the stale maximum. Refresh the address cache and
                // let its published balance re-arm the form preflight.
                schedulePlatformResync()
                return
            }
            handleSpendError(error, manager: env.manager)
            return
        }

        Self.logger.info("🛡️ SHIELD-TX :: shield route completed")
        phase = .broadcasting
        phase = .success
        scheduleShieldedResync(manager: env.manager)
        // Shield debits the Platform-address balance; refresh it too (the
        // shielded resync above only updates the shielded side).
        schedulePlatformResync()
    }

    /// Why a shield of `amountCredits` is refused now by the SDK's shield preflight, or nil when it fits: the capacity
    /// moved below it (`platformShieldCapacityChanged`), or the preflight threw (`platformShieldPreflightFailed`).
    /// The one capacity reading of Platform to Shielded: `performShield` runs it before its prompt, and the external
    /// send runs it before Confirm's prompt (`LiveShieldedPlatformSend.refusalBeforeSend`).
    static func shieldCapacityRefusal(amountCredits: UInt64) async -> CoordinatorError? {
        do {
            let capacity = PlatformShieldCapacity(try await PlatformAddressSyncCoordinator.shared.preflightShield())
            guard PlatformShieldAmountPolicy.canSubmit(requestedCredits: amountCredits, capacity: capacity) else {
                return .platformShieldCapacityChanged(maxShieldableCredits: capacity.maxShieldableCredits)
            }
            return nil
        } catch {
            return .platformShieldPreflightFailed(error)
        }
    }

    /// Route 3 (reverse): shielded Orchard notes → Core L1 transparent
    /// address. Stages: `.signing → .proving → .broadcasting →
    /// .success`. Like `shieldedShield`, `shieldedWithdraw` is a single opaque
    /// async call with no intermediate signals — `.proving` covers it until it
    /// returns. `amount` is in credits (1e11 / DASH), same scale as
    /// `shieldedShield`. No signer required.
    ///
    /// `amountCredits` is what the Core address receives: the spend carries
    /// it plus the Core fee (`WithdrawalCoreFee`), which the withdrawal pays
    /// out of what it carries. A sweep's `amountCredits` is the plan's
    /// payout less that fee.
    ///
    /// `toCoreAddress` nil = the wallet's own receive address (the internal
    /// transfer); an external Send passes the recipient's address. The
    /// withdrawal-store tag (which classifies the incoming L1 tx as
    /// "Shielded received") only applies to the own-wallet payout.
    ///
    /// `plan` (the external send's) is the SDK plan made for `amountCredits`: the withdrawal runs exactly it, at the
    /// Core fee rate the plan was made at, or fails with `shieldedPlanChanged` and nothing reserved.
    func performWithdraw(
        amountCredits: UInt64,
        sourceAccount: UInt32,
        sweepAll: Bool = false,
        toCoreAddress destinationOverride: String? = nil,
        plan: ShieldedSpendPlan? = nil
    ) async {
        guard beginTransfer() else { return }
        Self.logger.info("🛡️ SHIELD-TX :: withdraw route amount=\(amountCredits, privacy: .private) credits external=\(destinationOverride != nil)")

        let env: SpendEnvironment
        do {
            env = try resolveSpendEnvironment()
            try refuseUnsupportedSourceAccount(sourceAccount, route: "withdraw", sdk: env.sdk)
            _ = try shieldedDestination(via: env.sdk)
        } catch {
            handleFailure(error)
            return
        }

        if rejectIfShieldedHeld(account: sourceAccount, walletId: env.sdk.walletId) { return }
        guard let submittedAmount = await submittableAmount(
            amountCredits, sweepAll: sweepAll, feeKind: .withdrawal, account: sourceAccount, sdk: env.sdk, plan: plan,
            toCoreAddress: destinationOverride)
        else { return }

        // Destination Core (BIP44, Base58Check) address. For the internal
        // transfer, resolve the wallet's own receive address before advancing
        // the phase — same ordering as `resolveEnvironment()`. The reader is
        // main-actor-safe and we're already on @MainActor, so call it
        // directly (no GCD hop).
        let coreAddress: String
        let paysOwnWallet: Bool
        if let destinationOverride, !destinationOverride.isEmpty {
            coreAddress = destinationOverride
            paysOwnWallet = false
        } else {
            guard let ownAddress = SwiftDashSDKReceiveAddressReader.receiveAddress(),
                  !ownAddress.isEmpty else {
                handleFailure(CoordinatorError.noReceiveAddress)
                return
            }
            coreAddress = ownAddress
            paysOwnWallet = true
        }

        do {
            try await authorize()
        } catch {
            handleFailure(error)
            return
        }

        phase = .proving
        spendCalled = true
        // The SDK's activity row stores the submitted amount, which carries the Core fee; History shows what the
        // recipient receives, recorded here before the spend: the plan's quote, or without a plan `amountCredits`.
        // Filed under the wallet that spends (`env.sdk.walletId`), not whichever wallet is active by now: History reads it
        // under the row's own wallet.
        ShieldedWithdrawalStore.shared.recordRecipient(
            address: coreAddress, submittedCredits: submittedAmount,
            recipientCredits: plan?.recipientAmount ?? amountCredits,
            walletIdHex: env.sdk.walletId.map { String(format: "%02x", $0) }.joined())

        do {
            try await runShieldedSpend(account: sourceAccount, walletId: env.sdk.walletId, gate: spendGate) {
                if let plan {
                    try await env.sdk.shieldedWithdraw(
                        account: sourceAccount,
                        toCoreAddress: coreAddress,
                        amount: submittedAmount,
                        coreFeePerByte: plan.coreFeePerByte,
                        plan: plan)
                } else {
                    try await env.sdk.shieldedWithdraw(
                        account: sourceAccount,
                        toCoreAddress: coreAddress,
                        amount: submittedAmount)
                }
            }
        } catch {
            if let refusal = error as? ShieldedSpendRefusal {
                // The sync owner refused before the SDK call: nothing was sent.
                spendCalled = false
                handleFailure(refusal)
                return
            }
            // shieldedSpendUnconfirmed means the spend may already be on
            // chain (non-retryable), so its payout can still arrive — tag
            // the destination so the incoming tx classifies as a shielded
            // withdrawal either way. External payouts never land in this
            // wallet, so there is nothing to tag.
            if paysOwnWallet, case PlatformWalletError.shieldedSpendUnconfirmed = error {
                ShieldedWithdrawalStore.shared.record(address: coreAddress)
            }
            handleSpendError(error, manager: env.manager, reportsOutcome: false)
            return
        }

        // Tag the payout destination so the home list can classify the
        // incoming L1 tx as "Shielded received" (the SDK call returns no txid).
        if paysOwnWallet {
            ShieldedWithdrawalStore.shared.record(address: coreAddress)
        }

        Self.logger.info("🛡️ SHIELD-TX :: withdraw route completed")
        phase = .broadcasting
        phase = .success
    }

    /// Route 4 (reverse): shielded Orchard notes → a transparent Platform
    /// Payment balance (DIP-17 credits). Stages: `.signing → .proving →
    /// .broadcasting → .success`. Like `shieldedShield` / `shieldedWithdraw`,
    /// `shieldedUnshield` is a single opaque async call with no intermediate
    /// signals. `amount` is in credits; no signer required.
    ///
    /// `toPlatformAddress` nil = the wallet's own next receive address (the
    /// internal transfer); an external Send passes the recipient's bech32m
    /// Platform address.
    ///
    /// `plan` (the external send's) is the SDK plan made for `amountCredits`: the unshield runs exactly it, or fails
    /// with `shieldedPlanChanged` and nothing reserved.
    func performUnshield(
        amountCredits: UInt64,
        sourceAccount: UInt32,
        sweepAll: Bool = false,
        toPlatformAddress destinationOverride: String? = nil,
        plan: ShieldedSpendPlan? = nil
    ) async {
        guard beginTransfer() else { return }
        Self.logger.info("🛡️ SHIELD-TX :: unshield route amount=\(amountCredits, privacy: .private) credits external=\(destinationOverride != nil)")

        let env: SpendEnvironment
        do {
            env = try resolveSpendEnvironment()
            try refuseUnsupportedSourceAccount(sourceAccount, route: "unshield", sdk: env.sdk)
            _ = try shieldedDestination(via: env.sdk)
        } catch {
            handleFailure(error)
            return
        }

        if rejectIfShieldedHeld(account: sourceAccount, walletId: env.sdk.walletId) { return }
        guard let submittedAmount = await submittableAmount(
            amountCredits, sweepAll: sweepAll, feeKind: .unshield, account: sourceAccount, sdk: env.sdk, plan: plan)
        else { return }

        // Destination Platform Payment (bech32m) address — for the internal
        // transfer, the wallet's own next receive address. Resolve before
        // advancing the phase.
        let platformAddress: String
        let isOwnPlatformDestination: Bool
        if let destinationOverride, !destinationOverride.isEmpty {
            platformAddress = destinationOverride
            isOwnPlatformDestination = false
        } else {
            guard let ownDestination = PlatformAddressSyncCoordinator.shared
                    .derivedAddresses.nextReceiveAddress,
                  !ownDestination.address.isEmpty else {
                handleFailure(CoordinatorError.noPlatformAddress)
                return
            }
            platformAddress = ownDestination.address
            isOwnPlatformDestination = true
        }

        do {
            try await authorize()
        } catch {
            handleFailure(error)
            return
        }

        phase = .proving
        spendCalled = true

        do {
            try await runShieldedSpend(account: sourceAccount, walletId: env.sdk.walletId, gate: spendGate) {
                if let plan {
                    try await env.sdk.shieldedUnshield(
                        account: sourceAccount,
                        toPlatformAddress: platformAddress,
                        amount: submittedAmount,
                        plan: plan)
                } else {
                    try await env.sdk.shieldedUnshield(
                        account: sourceAccount,
                        toPlatformAddress: platformAddress,
                        amount: submittedAmount)
                }
            }
        } catch {
            if let refusal = error as? ShieldedSpendRefusal {
                // The sync owner refused before the SDK call: nothing was sent.
                spendCalled = false
                handleFailure(refusal)
                return
            }
            // The transition may already have credited our Platform address.
            // There is no proof height on this ambiguous path, so never invent
            // an absolute balance; let the height-aware BLAST sync reconcile it.
            if isOwnPlatformDestination,
               case PlatformWalletError.shieldedSpendUnconfirmed = error {
                schedulePlatformResync()
            }
            handleSpendError(error, manager: env.manager, reportsOutcome: false)
            return
        }

        Self.logger.info("🛡️ SHIELD-TX :: unshield route completed")
        phase = .broadcasting
        phase = .success
        // Refresh the Platform side after the backend accepts the transition.
        // BLAST remains the source of truth for the persisted balance.
        schedulePlatformResync()
    }

    /// External send: shielded Orchard notes → an existing identity's
    /// credits, in one `IdentityTopUpFromShieldedPool` transition. The
    /// identity does not have to belong to this wallet; the pool fee
    /// (`.identityTopUpFromPool`) is spent from the notes on top of the
    /// amount. Stages: `.signing → .proving → .broadcasting → .success`.
    ///
    /// `plan` (the external send's) is the SDK plan made for `amountCredits`: the top-up runs exactly it, or fails
    /// with `shieldedPlanChanged` and nothing reserved.
    func performIdentityTopUpFromPool(
        amountCredits: UInt64,
        sweepAll: Bool = false,
        identityId: Data,
        plan: ShieldedSpendPlan? = nil
    ) async {
        guard beginTransfer() else { return }
        DWLogger.log("🛡️ SHIELD-TX :: shielded→identity top-up amount=\(amountCredits) credits")

        let env: SpendEnvironment
        do {
            env = try resolveSpendEnvironment()
        } catch {
            handleFailure(error)
            return
        }

        if rejectIfShieldedHeld(account: 0, walletId: env.sdk.walletId) { return }
        guard let submittedAmount = await submittableAmount(
            amountCredits, sweepAll: sweepAll, feeKind: .identityTopUpFromPool, account: 0, sdk: env.sdk, plan: plan)
        else { return }

        do {
            try await authorize()
        } catch {
            handleFailure(error)
            return
        }

        phase = .proving
        spendCalled = true

        do {
            try await runShieldedSpend(account: 0, walletId: env.sdk.walletId, gate: spendGate) {
                // top-up not announced: the pool transition returns no balance for IdentityTopUpDidComplete to carry.
                try await env.sdk.shieldedIdentityTopUpFromPool(
                    account: 0, identityId: identityId, amount: submittedAmount, plan: plan)
            }
        } catch {
            if let refusal = error as? ShieldedSpendRefusal {
                // The sync owner refused before the SDK call: nothing was sent.
                spendCalled = false
                handleFailure(refusal)
                return
            }
            handleSpendError(error, manager: env.manager, reportsOutcome: false)
            return
        }

        DWLogger.log("🛡️ SHIELD-TX :: shielded→identity top-up completed")
        phase = .broadcasting
        phase = .success
    }

    /// Route 5: BIP44 Core UTXOs → asset lock → the wallet's own Platform
    /// address credits (funding type 4, `AssetLockAddressTopUp`). Stages:
    /// `.signing → .locking → .broadcasting → .success` — no Orchard proof,
    /// so `.proving` may only appear transiently via the lock-status polling
    /// (IS/CL-locked) before the funding ST lands. A lock left behind by a
    /// failure is resumed via `resumeFundPlatform` from the asset-lock recovery
    /// surfaces (`AssetLockRecoveryService`); this route offers no in-place
    /// "Try again".
    ///
    /// Fee-on-top: the recipient gets an explicit amount and the funding ST's
    /// fee is deducted from the sender-owned remainder output, so
    /// `lockValueDuffs` carries a static reserve on top of
    /// `recipientAmountDuffs`. This coordinator executes the frozen value
    /// verbatim and never recomputes it, so the Total the user confirmed is
    /// exactly the lock executed.
    func performFundPlatform(recipientAmountDuffs: UInt64, lockValueDuffs: UInt64?, maxFeeDuffs: UInt64?) async {
        guard beginTransfer() else { return }
        lastAssetLockOutPoint = nil

        // Fail closed — a zero amount, a missing/overflowed frozen lock, or
        // a lock that doesn't carry the amount plus a nonzero reserve must
        // never submit an un-inflated lock (which could not cover its own
        // processing cost).
        guard recipientAmountDuffs > 0,
              let lockValueDuffs,
              lockValueDuffs > recipientAmountDuffs,
              let maxFeeDuffs
        else {
            handleFailure(CoordinatorError.addressFundingFeeUnavailable)
            return
        }
        Self.logger.info("🛡️ SHIELD-TX :: core→platform fund route recipient=\(recipientAmountDuffs, privacy: .private) lock=\(lockValueDuffs, privacy: .private)")
        // The recipient address takes at least Platform's minimum output (`ExternalSendExecutor.routeMinimum`); one
        // that cannot be read now refuses as the fee does.
        guard let minimumCredits = ExternalSendExecutor.routeMinimum(.coreToPlatform).floorCredits else {
            handleFailure(CoordinatorError.addressFundingFeeUnavailable)
            return
        }
        let (recipientCredits, overflow) = recipientAmountDuffs.multipliedReportingOverflow(
            by: PlatformPaymentIdentityFundingPolicy.creditsPerDuff)
        guard overflow || recipientCredits >= minimumCredits else {
            handleFailure(MinimumAmountRefusal(minimumCredits: minimumCredits))
            return
        }

        // Counts as activity from here on, so a removal cannot reload the
        // runtime while this attempt reads the wallet, authorizes and builds
        // its lock.
        guard ShieldedAssetLocksInFlight.shared.beginFundingCall() else {
            handleFailure(CoordinatorError.walletReloading)
            return
        }
        defer { ShieldedAssetLocksInFlight.shared.endFundingCall() }

        let env: BasicEnvironment
        do {
            env = try resolveBasicEnvironment()
        } catch {
            handleFailure(error)
            return
        }

        // Before the prompt, as on the shielded route.
        let inputCheck = AssetLockInputLimit.Check(
            amountDuffs: lockValueDuffs, inputBudget: AssetLockInputPolicy.platformInputBudget)
        do {
            try AssetLockInputLimit.requireFits(inputCheck)
        } catch {
            handleFailure(error)
            return
        }

        do {
            try await authorize()
        } catch {
            handleFailure(error)
            return
        }

        // A wallet or network switch may complete during the prompt: the lock is built only from the wallet the
        // holder authorized, as the resume does.
        guard let current = try? resolveBasicEnvironment(),
              current.walletId == env.walletId, current.network == env.network,
              current.manager === env.manager else {
            handleFailure(CoordinatorError.noWallet)
            return
        }

        beginLockCall()
        let (newLock, onAssetLockBuilt) = beginNewAssetLock(modelContainer: env.modelContainer)

        do {
            try await AssetLockInputLimit.mappingRefusal(inputCheck) {
                try await PlatformAddressSyncCoordinator.shared.fundFromCore(
                    recipientAmountDuffs: recipientAmountDuffs,
                    lockValueDuffs: lockValueDuffs,
                    maxFeeDuffs: maxFeeDuffs,
                    onAssetLockBuilt: onAssetLockBuilt)
            }
        } catch {
            finishNewAssetLock(newLock)
            // No outpoint is recorded for a fresh Core → Platform lock, but a
            // definitely rejected broadcast removed it: nothing holds the coins.
            if !Self.keepsLockForRetry(after: error) { lockHeld = false }
            if handleFeeAboveCeiling(error, lockDuffs: lockValueDuffs) { return }
            handlePlatformSpendError(error)
            return
        }

        finishNewAssetLock(newLock)
        Self.logger.info("🛡️ SHIELD-TX :: core→platform fund route completed")
        // As in `performAssetLock`.
        markInFlightLockConsumed()
        phase = .broadcasting
        phase = .success
        schedulePlatformResync()
    }

    /// Resume of route 5 after its asset lock committed but the address-
    /// funding ST never landed — drives the remaining stages on the SAME
    /// outpoint. Mirrors `resumeAssetLock` on the shielded route.
    /// `recipientAmountDuffs` is what an own funding pays its recipient address; nil when it cannot be read, which a
    /// lock paying its recorded recipients does not need (`PlatformAddressSyncCoordinator.resumeFundFromCore`).
    func resumeFundPlatform(
        outPointTxidWire: Data,
        outPointVout: UInt32,
        recipientAmountDuffs: UInt64?,
        retryUnverifiedConsumption: Bool = true
    ) async {
        let statusBeforeRaw = ShieldedTxLookup.shared
            .platformFundingInfo(forTxidHex: AssetLockFailureStore.displayHex(txidWire: outPointTxidWire))?.statusRaw
        guard beginTransfer(
            consuming: outPointTxidWire, vout: outPointVout, drainOperation: nil,
            onRefusal: { refusal in
                Self.logGateRefusal(
                    refusal, event: "resume core→platform", txidWire: outPointTxidWire, vout: outPointVout,
                    fundingTypeRaw: Self.addressAssetLockFundingType, statusBeforeRaw: statusBeforeRaw)
            }) else { return }
        lastAssetLockOutPoint = .init(txidWire: outPointTxidWire, vout: outPointVout)
        Self.logger.info("🛡️ SHIELD-TX :: resume core→platform fund vout=\(outPointVout)")

        guard recipientAmountDuffs.map({ $0 > 0 }) ?? true else {
            handleFailure(CoordinatorError.addressFundingFeeUnavailable)
            return
        }

        let env: BasicEnvironment
        do {
            env = try resolveBasicEnvironment()
        } catch {
            handleFailure(error)
            return
        }

        let probeWalletIdHex = env.walletId.map { String(format: "%02x", $0) }.joined()
        if !retryUnverifiedConsumption,
           AssetLockProbeStore.shared.contains(outPointTxidWire, vout: outPointVout, walletIdHex: probeWalletIdHex) {
            lastResumeReport = .alreadyConsumed
            phase = .submittedUnconfirmed
            return
        }

        do {
            try await authorize()
        } catch {
            handleFailure(error)
            return
        }

        guard let current = try? resolveBasicEnvironment(),
              current.walletId == env.walletId, current.network == env.network,
              current.manager === env.manager else {
            handleFailure(CoordinatorError.noWallet)
            return
        }

        // The lock is already on-chain; only the funding ST remains.
        phase = .broadcasting

        do {
            try await PlatformAddressSyncCoordinator.shared.resumeFundFromCore(
                outPointTxid: outPointTxidWire,
                outPointVout: outPointVout,
                recipientAmountDuffs: recipientAmountDuffs)
        } catch {
            if let consumedPhase = Self.alreadyConsumedAssetLockResumePhase(for: error) {
                lastResumeReport = .alreadyConsumed
                AssetLockProbeStore.shared.record(
                    txid: outPointTxidWire, vout: outPointVout, walletIdHex: probeWalletIdHex)
                // Unverified: never consumed. The SDK moves the row to RecoveredFromChain when a ChainLock proof
                // arrives in time, else leaves it pending; the probe above is durable either way
                // (`AssetLockRecoveryService.reading`). Read the row now, as a relaunch will.
                await ShieldedTxLookup.shared.refresh(reason: "platform-fund-resume-already-spent")
                phase = consumedPhase
                schedulePlatformResync()
                return
            }
            switch error {
            case SDKError.stateTransitionResultUnconfirmed, PlatformWalletError.transactionBroadcastUnconfirmed,
                 PlatformWalletError.shieldedSpendUnconfirmed:
                break
            default:
                AssetLockRetryLog.recordFailure(
                    error,
                    prefix: AssetLockRetryLog.shieldPrefix,
                    event: "resume core→platform",
                    txidWire: outPointTxidWire,
                    vout: outPointVout,
                    fundingTypeRaw: Self.addressAssetLockFundingType,
                    statusBeforeRaw: statusBeforeRaw,
                    store: failureStore)
            }
            handlePlatformSpendError(error)
            return
        }

        Self.logger.info("🛡️ SHIELD-TX :: resume core→platform fund completed")
        markInFlightLockConsumed()
        phase = .success
        schedulePlatformResync()
    }

    /// Route 6: Platform address credits → Core L1 payout
    /// (`AddressCreditWithdrawalTransition`). Stages: `.signing →
    /// .broadcasting → .success` — a single opaque call, no proof and no
    /// asset lock. `amountCredits` is what the Core address receives: the
    /// withdrawal carries it plus the Core fee (`WithdrawalCoreFee`), which
    /// it pays out of what it carries; the SDK chooses the paying addresses
    /// and reserves the transition fee on top. The L1 payout arrives
    /// asynchronously once the chain processes the withdrawal; it shows as a
    /// regular incoming transaction.
    ///
    /// `toCoreAddress` nil = the wallet's own receive address (the internal
    /// transfer); an external Send passes the recipient's L1 address.
    func performPlatformWithdraw(
        amountCredits: UInt64,
        toCoreAddress destinationOverride: String? = nil
    ) async {
        guard beginTransfer() else { return }
        Self.logger.info("🛡️ SHIELD-TX :: platform→core withdraw route amount=\(amountCredits, privacy: .private) external=\(destinationOverride != nil)")

        // Destination Core (BIP44, Base58Check) address — for the internal
        // transfer, the wallet's own receive address (same resolution as the
        // shielded withdraw route).
        let coreAddress: String
        // The receive address is own by construction, for the wallet it was
        // read from: the ledger is told with that wallet's id, since the
        // store may not hold the address yet.
        let destinationOwner: CreditSendDestinationOwner
        if let destinationOverride, !destinationOverride.isEmpty {
            coreAddress = destinationOverride
            destinationOwner = .unknownToSite
        } else {
            guard let own = SwiftDashSDKReceiveAddressReader.receiveDestination(),
                  !own.address.isEmpty else {
                handleFailure(CoordinatorError.noReceiveAddress)
                return
            }
            coreAddress = own.address
            destinationOwner = .spendingWallet(own.walletId)
        }

        do {
            try await authorize()
        } catch {
            handleFailure(error)
            return
        }

        phase = .broadcasting
        spendCalled = true

        do {
            try await PlatformAddressSyncCoordinator.shared.withdrawToCore(
                amountCredits: amountCredits,
                address: coreAddress,
                destinationOwner: destinationOwner)
        } catch {
            handlePlatformSpendError(error)
            return
        }

        Self.logger.info("🛡️ SHIELD-TX :: platform→core withdraw completed")
        phase = .success
        schedulePlatformResync()
    }

    /// External send: shielded Orchard notes → a third-party shielded
    /// payment address (`recipientRaw43` = the recipient's raw 43-byte
    /// Orchard address, decoded from their bech32m display form). Stages:
    /// `.signing → .proving → .broadcasting → .success` — same opaque-call
    /// shape as `performWithdraw`/`performUnshield`.
    ///
    /// `plan` (the external send's) is the SDK plan made for `amountCredits`: the transfer runs exactly it, or fails
    /// with `shieldedPlanChanged` and nothing reserved.
    func performShieldedTransfer(
        amountCredits: UInt64,
        sourceAccount: UInt32,
        sweepAll: Bool = false,
        recipientRaw43: Data,
        plan: ShieldedSpendPlan? = nil
    ) async {
        guard beginTransfer() else { return }
        Self.logger.info("🛡️ SHIELD-TX :: shielded→shielded send amount=\(amountCredits, privacy: .private) credits")

        let env: SpendEnvironment
        do {
            env = try resolveSpendEnvironment()
            try refuseUnsupportedSourceAccount(sourceAccount, route: "transfer", sdk: env.sdk)
        } catch {
            handleFailure(error)
            return
        }

        // Re-price the sweep against the note set as it stands now — same
        // guard as `performWithdraw`, so a note that was spent or discovered
        // between Max and confirm fails closed instead of building a bundle
        // the pool can no longer fund exactly.
        if rejectIfShieldedHeld(account: sourceAccount, walletId: env.sdk.walletId) { return }
        guard let submittedAmount = await submittableAmount(
            amountCredits, sweepAll: sweepAll, feeKind: .transfer, account: sourceAccount, sdk: env.sdk, plan: plan)
        else { return }

        do {
            try await authorize()
        } catch {
            handleFailure(error)
            return
        }

        phase = .proving
        spendCalled = true

        do {
            try await runShieldedSpend(account: sourceAccount, walletId: env.sdk.walletId, gate: spendGate) {
                if let plan {
                    try await env.sdk.shieldedTransfer(
                        account: sourceAccount,
                        recipientRaw43: recipientRaw43,
                        amount: submittedAmount,
                        plan: plan)
                } else {
                    try await env.sdk.shieldedTransfer(
                        account: sourceAccount,
                        recipientRaw43: recipientRaw43,
                        amount: submittedAmount)
                }
            }
        } catch {
            if let refusal = error as? ShieldedSpendRefusal {
                // The sync owner refused before the SDK call: nothing was sent.
                spendCalled = false
                handleFailure(refusal)
                return
            }
            handleSpendError(error, manager: env.manager, reportsOutcome: false)
            return
        }

        Self.logger.info("🛡️ SHIELD-TX :: shielded→shielded send completed")
        phase = .broadcasting
        phase = .success
    }

    /// External send: DIP-17 Platform credits → a third-party Platform
    /// bech32m address, via `PlatformSendExecutor` (credit transfer, inputs
    /// auto-selected largest-first). Stages: `.signing → .broadcasting →
    /// .success` — a single opaque transition, no proof and no asset lock.
    func performPlatformSend(destination: String, amountCredits: UInt64) async {
        guard beginTransfer() else { return }
        Self.logger.info("🛡️ SHIELD-TX :: platform→platform send amount=\(amountCredits, privacy: .private) credits")

        do {
            try await authorize()
        } catch {
            handleFailure(error)
            return
        }

        phase = .broadcasting
        spendCalled = true

        do {
            try await PlatformSendExecutor.shared.transfer(
                destination: destination,
                amount: amountCredits)
        } catch {
            handlePlatformSpendError(error)
            return
        }

        Self.logger.info("🛡️ SHIELD-TX :: platform→platform send completed")
        phase = .success
        schedulePlatformResync()
    }

    /// An unknown result that left this attempt's asset lock recorded. The
    /// unknown part may be the lock's own broadcast, before any shield was
    /// sent, so waiting for sync does not always finish the transfer. Resuming
    /// that outpoint pays the recipient the caller passes and cannot pay
    /// twice: consensus consumes a lock once. False once Platform reported
    /// the lock consumed.
    var canResumeUnconfirmedAssetLock: Bool {
        phase == .submittedUnconfirmed && lastAssetLockOutPoint != nil
            && lastAssetLockContext != nil && lastResumeReport == nil
    }

    /// Retry the existing lock after fresh authorization. Retain its outpoint
    /// even when the PIN is cancelled, so the next tap cannot fund a second lock.
    /// Also continues an unconfirmed attempt whose lock is still recorded
    /// (`canResumeUnconfirmedAssetLock`).
    func retryLastAssetLock(recipientRaw43: Data? = nil) async {
        let continuesUnconfirmed = canResumeUnconfirmedAssetLock
        let retryable: Bool
        if case .failed = phase { retryable = true } else { retryable = continuesUnconfirmed }
        guard retryable, let outpoint = lastAssetLockOutPoint,
              let context = lastAssetLockContext else { return }
        do {
            _ = try CoreShieldedDrainService().manager(for: context)
        } catch {
            // The earlier result is still unknown; a refused resume must not
            // turn it into a failure the sheet answers with a fresh payment.
            if !continuesUnconfirmed { handleFailure(error) }
            return
        }
        reset()
        lastAssetLockOutPoint = outpoint
        lastAssetLockContext = context
        await resumeAssetLock(
            outPointTxidWire: outpoint.txidWire,
            outPointVout: outpoint.vout,
            recipientRaw43: recipientRaw43,
            expectedDrainContext: context,
            retryUnverifiedConsumption: true)
        // A resume that stopped or failed says nothing new about the earlier
        // submission: keep the unknown-result state and its recorded lock, so
        // closing the sheet still ends the send flow.
        if continuesUnconfirmed, case .failed = phase {
            lastAssetLockOutPoint = outpoint
            lastAssetLockContext = context
            phase = .submittedUnconfirmed
        }
    }

    /// Reset to `.idle` so the user can retry from a `.failed` state.
    /// Keeps no in-flight observers — the FFI calls themselves are
    /// uncancellable, so this just resets UI state. Does nothing while an
    /// attempt is in flight: leaving the in-flight phases releases the
    /// attempt's `ShieldedAssetLocksInFlight` claim, and the SDK may still be
    /// consuming that lock.
    func reset() {
        guard !phase.isInFlight else {
            assertionFailure("reset() while a transfer is in flight")
            Self.logger.warning("🛡️ SHIELD-TX :: reset() ignored while a transfer is in flight")
            return
        }
        stopAssetLockPolling()
        lastAssetLockOutPoint = nil
        lastAssetLockContext = nil
        lastFailure = nil
        lastFailureSentNothing = false
        lastFailureMaySendAgain = false
        spendCalled = false
        lockHeld = false
        lastResumeRecipientSource = nil
        lastResumeReport = nil
        phase = .idle
    }

    // MARK: - Internal

    private struct BasicEnvironment {
        let manager: PlatformWalletManager
        let walletId: Data
        let network: Network
        let modelContainer: ModelContainer
    }

    private struct Environment {
        let manager: PlatformWalletManager
        let walletId: Data
        let network: Network
        let modelContainer: ModelContainer
        let shieldedRecipient: Data
    }

    /// Host readiness shared by every route. The Core↔Platform legs stop
    /// here; the shielded legs also require the bound Orchard address
    /// (`resolveEnvironment`).
    private func resolveBasicEnvironment() throws -> BasicEnvironment {
        guard let manager = SwiftDashSDKHost.shared.manager else {
            throw CoordinatorError.noManager
        }
        guard let wallet = SwiftDashSDKHost.shared.wallet else {
            throw CoordinatorError.noWallet
        }
        guard let network = SwiftDashSDKHost.shared.runningNetwork else {
            throw CoordinatorError.noNetwork
        }
        guard let modelContainer = SwiftDashSDKHost.shared.modelContainer else {
            throw CoordinatorError.noModelContainer
        }
        return BasicEnvironment(
            manager: manager,
            walletId: wallet.walletId,
            network: network,
            modelContainer: modelContainer)
    }

    /// The SDK a shielded spend runs through: the injected one, or the live
    /// adapter over the host's manager. `manager` is set only for the live
    /// one — it is what the post-spend resync refreshes.
    private struct SpendEnvironment {
        let sdk: ShieldedSpendSDK
        let manager: PlatformWalletManager?
        let liveScope: LiveSpendScope?
    }

    private func resolveSpendEnvironment() throws -> SpendEnvironment {
        if let spendSDK {
            return SpendEnvironment(sdk: spendSDK, manager: nil, liveScope: injectedLiveSpendScope)
        }
        let basic = try resolveBasicEnvironment()
        return SpendEnvironment(
            sdk: LiveShieldedSpendSDK(manager: basic.manager, walletId: basic.walletId),
            manager: basic.manager,
            liveScope: LiveSpendScope(manager: basic.manager, network: basic.network))
    }

    /// The bound Orchard address of the wallet's Shielded account (account 0),
    /// the destination of Core → Shielded.
    private func shieldedDestination(via sdk: ShieldedSpendSDK) throws -> Data {
        let recipient: Data?
        do {
            recipient = try sdk.shieldedDefaultAddress(account: 0)
        } catch {
            throw CoordinatorError.transferFailed(error)
        }
        guard let recipient, recipient.count == 43 else {
            throw CoordinatorError.noShieldedAddress
        }
        return recipient
    }

    private func resolveEnvironment() throws -> Environment {
        let recipient = try shieldedDestination(via: try resolveSpendEnvironment().sdk)
        let basic = try resolveBasicEnvironment()
        return Environment(
            manager: basic.manager,
            walletId: basic.walletId,
            network: basic.network,
            modelContainer: basic.modelContainer,
            shieldedRecipient: recipient)
    }

    /// Whether a pinned transfer may still run: `binding` (when set) is both
    /// the environment resolved for it and the host's active wallet now.
    private func isStillBound(
        _ binding: SwiftDashSDKTransactionSender.CoinJoinWalletBinding?, env: Environment
    ) -> Bool {
        guard let binding else { return true }
        return binding == SwiftDashSDKTransactionSender.CoinJoinWalletBinding(walletId: env.walletId, network: env.network)
            && binding == SwiftDashSDKTransactionSender.CoinJoinWalletBinding.current()
    }

    /// Synchronous single-flight gate. Returns `false` when a transfer is
    /// already in progress (or finished and not yet `reset()`), so a fast
    /// double-tap on Confirm can't queue a second transfer. Because the
    /// coordinator is `@MainActor`, the `phase == .idle` check and the
    /// `.signing` write run with no suspension point between them — the
    /// first caller wins atomically and the second sees `.signing` + bails.
    private func beginTransfer() -> Bool {
        guard phase == .idle else {
            // Logged so a tap that starts nothing is visible in the export.
            Self.logger.info("🛡️ SHIELD-TX :: begin refused phase=\(AppLogMessage.caseName(of: self.phase) ?? "-", privacy: .public)")
            return false
        }
        lastFailure = nil
        lastFailureSentNothing = false
        lastFailureMaySendAgain = false
        spendCalled = false
        lockHeld = false
        lastResumeRecipientSource = nil
        lastResumeReport = nil
        phase = .signing
        return true
    }

    /// `beginTransfer()` for a resume of the lock at (`txidWire`, `vout`): it
    /// also fails the resume when another coordinator is still consuming that
    /// lock, and claims the lock for this attempt. Each entry point (the Home
    /// recovery sheet, the tx detail sheet's retry, a confirm sheet's "Try
    /// again") holds its own coordinator, so the phase gate alone cannot see an
    /// attempt that is already running, such as a transfer waiting minutes for
    /// its ChainLock. A fresh transfer's new lock is claimed from the moment
    /// the SDK builds it, before its row exists, so this also covers it.
    /// `onRefusal` receives the error of a refusal by the registry, before
    /// the failure is shown.
    private func beginTransfer(
        consuming txidWire: Data,
        vout: UInt32,
        drainOperation: UUID?,
        onRefusal: (CoordinatorError) -> Void
    ) -> Bool {
        // A running or finished attempt keeps its claim; the phase gate
        // refuses (and logs) this tap.
        guard phase == .idle else { return beginTransfer() }
        // The lock was built by an earlier attempt and holds this payment's
        // coins, so no failure of the resume proves that nothing was sent.
        spendCalled = true
        lockHeld = true
        let outPoint = ShieldedAssetLocksInFlight.OutPoint(txidWire: txidWire, vout: vout)
        switch ShieldedAssetLocksInFlight.shared.admitResume(outPoint, drainOperation: drainOperation) {
        case .walletReloading:
            Self.logger.info("🛡️ SHIELD-TX :: resume refused vout=\(vout): a removal is reloading the wallet")
            // The caller's `reset()` cleared "Try again"'s outpoint; a refused
            // resume keeps it, so the next tap resumes this lock instead of
            // building a new one.
            lastAssetLockOutPoint = outPoint
            onRefusal(.walletReloading)
            handleFailure(CoordinatorError.walletReloading)
            return false
        case .claimedElsewhere:
            Self.logger.info("🛡️ SHIELD-TX :: resume refused vout=\(vout): the lock is still being consumed by another attempt")
            lastAssetLockOutPoint = outPoint
            onRefusal(.assetLockInFlight)
            handleFailure(CoordinatorError.assetLockInFlight)
            return false
        case .admitted:
            break
        }
        // Idle was checked above with no suspension since, so this admits.
        _ = beginTransfer()
        spendCalled = true
        lockHeld = true
        inFlightOutPoint = outPoint
        return true
    }

    /// Ends a Max drain's claim. A completed drain's lock row can still read
    /// as unfinished after the call returns (the SDK can write its final
    /// status afterwards, or the last refresh was superseded), and the claim
    /// is all that keeps the recovery surfaces from offering to finish it. So
    /// the claim of a completed drain is held until `ShieldedTxLookup` shows
    /// the drain's row (found by its operation id, so a result without an
    /// outpoint is covered too) finished (`AssetLockStatus.isComplete`), or
    /// `drainSettleTimeout` passes; nothing is refreshed from here. A row
    /// missing from the snapshot counts as pending. Any other drain releases
    /// at once. The settler watches `lookup`.
    private static func releaseDrainClaim(_ operation: UUID, completed: Bool, lookup: ShieldedTxLookup = .shared) {
        guard completed else {
            ShieldedAssetLocksInFlight.shared.releaseDrain(operation)
            return
        }
        DrainClaimSettler(operation: operation, timeout: drainSettleTimeout, lookup: lookup).start()
    }

    private static let drainSettleTimeout: TimeInterval = 30

    /// The outcome line of a resume the registry refused. A lock another
    /// attempt is consuming is not a failure of this lock; a wallet reload is
    /// a refusal, as the other refusals before the resume call are.
    private static func logGateRefusal(
        _ refusal: CoordinatorError,
        event: String,
        txidWire: Data,
        vout: UInt32,
        fundingTypeRaw: Int,
        statusBeforeRaw: Int?
    ) {
        if case .assetLockInFlight = refusal {
            AssetLockRetryLog.logOutcome(
                "outcome=skipped reason=in-flight", prefix: AssetLockRetryLog.shieldPrefix, event: event,
                txidWire: txidWire, vout: vout, fundingTypeRaw: fundingTypeRaw, statusBeforeRaw: statusBeforeRaw)
        } else {
            AssetLockRetryLog.logRefusal(
                refusal, prefix: AssetLockRetryLog.shieldPrefix, event: event,
                txidWire: txidWire, vout: vout, fundingTypeRaw: fundingTypeRaw, statusBeforeRaw: statusBeforeRaw)
        }
    }

    private func releaseInFlightOutPoint() {
        guard let inFlightOutPoint else { return }
        ShieldedAssetLocksInFlight.shared.release(inFlightOutPoint)
        self.inFlightOutPoint = nil
    }

    private func markInFlightLockConsumed(in lookup: ShieldedTxLookup = .shared) {
        guard let inFlightOutPoint else {
            Self.logger.warning("🛡️ SHIELD-TX :: finished without a known asset lock to mark consumed")
            return
        }
        lookup.markConsumed(txidWire: inFlightOutPoint.txidWire)
    }

    /// PIN/biometric gate. `phase` is already `.signing` (set synchronously
    /// by `beginTransfer()`); this just awaits user authorization and maps
    /// the cancel/fail outcomes onto coordinator errors.
    private func authorize() async throws {
        do {
            try await authorizeUser()
        } catch DWIdentityAuthorizer.AuthError.cancelled {
            throw CoordinatorError.authCancelled
        } catch {
            throw CoordinatorError.authFailed
        }
    }

    /// `sentNothing` and `maySendAgain` override the proof only where the
    /// failure replaced the SDK's own error, which carried its class.
    private func handleFailure(_ error: Error, sentNothing: Bool? = nil, maySendAgain: Bool? = nil) {
        Self.logger.error("🛡️ SHIELD-TX :: failure \(error)")
        // Before this attempt's spend call, a refusal another payment may have caused sent nothing: an earlier payment
        // is still being processed, and this one may be sent again (Roman, 2026-12-21). Every screen reads it so.
        if let blocked = Self.blockedBeforeSpend(error, spendCalled: spendCalled, lockHeld: lockHeld) {
            DWLogger.log("Shielded transfer: refused before the spend call (\(type(of: blocked))), another payment may block it")
            lastFailure = blocked
            lastFailureSentNothing = true
            // An earlier payment settles and the send may go again; a recovery to finish is not lifted by a Retry.
            lastFailureMaySendAgain = blocked is CoordinatorError
            phase = .failed(Self.failureMessage(for: blocked, sentNothing: true))
            return
        }
        lastFailure = error
        lastFailureSentNothing = Self.failureProvesNothingSent(
            error, spendCalled: spendCalled, lockHeld: lockHeld, proven: sentNothing)
        lastFailureMaySendAgain = Self.failureAllowsSendingAgain(
            error, spendCalled: spendCalled, lockHeld: lockHeld, proven: sentNothing, retryable: maySendAgain)
        DWLogger.log("Shielded transfer: failed (\(type(of: AssetLockInputLimit.innermost(error)))), "
            + "spend called: \(spendCalled), lock held: \(lockHeld), "
            + "sent nothing: \(lastFailureSentNothing), may send again: \(lastFailureMaySendAgain)")
        phase = .failed(Self.failureMessage(for: error, sentNothing: lastFailureSentNothing))
    }

    /// Whether a failure proves this payment sent nothing. Never while an
    /// asset lock built for it holds its coins: Rust's `.notSent` is about
    /// one call, and the lock may still pay. Otherwise `proven`, the route's
    /// own proof where its failure replaced the SDK's error, or
    /// `SpendFailureProof`. A Platform-address helper's own refusal
    /// (`PlatformAddressSyncCoordinator.SendError`) proves it where its case
    /// says it is thrown before the SDK call.
    nonisolated static func failureProvesNothingSent(
        _ error: Error, spendCalled: Bool, lockHeld: Bool, proven: Bool?
    ) -> Bool {
        guard !lockHeld else { return false }
        if let proven { return proven }
        if let refusal = AssetLockInputLimit.innermost(error) as? PlatformAddressSyncCoordinator.SendError {
            return refusal.isRaisedBeforeItsSDKCall
        }
        return SpendFailureProof.sentNothing(error, afterSpendCall: spendCalled)
    }

    /// Whether the payment may be sent again: only after a failure that
    /// proves nothing was sent, and after the spend call only where Rust
    /// allows running it again (`sdkAllowsRunningAgain`). `retryable` is the
    /// route's answer where its failure replaced the SDK's error.
    nonisolated static func failureAllowsSendingAgain(
        _ error: Error, spendCalled: Bool, lockHeld: Bool, proven: Bool?, retryable: Bool?
    ) -> Bool {
        guard failureProvesNothingSent(error, spendCalled: spendCalled, lockHeld: lockHeld, proven: proven)
        else { return false }
        if let retryable { return retryable }
        return !spendCalled || sdkAllowsRunningAgain(error)
    }

    /// Whether Rust allows running the failed call again (`isRetryable`).
    /// A Platform-address helper's refusal allows it where it came before
    /// the SDK call.
    nonisolated static func sdkAllowsRunningAgain(_ error: Error) -> Bool {
        switch AssetLockInputLimit.innermost(error) {
        case let refusal as PlatformWalletError:
            return refusal.isRetryable
        case let refusal as PlatformAddressSyncCoordinator.SendError:
            return refusal.isRaisedBeforeItsSDKCall
        default:
            return false
        }
    }

    /// Whether `error` refused a resume's recipient: the app's own check or
    /// the SDK's error 61, bare or inside `transferFailed`.
    static func isRecipientMismatch(_ error: Error) -> Bool {
        switch AssetLockInputLimit.innermost(error) {
        case PlatformWalletError.assetLockRecipientMismatch, CoordinatorError.resumeRecipientMismatch:
            return true
        default:
            return false
        }
    }

    /// The text a `.failed` phase shows for `error`. The SDK's own text for a
    /// recipient mismatch names both Orchard addresses, so the app's message
    /// replaces it wherever it surfaces. The input limit's advice to combine
    /// coins and try again needs `sentNothing`: a resumed lock over the cap
    /// may have paid, and every screen reads this text.
    static func failureMessage(for error: Error, sentNothing: Bool) -> String {
        if AssetLockInputLimit.isTooManyInputs(error) {
            return sentNothing ? AssetLockInputLimit.message : PossibleSendText.message
        }
        if isRecipientMismatch(error) {
            return CoordinatorError.resumeRecipientMismatch.localizedDescription
        }
        if let local = error as? LocalizedError, let description = local.errorDescription {
            return description
        }
        return error.localizedDescription
    }

    /// Map a shielded-spend FFI error to the right terminal phase. The SDK
    /// throws `PlatformWalletError.shieldedSpendUnconfirmed` when the broadcast
    /// was accepted by relay but its result couldn't be confirmed — the host
    /// must NOT re-submit (a retry risks a double-spend / wasted fee). Surface
    /// that as the distinct, non-retryable `.submittedUnconfirmed` and kick a
    /// shielded sync so the effect lands; everything else is a normal failure.
    /// `reportsOutcome`: false for a spend run through `runShieldedSpend`, which has told the sync owner already.
    private func handleSpendError(_ error: Error, manager: PlatformWalletManager?, reportsOutcome: Bool = true) {
        if case PlatformWalletError.shieldedSpendUnconfirmed = error {
            Self.logger.info("🛡️ SHIELD-TX :: broadcast unconfirmed — awaiting sync, retry suppressed")
            phase = .submittedUnconfirmed
        } else {
            handlePlatformSpendError(error, resyncingShielded: false)
        }
        // Every outcome of a submitted spend, a rejection included.
        if reportsOutcome { scheduleShieldedResync(manager: manager) }
    }

    /// The SDK refused the lock because its build would pay a higher miner
    /// fee than the confirmed one. Nothing was sent: keeps the reported fee
    /// for the next confirmation and fails with it. False for any other error.
    private func handleFeeAboveCeiling(_ error: Error, lockDuffs: UInt64) -> Bool {
        guard let feeDuffs = AssetLockFeeQuote.refusedFeeDuffs(error) else { return false }
        Self.logger.error("🛡️ SHIELD-TX :: asset lock refused — its fee is above the confirmed one")
        AssetLockFeeQuote.recordRefusal(lockDuffs: lockDuffs, feeDuffs: feeDuffs)
        // Running the same call again would be refused the same way; sending
        // again is a new confirmation at the reported fee.
        let sentNothing = SpendFailureProof.sentNothing(error, afterSpendCall: spendCalled)
        handleFailure(
            CoordinatorError.assetLockFeeRose(feeDuffs: feeDuffs),
            sentNothing: sentNothing, maySendAgain: sentNothing)
        return true
    }

    /// An ambiguous broadcast cannot prove the dispatch did not execute.
    /// Keep the submitted state so this sheet never offers a fresh payment.
    private func handlePlatformSpendError(_ error: Error, resyncingShielded: Bool = true) {
        switch error {
        case SDKError.stateTransitionResultUnconfirmed, PlatformWalletError.transactionBroadcastUnconfirmed,
             PlatformWalletError.shieldedSpendUnconfirmed:
            phase = .submittedUnconfirmed
            schedulePlatformResync()
            if resyncingShielded, let manager = SwiftDashSDKHost.shared.manager {
                scheduleShieldedResync(manager: manager)
            }
        default:
            handleFailure(CoordinatorError.transferFailed(error))
        }
    }

    /// Tells the sync owner a spend has an outcome (confirmed, rejected or unknown): it evaluates the hold, reads
    /// the balances again and asks for passes, detached from the transfer flow so a slow sync can't hold the sheet.
    /// Without an injected hook, a test's fake SDK (no `manager`) tells nothing.
    private func scheduleShieldedResync(manager: PlatformWalletManager?) {
        if let spendOutcome {
            spendOutcome()
            return
        }
        guard manager != nil else { return }
        PlatformAddressSyncCoordinator.shared.shieldedSpendOutcome()
    }

    /// Kick the Platform-address (BLAST) sync after a transfer that changes the
    /// DIP-17 Platform balance — `performShield` debits it, `performUnshield`
    /// credits it. `scheduleShieldedResync` only refreshes the shielded side, so
    /// without this the "Platform Payment" balance stays stale until the next
    /// periodic BLAST pass. A few spaced kicks cover the brief indexing lag
    /// before the credit is visible past the BLAST watermark (`syncNow()` no-ops
    /// while a pass is already running, so a single immediate call can miss it).
    /// `performPlatformSend` relies on the same kick after a Platform send.
    private func schedulePlatformResync() {
        guard spendSDK == nil else { return }
        Task {
            var previousDelaySeconds: UInt64 = 0
            for delaySeconds in [UInt64(0), 4, 12] {
                let intervalSeconds = delaySeconds - previousDelaySeconds
                if intervalSeconds > 0 {
                    try? await Task.sleep(nanoseconds: intervalSeconds * 1_000_000_000)
                }
                await PlatformAddressSyncCoordinator.shared.syncNow()
                previousDelaySeconds = delaySeconds
            }
        }
    }

    // MARK: - Asset-lock polling

    /// Mirror `DWIdentityRegistrationCoordinator.startAssetLockPolling` —
    /// 0.5 s cadence, lifetime-bounded by the in-flight transfer. Reads the
    /// row of the lock `capture` holds; until the SDK reports the built lock,
    /// and while its row is not persisted yet, a tick does nothing.
    private func startAssetLockPolling(modelContainer: ModelContainer, capture: NewAssetLockCapture) {
        assetLockPollingTask?.cancel()
        assetLockPollingTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(Self.assetLockPollInterval * 1_000_000_000))
                guard !Task.isCancelled else { return }
                self?.pollAssetLockStatus(modelContainer: modelContainer, capture: capture)
            }
        }
    }

    private func stopAssetLockPolling() {
        assetLockPollingTask?.cancel()
        assetLockPollingTask = nil
    }

    private func pollAssetLockStatus(modelContainer: ModelContainer, capture: NewAssetLockCapture) {
        // Only meaningful while the asset-lock route is in-flight.
        switch phase {
        case .locking, .proving, .broadcasting:
            break
        default:
            return
        }
        guard let key = capture.withLock({ $0 }) else { return }
        do {
            guard let row = try AssetLockRecoveryService.persistedLock(
                txidWire: key.txidWire, vout: key.vout, in: modelContainer.mainContext)
            else { return }
            advancePhaseForAssetLockStatus(row.statusRaw)
        } catch {
            Self.logger.warning("🛡️ SHIELD-TX :: asset-lock poll failed: \(error)")
        }
    }

    /// Map `PersistentAssetLock.statusRaw` to the next phase. Monotonic —
    /// only advances forward (e.g. a late-arriving `Broadcast` after we
    /// already saw `InstantSendLocked` is ignored). The SDK call's return
    /// drives the final `.success` transition, not status 4.
    private func advancePhaseForAssetLockStatus(_ status: Int) {
        switch status {
        case 0, 1: // Built, Broadcast
            // Already at .locking — nothing to do.
            break
        case 2, 3: // InstantSendLocked, ChainLocked
            if phase == .locking {
                phase = .proving
            }
        case 4, 6: // Consumed / DrainCompleted — the ST has landed, FFI is almost back.
            if phase == .locking || phase == .proving {
                phase = .broadcasting
            }
        default:
            break
        }
    }
}

/// The outpoint a fresh-build funding call reports for its new asset lock.
/// Written once on the FFI worker thread, read on the main actor.
typealias NewAssetLockCapture = OSAllocatedUnfairLock<ShieldedAssetLocksInFlight.OutPoint?>

/// Holds a completed Max drain's claim in `ShieldedAssetLocksInFlight` until
/// `ShieldedTxLookup` shows the drain's lock (every entry carrying its
/// operation id) finished — `AssetLockStatus.isComplete` — or the timeout
/// passes; see
/// `ShieldedTransferCoordinator.releaseDrainClaim`. A lock missing from the
/// snapshot counts as pending. Keeps itself alive
/// through its subscription and timer until it releases.
@MainActor
final class DrainClaimSettler {
    private let operation: UUID
    private let timeout: TimeInterval
    private let lookup: ShieldedTxLookup
    private let registry: ShieldedAssetLocksInFlight
    private var subscription: AnyCancellable?
    private var retainedSelf: DrainClaimSettler?

    init(
        operation: UUID,
        timeout: TimeInterval,
        lookup: ShieldedTxLookup = .shared,
        registry: ShieldedAssetLocksInFlight = .shared
    ) {
        self.operation = operation
        self.timeout = timeout
        self.lookup = lookup
        self.registry = registry
    }

    func start() {
        retainedSelf = self
        // Subscribed before the first read, so a change in between is seen.
        subscription = NotificationCenter.default
            .publisher(for: .shieldedTxLookupDidChange, object: lookup)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated { self?.releaseIfSettled() }
            }
        releaseIfSettled()
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [weak self] in
            MainActor.assumeIsolated { self?.release() }
        }
    }

    private func releaseIfSettled() {
        // Every row carrying the drain's id must be finished (consumed, or
        // recorded as a completed drain). RecoveredFromChain is not final for
        // a drain and still offers Retry, so it keeps the claim.
        let rows = lookup.allEntries().filter { $0.info.drainOperation == operation }
        guard !rows.isEmpty,
              rows.allSatisfy({ AssetLockStatus(rawValue: $0.info.statusRaw)?.isComplete == true })
        else { return }
        release()
    }

    private func release() {
        guard retainedSelf != nil else { return }
        subscription?.cancel()
        subscription = nil
        registry.releaseDrain(operation)
        retainedSelf = nil
    }
}

// MARK: - Shielded spend SDK seam

/// The SDK calls a shielded spend makes, with the source account explicit.
/// The coordinator runs its routes through this so a test observes them
/// without the host; `LiveShieldedSpendSDK` is the app's implementation.
@MainActor
protocol ShieldedSpendSDK: AnyObject {
    var walletId: Data { get }

    func shieldedDefaultAddress(account: UInt32) throws -> Data?
    /// Whether an amount-based route (withdraw, unshield, transfer by amount) may spend `account`.
    func spendsByAmount(from account: UInt32) -> Bool
    func sweepAvailability(feeKind: PlatformWalletManager.ShieldedFeeKind, account: UInt32) -> ShieldedSweepAvailability
    /// The most one transition can carry from `account`'s stored notes (`ShieldedSpendCeiling`).
    func oneTransactionCeiling(feeKind: PlatformWalletManager.ShieldedFeeKind, account: UInt32) -> ShieldedSpendCeiling
    func shieldedWithdraw(account: UInt32, toCoreAddress: String, amount: UInt64) async throws
    func shieldedUnshield(account: UInt32, toPlatformAddress: String, amount: UInt64) async throws
    func shieldedTransfer(account: UInt32, recipientRaw43: Data, amount: UInt64) async throws
    /// Runs exactly `plan`; a changed plan throws `PlatformWalletError.shieldedPlanChanged` with nothing sent,
    /// and any other SDK error is passed on as is.
    func shieldedTransfer(account: UInt32, recipientRaw43: Data, plan: IdentityShieldedSpendPlan) async throws
    /// A fresh SDK plan of a spend from `account`; it reads the notes and spends nothing.
    func shieldedPlanSpend(
        account: UInt32, kind: ShieldedSpendKind, amount: ShieldedSpendAmount, coreFeePerByte: UInt32?
    ) async throws -> ShieldedSpendPlan
    /// The plan-bound shielded tip of `review`: its amount to its username, paying its expected recipient or
    /// nothing, from its source, with no memo.
    func shieldedTip(_ review: ContactPaymentReview) async throws
    /// A fresh SDK plan of a withdrawal from `account` to `toCoreAddress`; it reads the notes and spends nothing.
    func shieldedPlanWithdrawal(
        account: UInt32, toCoreAddress: String, amount: ShieldedSpendAmount, coreFeePerByte: UInt32
    ) async throws -> ShieldedSpendPlan
    /// The external send's plan-bound spends: each runs exactly `plan` made for `amount`, or throws
    /// `PlatformWalletError.shieldedPlanChanged` with nothing sent.
    func shieldedWithdraw(
        account: UInt32, toCoreAddress: String, amount: UInt64, coreFeePerByte: UInt32, plan: ShieldedSpendPlan
    ) async throws
    func shieldedUnshield(account: UInt32, toPlatformAddress: String, amount: UInt64, plan: ShieldedSpendPlan) async throws
    func shieldedTransfer(account: UInt32, recipientRaw43: Data, amount: UInt64, plan: ShieldedSpendPlan) async throws
    /// The external send's top-up of an identity from `account`'s notes, bound to `plan` when one is given.
    func shieldedIdentityTopUpFromPool(
        account: UInt32, identityId: Data, amount: UInt64, plan: ShieldedSpendPlan?
    ) async throws
}

extension ShieldedTransferCoordinator.LiveSpendScope {
    /// The manager and network a send would run on, in the form a review's scope records them.
    init(manager: AnyObject, network: Network) {
        self.init(managerInstance: ObjectIdentifier(manager), network: IdentityShieldedScope.networkKey(network))
    }
}

/// A transfer between the wallet's Shielded and Identity Shielded accounts as the holder reviewed it.
struct IdentityShieldedReview: Equatable {
    let id: UUID
    let plan: IdentityShieldedSpendPlan
    let sourceAccount: UInt32
    let destinationAccount: UInt32
    let scope: IdentityShieldedScope

    init(
        id: UUID = UUID(), plan: IdentityShieldedSpendPlan, sourceAccount: UInt32,
        destinationAccount: UInt32, scope: IdentityShieldedScope
    ) {
        self.id = id
        self.plan = plan
        self.sourceAccount = sourceAccount
        self.destinationAccount = destinationAccount
        self.scope = scope
    }
}

/// The closed set of results of sending a reviewed plan; no payload carries Platform's text.
enum IdentityShieldedSendOutcome: Equatable {
    case authCancelled
    case staleScope
    case planChanged
    case confirmed
    case rejected
    case unknown
    /// Another submit of this review, or another transfer, is in flight: nothing was sent for this one.
    case busy
    /// The sync owner refused the source (held, or its holds not read yet): nothing was sent, and the review can be
    /// confirmed again once that ends.
    case refused(ShieldedSpendRefusal)
}

/// A contact payment the payer confirmed: whom it pays, from where, and the plan it spends, in the scope (wallet,
/// network, active identity) it was reviewed in.
struct ContactPaymentReview {
    let id: UUID
    let scope: PayerScope
    let source: ShieldedTipSource
    /// The account the tip spends from, as the sync owner's holds name it: the wallet's Shielded account, or the
    /// payer identity's own account.
    let sourceAccount: UInt32
    let username: String
    let contactIdentityId: Data
    /// The recipient read at Continue, which the tip pays or nothing.
    let expectedRecipient: ShieldedTipRecipient
    /// Credits.
    let amount: UInt64
    let plan: IdentityShieldedSpendPlan

    /// The one place a contact payment's tip source is made: the wallet's Shielded account (account 0), or the
    /// active identity, whose own account the SDK proves with the seed. Nil for any other route.
    static func tipSource(for route: SendRoute, scope: PayerScope) -> ShieldedTipSource? {
        switch route {
        case .shieldedToContact: return .account(0)
        // Only an identity with a registered username pays from its own account (pay-any-username AC-07).
        case .identityShieldedToContact: return scope.hasUsername == true ? scope.identityId.map { .identity($0) } : nil
        case .coreToCore, .coreToShielded, .coreToIdentity, .coreToPlatform, .shieldedToCore, .shieldedToShielded,
             .shieldedToPlatform, .shieldedToIdentity, .platformToCore, .platformToShielded, .platformToPlatform,
             .platformToIdentity, .identityToCore, .identityToPlatform, .identityToIdentity:
            return nil
        }
    }
}

/// The results of sending a reviewed contact payment. `failed` carries the SDK's error for the outcome table; an
/// error of another type is an unknown wallet error.
enum ContactPaymentSendOutcome {
    case sent
    case busy
    case alreadySubmitted
    case authCancelled
    case staleScope
    /// The sync owner's gate refused before the SDK call (a held or unread source): nothing was sent, and the review
    /// stays confirmable.
    case refused(ShieldedSpendRefusal)
    case failed(PlatformWalletError)
}

enum ContactPaymentLog {
    static func source(_ source: ShieldedTipSource) -> String {
        switch source {
        case .account: return "source=shielded"
        case .identity: return "source=identityShielded"
        }
    }
}

/// The host's manager behind `ShieldedSpendSDK`. Every spend carries the
/// per-operation Orchard spend authority (seedless shielded bind, platform
/// #4125/#4126); the SDK holds the resolver alive across the FFI call.
@MainActor
private final class LiveShieldedSpendSDK: ShieldedSpendSDK {
    private let manager: PlatformWalletManager
    let walletId: Data

    init(manager: PlatformWalletManager, walletId: Data) {
        self.manager = manager
        self.walletId = walletId
    }

    func shieldedDefaultAddress(account: UInt32) throws -> Data? {
        try manager.shieldedDefaultAddress(walletId: walletId, account: account)
    }

    func spendsByAmount(from account: UInt32) -> Bool {
        ShieldedTransferCoordinator.liveSpendsByAmount(from: account)
    }

    func sweepAvailability(
        feeKind: PlatformWalletManager.ShieldedFeeKind,
        account: UInt32
    ) -> ShieldedSweepAvailability {
        ShieldedTransferCoordinator.sweepAvailability(feeKind: feeKind, account: account)
    }

    func oneTransactionCeiling(
        feeKind: PlatformWalletManager.ShieldedFeeKind, account: UInt32
    ) -> ShieldedSpendCeiling {
        ShieldedTransferCoordinator.oneTransactionCeiling(feeKind: feeKind, account: account)
    }

    func shieldedWithdraw(account: UInt32, toCoreAddress: String, amount: UInt64) async throws {
        try await manager.shieldedWithdraw(
            walletId: walletId, resolver: MnemonicResolver(), account: account,
            toCoreAddress: toCoreAddress, amount: amount)
    }

    func shieldedUnshield(account: UInt32, toPlatformAddress: String, amount: UInt64) async throws {
        try await manager.shieldedUnshield(
            walletId: walletId, resolver: MnemonicResolver(), account: account,
            toPlatformAddress: toPlatformAddress, amount: amount)
    }

    func shieldedTransfer(account: UInt32, recipientRaw43: Data, amount: UInt64) async throws {
        try await manager.shieldedTransfer(
            walletId: walletId, resolver: MnemonicResolver(), account: account,
            recipientRaw43: recipientRaw43, amount: amount)
    }

    func shieldedTip(_ review: ContactPaymentReview) async throws {
        // A plan not read from the SDK cannot be sent: nothing was called.
        guard let sdkPlan = review.plan.sdkPlan else {
            throw PlatformWalletError.shieldedPlanChanged("plan not from the SDK")
        }
        try await manager.sendShieldedTip(
            walletId: walletId, source: review.source, username: review.username,
            expectedRecipient: review.expectedRecipient, contactIdentityId: review.contactIdentityId,
            amount: review.amount, memo: nil, resolver: MnemonicResolver(), plan: sdkPlan)
    }

    func shieldedTransfer(account: UInt32, recipientRaw43: Data, plan: IdentityShieldedSpendPlan) async throws {
        // A plan not read from the SDK cannot be sent: nothing was called.
        guard let sdkPlan = plan.sdkPlan else { throw PlatformWalletError.shieldedPlanChanged("plan not from the SDK") }
        try await manager.shieldedTransfer(
            walletId: walletId, resolver: MnemonicResolver(), account: account,
            recipientRaw43: recipientRaw43, amount: plan.amount, plan: sdkPlan)
    }

    func shieldedPlanSpend(
        account: UInt32, kind: ShieldedSpendKind, amount: ShieldedSpendAmount, coreFeePerByte: UInt32?
    ) async throws -> ShieldedSpendPlan {
        try await manager.shieldedPlanSpend(
            walletId: walletId, account: account, kind: kind, amount: amount, coreFeePerByte: coreFeePerByte)
    }

    func shieldedPlanWithdrawal(
        account: UInt32, toCoreAddress: String, amount: ShieldedSpendAmount, coreFeePerByte: UInt32
    ) async throws -> ShieldedSpendPlan {
        try await manager.shieldedPlanWithdrawal(
            walletId: walletId, account: account, toCoreAddress: toCoreAddress, amount: amount,
            coreFeePerByte: coreFeePerByte)
    }

    func shieldedWithdraw(
        account: UInt32, toCoreAddress: String, amount: UInt64, coreFeePerByte: UInt32, plan: ShieldedSpendPlan
    ) async throws {
        try await manager.shieldedWithdraw(
            walletId: walletId, resolver: MnemonicResolver(), account: account,
            toCoreAddress: toCoreAddress, amount: amount, coreFeePerByte: coreFeePerByte, plan: plan)
    }

    func shieldedUnshield(
        account: UInt32, toPlatformAddress: String, amount: UInt64, plan: ShieldedSpendPlan
    ) async throws {
        try await manager.shieldedUnshield(
            walletId: walletId, resolver: MnemonicResolver(), account: account,
            toPlatformAddress: toPlatformAddress, amount: amount, plan: plan)
    }

    func shieldedTransfer(account: UInt32, recipientRaw43: Data, amount: UInt64, plan: ShieldedSpendPlan) async throws {
        try await manager.shieldedTransfer(
            walletId: walletId, resolver: MnemonicResolver(), account: account,
            recipientRaw43: recipientRaw43, amount: amount, plan: plan)
    }

    func shieldedIdentityTopUpFromPool(
        account: UInt32, identityId: Data, amount: UInt64, plan: ShieldedSpendPlan?
    ) async throws {
        if let plan {
            // top-up not announced: an adapter; its callers share the name and are checked as SDK calls.
            try await manager.shieldedIdentityTopUpFromPool(
                walletId: walletId, resolver: MnemonicResolver(), account: account,
                identityId: identityId, amount: amount, plan: plan)
        } else {
            // top-up not announced: an adapter; its callers share the name and are checked as SDK calls.
            try await manager.shieldedIdentityTopUpFromPool(
                walletId: walletId, resolver: MnemonicResolver(), account: account,
                identityId: identityId, amount: amount)
        }
    }
}

/// A reserved spend whose outcome is not settled, as the activity row shows it.
struct PendingShieldedSpend: Equatable {
    let account: UInt32
    let kindTag: Int
    let createdAtMs: UInt64

    /// Whole hours since the row was created, rounded down, never negative.
    func ageInWholeHours(now: Date) -> Int {
        let elapsed = now.timeIntervalSince1970 - Double(createdAtMs) / 1000
        return elapsed <= 0 ? 0 : Int(elapsed / 3600)
    }
}
