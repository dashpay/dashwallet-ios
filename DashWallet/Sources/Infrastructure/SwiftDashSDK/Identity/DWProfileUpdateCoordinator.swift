//
//  DWProfileUpdateCoordinator.swift
//  DashWallet
//
//  App-scoped @MainActor orchestrator for DashPay profile WRITES
//  (display name, public message, avatar URL + optional avatar
//  bytes) via SwiftDashSDK's `createDashPayProfile` /
//  `updateDashPayProfile`.
//
//  Sequence:
//    1. PIN / biometric gate via `DWIdentityAuthorizer` (the same
//       authorizer the registration coordinator uses).
//    0. Take the one profile write slot for the host's active
//       identity — registered and main, the one My Profile shows
//       (`ProfileWriteHost.activeTarget`) — before the PIN.
//    2. Right before signing, check the host still runs that wallet,
//       network and active identity (`check(_:host:)`).
//    4. Build a `DashPayProfileUpdate` with the supplied fields.
//       `avatarBytes` (jpeg-encoded `UIImage` from the cropper) is
//       passed through verbatim — SDK computes SHA-256 + dHash
//       internally and only persists the hashes on-chain.
//    5. Decide create-vs-update by inspecting the cached
//       `getDashPayProfile(identityId:)`. If the cache is empty, try
//       `createDashPayProfile`; on the SDK's "profile already exists"
//       error (out-of-sync cache), retry once via `updateDashPayProfile`.
//       Vice versa for the inverse case.
//    6. On success, force-invalidate `DWCurrentUserIdentityInfo` so
//       the next read sees the new fields without waiting for the
//       SDK's next `syncDashPayProfiles` round, and post the
//       canonical `DWDashPayRegistrationStatusUpdated` notification
//       so existing UI observers re-render.
//
//  Concurrency: `@MainActor`-isolated; the FFI calls are `async`
//  hops onto the SDK's tokio runtime. Callers should await from a
//  Task or use `DWProfileUpdateBridge` for completion-based Obj-C
//  integration.
//
//  v1 scope:
//    - The active identity of the wallet, at any identity index.
//    - Avatar bytes flow: app layer JPEGs the UIImage at quality
//      0.8; the SDK does NOT upload the bytes anywhere — the
//      `avatarUrl` field is still the only on-chain reference. The
//      bytes feed the on-chain integrity hashes only. Hosting the
//      avatar at the URL is the caller's responsibility (Gravatar,
//      public URL, etc.).
//    - No retry on `KeychainSigner`-side cancel — that's an explicit
//      user action and surfaces as `CoordinatorError.authCancelled`.
//

import Foundation
import SwiftData
import SwiftDashSDK

/// The wallet, network and identity a profile write is for: the ones the holder confirmed.
typealias ProfileWriteTarget = ProfileShieldedAddressScopeKey

/// What the host runs now, as a profile write checks it right before signing.
struct ProfileWriteHost: Equatable {
    let walletId: Data?
    let network: String?
    /// The host wallet's identities as the Identity Shielded scope sees them; nil when they cannot be read.
    let candidates: [IdentityShieldedIdentityCandidate]?

    /// The active identity of the host's wallet on its network, as a write target; nil without one.
    var activeTarget: ProfileWriteTarget? {
        guard let walletId, let network, let candidates,
              let active = IdentityShieldedIdentityCandidate.active(in: candidates) else { return nil }
        return ProfileWriteTarget(walletId: walletId, network: network, identityId: active.identityId)
    }

    /// The host as it is now: its open wallet, the network it runs and that wallet's identities.
    @MainActor
    static func live() -> ProfileWriteHost {
        let host = SwiftDashSDKHost.shared
        return ProfileWriteHost(walletId: host.wallet?.walletId,
                                network: host.runningNetwork.map(IdentityShieldedScope.networkKey),
                                candidates: DWCurrentUserIdentityInfo.shared.hostWalletIdentityShieldedCandidates())
    }
}

/// The two kinds of profile write; one at a time, of either kind.
enum ProfileWriteKind: Equatable {
    case editProfile
    case shieldedAddress
}

