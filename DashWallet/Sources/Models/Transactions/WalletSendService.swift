//
//  WalletSendService.swift
//  DashWallet
//
//  Shared send boundary for standard and selected-input SwiftDashSDK sends.
//

import Combine
import Foundation
import SwiftDashSDK
import SwiftData

/// Core-chain transaction constants the app needs without DashSync.
enum CoreTxConstants {
    /// DashSync's TX_MIN_OUTPUT_AMOUNT: TX_FEE_PER_B(1) × 3 × (TX_OUTPUT_SIZE(34) +
    /// TX_INPUT_SIZE(148)) = 546 duffs — the standard dust threshold; no txout below this.
    static let minOutputAmount: UInt64 = 546

    /// Why a payment of `duffs` cannot go out, or nil when it can. Nodes drop a
    /// transaction with an output below the dust threshold without answering, so
    /// such a payment is refused before it is signed.
    static func belowMinimumOutputMessage(duffs: UInt64) -> String? {
        duffs < minOutputAmount ? minimumOutputMessage : nil
    }

    static var minimumOutputMessage: String {
        String(localized: "Dash payments can't be less than \(minOutputAmount.formattedDashAmount)",
            comment: "Send: error when the payment amount is below the smallest amount the Dash network accepts. %@ = that minimum amount with the Dash sign.")
    }
}

/// The one confirmed send that is waiting for the network, app-wide. While it waits, no other
/// send starts, and links that would replace the screen are refused. The Send screen shows the
/// wait on its Continue button and stays until the outcome (`SendViewModel` follows `didBegin`
/// and `didEnd`).
///
/// Claimed around the wait itself — a standard send's broadcast, a merchant request's
/// build, acknowledgement and awaited broadcast, a contact payment's send — with `end()` in a
/// `defer`. A merchant request sent without waiting for the verdict (gift cards) releases it once
/// the merchant has acknowledged: the merchant holds the signed transaction from then on, and the
/// broadcast that follows in the background decides nothing the user waits for.
///
/// The wallet runtime stops only between sends: every stop (a reset, a switch, a wipe's teardown,
/// an SPV stop or restart, the host's own stop) closes the slot first (`closeForRuntimeStop`),
/// waits for the send holding it to get its outcome, and reopens it when the stop is done. A send
/// that tries to start while the slot is closed is refused as well, with its own text.
@objc(DWSendInFlight)
final class SendInFlight: NSObject {
    @objc static let didBeginNotification = Notification.Name("DWSendInFlightDidBegin")
    @objc static let didEndNotification = Notification.Name("DWSendInFlightDidEnd")

    private static let lock = NSLock()
    private static var active = false
    /// Runtime stops in progress; while above zero no send starts.
    private static var closures = 0
    /// Runtime stops waiting for the active send's outcome.
    private static var drainWaiters: [CheckedContinuation<Void, Never>] = []

    @objc static var isActive: Bool {
        lock.lock()
        defer { lock.unlock() }
        return active
    }

    /// Claims the slot, or throws the refusal when another send already holds it.
    static func begin() throws {
        lock.lock()
        if let refusal = refusalUnderLock() {
            lock.unlock()
            throw refusal
        }
        active = true
        // Queued under the lock, so "began" and "ended" reach the main queue in claim order.
        post(didBeginNotification)
        lock.unlock()
    }

    /// Releases the slot. The "ended" notification is queued on the main queue before the
    /// caller queues the outcome there, so the button's progress is gone before the outcome shows.
    static func end() {
        lock.lock()
        active = false
        post(didEndNotification)
        let waiters = drainWaiters
        drainWaiters = []
        lock.unlock()
        waiters.forEach { $0.resume() }
    }

    /// Throws the refusal while another send waits or the wallet is stopping, for the checks
    /// that run before the PIN.
    static func refuseIfActive() throws {
        if let refusal = currentRefusal { throw refusal }
    }

    /// Why a send may not start now, or nil: another send waits, or the wallet is stopping.
    @objc static var currentRefusal: NSError? {
        lock.lock()
        defer { lock.unlock() }
        return refusalUnderLock()
    }

    /// Called with `lock` held.
    private static func refusalUnderLock() -> NSError? {
        if closures > 0 { return stoppingRefusal }
        if active { return refusal }
        return nil
    }

    /// Closes the slot for a runtime stop, and returns once no send holds it. Pair with
    /// `reopenAfterRuntimeStop()`.
    static func closeForRuntimeStop() async {
        await withCheckedContinuation { (waiter: CheckedContinuation<Void, Never>) in
            lock.lock()
            closures += 1
            if active {
                drainWaiters.append(waiter)
                lock.unlock()
            } else {
                lock.unlock()
                waiter.resume()
            }
        }
    }

    static func reopenAfterRuntimeStop() {
        lock.lock()
        closures = max(0, closures - 1)
        lock.unlock()
    }

    /// Runs `work` holding the slot, and releases it as soon as `work` returns or throws —
    /// before the caller reports the outcome.
    static func holding<T>(_ work: () async throws -> T) async throws -> T {
        try begin()
        defer { end() }
        return try await work()
    }

    /// Either refusal: nothing was sent and nothing stays reserved.
    @objc(isRefusalError:)
    static func isRefusal(_ error: NSError) -> Bool {
        guard error.domain == WalletSendService.errorDomain else { return false }
        return error.code == WalletSendService.ErrorCode.sendInFlight.rawValue
            || error.code == WalletSendService.ErrorCode.walletStopping.rawValue
    }

    private static var refusal: NSError {
        WalletSendService.makeError(
            code: .sendInFlight,
            description: String(
                localized: "Another payment is being sent. Try again when it has finished.",
                comment: "Send refused while an earlier payment waits for the network"))
    }

    private static var stoppingRefusal: NSError {
        WalletSendService.makeError(
            code: .walletStopping,
            description: String(
                localized: "Nothing was sent: the wallet is stopping or restarting. Try again once it is running.",
                comment: "Send refused while the wallet stops or restarts (a switch, a reset, a sync stop or restart)"))
    }

    private static func post(_ name: Notification.Name) {
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: name, object: nil)
        }
    }
}

@objc(DWPreparedStandardSend)
final class PreparedStandardSend: NSObject {
    @objc let txData: Data
    @objc let txHash: Data
    @objc let fee: UInt64
    @objc let address: String
    @objc let amount: UInt64

    /// What the send takes from the wallet, amount plus fee: the figure the PIN / biometric
    /// prompt is given, so the biometric spending limit counts the fee too.
    @objc var debit: UInt64 { amount + fee }

    /// Wire-order txid (`Transaction.txHashData` convention — the storage/
    /// metadata key order). `txHash` stays DISPLAY order (see `buildAndSign`);
    /// this accessor and the registry `record` calls are the only conversion
    /// points.
    @objc var txidWire: Data { Data(txHash.reversed()) }

    private enum BroadcastState {
        case ready
        case broadcasting
        case accepted
        case unknown(NSError)
    }

    /// Production captures the built SDK transaction in this closure; tests
    /// inject deterministic outcomes without manufacturing an FFI transaction.
    /// Discarding this prepared object abandons the build and releases its
    /// reserved inputs (the captured `FinalizedCoreTransaction`'s deinit).
    private let broadcastAction: () throws -> CoreTransactionBroadcastOutcome
    private let ensureOnlineAction: () throws -> Void
    private let checkSendableAction: () throws -> Void

    /// A rejected or local failure returns to `ready`. An ambiguous network
    /// outcome is terminal for this prepared transaction: broadcasting it again
    /// could double-send if the first request actually reached Core.
    ///
    /// The captured `FinalizedCoreTransaction` is single-shot: the first
    /// `broadcastAction` invocation consumes it, so a `ready`-state retry after
    /// a rejected/failed attempt surfaces the SDK's already-consumed error
    /// instead of rebroadcasting (safe — no double send; the reservation is
    /// reconciled Rust-side) and the send must be re-prepared. Only failures
    /// BEFORE the broadcast (`ensureOnlineAction`) leave a retryable object.
    private let claimLock = NSLock()
    private var broadcastState = BroadcastState.ready

    init(
        txData: Data,
        txHash: Data,
        fee: UInt64,
        address: String,
        amount: UInt64,
        coreTransaction: FinalizedCoreTransaction,
        signer: SwiftDashSDKTransactionSender.SendSigner
    ) {
        self.txData = txData
        self.txHash = txHash
        self.fee = fee
        self.address = address
        self.amount = amount
        self.broadcastAction = {
            // Refused if another wallet or network became active since the build.
            try SwiftDashSDKTransactionSender.broadcast(coreTransaction, signedBy: signer)
        }
        self.ensureOnlineAction = {
            try WalletSendService.ensureOnline()
        }
        self.checkSendableAction = {
            try WalletSendService.ensureOnline()
            try SwiftDashSDKTransactionSender.ensureSignerActive(signer)
        }
        super.init()
    }

    /// Test seam for the broadcast state machine. The production initializer
    /// above remains the only path that holds a real `FinalizedCoreTransaction`.
    init(
        txData: Data,
        txHash: Data,
        fee: UInt64,
        address: String,
        amount: UInt64,
        ensureOnlineAction: @escaping () throws -> Void = {},
        checkSendableAction: @escaping () throws -> Void = {},
        broadcastAction: @escaping () throws -> CoreTransactionBroadcastOutcome
    ) {
        self.txData = txData
        self.txHash = txHash
        self.fee = fee
        self.address = address
        self.amount = amount
        self.ensureOnlineAction = ensureOnlineAction
        self.checkSendableAction = checkSendableAction
        self.broadcastAction = broadcastAction
        super.init()
    }

    /// The checks that need no PIN and can already refuse this send: the connection, and the
    /// wallet and network it was signed with. Run before the prompt, so a send that cannot go out
    /// neither asks nor uses up the biometric allowance; `broadcast()` runs them again.
    @objc(checkSendableAndReturnError:)
    func checkSendable() throws {
        try SendInFlight.refuseIfActive()
        try checkSendableAction()
    }

