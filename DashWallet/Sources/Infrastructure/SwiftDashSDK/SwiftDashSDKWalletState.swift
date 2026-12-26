//
//  SwiftDashSDKWalletState.swift
//  DashWallet
//
//  Singleton owner of wallet-side @Published state from SwiftDashSDK.
//  Distinct from SwiftDashSDKSPVCoordinator (which owns chain sync state)
//  because wallet state and chain sync are different concerns even though
//  the FFI couples their event delivery.
//
//  Currently holds wallet balance only (function #5 of the DashSync
//  migration). Transaction history is read directly from SwiftData
//  (`PersistentTransaction` rows written by Rust's persister callback);
//  future migrations may add addresses (#1), identities (#16) etc. as
//  those land. The SPV coordinator's WalletEventsHandler forwards FFI
//  events here; this class owns the @Published Combine surface that
//  BalanceModel and friends subscribe to.
//
//  Hard invariants:
//    1. NEVER throws or crashes from public methods.
//    2. All @Published mutations are marshalled to the main queue so
//       SwiftUI/Combine consumers see updates on the right thread.
//    3. Lifecycle is independent of the SPV coordinator — this class
//       persists across coordinator stop/start cycles. The coordinator
//       seeds/clears it explicitly on import/wipe, not implicitly on
//       SPVClient lifecycle.
//

import Combine
import Foundation
import SwiftData
import SwiftDashSDK

// MARK: - WalletBalance

/// Wallet balance snapshot. The four fields map directly to
/// `SPVWalletEventsHandler.onBalanceUpdated`'s callback parameters.
public struct WalletBalance: Equatable, Sendable {
    public let confirmed: UInt64
    public let unconfirmed: UInt64
    public let immature: UInt64
    public let locked: UInt64

    public init(confirmed: UInt64 = 0, unconfirmed: UInt64 = 0, immature: UInt64 = 0, locked: UInt64 = 0) {
        self.confirmed = confirmed
        self.unconfirmed = unconfirmed
        self.immature = immature
        self.locked = locked
    }

    // The four fields are DISJOINT buckets. `key-wallet`'s
    // `ManagedCoreFundsAccount::update_balance` sorts every UTXO with a single
    // if / else-if chain — locked first, then immature, then
    // confirmed-or-InstantSend-locked-or-trusted, else unconfirmed — so a UTXO
    // contributes to exactly one of them.
    //
    // In particular `locked` is NOT the InstantSend-locked part of `confirmed`:
    // IS-locked funds land in `confirmed`, while `locked` is a separate
    // reserved bucket (`Utxo.is_locked`, intended for CoinJoin-style coin
    // locking). Nothing in production sets that flag today, so it reads 0 —
    // which is why the earlier arithmetic could be wrong here without anyone
    // noticing.

    /// Total user-visible balance — every bucket, matching
    /// `WalletCoreBalance::total()`.
    public var total: UInt64 { confirmed + unconfirmed + immature + locked }

    /// Spendable balance — `confirmed` only.
    ///
    /// Deliberately NOT `WalletCoreBalance::spendable()` (confirmed +
    /// unconfirmed). What gates a real send is the transaction builder's coin
    /// selection, and that is the stricter set: `Utxo::is_spendable`'s own doc
    /// tells callers that want "the spendable balance bucket or conservative
    /// coin selection" to check `is_confirmed || is_instantlocked` — which is
    /// what the `confirmed` bucket already holds (plus trusted change).
    /// Reporting untrusted 0-conf here would offer the user money that coin
    /// selection then refuses, failing the send with "Insufficient funds".
    ///
    /// `locked` is absent from the sum rather than subtracted: the buckets are
    /// disjoint, so it never overlapped `confirmed` to begin with.
    public var spendable: UInt64 { confirmed }

    /// Flat reserve used by `WalletBalance.maxSendable`. Core Max falls back
    /// to it when it has neither a send-all reserve nor a positive pooled UTXO
    /// count, including for an empty pool. Home uses it for the CoinJoin floor
    /// when the CoinJoin input count is unavailable.
    /// The SDK prices this 100,000-byte allowance at its Core fee rate.
    public static var sendFeeReserveDuffs: UInt64 {
        SwiftDashSDKTransactionSender.fee(forBytes: 100_000)
    }

    /// Fee-aware max single-tx output — the SwiftDashSDK replacement for
    /// DashSync `DSAccount.maxOutputAmount`: spendable minus a reserved fee,
    /// floored at 0. Mirrors the shielded `creditsMinusFeeReserve` pattern.
    public var maxSendable: UInt64 { spendable > Self.sendFeeReserveDuffs ? spendable - Self.sendFeeReserveDuffs : 0 }
}

