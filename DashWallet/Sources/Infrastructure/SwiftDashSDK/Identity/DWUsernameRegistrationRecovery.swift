import Foundation
import SwiftDashSDK

/// A paid Core lock and a created identity need different recovery operations.
enum UsernameRegistrationRecovery: Equatable {
    case none
    case pendingCoreAssetLock
    case identityNeedsUsername(Data)

    var isPending: Bool { self != .none }

    var identityId: Data? {
        if case let .identityNeedsUsername(id) = self { return id }
        return nil
    }
}

/// A form draft, not a transaction journal. Never resumes a spend on launch.
struct UsernameRegistrationDraftStore {
    struct Scope: Hashable {
        let network: String
        let walletId: Data
        let identityId: Data

        fileprivate var key: String {
            let wallet = walletId.map { String(format: "%02x", $0) }.joined()
            let identity = identityId.map { String(format: "%02x", $0) }.joined()
            return "\(UsernameRegistrationDraftStore.keyPrefix)\(network).\(wallet).\(identity)"
        }
    }

    struct Draft: Codable, Equatable {
        let username: String
        let temporaryUsername: String?
    }

    static let keyPrefix = "DWUsernameRegistrationDraft.v1."

    var defaults: UserDefaults = .standard

    /// Drops the drafts of every identity of `walletIdHex` (lowercase hex) on
    /// every network. For wallet deletion: the wallet id comes back with the
    /// phrase, and so would the draft.
    func clearAll(walletIdHex: String) {
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix(Self.keyPrefix) {
            // <network>.<wallet>.<identity>, read from the end: only the
            // network part is free text.
            let parts = key.dropFirst(Self.keyPrefix.count).split(separator: ".")
            guard parts.count >= 3, parts[parts.count - 2] == walletIdHex else { continue }
            defaults.removeObject(forKey: key)
        }
    }

    func draft(for scope: Scope) -> Draft? {
        guard let data = defaults.data(forKey: scope.key) else { return nil }
        return try? JSONDecoder().decode(Draft.self, from: data)
    }

    func save(_ draft: Draft, for scope: Scope) throws {
        defaults.set(try JSONEncoder().encode(draft), forKey: scope.key)
    }

    func clear(for scope: Scope) {
        defaults.removeObject(forKey: scope.key)
    }
}

/// The last charged Shielded registration failure of one wallet on one
/// network: what the form's failure dialog and the Home / More row explain,
/// after a relaunch too. A charged failure has no identity, so the scope is
/// (network, wallet) — the same keys as the other registration records, and
/// cleared with them on wallet deletion and the full wipe.
struct ShieldedChargedFailureStore {
    struct Record: Codable, Equatable {
        let username: String
        let isContested: Bool
        let exitDenominationDuffs: UInt64
        /// `[addressType] + addressHash` of the Type-20 fallback. Never logged.
        let fallbackAddress: Data
        /// The fallback address's balance read after a Platform address sync just before the
        /// Type-20 call; nil when that sync failed, and then no returned amount is ever stated.
        let snapshotCredits: UInt64?
        /// nil while the wallet is still checking where the money went; set once.
        var returnedDuffs: UInt64?

        /// The record of a charged failure: the returned amount is unknown when it is written.
        static func charged(
            username: String, isContested: Bool, denominationCredits: UInt64,
            fallbackAddress: Data, snapshotCredits: UInt64?
        ) -> Record {
            Record(
                username: username, isContested: isContested,
                exitDenominationDuffs: denominationCredits / ContestedUsernameFee.Amounts.creditsPerDuff,
                fallbackAddress: fallbackAddress, snapshotCredits: snapshotCredits, returnedDuffs: nil)
        }
    }

    static let baseKey = "shieldedChargedFailureRecord"

    var defaults: UserDefaults = .standard

    func record(networkRawValue: Int, walletIdHex: String?) -> Record? {
        guard let key = Self.key(networkRawValue: networkRawValue, walletIdHex: walletIdHex),
              let data = defaults.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(Record.self, from: data)
    }

    /// Replaces any earlier record: a second failure never sums with the first.
    func save(_ record: Record, networkRawValue: Int, walletIdHex: String?) {
        guard let key = Self.key(networkRawValue: networkRawValue, walletIdHex: walletIdHex),
              let data = try? JSONEncoder().encode(record) else { return }
        defaults.set(data, forKey: key)
    }