/// The one profile write slot, held from the moment a side commits to writing until its write ended.
struct ProfileWriteReservation: Equatable {
    let id: UInt64
    let kind: ProfileWriteKind
    let target: ProfileWriteTarget
}

/// The SDK calls a profile write makes: the cache lookup Edit Profile picks its verb from, and the two
/// verbs. Tests bring a fake; the live one writes through the host's wallet, signed with the keychain.
@MainActor
protocol DWProfileDocumentWriting: AnyObject {
    func cachedProfileExists(identityId: Identifier) -> Bool
    func create(target: ProfileWriteTarget, update: DashPayProfileUpdate) async throws -> DashPayProfile
    func update(target: ProfileWriteTarget, update: DashPayProfileUpdate) async throws -> DashPayProfile
}

/// The writes the shielded-address store asks for; the coordinator is the only implementation.
@MainActor
protocol DWShieldedAddressProfileWriting: AnyObject {
    /// The profile write slot for a shielded-address change of `target`; nil while another write holds it.
    func reserveShieldedAddressWrite(target: ProfileWriteTarget) -> ProfileWriteReservation?
    func release(_ reservation: ProfileWriteReservation)
    func writeShieldedAddress(_ address: DashPayPaymentAddressUpdate, reservation: ProfileWriteReservation,
                              profileExists: Bool) async throws -> DashPayProfile
}

@MainActor
final class SwiftDashSDKProfileDocumentWriter: DWProfileDocumentWriting {
    func cachedProfileExists(identityId: Identifier) -> Bool {
        (try? SwiftDashSDKHost.shared.wallet?.getDashPayProfile(identityId: identityId)) != nil
    }

    func create(target: ProfileWriteTarget, update: DashPayProfileUpdate) async throws -> DashPayProfile {
        let (wallet, signer) = try walletAndSigner(for: target)
        return try await wallet.createDashPayProfile(identityId: target.identityId, update: update, signer: signer)
    }

    func update(target: ProfileWriteTarget, update: DashPayProfileUpdate) async throws -> DashPayProfile {
        let (wallet, signer) = try walletAndSigner(for: target)
        return try await wallet.updateDashPayProfile(identityId: target.identityId, update: update, signer: signer)
    }

    /// The host's wallet and signer, only while the host runs exactly `target`'s wallet, network and active
    /// identity; resolved in the same main-actor turn as the SDK call that signs.
    private func walletAndSigner(for target: ProfileWriteTarget) throws -> (ManagedPlatformWallet, KeychainSigner) {
        try DWProfileUpdateCoordinator.check(target, host: .live())
        guard let wallet = SwiftDashSDKHost.shared.wallet else {
            throw DWProfileUpdateCoordinator.CoordinatorError.noWallet
        }
        guard let modelContainer = SwiftDashSDKHost.shared.modelContainer else {
            throw DWProfileUpdateCoordinator.CoordinatorError.noModelContainer
        }
        guard let signer = SwiftDashSDKHost.shared.keychainSigner(over: modelContainer) else {
            throw DWProfileUpdateCoordinator.CoordinatorError.noWallet
        }
        return (wallet, signer)
    }
}

@MainActor
final class DWProfileUpdateCoordinator: ObservableObject, DWShieldedAddressProfileWriting {

    static let shared = DWProfileUpdateCoordinator()

    private static let logger = AppLogger(category: "swift-sdk-migration.profile-coordinator")

    private let authorizer: ProfileShieldedAddressAuthorizing
    /// What the host runs; Edit Profile saves the active identity of the host's wallet on its network.
    private let host: @MainActor () -> ProfileWriteHost

    /// The one profile write slot. A side holds it from the start of its write — an Edit Profile save from
    /// `updateProfile`'s first line, the automatic publish from just before its write — until the write ended
    /// on every path; the other side is refused before it asks anything or signs anything (OD-34).
    @Published private(set) var reservation: ProfileWriteReservation? {
        didSet {
            let saves = reservation.flatMap { $0.kind == .editProfile ? [$0.target.identityId] : nil } ?? []
            if saves != editProfileSaves { editProfileSaves = saves }
        }
    }
    private var nextReservationId: UInt64 = 0