    @objc(broadcastAndReturnError:)
    func broadcast() throws {
        claimLock.lock()
        switch broadcastState {
        case .ready:
            broadcastState = .broadcasting
            claimLock.unlock()
        case .unknown(let error):
            claimLock.unlock()
            throw error
        case .broadcasting, .accepted:
            claimLock.unlock()
            throw WalletSendService.makeError(
                code: .alreadyBroadcast,
                description: String(
                    localized: "Transaction was already broadcast or is being broadcast",
                    comment: "Send refused because the transaction already went out")
            )
        }

        let outcome: CoreTransactionBroadcastOutcome
        do {
            try SendInFlight.begin()
            defer { SendInFlight.end() }
            // Catches airplane mode toggled on the confirm sheet after the tx
            // was prepared. Claiming the state first ensures a stored unknown
            // result is returned without consulting changing network state.
            try ensureOnlineAction()
            outcome = try broadcastAction()
        } catch {
            claimLock.lock()
            broadcastState = .ready
            claimLock.unlock()
            throw error
        }

        switch outcome {
        case .accepted:
            claimLock.lock()
            broadcastState = .accepted
            claimLock.unlock()

            // `txHash` is display order (see `buildAndSign`); the registry keys
            // by wire order to match `Transaction.txHashData`.
            WalletSendService.shared.recentSends.record(
                txidWire: Data(txHash.reversed()), address: address, amount: amount, fee: fee)

        case .rejected(_, let reason, _):
            // Nothing reached the network, so the money is provably still
            // here — say that, because "wasn't sent" alone reads as a loss.
            let error = WalletSendService.makeError(
                code: .broadcastRejected,
                description: WalletSendService.BroadcastOutcomeCopy.rejected,
                diagnostic: reason
            )
            claimLock.lock()
            broadcastState = .ready
            claimLock.unlock()
            throw error

        case .unknown(_, let reason, _):
            // The old copy told the user to "wait for wallet synchronization"
            // without saying that the wallet is the thing doing the waiting —
            // and it appended the SDK's internal reason, so the dialog ended
            // in "SPV broadcast saw no acceptance signal before dash-spv's
            // acceptance timeout". Neither was actionable, and neither was
            // localized, so a customer on a non-English device got a wall of
            // English (support ticket 32189).
            //
            // What the copy promises is what the shipped SDK does: dash-spv
            // keeps retrying while the wallet is open. It deliberately does
            // NOT promise that retries survive closing the app —
            // launch-time re-registration is dashpay/platform#4659 and is
            // not in the SDK this builds against. See
            // `BroadcastOutcomeCopy.unknown` for when that qualifier can go.
            let error = WalletSendService.makeError(
                code: .broadcastUnknown,
                description: WalletSendService.BroadcastOutcomeCopy.unknown,
                diagnostic: reason
            )
            claimLock.lock()
            broadcastState = .unknown(error)
            claimLock.unlock()
            throw error
        }
    }
}

/// In-memory record of just-broadcast sends, keyed by wire-order txid.
/// Written at every broadcast-success point (standard, selected-input, BIP70
/// and DashPay contact sends); read by the send-success screen (`TxDetailModel`) as the
/// fallback while the Rust persister hasn't written the `PersistentTransaction`
/// row yet. Display-only data — never persisted, never fed back into the SDK.
final class RecentSendsRegistry {
    struct Entry {
        let address: String?
        let amount: UInt64
        let fee: UInt64
        /// Broadcast time — the honest "date" for a success screen shown
        /// before the row exists.
        let date: Date
        /// The DashPay contact a contact payment went to, for the success
        /// screen's contact row until the payment projection lists it.
        let contactPayment: DashPayPaymentTxLookup.PaymentInfo?
    }

    private let lock = NSLock()
    private var entries: [Data: Entry] = [:]
    private var insertionOrder: [Data] = []
    /// Oldest-entry eviction bound; a session can't stack more success
    /// screens than this, and rows supersede entries within seconds anyway.
    private let capacity = 16

    /// - Parameter txidWire: wire-order txid (`Transaction.txHashData` byte
    ///   order). Broadcast callers hold display-order hashes — reverse first.
    func record(
        txidWire: Data,
        address: String?,
        amount: UInt64,
        fee: UInt64,
        contactPayment: DashPayPaymentTxLookup.PaymentInfo? = nil
    ) {
        lock.lock()
        defer { lock.unlock() }
        if entries[txidWire] == nil {
            insertionOrder.append(txidWire)
            if insertionOrder.count > capacity {
                entries.removeValue(forKey: insertionOrder.removeFirst())
            }
        }
        entries[txidWire] = Entry(
            address: address, amount: amount, fee: fee, date: Date(), contactPayment: contactPayment)
    }

    func entry(forTxidWire txid: Data) -> Entry? {
        lock.lock()
        defer { lock.unlock() }
        return entries[txid]
    }
}

/// The contact a payment is for, together with the wallet, DashPay identity
/// and network it was opened from. Captured when the contact is chosen and
/// checked again around every await of a Platform- or Shielded-funded contact
/// payment: a wallet or identity switch while the flow is open must void the
/// payment, not fund it from whichever wallet is active by then.
///
/// Plain data, declared in every target because the shared withdrawal
/// coordinator takes it as a parameter; only the DashPay target creates one.
struct ContactPaymentRecipient: Equatable {
    let identityId: Data
    let displayName: String
    let walletId: Data
    let ownerIdentityId: Data
    let network: WalletEnvironment.NetworkKind
    /// The chain within `network` (`Network.persistenceScope`): named devnets
    /// share one kind.
    let chain: String
    /// The contact's DPNS username, when known.
    let username: String?

    init(
        identityId: Data,
        displayName: String,
        walletId: Data,
        ownerIdentityId: Data,
        network: WalletEnvironment.NetworkKind,
        chain: String? = nil,
        username: String? = nil
    ) {
        self.identityId = identityId
        self.displayName = displayName
        self.username = username
        self.walletId = walletId
        self.ownerIdentityId = ownerIdentityId
        self.network = network
        self.chain = chain ?? DashPayWithdrawalStore.Scope.kindChain(network.rawValue)
    }

    /// What tells this contact from another with the same display name on a
    /// confirmation: the username, or the identity's first bytes without one.
    var distinguishingDetail: String? {
        if let username, !username.isEmpty {
            return username == displayName ? nil : username
        }
        return "ID " + identityId.prefix(6).map { String(format: "%02x", $0) }.joined() + "…"
    }
}

#if DASHPAY
extension ContactPaymentRecipient {
    /// The context for paying `contact` from the wallet and identity active
    /// right now; nil when either is not ready.
    @MainActor
    static func current(for contact: ContactItem) -> ContactPaymentRecipient? {
        current(contactIdentityId: contact.contactIdentityId, displayName: contact.displayTitle, username: contact.username)
    }

    @MainActor
    static func current(
        contactIdentityId: Data,
        displayName: String,
        username: String? = nil
    ) -> ContactPaymentRecipient? {
        guard let walletId = SwiftDashSDKHost.shared.wallet?.walletId,
              let ownerIdentityId = DWCurrentUserIdentityInfo.shared.identityId else {
            return nil
        }
        return ContactPaymentRecipient(
            identityId: contactIdentityId,
            displayName: displayName,
            walletId: walletId,
            ownerIdentityId: ownerIdentityId,
            network: WalletEnvironment.networkKind,
            chain: WalletEnvironment.network?.persistenceScope,
            username: username)
    }
}

/// Contacts whose last payment came back with an unknown broadcast outcome.
///
/// The transaction may already be on the network with only the response lost,
/// so a second payment to the same contact could be a duplicate that no later
/// correction undoes. Held for the life of the process rather than a screen: a
/// flag on the amount step was cleared by backing out and reopening the same
/// contact. Never persisted — by the next launch a sync has had the chance to
/// show whether the first payment landed. Kept per sending wallet, identity
/// and chain, as the journal is: another wallet paying the same contact has
/// no payment in doubt.
final class UnknownContactPaymentOutcomes {
    private struct Key: Hashable {
        let scope: DashPayWithdrawalStore.Scope
        let contactIdentityId: Data
    }

    private let lock = NSLock()
    private var keys: Set<Key> = []

    func record(scope: DashPayWithdrawalStore.Scope, contactIdentityId: Data) {
        lock.lock()
        defer { lock.unlock() }
        keys.insert(Key(scope: scope, contactIdentityId: contactIdentityId))
    }

    func contains(scope: DashPayWithdrawalStore.Scope, contactIdentityId: Data) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return keys.contains(Key(scope: scope, contactIdentityId: contactIdentityId))
    }

    /// A removed wallet's outcomes go with its journal: a re-import of the
    /// same phrase is a fresh wallet.
    func removeAll(walletIds: Set<Data>) {
        lock.lock()
        defer { lock.unlock() }
        keys = keys.filter { !walletIds.contains($0.scope.walletId) }
    }

    func removeAll() {
        lock.lock()
        defer { lock.unlock() }
        keys.removeAll()
    }
}

/// Contacts a payment is under way to, from just before its first lock check
/// — before the PIN — until it has finished, whichever balance pays. Two
/// payment surfaces could each pass the lock check while neither had written
/// anything yet; every write that takes the lock happens while the claim is
/// held, so a check made under it stays true.
final class ContactPaymentClaims {
    private let lock = NSLock()
    private var contactIdentityIds: Set<Data> = []
    private var isSuspended = false

    /// Wallet removal and the wipe run with claims suspended: a payment
    /// suspended in the SDK would otherwise outlive its wallet and journal,
    /// and the record of its outcome with them. False, suspending nothing,
    /// while a payment holds a claim.
    func suspendForWalletDeletion() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard contactIdentityIds.isEmpty, !isSuspended else { return false }
        isSuspended = true
        return true
    }

    func resumeAfterWalletDeletion() {
        lock.lock()
        defer { lock.unlock() }
        isSuspended = false
    }

    func isClaimed(contactIdentityId: Data) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return contactIdentityIds.contains(contactIdentityId)
    }

    /// False when a payment to the contact already holds the claim.
    func claim(contactIdentityId: Data) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !isSuspended else { return false }
        return contactIdentityIds.insert(contactIdentityId).inserted
    }

    func release(contactIdentityId: Data) {
        lock.lock()
        defer { lock.unlock() }
        contactIdentityIds.remove(contactIdentityId)
    }
}

/// One payment's claim on its contact, taken by the caller and released
/// exactly once: by `release()`, or when the hold is deallocated. A later
/// payment's claim on the same contact is never released by it.
final class ContactPaymentClaimHold {
    let contactIdentityId: Data
    private let lock = NSLock()
    private var claims: ContactPaymentClaims?

    init(contactIdentityId: Data, claims: ContactPaymentClaims) {
        self.contactIdentityId = contactIdentityId
        self.claims = claims
    }

    func release() {
        lock.lock()
        let claims = self.claims
        self.claims = nil
        lock.unlock()
        claims?.release(contactIdentityId: contactIdentityId)
    }

    deinit { release() }
}
#endif

@objc(DWWalletSendService)
final class WalletSendService: NSObject {
    @objc(sharedService) static let shared = WalletSendService()

    fileprivate static let logger = AppLogger(category: "swift-sdk-migration.wallet-send-service")

    /// `userInfo` key carrying the SDK's own explanation of a broadcast
    /// outcome.
    ///
    /// Deliberately not `NSLocalizedDescriptionKey`: it is engineer-facing
    /// text and must never reach a dialog. Internal rather than file-private
    /// because the point of keeping it is that logging, error inspection and
    /// tests in other files can read it back.
    static let diagnosticKey = "org.dashfoundation.dash.send.diagnostic"