    /// The scope's record while the wallet holds no username. A username the wallet owns or
    /// contends for in a vote, however it was found (a registration that succeeded, identity
    /// recovery, a sync, the relaunch ownership check), ends the failure's explanation: the record
    /// is dropped and nil returned.
    func liveRecord(networkRawValue: Int, walletIdHex: String?, holdsName: Bool) -> Record? {
        guard !holdsName else {
            clear(networkRawValue: networkRawValue, walletIdHex: walletIdHex)
            return nil
        }
        return record(networkRawValue: networkRawValue, walletIdHex: walletIdHex)
    }

    /// Drops the charged-failure record of the scope.
    func clear(networkRawValue: Int, walletIdHex: String?) {
        guard let key = Self.key(networkRawValue: networkRawValue, walletIdHex: walletIdHex) else { return }
        defaults.removeObject(forKey: key)
    }

    /// Drops the record of the wallet and network a registration captured: it is about to pay there.
    func clear(walletId: Data, network: Network) {
        clear(networkRawValue: WalletEnvironment.networkKind(for: network).rawValue,
              walletIdHex: walletId.hexEncodedString())
    }

    /// Whether the active wallet owns a username or contends for one in a vote: the one read
    /// every surface of the record uses to decide that the failure no longer needs explaining.
    /// Only a confirmed request counts as a vote: a running registration's provisional marker is
    /// set before its availability lookup, and a refusal there must keep the explanation.
    @MainActor
    static func activeWalletHoldsName() -> Bool {
        let identity = DWCurrentUserIdentityInfo.shared.refreshedSnapshot()
        return holdsName(
            ownsUsername: identity.ownsUsername,
            pendingContestedLabel: confirmedVoteLabel(network: WalletEnvironment.network, identityId: identity.identityId))
    }

    /// The identity's oldest name in a vote whose request is confirmed sent; nil `walletId` is
    /// the active wallet.
    @MainActor
    static func confirmedVoteLabel(network: Network?, identityId: Data?, walletId: Data? = nil) -> String? {
        guard let network else { return nil }
        return DWContestedNameStatusService.shared.pendingLabels(
            for: network, identityId: identityId, walletId: walletId, confirmedOnly: true).first
    }

    /// A name owned, or one in a vote, both end the explanation.
    static func holdsName(ownsUsername: Bool, pendingContestedLabel: String?) -> Bool {
        ownsUsername || pendingContestedLabel != nil
    }

    /// The returned amount, once stated, never changes: the first value wins.
    func fixReturnedAmount(_ duffs: UInt64, networkRawValue: Int, walletIdHex: String?) {
        guard var stored = record(networkRawValue: networkRawValue, walletIdHex: walletIdHex),
              stored.returnedDuffs == nil else { return }
        stored.returnedDuffs = duffs
        save(stored, networkRawValue: networkRawValue, walletIdHex: walletIdHex)
    }

    /// nil for the `unbound` scope, which is no wallet's.
    private static func key(_ base: String = baseKey, networkRawValue: Int, walletIdHex: String?) -> String? {
        guard let walletIdHex, !walletIdHex.isEmpty else { return nil }
        return JoinDashPayDismissalScope.scopedKey(base, networkRawValue: networkRawValue, walletIdHex: walletIdHex)
    }
}

/// The words for a charged Shielded registration failure: a fixed first sentence, plus a second block that
/// says the wallet is still checking, or states the returned amount and, once the balances can be read, the
/// Platform balance now and what to add there.
enum ShieldedChargedFailureExplanation {
    /// What a retry from the Platform balance stands on: the balance now and what it lacks.
    struct Retry: Equatable {
        let platformBalanceDuffs: UInt64
        let amountToAddDuffs: UInt64
    }

    static var plain: String {
        String(localized: "The registration did not go through.",
            comment: "Home and More › DashPay row: first sentence of the message after a private (Shielded) username registration failed; details about the returned money follow.")
    }

