//
//  ProfileShieldedAddressSectionViewModel.swift
//  DashWallet
//
//  The «Shielded address on profile» section of My Profile: the display-state
//  table (first match wins) and the per-opening ViewModel that reads the
//  profile. The section only shows the state: the app publishes the address by
//  itself (ADR-0125), and My Profile has no control that changes it.
//

import Combine
import Foundation
import SwiftDashSDK

struct ProfileShieldedAddressDisplayState: Equatable {
    enum Kind: Equatable {
        case updatingProfile
        case notReady
        case notAvailable
        case checking
        case notKnown
        case notPublished
        case published
        case another
    }

    let kind: Kind
    let status: String
    let showsProgress: Bool
    /// The short form of another address; never the own address.
    let shortForm: String?
    let detailLines: [String]
    /// Check again reads the profile once more; offered only while the state is not known.
    let offersCheckAgain: Bool
}

/// Maps the store's state for the scope and this opening's read to what the section shows. First match wins: a
/// profile write being waited for (an Edit Profile save or an automatic write), checking, not ready, not
/// available, not known, then the profile's state.
enum ProfileShieldedAddressDisplay {
    /// `savingProfile` is the opening's wait for an Edit Profile save of the scope's identity or for the scope's
    /// automatic write. `publishesByItself`: the app will still add the address (no auto-publish mark, a network it
    /// runs on); without it a profile with no address is «Not published», not «Not published yet».
    static func make(read: ProfileShieldedAddressReadResult?, network: Network?, savingProfile: Bool = false,
                     publishesByItself: Bool = true) -> ProfileShieldedAddressDisplayState {
        if savingProfile { return state(.updatingProfile, Texts.updatingProfile, progress: true) }
        guard let read else { return state(.checking, Texts.checking, progress: true) }
        switch read {
        case .notReady: return state(.notReady, Texts.notReady)
        case .unsupported: return state(.notAvailable, Texts.notAvailable)
        case .notKnown: return notKnown
        case .reading(let reading): return profileState(reading, network: network, publishesByItself: publishesByItself)
        }
    }

    /// The profile's own state, once nothing ranked above it applies.
    private static func profileState(_ reading: ShieldedAddressReading, network: Network?,
                                     publishesByItself: Bool) -> ProfileShieldedAddressDisplayState {
        switch reading.address {
        case .none: return state(.notPublished, publishesByItself ? Texts.notPublished : Texts.notPublishedByItself)
        case .own: return state(.published, Texts.published)
        case .other(let bytes):
            guard let network,
                  let text = DashPayProfile.paymentAddressString(kind: .shielded, bytes: bytes, network: network),
                  let short = ProfileShieldedAddress.shortForm(text) else { return notKnown }
            // An address of Identity Shielded's own account that is not its default one still pays it (OD-22).
            let explanation = reading.isOwnAccountAddress ? Texts.ownAccountExplanation : Texts.anotherExplanation
            return state(.another, Texts.another, shortForm: short, details: [explanation])
        }
    }

    private static var notKnown: ProfileShieldedAddressDisplayState {
        state(.notKnown, Texts.notKnown, checkAgain: true)
    }

    private static func state(_ kind: ProfileShieldedAddressDisplayState.Kind, _ status: String, progress: Bool = false,
                              shortForm: String? = nil, details: [String] = [],
                              checkAgain: Bool = false) -> ProfileShieldedAddressDisplayState {
        ProfileShieldedAddressDisplayState(kind: kind, status: status, showsProgress: progress, shortForm: shortForm,
                                           detailLines: details, offersCheckAgain: checkAgain)
    }