    /// True while the slot is held by either side.
    var isWriting: Bool { reservation != nil }

    /// Whether an Edit Profile save has an active identity to write to now, and why not.
    enum EditProfileReadiness: Equatable {
        case ready
        /// The main identity is one a registration is still creating.
        case identityRegistering
        /// The wallet is not running, its identities cannot be read, or none is the main one.
        case identityNotReady
    }

    var editProfileReadiness: EditProfileReadiness {
        let now = host()
        if now.activeTarget != nil { return .ready }
        if now.candidates?.contains(where: { $0.isMain && !$0.isRegistered }) == true { return .identityRegistering }
        return .identityNotReady
    }

    /// The identity whose Edit Profile save holds the slot: from `updateProfile`'s call to its end on every path
    /// (the PIN included, cancelled or failed alike). My Profile's shielded-address section waits on it.
    @Published private(set) var editProfileSaves: [Identifier] = []

    /// An Edit Profile save passed its gate and has not ended: from the gate (or the start of `updateProfile`) to
    /// the end of its write, to its PIN being cancelled, or to the gate stopping it. The automatic publish waits
    /// while it is set, and another save is refused.
    @Published private(set) var savePending = false

    private let writer: DWProfileDocumentWriting
    /// What a finished write tells the rest of the app; tests pass a no-op.
    private let didWrite: @MainActor () -> Void

    /// Without a `writer` the coordinator writes through the host's wallet; without `didWrite` it announces
    /// each write to the app; without an `authorizer` it asks the PIN or biometrics; without `host` it reads
    /// what the app's host runs.
    init(writer: DWProfileDocumentWriting? = nil, didWrite: (@MainActor () -> Void)? = nil,
         authorizer: ProfileShieldedAddressAuthorizing? = nil,
         host: (@MainActor () -> ProfileWriteHost)? = nil) {
        self.writer = writer ?? SwiftDashSDKProfileDocumentWriter()
        self.didWrite = didWrite ?? { DWProfileUpdateCoordinator.announceWrite() }
        self.authorizer = authorizer ?? DWIdentityAuthorizer()
        self.host = host ?? { ProfileWriteHost.live() }
    }

    /// Whether the host runs exactly `target`: its wallet, its network and, as the active identity, its
    /// identity. Throws `noWallet` without an open wallet or network, `targetChanged` for any difference.
    nonisolated static func check(_ target: ProfileWriteTarget, host: ProfileWriteHost) throws {
        guard host.walletId != nil, host.network != nil else { throw CoordinatorError.noWallet }
        guard host.activeTarget == target else { throw CoordinatorError.targetChanged }
    }

    // MARK: - The write slot

    /// Takes the slot for `kind` and `target`; nil while either side holds it.
    func reserve(_ kind: ProfileWriteKind, target: ProfileWriteTarget) -> ProfileWriteReservation? {
        guard reservation == nil else {
            DWLogger.log("PROFILE-WRITE \(Self.name(kind)) refused reason=writeInFlight")
            return nil
        }
        nextReservationId &+= 1
        let taken = ProfileWriteReservation(id: nextReservationId, kind: kind, target: target)
        reservation = taken
        return taken
    }

    /// Frees the slot when `taken` still holds it; a stale reservation frees nothing.
    func release(_ taken: ProfileWriteReservation) {
        guard reservation == taken else { return }
        reservation = nil
    }

    private static func name(_ kind: ProfileWriteKind) -> String {
        switch kind {
        case .editProfile: "fields"
        case .shieldedAddress: "shielded"
        }
    }

    // MARK: - Errors

    /// The SDK's own refusal of an update for an identity with no profile
    /// document, raised before anything is broadcast.
    nonisolated static let noProfileToUpdateText = "No existing profile document found to update"

    /// The words rs-dpp's `DuplicateUniqueIndexError` renders, matched only
    /// when the error carries no consensus code.
    nonisolated static let duplicateProfileText = "duplicate unique"