    /// What the user is told when a send's broadcast outcome is unknown
    /// (`BroadcastOutcomeCopy.unknown`): the description of the error `send` throws for
    /// it, for a caller that shows it without that error in hand.
    static var unknownBroadcastOutcomeNotice: String { BroadcastOutcomeCopy.unknown }

    static func contactPaymentUnavailableError() -> NSError {
        makeError(
            code: .dashPayPaymentUnavailable,
            description: String(
                localized: "Wallet or DashPay identity is not ready",
                comment: "Send to contact: wallet or identity not available"))
    }

    /// See `RecentSendsRegistry` — the send-success screen's fallback source.
    let recentSends = RecentSendsRegistry()
    #if DASHPAY
    let unknownContactPaymentOutcomes = UnknownContactPaymentOutcomes()
    let contactPaymentClaims = ContactPaymentClaims()
    #endif

    private let sendAuthorizer = SendAuthorizer()

    private override init() {
        super.init()
    }

    /// A normal foreground catch-up must not delay a payment. Only the first
    /// historical sync after restoring a wallet blocks new Core spends.
    /// `isResyncingWallet` is the gate as the current network sees it
    /// (`DWGlobalOptions.isResyncingCurrentNetworkWallet`).
    static func isBlockedByInitialRestoreSync(
        isResyncingWallet: Bool,
        isChainSynced: Bool
    ) -> Bool {
        isResyncingWallet && !isChainSynced
    }

    /// `isBlockedByInitialRestoreSync` for the current network's wallet, read now.
    static var isCoreSpendBlockedByInitialRestoreSync: Bool {
        isBlockedByInitialRestoreSync(
            isResyncingWallet: DWGlobalOptions.sharedInstance().isResyncingCurrentNetworkWallet,
            isChainSynced: SyncingActivityMonitor.shared.state == .syncDone)
    }

    /// `isCoreSpendBlockedByInitialRestoreSync` now, then again on the main queue after every sync state change, also
    /// when unchanged: a subscriber that set the gate from a refused send in between still hears it lift.
    static var coreSpendBlockedByInitialRestoreSync: AnyPublisher<Bool, Never> {
        NotificationCenter.default.publisher(for: SyncingActivityMonitor.syncStateChangedNotificationName)
            .receive(on: DispatchQueue.main)
            .map { _ in () }
            .prepend(())
            .map { _ in isCoreSpendBlockedByInitialRestoreSync }
            .eraseToAnyPublisher()
    }

    /// Boundary backstop for programmatic callers. This runs before
    /// authentication and before inputs are selected or reserved.
    private static func ensureInitialRestoreSyncCompleted(
        description: String = String(
            localized: "Your restored wallet is completing its initial sync. Sending from your Core balance will be available once it finishes.",
            comment: "Core send blocked during a restored wallet's initial sync")
    ) throws {
        guard !isCoreSpendBlockedByInitialRestoreSync else {
            throw Self.makeError(code: .initialRestoreSync, description: description)
        }
    }

    /// The SDK reserves a contact's next address by the payments this wallet
    /// has seen, so until a restored wallet's first sync has found them all it
    /// could reuse an address already paid, linking the two payments.
    static let contactPaymentRestoreSyncMessage = String(
        localized: "Your restored wallet is completing its initial sync. Paying contacts will be available once it finishes.",
        comment: "Send › paying a DashPay contact: error while a restored wallet is still finishing its first sync.")

    static func ensureContactAddressesSynced() throws {
        try ensureInitialRestoreSyncCompleted(description: contactPaymentRestoreSyncMessage)
    }

    /// Blocks a send when the device is offline. The SDK's broadcast accepts a
    /// tx offline (queuing it to send on reconnect) without throwing, so a send
    /// confirmed after airplane mode was enabled would silently "succeed" with
    /// no feedback — and a user who assumes it failed could retry into a
    /// double-spend. Fail loudly instead. Only blocks when the reachability
    /// monitor is live and reports offline; if monitoring hasn't started, falls
    /// through (fail-open) rather than block a send on an unknown signal.
    static func ensureOnline() throws {
        if NetworkReachability.shared.isMonitoring, !NetworkReachability.shared.isReachable {
            throw Self.makeError(
                code: .offline,
                description: String(
                    localized: "No internet connection. Reconnect to the network and try again.",
                    comment: "Send blocked while the device is offline"))
        }
    }

    /// Builds and signs a standard send for the confirmation, without a PIN prompt: the
    /// confirmation's Send asks for it, for the whole debit, before the broadcast.
    func prepareStandardSendForConfirmation(address: String, amount: UInt64) async throws -> PreparedStandardSend {
        Self.logger.info("💸 TXSEND :: preparing standard send")
        try Self.ensureInitialRestoreSyncCompleted()
        let prepared = try buildPreparedStandardSend(address: address, amount: amount)
        Self.logger.info("💸 TXSEND :: standard send prepared")
        return prepared
    }

    /// - Returns: the wire-order txid of the broadcast transaction
    ///   (`Transaction.txHashData` convention).
    func send(
        address: String,
        amount: UInt64,
        sessionAuthSufficient: Bool = false
    ) async throws -> Data {
        do {
            return try await sendCarryingUnknownOutcome(
                address: address, amount: amount, sessionAuthSufficient: sessionAuthSufficient)
        } catch let unknown as BroadcastOutcomeUnknown {
            throw unknown.underlying
        }
    }

    /// A broadcast whose outcome is unknown, with the txid of the transaction it is about.
    struct BroadcastOutcomeUnknown: Error {
        /// Wire-order txid (`Transaction.txHashData` convention) of the transaction that
        /// was handed to the network.
        let txidWire: Data
        /// The error `send` throws for this outcome (`isBroadcastUnknownError`).
        let underlying: NSError
    }

    /// `send`, for a caller that records the payment against its txid: an unknown broadcast
    /// outcome is thrown as `BroadcastOutcomeUnknown`, which carries the txid. Every other
    /// failure is thrown as `send` throws it.
    ///
    /// - Returns: the wire-order txid of the broadcast transaction
    ///   (`Transaction.txHashData` convention).
    func sendCarryingUnknownOutcome(
        address: String,
        amount: UInt64,
        sessionAuthSufficient: Bool = false
    ) async throws -> Data {
        try Self.ensureInitialRestoreSyncCompleted()
        try Self.ensureOnline()
        let preparedSend = try await prepareStandardSendForConfirmation(address: address, amount: amount)
        try preparedSend.checkSendable()
        try await sendAuthorizer.authorizeSend(
            spendAmount: preparedSend.debit, sessionAuthSufficient: sessionAuthSufficient)
        return try Self.broadcastCarryingUnknownOutcome(preparedSend)
    }

    /// Broadcasts `prepared` and returns its wire-order txid. An unknown outcome is thrown as
    /// `BroadcastOutcomeUnknown`; every other failure as `PreparedStandardSend.broadcast`
    /// throws it.
    static func broadcastCarryingUnknownOutcome(_ prepared: PreparedStandardSend) throws -> Data {
        do {
            try prepared.broadcast()
        } catch let error as NSError where isBroadcastUnknownError(error) {
            throw BroadcastOutcomeUnknown(txidWire: prepared.txidWire, underlying: error)
        }
        return prepared.txidWire
    }

    /// - Returns: the wire-order txid of the broadcast transaction
    ///   (`Transaction.txHashData` convention).
    ///
    /// Builds first, then asks for the PIN for the whole debit, then broadcasts, as `send`
    /// does. A refused prompt drops the build, which releases its inputs.
    func sendSwapDeposit(vaultAddress: String, amount: UInt64, memo: String) async throws -> Data {
        try Self.ensureInitialRestoreSyncCompleted()
        try Self.ensureOnline()

        let preparedSend: PreparedStandardSend
        do {
            preparedSend = try buildPreparedSwapDeposit(
                vaultAddress: vaultAddress,
                amount: amount,
                memo: memo
            )
        } catch SwiftDashSDKTransactionSender.SendError.invalidSwapMemo(let reason) {
            throw Self.makeError(code: .invalidSwapMemo, description: reason)
        }
        try preparedSend.checkSendable()
        try await sendAuthorizer.authorizeSend(spendAmount: preparedSend.debit)
        try preparedSend.broadcast()
        return preparedSend.txidWire
    }