/// The send pool's `confirmed` and `unconfirmed` sums, taken from one read of
/// its accounts so the two halves describe the same moment. Built by
/// `SwiftDashSDKTransactionSender.sendPoolConfirmationSnapshot()`.
struct SendPoolConfirmationSnapshot: Equatable, Sendable {
    let confirmedDuffs: UInt64
    let unconfirmedDuffs: UInt64
}

/// An amount gate's answer for a requested amount. See
/// `SwiftDashSDKWalletState.sendVerdict`.
enum SendFundsVerdict: Equatable {
    case fits
    /// Short now, but it fits once the carried amount (duffs) confirms.
    case confirming(UInt64)
    case insufficient
}

/// The single-flight bookkeeping behind
/// `SwiftDashSDKWalletState.refreshPooledSpendableBalance`, separated from the
/// `Task` machinery so the ownership rule can be exercised without a wallet, an
/// SDK handle or a live task.
///
/// A `Task` reference alone cannot express ownership: cancelling a read and
/// starting its replacement leaves the cancelled read still scheduled, and when
/// it resumes it looks exactly like the read that owns the slot. Clearing the
/// slot from there frees it for a third read while the second is still in
/// flight, and the two then publish in whatever order they happen to finish —
/// which for this value means the send ceiling can settle on a stale figure.
///
/// A generation makes "who owns the slot" answerable: it moves on every claim
/// and on every cancel, so a read can compare the generation it was issued
/// under with the current one and step aside when it is no longer the owner.
struct PooledReadSlot {
    private(set) var generation: UInt64 = 0
    private(set) var isReading = false
    private(set) var rerunRequested = false

    /// Claim the slot for a new read, or `nil` when one is already in flight —
    /// in which case the request is recorded as a single pending rerun rather
    /// than a second concurrent read.
    mutating func begin() -> UInt64? {
        guard !isReading else {
            rerunRequested = true
            return nil
        }
        generation &+= 1
        isReading = true
        return generation
    }

    /// Whether the read issued under `candidate` still owns the slot. One that
    /// does not must publish nothing, clear nothing, consume no rerun and start
    /// no rerun: all four belong to whoever holds the slot now.
    func owns(_ candidate: UInt64) -> Bool {
        isReading && candidate == generation
    }

    /// Release the slot on behalf of the owning read. Returns `true` when a
    /// request arrived while it ran and a rerun should now start.
    mutating func finish(_ candidate: UInt64) -> Bool {
        guard owns(candidate) else { return false }
        isReading = false
        let rerun = rerunRequested
        rerunRequested = false
        return rerun
    }

    /// Abandon whatever is in flight. The generation moves, so the running read
    /// cannot own the slot when it resumes — and cannot take a replacement's.
    mutating func cancel() {
        generation &+= 1
        isReading = false
        rerunRequested = false
    }
}

// MARK: - SwiftDashSDKWalletState

@objc(DWSwiftDashSDKWalletState)
public final class SwiftDashSDKWalletState: NSObject, ObservableObject {

    public static let shared = SwiftDashSDKWalletState()

    private static let logger = AppLogger(category: "swift-sdk-migration.wallet-state")

    /// Latest wallet balance from SwiftDashSDK. `nil` until the first
    /// publication arrives, which `SwiftDashSDKSPVCoordinator`'s balance bridge
    /// makes through `applyBalanceOnMainActor(_:)` as soon as the host has
    /// bound the wallet — before SPV starts, so the persisted balance renders
    /// without a network. `nil` means "not known yet" and must never be read as
    /// an empty wallet. Updated on the main actor.
    @Published public private(set) var balance: WalletBalance? = nil

    /// Fee-aware "Max" / all-funds amount for a core send: spendable minus a
    /// reserve sized from the account's real UTXO count
    /// (`SwiftDashSDKTransactionSender.maxSendFeeReserveDuffs`), floored at 0.
    /// Prefer this over `WalletBalance.maxSendable` (flat `sendFeeReserveDuffs`)
    /// at every core-send "Max" call site so the sent amount tracks the real
    /// fee instead of stranding the flat reserve as change.
    public func feeAwareMaxSendable() -> UInt64 {
        // The pooled figure, not `balance.spendable`: Max filling from the
        // wallet-wide balance is the same lie the amount gate told, one tap
        // more convincing.
        feeAwareMaxSendableAndReserve().max
    }

    /// `feeAwareMaxSendable`'s arithmetic, separated from the SDK reads so the
    /// flooring is testable: a spendable balance at or below the reserve has no
    /// Max at all, rather than wrapping or offering an unsendable amount.
    static func feeAwareMax(spendable: UInt64, reserve: UInt64) -> UInt64 {
        spendable > reserve ? spendable - reserve : 0
    }

