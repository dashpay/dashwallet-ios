//
//  ProfileShieldedAddressStore.swift
//  DashWallet
//
//  Session-scoped store of the profile's shielded-address write (ADR-0125):
//  runs one automatic publish (scope compare, fresh read, write without a PIN,
//  read back) and holds «being written» for the wallet, network and identity it
//  was sent for. Owned by `PlatformAddressSyncCoordinator`, which sets its
//  scope on the line that sets Identity Shielded's. The session of a write ends
//  only at a relaunch, a wipe, a network switch or another active identity; a
//  scope that is only not known for a while (a runtime stop and start) keeps
//  it. It never repeats a write by itself.
//

import Combine
import Foundation
import SwiftDashSDK

/// The wallet, network and identity a write belongs to; the SDK manager is not part of it.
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
    /// The automatic write of the scope is in flight.
    case writing(ProfileShieldedAddressScopeKey)
}

/// What the store holds for one scope.
enum ProfileShieldedAddressScopeState: Equatable {
    case idle
    /// The automatic write of the scope is in flight.
    case writing
}

/// The reads the store makes: the fresh read before the automatic write and the read back after it.
@MainActor
protocol ProfileShieldedAddressStateReading: AnyObject {
    func read(scope: IdentityShieldedScope) async -> ProfileShieldedAddressReadResult
    /// The read My Profile's section takes: the result and the publish record's ticket of the scope it is current
    /// for, nil for a reader without the record. The store and the publisher read with `read(scope:)`.
    func readStamped(scope: IdentityShieldedScope) async
        -> (result: ProfileShieldedAddressReadResult, ticket: ProfileShieldedAddressPublishRecord.Ticket?)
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
    /// Counts every change of the write state and every end of a session. A read is current while the count is
    /// the one it was taken at: a section that sees another count reads again.
    @Published private(set) var changeCount: UInt64 = 0
    /// Counts the writes after which the identity's credits are worth reading again — written, not confirmed, or
    /// refused (a refusal for credits included: it says they are short). Its one use is that re-read; a re-read
    /// when nothing was paid changes nothing.
    @Published private(set) var writtenChanges: UInt64 = 0
    /// The session's scope, set by the scope owner; the section follows it while My Profile is open.
    @Published private(set) var scope: IdentityShieldedScope? {
        didSet { if scope != oldValue { scopeEpoch &+= 1 } }
    }
    /// Moves on every unequal scope (another one, none, back again) and every ended session; never on an equal one.
    private(set) var scopeEpoch: UInt64 = 0
    /// The session of a write: bumped when it ends — another decided wallet, network or identity (or a decided
    /// «no active identity»), a wipe, a network switch. A scope only not known for a while keeps it. A write's
    /// outcome belongs to the session it started in.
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

    private let reader: ProfileShieldedAddressStateReading
    private let writer: DWShieldedAddressProfileWriting

    init(reader: ProfileShieldedAddressStateReading, writer: DWShieldedAddressProfileWriting) {
        self.reader = reader
        self.writer = writer
    }

    /// The scope owner decided the scope: another wallet, network or identity than the write's, or a decided
    /// «no active identity» (nil), ends the session of the write — a running write is no longer shown (its late
    /// outcome is logged and dropped). The write's own wallet, network and identity keep it, whatever SDK manager
    /// the scope now has.
    func setScope(_ newScope: IdentityShieldedScope?) {
        hasDecidedScope = true
        scope = newScope
        let newKey = newScope.map(ProfileShieldedAddressScopeKey.init)
        guard newKey != sessionKey else { return }
        sessionKey = newKey
        endSession(reason: newScope == nil ? "noIdentity" : "scope")
    }

    /// The scope is not known for a while (a runtime stop, inputs missing): nothing is written for it, and the
    /// write's session goes on — the same wallet, network and identity coming back shows it again.
    func scopeUnresolved() {
        scope = nil
    }

    /// Ends the session of the write — a wipe or a network switch, even when the same scope comes back: a running
    /// write's late outcome belongs to no session shown.
    func endSession(reason: String) {
        sessionId &+= 1
        scopeEpoch &+= 1
        changeCount &+= 1
        switch state {
        case .idle: return
        case .writing:
            DWLogger.log("PROFILE-SHIELDED session ended reason=\(reason), write dropped")
            state = .idle
        }
    }

