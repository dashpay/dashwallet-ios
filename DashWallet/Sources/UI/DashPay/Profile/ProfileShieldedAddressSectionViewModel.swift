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
            // An address of Identity Shielded's own account that is not its default one still pays it (OD-22).
            let explanation = reading.isOwnAccountAddress ? Texts.ownAccountExplanation : Texts.anotherExplanation
            guard reading.hasOtherFields else {
                return state(.another, Texts.another, shortForm: shortForm,
                             details: [explanation, Texts.onlyField], actions: [.replace, .remove],
                             disabled: [.remove], outcome: withoutOnlyField(outcome))
            }
            return state(.another, Texts.another, shortForm: shortForm, details: [explanation],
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
            case .notDelivered: return Texts.notDelivered
            }
        }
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
        static let notPublished = String(localized: "Not published", comment: "DashPay › My profile › Shielded address on profile: status, an adjective: the profile shows no shielded address.")
        static let published = String(localized: "Published", comment: "DashPay › My profile › Shielded address on profile: status, an adjective: the profile shows this identity's shielded address.")
        static let another = String(localized: "Another address is published", comment: "DashPay › My profile › Shielded address on profile: status: the profile shows a shielded address that is not this identity's main one; a short form of it is shown under the status.")
        static let writing = String(localized: "Writing the change to the profile…",
                                    comment: "DashPay › My profile › Shielded address on profile: status while publishing, replacing or removing the address is being written to Dash Platform.")
        static let unconfirmed = String(localized: "Not confirmed yet", comment: "DashPay › My profile › Shielded address on profile: status after a change was sent but Dash Platform has not confirmed whether it was applied.")
        static let unconfirmedDetail = String(
            localized: "The change may have been applied. Check again before repeating it.",
            comment: "DashPay › My profile › Shielded address on profile: explanation under «Not confirmed yet»: the change may already be on the profile. Check again is the name of a button.")
        static let notice = [
            String(localized: "Anyone can see this address on your profile, but not the payments to it.",
                   comment: "DashPay › My profile › Shielded address on profile: note before publishing or replacing the address: the address is public on the profile, the payments to it stay private."),
            String(localized: "You won't see who paid you.", comment: "DashPay › My profile › Shielded address on profile: note before publishing or replacing the address: a payment to the shielded address does not show who sent it."),
            String(localized: "Removing it later doesn't take it back from anyone who has already seen it.",
                   comment: "DashPay › My profile › Shielded address on profile: note before publishing or replacing the address: removing the address later does not hide it from people who already read it."),
            String(localized: "Each change uses a small amount of your identity's credits.",
                   comment: "DashPay › My profile › Shielded address on profile: note before publishing or replacing the address: each publish, replace or remove pays a small fee from the identity's credits (its Dash Platform balance)."),
        ]
        static let nothingElseOnProfile = String(
            // swiftlint:disable:next line_length
            localized: "Your profile has nothing else on it yet, so you can remove the address later only after you add a display name.",
            comment: "DashPay › My profile › Shielded address on profile: note under «Not published» when the profile has no display name or other field: a profile cannot be left empty, so removing the address later needs a display name first.")
        static let confirmRemoveOwn = [
            String(localized: "Contacts will no longer see a shielded address on this profile.",
                   comment: "DashPay › My profile › Shielded address on profile: confirmation shown after tapping Remove: once removed, the profile shows no shielded address to contacts."),
            String(localized: "Payments sent to it can still arrive.", comment: "DashPay › My profile › Shielded address on profile: confirmation shown after tapping Remove on this identity's own address: anyone who already has the address can still pay it, and those payments still reach Identity Shielded."),
            String(localized: "The money on Identity Shielded stays.", comment: "DashPay › My profile › Shielded address on profile: confirmation shown after tapping Remove on this identity's own address: the Identity Shielded balance (a product name) is not affected."),
        ]
        static let onlyField = String(
            localized: "A profile can't be left empty. Add a display name in Edit Profile first.",
            comment: "DashPay › My profile › Shielded address on profile: reason Remove cannot be used, also the message after it was refused: the address is the profile's only field. Edit Profile is the name of a screen.")
        static let anotherExplanation = String(
            localized: "Payments to this address don't reach this identity's Identity Shielded.",
            comment: "DashPay › My profile › Shielded address on profile: explanation under «Another address is published»: the address shown does not pay this identity's Identity Shielded balance (a product name).")
        static let ownAccountExplanation = String(
            localized: "This address also pays Identity Shielded, but it is not its main address. Replace publishes the main one.",
            comment: "DashPay › My profile › Shielded address on profile: explanation under «Another address is published» when the address is one of this identity's shielded addresses but not its main one. Replace is the name of a button.")
        static let confirmReplace = [
            String(localized: "Contacts who read your profile from now on will pay this identity's Identity Shielded.",
                   comment: "DashPay › My profile › Shielded address on profile: confirmation shown after tapping Replace: from now on, contacts pay this identity's Identity Shielded balance (a product name)."),
            String(localized: "Payments already sent to the previous address still go to that address.",
                   comment: "DashPay › My profile › Shielded address on profile: confirmation shown after tapping Replace: payments already sent to the replaced address are not redirected."),
        ]
        static let confirmRemoveAnother = [
            String(localized: "Contacts will no longer see a shielded address on this profile.",
                   comment: "DashPay › My profile › Shielded address on profile: confirmation shown after tapping Remove: once removed, the profile shows no shielded address to contacts."),
            String(localized: "Payments sent to that address still go to it.", comment: "DashPay › My profile › Shielded address on profile: confirmation shown after tapping Remove on an address that is not this identity's: payments sent to that address keep going to it."),
            String(localized: "The money on Identity Shielded is not involved.", comment: "DashPay › My profile › Shielded address on profile: confirmation shown after tapping Remove on an address that is not this identity's: the Identity Shielded balance (a product name) is not affected."),
        ]
        static let changedMeanwhile = String(
            localized: "The wallet, the identity or the profile changed meanwhile. Nothing was sent.",
            comment: "DashPay › My profile › Shielded address on profile: message after a change was stopped because the wallet, the identity or the profile changed before it was sent.")
        static let couldNotCheck = String(localized: "The profile could not be checked. Nothing was sent.",
                                          comment: "DashPay › My profile › Shielded address on profile: message after a change was stopped because the profile could not be read before sending it.")
        static let credits = String(
            localized: "Your identity's credits don't cover this change. Add credits with Top Up on this screen.",
            comment: "DashPay › My profile › Shielded address on profile: message when a change was refused because the identity's credits (its Dash Platform balance) do not pay its fee. Top Up is the name of a button on this screen.")
        static let refused = String(localized: "Dash Platform refused the change. Your profile was not changed.",
                                    comment: "DashPay › My profile › Shielded address on profile: message when Dash Platform rejected the change and the profile stayed as it was.")
        static let anotherChange = String(localized: "Another profile change is being written. Nothing was sent.",
                                          comment: "DashPay › My profile › Shielded address on profile: message after a change was stopped because another change to the profile was still being written.")
        static let notDelivered = String(localized: "The wallet could not send the change. Nothing was sent.",
                                         comment: "DashPay › My profile › Shielded address on profile: message when the wallet could not send the change to Dash Platform.")
        static let publish = String(localized: "Publish", comment: "DashPay › My profile › Shielded address on profile: button, a verb: put this identity's shielded address on the profile.")
        static let remove = String(localized: "Remove", comment: "DashPay › My profile › Shielded address on profile: button, a verb: take the shielded address off the profile; the same button confirms it.")
        static let replace = String(localized: "Replace", comment: "DashPay › My profile › Shielded address on profile: button, a verb: show this identity's main shielded address on the profile instead of the one there; the same button confirms it.")
        static let cancel = String(localized: "Cancel", comment: "DashPay › My profile › Shielded address on profile: button, a verb: close the confirmation without changing the profile.")
        static let checkAgain = String(localized: "Check again", comment: "DashPay › My profile › Shielded address on profile: button, a verb: read the profile from Dash Platform again.")
    }
}