    /// Move the CoinJoin coins `quote` priced into the user's own BIP44
    /// spendable balance; coins too small to pay their way stay in the
    /// CoinJoin account (`planCoinJoinMove`). The shared flow behind both post-migration sweep
    /// surfaces (the Home popup and the Settings row): authorize
    /// (PIN/biometric, reusing `sendAuthorizer`) → resolve the user's own
    /// receive address → sweep via `SwiftDashSDKTransactionSender` → force a
    /// CoinJoin-balance re-tally so both surfaces self-clear without waiting
    /// for the next SPV balance event.
    ///
    /// A heavy mixer's account is swept across several independent chunk
    /// transactions, so the sweep can end up partly done. In that case the
    /// accepted chunks are recorded and the balance re-tallied exactly as on a
    /// full sweep, and only then does this throw the error
    /// `coinJoinSweepFailure` picks (`.coinJoinSweepPartial` or
    /// `.broadcastUnknown`) — the caller must not show "moved" over coins that
    /// are still in the account or not yet confirmed.
    ///
    /// - Returns: the value of the coins moved (duffs), for the success
    ///   message; the on-chain amount delivered is this minus the network fee.
    /// - Parameter quote: the coins, fee and payout the user confirmed. The
    ///   move refuses to run unless its wallet is still the active one, and
    ///   spends exactly its coins (`SendError.coinJoinMoveQuoteStale` if any
    ///   of them changed).
    @discardableResult
    func sweepCoinJoin(quote: SwiftDashSDKTransactionSender.CoinJoinMoveQuote) async throws -> UInt64 {
        let pinned = quote.binding
        let amount = quote.feeDuffs + quote.receivedDuffs
        try await MainActor.run {
            guard SwiftDashSDKTransactionSender.CoinJoinWalletBinding.current() == pinned else {
                throw SwiftDashSDKTransactionSender.SendError.walletNotReady("the active wallet changed")
            }
        }
        guard quote.canMove, amount > 0 else {
            throw Self.makeError(
                code: .coinJoinSweepUnavailable,
                description: String(localized: "No CoinJoin balance to move", comment: "Send error: CoinJoin move funds"),
                diagnostic: "no CoinJoin balance"
            )
        }

        Self.logger.info("💸 TXSEND :: preparing CoinJoin sweep — balance \(amount, privacy: .private) duffs (\(Double(amount) / 1e8, privacy: .private) DASH)")
        try await sendAuthorizer.authorizeSend(spendAmount: amount)

        guard let resolved = SwiftDashSDKReceiveAddressReader.receiveDestination() else {
            throw Self.makeError(
                code: .coinJoinSweepUnavailable,
                description: String(localized: "Could not resolve a destination address for the CoinJoin sweep", comment: "Send error: CoinJoin move funds"),
                diagnostic: "no destination address"
            )
        }
        // The address must be the pinned wallet's own; the sweep itself
        // re-checks that wallet is still the active one.
        if resolved.walletId != pinned.walletId {
            throw SwiftDashSDKTransactionSender.SendError.walletNotReady("the active wallet changed")
        }
        let destination = resolved.address

        Self.logger.info("💸 TXSEND :: CoinJoin sweep destination resolved \(destination)")
        let outcome: SwiftDashSDKTransactionSender.CoinJoinSweepOutcome
        do {
            outcome = try SwiftDashSDKTransactionSender.sweepCoinJoin(to: destination, quote: quote)
        } catch let error as SwiftDashSDKTransactionSender.CoinJoinSweepUnknownError {
            // These may still land: tag them like accepted ones.
            Self.recordSweepTxids(error.unknownTxids)
            // The wallet applied them locally; re-tally so the balance shows it.
            await MainActor.run { SwiftDashSDKWalletState.shared.refreshCoinJoinBalance() }
            let counts = "\(error.failedChunkCount) failed (\(error.unknownTxids.count) unknown)"
            Self.logger.error("💸 TXSEND :: CoinJoin sweep incomplete — nothing accepted, \(counts, privacy: .public)")
            throw Self.coinJoinSweepFailure(
                acceptedCount: 0, failedChunkCount: error.failedChunkCount,
                unknownChunkCount: error.unknownTxids.count,
                reason: Self.sweepChunkFailureReason(error.otherFailure ?? error.underlying)) ?? error
        }
        let txids = outcome.txids
        guard !txids.isEmpty else {
            // A reported-success sweep that produced no transaction is treated
            // as a failure, so the caller surfaces an error (the sweep alert)
            // rather than silently "succeeding" with the balance unchanged.
            Self.logger.error("💸 TXSEND :: CoinJoin sweep returned no transactions for \(amount, privacy: .private) duffs — treating as failure")
            throw Self.makeError(
                code: .coinJoinSweepUnavailable,
                description: String(localized: "CoinJoin sweep produced no transactions", comment: "Send error: CoinJoin move funds"),
                diagnostic: "no transactions produced"
            )
        }
        // Tag every sweep tx's txid so the home screen groups them into the
        // single "CoinJoin Withdrawals" cell. A large UTXO set is swept across
        // multiple transactions (chunks); the sender returns wire-order txids
        // (matching PersistentTransaction.txid / Transaction.txHashData), so
        // record each directly — the unknown-outcome chunks too, which may
        // still land.
        Self.recordSweepTxids(txids + outcome.unknownTxids)

        await MainActor.run {
            SwiftDashSDKWalletState.shared.refreshCoinJoinBalance()
            let post = SwiftDashSDKWalletState.shared.coinJoinBalanceDuffs
        Self.logger.info("💸 TXSEND :: post-sweep CoinJoin balance \(post, privacy: .private) duffs (was \(amount, privacy: .private))")
            // The per-network recovery flag is owned solely by the recovery scan-
            // completion path (SwiftDashSDKSPVCoordinator.maybeCompleteCoinJoinRecovery,
            // which marks recovered once the one-time wide scan reaches .synced). A
            // sweep may be partial across chunks and does NOT imply the wide scan
            // completed, so it must not mark recovered here — doing so would suppress
            // a legitimate re-widen after an interrupted scan.
        }

        // Everything above ran for the accepted chunks — the txids are in the
        // withdrawal store and the balance is re-tallied — so it is safe to fail
        // here. Reported as a failure because a success screen would say every
        // coin moved: a rejected chunk's coins are still in the account, and an
        // unknown chunk's are not confirmed yet.
        if let failure = Self.coinJoinSweepFailure(
            acceptedCount: txids.count, failedChunkCount: outcome.failedChunkCount,
            unknownChunkCount: outcome.unknownTxids.count,
            reason: outcome.firstFailure.map(Self.sweepChunkFailureReason)) {
            let diagnostic = failure.userInfo[Self.diagnosticKey] as? String ?? "-"
            Self.logger.error("💸 TXSEND :: CoinJoin sweep incomplete (code \(failure.code, privacy: .public)) — \(diagnostic, privacy: .public)")
            throw failure
        }
        return amount
    }

#if DASHPAY
    /// A DashPay contact payment that is signed and not broadcast: its inputs
    /// are reserved and the contact's next DIP-15 address is claimed, Rust-side,
    /// until `broadcastContactPayment` or `abandonContactPayment` takes it.
    /// Releasing it without either abandons it too. It holds the contact's
    /// claim from before the PIN until then, so no other payment to the
    /// contact runs while it waits for confirmation.
    final class PreparedContactPayment {
        let contactIdentityId: Data
        let amount: UInt64
        /// The exact network fee of the signed transaction.
        let fee: UInt64
        /// Amount plus fee: what leaves the wallet.
        let total: UInt64
        fileprivate let wallet: ManagedPlatformWallet
        /// The DashPay identity that signed it.
        fileprivate let senderIdentityId: Data
        /// The network selected when it was signed.
        fileprivate let network: WalletEnvironment.NetworkKind
        /// The contact with the wallet, identity and network it was chosen
        /// from; the broadcast is bound to it as the signing was.
        fileprivate let recipient: ContactPaymentRecipient
        fileprivate let payment: PreparedDashPayPayment
        fileprivate let claim: ContactPaymentClaimHold

        fileprivate init(
            contactIdentityId: Data,
            wallet: ManagedPlatformWallet,
            senderIdentityId: Data,
            network: WalletEnvironment.NetworkKind,
            recipient: ContactPaymentRecipient,
            payment: PreparedDashPayPayment,
            claim: ContactPaymentClaimHold
        ) {
            self.contactIdentityId = contactIdentityId
            self.recipient = recipient
            self.amount = payment.amountDuffs
            self.fee = payment.feeDuffs
            self.total = payment.totalDuffs
            self.wallet = wallet
            self.senderIdentityId = senderIdentityId
            self.network = network
            self.payment = payment
            self.claim = claim
        }
    }

    /// DashPay pay-to-contact, first half: the SDK signs the payment without
    /// broadcasting it and without a PIN prompt (`broadcastContactPayment`
    /// asks for it) — the contact's DIP-15 address is derived
    /// Rust-side and never crosses the FFI. The returned payment carries the
    /// exact fee for the confirmation; nothing has left the wallet yet.
    func prepareContactPayment(
        contactIdentityId: Data,
        amount: UInt64,
        memo: String? = nil,
        recipient: ContactPaymentRecipient
    ) async throws -> PreparedContactPayment {
        Self.logger.info("💸 TXSEND :: pay-to-contact preparing — \(amount, privacy: .private) duffs")
        try SwiftDashSDKTransactionSender.refuseOutputsBelowMinimum([amount])
        // The wallet, identity and network the contact was chosen from are
        // bound to the payment: the journal of unresolved withdrawals is
        // checked for them, and they are validated again before and after the
        // PIN, which `broadcastContactPayment` asks for.
        try await MainActor.run {
            guard recipient.identityId == contactIdentityId else { throw Self.contactPaymentUnavailableError() }
            try Self.validateContactRecipient(recipient)
        }
        // Claimed before the lock is checked; the prepared payment takes the
        // claim over and holds it until it is broadcast or abandoned.
        try claimContactPayment(contactIdentityId)
        let claim = ContactPaymentClaimHold(contactIdentityId: contactIdentityId, claims: contactPaymentClaims)
        try rejectIfContactPaymentOutcomeUnknown(contactIdentityId, recipient: recipient)
        try Self.ensureInitialRestoreSyncCompleted()
        try Self.ensureOnline()

        // The journal was checked for the context captured above: sign with
        // that same wallet and identity, or not at all. Validation compares
        // the network, the active wallet id and the host's wallet, so a
        // wallet mid-switch is refused here rather than at Send.
        let context: (wallet: ManagedPlatformWallet, ourId: Data, network: WalletEnvironment.NetworkKind)? =
            try await MainActor.run {
                try Self.validateContactRecipient(recipient)
                guard let wallet = SwiftDashSDKHost.shared.wallet else { return nil }
                return (wallet, recipient.ownerIdentityId, recipient.network)
            }
        guard let context else {
            throw Self.contactPaymentUnavailableError()
        }

        let payment: PreparedDashPayPayment
        do {
            payment = try await context.wallet.prepareDashPayPayment(
                fromIdentityId: context.ourId,
                toContactIdentityId: contactIdentityId,
                amountDuffs: amount,
                memo: memo)
        } catch {
            throw Self.contactPaymentError(from: error)
        }
        Self.logger.info("💸 TXSEND :: pay-to-contact prepared, fee \(payment.feeDuffs, privacy: .public) duffs")
        return PreparedContactPayment(
            contactIdentityId: contactIdentityId,
            wallet: context.wallet,
            senderIdentityId: context.ourId,
            network: context.network,
            recipient: recipient,
            payment: payment,
            claim: claim)
    }

    /// The caller's own checks on a contact payment refused it after the PIN prompt
    /// (`broadcastContactPayment`'s `stillWanted`): the payment was abandoned, nothing was
    /// sent, and the caller already shows why.
    struct ContactPaymentWithdrawn: Error {}

