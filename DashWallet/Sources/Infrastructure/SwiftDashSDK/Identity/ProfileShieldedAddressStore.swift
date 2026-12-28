//
//  ProfileShieldedAddressStore.swift
//  DashWallet
//
//  Session-scoped store of the profile's shielded-address change (ADR-0002):
//  runs one confirmed change (PIN, scope compare, fresh read, write, read
//  back) or one automatic publish (the same without the PIN), counts the
//  openings of My Profile, and holds «being written» and the «sent, not confirmed» mark for
//  the wallet, network and identity it was sent for. Owned by
//  `PlatformAddressSyncCoordinator`, which sets its scope on the line that
//  sets Identity Shielded's. The session of a change ends only at a relaunch,
//  a wipe, a network switch or another active identity (AC-12, OD-23); a scope
//  that is only not known for a while (a runtime stop and start) keeps it.
//  It never repeats a change by itself.
//

import Combine
import Foundation
import SwiftDashSDK

/// The wallet, network and identity a change and its mark belong to; the SDK manager is not part of it.
struct ProfileShieldedAddressScopeKey: Equatable {
    let walletId: Data
    let network: String
    let identityId: Data

    init(_ scope: IdentityShieldedScope) {
        self.init(walletId: scope.walletId, network: scope.network, identityId: scope.identityId)
    }

    init(walletId: Data, network: String, identityId: Data) {
        self.walletId = walletId
        self.network = network
        self.identityId = identityId
    }
}

enum ProfileShieldedAddressStoreState: Equatable {
    case idle
    case writing(ProfileShieldedAddressScopeKey, ProfileShieldedAddressWriteKind)
    /// «Sent, not confirmed»: the change aimed at `target` and its outcome is not known.
    case unconfirmed(ProfileShieldedAddressScopeKey, target: ShieldedAddressReading.Address)
}

/// What the store holds for one scope.
enum ProfileShieldedAddressScopeState: Equatable {
    case idle
    /// A write of the scope is in flight: the holder's confirmed action or the app's automatic publish.
    case writing(ProfileShieldedAddressWriteKind)
    case unconfirmed(target: ShieldedAddressReading.Address)
}

/// How a change ended, with the state read for the section after it (nil when nothing was read), and the
/// session it belongs to: the session it started in, or for «the scope changed, nothing was sent» the session
/// current when it ended (that line is about what the holder sees now).
struct ProfileShieldedAddressExecution: Equatable {
    let outcome: ProfileShieldedAddressOutcome
    let read: ProfileShieldedAddressReadResult?
    var session: UInt64 = 0
    /// The store's change count the read is current for (`ProfileShieldedAddressStore.changeCount`).
    var readStamp: UInt64 = 0
    /// The change count when the change started, and the count after it when every change since was its own
    /// (nil when anything else changed the write or mark meanwhile, a session end included). A read current at
    /// the start count is still current at `ownStamp`.
    var startStamp: UInt64 = 0
    var ownStamp: UInt64?
}

/// The reads the store makes: the fresh read after the PIN, the read again after a refusal and the read back.
@MainActor
protocol ProfileShieldedAddressStateReading: AnyObject {
    func read(scope: IdentityShieldedScope) async -> ProfileShieldedAddressReadResult
    func defaultAddress(scope: IdentityShieldedScope) -> Data?
    /// A write of the scope's shielded address ended that may have changed the profile.
    func profileWriteEnded(scope: IdentityShieldedScope)
}

/// The PIN or biometric check; throws when it is cancelled or fails.
@MainActor
protocol ProfileShieldedAddressAuthorizing: AnyObject {
    func authorize() async throws
}

extension DWIdentityAuthorizer: ProfileShieldedAddressAuthorizing {}

