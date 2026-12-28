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
        /// A profile write is being written, or an Edit Profile save has passed its gate and not ended.
        var isAnotherWriteInFlight: Bool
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
        case anotherWrite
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
        if inputs.isAnotherWriteInFlight { return .anotherWrite }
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

/// What the auto-publisher needs from the profile store: the session's scope, what the store holds for a scope, and
/// the automatic write.
@MainActor
protocol ProfileShieldedAutoPublishStore: AnyObject {
    var scope: IdentityShieldedScope? { get }
    /// The scope owner's last decision, which a scope only not known for a while keeps.
    var decidedScope: ProfileShieldedAddressStore.DecidedScope { get }
    var scopeEpoch: UInt64 { get }

    func state(for scope: IdentityShieldedScope) -> ProfileShieldedAddressScopeState
    func executeAutomatic(scope: IdentityShieldedScope,
                          admit: @MainActor () -> ProfileShieldedAutomaticAdmission.Stop?) async
        -> ProfileShieldedAddressAutomaticOutcome
}

extension ProfileShieldedAddressStore: ProfileShieldedAutoPublishStore {}

/// Publishes the active identity's shielded address on its profile by itself, at most one attempt per identity
/// and network for the run of the app (AC-07), and one more each time its own read of the identity's credits answers a
/// rise after a write refused for credits, at most `creditsRetryLimit` of those per identity, network and wallet. Each `tick()` decides with the pure table; the write goes through the store's no-PIN
/// entry, and a write whose outcome is not known is only read back, every 60 seconds, until it shows the address.
/// Owned by `PlatformAddressSyncCoordinator`, which ticks it.
@MainActor
final class ProfileShieldedAddressAutoPublisher: ObservableObject {
    /// The inputs that live outside the store and the record.
    struct Sources {
        /// Whether this identity has a registered username; another identity's names never count.
        let hasRegisteredUsername: @MainActor (IdentityShieldedScope) -> Bool
        /// The profile coordinator writes, or an Edit Profile save has passed its gate and not ended.
        let isOtherWriteInFlight: @MainActor () -> Bool
        /// Reads the scope's identity credits from Platform: the credits that read answered for the scope's identity,
        /// nil when it failed or did not read that identity. Only its answers in time decide a rise of the credits.
        let readIdentityCredits: @MainActor (IdentityShieldedScope) async -> UInt64?
    }

    /// The short wait before a read is made again.
    static let retryInterval: TimeInterval = 60
    /// The long wait: for a network proved not to hold the address (a protocol upgrade can add the field while the
    /// app runs, but not within minutes), and for a read back that still does not show the address after the short
    /// ones.
    static let longRetryInterval: TimeInterval = 60 * 60
    /// How many read backs after a write whose outcome is not known wait the short time before they wait the long one.
    static let shortReadBacks = 5
    /// The wait between credits reads once the short ones are spent: a top-up the app hears of nothing about (a Send of
    /// Shielded funds) is seen within it.
    static let creditsCheckInterval: TimeInterval = 5 * 60
    /// The most writes rises of the credits allow per identity, network and wallet in a run of the app: anyone can
    /// send credits to an identity, and each rise would otherwise allow one more write (Roman, 2026-12-28).
    static let creditsRetryLimit = 3

    /// Why a read has to be made again.
    enum RetryReason: Equatable {
        /// The fresh read before a write failed or did not finish in time: the profile's, or the identity's credits.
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
        /// A read of the identity's credits while a write refused for credits waits for them to rise, the `count`th.
        case creditsCheck(count: Int)
    }

    /// The one rule for how long every read that has to be made again waits.
    static func retryDelay(_ reason: RetryReason) -> TimeInterval {
        switch reason {
        case .readFailed, .notDelivered, .scopeChanged: retryInterval
        case .unsupported: longRetryInterval
        case .readBack(let count): count <= shortReadBacks ? retryInterval : longRetryInterval
        case .creditsCheck(let count): count <= shortReadBacks ? retryInterval : creditsCheckInterval
        }
    }

    /// An attempt runs: from the store's fresh profile read before its write until its outcome, not during the credits
    /// read before that. An Edit Profile save waits for it.
    @Published private(set) var isPublishing = false

    private struct AttemptKey: Hashable {
        let identityId: Data
        let network: String

        init(_ scope: IdentityShieldedScope) {
            identityId = scope.identityId
            network = scope.network
        }
    }

    /// What the retries a rise of the credits allows are counted by: the identity, the network and the wallet.
    private struct RetryKey: Hashable {
        let attempt: AttemptKey
        let walletId: Data