    /// What the store holds for `scope`; never another identity's write.
    func state(for scope: IdentityShieldedScope) -> ProfileShieldedAddressScopeState {
        switch state {
        case .idle: return .idle
        case .writing(let key): return key == ProfileShieldedAddressScopeKey(scope) ? .writing : .idle
        }
    }

    /// Records a write in flight for `scope`; false while another write is held.
    func beginWriting(scope: IdentityShieldedScope) -> Bool {
        switch state {
        case .writing: return false
        case .idle: break
        }
        state = .writing(ProfileShieldedAddressScopeKey(scope))
        return true
    }

    /// The automatic publish of `scope`'s own default address, at most once per call and never retried: refused
    /// while a write is in flight; then the same scope, a fresh read that shows no address, and the write of only
    /// `.set(defaultAddress)` with no PIN, held as `.writing`; then a read back. `admit` is asked before the read
    /// and again after it, with nothing awaited between that answer and the write's start.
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
        // The profile write slot: a running Edit Profile save refuses this write.
        guard let slot = writer.reserveShieldedAddressWrite(target: key) else {
            DWLogger.log("PROFILE-SHIELDED automatic guard=anotherWrite")
            return .notSent(.anotherWriteInFlight)
        }
        defer { writer.release(slot) }
        guard beginWriting(scope: intended) else { return .notSent(.writing) }
        DWLogger.log("PROFILE-SHIELDED automatic guard=passed")
        let started = sessionId
        let written = await writeOutcome(.set(address), scope: intended, slot: slot,
                                         profileExists: reading.profileExists)
        switch written {
        case .confirmed, .unconfirmed, .refused, .refusedCredits: writtenChanges &+= 1
        case .notSent: break
        }
        guard sessionId == started, state == .writing(key) else {
            DWLogger.log("PROFILE-SHIELDED automatic write=\(Self.name(written)) dropped reason=sessionEnded")
            return Self.automaticOutcome(of: written)
        }
        DWLogger.log("PROFILE-SHIELDED automatic write=\(Self.name(written))")
        switch written {
        case .confirmed:
            let back = await reader.read(scope: intended)
            let shown = sessionId == started && state == .writing(key)
            if shown { state = .idle }
            let published = shown && back.reading?.address == .own
            DWLogger.log("PROFILE-SHIELDED automatic readBack=\(published ? "target" : shown ? "other" : "dropped")")
            return published ? .published : .notConfirmed
        case .unconfirmed, .refusedCredits, .refused, .notSent:
            state = .idle
            return Self.automaticOutcome(of: written)
        }
    }

    // MARK: - Internals

    /// Why the automatic write of `intended` may not go on: a write of any scope in flight, the session's scope
    /// changed, or the admission's answer (the device's mark).
    private func automaticStop(
        _ intended: IdentityShieldedScope, admit: @MainActor () -> ProfileShieldedAutomaticAdmission.Stop?,
        step: String
    ) -> ProfileShieldedAddressAutomaticOutcome? {
        switch state {
        case .writing:
            DWLogger.log("PROFILE-SHIELDED automatic \(step)=writing")
            return .notSent(.writing)
        case .idle:
            break
        }
        guard scope == intended else {
            DWLogger.log("PROFILE-SHIELDED automatic \(step)=scopeChanged")
            return .notSent(.scopeChanged)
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
            }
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
        case .refused, .refusedCredits, .notSent: break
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

    private static func name(_ reason: ProfileShieldedAutomaticNotSentReason) -> String {
        switch reason {
        case .writing: "writing"
        case .scopeChanged: "scopeChanged"
        case .readFailed: "readFailed"
        case .unsupported: "unsupported"
        case .notReady: "notReady"
        case .anotherWriteInFlight: "anotherWrite"
        case .notDelivered: "notDelivered"
        case .marked: "marked"
        }
    }

    private static func name(_ reason: ProfileShieldedAddressNotSentReason) -> String {
        switch reason {
        case .scopeChanged: "scopeChanged"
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
        }
    }
}