    /// Whether `error` says the opposite verb is the right one: a create
    /// refused because the identity already has a profile (the profile's
    /// unique `$ownerId` index), or an update for a profile that is not there.
    ///
    /// TODO(platform-error-codes): the SDK reports a missing profile on
    /// update as a generic error with no code, so its text is matched. A
    /// duplicate profile on create has a code, but it is not confirmed that
    /// the refusal always reaches Swift with it, so an error with no code is
    /// matched by that text as well.
    nonisolated static func isWrongVerb(_ error: Error, preferCreate: Bool) -> Bool {
        // A write Rust classes as maybe sent or holding a lock may have landed, even with a refusal's code: the other
        // verb would be a second signed write (OD-37).
        switch (error as? PlatformWalletError)?.delivery {
        case .maybeSent?, .lockHeld?: return false
        case .notSent?, nil: break
        }
        let refusal = PlatformRefusal.of(error)
        // An unconfirmed write may have landed: its text never flips the verb.
        let readText = PlatformRefusal.textMayNameRefusal(error)
        if preferCreate {
            return refusal == .duplicateUniqueIndex
                || (readText && String(describing: error).localizedCaseInsensitiveContains(duplicateProfileText))
        }
        return refusal == .documentNotFound
            || (readText && String(describing: error).contains(noProfileToUpdateText))
    }

    enum CoordinatorError: LocalizedError {
        case noWallet
        case noModelContainer
        case noIdentity
        case authCancelled
        case authFailed
        case profileWrite(Error)
        /// Another profile write was running; nothing was signed.
        case writeInFlight
        /// The host no longer runs the wallet, network or active identity the write was confirmed for; nothing
        /// was signed.
        case targetChanged

        /// Whether the error was raised before anything was signed or sent.
        var nothingWasSigned: Bool {
            switch self {
            case .noWallet, .noModelContainer, .noIdentity, .authCancelled, .authFailed, .writeInFlight,
                 .targetChanged:
                return true
            case .profileWrite:
                return false
            }
        }

        var errorDescription: String? {
            switch self {
            case .noWallet:
                return String(localized: "Wallet is not ready", comment: "DashPay › Edit profile: error when the wallet is not loaded yet and the profile cannot be saved.")
            case .noModelContainer:
                return String(localized: "Storage is not configured",
                    comment: "DashPay › Edit profile: error when the wallet's local storage is not set up and the profile cannot be saved.")
            case .noIdentity:
                return String(localized: "No DashPay identity is registered",
                    comment: "DashPay › Edit profile: error when this wallet has no registered DashPay identity (username account). Identity = the user's DashPay account.")
            case .authCancelled:
                return String(localized: "Authentication cancelled",
                    comment: "DashPay › Edit profile: error when the user cancelled the PIN or Face ID check, so the profile was not saved.")
            case .authFailed:
                return String(localized: "Authentication failed", comment: "DashPay › Edit profile: error when the PIN or Face ID check failed, so the profile was not saved.")
            case .profileWrite(let underlying):
                return underlying.localizedDescription
            case .writeInFlight:
                return String(localized: "A profile change is being written. Save again when it has finished.",
                              comment: "DashPay › Edit profile: message when Save is refused because another change to the profile is still being written to Dash Platform.")
            case .targetChanged:
                return String(localized: "The wallet, the identity or the profile changed meanwhile. Nothing was sent.",
                              comment: "DashPay › Edit profile: error when the wallet, the identity or the profile changed after Save was confirmed, so the profile was not saved.")
            }
        }
    }

    // MARK: - Public API