    /// Total DIP-17 Platform Payment credit balance across every
    /// PlatformPayment account (`accountType == 14`) for the active
    /// wallet. Reported in credits (1e11 credits per DASH). Refreshed
    /// in lockstep with `balance` updates — every Core-balance event
    /// is treated as a hint that BLAST sync has progressed and a
    /// platform-address re-tally may be worthwhile. The tally itself
    /// runs on a background `ModelContext` and is throttled to ~1
    /// run/second (`refreshPlatformPaymentCredits`), so this property
    /// updates asynchronously shortly after a refresh is requested.
    ///
    /// Consumed by `CreateUsernameViewModel` to gate the
    /// SwiftDashSDK identity-registration flow's funding-source
    /// picker: when this is ≥ the required cost in credits, the
    /// Platform Payment funding path becomes selectable as an
    /// alternative to spending Core UTXOs.
    @Published public private(set) var platformPaymentCredits: UInt64 = 0

    /// `platformPaymentCredits` re-expressed in duffs (credits / 1000),
    /// for parity with the duff-denominated `DWDP_MIN_BALANCE_*`
    /// constants the username form validates against.
    public var platformPaymentCreditsAsDuffs: UInt64 {
        platformPaymentCredits / 1000
    }

    /// Spendable balance (in duffs) sitting in the wallet's CoinJoin
    /// account(s) — the "mixed coins" left stranded once CoinJoin support is
    /// dropped. Refreshed in lockstep with `balance` from
    /// `SwiftDashSDKCoinJoinBalanceReader`. This is the single source of
    /// truth for the post-migration "move your mixed coins" surfaces (the
    /// one-time Home popup and the conditional Settings row), both of which
    /// gate their visibility on `> dust`. Bound here — NOT to the legacy
    /// DashSync `CoinJoinService`, which is being removed.
    @Published public private(set) var coinJoinBalanceDuffs: UInt64 = 0

    /// What a plain send could actually draw on: the accounts `.allSpendable`
    /// pools — BIP44@0, BIP32@0 and the DashPay receiving accounts — counting
    /// only UTXOs coin selection accepts.
    ///
    /// `balance.spendable` is a strict superset: it sums every funding account
    /// the wallet has, CoinJoin included. Gating on it offers money the builder
    /// then refuses, which is what surfaced as "insufficient unreserved core
    /// funds" against a visibly larger balance. Reservations are not subtracted
    /// (the SDK cannot read them yet), so this stays optimistic by whatever an
    /// in-flight build holds — transient, unlike the account-set difference.
    ///
    /// `nil` until the SDK has answered once, and again whenever a read fails.
    /// It must never be 0 *because* the read failed: on the 2026-09-03 QA build
    /// the FFI refused every call (it looked the core-wallet handle up in the
    /// platform-wallet table), the failure was swallowed, and a permanent 0
    /// here zeroed Max and blocked every send in the app. Consumers read
    /// `sendableDuffs`, which falls back to the wallet-wide figure while this
    /// is unknown — over-offering is the pre-#1107 behaviour and recoverable;
    /// a silent 0 is neither.
    @Published public private(set) var pooledSpendableDuffs: UInt64?

    /// The amount gates and Max should read: the pooled figure when the SDK
    /// has supplied one, else `balance.spendable`.
    public var sendableDuffs: UInt64 {
        Self.sendableDuffs(pooled: pooledSpendableDuffs, walletSpendable: balance?.spendable)
    }

    /// The ceiling an open amount screen validates against, as a stream.
    ///
    /// Derived from BOTH inputs and deduplicated on the RESOLVED value: through
    /// a pooled outage the pooled figure stays `nil` while the wallet balance
    /// keeps moving the fallback, so a subscription to the pooled publisher
    /// alone goes silent exactly when the ceiling is moving. Deduplicating the
    /// result instead reacts to whichever half changed and stays quiet when
    /// neither moved the answer.
    ///
    /// Takes its inputs as parameters so the wiring is testable without the
    /// shared instance; `sendableCeiling` passes the published ones.
    static func sendableCeilingPublisher(
        pooled: AnyPublisher<UInt64?, Never>,
        walletSpendable: AnyPublisher<UInt64?, Never>
    ) -> AnyPublisher<UInt64, Never> {
        Publishers.CombineLatest(pooled, walletSpendable)
            .map { sendableDuffs(pooled: $0, walletSpendable: $1) }
            .removeDuplicates()
            .eraseToAnyPublisher()
    }

    /// `sendableCeilingPublisher` over this instance's published inputs.
    var sendableCeiling: AnyPublisher<UInt64, Never> {
        Self.sendableCeilingPublisher(
            pooled: $pooledSpendableDuffs.eraseToAnyPublisher(),
            walletSpendable: $balance.map { $0?.spendable }.eraseToAnyPublisher())
    }