    enum Texts {
        static let title = String(localized: "Shielded address on profile", comment: "DashPay › My profile: title of the section about the shielded (private) address that contacts can read on the user's profile to pay the identity.")
        static let checking = String(localized: "Checking the profile…", comment: "DashPay › My profile › Shielded address on profile: status while the wallet reads the user's profile on Dash Platform to see which shielded address it shows.")
        static let notKnown = String(localized: "Not known yet", comment: "DashPay › My profile › Shielded address on profile: status when the profile could not be read, so it is not known which shielded address it shows. A Check again button follows.")
        static let updatingProfile = String(localized: "Updating the profile…", comment: "DashPay › My profile › Shielded address on profile: status while a profile change (one saved in Edit Profile, or the shielded address the app adds by itself) is still being written, before this section reads the profile again. Also spoken by VoiceOver in DashPay › Edit profile while Save waits for that change.")
        static let notReady = String(localized: "Identity Shielded is not ready yet",
                                     comment: "DashPay › My profile › Shielded address on profile: status when the identity's own shielded balance (Identity Shielded, a product name) is not set up yet, so there is no address to publish.")
        static let notAvailable = String(localized: "Not available on this network yet",
                                         comment: "DashPay › My profile › Shielded address on profile: status when the current Dash network does not support a shielded address on a profile yet.")
        static let notPublishedByItself = String(
            localized: "Not published",
            comment: "DashPay › My profile › Shielded address on profile: status, an adjective: the profile shows no shielded address, and the app will not add one by itself (it saw an address on this profile before, or it does not publish on this network).")
        static let notPublished = String(localized: "Not published yet", comment: "DashPay › My profile › Shielded address on profile: status: the profile shows no shielded address yet; the app adds it by itself, so «yet» says it will come.")
        static let published = String(localized: "Published", comment: "DashPay › My profile › Shielded address on profile: status, an adjective: the profile shows this identity's shielded address.")
        static let another = String(localized: "Another address is published", comment: "DashPay › My profile › Shielded address on profile: status: the profile shows a shielded address that is not this identity's main one; a short form of it is shown under the status.")
        static let anotherExplanation = String(
            localized: "Payments to this address don't reach this identity's Identity Shielded.",
            comment: "DashPay › My profile › Shielded address on profile: explanation under «Another address is published»: the address shown does not pay this identity's Identity Shielded balance (a product name).")
        static let ownAccountExplanation = String(
            localized: "This address also pays Identity Shielded, but it is not its main address.",
            comment: "DashPay › My profile › Shielded address on profile: explanation under «Another address is published» when the address is one of this identity's shielded addresses (Identity Shielded is a product name) but not its main one.")
        static let checkAgain = String(localized: "Check again", comment: "DashPay › My profile › Shielded address on profile: button, a verb: read the profile from Dash Platform again.")
    }
}

/// One opening of the section: reads the profile on open and on Check again, and waits for a profile write of its
/// scope before it reads. It never writes.
@MainActor
final class ProfileShieldedAddressSectionViewModel: ObservableObject {
    @Published private(set) var display: ProfileShieldedAddressDisplayState
    /// Counts the automatic writes the SDK sent while this opening exists (each is paid from the identity's
    /// credits); the sheet reads the credits again on each.
    @Published private(set) var confirmedChanges = 0

    /// What the device's publish record holds for a scope: its last known state and its auto-publish mark.
    struct RecordFacts: Equatable {
        let state: ProfileShieldedAddressPublishState?
        let isMarked: Bool
    }

    private let store: ProfileShieldedAddressStore
    private let reader: ProfileShieldedAddressStateReading
    private let clock: ProfileShieldedAddressClock
    /// Whether the app will still add the scope's address by itself.
    private let publishesByItself: (IdentityShieldedScope) -> Bool
    /// The publish record's facts for a scope; nil when the section is not given the record.
    private let recordFacts: (IdentityShieldedScope) -> RecordFacts?