@MainActor
final class ProfileShieldedAddressStore: ObservableObject {
    @Published private(set) var state: ProfileShieldedAddressStoreState = .idle {
        didSet { if state != oldValue { changeCount &+= 1 } }
    }
    /// Counts every change of the write or mark state and every end of a session. A read is current while the
    /// count is the one it was taken at: a section that sees another count reads again.
    @Published private(set) var changeCount: UInt64 = 0
    /// Counts the changes after which the identity's credits are worth reading again — written, not confirmed, or
    /// refused (a refusal for credits included: it says they are short) — whichever My Profile opening ran them.
    /// Its one use is that re-read; a re-read when nothing was paid changes nothing.
    @Published private(set) var writtenChanges: UInt64 = 0
    /// The count after the running change's own last change; it stops following once anything else changed.
    private var ownExpected: UInt64?
    /// The session's scope, set by the scope owner; the section follows it while My Profile is open.
    @Published private(set) var scope: IdentityShieldedScope? {
        didSet { if scope != oldValue { scopeEpoch &+= 1 } }
    }
    /// Moves on every unequal scope (another one, none, back again) and every ended session; never on an equal one.
    private(set) var scopeEpoch: UInt64 = 0
    /// The session of a change: bumped when it ends — another decided wallet, network or identity (or a decided
    /// «no active identity»), a wipe, a network switch. A scope only not known for a while keeps it. A change's
    /// outcome and mark belong to the session they started in.
    @Published private(set) var sessionId: UInt64 = 0
    /// The last decided scope's wallet, network and identity; nil after a decided «no active identity».
    private var sessionKey: ProfileShieldedAddressScopeKey?
    /// Whether the scope owner decided a scope yet in this run.
    private var hasDecidedScope = false

    /// What the scope owner last decided: nothing yet in this run, no active identity, or an identity of a wallet on
    /// a network. A scope only not known for a while (`scopeUnresolved`) keeps the last decision.
    enum DecidedScope: Equatable {
        case notYet
        case noIdentity
        case identity(ProfileShieldedAddressScopeKey)
    }

    var decidedScope: DecidedScope {
        guard hasDecidedScope else { return .notYet }
        return sessionKey.map(DecidedScope.identity) ?? .noIdentity
    }
    /// Whether a My Profile section is open; the automatic publish waits while it is.
    @Published private(set) var isProfileOpen = false

    private var openSections = 0

    private let reader: ProfileShieldedAddressStateReading
    private let authorizer: ProfileShieldedAddressAuthorizing
    private let writer: DWShieldedAddressProfileWriting

    init(reader: ProfileShieldedAddressStateReading, authorizer: ProfileShieldedAddressAuthorizing,
         writer: DWShieldedAddressProfileWriting) {
        self.reader = reader
        self.authorizer = authorizer
        self.writer = writer
    }

    /// The scope owner decided the scope: another wallet, network or identity than the change's, or a decided
    /// «no active identity» (nil), ends the session of the change — the mark is dropped and a running write is
    /// no longer shown (its late outcome is logged and dropped). The change's own wallet, network and identity
    /// keep both, whatever SDK manager the scope now has.
    func setScope(_ newScope: IdentityShieldedScope?) {
        hasDecidedScope = true
        scope = newScope
        let newKey = newScope.map(ProfileShieldedAddressScopeKey.init)
        guard newKey != sessionKey else { return }
        sessionKey = newKey
        endSession(reason: newScope == nil ? "noIdentity" : "scope")
    }

    /// The scope is not known for a while (a runtime stop, inputs missing): nothing is offered for it, and the
    /// change's session goes on — the same wallet, network and identity coming back shows it again.
    func scopeUnresolved() {
        scope = nil
    }

    /// Ends the session of the change — a wipe or a network switch, even when the same scope comes back: the mark
    /// is dropped, and a running write's late outcome belongs to no session shown.
    func endSession(reason: String) {
        sessionId &+= 1
        scopeEpoch &+= 1
        changeCount &+= 1
        switch state {
        case .idle: return
        case .writing, .unconfirmed:
            DWLogger.log("PROFILE-SHIELDED session ended reason=\(reason), mark dropped")
            state = .idle
        }
    }

    /// What the store holds for `scope`; never another identity's write or mark.
    func state(for scope: IdentityShieldedScope) -> ProfileShieldedAddressScopeState {
        let key = ProfileShieldedAddressScopeKey(scope)
        switch state {
        case .idle: return .idle
        case let .writing(writingKey, kind): return writingKey == key ? .writing(kind) : .idle
        case let .unconfirmed(markKey, target): return markKey == key ? .unconfirmed(target: target) : .idle
        }
    }

