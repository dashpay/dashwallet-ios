//
//  ProfileShieldedAddressSectionViewModel.swift
//  DashWallet
//
//  The «Shielded address on profile» section of My Profile: the display-state
//  table (first match wins, AC-13) and the per-opening ViewModel that reads the
//  profile, offers the in-place confirmations and hands a confirmed change to
//  the session-scoped store.
//

import Combine
import Foundation
import SwiftDashSDK

/// The in-place step shown over Published or Another instead of its buttons.
enum ProfileShieldedAddressConfirmation: Equatable {
    case remove
    case replace
}

enum ProfileShieldedAddressSectionAction: Equatable {
    case publish
    case remove
    case replace
    case confirmRemove
    case confirmReplace
    case cancel
    case checkAgain
}

struct ProfileShieldedAddressDisplayState: Equatable {
    enum Kind: Equatable {
        case writing
        case unconfirmed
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
    let actions: [ProfileShieldedAddressSectionAction]
    /// Actions shown in `actions` but not usable; a tap of one does nothing.
    var disabledActions: Set<ProfileShieldedAddressSectionAction> = []
    let outcomeLine: String?

    /// Whether `action` is shown and usable.
    func isUsable(_ action: ProfileShieldedAddressSectionAction) -> Bool {
        actions.contains(action) && !disabledActions.contains(action)
    }
}

/// Maps the store's state for the scope, this opening's read, the in-place step and the last outcome to what the
/// section shows. First match wins: the holder's write, unconfirmed, a profile write being waited for (an Edit Profile
/// save or an automatic write), not ready, not available, checking / not known, then the profile's state.
enum ProfileShieldedAddressDisplay {
    /// `starting` is the window from a tap that starts a change until the store writes or returns: the PIN and
    /// the fresh read. `savingProfile` is the opening's wait for an Edit Profile save of the scope's identity or for
    /// the scope's automatic write.
    static func make(store: ProfileShieldedAddressScopeState, read: ProfileShieldedAddressReadResult?,
                     confirmation: ProfileShieldedAddressConfirmation?, outcome: ProfileShieldedAddressOutcome?,
                     network: Network?, starting: Bool = false,
                     savingProfile: Bool = false) -> ProfileShieldedAddressDisplayState {
        // A profile write being waited for ranks below the holder's write and the mark, above every read.
        if savingProfile {
            switch store {
            case .idle, .writing(.automatic):
                return state(.updatingProfile, Texts.updatingProfile, progress: true, outcome: outcomeLine(outcome))
            case .writing(.holder), .unconfirmed:
                break
            }
        }
        let shown = shownState(store: store, read: read, confirmation: confirmation, outcome: outcome,
                               network: network)
        // While a change starts, the state stays with a spinner and offers nothing (OD-51); writing still wins.
        guard starting, store == .idle else { return shown }
        return ProfileShieldedAddressDisplayState(kind: shown.kind, status: shown.status, showsProgress: true,
                                                  shortForm: shown.shortForm, detailLines: shown.detailLines,
                                                  actions: [], disabledActions: [], outcomeLine: nil)
    }

    private static func shownState(store: ProfileShieldedAddressScopeState, read: ProfileShieldedAddressReadResult?,
                                   confirmation: ProfileShieldedAddressConfirmation?,
                                   outcome: ProfileShieldedAddressOutcome?,
                                   network: Network?) -> ProfileShieldedAddressDisplayState {
        let line = outcomeLine(outcome)
        switch store {
        case .writing(.holder):
            return state(.writing, Texts.writing, progress: true, outcome: nil)
        case .writing(.automatic):
            // Past the opening's wait the section shows what its read finds; an automatic write is never the
            // holder's «not confirmed yet».
            break
        case .unconfirmed:
            return state(.unconfirmed, Texts.unconfirmed, details: [Texts.unconfirmedDetail], actions: [.checkAgain],
                         outcome: line)
        case .idle:
            break
        }
        guard let read else { return state(.checking, Texts.checking, progress: true, outcome: line) }
        let reading: ShieldedAddressReading
        switch read {
        case .notReady: return state(.notReady, Texts.notReady, outcome: line)
        case .unsupported: return state(.notAvailable, Texts.notAvailable, outcome: line)
        case .notKnown: return notKnown(line)
        case .reading(let value): reading = value
        }
        return profileState(reading, confirmation: confirmation, outcome: line, network: network)
    }