    /// The scope this opening reads and decides for; nil while the active identity's scope is not resolved.
    private var scope: IdentityShieldedScope?
    private var read: ProfileShieldedAddressReadResult? {
        didSet {
            // A read the section did not take from the profile (none yet, a wait's limit) is current for no count
            // and no record.
            readStamp = nil
            readFacts = nil
        }
    }
    /// The record's facts for the scope as the shown read alone leaves them: its own recording over the facts at its
    /// start. Facts that differ were written by another reading (the automatic publish's, during or after the read),
    /// so the section reads again; its own read's write never does.
    private var readFacts: RecordFacts?
    /// The store's change count the shown read is current for; nil for a read not taken from the profile. Another
    /// count means the store's write changed since: the section reads again.
    private var readStamp: UInt64?
    /// Counts reads and waits; an answer of an older read is dropped.
    private var generation = 0
    /// What the section's reading does now: nothing, a wait for an Edit Profile save of its scope's identity or
    /// for the scope's automatic write, or one read. At most one read runs.
    private var phase: ReadPhase = .idle
    /// The Edit Profile saves running now, by identity.
    private var editProfileSaves: [Identifier] = []
    /// Counts waits; the time limit of an older wait is dropped. Reads do not move it, so a read or a write that
    /// ends during the wait leaves its time limit running.
    private var waitCount = 0
    /// When this opening's waits for a save end at the latest: set by its first wait, kept by a wait that a scope
    /// change restarts, so one opening waits at most the time limit in all (owner, 2026-12-19).
    private var waitDeadline: Date?
    private var openedAt: Date?
    /// The kind last logged, so a change is logged once.
    private var shownKind: ProfileShieldedAddressDisplayState.Kind?
    private var subscriptions = Set<AnyCancellable>()

    init(store: ProfileShieldedAddressStore, reader: ProfileShieldedAddressStateReading,
         readiness: AnyPublisher<Void, Never>, clock: ProfileShieldedAddressClock? = nil,
         editProfileSaves: AnyPublisher<[Identifier], Never> = Just([]).eraseToAnyPublisher(),
         publishesByItself: @escaping (IdentityShieldedScope) -> Bool = { _ in true },
         recordFacts: @escaping (IdentityShieldedScope) -> RecordFacts? = { _ in nil },
         recordChanges: AnyPublisher<Void, Never> = Empty().eraseToAnyPublisher()) {
        self.store = store
        self.publishesByItself = publishesByItself
        self.recordFacts = recordFacts
        self.reader = reader
        self.clock = clock ?? SystemProfileShieldedAddressClock()
        display = ProfileShieldedAddressDisplay.make(read: nil, network: nil)
        store.$writtenChanges
            .dropFirst()
            .sink { [weak self] _ in Task { @MainActor in self?.confirmedChanges += 1 } }
            .store(in: &subscriptions)
        store.$changeCount
            .dropFirst()
            .sink { [weak self] _ in Task { @MainActor in self?.storeChanged() } }
            .store(in: &subscriptions)
        readiness
            .sink { [weak self] _ in Task { @MainActor in self?.readinessTick() } }
            .store(in: &subscriptions)
        store.$scope
            .dropFirst()
            .sink { [weak self] _ in Task { @MainActor in self?.scopeChanged() } }
            .store(in: &subscriptions)
        // Posted possibly off the main thread (a wipe clears on its own queue).
        recordChanges
            .sink { [weak self] _ in Task { @MainActor in self?.recordChanged() } }
            .store(in: &subscriptions)
        // Taken at once, not on a later hop, so an opening right after `init` sees a save already running.
        editProfileSaves
            .sink { [weak self] saves in MainActor.assumeIsolated { self?.savesChanged(saves) } }
            .store(in: &subscriptions)
    }

    /// The section over the session's store, a reader of its own, Identity Shielded's state ticks and the device's
    /// publish record.
    static func live() -> ProfileShieldedAddressSectionViewModel {
        let coordinator = PlatformAddressSyncCoordinator.shared
        let record = ProfileShieldedAddressPublishRecord(defaults: .standard)
        return ProfileShieldedAddressSectionViewModel(
            store: coordinator.profileShieldedAddress,
            reader: PlatformAddressSyncCoordinator.liveProfileShieldedAddressReader(),
            readiness: coordinator.identityShielded.$state.map { _ in () }.eraseToAnyPublisher(),
            editProfileSaves: DWProfileUpdateCoordinator.shared.$editProfileSaves.eraseToAnyPublisher(),
            publishesByItself: { scope in publishesByItself(scope, isMarked: record.isMarked(scope)) },
            recordFacts: { scope in
                record.keeps(scope) ? RecordFacts(state: record.lastKnownState(scope), isMarked: record.isMarked(scope)) : nil
            },
            recordChanges: NotificationCenter.default
                .publisher(for: ProfileShieldedAddressPublishRecord.didChangeNotification)
                .map { _ in () }
                .eraseToAnyPublisher())
    }

