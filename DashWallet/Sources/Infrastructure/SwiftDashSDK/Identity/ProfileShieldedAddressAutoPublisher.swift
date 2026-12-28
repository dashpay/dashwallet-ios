//
//  ProfileShieldedAddressAutoPublisher.swift
//  DashWallet
//
//  The automatic publish of the active identity's shielded address on its
//  profile. `ProfileShieldedAutoPublishDecision` is its one
//  pure table: from what holds for the current scope it says whether to skip,
//  wait, read back or publish.
//

import Foundation
import SwiftDashSDK

enum ProfileShieldedAutoPublishDecision {
    struct Inputs: Equatable {
        var scope: IdentityShieldedScope?
        /// The auto-publish mark of `ProfileShieldedAddressPublishRecord` for the scope.
        var isMarked: Bool
        var hasRegisteredUsername: Bool
        /// Identity Shielded has a default address to publish.
        var isReady: Bool
        var isProfileOpen: Bool
        /// A profile write is being written, or an Edit Profile save has passed its gate and not ended.
        var isAnotherWriteInFlight: Bool
        /// Feature 2's «sent, not confirmed» mark stands for the scope.
        var hasUnconfirmedMark: Bool
        var isReading: Bool
        /// The last fresh read failed or answered unsupported less than 60 seconds ago.
        var isRetryNotDue: Bool
        /// This run of the app already used its one attempt for the scope.
        var isAttemptUsed: Bool
        var isReadBackPending: Bool
    }

    enum SkipReason: Equatable {
        case noScope
        /// Devnet and local networks: the automatic publish runs on testnet and mainnet only.
        case networkNotAllowed
        case marked
        case attemptUsed
    }

    enum WaitReason: Equatable {
        case noUsername
        case notReady
        case profileOpen
        case anotherWrite
        case unconfirmedMark
        case reading
        case retryNotDue
    }

    enum Result: Equatable {
        case skip(SkipReason)
        case wait(WaitReason)
        case readBack
        case publish
    }

    /// The table, first match wins.
    static func decide(_ inputs: Inputs) -> Result {
        if let skip = skipBeforeWaiting(inputs) { return .skip(skip) }
        if let wait = waitReason(inputs) { return .wait(wait) }
        if inputs.isAttemptUsed {
            return inputs.isReadBackPending ? .readBack : .skip(.attemptUsed)
        }
        return .publish
    }

    private static func skipBeforeWaiting(_ inputs: Inputs) -> SkipReason? {
        guard let scope = inputs.scope else { return .noScope }
        guard runsOn(scope) else { return .networkNotAllowed }
        return inputs.isMarked ? .marked : nil
    }

    private static func waitReason(_ inputs: Inputs) -> WaitReason? {
        if !inputs.hasRegisteredUsername { return .noUsername }
        if !inputs.isReady { return .notReady }
        if inputs.isProfileOpen { return .profileOpen }
        if inputs.isAnotherWriteInFlight { return .anotherWrite }
        if inputs.hasUnconfirmedMark { return .unconfirmedMark }
        if inputs.isReading { return .reading }
        if inputs.isRetryNotDue { return .retryNotDue }
        return nil
    }

    /// The networks the automatic publish runs on: testnet and mainnet, named one by one so a new network stays
    /// off until someone decides it. A network key that is no network is off too.
    static func runsOn(_ scope: IdentityShieldedScope) -> Bool {
        guard let network = ProfileShieldedAddressReader.network(of: scope) else { return false }
        switch network {
        case .testnet, .mainnet: return true
        case .devnet, .regtest: return false
        }
    }
}

/// What the auto-publisher needs from the profile store: the session's scope, whether My Profile is open, what
/// the store holds for a scope, and the automatic write.
@MainActor
protocol ProfileShieldedAutoPublishStore: AnyObject {
    var scope: IdentityShieldedScope? { get }
    /// The scope owner's last decision, which a scope only not known for a while keeps.
    var decidedScope: ProfileShieldedAddressStore.DecidedScope { get }
    var scopeEpoch: UInt64 { get }
    var isProfileOpen: Bool { get }

    func state(for scope: IdentityShieldedScope) -> ProfileShieldedAddressScopeState
    func executeAutomatic(scope: IdentityShieldedScope,
                          admit: @MainActor () -> ProfileShieldedAutomaticAdmission.Stop?) async
        -> ProfileShieldedAddressAutomaticOutcome
}

extension ProfileShieldedAddressStore: ProfileShieldedAutoPublishStore {}