    /// The profile's own state, once nothing ranked above it applies.
    private static func profileState(_ reading: ShieldedAddressReading,
                                     confirmation: ProfileShieldedAddressConfirmation?, outcome line: String?,
                                     network: Network?) -> ProfileShieldedAddressDisplayState {
        switch reading.address {
        case .none: return notPublished(reading, outcome: line)
        case .own: return published(reading, confirmation: confirmation, outcome: line)
        case .other(let bytes):
            guard let network,
                  let text = DashPayProfile.paymentAddressString(kind: .shielded, bytes: bytes, network: network),
                  let short = ProfileShieldedAddress.shortForm(text) else { return notKnown(line) }
            return another(reading, shortForm: short, confirmation: confirmation, outcome: line)
        }
    }

    private static func notPublished(_ reading: ShieldedAddressReading,
                                     outcome: String?) -> ProfileShieldedAddressDisplayState {
        var notice = Texts.notice
        if !reading.profileExists || !reading.hasOtherFields { notice.append(Texts.nothingElseOnProfile) }
        return state(.notPublished, Texts.notPublished, details: notice, actions: [.publish], outcome: outcome)
    }

    /// Published, with Remove's confirmation in place over it. While the address is the profile's only field,
    /// Remove is shown not usable with the reason, and no confirmation is shown.
    private static func published(_ reading: ShieldedAddressReading, confirmation: ProfileShieldedAddressConfirmation?,
                                  outcome: String?) -> ProfileShieldedAddressDisplayState {
        guard reading.hasOtherFields else {
            return state(.published, Texts.published, details: [Texts.onlyField], actions: [.remove],
                         disabled: [.remove], outcome: withoutOnlyField(outcome))
        }
        switch confirmation {
        case .some(.remove):
            return state(.published, Texts.published, details: Texts.confirmRemoveOwn,
                         actions: [.confirmRemove, .cancel], outcome: nil)
        case .some(.replace), .none:
            return state(.published, Texts.published, actions: [.remove], outcome: outcome)
        }
    }

    /// Another address, with Replace's or Remove's confirmation in place over it. While the address is the
    /// profile's only field, Remove is shown not usable with the reason and Replace stays usable.
    private static func another(_ reading: ShieldedAddressReading, shortForm: String,
                                confirmation: ProfileShieldedAddressConfirmation?,
                                outcome: String?) -> ProfileShieldedAddressDisplayState {
        switch confirmation {
        case .some(.replace):
            return state(.another, Texts.another, shortForm: shortForm, details: Texts.notice + Texts.confirmReplace,
                         actions: [.confirmReplace, .cancel], outcome: nil)
        case .some(.remove) where reading.hasOtherFields:
            return state(.another, Texts.another, shortForm: shortForm, details: Texts.confirmRemoveAnother,
                         actions: [.confirmRemove, .cancel], outcome: nil)
        case .some(.remove), .none:
            guard reading.hasOtherFields else {
                return state(.another, Texts.another, shortForm: shortForm,
                             details: [Texts.anotherExplanation, Texts.onlyField], actions: [.replace, .remove],
                             disabled: [.remove], outcome: withoutOnlyField(outcome))
            }
            return state(.another, Texts.another, shortForm: shortForm, details: [Texts.anotherExplanation],
                         actions: [.replace, .remove], outcome: outcome)
        }
    }

    /// The outcome line under a state that already shows the only-field reason: that reason is not repeated.
    private static func withoutOnlyField(_ line: String?) -> String? {
        line == Texts.onlyField ? nil : line
    }

    private static func notKnown(_ line: String?) -> ProfileShieldedAddressDisplayState {
        state(.notKnown, Texts.notKnown, actions: [.checkAgain], outcome: line)
    }

    private static func state(_ kind: ProfileShieldedAddressDisplayState.Kind, _ status: String, progress: Bool = false,
                              shortForm: String? = nil, details: [String] = [],
                              actions: [ProfileShieldedAddressSectionAction] = [],
                              disabled: Set<ProfileShieldedAddressSectionAction> = [],
                              outcome: String?) -> ProfileShieldedAddressDisplayState {
        ProfileShieldedAddressDisplayState(kind: kind, status: status, showsProgress: progress, shortForm: shortForm,
                                           detailLines: details, actions: actions, disabledActions: disabled,
                                           outcomeLine: outcome)
    }