    /// The confirmed balance a plain send CANNOT draw on: what
    /// `balance.spendable` counts and the funding pool does not.
    ///
    /// In practice this is the CoinJoin account, which the pool excludes by
    /// design (spending mixed outputs alongside transparent ones undoes the
    /// mixing). It matters to the Max explanations: these funds are not held
    /// back for fees and are not waiting on confirmations, so saying either
    /// misattributes them — on the wallet in ticket 32081 that would be ~94 of
    /// the 94.6 DASH on screen. Getting them back needs the mixed-coins move,
    /// which is a different instruction entirely.
    ///
    /// Zero while the pooled figure is unknown: an outage is not evidence that
    /// anything is excluded, and `sendableDuffs` is falling back to the
    /// wallet-wide number anyway, so nothing is being held back from Max either.
    public var excludedFromSendPoolDuffs: UInt64 {
        Self.excludedFromSendPool(pooled: pooledSpendableDuffs, walletSpendable: balance?.spendable)
    }

    /// The fallback policy, as a function of its two inputs, so it can be
    /// pinned by tests without a wallet, an SDK handle or the network.
    ///
    /// A *successful* zero must NOT fall back — that is the SDK answering
    /// "nothing here", which is exactly the CoinJoin-only case this ticket is
    /// about. Only `nil`, which means the read failed, falls back.
    static func sendableDuffs(pooled: UInt64?, walletSpendable: UInt64?) -> UInt64 {
        // The lower of the two when both are known. They are independent
        // snapshots taken at different moments: `applyBalance` publishes the
        // wallet-wide figure immediately while the pooled read is still in
        // flight, so a pooled value from before a spend can outlive the
        // wallet-wide one that already reflects it. Gating on the stale
        // higher number lets the screen accept an amount the builder — which
        // selects from current funds — then refuses.
        guard let pooled else { return walletSpendable ?? 0 }
        guard let walletSpendable else { return pooled }
        return min(pooled, walletSpendable)
    }

    /// The pooled shortfall, as a function of its two inputs. Never negative,
    /// and zero whenever the pooled figure is unknown or is not the smaller of
    /// the two (a pooled figure above the wallet-wide one would mean the two
    /// were read at different moments, not that funds are excluded).
    static func excludedFromSendPool(pooled: UInt64?, walletSpendable: UInt64?) -> UInt64 {
        guard let pooled, let walletSpendable, walletSpendable > pooled else { return 0 }
        return walletSpendable - pooled
    }

    /// The amount gates' verdict on `requestedDuffs`: it fits under
    /// `ceilingDuffs`, it would fit once the pool's unconfirmed coins confirm,
    /// or it is short either way.
    ///
    /// Those gates are built on `sendableDuffs`, which is capped by
    /// `WalletBalance.spendable` (confirmed coins only), while the balance on
    /// screen counts every bucket — so right after a receive an amount the user
    /// can see is refused. This tells that case apart from a real shortfall so
    /// it is not reported as "Insufficient funds".
    ///
    /// `ceilingDuffs` is the gate the caller applied and `reserveDuffs` what
    /// the send needs on top of the amount once the coins confirm — the fee
    /// reserve, whether or not the gate itself holds it back (a fee-aware
    /// ceiling does, see `feeAwareMaxSendableAndReserve`; `sendableDuffs`
    /// does not). It is read only when it can change the verdict.
    ///
    /// The pool is read live; `sendableDuffs` is the cached pooled figure,
    /// refreshed asynchronously after each balance event. Its re-read fires
    /// `sendVerdictInputsPublisher`, so a screen that follows it (DashSpend, Send)
    /// judges a verdict given in between again once it lands. Never `confirming` while the pooled figure is
    /// unknown: `sendableDuffs` then falls back to the wallet-wide balance,
    /// CoinJoin included, which the pool total cannot be compared with.
    func sendVerdict(
        requestedDuffs: UInt64,
        ceilingDuffs: UInt64,
        reserveDuffs: @autoclosure () -> UInt64
    ) -> SendFundsVerdict {
        guard requestedDuffs > ceilingDuffs else { return .fits }
        guard pooledSpendableDuffs != nil else { return .insufficient }
        return Self.judgeShortfall(
            requested: requestedDuffs,
            sendable: sendableDuffs,
            pool: SwiftDashSDKTransactionSender.sendPoolConfirmationSnapshot(),
            reserve: reserveDuffs)
    }