/// Publishes the active identity's shielded address on its profile by itself, at most one attempt per identity
/// and network for the run of the app (AC-07). Each `tick()` decides with the pure table; the write goes through
/// the store's no-PIN entry, and a write whose outcome is not known is only read back, every 60 seconds, until it
/// shows the address. Owned by `PlatformAddressSyncCoordinator`, which ticks it.
@MainActor
final class ProfileShieldedAddressAutoPublisher: ObservableObject {
    /// The inputs that live outside the store and the record.
    struct Sources {
        /// Whether this identity has a registered username; another identity's names never count.
        let hasRegisteredUsername: @MainActor (IdentityShieldedScope) -> Bool
        /// The profile coordinator writes, or an Edit Profile save has passed its gate and not ended.
        let isOtherWriteInFlight: @MainActor () -> Bool
    }

    /// The short wait before a read is made again.
    static let retryInterval: TimeInterval = 60
    /// The long wait: for a network proved not to hold the address (a protocol upgrade can add the field while the
    /// app runs, but not within minutes), and for a read back that still does not show the address after the short
    /// ones.
    static let longRetryInterval: TimeInterval = 60 * 60
    /// How many read backs after a write whose outcome is not known wait the short time before they wait the long one.
    static let shortReadBacks = 5

    /// Why a read has to be made again.
    enum RetryReason: Equatable {
        /// The fresh read before a write failed or did not finish in time.
        case readFailed
        /// The write never left the wallet, as the SDK classed it.
        case notDelivered
        /// The write stopped before signing for the wallet, network or identity: the host has not caught up with
        /// the store's scope. It waits as a failed read does, for as long as the store keeps the scope it started in.
        case scopeChanged
        /// The network's profiles cannot hold the address.
        case unsupported
        /// A read back after a write whose outcome is not known, the `count`th one (from 1).
        case readBack(count: Int)
    }

    /// The one rule for how long every read that has to be made again waits.
    static func retryDelay(_ reason: RetryReason) -> TimeInterval {
        switch reason {
        case .readFailed, .notDelivered, .scopeChanged: retryInterval
        case .unsupported: longRetryInterval
        case .readBack(let count): count <= shortReadBacks ? retryInterval : longRetryInterval
        }
    }

    /// An attempt runs: from the fresh read before its write until its outcome. An Edit Profile save waits for it.
    @Published private(set) var isPublishing = false

    private struct AttemptKey: Hashable {
        let identityId: Data
        let network: String

        init(_ scope: IdentityShieldedScope) {
            identityId = scope.identityId
            network = scope.network
        }
    }

    private typealias Decision = ProfileShieldedAutoPublishDecision

    private let store: ProfileShieldedAutoPublishStore
    private let reader: ProfileShieldedAddressStateReading
    private let record: ProfileShieldedAddressPublishRecord
    private let clock: ProfileShieldedAddressClock
    private let sources: Sources
    private let log: (String) -> Void

    /// For the whole run of the app: a wipe, a network or an identity switch keeps them.
    private var usedAttempts: Set<AttemptKey> = []
    private var readBackPending: Set<AttemptKey> = []
    /// When the next read may be made, after a read that has to be made again.
    private var nextReadAt: [AttemptKey: Date] = [:]
    /// The store's scope epoch a `.scopeChanged` wait was armed in: any change of the store's scope since voids it.
    private var hostWaitEpoch: [AttemptKey: UInt64] = [:]
    /// The read backs scheduled since the write whose outcome is not known.
    private var readBacks: [AttemptKey: Int] = [:]
    private var isRunning = false
    /// A tick met the publisher's own operation (an attempt or a read back), so its decision is taken again when
    /// that operation ends.
    private var tickMetOperation = false
    /// One timer per identity and network: one identity's long wait never holds up another's short one.
    private var retryTimers: [AttemptKey: Task<Void, Never>] = [:]
    private var lastLogged: Decision.Result?

    init(store: ProfileShieldedAutoPublishStore, reader: ProfileShieldedAddressStateReading,
         record: ProfileShieldedAddressPublishRecord, clock: ProfileShieldedAddressClock? = nil, sources: Sources,
         log: @escaping (String) -> Void = { DWLogger.log($0) }) {
        self.store = store
        self.reader = reader
        self.record = record
        self.clock = clock ?? SystemProfileShieldedAddressClock()
        self.sources = sources
        self.log = { log("AUTO-PUBLISH " + $0) }
    }

    /// The admission the automatic write asks: the device's mark and the store's state for the scope.
    private func admissionStop(_ scope: IdentityShieldedScope) -> ProfileShieldedAutomaticAdmission.Stop? {
        ProfileShieldedAutomaticAdmission.stop(isMarked: record.isMarked(scope), storeState: store.state(for: scope))
    }