    /// The line an ended change leaves under the state shown after it; nil when it leaves none.
    static func outcomeLine(_ outcome: ProfileShieldedAddressOutcome?) -> String? {
        switch outcome {
        case .none, .some(.confirmed), .some(.unconfirmed), .some(.cancelled): return nil
        case .some(.refusedCredits): return Texts.credits
        case .some(.refused): return Texts.refused
        case .some(.notSent(let reason)):
            switch reason {
            case .scopeChanged, .stateChanged: return Texts.changedMeanwhile
            case .couldNotCheck: return Texts.couldNotCheck
            case .onlyField: return Texts.onlyField
            case .anotherWriteInFlight: return Texts.anotherChange
            }
        }
    }

    enum Texts {
        static let title = String(localized: "Shielded address on profile", comment: "Profile shielded address")
        static let checking = String(localized: "Checking the profile…", comment: "Profile shielded address")
        static let notKnown = String(localized: "Not known yet", comment: "Profile shielded address")
        static let updatingProfile = String(localized: "Updating the profile…", comment: "Profile shielded address")
        static let notReady = String(localized: "Identity Shielded is not ready yet",
                                     comment: "Profile shielded address")
        static let notAvailable = String(localized: "Not available on this network yet",
                                         comment: "Profile shielded address")
        static let notPublished = String(localized: "Not published", comment: "Profile shielded address")
        static let published = String(localized: "Published", comment: "Profile shielded address")
        static let another = String(localized: "Another address is published", comment: "Profile shielded address")
        static let writing = String(localized: "Writing the change to the profile…",
                                    comment: "Profile shielded address")
        static let unconfirmed = String(localized: "Not confirmed yet", comment: "Profile shielded address")
        static let unconfirmedDetail = String(
            localized: "The change may have been applied. Check again before repeating it.",
            comment: "Profile shielded address")
        static let notice = [
            String(localized: "Anyone can see this address on your profile, but not the payments to it.",
                   comment: "Profile shielded address"),
            String(localized: "You won't see who paid you.", comment: "Profile shielded address"),
            String(localized: "Removing it later doesn't take it back from anyone who has already seen it.",
                   comment: "Profile shielded address"),
            String(localized: "Each change uses a small amount of your identity's credits.",
                   comment: "Profile shielded address"),
        ]
        static let nothingElseOnProfile = String(
            // swiftlint:disable:next line_length
            localized: "Your profile has nothing else on it yet, so you can remove the address later only after you add a display name.",
            comment: "Profile shielded address")
        static let confirmRemoveOwn = [
            String(localized: "Contacts will no longer see an address to pay you.",
                   comment: "Profile shielded address"),
            String(localized: "Payments sent to it can still arrive.", comment: "Profile shielded address"),
            String(localized: "The money on Identity Shielded stays.", comment: "Profile shielded address"),
        ]
        static let onlyField = String(
            localized: "A profile can't be left empty. Add a display name in Edit Profile first.",
            comment: "Profile shielded address")
        static let anotherExplanation = String(
            localized: "Payments to this address don't reach this identity's Identity Shielded.",
            comment: "Profile shielded address")
        static let confirmReplace = [
            String(localized: "Contacts who read your profile from now on will pay this identity's Identity Shielded.",
                   comment: "Profile shielded address"),
            String(localized: "Payments already sent to the previous address still go to that address.",
                   comment: "Profile shielded address"),
        ]
        static let confirmRemoveAnother = [
            String(localized: "Contacts will no longer see a shielded address on this profile.",
                   comment: "Profile shielded address"),
            String(localized: "Payments sent to that address still go to it.", comment: "Profile shielded address"),
            String(localized: "The money on Identity Shielded is not involved.", comment: "Profile shielded address"),
        ]
        static let changedMeanwhile = String(
            localized: "The wallet, the identity or the profile changed meanwhile. Nothing was sent.",
            comment: "Profile shielded address")
        static let couldNotCheck = String(localized: "The profile could not be checked. Nothing was sent.",
                                          comment: "Profile shielded address")
        static let credits = String(
            localized: "Your identity's credits don't cover this change. Add credits with Top Up on this screen.",
            comment: "Profile shielded address")
        static let refused = String(localized: "Dash Platform refused the change. Your profile was not changed.",
                                    comment: "Profile shielded address")
        static let anotherChange = String(localized: "Another profile change is being written. Nothing was sent.",
                                          comment: "Profile shielded address")
        static let publish = String(localized: "Publish", comment: "Profile shielded address")
        static let remove = String(localized: "Remove", comment: "Profile shielded address")
        static let replace = String(localized: "Replace", comment: "Profile shielded address")
        static let cancel = String(localized: "Cancel", comment: "Profile shielded address")
        static let checkAgain = String(localized: "Check again", comment: "Profile shielded address")
    }
}

/// One opening of the section: reads the profile on open and on Check again, holds the in-place step, and
/// hands a confirmed change to the store. It never writes by itself; reading paths make no write call.
@MainActor
final class ProfileShieldedAddressSectionViewModel: ObservableObject {
    @Published private(set) var display: ProfileShieldedAddressDisplayState
    /// Counts the changes this opening confirmed by a read back; the sheet reads the credits again on each.
    @Published private(set) var confirmedChanges = 0

