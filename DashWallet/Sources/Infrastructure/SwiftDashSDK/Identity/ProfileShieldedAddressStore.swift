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
//  sets Identity Shielded's; another wallet, network or identity drops both.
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
        walletId = scope.walletId
        network = scope.network
        identityId = scope.identityId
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

/// How a change ended, with the state read for the section after it (nil when nothing was read).
struct ProfileShieldedAddressExecution: Equatable {
    let outcome: ProfileShieldedAddressOutcome
    let read: ProfileShieldedAddressReadResult?
}

/// The reads the store makes: the fresh read after the PIN, the read again after a refusal and the read back.
@MainActor
protocol ProfileShieldedAddressStateReading: AnyObject {
    func read(scope: IdentityShieldedScope) async -> ProfileShieldedAddressReadResult
    func defaultAddress(scope: IdentityShieldedScope) -> Data?
    /// Whether the scope's network can hold a shielded address in a profile; nil when the check fails or does not
    /// finish in time.
    func supportsShieldedAddress(scope: IdentityShieldedScope) async -> Bool?
}

/// The PIN or biometric check; throws when it is cancelled or fails.
@MainActor
protocol ProfileShieldedAddressAuthorizing: AnyObject {
    func authorize() async throws
}

extension DWIdentityAuthorizer: ProfileShieldedAddressAuthorizing {}

@MainActor
final class ProfileShieldedAddressStore: ObservableObject {
    @Published private(set) var state: ProfileShieldedAddressStoreState = .idle
    /// The session's scope, set by the scope owner; the section follows it while My Profile is open.
    @Published private(set) var scope: IdentityShieldedScope?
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

    /// Another wallet, network or identity (or none) ends the session of the change: the mark is dropped and a
    /// running write is no longer shown (its late outcome is logged and dropped). A scope that differs only in
    /// the SDK manager keeps both.
    func setScope(_ newScope: IdentityShieldedScope?) {
        let keyChanged = newScope.map(ProfileShieldedAddressScopeKey.init)
            != scope.map(ProfileShieldedAddressScopeKey.init)
        scope = newScope
        guard keyChanged else { return }
        switch state {
        case .idle: break
        case .writing, .unconfirmed:
            DWLogger.log("PROFILE-SHIELDED session ended, mark dropped")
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
            return ProfileShieldedAddressExecution(outcome: .notSent(.scopeChanged), read: await readCurrentScope())
        }
        DWLogger.log("PROFILE-SHIELDED \(action) intent")
        do {
            try await authorizer.authorize()
        } catch {
            DWLogger.log("PROFILE-SHIELDED \(action) auth=\(AppLogMessage.caseName(of: error) ?? "failed")")
            return ProfileShieldedAddressExecution(outcome: .cancelled, read: nil)
        }
        DWLogger.log("PROFILE-SHIELDED \(action) auth=passed")
        let fresh: ShieldedAddressReading
        switch await guardFresh(intent) {
        case .pass(let reading):
            fresh = reading
        case let .stop(reason, read):
            DWLogger.log("PROFILE-SHIELDED \(action) guard=\(Self.name(reason))")
            return ProfileShieldedAddressExecution(outcome: .notSent(reason), read: read)
        }
        let update: DashPayPaymentAddressUpdate
        switch intent.action {
        case .publish, .replace:
            guard let address = reader.defaultAddress(scope: intent.scope) else {
                DWLogger.log("PROFILE-SHIELDED \(action) guard=readFailed")
                return ProfileShieldedAddressExecution(outcome: .notSent(.couldNotCheck), read: .notKnown)
            }
            update = .set(address)
        case .remove:
            update = .remove
        }
        DWLogger.log("PROFILE-SHIELDED \(action) guard=passed")
        return await write(update, intent: intent, fresh: fresh)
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
        guard beginWriting(scope: intended, kind: .automatic) else { return .notSent(.writing) }
        DWLogger.log("PROFILE-SHIELDED automatic guard=passed")
        let key = ProfileShieldedAddressScopeKey(intended)
        let written = await writeOutcome(.set(address), identityId: intended.identityId,
                                         profileExists: reading.profileExists)
        guard state == .writing(key, .automatic) else {
            DWLogger.log("PROFILE-SHIELDED automatic write=\(Self.name(written)) dropped reason=sessionEnded")
            return Self.automaticOutcome(of: written)
        }
        DWLogger.log("PROFILE-SHIELDED automatic write=\(Self.name(written))")
        switch written {
        case .confirmed:
            let back = await reader.read(scope: intended)
            let shown = state == .writing(key, .automatic)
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
        case .notSent: .notSent(.anotherWriteInFlight)
        case .cancelled: .notSent(.writing)
        }
    }

    private enum GuardResult {
        case pass(ShieldedAddressReading)
        case stop(ProfileShieldedAddressNotSentReason, ProfileShieldedAddressReadResult?)
    }