    /// DashPay pay-to-contact, second half: asks for the PIN, then broadcasts
    /// the payment the user confirmed. A refused prompt abandons the payment.
    ///
    /// - Parameters:
    ///   - contact: the contact as the review showed it, which names the
    ///     payment on the success screen.
    ///   - stillWanted: the caller's own go / no-go checks (the contact is
    ///     still there, its channel works, the wallet is not resyncing), run
    ///     again after the prompt, which can stay up for a while. `false`
    ///     abandons the payment and throws `ContactPaymentWithdrawn`.
    /// - Returns: the 32-byte transaction id, wire order.
    @discardableResult
    func broadcastContactPayment(
        _ prepared: PreparedContactPayment,
        contact: ContactItem?,
        stillWanted: @MainActor () -> Bool = { true }
    ) async throws -> Data {
        let contactIdentityId = prepared.contactIdentityId
        // The claim taken for the signing is held until here, so no other
        // payment to the contact has run meanwhile. While this one waited on
        // the confirmation and the prompt, the device may still have gone
        // offline, or another wallet or DashPay identity may have become
        // active. The cheap refusals run before the prompt too, so a payment
        // that cannot go out does not ask for the PIN or use up the
        // biometric allowance.
        defer { prepared.claim.release() }
        do {
            try SendInFlight.refuseIfActive()
            try rejectIfContactPaymentOutcomeUnknown(contactIdentityId, recipient: prepared.recipient)
            try Self.ensureInitialRestoreSyncCompleted()
            try Self.ensureOnline()
            try await refuseIfSenderChanged(prepared)
            try await MainActor.run { try Self.validateContactRecipient(prepared.recipient) }
            // spendAmount engages the biometric spending limit (C7.4) —
            // without it the gate is non-monetary and Face ID alone would
            // authorize a contact payment of any size.
            try await sendAuthorizer.authorizeSend(spendAmount: prepared.total)
            try rejectIfContactPaymentOutcomeUnknown(contactIdentityId, recipient: prepared.recipient)
            try Self.ensureInitialRestoreSyncCompleted()
            try Self.ensureOnline()
            try await refuseIfSenderChanged(prepared)
            try await MainActor.run { try Self.validateContactRecipient(prepared.recipient) }
            guard await stillWanted() else {
                Self.logger.info("💸 TXSEND :: pay-to-contact withdrawn after the prompt")
                throw ContactPaymentWithdrawn()
            }
        } catch {
            await abandonContactPayment(prepared)
            throw error
        }

        do {
            try SendInFlight.refuseIfActive()
        } catch {
            await abandonContactPayment(prepared)
            throw error
        }
        let (txid, feeDuffs): (Data, UInt64)
        do {
            (txid, feeDuffs) = try await SendInFlight.holding {
                try await prepared.wallet.sendPreparedDashPayPayment(prepared.payment)
            }
        } catch {
            // Another send took the slot after the check above: nothing was sent.
            if SendInFlight.isRefusal(error as NSError) {
                await abandonContactPayment(prepared)
                throw error
            }
            let mapped = Self.contactPaymentError(from: error)
            if Self.isBroadcastUnknownError(mapped as NSError) {
                unknownContactPaymentOutcomes.record(scope: .init(prepared.recipient), contactIdentityId: contactIdentityId)
            }
            throw mapped
        }
        Self.logger.info("💸 TXSEND :: pay-to-contact broadcast, txid \(txid.map { String(format: "%02x", $0) }.joined(), privacy: .public), fee \(feeDuffs, privacy: .public) duffs")
        // Best-effort: a lost record only keeps Platform and Shielded payments
        // to the contact refused for longer.
        try? DashPayWithdrawalStore.shared.recordCorePayment(
            scope: .init(prepared.recipient),
            contactIdentityId: contactIdentityId,
            amountDuffs: prepared.amount)
        // The send-success screen resolves the amount from this registry while
        // the Rust persister hasn't written the transaction row yet — same as
        // every other broadcast-success point. `txid` is already wire order
        // (Rust hands back `to_raw_hash().to_byte_array()`), which is the
        // registry's key convention. No address: the DIP-15 receive address is
        // derived inside Rust and never crosses the FFI boundary.
        recentSends.record(
            txidWire: txid, address: nil, amount: prepared.amount, fee: feeDuffs,
            contactPayment: contact.flatMap {
                $0.contactIdentityId == prepared.contactIdentityId ? Self.sentContactPayment(prepared, to: $0) : nil
            })
        return txid
    }

    /// The contact-payment record the projection writes for a sent payment,
    /// built from the contact as the review showed it.
    private static func sentContactPayment(
        _ prepared: PreparedContactPayment,
        to contact: ContactItem
    ) -> DashPayPaymentTxLookup.PaymentInfo {
        func nonEmpty(_ value: String?) -> String? { value?.isEmpty == false ? value : nil }
        return DashPayPaymentTxLookup.PaymentInfo(
            amountDuffs: prepared.amount,
            isOutgoing: true,
            counterpartyIdentityId: prepared.contactIdentityId,
            counterpartyName: nonEmpty(contact.profileDisplayName),
            counterpartyAlias: nonEmpty(contact.alias),
            counterpartyAvatarURL: nonEmpty(contact.avatarURL),
            counterpartyUsername: nonEmpty(contact.username?.withoutDashSuffix))
    }

    /// Drop a prepared contact payment the user did not send: Rust releases
    /// its inputs and returns the address to the pool. A failure is only
    /// logged — the reservation then lapses on its own.
    func abandonContactPayment(_ prepared: PreparedContactPayment) async {
        defer { prepared.claim.release() }
        do {
            try await prepared.wallet.abandonPreparedDashPayPayment(prepared.payment)
        } catch {
            Self.logger.error("💸 TXSEND :: pay-to-contact abandon failed: \(error)")
        }
    }

    /// A prepared payment is sent only from the wallet and identity that are
    /// still active: the user may have switched while the review was open.
    ///
    /// The selected network and the active wallet id move first on a switch,
    /// while the host still publishes the old wallet until its teardown ends —
    /// so the selected and the running network, the wallet id and the wallet handle are all compared;
    /// a wallet id alone can repeat across networks. The identity is read
    /// fresh rather than from the cached snapshot, and one that cannot be
    /// read refuses too: the user prepares again.
    private func refuseIfSenderChanged(_ prepared: PreparedContactPayment) async throws {
        let mismatch: String? = await MainActor.run {
            let network = WalletEnvironment.networkKind
            guard network == prepared.network, let sdkNetwork = WalletEnvironment.network else {
                return "network changed"
            }
            // The same predicate as every prepared Core send's signer check.
            let host = SwiftDashSDKHost.shared
            if let mismatch = SwiftDashSDKTransactionSender.signerMismatch(
                signerWallet: prepared.wallet, signerWalletId: prepared.wallet.walletId,
                signerNetwork: sdkNetwork, selectedNetwork: sdkNetwork,
                runningNetwork: host.runningNetwork, hostWallet: host.wallet,
                activeWalletId: WalletEnvironment.activeWalletId(for: network)) {
                return mismatch
            }
            guard let identityId = DWCurrentUserIdentityInfo.shared.refreshedSnapshot().identityId else {
                return "identity unreadable"
            }
            guard identityId == prepared.senderIdentityId else { return "identity changed" }
            return nil
        }
        if let mismatch {
            Self.logger.info("💸 TXSEND :: pay-to-contact refused — sender check failed: \(mismatch, privacy: .public)")
            throw Self.makeError(code: .broadcastRejected, description: BroadcastOutcomeCopy.contactPaymentChanged)
        }
    }

    /// How long an unresolved withdrawal to a contact keeps payments to that
    /// contact locked across launches when nothing shows it may still execute.
    /// Nothing reconciles a Platform withdrawal's outcome
    /// (TODO(dashpay-withdrawal-reconcile)), so unlike the session lock this
    /// one cannot wait for a sync to clear it; a day is far longer than a
    /// payout takes to land, and leaves the user time to check. A Shielded one
    /// the SDK still holds Pending stays locked past it
    /// (`shieldedWithdrawalState`).
    private static let unresolvedContactWithdrawalLockWindow: TimeInterval = 24 * 60 * 60

    /// How many of a contact's addresses Platform and Shielded payments may
    /// reserve in a row without paying any of them. The SDK uses an address up
    /// for good when it reserves it, and the contact's wallet looks only 10
    /// addresses past the last one paid (the DIP-15 gap limit), so a payment
    /// after too many unpaid ones is never found. Half the limit leaves room
    /// for the contact's other payers.
    static let maxUnpaidContactReservations = 5

    /// True when `contactIdentityId` must not be paid again yet: a payment to
    /// it this session had an unknown outcome
    /// (`UnknownContactPaymentOutcomes`), or — given the wallet context — a
    /// withdrawal to it is unresolved and not released by the user, which
    /// survives a relaunch.
    func contactPaymentOutcomeIsUnknown(
        contactIdentityId: Data,
        recipient: ContactPaymentRecipient?
    ) -> Bool {
        contactPaymentLockState(contactIdentityId: contactIdentityId, recipient: recipient) != .none
    }

    /// See `DashPayWithdrawalStore.LockState`. An unreadable journal locks.
    func contactPaymentLockState(
        contactIdentityId: Data,
        recipient: ContactPaymentRecipient?
    ) -> DashPayWithdrawalStore.LockState {
        guard let recipient else { return .none }
        if unknownContactPaymentOutcomes.contains(scope: .init(recipient), contactIdentityId: contactIdentityId) {
            return .locked
        }
        do {
            return try DashPayWithdrawalStore.shared.lockState(
                scope: .init(recipient),
                contactIdentityId: contactIdentityId,
                since: Date().addingTimeInterval(-Self.unresolvedContactWithdrawalLockWindow),
                coreHeight: Self.coreTipHeight(chain: recipient.chain),
                shieldedSpendState: Self.shieldedSpendState(for: recipient))
        } catch {
            Self.logger.error("💸 TXSEND :: DashPay withdrawal history unreadable: \(error)")
            // Fail closed: after a relaunch the journal is the only record of
            // an unresolved withdrawal, and a duplicate payment can't be undone.
            return .locked
        }
    }

    /// The user, told an earlier payment to the contact may still arrive,
    /// chose to pay again. False while that payment is still locked; throws,
    /// releasing nothing, unless the captured sender is still the active one.
    @MainActor
    func releaseAgedContactPayments(_ recipient: ContactPaymentRecipient) throws -> Bool {
        try Self.validateContactRecipient(recipient)
        return try DashPayWithdrawalStore.shared.releaseAgedEntries(
            scope: .init(recipient),
            contactIdentityId: recipient.identityId,
            since: Date().addingTimeInterval(-Self.unresolvedContactWithdrawalLockWindow),
            coreHeight: Self.coreTipHeight(chain: recipient.chain),
            shieldedSpendState: Self.shieldedSpendState(for: recipient))
    }

    /// The Core SPV tip of `chain` from the last progress tick, when that tick
    /// found the client caught up with a connected peer
    /// (`liveSyncedTipHeight`): a persisted, earlier or still-catching-up
    /// height says nothing about blocks mined since. nil otherwise, which
    /// keeps a lock held and leaves a new attempt unstamped.
    static func coreTipHeight(chain: String) -> UInt32? {
        let observed = SwiftDashSDKWalletSource.onMain {
            (SwiftDashSDKHost.shared.runningNetwork?.persistenceScope,
             SwiftDashSDKSPVCoordinator.shared.liveSyncedTipHeight)
        }
        guard observed.0 == chain else { return nil }
        return observed.1
    }

    /// The SDK's state for a journaled Shielded withdrawal of the
    /// recipient's wallet. Pending when the activity can't be read: the lock
    /// then holds.
    static func shieldedSpendState(
        for recipient: ContactPaymentRecipient
    ) -> (DashPayWithdrawalStore.Entry) -> DashPayWithdrawalStore.ShieldedSpendState {
        shieldedSpendState(walletId: recipient.walletId, network: recipient.network)
    }