    private let store: ProfileShieldedAddressStore
    private let reader: ProfileShieldedAddressStateReading
    private let clock: ProfileShieldedAddressClock

    /// The scope this opening reads and decides for; nil while the active identity's scope is not resolved.
    private var scope: IdentityShieldedScope?
    private var read: ProfileShieldedAddressReadResult?
    private var confirmation: ProfileShieldedAddressConfirmation?
    private var outcome: ProfileShieldedAddressOutcome?
    /// Counts reads; an answer of an older read is dropped.
    private var generation = 0
    private var isReading = false
    private var isExecuting = false
    /// The Edit Profile saves running now, by identity.
    private var editProfileSaves: [Identifier] = []
    /// True while this opening waits for a profile write of its scope before its read: an Edit Profile save of the
    /// scope's identity, or the scope's automatic write.
    private var waitingForWrite = false
    private var openedAt: Date?
    /// This opening is reported to the store as open, until `onDisappear` closes it.
    private var isReportedOpen = false {
        didSet { openReport.isOpen = isReportedOpen }
    }
    /// Closes an opening still reported when this model goes away without `onDisappear`, so the automatic
    /// publish does not wait on a My Profile that is no longer there.
    private let openReport: OpenReport
    /// The kind and the not-usable actions last logged, so a change of either is logged once.
    private var shown: (kind: ProfileShieldedAddressDisplayState.Kind,
                        disabled: Set<ProfileShieldedAddressSectionAction>)?
    private var subscriptions = Set<AnyCancellable>()

    init(store: ProfileShieldedAddressStore, reader: ProfileShieldedAddressStateReading,
         readiness: AnyPublisher<Void, Never>, clock: ProfileShieldedAddressClock? = nil,
         editProfileSaves: AnyPublisher<[Identifier], Never> = Just([]).eraseToAnyPublisher()) {
        self.store = store
        self.openReport = OpenReport(close: { [weak store] in store?.sectionClosed() })
        self.reader = reader
        self.clock = clock ?? SystemProfileShieldedAddressClock()
        display = ProfileShieldedAddressDisplay.make(store: .idle, read: nil, confirmation: nil, outcome: nil,
                                                     network: nil)
        store.$state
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
        // Taken at once, not on a later hop, so an opening right after `init` sees a save already running.
        editProfileSaves
            .sink { [weak self] saves in MainActor.assumeIsolated { self?.savesChanged(saves) } }
            .store(in: &subscriptions)
    }

    /// The section over the session's store, a reader of its own and Identity Shielded's state ticks.
    static func live() -> ProfileShieldedAddressSectionViewModel {
        let coordinator = PlatformAddressSyncCoordinator.shared
        return ProfileShieldedAddressSectionViewModel(
            store: coordinator.profileShieldedAddress,
            reader: PlatformAddressSyncCoordinator.liveProfileShieldedAddressReader(),
            readiness: coordinator.identityShielded.$state.map { _ in () }.eraseToAnyPublisher(),
            editProfileSaves: DWProfileUpdateCoordinator.shared.$editProfileSaves.eraseToAnyPublisher())
    }