    /// `sendVerdict` for an amount already above its ceiling, separated from
    /// the SDK reads.
    ///
    /// Only what confirmation can add to `sendable` counts toward the fit: the
    /// pool's `unconfirmed`, capped by how far the pool total sits above
    /// `sendable` (a gate that already counts some unconfirmed coins gains no
    /// more from them). The amount named is the pool's `unconfirmed` — what is
    /// actually confirming. Nothing is waiting when the pool holds no unconfirmed
    /// coins — a gap with nothing confirming, such as a pooled figure not
    /// re-read yet or an account the SDK's pool does not fund from, is not
    /// something waiting fixes, and would otherwise say "wait" for good.
    ///
    /// It is `confirming` when `requested + reserve` fits in `sendable` plus
    /// what confirmation adds. The reserve can be a walk over every pooled UTXO, so it
    /// is read only for an amount that fits with none.
    static func judgeShortfall(
        requested: UInt64,
        sendable: UInt64,
        pool: SendPoolConfirmationSnapshot?,
        reserve: () -> UInt64
    ) -> SendFundsVerdict {
        guard let pool, pool.unconfirmedDuffs > 0 else { return .insufficient }
        let onceConfirmed = pool.confirmedDuffs &+ pool.unconfirmedDuffs
        guard onceConfirmed > sendable else { return .insufficient }
        let capacity = sendable &+ min(pool.unconfirmedDuffs, onceConfirmed - sendable)
        guard requested <= capacity else { return .insufficient }
        let reserveDuffs = reserve()
        guard reserveDuffs <= capacity - requested else { return .insufficient }
        return .confirming(pool.unconfirmedDuffs)
    }

    /// `feeAwareMaxSendable()` together with the reserve it subtracted, for a
    /// caller that also needs to know what its ceiling held back — one UTXO
    /// enumeration instead of two.
    public func feeAwareMaxSendableAndReserve() -> (max: UInt64, reserve: UInt64) {
        let reserve = SwiftDashSDKTransactionSender.maxSendFeeReserveDuffs()
        return (Self.feeAwareMax(spendable: sendableDuffs, reserve: reserve), reserve)
    }

    /// Fires whenever an amount gate's verdict can change: the sendable
    /// ceiling moved, or the wallet balance did. Coins starting or finishing
    /// to confirm decide between "Insufficient funds" and "still confirming"
    /// without moving the ceiling at all, and the fee reserve the verdict keeps
    /// follows the pool's UTXO count, which an immature or locked coin moves
    /// while every spendable figure stays put — both show up only as a balance
    /// change. Emits the current state on subscription.
    ///
    /// Follows the pooled figure itself, not the ceiling resolved from it: the
    /// verdict needs that figure to be known at all, and its first arrival can
    /// leave the ceiling where the wallet-wide fallback had it.
    public var sendVerdictInputsPublisher: AnyPublisher<Void, Never> {
        Self.sendVerdictInputsPublisher(
            pooled: $pooledSpendableDuffs.eraseToAnyPublisher(),
            balance: $balance.eraseToAnyPublisher())
    }

    /// `sendVerdictInputsPublisher`'s wiring, taking its inputs as parameters
    /// so it is testable without the shared instance. The ceiling is a
    /// function of these two, so it needs no stream of its own.
    static func sendVerdictInputsPublisher(
        pooled: AnyPublisher<UInt64?, Never>,
        balance: AnyPublisher<WalletBalance?, Never>
    ) -> AnyPublisher<Void, Never> {
        Publishers.CombineLatest(pooled.removeDuplicates(), balance.removeDuplicates())
            .map { _ in () }
            .eraseToAnyPublisher()
    }

    // MARK: - Obj-C bridge

    /// Notification posted on the main queue whenever the published
    /// `balance` changes (including clears). Obj-C consumers that can't
    /// subscribe to the `@Published` Combine pipeline should observe
    /// this notification and read `currentTotalBalance`. Swift consumers
    /// should subscribe to `$balance` directly.
    @objc public static let balanceDidChangeNotification =
        NSNotification.Name("DWSwiftDashSDKWalletStateBalanceDidChange")

    /// Notification posted on the main queue AFTER the active wallet is
    /// switched at runtime (`SwiftDashSDKWalletRuntime.switchWallet`) — the
    /// host has bound the new wallet and its balance state has been seeded.
    /// Consumers that cache per-wallet state keyed off the host's active
    /// wallet (identity snapshot, DashPay contacts, tx list, DashPay tab
    /// gating) observe this to invalidate and reload for the new wallet.
    ///
    /// A distinct name (guardrail #5): it is NOT a re-emission of any DashSync
    /// `DS*` name nor of `balanceDidChangeNotification` — a balance change and
    /// an active-wallet change are different events, and the switch drives the
    /// balance notification separately (via `clearAllState` + the SPV re-seed).
    @objc public static let activeWalletDidChangeNotification =
        NSNotification.Name("DWSwiftDashSDKWalletStateActiveWalletDidChange")

    /// Obj-C-friendly accessor for the current total balance in satoshis.
    /// Returns 0 when no balance is published yet (e.g. before SPV first
    /// emits a balance event for an imported wallet, or after `clearBalance`).
    @objc public static var currentTotalBalance: UInt64 {
        return shared.balance?.total ?? 0
    }

    private override init() {
        super.init()
    }

    // MARK: - Apply (called from SPV event handler)