/// One opening of the section: reads the profile on open and on Check again, holds the in-place step, and
/// hands a confirmed change to the store. It never writes by itself; reading paths make no write call.
@MainActor
final class ProfileShieldedAddressSectionViewModel: ObservableObject {
    @Published private(set) var display: ProfileShieldedAddressDisplayState
    /// Counts the changes the SDK wrote while this opening exists, whichever opening ran them (each is paid from
    /// the identity's credits); the sheet reads the credits again on each (AC-02).
    @Published private(set) var confirmedChanges = 0

    private let store: ProfileShieldedAddressStore
    private let reader: ProfileShieldedAddressStateReading
    private let clock: ProfileShieldedAddressClock

    /// The scope this opening reads and decides for; nil while the active identity's scope is not resolved.
    private var scope: IdentityShieldedScope?
    private var read: ProfileShieldedAddressReadResult? {
        didSet {
            // A read the section did not take from the profile (none yet, a wait's limit) is current for no count.
            readStamp = nil
            // An in-place step belongs to the read it was shown over (AC-12): another read drops it.
            confirmation = nil
        }
    }
    /// The store's change count the shown read is current for; nil for a read not taken from the profile. Another
    /// count means the store's write or mark changed since: the section reads again.
    private var readStamp: UInt64?
    private var confirmation: ProfileShieldedAddressConfirmation?
    private var outcome: ProfileShieldedAddressOutcome?
    /// The store's session the outcome line belongs to; the line is shown only while that session lasts.
    private var outcomeSession: UInt64 = 0
    /// Counts reads and waits; an answer of an older read is dropped.
    private var generation = 0
    /// What the section's reading does now: nothing, a wait for an Edit Profile save of its scope's identity
    /// (AC-11), or one read of a kind fixed when it was sent. At most one read runs.
    private var phase: ReadPhase = .idle
    private var isExecuting = false
    /// The Edit Profile saves running now, by identity.
    private var editProfileSaves: [Identifier] = []
    /// Counts waits; the time limit of an older wait is dropped. Reads do not move it, so a read or a write that
    /// ends during the wait leaves its time limit running.
    private var waitCount = 0
    /// When this opening's waits for a save end at the latest: set by its first wait, kept by a wait that a scope
    /// change restarts, so one opening waits at most the time limit in all (owner, 2026-12-19).
    private var waitDeadline: Date?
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
        // One opening at a time: a second appearance while My Profile stays open restarts nothing (its deadline,
        // outcome line and in-place step stay).
        guard openedAt == nil else { return }
        openedAt = clock.now
        waitDeadline = nil
        shown = nil
        DWLogger.log("PROFILE-SHIELDED section opened")
        confirmation = nil
        outcome = nil
        requestRead(.opening)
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
        switch phase {
        case .waiting:
            endWait(reason: "closed")
            generation += 1
        case let .reading(kind, _):
            // The read runs on (a read writes nothing); a tap queued on it no longer asks for a read of its own.
            phase = .reading(kind: kind, queuedTap: false)
        case .idle:
            break
        }
        openedAt = nil
        refresh()
    }

    func checkAgain() {
        guard display.isUsable(.checkAgain) else { return }
        confirmation = nil
        outcome = nil
        requestRead(.checkAgain)
        // A tap the running Check again answers still drops the outcome line and the step.
        refresh()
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

    /// Why the section reads. Every read and every wait for a save starts from `requestRead` with one of these.
    enum ReadCause: Equatable {
        case opening, scopeChanged, tick, stale, executionEnd, saveEnded, checkAgain
    }

    /// The kind of a read, fixed when it is sent: only a Check again ends the mark on a state other than its target.
    enum ReadKind: Equatable {
        case automatic, checkAgain
    }

    enum ReadPhase: Equatable {
        case idle
        case waiting(id: Int)
        /// `queuedTap`: Check again was tapped during this automatic read; one Check again read follows its answer.
        case reading(kind: ReadKind, queuedTap: Bool)
    }

    /// The opening's budget for waiting for Edit Profile saves: one limit per opening, from its first wait.
    enum SaveWaitBudget: Equatable {
        case unset
        case left(TimeInterval)
        case spent
    }

    enum ReadDecision: Equatable {
        case wait(TimeInterval)
        case read(ReadKind)
        case queueTap
        case ignore
    }

    /// What a cause does in a phase. An automatic read waits for the scope's automatic write, or for a running save
    /// of the scope's identity while the store is idle, and only while the opening's budget is not spent; with the
    /// budget spent it reads at once, as Check again reads during a save (screens.md:87): only a live wait's timer
    /// shows «not known» without a read.
    static func decide(_ cause: ReadCause, phase: ReadPhase, budget: SaveWaitBudget, saveHolds: Bool,
                       storeIdle: Bool, automaticWriting: Bool = false) -> ReadDecision {
        let automatic = automaticDecision(budget: budget, waits: automaticWriting || (storeIdle && saveHolds))
        switch cause {
        case .opening, .scopeChanged:
            // A restart replaces whatever runs: an older read's answer and an older wait's timer are dropped.
            return automatic
        case .checkAgain:
            return tapDecision(phase: phase)
        case .tick, .stale, .executionEnd:
            // A change may have ended because a save held the profile write slot: it waits as any automatic read.
            return phase == .idle ? automatic : .ignore
        case .saveEnded:
            switch phase {
            case .waiting: return .read(.automatic)
            case .idle, .reading: return .ignore
            }
        }
    }

    /// A Check again: a read of its own after any wait, queued on an automatic read, ignored on a Check again read.
    private static func tapDecision(phase: ReadPhase) -> ReadDecision {
        switch phase {
        case .idle, .waiting: .read(.checkAgain)
        case .reading(kind: .automatic, queuedTap: _): .queueTap
        case .reading(kind: .checkAgain, queuedTap: _): .ignore
        }
    }

    /// An automatic read: a wait for the save while `waits` and the budget is not spent, otherwise a read.
    private static func automaticDecision(budget: SaveWaitBudget, waits: Bool) -> ReadDecision {
        let seconds: TimeInterval
        switch budget {
        case .unset: seconds = ProfileShieldedAddressReader.timeLimit
        case .left(let left): seconds = left
        case .spent: return .read(.automatic)
        }
        return waits ? .wait(seconds) : .read(.automatic)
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
        let storeState = next.map { store.state(for: $0) } ?? .idle
        let decision = Self.decide(cause, phase: phase, budget: budget, saveHolds: savesHoldRead(of: next),
                                   storeIdle: storeState == .idle, automaticWriting: storeState == .writing(.automatic))
        switch decision {
        case .ignore:
            return
        case .queueTap:
            if case let .reading(kind, _) = phase { phase = .reading(kind: kind, queuedTap: true) }
            refresh()
        case .wait(let seconds):
            startWait(seconds: seconds, scope: next)
        case .read(let kind):
            if case .waiting = phase {
                endWait(reason: Self.name(cause))
                // A Check again during a wait spends the opening's budget: no later read waits again.
                if kind == .checkAgain { waitDeadline = clock.now }
            }
            startRead(kind)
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
        if next.map({ store.state(for: $0) }) == .writing(.automatic) {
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
        }
        refresh()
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
        guard case .waiting = phase, !writeHoldsRead(of: scope) else { return }
        requestRead(.saveEnded)
    }

    private func endWait(reason: String) {
        phase = .idle
        DWLogger.log("PROFILE-SHIELDED section wait ended reason=\(reason)")
    }

    private func startRead(_ kind: ReadKind) {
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
        phase = .reading(kind: kind, queuedTap: false)
        Task { @MainActor in
            let result = await reader.read(scope: scope)
            finishRead(result, kind: kind, scope: scope, stamp: stamp, generation: readGeneration)
        }
    }

    /// The only caller of `endMark`: with the read's kind as it was sent (AC-12).
    private func finishRead(_ result: ProfileShieldedAddressReadResult, kind: ReadKind, scope: IdentityShieldedScope,
                            stamp: UInt64, generation readGeneration: Int) {
        guard readGeneration == generation, case let .reading(_, queuedTap) = phase else { return }
        phase = .idle
        let beforeEnd = store.changeCount
        store.endMark(scope: scope, read: result, onCheckAgain: kind == .checkAgain)
        read = result
        // Current for the count at its start; the end of the mark this read made itself changes nothing it shows.
        readStamp = beforeEnd == stamp ? store.changeCount : stamp
        refresh()
        // A Check again tapped during this read gets a read sent after the tap, while it is still to be answered and
        // only for the scope it was tapped on: a scope change not yet handled drops it.
        let sameScope = store.scope.map(ProfileShieldedAddressScopeKey.init) == ProfileShieldedAddressScopeKey(scope)
        if queuedTap, openedAt != nil, sameScope, display.isUsable(.checkAgain) {
            requestRead(.checkAgain)
            return
        }
        readAgainIfStale()
    }

    /// A new scope while My Profile is open: the in-place step is dropped and the new scope is read. The last
    /// outcome line stays while its session lasts (a scope only not known for a while keeps it).
    private func scopeChanged() {
        guard openedAt != nil, store.scope != scope else { return }
        confirmation = nil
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

    /// The shown read predates a change of the store's write or mark (another opening's change ended, another
    /// opening's read ended the mark, a session ended): it is not the current state (AC-12), so the scope is read
    /// again — unless a read, a wait or this opening's own change runs.
    private func readAgainIfStale() {
        guard openedAt != nil, !isExecuting, phase == .idle,
              let readStamp, readStamp != store.changeCount else { return }
        requestRead(.stale)
    }

    /// While the section says «not ready», each readiness tick of the scope owner reads by itself.
    private func readinessTick() {
        guard read == .notReady, phase == .idle, !isExecuting, openedAt != nil else { return }
        requestRead(.tick)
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
            // The outcome line belongs to the execution's session and is shown while it lasts. The read is of
            // the change's scope and session: shown only while both last; otherwise the section reads itself.
            outcome = execution.outcome
            outcomeSession = execution.session
            let sameScope = store.scope.map(ProfileShieldedAddressScopeKey.init)
                == ProfileShieldedAddressScopeKey(intent.scope)
            if let fresh = execution.read, sameScope, execution.session == store.sessionId {
                // The store's read is the newest: a read the section still runs is dropped.
                generation += 1
                if case .reading = phase { phase = .idle }
                self.scope = store.scope
                read = fresh
                readStamp = execution.readStamp
            } else if read != nil, readStamp == execution.startStamp, let own = execution.ownStamp {
                // Every change of the store since this opening's read was this change's own: a mark now shows over
                // the read. Anything else that changed the store meanwhile (a session end included) leaves it stale.
                readStamp = own
            } else if read == nil, openedAt != nil {
                // Nothing to show while open: read the current scope again, unless a read or a wait for a save runs.
                // A closed opening starts nothing, so no wait outlives it.
                requestRead(.executionEnd)
            }
            refresh()
            // A change that ended without a read of its own (a session ended, another write held the store) leaves
            // the read from before it: read again when the store changed since.
            readAgainIfStale()
        }
    }

    private func refresh() {
        let storeState = scope.map { store.state(for: $0) } ?? .idle
        let next = ProfileShieldedAddressDisplay.make(store: storeState, read: read, confirmation: confirmation,
                                                      outcome: outcomeSession == store.sessionId ? outcome : nil,
                                                      network: scope.flatMap(ProfileShieldedAddressReader.network(of:)),
                                                      starting: isExecuting, savingProfile: isWaiting)
        if next.kind != shown?.kind || next.disabledActions != shown?.disabled, let openedAt {
            shown = (next.kind, next.disabledActions)
            let elapsed = String(format: "%.1f", clock.now.timeIntervalSince(openedAt))
            let remove = next.disabledActions.contains(.remove) ? " remove=notUsable reason=onlyField" : ""
            DWLogger.log("PROFILE-SHIELDED section shows kind=\(Self.name(next.kind))\(remove) elapsed=\(elapsed)s")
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
        case .executionEnd: "executionEnd"
        case .saveEnded: "saveEnded"
        case .checkAgain: "checkAgain"
        }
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