    /// Ends the mark of `scope` when `read` shows its target, or, on Check again, any other state read. A
    /// failed read, a read on opening that shows another state, or a read that is not a reading keeps it.
    func endMark(scope: IdentityShieldedScope, read: ProfileShieldedAddressReadResult, onCheckAgain: Bool) {
        guard case let .unconfirmed(key, target) = state, key == ProfileShieldedAddressScopeKey(scope) else {
            return
        }
        let reading: ShieldedAddressReading
        switch read {
        case .reading(let value): reading = value
        case .unsupported, .notReady, .notKnown: return
        }
        let showsTarget = reading.address == target
        guard showsTarget || onCheckAgain else { return }
        DWLogger.log("PROFILE-SHIELDED mark ended shows=\(showsTarget ? "target" : "other")")
        state = .idle
    }

    /// Runs one of the running change's own changes of the write or mark: the count it is followed by moves along
    /// only while nothing else changed them since.
    private func ownChange(_ change: () -> Void) {
        let clean = ownExpected == changeCount
        change()
        if clean { ownExpected = changeCount }
    }

    /// Records a write in flight for `scope`; false while another write is held.
    func beginWriting(scope: IdentityShieldedScope, kind: ProfileShieldedAddressWriteKind) -> Bool {
        switch state {
        case .writing: return false
        case .idle, .unconfirmed: break
        }
        state = .writing(ProfileShieldedAddressScopeKey(scope), kind)
        return true
    }

    /// A My Profile section opened; each opening is closed by one `sectionClosed()`.
    func sectionOpened() {
        openSections += 1
        isProfileOpen = true
    }

    func sectionClosed() {
        openSections = max(0, openSections - 1)
        isProfileOpen = openSections > 0
    }

    /// Sets the «sent, not confirmed» mark of `scope`: the change aimed at `target` and its outcome is not known.
    func setUnconfirmed(scope: IdentityShieldedScope, target: ShieldedAddressReading.Address) {
        state = .unconfirmed(ProfileShieldedAddressScopeKey(scope), target: target)
    }

    /// Runs one confirmed change at most once. Refused while a change is being written, and without a current
    /// scope of the intent's wallet, network and identity (nothing asked, nothing written). Then the PIN or
    /// biometric check; then, after it, the guard of AC-08: the same scope, manager included, and a fresh read
    /// that shows the decided shielded-address state (Remove also needs another field on the profile). Then
    /// the write, classified: a stop before it is `notSent`, Platform's certain refusal is `refused` /
    /// `refusedCredits`, both with the state read again; any other error, or a read back that does not show
    /// the target, sets the mark and is `unconfirmed`. Nothing is ever retried.
    func execute(_ intent: ProfileShieldedAddressIntent) async -> ProfileShieldedAddressExecution {
        let started = sessionId
        let startCount = changeCount
        var execution = await run(intent, session: started)
        execution.startStamp = startCount
        execution.session = execution.outcome == .notSent(.scopeChanged) ? sessionId : started
        if execution.read == nil { execution.readStamp = changeCount }
        return execution
    }

    private func run(_ intent: ProfileShieldedAddressIntent, session started: UInt64)
        async -> ProfileShieldedAddressExecution {
        let action = Self.name(intent.action)
        switch state {
        case .writing:
            DWLogger.log("PROFILE-SHIELDED \(action) refused reason=writing")
            return ProfileShieldedAddressExecution(outcome: .notSent(.anotherWriteInFlight), read: nil)
        case .idle, .unconfirmed:
            break
        }
        guard let current = scope,
              ProfileShieldedAddressScopeKey(current) == ProfileShieldedAddressScopeKey(intent.scope) else {
            DWLogger.log("PROFILE-SHIELDED \(action) refused reason=scope")
            return ProfileShieldedAddressExecution(outcome: .notSent(.scopeChanged), read: nil)
        }
        DWLogger.log("PROFILE-SHIELDED \(action) intent")
        // The profile write slot from here, before the PIN, until the change ended: Edit Profile's Save is
        // refused meanwhile, and a running Edit Profile save refuses this change before anything is asked.
        guard let slot = writer.reserveShieldedAddressWrite(target: ProfileShieldedAddressScopeKey(intent.scope))
        else {
            DWLogger.log("PROFILE-SHIELDED \(action) refused reason=anotherWrite")
            return ProfileShieldedAddressExecution(outcome: .notSent(.anotherWriteInFlight), read: nil)
        }
        defer { writer.release(slot) }
        // Only the slot's holder follows its own changes: no other change runs meanwhile.
        ownExpected = changeCount
        var execution = await runHoldingSlot(intent, session: started, slot: slot)
        execution.ownStamp = ownExpected == changeCount ? changeCount : nil
        ownExpected = nil
        return execution
    }