        init(_ scope: IdentityShieldedScope) {
            attempt = AttemptKey(scope)
            walletId = scope.walletId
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
    /// The store's scope epoch a `.scopeChanged` wait, or the wait after a failed credits read before a write, was
    /// armed in: any change of the store's scope since voids it.
    private var hostWaitEpoch: [AttemptKey: UInt64] = [:]
    /// The read backs scheduled since the write whose outcome is not known.
    private var readBacks: [AttemptKey: Int] = [:]
    /// The attempts whose write Platform refused for credits and that wait for the identity's credits to rise: a rise
    /// the publisher's own read answers in that wallet turns one into a grant.
    private var creditsRefusals: [AttemptKey: CreditsRefusal] = [:]
    /// One more write a rise of the credits allows, used up by the next signed write. It holds only in the wallet of
    /// the refusal and while the record and that wallet were not cleared since the refusal's ticket.
    private var creditsGrants: [AttemptKey: CreditsRefusal] = [:]
    /// The reads of the identity's credits scheduled since a write was refused for credits.
    private var creditsChecks: [AttemptKey: Int] = [:]
    /// One timer per identity and network for those reads.
    private var creditsTimers: [AttemptKey: Task<Void, Never>] = [:]
    /// The writes a rise of the credits allowed and that were signed, this run of the app.
    private var creditsRetries: [RetryKey: Int] = [:]
    /// The number of the last credits read started: an older read's answer never overrides a newer one's.
    private var creditsReadSeq: UInt64 = 0

    /// A refusal for credits: the wallet it ran in, the record's ticket taken before the write, the baseline: the
    /// credits Platform answered right before the write, lowered to any lower ones read since, and the newest read.
    private struct CreditsRefusal {
        let walletId: Data
        let ticket: ProfileShieldedAddressPublishRecord.Ticket
        var baseline: UInt64
        var lastRead: UInt64
    }

    /// What one bounded credits read answered (nil when it failed or did not answer in time), and its number.
    private typealias CreditsRead = (credits: UInt64?, seq: UInt64)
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
        // A tick only ends a refusal that no longer waits and keeps its reads: only `applyCreditsRead` grants.
        if let scope = store.scope, refusalStillWaits(scope) { scheduleCreditsCheck(scope) }
        let inputs = currentInputs()
        let result = Decision.decide(inputs)
        switch result {
        case .skip(let reason):
            logOnChange(result, "skipped reason=\(Self.name(reason))")
        case .wait(let reason):
            logOnChange(result, "waiting reason=\(Self.name(reason))")
            switch reason {
            case .retryNotDue: inputs.scope.map { scheduleRetry(AttemptKey($0)) }
            case .noUsername, .notReady, .anotherWrite, .reading: break
            }
        case .readBack:
            guard let scope = inputs.scope else { return }
            run { await self.readBack(scope) }
        case .publish:
            guard let scope = inputs.scope else { return }
            // The epoch is read with the scope, before the task starts.
            let epoch = store.scopeEpoch
            run { await self.publish(scope, epoch: epoch) }
        }
    }

    /// Whether `scope`'s refusal, in the scope's wallet, still waits for a rise. A refusal ends without a grant once
    /// the record or that wallet was cleared since its ticket, the scope is marked (the address, or another one, was
    /// seen: nothing is published again), or the run's retries for the identity, network and wallet are spent.
    private func refusalStillWaits(_ scope: IdentityShieldedScope) -> Bool {
        let key = AttemptKey(scope)
        guard let refusal = creditsRefusals[key], refusal.walletId == scope.walletId else { return false }
        let ended: String? = record.isMarked(scope) ? "marked"
            : !record.isCurrent(refusal.ticket, walletId: refusal.walletId) ? "cleared"
            : hasCreditsRetryLeft(scope) ? nil : "retryLimit"
        if let ended { endRefusal(key, reason: ended) }
        return ended == nil
    }

    /// The one place a refused write meets the identity's credits: the publisher's own read of `scope`, answered in
    /// time, while the store's scope is still the read's, its refusal waits in that wallet and no newer read decided
    /// it. Lower credits lower the baseline, the same change nothing, higher ones end the refusal with one grant.
    private func applyCreditsRead(_ read: CreditsRead, scope: IdentityShieldedScope) {
        guard let credits = read.credits else { return }
        guard store.scope == scope else { log("creditsCheck read dropped reason=scopeChanged"); return }
        let key = AttemptKey(scope)
        guard refusalStillWaits(scope), var refusal = creditsRefusals[key] else { return }
        guard read.seq > refusal.lastRead else { log("creditsCheck read dropped reason=older"); return }
        refusal.lastRead = read.seq
        guard credits > refusal.baseline else {
            refusal.baseline = min(refusal.baseline, credits)
            creditsRefusals[key] = refusal
            return
        }
        endRefusal(key, reason: nil)
        creditsGrants[key] = refusal
        log("creditsRose attempt given back")
    }