    static func shieldedSpendState(
        walletId: Data,
        network: WalletEnvironment.NetworkKind
    ) -> (DashPayWithdrawalStore.Entry) -> DashPayWithdrawalStore.ShieldedSpendState {
        { entry in
            guard let container = SwiftDashSDKWalletSource.onMain({ SwiftDashSDKHost.shared.modelContainer })
            else { return .pending }
            return shieldedWithdrawalState(to: entry.address, walletId: walletId, network: network, in: container)
        }
    }

    /// What the SDK's activity rows say about the wallet's Shielded withdrawal
    /// to `address` (see `DashPayWithdrawalStore.ShieldedSpendState`). A
    /// Pending row wins over any other for the same address.
    static func shieldedWithdrawalState(
        to address: String,
        walletId: Data,
        network: WalletEnvironment.NetworkKind,
        in container: ModelContainer
    ) -> DashPayWithdrawalStore.ShieldedSpendState {
        guard !address.isEmpty else { return .unrecorded }
        let withdrawal = ShieldedActivityItem.Kind.withdrawal.rawValue
        let descriptor = FetchDescriptor<PersistentShieldedActivity>(
            predicate: #Predicate { $0.walletId == walletId && $0.kindTag == withdrawal })
        guard let rows = try? ModelContext(container).fetch(descriptor) else { return .pending }
        let codecNetwork: PaymentNetwork = network == .mainnet ? .mainnet : .testnet
        let statuses = Set(rows
            .filter { ScriptAddressCodec.address(forScript: $0.counterparty, network: codecNetwork) == address }
            .compactMap { ShieldedActivityItem.Status(rawValue: $0.status) })
        if statuses.contains(.pending) { return .pending }
        if statuses.contains(.confirmed) { return .confirmed }
        if statuses.contains(.failed) { return .failed }
        return .unrecorded
    }

    /// Refused before the payment is built, and again before it is broadcast:
    /// see `contactPaymentOutcomeIsUnknown`.
    private func rejectIfContactPaymentOutcomeUnknown(
        _ contactIdentityId: Data,
        recipient: ContactPaymentRecipient
    ) throws {
        guard contactPaymentOutcomeIsUnknown(contactIdentityId: contactIdentityId, recipient: recipient) else { return }
        throw Self.makeError(
            code: .broadcastUnknown,
            description: String(
                localized: "A previous payment to this contact could not be confirmed. Don't send it again; wait for wallet synchronization.",
                comment: "Send to contact: an earlier payment's broadcast outcome is unknown")
        )
    }

    /// Starts a Platform- or Shielded-funded payment to the contact: claims it
    /// for the whole payment, then checks that the recipient still describes
    /// the active wallet and that the contact is not locked, all before the
    /// user is asked to authorize. Call before anything awaits, and
    /// `endContactPayment` once the payment has finished.
    @MainActor
    func beginContactPayment(
        _ recipient: ContactPaymentRecipient,
        validate: @MainActor (ContactPaymentRecipient) throws -> Void = { try WalletSendService.validateContactRecipient($0) }
    ) throws {
        try claimContactPayment(recipient.identityId)
        do {
            try Self.ensureContactAddressesSynced()
            try validate(recipient)
            try rejectIfContactPaymentOutcomeUnknown(recipient.identityId, recipient: recipient)
            try Self.rejectIfTooManyUnpaidReservations(recipient)
        } catch {
            contactPaymentClaims.release(contactIdentityId: recipient.identityId)
            throw error
        }
    }

    /// Refused before another of the contact's addresses is reserved: see
    /// `maxUnpaidContactReservations`. An unreadable journal refuses too.
    static func rejectIfTooManyUnpaidReservations(
        _ recipient: ContactPaymentRecipient,
        store: DashPayWithdrawalStore = .shared
    ) throws {
        let streak: Int
        do {
            streak = try store.unpaidReservationStreak(
                scope: .init(recipient),
                contactIdentityId: recipient.identityId,
                shieldedSpendState: shieldedSpendState(for: recipient))
        } catch {
            logger.error("💸 TXSEND :: DashPay withdrawal history unreadable: \(error)")
            throw contactPaymentUnavailableError()
        }
        guard streak >= maxUnpaidContactReservations else { return }
        throw makeError(
            code: .dashPayPaymentUnavailable,
            description: String(
                localized: "No more payment addresses can be reserved for this contact from Platform or Shielded. If a recent payment's status is unknown, check that your contact received it before paying again.",
                comment: "Send › paying a DashPay contact: error when every payment address of the contact is held by a payment from the Platform or Shielded balance that may not have arrived. Platform and Shielded are names of two of the wallet's balances."))
    }

    @MainActor
    func endContactPayment(_ recipient: ContactPaymentRecipient) {
        contactPaymentClaims.release(contactIdentityId: recipient.identityId)
    }

    private func claimContactPayment(_ contactIdentityId: Data) throws {
        guard contactPaymentClaims.claim(contactIdentityId: contactIdentityId) else {
            throw Self.makeError(
                code: .dashPayPaymentUnavailable,
                description: String(
                    localized: "A payment to this contact is already in progress.",
                    comment: "Send › paying a DashPay contact: error when a second payment to the same contact starts while the first is still being sent."))
        }
    }

    /// Throws unless `recipient` still describes the active wallet, DashPay
    /// identity and network, and is a contact that can be paid.
    @MainActor
    static func validateContactRecipient(_ recipient: ContactPaymentRecipient) throws {
        try validateContactContext(recipient)
        if let message = contactUnavailableMessage(for: recipient.identityId) {
            throw makeError(code: .dashPayPaymentUnavailable, description: message)
        }
    }

    /// Why the contact cannot be paid now — removed, no longer established,
    /// or its payment channel broken — or nil.
    @MainActor
    static func contactUnavailableMessage(
        for contactIdentityId: Data,
        lookup: @MainActor (Data) -> ContactItem? = { SwiftDashSDKContactsService.shared.contactItem(for: $0) }
    ) -> String? {
        guard let contact = SendViewModel.establishedContact(lookup(contactIdentityId)) else {
            return SendViewModel.contactGoneMessage
        }
        return contact.paymentChannelBroken ? SendViewModel.contactPaymentsUnavailableMessage : nil
    }

    @MainActor
    private static func validateContactContext(_ recipient: ContactPaymentRecipient) throws {
        guard recipient.identityId.count == 32,
              recipient.ownerIdentityId.count == 32,
              recipient.network == WalletEnvironment.networkKind,
              recipient.chain == WalletEnvironment.network?.persistenceScope,
              recipient.walletId == SwiftDashSDKHost.shared.wallet?.walletId,
              recipient.walletId == WalletEnvironment.activeWalletId(for: recipient.network),
              SwiftDashSDKHost.shared.runningNetwork != nil,
              SwiftDashSDKHost.shared.runningNetwork == WalletEnvironment.network,
              recipient.ownerIdentityId == DWCurrentUserIdentityInfo.shared.identityId
        else {
            throw makeError(code: .dashPayPaymentUnavailable, description: contactContextChangedMessage)
        }
    }

    static let contactContextChangedMessage = String(
        localized: "Your wallet or DashPay identity changed. Reopen the payment and try again.",
        comment: "Send › paying a DashPay contact: error when the active wallet or DashPay identity changed while the payment was open.")

    /// The spend gate a Platform- or Shielded-funded contact payment passes
    /// before its address is reserved — the same one `sendToContact` uses, so
    /// the biometric spending limit applies whichever balance pays.
    @MainActor
    func authorizeContactPayment(amountDuffs: UInt64) async throws {
        try await sendAuthorizer.authorizeSend(spendAmount: amountDuffs)
    }

    /// Reserves a fresh DIP-15 address of the contact's for a Platform- or
    /// Shielded-funded payment, which pays it through a withdrawal. The
    /// attempt is journaled via `reserving` before the SDK is asked, so a
    /// reservation is counted even when `journal` can't record its address.
    ///
    /// Call only after the user confirmed the payment and authorized it: the
    /// SDK marks the address used before returning it, and it stays used if
    /// the withdrawal is then cancelled, rejected or never confirmed.
    /// Only within `beginContactPayment`'s claim, so no other
    /// payment to the contact can run between the lock check and the record
    /// that locks it from then on.
    @MainActor
    func reserveContactPaymentAddress<Reservation, Record>(
        for recipient: ContactPaymentRecipient,
        reserving: () throws -> Reservation,
        journal: (Reservation, String) throws -> Record
    ) async throws -> Record {
        guard contactPaymentClaims.isClaimed(contactIdentityId: recipient.identityId) else {
            assertionFailure("contact payment address reserved outside beginContactPayment")
            throw Self.contactPaymentUnavailableError()
        }
        // At the boundary rather than on the screen: one opened before the
        // lock was taken must not be able to start a second payment.
        try rejectIfContactPaymentOutcomeUnknown(recipient.identityId, recipient: recipient)
        try Self.validateContactRecipient(recipient)
        try Self.ensureContactAddressesSynced()
        try Self.ensureOnline()
        try Self.rejectIfTooManyUnpaidReservations(recipient)
        guard let wallet = SwiftDashSDKHost.shared.wallet else {
            throw Self.contactPaymentUnavailableError()
        }
        let reservation = try reserving()
        let address: String
        do {
            address = try await wallet.reserveDashPayPaymentAddress(
                fromIdentityId: recipient.ownerIdentityId,
                toContactIdentityId: recipient.identityId)
        } catch {
            throw Self.contactPaymentError(from: error)
        }
        try Self.validateContactRecipient(recipient)
        return try journal(reservation, address)
    }
#endif

    @objc(prepareStandardSendForConfirmationWithAddress:amount:completion:)
    func prepareStandardSendForConfirmation(
        address: String,
        amount: UInt64,
        completion: @escaping (PreparedStandardSend?, NSError?) -> Void
    ) {
        Task {
            do {
                let preparedSend = try await prepareStandardSendForConfirmation(address: address, amount: amount)
                await MainActor.run {
                    completion(preparedSend, nil)
                }
            } catch {
                await MainActor.run {
                    completion(nil, error as NSError)
                }
            }
        }
    }

    @objc(isAuthenticationCancelledError:)
    static func isAuthenticationCancelledError(_ error: NSError) -> Bool {
        error.domain == errorDomain && error.code == ErrorCode.authenticationCancelled.rawValue
    }

    /// A PIN prompt the user cancelled, in any form a payment reports it.
    static func isUserAuthenticationCancel(_ error: Error) -> Bool {
        if case .some(.authCancelled) = error as? BIP70Error { return true }
        if case .some(.authenticationCancelled) = error as? DashSpendError { return true }
        return isAuthenticationCancelledError(error as NSError)
    }

    /// A failed CoinJoin sweep a screen started: an error, or info when the user cancelled the PIN.
    static func logCoinJoinSweepFailure(_ error: Error, at place: String, to logger: AppLogger) {
        let line: AppLogMessage =
            "\(place, privacy: .public) failed: \(coinJoinSweepLogLine(for: error), privacy: .public)"
        if isUserAuthenticationCancel(error) {
            logger.info(line)
        } else {
            logger.error(line)
        }
    }

    @objc(isBroadcastRejectedError:)
    static func isBroadcastRejectedError(_ error: NSError) -> Bool {
        error.domain == errorDomain && error.code == ErrorCode.broadcastRejected.rawValue
    }

    @objc(isBroadcastUnknownError:)
    static func isBroadcastUnknownError(_ error: NSError) -> Bool {
        error.domain == errorDomain && error.code == ErrorCode.broadcastUnknown.rawValue
    }

    /// A payment refused because an output is below `CoreTxConstants.minOutputAmount`. Its
    /// message names only the minimum, so it can be shown wherever a refusal is shown.
    @objc(isOutputBelowMinimumError:)
    static func isOutputBelowMinimumError(_ error: NSError) -> Bool {
        if case .outputBelowMinimum = (error as Error) as? SwiftDashSDKTransactionSender.SendError { return true }
        return false
    }

    /// The send gate for completion-based callers (DWPaymentProcessor's broadcast paths): the
    /// same PIN / biometric prompt, outcome log and errors as every send of this service. The
    /// completion fires exactly once, on the main actor, with nil when the user authorized, or
    /// the `authenticationCancelled` / `authenticationFailed` error (`isAuthenticationCancelledError`
    /// tells them apart); a silently-non-presenting prompt fails after the watchdog instead of
    /// never calling back. `amount` is what the send debits, so the biometric spending limit
    /// applies: over the remaining allowance the PIN is asked for, and a biometric approval
    /// counts against the allowance.
    @objc(authorizeSpendOfAmount:completion:)
    func authorizeSpend(amount: UInt64, completion: @escaping (NSError?) -> Void) {
        Task { @MainActor in
            do {
                try await sendAuthorizer.authorizeSend(spendAmount: amount)
                completion(nil)
            } catch {
                completion(error as NSError)
            }
        }
    }

    /// Tag sweep txids (wire order) so the home screen groups them into the
    /// single "CoinJoin Withdrawals" cell — the unknown-outcome chunks too,
    /// which may still land.
    private static func recordSweepTxids(_ txids: [Data]) {
        for txid in txids {
            CoinJoinWithdrawalStore.shared.record(txid: txid)
        }
        logger.info("💸 TXSEND :: recorded \(txids.count, privacy: .public) sweep txid(s) in CoinJoinWithdrawalStore")
    }

    /// An error's type and code for the exported log. Not its description:
    /// send and builder errors quote txids, outpoints and addresses, which
    /// lead to the wallet's own addresses.
    static func logSummary(of error: Error) -> String {
        AppLogMessage.errorSummary(error)
    }

    /// A failed sweep for the exported log: `logSummary(of:)` plus what it
    /// says without a txid — the diagnostic `coinJoinSweepFailure` attached,
    /// or a send error's reason. Not this service's own description, which is
    /// UI copy; its code is already in the summary.
    static func coinJoinSweepLogLine(for error: Error) -> String {
        let nsError = error as NSError
        let detail: String?
        if let diagnostic = nsError.userInfo[diagnosticKey] as? String {
            detail = diagnostic
        } else if error is SwiftDashSDKTransactionSender.SendError {
            detail = sweepChunkFailureReason(error)
        } else {
            detail = nil
        }
        return logSummary(of: error) + (detail.map { " (\($0))" } ?? "")
    }

    /// A chunk's broadcast error for the diagnostic: the SDK's reason for a
    /// rejected or unknown outcome, without the txid it also carries, or for
    /// a wallet that is not ready; anything else (a builder error may quote
    /// an outpoint) as `logSummary(of:)`.
    static func sweepChunkFailureReason(_ error: Error) -> String {
        switch error {
        case SwiftDashSDKTransactionSender.SendError.transactionStatusUnknown(_, let reason):
            return "unknown: \(reason)"
        case SwiftDashSDKTransactionSender.SendError.transactionRejected(_, let reason):
            return "rejected: \(reason)"
        case SwiftDashSDKTransactionSender.SendError.walletNotReady(let reason):
            return "wallet not ready: \(reason)"
        default:
            return logSummary(of: error)
        }
    }

    /// The error a sweep with failed chunks surfaces; nil when none failed,
    /// or when none was accepted or unknown (the sender throws that case's
    /// chunk error itself and never gets here).
    ///
    /// - Every failed chunk ended unknown: `.broadcastUnknown`, not offered
    ///   again. The wallet applies a transaction before it waits for peers, so
    ///   those coins already read as spent and a re-run has nothing to sweep.
    /// - Otherwise, when a chunk was accepted or may still land: partial. The
    ///   other failed chunks' coins are still in the CoinJoin account, and a
    ///   re-run sweeps only them. An unknown chunk counts as moved here, as
    ///   the re-tallied balance and the withdrawal history already show it.
    ///
    /// The diagnostic carries the chunk counts and `reason` (one failed
    /// chunk's error).
    static func coinJoinSweepFailure(
        acceptedCount: Int, failedChunkCount: Int, unknownChunkCount: Int, reason: String? = nil
    ) -> NSError? {
        guard failedChunkCount > 0 else { return nil }
        let diagnostic = "CoinJoin sweep: \(acceptedCount) accepted, \(unknownChunkCount) unknown, "
            + "\(failedChunkCount - unknownChunkCount) failed otherwise" + (reason.map { "; \($0)" } ?? "")
        if unknownChunkCount == failedChunkCount {
            return makeError(
                code: .broadcastUnknown,
                description: BroadcastOutcomeCopy.coinJoinSweepUnknown,
                diagnostic: diagnostic)
        }
        guard acceptedCount > 0 || unknownChunkCount > 0 else { return nil }
        return makeError(code: .coinJoinSweepPartial,
                         description: String(localized: "CoinJoin sweep incomplete", comment: "Send error: CoinJoin move funds"),
                         diagnostic: diagnostic)
    }

    /// Whether a failed CoinJoin sweep may be offered again right away: not
    /// when its transactions may all still land.
    static func isCoinJoinSweepRetryable(_ error: Error) -> Bool {
        !isBroadcastUnknownError(error as NSError)
    }

    /// User-facing message for a CoinJoin sweep failure, or nil if the user
    /// simply cancelled authentication (callers stay silent). Centralizes the
    /// cancel predicate + copy so every sweep entry point behaves identically.
    ///
    /// A partial sweep gets its own copy: "try again" is still the right
    /// action, but telling the user nothing moved would contradict the
    /// transactions already in their history. An unknown outcome keeps its
    /// own "don't send it again" copy.
    static func coinJoinSweepUserMessage(for error: Error) -> String? {
        let nsError = error as NSError
        guard !isAuthenticationCancelledError(nsError) else { return nil }
        if isBroadcastUnknownError(nsError) {
            return nsError.localizedDescription
        }
        if case SwiftDashSDKTransactionSender.SendError.coinJoinMoveQuoteStale = error {
            return error.localizedDescription
        }
        if nsError.domain == errorDomain, nsError.code == ErrorCode.coinJoinSweepPartial.rawValue {
            return String(
                localized: "Some of your CoinJoin funds were moved. Please try again to move the rest.",
                comment: "Home › Move CoinJoin funds: error when only part of the mixed funds were moved. CoinJoin = the coin mixing feature.")
        }
        return String(
            localized: "Couldn't move your CoinJoin funds. Please try again.",
                comment: "Home › Move your mixed coins: error message when moving the CoinJoin coins failed. CoinJoin = a coin mixing feature, keep as is.")
    }

    private func buildPreparedStandardSend(address: String, amount: UInt64) throws -> PreparedStandardSend {
        let (tx, txHash, signer) = try SwiftDashSDKTransactionSender.buildAndSign(address: address, amount: amount)

        return PreparedStandardSend(
            txData: try tx.serializedData(),
            txHash: txHash,
            fee: tx.fee,
            address: address,
            amount: amount,
            coreTransaction: tx,
            signer: signer
        )
    }

    private func buildPreparedSwapDeposit(vaultAddress: String, amount: UInt64, memo: String) throws -> PreparedStandardSend {
        let (tx, txHash, signer) = try SwiftDashSDKTransactionSender.buildAndSignSwapDeposit(
            vaultAddress: vaultAddress,
            amountDuffs: amount,
            memo: memo
        )

        return PreparedStandardSend(
            txData: try tx.serializedData(),
            txHash: txHash,
            fee: tx.fee,
            address: vaultAddress,
            amount: amount,
            coreTransaction: tx,
            signer: signer
        )
    }
}

/// The prompt `AuthenticationGate` drives and cancels: the session flag and
/// the presenting entry point. Production is `AuthenticationService.shared`.
@MainActor
protocol SendAuthenticationPrompting: AnyObject {
    var didAuthenticate: Bool { get }
    func authenticate(usingBiometrics: Bool, spendAmount: UInt64?) async -> AuthenticationService.AuthOutcome
}

extension AuthenticationService: SendAuthenticationPrompting {}

/// A timeout cancels this request's PIN/biometric prompt and waits for its
/// dismissal before returning, so callers can safely restore their overlay.
enum AuthenticationGate {
    enum Outcome { case ok, cancelled, failed, timedOut }