    static func text(returnedDuffs: UInt64?, retry: Retry?) -> (block1: String, block2: String?) {
        guard let returnedDuffs else {
            return (plain, String(localized: "Checking where the money went…",
                comment: "DashPay › Username registration failed (paid from the Shielded balance): second paragraph while the app checks whether the paid Dash came back."))
        }
        let returned = returnedDuffs.dashAmount.formattedDashAmountWithoutCurrencySymbol
        guard let retry else {
            // A returned amount once stated stays stated; no advice until the balances are known.
            return (plain, String(localized: "\(returned) Dash came back to your Platform balance.",
                comment: "DashPay › Username registration failed (paid from Shielded): second paragraph. %@ = Dash returned to the Platform balance (a number)."))
        }
        let balance = retry.platformBalanceDuffs.dashAmount.formattedDashAmountWithoutCurrencySymbol
        if retry.amountToAddDuffs == 0 {
            return (plain, String(
                localized: "\(returned) Dash came back to your Platform balance, which now holds \(balance) Dash — enough to register this username from it now.",
                comment: "DashPay › Username registration failed: second paragraph. First %@ = Dash returned to Platform balance, second %@ = that balance now."))
        }
        let toAdd = retry.amountToAddDuffs.dashAmount.formattedDashAmountWithoutCurrencySymbol
        return (plain, String(
            localized: "\(returned) Dash came back to your Platform balance, which now holds \(balance) Dash. Add \(toAdd) Dash there to try again.",
            comment: "DashPay › Username failed: second paragraph. First %@ = Dash returned to Platform balance, second %@ = balance now, third %@ = still missing."))
    }
}

/// Reconciliation and submission share one boundary so a read failure can never
/// fall through to a broadcast. Funding is not decided here: whatever `register`
/// does (including topping up an existing identity) runs only after `lookup`
/// found the name still to be registered.
@MainActor
enum UsernameRegistrationRecoveryFlow {
    enum NameState: Equatable {
        case available
        case owned
        case voting
    }

    /// All identity creation lives behind the create closure. An existing
    /// identity always takes the resume branch — it is never created again; at
    /// most it is topped up to cover the name.
    static func route(
        identityId: Data?,
        resume: (Data) async throws -> Data,
        create: () async throws -> Data
    ) async throws -> Data {
        if let identityId { return try await resume(identityId) }
        return try await create()
    }

    static func run(
        authorize: () async throws -> Void,
        validateContext: () throws -> Void,
        lookup: () async throws -> NameState,
        register: () async throws -> Void
    ) async throws -> NameState {
        try await authorize()
        try validateContext()
        let state = try await lookup()
        try validateContext()
        if state == .available {
            // Broadcast success is final even if the UI context changes while awaiting it.
            try await register()
        }
        return state
    }

    /// The pauses between the tries of `registerOnceIdentityIsSeen`: half a
    /// minute together.
    static let identityNotSeenPauses: [Duration] = [.seconds(2), .seconds(4), .seconds(8), .seconds(16)]

    /// Runs `register`, and runs it again after each of `pauses` while the node
    /// asked refuses it because it knows no such identity: right after an
    /// identity is created, a node can still be behind the one that took it.
    /// The refusal after the last pause is thrown, and any other error at once.
    static func registerOnceIdentityIsSeen(
        pauses: [Duration] = identityNotSeenPauses,
        sleep: (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        validateContext: () throws -> Void,
        register: () async throws -> Void
    ) async throws {
        for pause in pauses {
            do {
                return try await register()
            } catch let error where PlatformRefusal.of(error) == .identityNotFound {
                try await sleep(pause)
                try validateContext()
            }
        }
        try await register()
    }
}

/// User-facing wording for a failed username registration, shared by the create
/// screen's alert and the Home / More registration row.
///
/// Platform surfaces its refusals as a Rust debug dump of the whole state
/// transition — hundreds of characters of `ContestedDocumentResourceVotePoll
/// { … }` that tell the user nothing. Recognised causes get a sentence; an
/// unrecognised one reads "did not go through" when the registration was paid
/// from Shielded, and is passed through unchanged otherwise.
enum UsernameRegistrationFailureWording {
    /// The words for a failed registration's `error`. A coordinator error with a text of its own
    /// keeps it after a Shielded payment too; only raw platform or technical text reads plain.
    /// A refusal the SDK types keeps its sentence whatever paid for the registration.
    static func message(for error: Error, username: String, paidFromShielded: Bool) -> String {
        let cause = platformError(in: error)
        if PlatformRefusal.of(cause) == .identityNotFound { return identityNotSeen }
        if let refusal = PlatformRefusal.userMessage(for: cause) { return refusal }
        return message(
            forRaw: error.localizedDescription, username: username,
            paidFromShielded: paidFromShielded && !hasOwnText(error))
    }

    /// A registration names no identity but the wallet's own, so an unknown one
    /// is that one: the network has not caught up with its creation.
    private static var identityNotSeen: String {
        String(
            localized: "The network does not see your identity yet. Wait a minute, then try again.",
            comment: "Usernames: the identity was just created and the node asked does not know it yet")
    }