    /// Whether a rise of the credits may still allow a write for the scope's identity, network and wallet this run.
    private func hasCreditsRetryLeft(_ scope: IdentityShieldedScope) -> Bool {
        creditsRetries[RetryKey(scope), default: 0] < Self.creditsRetryLimit
    }

    /// Reads the scope's identity credits from Platform, waiting at most the reader's time limit counted from the
    /// read's start: the credits it answered, nil when it failed or did not answer before that deadline. An answer
    /// that arrives after the deadline is not used, even when the timer has not run yet. A read that does not answer in
    /// time is left to finish on its own, and what it answers later decides nothing. Each read is numbered at its start.
    private func readCreditsWithinLimit(_ scope: IdentityShieldedScope) async -> CreditsRead {
        creditsReadSeq += 1
        let seq = creditsReadSeq
        let deadline = clock.now.addingTimeInterval(ProfileShieldedAddressReader.timeLimit)
        let ended = ReadEnd()
        let credits = await withCheckedContinuation { (continuation: CheckedContinuation<UInt64?, Never>) in
            ended.continuation = continuation
            Task { @MainActor [sources, clock, log] in
                let credits = await sources.readIdentityCredits(scope)
                if clock.now < deadline {
                    ended.resume(with: credits)
                } else if ended.resume(with: nil) {
                    log("creditsCheck read timedOut")
                }
            }
            Task { @MainActor [clock, log] in
                let remaining = deadline.timeIntervalSince(clock.now)
                if remaining > 0 { await clock.sleep(seconds: remaining) }
                if ended.resume(with: nil) { log("creditsCheck read timedOut") }
            }
        }
        return (credits, seq)
    }

    /// The end of a bounded read: whichever of the read and its time limit comes first resumes it, once.
    @MainActor
    private final class ReadEnd {
        var continuation: CheckedContinuation<UInt64?, Never>?

        /// Resumes the waiting read once with `credits`; true for the call that did.
        @discardableResult
        func resume(with credits: UInt64?) -> Bool {
            guard let continuation else { return false }
            self.continuation = nil
            continuation.resume(returning: credits)
            return true
        }
    }

    /// Ends `key`'s refusal and its credits reads, logging why when it ends without a grant.
    private func endRefusal(_ key: AttemptKey, reason: String?) {
        creditsRefusals[key] = nil
        creditsTimers[key]?.cancel()
        creditsTimers[key] = nil
        creditsChecks[key] = nil
        if let reason { log("creditsRefusal ended reason=\(reason)") }
    }

    /// A completed top-up or the app's return to the foreground: while a refusal of the session's scope waits, its
    /// identity's credits are read now rather than at the next timer.
    func readCreditsIfARefusalWaits() {
        guard let scope = store.scope, creditsRefusals[AttemptKey(scope)] != nil else { return }
        // The short reads start again: a node a block behind may answer this read with the credits before the top-up.
        let key = AttemptKey(scope)
        creditsTimers[key]?.cancel()
        creditsTimers[key] = nil
        creditsChecks[key] = 0
        Task { @MainActor in
            log("creditsCheck read reason=event")
            applyCreditsRead(await readCreditsWithinLimit(scope), scope: scope)
            tick()
        }
    }

    /// Whether this run's attempt for `scope` is used: taken, and no credits grant of the scope's wallet holds.
    private func isAttemptUsed(_ scope: IdentityShieldedScope) -> Bool {
        let key = AttemptKey(scope)
        guard usedAttempts.contains(key) else { return false }
        guard let grant = creditsGrants[key], grant.walletId == scope.walletId else { return true }
        return !record.isCurrent(grant.ticket, walletId: grant.walletId)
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
            isAnotherWriteInFlight: standing == .writing || sources.isOtherWriteInFlight(),
            isReading: isRunning,
            isRetryNotDue: key.map(isRetryNotDue) ?? false,
            isAttemptUsed: scope.map(isAttemptUsed) ?? false,
            isReadBackPending: key.map(readBackPending.contains) ?? false)
    }