    /// A new opening: with no step and no outcome from an earlier one, it reads, or first waits for a profile write
    /// of the scope that is still running.
    func onAppear() {
        if !isReportedOpen {
            isReportedOpen = true
            store.sectionOpened()
        }
        openedAt = clock.now
        shown = nil
        DWLogger.log("PROFILE-SHIELDED section opened")
        confirmation = nil
        outcome = nil
        if waitingForWrite { endWait(reason: "reopened") }
        startOpeningRead()
    }

    /// Forwards a tap of the section.
    func handle(_ action: ProfileShieldedAddressSectionAction) {
        switch action {
        case .publish: tapPublish()
        case .remove: tapRemove()
        case .replace: tapReplace()
        case .confirmRemove, .confirmReplace: confirm()
        case .cancel: cancel()
        case .checkAgain: checkAgain()
        }
    }

    /// Leaving My Profile drops the in-place step, ends a wait for a save (so nothing is read for this opening
    /// when the save ends) and ends the opening the store counts; nothing is written.
    func onDisappear() {
        if isReportedOpen {
            isReportedOpen = false
            store.sectionClosed()
        }
        confirmation = nil
        if waitingForWrite {
            endWait(reason: "closed")
            generation += 1
        }
        refresh()
    }

    func checkAgain() {
        guard display.isUsable(.checkAgain) else { return }
        confirmation = nil
        outcome = nil
        startRead(onCheckAgain: true)
    }

    /// Publish goes straight to the PIN: the notice is already on screen.
    func tapPublish() {
        guard display.isUsable(.publish) else { return }
        execute(.publish)
    }

    /// Remove shows its confirmation in place; a Remove shown not usable does nothing.
    func tapRemove() {
        guard display.isUsable(.remove) else { return }
        outcome = nil
        confirmation = .remove
        refresh()
    }

    func tapReplace() {
        guard display.isUsable(.replace) else { return }
        outcome = nil
        confirmation = .replace
        refresh()
    }

    func confirm() {
        switch confirmation {
        case .some(.remove) where display.isUsable(.confirmRemove): execute(.remove)
        case .some(.replace) where display.isUsable(.confirmReplace): execute(.replace)
        case .some(.remove), .some(.replace), .none: break
        }
    }

    func cancel() {
        confirmation = nil
        refresh()
    }

    // MARK: - Internals

    /// The opening's read, held while an Edit Profile save of the scope's identity (AC-11) or the scope's automatic
    /// write runs. No wait while the holder's write runs or the mark is held (AC-12): those states rank above it.
    private func startOpeningRead() {
        let next = store.scope
        guard writeHoldsRead(of: next) else {
            startRead(onCheckAgain: false)
            return
        }
        generation += 1
        let waitGeneration = generation
        scope = next
        read = nil
        isReading = false
        waitingForWrite = true
        if next.map({ store.state(for: $0) }) == .writing(.automatic) {
            DWLogger.log("PROFILE-SHIELDED section waits for an automatic write")
        } else {
            DWLogger.log("PROFILE-SHIELDED section waits for an Edit Profile save")
        }
        refresh()
        Task { @MainActor in
            await clock.sleep(seconds: ProfileShieldedAddressReader.timeLimit)
            guard waitingForWrite, waitGeneration == generation else { return }
            endWait(reason: "timedOut")
            read = .notKnown
            refresh()
        }
    }

    /// Whether a running Edit Profile save holds the read of `scope`: a save of its identity, or any save while the
    /// scope is not resolved (the save is of the active identity, which the scope is not yet).
    private func savesHoldRead(of scope: IdentityShieldedScope?) -> Bool {
        guard let scope else { return !editProfileSaves.isEmpty }
        return editProfileSaves.contains(scope.identityId)
    }

    /// Whether a running profile write holds the read of `scope`: its automatic write, or, while the store holds no
    /// write and no mark of it, an Edit Profile save.
    private func writeHoldsRead(of scope: IdentityShieldedScope?) -> Bool {
        switch scope.map({ store.state(for: $0) }) ?? .idle {
        case .writing(.automatic): return true
        case .idle: return savesHoldRead(of: scope)
        case .writing(.holder), .unconfirmed: return false
        }
    }