    /// The error a coordinator failure wraps, or `error` itself.
    private static func platformError(in error: Error) -> Error {
        switch error as? DWIdentityRegistrationCoordinator.CoordinatorError {
        case let .identityRegistration(underlying)?, let .dpnsRegistration(underlying)?,
             let .keyDerivation(underlying)?, let .identityTopUp(underlying)?,
             let .availabilityCheck(underlying)?, let .purchase(underlying)?:
            return platformError(in: underlying)
        default:
            return error
        }
    }

    /// A wrapper whose description is the wrapped error's text is judged by that error.
    static func hasOwnText(_ error: Error) -> Bool {
        guard let coordinatorError = error as? DWIdentityRegistrationCoordinator.CoordinatorError else {
            return false
        }
        switch coordinatorError {
        case let .identityRegistration(underlying), let .dpnsRegistration(underlying),
             let .keyDerivation(underlying), let .identityTopUp(underlying), let .availabilityCheck(underlying):
            return hasOwnText(underlying)
        default:
            return true
        }
    }

    /// The words for why an instant username failed, or `nil` for a cause not
    /// recognised: that one comes back unchanged as Platform's debug text.
    static func recognisedCause(of failed: UsernamePrefs.FailedCompanion) -> String? {
        if let refusal = failed.refusalCode.map(PlatformRefusal.init(code:)) {
            if refusal == .identityNotFound { return identityNotSeen }
            if let sentence = PlatformRefusal.sentence(for: refusal) { return sentence }
        }
        let worded = message(forRaw: failed.reason, username: failed.username)
        return failed.reason.isEmpty || worded == failed.reason ? nil : worded
    }

    static func message(forRaw raw: String, username: String, paidFromShielded: Bool = false) -> String {
        // The vote poll ended in a LOCK: masternodes decided nobody gets the
        // name. Re-submitting can only fail the same way.
        // TODO(platform-error-codes): the wallet layer reports a DPNS
        // registration's failure as text with no consensus code, so the
        // locked contest (40110) is matched by its text.
        if raw.contains("vote_poll_status: Locked") || raw.contains("is currently already locked") {
            return String(localized: "“\(username)” was locked by a masternode vote, so it cannot be registered by anyone. Please choose a different username.",
                comment: "DashPay › Request a username: error; masternodes voted to lock the name, so nobody can register it. %@ = the username requested.")
        }
        // The identity's own balance, and only that: "Insufficient identity …
        // balance … required …" (consensus), "identity insufficient balance"
        // (SDK pre-flight) or `PlatformWalletError.insufficientIdentityCredits`
        // ("Identity … has … credits but … are required."). A short wallet,
        // address or shielded balance has its own wording and must not be
        // reported as missing identity credits.
        // TODO(platform-error-codes): the same gap as above for the identity
        // balance (40210); and this function is handed a string, not the
        // error, so the typed case is matched by its rendering too.
        if raw.localizedCaseInsensitiveContains("insufficient identity")
            || raw.localizedCaseInsensitiveContains("identity insufficient balance")
            || raw.range(of: #"Identity \S+ has \d+ credits but \d+ are required"#, options: .regularExpression) != nil {
            return String(
                localized: "Not enough identity credits to register this name. Use Top Up in My Profile, then try again. Your existing identity will be reused.",
                comment: "DashPay › Request a username: error, identity balance (credits) too small for the name. Top Up and My Profile = a button and a screen.")
        }
        // DPNS document rejections, from the platform's consensus error texts.
        // An id that is "already present" means this same document went in
        // before, so the name may be the user's own: only a duplicate of the
        // unique label is a taken name.
        // TODO(platform-error-codes): the same gap as above for the DPNS
        // rejections below (40105, 40111, 40141, 40112, 40104).
        if raw.contains("has duplicate unique properties") {
            return String(localized: "“\(username)” was just taken. Please choose a different username.",
                comment: "DashPay › Request a username: error when someone else registered the name a moment earlier. %@ = the username the user asked for.")
        }
        if raw.contains("is not joinable") {
            return String(
                localized: "Requests for “\(username)” are closed — its vote has started. Please choose a different username.",
                comment: "DashPay › Request a username: error, the vote on the name has already started, so no new requests are taken. %@ = the username.")
        }
        if raw.contains("contenders, the most a contest accepts") {
            return String(
                localized: "“\(username)” already has the most requests a vote accepts. Please choose a different username.",
                comment: "DashPay › Request a username: error, the name already has the most competing requests a vote takes. %@ = the username requested.")
        }
        if raw.contains("is already a contestant for the vote_poll") {
            return String(localized: "You have already requested “\(username)”.",
                comment: "DashPay › Request a username: error when this identity has already sent a request for the same name. %@ = the username the user asked for.")
        }
        if raw.contains("are out of block time window") {
            return String(localized: "Check the date and time on your device, then try again.",
                comment: "DashPay › Request a username: error when the network rejected the registration because the device's clock is wrong.")
        }
        return paidFromShielded ? ShieldedChargedFailureExplanation.plain : raw
    }
}

/// What a failed Type-20 create (`shieldedIdentityCreateFromPool`, after the
/// readiness pre-flight passed) means for the money that left the pool.
///
/// Charged when the platform wallet SDK proved, at the node the create went to,
/// that its inputs are spent and its identity was not created
/// (`PlatformWalletError.shieldedIdentityCreateInputsConsumed`, ADR-0086). The
/// usual cause is the paid failure path, which credits the rest to the fallback
/// address; the returned amount is stated only once that address is seen to rise
/// (ADR-0087). A node's rejection text proves nothing and is never read. A miss
/// can only fall to `.notClassified` or `.unknownOutcome`, never to a wrong
/// "money came back".
enum ShieldedCreateFailureKind: Equatable {
    /// No decided result yet: keeps the existing "still confirming" handling.
    case unknownOutcome
    case charged
    case notClassified