    /// The guard of AC-08, after the PIN and right before the write.
    private func guardFresh(_ intent: ProfileShieldedAddressIntent) async -> GuardResult {
        guard scope == intent.scope else { return .stop(.scopeChanged, await readCurrentScope()) }
        let read = await reader.read(scope: intent.scope)
        guard scope == intent.scope else { return .stop(.scopeChanged, await readCurrentScope()) }
        let reading: ShieldedAddressReading
        switch read {
        case .reading(let value): reading = value
        case .notKnown: return .stop(.couldNotCheck, read)
        case .unsupported, .notReady: return .stop(.stateChanged, read)
        }
        guard reading.address == intent.decided.address else { return .stop(.stateChanged, read) }
        switch intent.action {
        case .remove:
            guard reading.hasOtherFields else { return .stop(.onlyField, read) }
        case .publish, .replace:
            break
        }
        return .pass(reading)
    }

    /// The current scope's state, read for the section after a stop for a changed scope; nil without one.
    private func readCurrentScope() async -> ProfileShieldedAddressReadResult? {
        guard let current = scope else { return nil }
        return await reader.read(scope: current)
    }

    private func write(_ update: DashPayPaymentAddressUpdate, intent: ProfileShieldedAddressIntent,
                       fresh: ShieldedAddressReading) async -> ProfileShieldedAddressExecution {
        let action = Self.name(intent.action)
        let key = ProfileShieldedAddressScopeKey(intent.scope)
        let target: ShieldedAddressReading.Address
        switch intent.action {
        case .publish, .replace: target = .own
        case .remove: target = .none
        }
        guard beginWriting(scope: intent.scope, kind: .holder(intent.action)) else {
            return ProfileShieldedAddressExecution(outcome: .notSent(.anotherWriteInFlight), read: nil)
        }
        let outcome = await writeOutcome(update, identityId: intent.scope.identityId,
                                         profileExists: fresh.profileExists)
        guard state == .writing(key, .holder(intent.action)) else {
            // The session of the change ended while it was written: its outcome belongs to no shown scope.
            DWLogger.log("PROFILE-SHIELDED \(action) write=\(Self.name(outcome)) dropped reason=sessionEnded")
            return ProfileShieldedAddressExecution(outcome: outcome, read: nil)
        }
        DWLogger.log("PROFILE-SHIELDED \(action) write=\(Self.name(outcome))")
        switch outcome {
        case .unconfirmed:
            setUnconfirmed(scope: intent.scope, target: target)
            return ProfileShieldedAddressExecution(outcome: .unconfirmed, read: nil)
        case .confirmed:
            return await readBack(intent, target: target)
        case .refusedCredits, .refused, .notSent, .cancelled:
            state = .idle
            let again = await reader.read(scope: intent.scope)
            return ProfileShieldedAddressExecution(outcome: outcome, read: again)
        }
    }

    /// Writes once and classifies the result: written; not sent when another profile write ran; a certain
    /// refusal only for an error with a consensus code; every other error may have been applied (OD-37).
    private func writeOutcome(_ update: DashPayPaymentAddressUpdate, identityId: Data,
                              profileExists: Bool) async -> ProfileShieldedAddressOutcome {
        do {
            try await writer.writeShieldedAddress(update, identityId: identityId, profileExists: profileExists)
            return .confirmed
        } catch DWProfileUpdateCoordinator.CoordinatorError.writeInFlight {
            return .notSent(.anotherWriteInFlight)
        } catch {
            switch ProfileShieldedAddressRefusal.of(error) {
            case .credits: return .refusedCredits
            case .other: return .refused
            case nil: return .unconfirmed
            }
        }
    }

    /// After a written change: confirmed only when the profile read back shows `target`; a read back that
    /// fails or shows another state sets the mark.
    private func readBack(_ intent: ProfileShieldedAddressIntent,
                          target: ShieldedAddressReading.Address) async -> ProfileShieldedAddressExecution {
        let action = Self.name(intent.action)
        let back = await reader.read(scope: intent.scope)
        guard state == .writing(ProfileShieldedAddressScopeKey(intent.scope), .holder(intent.action)) else {
            DWLogger.log("PROFILE-SHIELDED \(action) readBack dropped reason=sessionEnded")
            return ProfileShieldedAddressExecution(outcome: .confirmed, read: nil)
        }
        if back.reading?.address == target {
            DWLogger.log("PROFILE-SHIELDED \(action) readBack=target")
            state = .idle
            return ProfileShieldedAddressExecution(outcome: .confirmed, read: back)
        }
        DWLogger.log("PROFILE-SHIELDED \(action) readBack=\(back.reading == nil ? "failed" : "other")")
        setUnconfirmed(scope: intent.scope, target: target)
        return ProfileShieldedAddressExecution(outcome: .unconfirmed, read: back)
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