    private func runHoldingSlot(_ intent: ProfileShieldedAddressIntent, session started: UInt64,
                                slot: ProfileWriteReservation) async -> ProfileShieldedAddressExecution {
        let action = Self.name(intent.action)
        do {
            try await authorizer.authorize()
        } catch {
            DWLogger.log("PROFILE-SHIELDED \(action) auth=\(AppLogMessage.caseName(of: error) ?? "failed")")
            return ProfileShieldedAddressExecution(outcome: .cancelled, read: nil)
        }
        DWLogger.log("PROFILE-SHIELDED \(action) auth=passed")
        let fresh: ShieldedAddressReading
        switch await guardFresh(intent, session: started) {
        case .pass(let reading):
            fresh = reading
        case let .stop(reason, read, stamp):
            DWLogger.log("PROFILE-SHIELDED \(action) guard=\(Self.name(reason))")
            return ProfileShieldedAddressExecution(outcome: .notSent(reason), read: read, readStamp: stamp)
        }
        let update: DashPayPaymentAddressUpdate
        switch intent.action {
        case .publish, .replace:
            guard let address = reader.defaultAddress(scope: intent.scope) else {
                DWLogger.log("PROFILE-SHIELDED \(action) guard=readFailed")
                return ProfileShieldedAddressExecution(outcome: .notSent(.couldNotCheck), read: .notKnown,
                                                       readStamp: changeCount)
            }
            update = .set(address)
        case .remove:
            update = .remove
        }
        DWLogger.log("PROFILE-SHIELDED \(action) guard=passed")
        return await write(update, intent: intent, fresh: fresh, slot: slot, session: started)
    }

    /// The automatic publish of `scope`'s own default address, at most once per call and never retried: refused
    /// while a change is being written; then the same scope, a fresh read that shows no address, and the write
    /// of only `.set(defaultAddress)` with no PIN, held as `.writing(_, .automatic)`; then a read back. `admit`
    /// is asked before the read and again after it, with nothing awaited between that answer and the write's
    /// start. Never sets the «sent, not confirmed» mark, which belongs to the holder's own actions.
    func executeAutomatic(
        scope intended: IdentityShieldedScope,
        admit: @MainActor () -> ProfileShieldedAutomaticAdmission.Stop?
    ) async -> ProfileShieldedAddressAutomaticOutcome {
        if let stop = automaticStop(intended, admit: admit, step: "refused reason") { return stop }
        let fresh = await reader.read(scope: intended)
        // From here to `beginWriting` nothing is awaited: what was checked still holds when the write starts.
        if let stop = automaticStop(intended, admit: admit, step: "guard") { return stop }
        if let stop = Self.automaticStop(fresh) { return stop }
        guard let reading = fresh.reading, let address = reader.defaultAddress(scope: intended) else {
            return .notSent(.notReady)
        }
        let key = ProfileShieldedAddressScopeKey(intended)
        // The profile write slot, as the holder's change takes it: a running Edit Profile save refuses this write.
        guard let slot = writer.reserveShieldedAddressWrite(target: key) else {
            DWLogger.log("PROFILE-SHIELDED automatic guard=anotherWrite")
            return .notSent(.anotherWriteInFlight)
        }
        defer { writer.release(slot) }
        guard beginWriting(scope: intended, kind: .automatic) else { return .notSent(.writing) }
        DWLogger.log("PROFILE-SHIELDED automatic guard=passed")
        let started = sessionId
        let written = await writeOutcome(.set(address), scope: intended, slot: slot,
                                         profileExists: reading.profileExists)
        switch written {
        case .confirmed, .unconfirmed, .refused, .refusedCredits: writtenChanges &+= 1
        case .notSent, .cancelled: break
        }
        guard sessionId == started, state == .writing(key, .automatic) else {
            DWLogger.log("PROFILE-SHIELDED automatic write=\(Self.name(written)) dropped reason=sessionEnded")
            return Self.automaticOutcome(of: written)
        }
        DWLogger.log("PROFILE-SHIELDED automatic write=\(Self.name(written))")
        switch written {
        case .confirmed:
            let back = await reader.read(scope: intended)
            let shown = sessionId == started && state == .writing(key, .automatic)
            if shown { state = .idle }
            let published = shown && back.reading?.address == .own
            DWLogger.log("PROFILE-SHIELDED automatic readBack=\(published ? "target" : shown ? "other" : "dropped")")
            return published ? .published : .notConfirmed
        case .unconfirmed, .refusedCredits, .refused, .notSent, .cancelled:
            state = .idle
            return Self.automaticOutcome(of: written)
        }
    }