    static func classify(_ error: Error) -> ShieldedCreateFailureKind {
        if error is ShieldedIdentityCreateUnconfirmedError { return .unknownOutcome }
        if case .shieldedCreateUnconfirmed? = error as? DWIdentityRegistrationCoordinator.CoordinatorError {
            return .unknownOutcome
        }
        if case .stateTransitionResultUnconfirmed? = error as? SDKError { return .unknownOutcome }
        guard let walletError = error as? PlatformWalletError else { return .notClassified }
        if case .shieldedIdentityCreateInputsConsumed = walletError { return .charged }
        // The class Rust gave the failure, not a list of cases: only a payment
        // proven never sent is a decided failure. No class proves nothing.
        switch walletError.payment?.delivery {
        case .notSent?: return .notClassified
        case .maybeSent?, .lockHeld?, nil: return .unknownOutcome
        }
    }
}

/// A completed purchase may be adopted only in its original context. No await
/// can separate the check from reconciliation, so a wallet switch cannot race it.
@MainActor
enum UsernamePurchaseCompletion {
    static func reconcileIfCurrent(isCurrent: () -> Bool, reconcile: () -> Void) -> Bool {
        guard isCurrent() else { return false }
        reconcile()
        return true
    }
}

/// Per-context name reads are single-flight. Only successful reads establish
/// absence; failures require an explicit retry rather than a polling storm.
@MainActor
final class IdentityNameReadiness {
    private var loaded: Set<UsernameRegistrationDraftStore.Scope> = []
    private var attempts: [UsernameRegistrationDraftStore.Scope: UUID] = [:]
    private(set) var epoch = UUID()

    func begin(_ scope: UsernameRegistrationDraftStore.Scope, refresh: Bool = false) -> UUID? {
        guard attempts[scope] == nil, refresh || !loaded.contains(scope) else { return nil }
        let generation = UUID()
        attempts[scope] = generation
        return generation
    }

    func isCurrent(_ scope: UsernameRegistrationDraftStore.Scope, generation: UUID) -> Bool {
        attempts[scope] == generation
    }

    func finish(_ scope: UsernameRegistrationDraftStore.Scope, generation: UUID, succeeded: Bool) {
        guard isCurrent(scope, generation: generation) else { return }
        if succeeded { loaded.insert(scope) }
    }

    func isLoaded(_ scope: UsernameRegistrationDraftStore.Scope) -> Bool { loaded.contains(scope) }
    /// A read made outside `begin`/`finish` succeeded. It leaves any
    /// in-flight attempt alone: that one's failure cannot undo it.
    /// `epoch` is the value from before the read: a read that a reset
    /// overtook establishes nothing.
    func markLoaded(_ scope: UsernameRegistrationDraftStore.Scope, epoch: UUID) {
        guard epoch == self.epoch else { return }
        loaded.insert(scope)
    }
    /// The wallet or its store is gone: forget what was read, and drop every
    /// read still in flight.
    func reset() {
        epoch = UUID()
        attempts.removeAll()
        loaded.removeAll()
    }
    // Invalidating generations lets a user replace a hung read; late completion
    // cannot overwrite the replacement. Keep previously established knowledge.
    func retry() { attempts.removeAll() }
    func retry(_ scope: UsernameRegistrationDraftStore.Scope) { attempts.removeValue(forKey: scope) }
}