    private func savesChanged(_ saves: [Identifier]) {
        editProfileSaves = saves
        guard waitingForWrite, !writeHoldsRead(of: scope) else { return }
        endWait(reason: "saveEnded")
        startRead(onCheckAgain: false)
    }

    private func storeChanged() {
        guard waitingForWrite, !writeHoldsRead(of: scope) else {
            refresh()
            return
        }
        endWait(reason: "writeEnded")
        startRead(onCheckAgain: false)
    }

    private func endWait(reason: String) {
        waitingForWrite = false
        DWLogger.log("PROFILE-SHIELDED section wait ended reason=\(reason)")
    }

    private func startRead(onCheckAgain: Bool) {
        generation += 1
        let readGeneration = generation
        scope = store.scope
        read = nil
        refresh()
        guard let scope else {
            isReading = false
            read = .notReady
            refresh()
            return
        }
        isReading = true
        Task { @MainActor in
            let result = await reader.read(scope: scope)
            guard readGeneration == generation else { return }
            isReading = false
            store.endMark(scope: scope, read: result, onCheckAgain: onCheckAgain)
            read = result
            refresh()
        }
    }

    /// A new scope while My Profile is open: the in-place step is dropped and the new scope is read; another
    /// wallet, network or identity also drops the last outcome line, which belongs to the old one.
    private func scopeChanged() {
        guard openedAt != nil, store.scope != scope else { return }
        if store.scope.map(ProfileShieldedAddressScopeKey.init) != scope.map(ProfileShieldedAddressScopeKey.init) {
            outcome = nil
        }
        confirmation = nil
        if waitingForWrite { endWait(reason: "scopeChanged") }
        startOpeningRead()
    }

    /// While the section says «not ready», each readiness tick of the scope owner reads by itself.
    private func readinessTick() {
        guard read == .notReady, !isReading, !isExecuting, openedAt != nil else { return }
        startRead(onCheckAgain: false)
    }

    private func execute(_ action: ProfileShieldedAddressAction) {
        guard !isExecuting, let scope, let decided = read?.reading else { return }
        isExecuting = true
        confirmation = nil
        outcome = nil
        refresh()
        let intent = ProfileShieldedAddressIntent(action: action, scope: scope, decided: decided)
        Task { @MainActor in
            let execution = await store.execute(intent)
            isExecuting = false
            outcome = execution.outcome
            if let fresh = execution.read {
                // The store's read is the newest: a read the section still runs is dropped.
                generation += 1
                isReading = false
                self.scope = store.scope
                read = fresh
            } else if read == nil, !isReading {
                // Nothing to show and nothing being read: read the current scope again.
                startRead(onCheckAgain: false)
            }
            switch execution.outcome {
            case .confirmed: confirmedChanges += 1
            case .unconfirmed, .refusedCredits, .refused, .notSent, .cancelled: break
            }
            refresh()
        }
    }

    private func refresh() {
        let storeState = scope.map { store.state(for: $0) } ?? .idle
        let next = ProfileShieldedAddressDisplay.make(store: storeState, read: read, confirmation: confirmation,
                                                      outcome: outcome,
                                                      network: scope.flatMap(ProfileShieldedAddressReader.network(of:)),
                                                      starting: isExecuting, savingProfile: waitingForWrite)
        if next.kind != shown?.kind || next.disabledActions != shown?.disabled, let openedAt {
            shown = (next.kind, next.disabledActions)
            let elapsed = String(format: "%.1f", clock.now.timeIntervalSince(openedAt))
            let remove = next.disabledActions.contains(.remove) ? " remove=notUsable reason=onlyField" : ""
            DWLogger.log("PROFILE-SHIELDED section shows kind=\(Self.name(next.kind))\(remove) elapsed=\(elapsed)s")
        }
        display = next
    }

    private static func name(_ kind: ProfileShieldedAddressDisplayState.Kind) -> String {
        switch kind {
        case .writing: "writing"
        case .unconfirmed: "unconfirmed"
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

/// One My Profile opening as the store counts it; dropped while still open, it closes the opening on the main actor.
private final class OpenReport {
    var isOpen = false
    private let close: @MainActor () -> Void

    init(close: @escaping @MainActor () -> Void) {
        self.close = close
    }

    deinit {
        guard isOpen else { return }
        let close = close
        Task { @MainActor in close() }
    }
}