    /// Called from `SwiftDashSDKSPVCoordinator.WalletEventsHandler.onBalanceUpdated`
    /// on every relevant block / mempool tx / InstantSend confirmation.
    /// Marshals to the main queue so SwiftUI/Combine consumers receive
    /// updates on the right thread.
    /// MainActor-isolated callers use `applyBalanceOnMainActor(_:)` instead,
    /// which publishes synchronously.
    public func applyBalance(_ snapshot: WalletBalance) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            MainActor.assumeIsolated { self.publishBalance(snapshot) }
        }
    }

    /// Publish from a caller the compiler already knows is MainActor-isolated:
    /// `SwiftDashSDKSPVCoordinator`'s balance bridge. Isolation is checked
    /// statically here, so no `Thread.isMainThread` proxy stands in for it and
    /// nothing can trap on a main-thread callback that is not running on the
    /// MainActor's executor.
    ///
    /// Synchronous on purpose. The startup publication is followed by
    /// main-actor work that can hold the actor for seconds before reaching any
    /// suspension point — the DashPay readiness budget lookup, and on the
    /// non-DASHPAY build the CoinJoin recovery-gap widening, which
    /// pre-generates addresses. Marshalling would park the assignment behind
    /// that and leave the home screen on 0.00 for exactly as long, which is the
    /// symptom this publication exists to remove.
    @MainActor
    public func applyBalanceOnMainActor(_ snapshot: WalletBalance) {
        publishBalance(snapshot)
    }

    /// The single publication path, main-actor bound. Both refresh methods
    /// read MainActor-isolated `SwiftDashSDKHost.shared` state; the credits
    /// refresh only schedules a throttled background tally, so this stays
    /// cheap even during sync-burst balance events.
    @MainActor
    private func publishBalance(_ snapshot: WalletBalance) {
        balance = snapshot
        refreshPlatformPaymentCredits()
        refreshCoinJoinBalance()
        refreshPooledSpendableBalance()
        NotificationCenter.default.post(
            name: SwiftDashSDKWalletState.balanceDidChangeNotification,
            object: nil)
    }

    /// Non-nil while a Platform-credit tally (plus its 1 s cool-down)
    /// is in flight. Requests arriving during that window flip
    /// `platformCreditsRerunRequested` instead of spawning another
    /// fetch, and replay as a single trailing tally when the window
    /// closes — so sync-burst balance events (one every ~0.5 s) cost
    /// at most one SwiftData round trip per second and the final
    /// event's state is always applied.
    @MainActor private var platformCreditsTallyTask: Task<Void, Never>?
    @MainActor private var platformCreditsRerunRequested = false

    /// Request a re-tally of the Platform Payment credit balance from
    /// SwiftData. Idempotent — safe to call from any MainActor
    /// consumer that wants a fresh snapshot (e.g.
    /// `CreateUsernameViewModel.observeBalance` on view-model init,
    /// before the next Core-balance hook fires). No-op when the wallet
    /// handle or model container isn't ready.
    ///
    /// Asynchronous: the fetch + sum runs on a background
    /// `ModelContext` and publishes into `platformPaymentCredits` on
    /// the MainActor when it lands — this method returns before the
    /// value updates, so consumers observe `$platformPaymentCredits`
    /// rather than reading it on return. Keeping the SQLite work
    /// off-main matters because the tally can block on the WAL write
    /// lock while the background sync persister is committing (every
    /// ~0.5 s during sync), which used to stall the main thread.
    ///
    /// `@MainActor` is required because the function reads
    /// `SwiftDashSDKHost.shared.wallet/.modelContainer`, both
    /// MainActor-isolated. The non-MainActor entry points on this
    /// class (`applyBalance`, `clearBalance`, `clearAllState`)
    /// dispatch through their existing `DispatchQueue.main.async` and
    /// call this via `MainActor.assumeIsolated`.
    @MainActor
    public func refreshPlatformPaymentCredits() {
        if platformCreditsTallyTask != nil {
            platformCreditsRerunRequested = true
            return
        }
        platformCreditsTallyTask = Task { @MainActor [weak self] in
            await self?.tallyPlatformPaymentCredits()
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            // On cancellation `cancelPlatformCreditsTally` already
            // reset the throttle state (and may have been replaced by
            // a newer task) — don't clobber it.
            guard let self, !Task.isCancelled else { return }
            let rerun = self.platformCreditsRerunRequested
            self.platformCreditsRerunRequested = false
            self.platformCreditsTallyTask = nil
            if rerun {
                self.refreshPlatformPaymentCredits()
            }
        }
    }

    /// One Platform-credit tally: fetch the wallet's
    /// `PersistentPlatformAddress` balances on a background context,
    /// then publish the sum. Only `refreshPlatformPaymentCredits`
    /// calls this (inside `platformCreditsTallyTask`), so
    /// `Task.isCancelled` reflects a wipe/switch cancellation from
    /// `cancelPlatformCreditsTally` and gates the publish.
    @MainActor
    private func tallyPlatformPaymentCredits() async {
        guard
            let walletId = SwiftDashSDKHost.shared.wallet?.walletId,
            let container = SwiftDashSDKHost.shared.modelContainer
        else {
            if platformPaymentCredits != 0 {
                platformPaymentCredits = 0
            }
            return
        }

        // Fetch the address rows directly — one indexed SQLite
        // statement via the denormalized `walletId` column — instead
        // of traversing `PersistentAccount.platformAddresses`, which
        // faults every row through its own `performAndWait` fetch.
        // Platform addresses exist only under PlatformPayment
        // accounts (`accountType == 14`), so the wallet-scoped
        // address set equals the account-scoped tally. The persister
        // keeps `balance` upserted by BLAST sync, so fetch + sum is
        // sufficient; no live FFI call needed.
        let total: UInt64? = await Task.detached(priority: .utility) {
            let descriptor = FetchDescriptor<PersistentPlatformAddress>(
                predicate: PersistentPlatformAddress.predicate(walletId: walletId))
            do {
                let context = ModelContext(container)
                return try context.fetch(descriptor).reduce(UInt64(0)) { $0 + $1.balance }
            } catch {
                Self.logger.warning("💰 WALLET :: platformPaymentCredits fetch failed: \(error)")
                return nil
            }
        }.value

        guard let total, !Task.isCancelled else { return }
        if platformPaymentCredits != total {
            platformPaymentCredits = total
            Self.logger.debug("💰 WALLET :: platformPaymentCredits=\(total, privacy: .private) credits")
        }
    }

    /// Drop any in-flight tally so it cannot publish a stale total
    /// after the clear paths reset `platformPaymentCredits` to 0
    /// (wipe-then-recover, network switch).
    @MainActor
    private func cancelPlatformCreditsTally() {
        platformCreditsTallyTask?.cancel()
        platformCreditsTallyTask = nil
        platformCreditsRerunRequested = false
    }

    /// Re-tally the CoinJoin-account spendable balance via
    /// `SwiftDashSDKCoinJoinBalanceReader` (an in-memory read of the live
    /// per-account balances). Idempotent; safe to call from any MainActor
    /// consumer that needs a fresh snapshot — e.g. the sweep coordinator
    /// forces a refresh right after a successful sweep so the popup/Settings
    /// row self-clear without waiting for the next balance event.
    ///
    /// `@MainActor` for symmetry with `refreshPlatformPaymentCredits`; the
    /// reader detects the main thread and reads synchronously.
    /// Re-read the pooled spendable balance from the SDK. Refreshed with every
    /// balance event, like the CoinJoin tally beside it.
    ///
    /// The read itself is NOT done here. `pooledSpendableBalance()` bridges
    /// synchronously into Rust, waits on the wallet-manager read lock and walks
    /// every funding account's UTXO set — on the main actor that is a stall
    /// behind whatever writer holds the lock (block processing, a finalizing
    /// build), during exactly the balance-event bursts that call this. The
    /// wallet handle is captured here, the read runs off-main, and the result
    /// is published back on the main actor only if it still describes the
    /// wallet that asked for it.
    ///
    /// Overlapping requests coalesce the way the Platform-credit tally does:
    /// one read in flight, and a request arriving during it schedules exactly
    /// one re-run rather than another concurrent read.
    @MainActor
    public func refreshPooledSpendableBalance() {
        guard let wallet = SwiftDashSDKHost.shared.wallet else {
            cancelPooledSpendableRead()
            markPooledSpendableUnavailable(reason: "no active wallet")
            return
        }
        guard let generation = pooledReadSlot.begin() else { return }

        let walletId = wallet.walletId
        let network = SwiftDashSDKHost.shared.runningNetwork
        pooledSpendableReadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let outcome: Result<UInt64, Error> = await Task.detached(priority: .utility) {
                do {
                    return .success(try wallet.coreWallet().pooledSpendableBalance())
                } catch {
                    return .failure(error)
                }
            }.value

            // A read that was cancelled, or superseded by a later one, no
            // longer owns any of what follows. Without this it would clear the
            // REPLACEMENT read's task slot on its way out, which lets a third
            // read start while the second is still running — and then the two
            // publish in whatever order they finish.
            guard self.pooledReadSlot.owns(generation) else { return }
            self.pooledSpendableReadTask = nil
            // A wallet switch or network change while the read was in flight
            // makes its answer describe someone else's funding pool.
            let stillCurrent = SwiftDashSDKHost.shared.wallet?.walletId == walletId
                && SwiftDashSDKHost.shared.runningNetwork == network
            if stillCurrent, !Task.isCancelled {
                switch outcome {
                case .success(let duffs):
                    self.hasLoggedPooledSpendableOutage = false
                    if self.pooledSpendableDuffs != duffs {
                        self.pooledSpendableDuffs = duffs
                        Self.logger.debug("💰 WALLET :: pooledSpendableDuffs=\(duffs, privacy: .private)")
                    }
                case .failure(let error):
                    self.markPooledSpendableUnavailable(reason: AppLogMessage.errorSummary(error))
                }
            }

            if self.pooledReadSlot.finish(generation) {
                self.refreshPooledSpendableBalance()
            }
        }
    }

    /// Non-nil while a pooled read is in flight, purely so it can be cancelled.
    /// Which read is entitled to publish, clear the slot or start a rerun is
    /// decided by `pooledReadSlot`, not by this reference.
    @MainActor private var pooledSpendableReadTask: Task<Void, Never>?
    @MainActor private var pooledReadSlot = PooledReadSlot()

    /// Drop any in-flight pooled read so it cannot publish after a clear.
    ///
    /// The completion's wallet/network check is not enough on its own: through
    /// `prepareForNetworkSwitch` and the wipe paths the host still reports the
    /// same wallet and network while the published state has already been
    /// cleared, so a read issued before the clear would pass that check and
    /// republish the outgoing ceiling into the new state. Same shape as
    /// `cancelPlatformCreditsTally`, and called from the same places.
    @MainActor
    private func cancelPooledSpendableRead() {
        pooledSpendableReadTask?.cancel()
        pooledSpendableReadTask = nil
        pooledReadSlot.cancel()
    }

    /// Drop the pooled figure so `sendableDuffs` falls back to the wallet-wide
    /// balance, and say why — once per outage, not once per balance tick. A
    /// failure that repeats every tick is the signature to look for when Max
    /// or the amount gate misbehave.
    @MainActor
    private func markPooledSpendableUnavailable(reason: String) {
        guard pooledSpendableDuffs != nil || !hasLoggedPooledSpendableOutage else { return }
        hasLoggedPooledSpendableOutage = true
        pooledSpendableDuffs = nil
        Self.logger.error(
            "💰 WALLET :: pooledSpendableDuffs unavailable, falling back to balance.spendable: \(reason, privacy: .public)")
    }

    @MainActor private var hasLoggedPooledSpendableOutage = false

    @MainActor
    public func refreshCoinJoinBalance() {
        let duffs = SwiftDashSDKCoinJoinBalanceReader.coinJoinSpendableDuffs()
        if coinJoinBalanceDuffs != duffs {
            coinJoinBalanceDuffs = duffs
            Self.logger.debug("💰 WALLET :: coinJoinBalanceDuffs=\(duffs, privacy: .private)")
        }
    }

    // MARK: - Clear

    /// Drop the published balance back to "not known yet".
    ///
    /// Called by `SwiftDashSDKSPVCoordinator` when Core SPV stops and when the
    /// balance bridge finds no wallet bound to the host — NOT on the wipe path,
    /// which resets per-wallet options through
    /// `DWGlobalOptions.restoreToDefaults()` in `SwiftDashSDKWalletWiper`.
    /// Without this the published value would keep showing the previous
    /// wallet's balance until the next balance event arrives.
    @objc public func clearBalance() {
        DispatchQueue.main.async { [weak self] in
            Self.logger.info("💰 WALLET :: clearing balance")
            self?.balance = nil
            MainActor.assumeIsolated {
                self?.cancelPlatformCreditsTally()
                self?.cancelPooledSpendableRead()
            }
            self?.platformPaymentCredits = 0
            self?.coinJoinBalanceDuffs = 0
            self?.pooledSpendableDuffs = nil
            NotificationCenter.default.post(
                name: SwiftDashSDKWalletState.balanceDidChangeNotification,
                object: nil)
        }
    }

    /// Clears wallet state synchronously on the main queue. Runtime
    /// transitions use this so a restart cannot race with stale published
    /// wallet data lingering after a network switch.
    public func clearAllState() {
        let clearBlock = { [weak self] in
            Self.logger.info("💰 WALLET :: clearing all wallet state")
            self?.balance = nil
            MainActor.assumeIsolated {
                self?.cancelPlatformCreditsTally()
                self?.cancelPooledSpendableRead()
            }
            self?.platformPaymentCredits = 0
            self?.coinJoinBalanceDuffs = 0
            self?.pooledSpendableDuffs = nil
            NotificationCenter.default.post(
                name: SwiftDashSDKWalletState.balanceDidChangeNotification,
                object: nil)
        }

        if Thread.isMainThread {
            clearBlock()
        } else {
            DispatchQueue.main.sync(execute: clearBlock)
        }
    }
}

/// The active wallet and network. `activeWalletDidChangeNotification` is
/// posted for a switch and also for a rebind of the same wallet (a rows
/// rebuild, a stores reset), so a reader that must tell them apart compares
/// this before and after.
struct ActiveWalletContext: Equatable {
    let walletId: Data?
    let network: Network?

    @MainActor static var current: ActiveWalletContext {
        ActiveWalletContext(
            walletId: SwiftDashSDKHost.shared.wallet?.walletId,
            network: SwiftDashSDKHost.shared.runningNetwork)
    }
}