    /// `sessionAuthSufficient` restores the legacy `seedWithPrompt` semantic
    /// (`DSWallet.seedPhraseIfAuthenticated`, DSWallet.m:797) for programmatic
    /// protocol sends: an already-authenticated session (`didAuthenticate`,
    /// set by the lock-screen PIN/biometric unlock) passes without presenting
    /// any UI. Interactive gates keep the default `false` and prompt per send.
    @MainActor
    static func authenticate(biometric: Bool,
                             sessionAuthSufficient: Bool = false,
                             spendAmount: UInt64? = nil,
                             timeout: TimeInterval = 120,
                             prompt: any SendAuthenticationPrompting = AuthenticationService.shared) async -> Outcome {
        if sessionAuthSufficient, prompt.didAuthenticate {
            WalletSendService.logger.info("💸 TXSEND :: session-authenticated — skipping auth prompt")
            return .ok
        }
        return await withCheckedContinuation { continuation in
            var didResume = false
            func safeResume(_ outcome: Outcome) {
                guard !didResume else { return }
                didResume = true
                continuation.resume(returning: outcome)
            }

            var didTimeOut = false
            let authentication = Task { @MainActor in
                let outcome = await prompt.authenticate(
                    usingBiometrics: biometric, spendAmount: spendAmount)
                if didTimeOut {
                    safeResume(.timedOut)
                    return
                }
                switch outcome {
                case .authenticated:
                    safeResume(.ok)
                case .cancelled:
                    safeResume(.cancelled)
                case .failed:
                    safeResume(.failed)
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout) {
                guard !didResume else { return }
                didTimeOut = true
                authentication.cancel()
            }
        }
    }
}

final class SendAuthorizer {
    /// `spendAmount` enforces the biometric spending limit (Bug #3): a
    /// send over the remaining allowance skips biometrics and requires the
    /// PIN; a biometric-authorized send decrements the allowance. Nil for
    /// non-monetary gates.
    @MainActor
    func authorizeSend(spendAmount: UInt64? = nil, sessionAuthSufficient: Bool = false) async throws {
        let outcome = await AuthenticationGate.authenticate(
            biometric: DWGlobalOptions.sharedInstance().biometricAuthEnabled,
            sessionAuthSufficient: sessionAuthSufficient,
            spendAmount: spendAmount)

        switch outcome {
        case .ok:
            WalletSendService.logger.info("💸 TXSEND :: user authorized send")
            return
        case .cancelled:
            WalletSendService.logger.info("💸 TXSEND :: user cancelled authentication")
            throw WalletSendService.makeError(
                code: .authenticationCancelled,
                description: String(localized: "Authentication cancelled", comment: "Send: error when the user cancelled the PIN or Face ID check, so the payment was not sent.")
            )
        case .failed, .timedOut:
            WalletSendService.logger.error("💸 TXSEND :: authentication failed (\(outcome == .timedOut ? "timed out" : "failed", privacy: .public))")
            throw WalletSendService.makeError(
                code: .authenticationFailed,
                description: String(localized: "Authentication failed", comment: "Send: error when the PIN or Face ID check failed or timed out, so the payment was not sent.")
            )
        }
    }
}

extension WalletSendService {
    enum ErrorCode: Int {
        case authenticationCancelled = 1
        case authenticationFailed = 2
        case coinJoinSweepUnavailable = 4
        case alreadyBroadcast = 5
        case dashPayPaymentUnavailable = 6
        case initialRestoreSync = 7
        case offline = 8
        case broadcastRejected = 9
        case broadcastUnknown = 10
        case invalidSwapMemo = 11
        case coinJoinSweepPartial = 12
        case sendInFlight = 13
        case walletStopping = 14
    }