    /// Decides once for the current scope and acts on it.
    func tick() {
        if isRunning { tickMetOperation = true }
        clearCreditsMessagesOfOtherScopes()
        let inputs = currentInputs()
        let result = Decision.decide(inputs)
        switch result {
        case .skip(let reason):
            logOnChange(result, "skipped reason=\(Self.name(reason))")
        case .wait(let reason):
            logOnChange(result, "waiting reason=\(Self.name(reason))")
            switch reason {
            case .retryNotDue: inputs.scope.map { scheduleRetry(AttemptKey($0)) }
            case .noUsername, .notReady, .profileOpen, .anotherWrite, .unconfirmedMark, .reading: break
            }
        case .readBack:
            guard let scope = inputs.scope else { return }
            run { await self.readBack(scope) }
        case .publish:
            guard let scope = inputs.scope else { return }
            // Publishing from this decision on: an Edit Profile save's gate meets it before the task starts.
            isPublishing = true
            // The epoch is read with the scope, before the task starts.
            let epoch = store.scopeEpoch
            run { await self.publish(scope, epoch: epoch) }
        }
    }

    // MARK: - Internals

    /// A decided scope is the session's: the credits messages of any other identity, wallet or network no longer
    /// apply, and none applies once no identity is active. Before the first decision of the run, and while a scope
    /// is only not known for a while, they are kept: the same scope may come back.
    private func clearCreditsMessagesOfOtherScopes() {
        switch store.decidedScope {
        case .notYet: return
        case .noIdentity: record.clearCreditsMessages(keeping: nil)
        case .identity(let key): record.clearCreditsMessages(keeping: key)
        }
    }

    private func currentInputs() -> Decision.Inputs {
        let scope = store.scope
        let key = scope.map(AttemptKey.init)
        let standing = scope.flatMap(admissionStop)
        return Decision.Inputs(
            scope: scope,
            isMarked: standing == .marked,
            hasRegisteredUsername: scope.map(sources.hasRegisteredUsername) ?? false,
            isReady: scope.map { reader.defaultAddress(scope: $0) != nil } ?? false,
            isProfileOpen: store.isProfileOpen,
            isAnotherWriteInFlight: standing == .writing || sources.isOtherWriteInFlight(),
            hasUnconfirmedMark: standing == .unconfirmedMark,
            isReading: isRunning,
            isRetryNotDue: key.map(isRetryNotDue) ?? false,
            isAttemptUsed: key.map(usedAttempts.contains) ?? false,
            isReadBackPending: key.map(readBackPending.contains) ?? false)
    }

    /// The one reader of the waits. A `.scopeChanged` wait armed in another scope epoch is void: the store's scope
    /// changed since, so the scope it holds now is tried at once. The other waits are facts of the identity on the
    /// network and stand.
    private func isRetryNotDue(_ key: AttemptKey) -> Bool {
        if let armed = hostWaitEpoch[key], armed != store.scopeEpoch {
            hostWaitEpoch[key] = nil
            nextReadAt[key] = nil
            retryTimers[key]?.cancel()
            retryTimers[key] = nil
            return false
        }
        guard let next = nextReadAt[key] else { return false }
        return clock.now < next
    }

    private func run(_ work: @escaping @MainActor () async -> Void) {
        isRunning = true
        lastLogged = nil
        Task { @MainActor in
            await work()
            self.isRunning = false
            self.lastLogged = nil
            self.decideAgainIfATickMetTheOperation()
        }
    }

    /// A tick that met the operation just ended decided only to wait; it is decided again now. With no such tick
    /// nothing changed that the decision reads, so nothing is decided.
    private func decideAgainIfATickMetTheOperation() {
        guard tickMetOperation else { return }
        tickMetOperation = false
        tick()
    }

    /// The attempt is recorded before the store is asked and given back only when nothing was signed; «submitted»
    /// is logged only for an outcome of a signed write.
    private func publish(_ scope: IdentityShieldedScope, epoch: UInt64) async {
        let key = AttemptKey(scope)
        usedAttempts.insert(key)
        // Taken before the write's first await: a wipe while it runs leaves no mark behind.
        let ticket = record.ticket(scope)
        let outcome = await store.executeAutomatic(scope: scope, admit: { [unowned self] in self.admissionStop(scope) })
        isPublishing = false
        if Self.signed(outcome) { log("submitted") }
        switch outcome {
        case .published:
            log("published")
        case .alreadyPublished:
            usedAttempts.remove(key)
            log("skipped reason=own")
        case .anotherAddress:
            usedAttempts.remove(key)
            log("skipped reason=another")
        case .notSent(let reason):
            notSent(reason, key: key, epoch: epoch)
        case .refusedCredits:
            // No mark: the attempt stays used for this run, and the next run tries again, after a top-up for one.
            // The message stands until the holder closes it or it no longer applies; a scope that changed meanwhile
            // clears it at the next tick.
            record.setCreditsMessage(scope, since: ticket)
            log("refused kind=credits")
            clearCreditsMessagesOfOtherScopes()
        case .refused:
            log("refused kind=other")
        case .notConfirmed:
            readBackPending.insert(key)
            readBacks[key] = 0
            readBackEnded(key)
            log("notConfirmed")
        }
    }