    // MARK: - Internals

    /// Why the automatic write of `intended` may not go on: a change of any scope being written, the session's
    /// scope changed, an open My Profile, or the admission's answer (the device's mark, the holder's mark).
    private func automaticStop(
        _ intended: IdentityShieldedScope, admit: @MainActor () -> ProfileShieldedAutomaticAdmission.Stop?,
        step: String
    ) -> ProfileShieldedAddressAutomaticOutcome? {
        switch state {
        case .writing:
            DWLogger.log("PROFILE-SHIELDED automatic \(step)=writing")
            return .notSent(.writing)
        case .idle, .unconfirmed:
            break
        }
        guard scope == intended else {
            DWLogger.log("PROFILE-SHIELDED automatic \(step)=scopeChanged")
            return .notSent(.scopeChanged)
        }
        guard !isProfileOpen else {
            DWLogger.log("PROFILE-SHIELDED automatic \(step)=profileOpen")
            return .notSent(.profileOpen)
        }
        guard let stop = admit() else { return nil }
        let reason = ProfileShieldedAutomaticAdmission.notSent(stop)
        DWLogger.log("PROFILE-SHIELDED automatic \(step)=\(Self.name(reason))")
        return .notSent(reason)
    }

    /// Why a fresh read stops the automatic write: it proves nothing, or the profile already names an address — a
    /// value that is not an address of the network counts as another address, never as none.
    private static func automaticStop(
        _ fresh: ProfileShieldedAddressReadResult
    ) -> ProfileShieldedAddressAutomaticOutcome? {
        switch fresh {
        case .reading(let reading):
            switch reading.address {
            case .own: return .alreadyPublished
            case .other: return .anotherAddress
            case .none: return reading.holdsUnreadableAddress ? .anotherAddress : nil
            }
        case .notKnown: return .notSent(.readFailed)
        case .unsupported: return .notSent(.unsupported)
        case .notReady: return .notSent(.notReady)
        }
    }

    /// A written change's outcome as the automatic publish names it; a write whose read back did not run is not
    /// confirmed.
    private static func automaticOutcome(
        of written: ProfileShieldedAddressOutcome
    ) -> ProfileShieldedAddressAutomaticOutcome {
        switch written {
        case .confirmed, .unconfirmed: .notConfirmed
        case .refusedCredits: .refusedCredits
        case .refused: .refused
        case .notSent(let reason):
            switch reason {
            case .anotherWriteInFlight: .notSent(.anotherWriteInFlight)
            case .scopeChanged: .notSent(.scopeChanged)
            case .notDelivered: .notSent(.notDelivered)
            case .stateChanged, .couldNotCheck, .onlyField: .notSent(.readFailed)
            }
        case .cancelled: .notSent(.writing)
        }
    }

    private enum GuardResult {
        case pass(ShieldedAddressReading)
        /// The reason, the read for the section and the change count that read is current for.
        case stop(ProfileShieldedAddressNotSentReason, ProfileShieldedAddressReadResult?, UInt64)
    }

    /// The guard of AC-08, after the PIN and right before the write. A stop for a changed scope reads nothing:
    /// the section reads the new scope itself.
    private func guardFresh(_ intent: ProfileShieldedAddressIntent, session started: UInt64) async -> GuardResult {
        guard sessionId == started, scope == intent.scope else { return .stop(.scopeChanged, nil, changeCount) }
        let stamp = changeCount
        let read = await reader.read(scope: intent.scope)
        guard sessionId == started, scope == intent.scope else { return .stop(.scopeChanged, nil, changeCount) }
        let reading: ShieldedAddressReading
        switch read {
        case .reading(let value): reading = value
        case .notKnown: return .stop(.couldNotCheck, read, stamp)
        case .unsupported, .notReady: return .stop(.stateChanged, read, stamp)
        }
        guard reading.address == intent.decided.address else { return .stop(.stateChanged, read, stamp) }
        switch intent.action {
        case .remove:
            guard reading.hasOtherFields else { return .stop(.onlyField, read, stamp) }
        case .publish, .replace:
            break
        }
        return .pass(reading)
    }