    /// Whether the app will still add `scope`'s address by itself: a network it publishes on, and no mark.
    static func publishesByItself(_ scope: IdentityShieldedScope, isMarked: Bool) -> Bool {
        ProfileShieldedAutoPublishDecision.runsOn(scope) && !isMarked
    }

    /// A new opening reads, or first waits for a profile write of the scope that is still running.
    func onAppear() {
        // One opening at a time: a second appearance while My Profile stays open restarts nothing (its deadline
        // stays).
        guard openedAt == nil else { return }
        openedAt = clock.now
        waitDeadline = nil
        shownKind = nil
        DWLogger.log("PROFILE-SHIELDED section opened")
        requestRead(.opening)
    }

    /// Leaving My Profile ends a wait for a save, so nothing is read for this opening when the save ends.
    func onDisappear() {
        switch phase {
        case .waiting:
            endWait(reason: "closed")
            generation += 1
        case .reading, .idle:
            // A read runs on: it writes nothing.
            break
        }
        openedAt = nil
        refresh()
    }

    func checkAgain() {
        guard display.offersCheckAgain else { return }
        requestRead(.checkAgain)
        refresh()
    }

    // MARK: - Internals

    /// Why the section reads. Every read and every wait for a save starts from `requestRead` with one of these.
    enum ReadCause: Equatable {
        case opening, scopeChanged, tick, stale, saveEnded, checkAgain
    }

    enum ReadPhase: Equatable {
        case idle
        case waiting(id: Int)
        case reading
    }

    /// The opening's budget for waiting for Edit Profile saves: one limit per opening, from its first wait.
    enum SaveWaitBudget: Equatable {
        case unset
        case left(TimeInterval)
        case spent
    }

    enum ReadDecision: Equatable {
        case wait(TimeInterval)
        case read
        case ignore
    }

    /// What a cause does in a phase. An automatic read waits for the scope's automatic write or a running save of
    /// the scope's identity, and only while the opening's budget is not spent; with the budget spent it reads at
    /// once: only a live wait's timer shows «not known» without a read. Check again, offered only on «not known»,
    /// reads at once.
    static func decide(_ cause: ReadCause, phase: ReadPhase, budget: SaveWaitBudget, saveHolds: Bool,
                       automaticWriting: Bool = false) -> ReadDecision {
        let automatic = automaticDecision(budget: budget, waits: automaticWriting || saveHolds)
        switch cause {
        case .opening, .scopeChanged:
            // A restart replaces whatever runs: an older read's answer and an older wait's timer are dropped.
            return automatic
        case .checkAgain:
            return phase == .idle ? .read : .ignore
        case .tick, .stale:
            return phase == .idle ? automatic : .ignore
        case .saveEnded:
            switch phase {
            case .waiting: return .read
            case .idle, .reading: return .ignore
            }
        }
    }

    /// An automatic read: a wait for the save while `waits` and the budget is not spent, otherwise a read.
    private static func automaticDecision(budget: SaveWaitBudget, waits: Bool) -> ReadDecision {
        let seconds: TimeInterval
        switch budget {
        case .unset: seconds = ProfileShieldedAddressReader.timeLimit
        case .left(let left): seconds = left
        case .spent: return .read
        }
        return waits ? .wait(seconds) : .read
    }