    /// The one reader of the waits. A `.scopeChanged` wait, or the wait after a failed credits read before a write,
    /// armed in another scope epoch is void: the store's scope changed since, so the scope it holds now is tried at
    /// once. The other waits are facts of the identity on the network and stand.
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
        // A credits grant is used up by this attempt if it signs a write.
        let usedGrant = creditsGrants.removeValue(forKey: key)
        // Taken before the attempt's first await: a wipe while it runs leaves no mark or message behind.
        let ticket = record.ticket(scope)
        // The credits Platform answers right before every write are a refusal's baseline, so a balance the app saw
        // earlier never hides a top-up. No answer, no write this time: the attempt and any grant are given back, and
        // the decision is taken again when the short wait ends (Roman, 2026-12-28), or as soon as the store's scope
        // changes, as for a write stopped for the host's scope: the read may have been skipped while the host had not
        // caught up.
        let before = await readCreditsWithinLimit(scope)
        guard let creditsBefore = before.credits else {
            if let usedGrant {
                creditsGrants[key] = usedGrant
            } else {
                usedAttempts.remove(key)
            }
            readEnded(key, .readFailed)
            hostWaitEpoch[key] = epoch
            log("waiting reason=retryNotDue creditsReadFailed")
            return
        }
        // A grant still holds after that read only while its wallet and the record were not cleared.
        if let usedGrant, !record.isCurrent(usedGrant.ticket, walletId: usedGrant.walletId) {
            log("creditsRose ignored reason=cleared")
            return
        }
        // A save that passed its gate while the credits were read goes first: the attempt, or its grant, is given back
        // with nothing signed, and the save's end decides again. With no await between this check, the flag and the
        // write, a save either is pending here or meets `isPublishing` at its gate and waits.
        if sources.isOtherWriteInFlight() {
            if let usedGrant {
                creditsGrants[key] = usedGrant
            } else {
                usedAttempts.remove(key)
            }
            log("waiting reason=anotherWrite")
            return
        }
        isPublishing = true
        let outcome = await store.executeAutomatic(scope: scope, admit: { [unowned self] in self.admissionStop(scope) })
        isPublishing = false
        if Self.signed(outcome) {
            log("submitted")
            if usedGrant != nil { creditsRetries[RetryKey(scope), default: 0] += 1 }
            // A signed write that was not refused for credits leaves no retry for a top-up to bring: the credits
            // message, which promises one, no longer applies (Roman, 2026-12-28).
            if outcome != .refusedCredits { record.clearCreditsMessage(scope, since: ticket) }
        }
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
            // No mark: the attempt stays used until its own read sees the identity's credits rise in this wallet
            // (`applyCreditsRead`), which allows one more write while the run's retries last, and the next run tries
            // again. The refusal waits from here, so a top-up meanwhile is read; its baseline is the credits Platform
            // answered right before the write, lowered by any lower ones seen since. The credits are read now, so a
            // rise during the write is seen at the next decision, and again on a timer. With the retries spent nothing
            // waits for a rise. The message stands until the holder closes it or it no longer applies; a scope that
            // changed meanwhile clears it at the next tick.
            record.setCreditsMessage(scope, since: ticket)
            if hasCreditsRetryLeft(scope) {
                creditsRefusals[key] = CreditsRefusal(walletId: scope.walletId, ticket: ticket, baseline: creditsBefore,
                                                      lastRead: before.seq)
                creditsChecks[key] = 0
                applyCreditsRead(await readCreditsWithinLimit(scope), scope: scope)
                tickMetOperation = true
                scheduleCreditsCheck(scope)
            }
            log("refused kind=credits")
            if !hasCreditsRetryLeft(scope) { log("creditsRefusal ended reason=retryLimit") }
            clearCreditsMessagesOfOtherScopes()
        case .refused:
            log("refused kind=other")
        case .notConfirmed:
            readBackPending.insert(key)
            readBacks[key] = 0
            readBackEnded(key)
            log("notConfirmed")
        }
        // Only a signed write uses a credits grant up: a granted attempt that signed nothing keeps it, and with it
        // the grant's wipe fence (the attempt stays used, so a wipe since the refusal still voids it).
        if !Self.signed(outcome), let usedGrant {
            usedAttempts.insert(key)
            creditsGrants[key] = usedGrant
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

    /// The next read of `scope`'s identity credits while its refusal waits, unless one is scheduled: counted and timed
    /// by `retryDelay`; what the read answers is applied, and the tick after it schedules the next one.
    private func scheduleCreditsCheck(_ scope: IdentityShieldedScope) {
        let key = AttemptKey(scope)
        guard creditsRefusals[key] != nil, creditsTimers[key] == nil else { return }
        let count = (creditsChecks[key] ?? 0) + 1
        creditsChecks[key] = count
        let delay = Self.retryDelay(.creditsCheck(count: count))
        creditsTimers[key] = Task { @MainActor [weak self, clock] in
            await clock.sleep(seconds: delay)
            guard !Task.isCancelled, let self else { return }
            self.creditsTimers[key] = nil
            // Only for the session's scope: another one's refusal waits until its scope comes back.
            guard self.creditsRefusals[key] != nil, self.store.scope.map(AttemptKey.init) == key else { return }
            self.log("creditsCheck read count=\(count)")
            self.applyCreditsRead(await self.readCreditsWithinLimit(scope), scope: scope)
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
        case .anotherWrite: "anotherWrite"
        case .reading: "reading"
        case .retryNotDue: "retryNotDue"
        }
    }
}