    /// `intent`'s scope read for the section, only while it is still the current scope and the change's session
    /// before and after the read; nil otherwise — one scope's or session's state is never handed over as another's.
    private func readIntentScope(_ intent: ProfileShieldedAddressIntent, session started: UInt64)
        async -> (read: ProfileShieldedAddressReadResult, stamp: UInt64)? {
        let key = ProfileShieldedAddressScopeKey(intent.scope)
        guard sessionId == started, scope.map(ProfileShieldedAddressScopeKey.init) == key else { return nil }
        let stamp = changeCount
        let read = await reader.read(scope: intent.scope)
        guard sessionId == started, scope.map(ProfileShieldedAddressScopeKey.init) == key else { return nil }
        return (read, stamp)
    }

    private func write(_ update: DashPayPaymentAddressUpdate, intent: ProfileShieldedAddressIntent,
                       fresh: ShieldedAddressReading, slot: ProfileWriteReservation,
                       session started: UInt64) async -> ProfileShieldedAddressExecution {
        let action = Self.name(intent.action)
        let target: ShieldedAddressReading.Address
        switch intent.action {
        case .publish, .replace: target = .own
        case .remove: target = .none
        }
        var began = false
        ownChange { began = beginWriting(scope: intent.scope, kind: .holder(intent.action)) }
        guard began else {
            return ProfileShieldedAddressExecution(outcome: .notSent(.anotherWriteInFlight), read: nil)
        }
        let outcome = await writeOutcome(update, scope: intent.scope, slot: slot, profileExists: fresh.profileExists)
        switch outcome {
        case .confirmed, .unconfirmed, .refused, .refusedCredits: writtenChanges &+= 1
        case .notSent, .cancelled: break
        }
        guard sessionId == started else {
            // The session of the change ended while it was written: its outcome belongs to no shown scope.
            DWLogger.log("PROFILE-SHIELDED \(action) write=\(Self.name(outcome)) dropped reason=sessionEnded")
            return ProfileShieldedAddressExecution(outcome: outcome, read: nil)
        }
        DWLogger.log("PROFILE-SHIELDED \(action) write=\(Self.name(outcome))")
        switch outcome {
        case .unconfirmed:
            ownChange { setUnconfirmed(scope: intent.scope, target: target) }
            return ProfileShieldedAddressExecution(outcome: .unconfirmed, read: nil)
        case .confirmed:
            return await readBack(intent, target: target, session: started)
        case .refusedCredits, .refused, .notSent, .cancelled:
            ownChange { state = .idle }
            let again = await readIntentScope(intent, session: started)
            return ProfileShieldedAddressExecution(outcome: outcome, read: again?.read, readStamp: again?.stamp ?? 0)
        }
    }

    /// Writes once and classifies the result: written; not sent for an error raised before anything was signed
    /// (another write, the host no longer running the change's wallet, network or identity); otherwise as
    /// `classify` says (OD-37). A write that may have changed the profile is told to the reader before this
    /// returns, so a reading it crossed records no last known state and the read back that follows does.
    private func writeOutcome(_ update: DashPayPaymentAddressUpdate, scope: IdentityShieldedScope,
                              slot: ProfileWriteReservation,
                              profileExists: Bool) async -> ProfileShieldedAddressOutcome {
        let outcome = await classifiedWrite(update, slot: slot, profileExists: profileExists)
        switch outcome {
        case .confirmed, .unconfirmed: reader.profileWriteEnded(scope: scope)
        case .refused, .refusedCredits, .notSent, .cancelled: break
        }
        return outcome
    }

    private func classifiedWrite(_ update: DashPayPaymentAddressUpdate, slot: ProfileWriteReservation,
                                 profileExists: Bool) async -> ProfileShieldedAddressOutcome {
        do {
            try await writer.writeShieldedAddress(update, reservation: slot, profileExists: profileExists)
            return .confirmed
        } catch let error as DWProfileUpdateCoordinator.CoordinatorError {
            switch error {
            case .writeInFlight: return .notSent(.anotherWriteInFlight)
            case .noWallet, .noModelContainer, .noIdentity, .authCancelled, .authFailed, .targetChanged:
                return .notSent(.scopeChanged)
            case .profileWrite(let underlying): return Self.classify(underlying)
            }
        } catch {
            return Self.classify(error)
        }
    }