    static let errorDomain = "org.dashfoundation.dash.wallet-send-service"
}

extension WalletSendService {
    /// Translate the SDK's contact-payment errors into ones the app acts on.
    ///
    /// A broadcast outcome the SDK could not confirm becomes this service's
    /// `broadcastUnknown`, which `broadcastContactPayment` turns into a per-contact lock
    /// and the amount step into a terminal state — the SDK's own error type
    /// matched neither. A definitive rejection becomes `broadcastRejected`, and
    /// so does a stale prepared payment — its reservation aged out on the
    /// confirmation, or another payment to the contact took its address —
    /// refused before the network, so nothing was sent either.
    ///
    /// A contact's DIP-15 external account is built in the background from the
    /// counterparty's contact request; until it exists the SDK fails the send
    /// with "Invalid identity data: No DashpayExternalAccount found for contact
    /// <id> — call register_external_contact_account first". That reached users
    /// verbatim in an alert: it names an API only the SDK can call, so it reads
    /// as an instruction for something they cannot do.
    ///
    /// Mapped here rather than at the presentation layer so the diagnostic stops
    /// at the boundary that owns the SDK call, and both halves of a contact
    /// payment — prepare and broadcast — get the same treatment. Deliberately narrow —
    /// anything else is returned untouched rather than hidden behind a generic
    /// message.
    static func contactPaymentError(from error: Error) -> Error {
        // The SDK reports the broadcast outcome in its own error type; the rest
        // of the app — the amount step's terminal state included — recognises
        // it only in this service's domain, the same codes a standard send gets.
        switch error as? PlatformWalletError {
        case .transactionBroadcastUnconfirmed(let reason, _):
            return makeError(
                code: .broadcastUnknown,
                description: String(localized: "We couldn't confirm whether the transaction was accepted. Don't send it again; wait for wallet synchronization. \(reason)",
                    comment: "Send: error after sending, when the network did not confirm it accepted the payment. %@ = a technical reason from the wallet, in English.")
            )
        case .transactionBroadcastRejected(let reason, _):
            return makeError(
                code: .broadcastRejected,
                description: String(localized: "The transaction wasn't sent. You can try again. \(reason)",
                    comment: "Send: error when the network refused the payment and nothing was sent. %@ = a technical reason from the wallet engine, in English.")
            )
        case .staleReservationToken:
            // Either the reserved inputs aged out while the user confirmed (a
            // long wait, or a catch-up after the app was in the background),
            // or another payment to this contact took the reviewed address.
            // Refused before the network, everything released: a fresh
            // prepare succeeds.
            return makeError(code: .broadcastRejected, description: BroadcastOutcomeCopy.contactPaymentChanged)
        default:
            break
        }
        // TODO(platform-error-codes): a contact with no external account is
        // a wallet-local failure with no result code of its own, so the
        // account type's name is matched in the text.
        let description = error.localizedDescription
        guard description.contains("DashpayExternalAccount")
            || description.contains("register_external_contact_account")
        else {
            return error
        }
        return makeError(
            code: .dashPayPaymentUnavailable,
            description: String(
                localized: "This contact's payment channel isn't ready yet. It's still being set up in the background — please try again in a few minutes.",
                comment: "Send to a DashPay contact: error when the payment link with this contact is still being set up in the background."))
    }
}

private extension WalletSendService {
    /// The two broadcast outcomes a user can be shown, in one place.
    ///
    /// Every send route ends in one of these, and there is more than one
    /// route, so the strings live here rather than in each route: built
    /// independently, they drift apart, and one route ends up showing
    /// unlocalized English with the SDK's internal reason appended.
    enum BroadcastOutcomeCopy {
        /// Nothing reached the network, so the money is provably still here —
        /// say that, because "wasn't sent" alone reads as a loss.
        static var rejected: String {
            String(
                localized: "The transaction wasn't sent, so nothing left your wallet. You can try again.",
                comment: "Send failed before any bytes reached the network")
        }

        /// A prepared contact payment refused before the network: it went
        /// stale, or the wallet or identity that signed it is no longer the
        /// active one. Everything it reserved is released.
        static var contactPaymentChanged: String {
            String(
                localized: "The payment changed while you were confirming, so it wasn't sent. Nothing left your wallet. Please try again.",
                comment: "Send to contact: the prepared payment went stale before broadcast")
        }

        /// The transaction went out and no acceptance signal came back.
        ///
        /// The retry this promises is the one the shipped SDK actually
        /// performs: dash-spv keeps rebroadcasting a transaction it is
        /// tracking, for as long as the process lives. That is also why the
        /// copy says "while it's open" rather than making an unqualified
        /// promise — closing the app ends the retry today, and telling the
        /// user otherwise would be worse than the old wording, because they
        /// would close it believing the wallet had the situation in hand.
        ///
        /// dashpay/platform#4659 re-registers unconfirmed sends for rebroadcast
        /// at every launch, which makes closing the app harmless. This sentence
        /// stays true either way; it can lose the qualifier once that ships.
        static var unknown: String {
            String(
                localized: "We couldn't confirm the transaction reached the network. Don't send it again — the wallet keeps trying while it's open, and your balance will update as soon as it goes through.",
                comment: "Send dispatched but no network acceptance signal arrived")
        }

        /// `unknown` for a CoinJoin sweep, whose chunks were not all
        /// confirmed. Same "while it's open" qualifier, for the same reason.
        static var coinJoinSweepUnknown: String {
            String(
                localized: "We couldn't confirm all of your CoinJoin funds reached the network. Don't move them again — the wallet keeps trying while it's open, and your balance will update as soon as they go through.",
                comment: "CoinJoin sweep dispatched but no network acceptance signal arrived for some of it")
        }
    }

    static func makeError(
        code: ErrorCode,
        description: String,
        diagnostic: String? = nil
    ) -> NSError {
        var userInfo: [String: Any] = [NSLocalizedDescriptionKey: description]
        if let diagnostic, !diagnostic.isEmpty {
            userInfo[diagnosticKey] = diagnostic
        }
        return NSError(
            domain: errorDomain,
            code: code.rawValue,
            userInfo: userInfo
        )
    }
}

// MARK: - Initial restore sync gate

/// The persisted "first historical sync after a restore" gate: the
/// `DWGlobalOptions.resyncingWallet` flag plus the network scopes whose
/// historical scans armed it. `scopes == nil` means every network (the
/// phrase restore provisions the phrase on all of them); keychain recovery
/// arms one `persistenceScope` at a time. Pure, so the arm, clear and block
/// rules are testable without `NSUserDefaults`; `DWGlobalOptions` maps it
/// onto its two keys.
struct InitialRestoreSyncGate: Equatable {
    var isArmed: Bool
    /// Armed scopes, sorted; `nil` = every network. Ignored while disarmed.
    var scopes: [String]?

    static let disarmed = InitialRestoreSyncGate(isArmed: false, scopes: nil)
    static let everyNetwork = InitialRestoreSyncGate(isArmed: true, scopes: nil)

    /// Arm for `scope`. An every-network arm is never narrowed, and a
    /// second network joins the first instead of replacing it: keychain
    /// recovery runs on every network whose rows are missing, and each of
    /// those scans has to finish before its own network may spend.
    func arming(scope: String) -> InitialRestoreSyncGate {
        if isArmed, scopes == nil { return self }
        var armed = Set(isArmed ? (scopes ?? []) : [])
        armed.insert(scope)
        return InitialRestoreSyncGate(isArmed: true, scopes: armed.sorted())
    }

    /// `.syncDone` on `scope`: lifts an every-network arm, or that one
    /// scope's arm, leaving the other networks' arms in place. An unknown
    /// scope lifts nothing it cannot attribute.
    func clearing(scope: String?) -> InitialRestoreSyncGate {
        guard isArmed, let scopes else { return .disarmed }
        guard let scope else { return self }
        let remaining = scopes.filter { $0 != scope }
        return remaining.isEmpty ? .disarmed : InitialRestoreSyncGate(isArmed: true, scopes: remaining)
    }

    /// Whether the gate blocks Core spends on `scope`. An unknown current
    /// network is treated as blocked: unknown readiness must not spend.
    func blocks(scope: String?) -> Bool {
        guard isArmed else { return false }
        guard let scopes, let scope else { return true }
        return scopes.contains(scope)
    }
}