    /// Write the profile document for the current identity.
    /// Branches between `createDashPayProfile` and `updateDashPayProfile`
    /// based on the cached profile state.
    ///
    /// - Parameters:
    ///   - displayName: trimmed display name, or `nil` / empty to
    ///     clear the field (sent as empty string to SDK; the SDK
    ///     normalizes nil-or-empty consistently).
    ///   - publicMessage: trimmed about-me string, or `nil` to clear.
    ///   - avatarUrl: HTTPS URL of the avatar image, or `nil` to clear.
    ///   - avatarBytes: raw image bytes (jpeg-encoded) for hash
    ///     computation. Pass `nil` when the user didn't change the
    ///     avatar — the SDK keeps the existing hashes.
    /// - Returns: the freshly-written `DashPayProfile` snapshot.
    @discardableResult
    func updateProfile(
        displayName: String?,
        publicMessage: String?,
        avatarUrl: String?,
        avatarBytes: Data?
    ) async throws -> DashPayProfile {
        // A save that did not come through Edit Profile's gate (a retry) is pending from here.
        beginSavePending()
        defer { endSavePending() }
        Self.logger.info("🪪 PROFILE-COORD :: updateProfile displayName=\(displayName != nil, privacy: .public) avatar=\(avatarUrl != nil, privacy: .public) bytes=\(avatarBytes?.count ?? 0, privacy: .public)")

        let taken = try reserveEditProfileSave()
        defer { release(taken) }
        let shortId = taken.target.identityId.prefix(4).map { String(format: "%02x", $0) }.joined()
        DWLogger.log("PROFILE-COORD identity resolved \(shortId)…, awaiting auth")

        // Yield a beat before triggering the PIN/biometric prompt.
        // The caller's typical flow is:
        //   delegate.editProfileViewController(...) →
        //   updateModel.update(...) (this Task starts) →
        //   controller.dismiss(animated: true)  // .fullScreen modal
        // The dismiss animation runs ~300ms; if we synchronously hit
        // `DSAuthenticationManager.authenticate(...)` immediately, the
        // top view controller is the *dismissing* editor and iOS
        // silently refuses to present the PIN modal — the
        // authentication callback never fires and this coroutine
        // hangs forever. Sleeping ~500ms lets the dismiss animation
        // complete so the parent (HomeViewController / MainMenu)
        // becomes the presenting controller for the PIN prompt.
        //
        // Not load-bearing for correctness in the abstract — a future
        // refactor that hands the editor an explicit completion
        // callback and dismisses only after the bridge resolves would
        // remove the need for this sleep — but the existing
        // fire-and-forget delegate shape (matches the legacy DashSync
        // flow) needs this hop.
        try? await Task.sleep(nanoseconds: 500_000_000)
        Self.logger.info("🪪 PROFILE-COORD :: dismiss-yield complete, requesting auth")

        // PIN / biometric prompt. Throws `.cancelled` on user cancel
        // (translated to our own error so callers don't pull in
        // `DWIdentityAuthorizer`'s symbols).
        do {
            try await authorizer.authorize()
        } catch DWIdentityAuthorizer.AuthError.cancelled {
            throw CoordinatorError.authCancelled
        } catch {
            throw CoordinatorError.authFailed
        }
        Self.logger.info("🪪 PROFILE-COORD :: auth granted, proceeding to SDK profile write")

        return try await saveFields(displayName: displayName, publicMessage: publicMessage, avatarUrl: avatarUrl,
                                    avatarBytes: avatarBytes, reservation: taken)
    }

    /// Edit Profile's slot, taken at the start of its save for the host's active identity: `noIdentity` without
    /// one, `writeInFlight` while a shielded-address change holds the slot.
    private func reserveEditProfileSave() throws -> ProfileWriteReservation {
        guard let target = host().activeTarget else {
            DWLogger.log("PROFILE-WRITE fields refused reason=noActiveIdentity")
            throw CoordinatorError.noIdentity
        }
        guard let taken = reserve(.editProfile, target: target) else { throw CoordinatorError.writeInFlight }
        return taken
    }

    /// Force-invalidates the helper so the next UI read picks up the new fields, then posts the canonical
    /// notification so existing observers (home-screen avatar, My Profile, etc.) re-render.
    static func announceWrite() {
        DWCurrentUserIdentityInfo.shared.refreshFromSDK()
        NotificationCenter.default.post(
            name: Notification.Name("DWDashPayRegistrationStatusUpdatedNotification"),
            object: nil)
    }

    /// Marks an Edit Profile save that passed its gate as pending.
    func beginSavePending() {
        savePending = true
    }

    /// Ends the pending save: its write ended, its PIN was cancelled, or it stopped before either.
    func endSavePending() {
        savePending = false
    }

