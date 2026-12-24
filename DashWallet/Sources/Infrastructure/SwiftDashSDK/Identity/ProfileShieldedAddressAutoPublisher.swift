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

    /// How long a failed read or a read back waits before the next.
    static let retryInterval: TimeInterval = 60

    /// A certain credits refusal waits to be told once, for the wallet, network and identity it was refused for;
    /// another session scope or a wipe of its mark drops it, while no scope keeps it until its scope comes back.
    @Published private(set) var isCreditsMessagePending = false
    private(set) var creditsMessageScope: ProfileShieldedAddressScopeKey?
    /// The scope the pending message was refused for, to see whether its mark still stands.
    private var creditsMessageRefusedScope: IdentityShieldedScope?

    /// The pending credits message belongs to the session's scope now.
    var isCreditsMessageDue: Bool {
        isCreditsMessagePending && store.scope.map(ProfileShieldedAddressScopeKey.init) == creditsMessageScope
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
    private var lastReadAt: [AttemptKey: Date] = [:]
    private var isRunning = false
    /// A tick met the publisher's own operation (an attempt or a read back), so its decision is taken again when
    /// that operation ends.
    private var tickMetOperation = false
    private var retryTimer: Task<Void, Never>?
    private var lastLogged: Decision.Result?
    /// The attempt a first Edit Profile save is carrying, until that save ends.
    private var firstSaveKey: AttemptKey?
    /// The scope the last support check proved; only a claim for that same scope may carry.
    private var supportedScope: IdentityShieldedScope?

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

    /// Whether the first Edit Profile save that creates the profile may carry the address: the automatic publish
    /// may publish for the scope now, and the network is proved to hold the field. The only await of the carry; it
    /// records only the scope it proved, so `claimFirstSaveAddress` decides again right before the write.
    func firstSaveSupported(identityId: Data) async -> Bool {
        supportedScope = nil
        guard let scope = store.scope, scope.identityId == identityId else {
            log("firstSave carries=no reason=noScope")
            return false
        }
        if let reason = carryStop(scope) {
            log("firstSave carries=no reason=\(reason)")
            return false
        }
        let supported = await reader.supportsShieldedAddress(scope: scope)
        let failed: String? = supported == nil ? "supportUnknown" : supported == false ? "unsupported" : nil
        if let failed {
            log("firstSave carries=no reason=\(failed)")
            return false
        }
        supportedScope = scope
        return true
    }

    /// The default address the carrying save writes, with the session's attempt recorded; nil, with the reason
    /// logged, when the automatic publish may not publish for the scope now. Synchronous: the profile coordinator
    /// calls it on the line before the write, so nothing it checked can change before signing.
    func claimFirstSaveAddress(identityId: Data) -> Data? {
        let proved = supportedScope
        supportedScope = nil
        guard let scope = store.scope, scope.identityId == identityId, scope == proved else {
            log("firstSave carries=no reason=scopeChanged")
            return nil
        }
        if let reason = carryStop(scope) {
            log("firstSave carries=no reason=\(reason)")
            return nil
        }
        guard let address = reader.defaultAddress(scope: scope) else {
            log("firstSave carries=no reason=notReady")
            return nil
        }
        let key = AttemptKey(scope)
        usedAttempts.insert(key)
        firstSaveKey = key
        log("firstSave carries=yes")
        return address
    }

    /// Why the carry may not publish for `scope`: the same table rows the automatic publish skips or waits on,
    /// with the admission the automatic write asks.
    private func carryStop(_ scope: IdentityShieldedScope) -> String? {
        if !Decision.runsOn(scope) { return "networkNotAllowed" }
        switch admissionStop(scope) {
        case .marked: return "marked"
        case .unconfirmedMark: return "unconfirmedMark"
        case .writing: return "anotherWrite"
        case nil: break
        }
        if !sources.hasRegisteredUsername(scope) { return "noUsername" }
        if usedAttempts.contains(AttemptKey(scope)) { return "attemptUsed" }
        return nil
    }

    /// The one admission both the automatic write and the carry ask: the device's mark and the store's state for
    /// the scope.
    private func admissionStop(_ scope: IdentityShieldedScope) -> ProfileShieldedAutomaticAdmission.Stop? {
        ProfileShieldedAutomaticAdmission.stop(isMarked: record.isMarked(scope), storeState: store.state(for: scope))
    }

    /// The carrying save ended. Written or not known: the attempt stays used and the address is read back at the
    /// next tick, never written again. Refused for certain: the attempt stays used and nothing is read back; the
    /// holder already saw the save fail, so no mark and no message. Flipped to update or stopped before signing:
    /// the attempt is given back. What follows is decided at the tick that ends the pending save.
    func firstSaveEnded(identityId: Data, outcome: DWFirstSaveOutcome) {
        guard let key = firstSaveKey, key.identityId == identityId else { return }
        firstSaveKey = nil
        switch outcome {
        case .written, .unknown:
            readBackPending.insert(key)
            lastReadAt[key] = nil
        case .refused(let credits):
            log("firstSave refused kind=\(credits ? "credits" : "other")")
        case .flippedToUpdate:
            usedAttempts.remove(key)
            log("firstSave carries=no reason=profileExists")
        case .notSent:
            usedAttempts.remove(key)
            log("firstSave carries=no reason=notSent")
        }
    }

    /// The credits message refused for `scope` was shown; a message pending for another scope stays.
    func creditsMessageShown(for scope: ProfileShieldedAddressScopeKey?) {
        guard isCreditsMessagePending, scope == creditsMessageScope else { return }
        isCreditsMessagePending = false
        creditsMessageScope = nil
        creditsMessageRefusedScope = nil
    }

    /// Decides once for the current scope and acts on it.
    func tick() {
        if isRunning { tickMetOperation = true }
        dropCreditsMessageOfAnotherScope()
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
            run { await self.publish(scope) }
        }
    }

    // MARK: - Internals

    /// Another session scope drops the pending message, and so does its scope's mark being cleared (a wipe); no
    /// scope keeps it, since the scope may come back once its inputs are read again.
    private func dropCreditsMessageOfAnotherScope() {
        guard isCreditsMessagePending else { return }
        let reason: String
        if let refused = creditsMessageRefusedScope, !record.isMarked(refused) {
            reason = "markCleared"
        } else if let scope = store.scope, ProfileShieldedAddressScopeKey(scope) != creditsMessageScope {
            reason = "scopeChanged"
        } else {
            return
        }
        isCreditsMessagePending = false
        creditsMessageScope = nil
        creditsMessageRefusedScope = nil
        log("creditsMessage dropped reason=\(reason)")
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

    private func isRetryNotDue(_ key: AttemptKey) -> Bool {
        guard let last = lastReadAt[key] else { return false }
        return clock.now < last.addingTimeInterval(Self.retryInterval)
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
    private func publish(_ scope: IdentityShieldedScope) async {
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
            usedAttempts.remove(key)
            notSent(reason, key: key)
        case .refusedCredits:
            record.recordMark(scope, since: ticket)
            creditsMessageScope = ProfileShieldedAddressScopeKey(scope)
            creditsMessageRefusedScope = scope
            isCreditsMessagePending = true
            log("refused kind=credits")
            dropCreditsMessageOfAnotherScope()
        case .refused:
            log("refused kind=other")
        case .notConfirmed:
            readBackPending.insert(key)
            readEnded(key)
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

    private func notSent(_ reason: ProfileShieldedAutomaticNotSentReason, key: AttemptKey) {
        switch reason {
        case .scopeChanged:
            log("skipped reason=scopeChanged")
        case .readFailed, .unsupported, .notDelivered:
            readEnded(key)
            log("waiting reason=retryNotDue \(Self.name(retried: reason))")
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
                readEnded(key)
                log("readBack result=none")
            }
        case .notKnown, .unsupported, .notReady:
            readEnded(key)
            log("readBack result=failed")
        }
    }

    /// A read that has to be made again: not before 60 seconds, then by the timer or the next tick.
    private func readEnded(_ key: AttemptKey) {
        lastReadAt[key] = clock.now
        retryTimer?.cancel()
        retryTimer = nil
        scheduleRetry(key)
    }

    /// One timer at most, and only while a read is due later; it ticks when it ends.
    private func scheduleRetry(_ key: AttemptKey) {
        guard retryTimer == nil, let last = lastReadAt[key] else { return }
        let remaining = max(0, last.addingTimeInterval(Self.retryInterval).timeIntervalSince(clock.now))
        retryTimer = Task { @MainActor [weak self, clock] in
            await clock.sleep(seconds: remaining)
            guard !Task.isCancelled, let self else { return }
            self.retryTimer = nil
            self.tick()
        }
    }

    private static func name(retried reason: ProfileShieldedAutomaticNotSentReason) -> String {
        switch reason {
        case .readFailed: "readFailed"
        case .unsupported: "unsupported"
        case .notDelivered: "notDelivered"
        case .writing, .scopeChanged, .notReady, .anotherWriteInFlight, .profileOpen, .unconfirmedMark, .marked:
            "other"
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

extension ProfileShieldedAddressAutoPublisher: DWFirstSaveShieldedAddressProviding {}