    /// Whether the store signed and sent a write for the outcome.
    private static func signed(_ outcome: ProfileShieldedAddressAutomaticOutcome) -> Bool {
        switch outcome {
        case .published, .refusedCredits, .refused, .notConfirmed: true
        case .alreadyPublished, .anotherAddress, .notSent: false
        }
    }

    /// Nothing was signed: the attempt is given back; a read that has to be made again waits as `retryDelay` says.
    private func notSent(_ reason: ProfileShieldedAutomaticNotSentReason, key: AttemptKey, epoch: UInt64) {
        usedAttempts.remove(key)
        switch reason {
        case .scopeChanged:
            readEnded(key, .scopeChanged)
            hostWaitEpoch[key] = epoch
            log("waiting reason=retryNotDue scopeChanged")
        case .unsupported:
            readEnded(key, .unsupported)
            log("waiting reason=retryNotDue unsupported")
        case .readFailed:
            readEnded(key, .readFailed)
            log("waiting reason=retryNotDue readFailed")
        case .notDelivered:
            readEnded(key, .notDelivered)
            log("waiting reason=retryNotDue notDelivered")
        case .notReady:
            log("waiting reason=notReady")
        case .writing, .anotherWriteInFlight:
            log("waiting reason=anotherWrite")
        case .profileOpen:
            log("waiting reason=profileOpen")
        case .unconfirmedMark:
            log("waiting reason=unconfirmedMark")
        case .marked:
            log("skipped reason=marked")
        }
    }

    /// Reads the profile again, never writes: the own address ends the re-reads (the reader records the mark).
    private func readBack(_ scope: IdentityShieldedScope) async {
        let key = AttemptKey(scope)
        let back = await reader.read(scope: scope)
        switch back {
        case .reading(let reading):
            switch reading.address {
            case .own:
                readBackPending.remove(key)
                log("readBack result=own")
            case .other:
                readBackPending.remove(key)
                log("readBack result=another")
            case .none:
                readBackEnded(key)
                log("readBack result=none")
            }
        case .notKnown, .unsupported, .notReady:
            readBackEnded(key)
            log("readBack result=failed")
        }
    }

    /// The next read back of `key`: counted, and timed by `retryDelay`.
    private func readBackEnded(_ key: AttemptKey) {
        let count = (readBacks[key] ?? 0) + 1
        readBacks[key] = count
        readEnded(key, .readBack(count: count))
    }

    /// A read that has to be made again: not before `retryDelay(reason)`, then by the key's timer or the next tick.
    private func readEnded(_ key: AttemptKey, _ reason: RetryReason) {
        nextReadAt[key] = clock.now.addingTimeInterval(Self.retryDelay(reason))
        hostWaitEpoch[key] = nil
        retryTimers[key]?.cancel()
        retryTimers[key] = nil
        scheduleRetry(key)
    }

    /// One timer per key at most, and only while its read is due later; it ticks when it ends.
    private func scheduleRetry(_ key: AttemptKey) {
        guard retryTimers[key] == nil, let next = nextReadAt[key] else { return }
        let remaining = max(0, next.timeIntervalSince(clock.now))
        retryTimers[key] = Task { @MainActor [weak self, clock] in
            await clock.sleep(seconds: remaining)
            guard !Task.isCancelled, let self else { return }
            self.retryTimers[key] = nil
            self.tick()
        }
    }

    private func logOnChange(_ result: Decision.Result, _ line: String) {
        guard result != lastLogged else { return }
        lastLogged = result
        log(line)
    }

    private static func name(_ reason: Decision.SkipReason) -> String {
        switch reason {
        case .noScope: "noScope"
        case .networkNotAllowed: "networkNotAllowed"
        case .marked: "marked"
        case .attemptUsed: "attemptUsed"
        }
    }

    private static func name(_ reason: Decision.WaitReason) -> String {
        switch reason {
        case .noUsername: "noUsername"
        case .notReady: "notReady"
        case .profileOpen: "profileOpen"
        case .anotherWrite: "anotherWrite"
        case .unconfirmedMark: "unconfirmedMark"
        case .reading: "reading"
        case .retryNotDue: "retryNotDue"
        }
    }
}