    /// Writes Edit Profile's fields for the reservation's identity once the holder is authorized. The shielded
    /// address and the other payment addresses are kept (`.keep`), so a save never writes one: only the automatic
    /// publish writes the shielded address. The verb comes from the SDK's cached profile and flips once on the
    /// SDK's wrong-verb refusal. An empty text is sent as no text: DIP-15 needs at least one character in each
    /// profile string field, and has no «clear» signal.
    @discardableResult
    func saveFields(displayName: String?, publicMessage: String?, avatarUrl: String?, avatarBytes: Data?,
                    reservation taken: ProfileWriteReservation) async throws -> DashPayProfile {
        let update = DashPayProfileUpdate(
            displayName: Self.nilIfEmpty(displayName),
            publicMessage: Self.nilIfEmpty(publicMessage),
            avatarUrl: Self.nilIfEmpty(avatarUrl),
            avatarBytes: avatarBytes)
        return try await admitted(taken) {
            let preferCreate = !self.writer.cachedProfileExists(identityId: taken.target.identityId)
            do {
                return try await self.write(update, target: taken.target, create: preferCreate)
            } catch let refusal as CoordinatorError {
                // Raised before anything was signed (the host check): passed on as it is, never flipped.
                throw refusal
            } catch let firstError {
                // Flip the verb only when the error makes it unambiguous that we picked the wrong one.
                // Transport / decoding / network errors are propagated as-is — they would fail the same way
                // with the opposite verb and the resulting noise on the fallback would mask the real failure.
                guard Self.isWrongVerb(firstError, preferCreate: preferCreate) else {
                    throw CoordinatorError.profileWrite(firstError)
                }
                DWLogger.log("PROFILE-WRITE fields wrong verb, retrying with the other one")
                do {
                    return try await self.write(update, target: taken.target, create: !preferCreate)
                } catch let refusal as CoordinatorError {
                    throw refusal
                } catch let secondError {
                    throw CoordinatorError.profileWrite(secondError)
                }
            }
        }
    }

    func reserveShieldedAddressWrite(target: ProfileWriteTarget) -> ProfileWriteReservation? {
        reserve(.shieldedAddress, target: target)
    }

    /// Sets or removes the profile's shielded address; every other field keeps its value (`.keep`). Does not
    /// authorize: its one caller, the automatic publish, signs without a PIN, holding `reservation`. The verb comes from `profileExists`, which the caller
    /// read right before, and never flips: a profile that turns out to exist was not seen, so it is not
    /// updated. Throws the SDK's own error, or a coordinator error before anything is signed.
    @discardableResult
    func writeShieldedAddress(_ address: DashPayPaymentAddressUpdate, reservation taken: ProfileWriteReservation,
                              profileExists: Bool) async throws -> DashPayProfile {
        try await admitted(taken) {
            try await self.write(DashPayProfileUpdate(shieldedAddress: address), target: taken.target,
                                 create: !profileExists)
        }
    }

    /// Runs `work` as the one profile write, only for the reservation that holds the slot; any other is refused
    /// with `writeInFlight` before anything is signed.
    private func admitted(_ taken: ProfileWriteReservation,
                          _ work: () async throws -> DashPayProfile) async throws -> DashPayProfile {
        let kind = Self.name(taken.kind)
        guard reservation == taken else {
            DWLogger.log("PROFILE-WRITE \(kind) refused reason=writeInFlight")
            throw CoordinatorError.writeInFlight
        }
        do {
            let profile = try await work()
            DWLogger.log("PROFILE-WRITE \(kind) result=ok")
            didWrite()
            return profile
        } catch {
            DWLogger.log("PROFILE-WRITE \(kind) result=error error=\(AppLogMessage.errorSummary(error))")
            throw error
        }
    }

    /// One SDK write for `target`, after checking the host still runs it (each verb of a flip is checked).
    private func write(_ update: DashPayProfileUpdate, target: ProfileWriteTarget,
                       create: Bool) async throws -> DashPayProfile {
        try Self.check(target, host: host())
        if create {
            return try await writer.create(target: target, update: update)
        }
        return try await writer.update(target: target, update: update)
    }

    // MARK: - Internals

    private static func nilIfEmpty(_ value: String?) -> String? {
        guard let value, !value.isEmpty else { return nil }
        return value
    }
}