    /// An SDK error: the wallet's own credits check is the credits refusal; a failure Rust classes as maybe sent
    /// or holding a lock may have been applied, even with a consensus code; otherwise a consensus code is a certain
    /// refusal, which Platform charges even when it applied nothing (a create that meets a profile the read did not
    /// show included): it is the write, never «not sent»; not sent when the SDK classed the failure as never having
    /// left the wallet; anything else may have been applied (OD-37).
    private static func classify(_ error: Error) -> ProfileShieldedAddressOutcome {
        // The wallet's own check that the credits do not cover the change: the credits refusal (AC-04).
        if case .insufficientIdentityCredits? = error as? PlatformWalletError { return .refusedCredits }
        let delivery = (error as? PlatformWalletError)?.delivery
        switch delivery {
        case .maybeSent?, .lockHeld?: return .unconfirmed
        case .notSent?, nil: break
        }
        switch PlatformRefusal.of(error) {
        case .some(.identityBalanceTooLow): return .refusedCredits
        case .some(.assetLockOutPointConsumed), .some(.documentNotFound), .some(.duplicateUniqueIndex),
             .some(.addressBalanceTooLow), .some(.combinedAddressBalanceTooLow), .some(.voterNotFound),
             .some(.votePollNotFound), .some(.votePollNotAvailable), .some(.votedTooManyTimes),
             .some(.voteAlreadyPresent), .some(.incorrectVotingAddress), .some(.incorrectVoterIdentityId),
             .some(.other):
            return .refused
        case .none:
            // Only Rust's own class proves nothing left the wallet; no class proves nothing (OD-37).
            switch delivery {
            case .notSent?: return .notSent(.notDelivered)
            case .maybeSent?, .lockHeld?, nil: return .unconfirmed
            }
        }
    }

    /// After a written change: confirmed only when the profile read back shows `target`; a read back that
    /// fails or shows another state sets the mark.
    private func readBack(_ intent: ProfileShieldedAddressIntent,
                          target: ShieldedAddressReading.Address,
                          session started: UInt64) async -> ProfileShieldedAddressExecution {
        let action = Self.name(intent.action)
        let back = await reader.read(scope: intent.scope)
        guard sessionId == started else {
            DWLogger.log("PROFILE-SHIELDED \(action) readBack dropped reason=sessionEnded")
            return ProfileShieldedAddressExecution(outcome: .confirmed, read: nil)
        }
        if back.reading?.address == target {
            DWLogger.log("PROFILE-SHIELDED \(action) readBack=target")
            ownChange { state = .idle }
            // The read back shows the change: it is current after the end of the write it ended.
            return ProfileShieldedAddressExecution(outcome: .confirmed, read: back, readStamp: changeCount)
        }
        DWLogger.log("PROFILE-SHIELDED \(action) readBack=\(back.reading == nil ? "failed" : "other")")
        ownChange { setUnconfirmed(scope: intent.scope, target: target) }
        return ProfileShieldedAddressExecution(outcome: .unconfirmed, read: back, readStamp: changeCount)
    }

    private static func name(_ action: ProfileShieldedAddressAction) -> String {
        switch action {
        case .publish: "publish"
        case .remove: "remove"
        case .replace: "replace"
        }
    }

    private static func name(_ reason: ProfileShieldedAutomaticNotSentReason) -> String {
        switch reason {
        case .writing: "writing"
        case .scopeChanged: "scopeChanged"
        case .readFailed: "readFailed"
        case .unsupported: "unsupported"
        case .notReady: "notReady"
        case .anotherWriteInFlight: "anotherWrite"
        case .notDelivered: "notDelivered"
        case .profileOpen: "profileOpen"
        case .unconfirmedMark: "unconfirmedMark"
        case .marked: "marked"
        }
    }

    private static func name(_ reason: ProfileShieldedAddressNotSentReason) -> String {
        switch reason {
        case .scopeChanged: "scopeChanged"
        case .stateChanged: "stateChanged"
        case .couldNotCheck: "readFailed"
        case .onlyField: "noFieldLeft"
        case .anotherWriteInFlight: "anotherWrite"
        case .notDelivered: "notDelivered"
        }
    }

    private static func name(_ outcome: ProfileShieldedAddressOutcome) -> String {
        switch outcome {
        case .confirmed: "written"
        case .unconfirmed: "unconfirmed"
        case .refusedCredits: "refusedCredits"
        case .refused: "refused"
        case .notSent(let reason): "notSent." + name(reason)
        case .cancelled: "cancelled"
        }
    }
}