    private var budget: SaveWaitBudget {
        guard let waitDeadline else { return .unset }
        let limit = ProfileShieldedAddressReader.timeLimit
        // Never more than the limit, whatever the device clock did since the deadline was set.
        let remaining = min(limit, max(0, waitDeadline.timeIntervalSince(clock.now)))
        return remaining > 0 ? .left(remaining) : .spent
    }

    /// The one entry of every read and every wait for a save.
    private func requestRead(_ cause: ReadCause) {
        let next = store.scope
        let decision = Self.decide(cause, phase: phase, budget: budget, saveHolds: savesHoldRead(of: next),
                                   automaticWriting: next.map { store.state(for: $0) } == .writing)
        switch decision {
        case .ignore:
            return
        case .wait(let seconds):
            startWait(seconds: seconds, scope: next)
        case .read:
            if case .waiting = phase { endWait(reason: Self.name(cause)) }
            startRead()
        }
    }

    /// Waits for an Edit Profile save of the scope's identity or the scope's automatic write: its end reads; the
    /// opening's limit shows not known.
    private func startWait(seconds: TimeInterval, scope next: IdentityShieldedScope?) {
        waitDeadline = waitDeadline ?? clock.now.addingTimeInterval(ProfileShieldedAddressReader.timeLimit)
        generation += 1
        waitCount += 1
        let thisWait = waitCount
        scope = next
        read = nil
        phase = .waiting(id: thisWait)
        if next.map({ store.state(for: $0) }) == .writing {
            DWLogger.log("PROFILE-SHIELDED section waits for an automatic write")
        } else {
            DWLogger.log("PROFILE-SHIELDED section waits for an Edit Profile save")
        }
        refresh()
        Task { @MainActor in
            await clock.sleep(seconds: seconds)
            waitTimedOut(thisWait)
        }
    }

    /// The only place that shows a state without a read: a live wait that reached the opening's limit is not known,
    /// or not ready without a scope, which ranks above it (AC-13).
    private func waitTimedOut(_ id: Int) {
        guard phase == .waiting(id: id) else { return }
        endWait(reason: "timedOut")
        generation += 1
        // The opening's budget is spent: no later restart waits again.
        waitDeadline = clock.now
        // The wait's scope stays the shown one, so a scope change that has not reached the section yet still reads.
        if store.scope == nil {
            scope = nil
            read = .notReady
        } else {
            read = .notKnown
            // No read to compare: a later change of the scope's facts in the record reads.
            readFacts = scope.flatMap(recordFacts)
        }
        refresh()
    }

    /// Whether a running Edit Profile save holds the read of `scope`: a save of its identity, or any save while the
    /// scope is not resolved (the save is of the active identity, which the scope is not yet).
    private func savesHoldRead(of scope: IdentityShieldedScope?) -> Bool {
        guard let scope else { return !editProfileSaves.isEmpty }
        return editProfileSaves.contains(scope.identityId)
    }

    /// Whether a running profile write holds the read of `scope`: its automatic write, or an Edit Profile save.
    private func writeHoldsRead(of scope: IdentityShieldedScope?) -> Bool {
        switch scope.map({ store.state(for: $0) }) ?? .idle {
        case .writing: return true
        case .idle: return savesHoldRead(of: scope)
        }
    }

    private func savesChanged(_ saves: [Identifier]) {
        editProfileSaves = saves
        guard case .waiting = phase, !writeHoldsRead(of: scope) else { return }
        requestRead(.saveEnded)
    }

    private func endWait(reason: String) {
        phase = .idle
        DWLogger.log("PROFILE-SHIELDED section wait ended reason=\(reason)")
    }

    private func startRead() {
        generation += 1
        let readGeneration = generation
        scope = store.scope
        let stamp = store.changeCount
        read = nil
        refresh()
        guard let scope else {
            phase = .idle
            read = .notReady
            refresh()
            return
        }
        phase = .reading
        let factsBefore = recordFacts(scope)
        Task { @MainActor in
            let result = await reader.read(scope: scope)
            finishRead(result, stamp: stamp, factsBefore: factsBefore, generation: readGeneration)
        }
    }

    /// The record's facts after `result` was recorded over `before`, as the reader records it.
    static func facts(after result: ProfileShieldedAddressReadResult, from before: RecordFacts) -> RecordFacts {
        switch result {
        case .reading(let reading):
            let recorded = ProfileShieldedAddressReader.recorded(reading)
            return RecordFacts(state: recorded.state, isMarked: before.isMarked || recorded.marks)
        case .notKnown, .unsupported, .notReady:
            return before
        }
    }

    private func finishRead(_ result: ProfileShieldedAddressReadResult, stamp: UInt64, factsBefore: RecordFacts?,
                            generation readGeneration: Int) {
        guard readGeneration == generation, phase == .reading else { return }
        phase = .idle
        read = result
        // Current for the count at its start, and for the record as the read left it.
        readStamp = stamp
        readFacts = factsBefore.map { Self.facts(after: result, from: $0) }
        refresh()
        readAgainIfStale()
    }

    /// A new scope while My Profile is open: the new scope is read.
    private func scopeChanged() {
        guard openedAt != nil, store.scope != scope else { return }
        requestRead(.scopeChanged)
    }

    /// A wait for a write that the store's change ended reads; otherwise a stale read is read again.
    private func storeChanged() {
        if case .waiting = phase, !writeHoldsRead(of: scope) {
            requestRead(.saveEnded)
            return
        }
        refresh()
        readAgainIfStale()
    }

    /// The publish record changed: the shown status follows the mark at once, and a change of the scope's facts
    /// since the shown read (or since «not known» after a wait's limit) reads again.
    private func recordChanged() {
        refresh()
        readAgainIfStale()
    }

    /// The shown read predates a change of the store's write (an automatic write started or ended, a session
    /// ended), or another reading changed the record's facts for the scope since (the automatic publish's read back
    /// found the address): it is not the current state, so the scope is read again — unless a read or a wait runs.
    private func readAgainIfStale() {
        guard openedAt != nil, phase == .idle else { return }
        let countMoved = readStamp.map { $0 != store.changeCount } ?? false
        let recordMoved = readFacts.map { facts in scope.flatMap(recordFacts) != facts } ?? false
        guard countMoved || recordMoved else { return }
        requestRead(.stale)
    }

    /// While the section says «not ready», each readiness tick of the scope owner reads by itself.
    private func readinessTick() {
        guard read == .notReady, phase == .idle, openedAt != nil else { return }
        requestRead(.tick)
    }

    private func refresh() {
        let next = ProfileShieldedAddressDisplay.make(read: read,
                                                      network: scope.flatMap(ProfileShieldedAddressReader.network(of:)),
                                                      savingProfile: isWaiting,
                                                      publishesByItself: scope.map(publishesByItself) ?? true)
        if next.kind != shownKind, let openedAt {
            shownKind = next.kind
            let elapsed = String(format: "%.1f", clock.now.timeIntervalSince(openedAt))
            DWLogger.log("PROFILE-SHIELDED section shows kind=\(Self.name(next.kind)) elapsed=\(elapsed)s")
        }
        display = next
    }

    private var isWaiting: Bool {
        switch phase {
        case .waiting: true
        case .idle, .reading: false
        }
    }

    private static func name(_ cause: ReadCause) -> String {
        switch cause {
        case .opening: "reopened"
        case .scopeChanged: "scopeChanged"
        case .tick: "tick"
        case .stale: "stale"
        case .saveEnded: "saveEnded"
        case .checkAgain: "checkAgain"
        }
    }

    private static func name(_ kind: ProfileShieldedAddressDisplayState.Kind) -> String {
        switch kind {
        case .updatingProfile: "updatingProfile"
        case .notReady: "notReady"
        case .notAvailable: "notAvailable"
        case .checking: "checking"
        case .notKnown: "notKnown"
        case .notPublished: "notPublished"
        case .published: "published"
        case .another: "another"
        }
    }
}
