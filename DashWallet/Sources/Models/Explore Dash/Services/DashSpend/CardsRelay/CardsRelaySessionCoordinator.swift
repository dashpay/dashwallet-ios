//
//  CardsRelaySessionCoordinator.swift
//  DashWallet
//
//  Copyright © 2026 Dash Core Group. All rights reserved.
//
//  Licensed under the MIT License (the "License");
//  you may not use this file except in compliance with the License.
//  You may obtain a copy of the License at
//
//  https://opensource.org/licenses/MIT
//
//  Unless required by applicable law or agreed to in writing, software
//  distributed under the License is distributed on an "AS IS" BASIS,
//  WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
//  See the License for the specific language governing permissions and
//  limitations under the License.

import Foundation

/// The time source of the coordinators; tests pass their own. Only intervals between two readings are used.
struct CardsRelayClock: Sendable {
    let now: @Sendable () -> Date

    init(now: @escaping @Sendable () -> Date) {
        self.now = now
    }

    /// Monotonic: the time elapsed on `ContinuousClock` since the clock was first read, as a `Date` after the
    /// reference date. A change of the device's wall clock moves no reading, so the 60 s retry window cannot be
    /// stretched or shortened by it.
    static let system: CardsRelayClock = {
        let start = ContinuousClock.now
        return CardsRelayClock(now: {
            let elapsed = start.duration(to: ContinuousClock.now).components
            return Date(timeIntervalSinceReferenceDate: Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18)
        })
    }()
}

/// An access credential together with the two per-wallet counters it was handed out under, both kept for the
/// app run:
/// - `generation` is raised by 1 for every pair adopted, every pair loaded from the store and every successful
///   renewal;
/// - `signIn` is raised by 1 for every pair adopted and every pair loaded from the store, and kept by a renewal,
///   so every generation of one sign-in carries the same `signIn`.
struct CardsRelayCredential: Equatable, CustomStringConvertible {
    let accessToken: String
    let generation: Int
    let signIn: Int

    var description: String { "CardsRelayCredential(generation: \(generation), signIn: \(signIn), <redacted>)" }
}

extension CardsRelayCredential: CustomReflectable {
    var customMirror: Mirror { Mirror(self, children: ["generation": generation, "signIn": signIn]) }
}

/// One coordinator per network, created together with the registry and kept for the app run.
///
/// The registry is process-wide because the rule «one renewal at a time» counts renewals across every
/// screen and every API instance: two registries would each run a renewal and spend the same refresh
/// credential twice. It is not a `static let shared`; the app creates one and injects it, and tests
/// build their own with a fake store and clock.
final class CardsRelaySessionCoordinators: Sendable {
    private let coordinators: [WalletEnvironment.NetworkKind: CardsRelaySessionCoordinator]

    /// `log` is the one sink of every coordinator line; the default writes to `DWLogger`, so the line reaches the
    /// exported bundle.
    init(store: CardsRelaySessionStore, clock: CardsRelayClock = .system, transport: CardsRelayTransport = .live,
         log: @escaping @Sendable (String) -> Void = { DWLogger.log(CardsRelayLog.prefix + $0) }) {
        var built: [WalletEnvironment.NetworkKind: CardsRelaySessionCoordinator] = [:]
        for network in WalletEnvironment.NetworkKind.allCases {
            built[network] = CardsRelaySessionCoordinator(network: network, store: store,
                                                          clock: clock, transport: transport, log: log)
        }
        coordinators = built
    }

    func coordinator(for network: WalletEnvironment.NetworkKind) -> CardsRelaySessionCoordinator {
        guard let coordinator = coordinators[network] else {
            preconditionFailure("a coordinator is built for every network")
        }
        return coordinator
    }
}

/// Holds the sessions of one network for the app run and runs their renewals, one at a time.
actor CardsRelaySessionCoordinator {
    private struct RenewalResponse: Decodable, CardsRelaySecretHolder {
        let accessToken: String
        let refreshToken: String
    }

    /// What the held refresh credential has been through: CardsRelay accepts it at most twice, the second
    /// time within 60 s of the first, counted across every renewal. Reset whenever the held pair changes.
    private struct PresentationBudget {
        var unknownOutcomes = 0
        var firstPresentedAt: Date?
    }

    private struct WalletState {
        var pair: CardsRelaySessionPair?
        var budget = PresentationBudget()
        var generation = 0
        /// Raised by an adopt and by a load; a renewal keeps it.
        var signIn = 0
        var ended = false
        /// Raised by every sign-out; read by a code verification before it sends.
        var signOuts = 0
        /// The store's record holds `pair`: set by a load and by a save that succeeded, cleared when a save of a
        /// new pair is pending or failed. Without it the record may hold an older, possibly spent pair, so its
        /// renewal mark is never cleared.
        var storeHoldsPair = false
        var renewal: Task<CardsRelayCredential, Error>?
        /// The generation the running renewal started from.
        var renewalGeneration: Int?
        /// The sign-in the running renewal belongs to.
        var renewalSignIn: Int?
    }

    private static let retryWindow: TimeInterval = 60

    private let network: WalletEnvironment.NetworkKind
    private let store: CardsRelaySessionStore
    private let clock: CardsRelayClock
    private let transport: CardsRelayTransport
    private let log: @Sendable (String) -> Void
    private var wallets: [Data: WalletState] = [:]
    private var joinedCallers: [Data: Int] = [:]

    #if DEBUG
    private var beforeRenewal: (@Sendable () async -> Void)?
    #endif

    /// The last store write queued for each wallet; dropped once it finished and no later write replaced it.
    private var lastWrites: [Data: Task<Void, Error>] = [:]
    private var writesBehindPrevious: [Data: Int] = [:]

    init(network: WalletEnvironment.NetworkKind, store: CardsRelaySessionStore,
         clock: CardsRelayClock, transport: CardsRelayTransport, log: @escaping @Sendable (String) -> Void) {
        self.network = network
        self.store = store
        self.clock = clock
        self.transport = transport
        self.log = log
    }

    // MARK: - Credentials

    func credential(for walletId: Data) async throws -> CardsRelayCredential {
        if let held = heldCredential(for: walletId) { return held }
        if wallets[walletId]?.ended == true { throw CardsRelayError.noSession }

        let stored: CardsRelayStoredSession?
        do {
            stored = try await store.load(key(walletId))
        } catch {
            // The record is left as it is and nothing is held or ended; the call's own log line records the outcome.
            log("reading the session failed")
            throw CardsRelayError.sessionStoreFailed
        }
        // Another call may have adopted or loaded a pair while this one waited for the store.
        if let held = heldCredential(for: walletId) { return held }
        // The session may have ended while the load was suspended.
        if wallets[walletId]?.ended == true { throw CardsRelayError.noSession }
        guard let stored else { throw CardsRelayError.noSession }

        if stored.renewalStarted {
            wallets[walletId, default: WalletState()].ended = true
            do {
                try await write(walletId) { [key = key(walletId)] in try await $0.end(key) }
            } catch {
                log("ending a session with an unfinished renewal failed")
            }
            publishEndedSession()
            record(.failure(.renewalAbandoned, code: nil, messageLength: nil))
            throw CardsRelayError.renewalAbandoned
        }

        var state = wallets[walletId, default: WalletState()]
        state.pair = stored.pair
        state.storeHoldsPair = true
        state.budget = PresentationBudget()
        state.generation += 1
        state.signIn += 1
        wallets[walletId] = state
        return CardsRelayCredential(accessToken: stored.pair.accessToken, generation: state.generation,
                                    signIn: state.signIn)
    }

    /// Loads the wallet's session and renews it, through the same renewal as a refused call, unless `isValid` says
    /// its access credential is still valid (the caller reads the credential's expiry against the wall clock; this
    /// actor's clock is monotonic). Returns false when there is no session. The renewal is the one a refused call
    /// runs, with its one retry within 60 s.
    func renewIfExpired(for walletId: Data, isValid: @Sendable (String) -> Bool) async throws -> Bool {
        let credential: CardsRelayCredential
        do {
            credential = try await self.credential(for: walletId)
        } catch CardsRelayError.noSession {
            return false
        }
        if isValid(credential.accessToken) { return true }
        _ = try await sessionRefused(credential, for: walletId)
        return true
    }

    /// How many sign-outs the wallet has had this run.
    func signOutCount(for walletId: Data) -> Int { wallets[walletId]?.signOuts ?? 0 }

    /// Ends the wallet's session: held at once as ended and dropped, the record ended on the wallet's write chain
    /// behind its earlier writes. A failed end is rethrown as `sessionStoreFailed`; the session stays ended in memory,
    /// and the record is marked so a relaunch ends it (`markEndedRecord`).
    func signOut(_ walletId: Data) async throws {
        var state = wallets[walletId, default: WalletState()]
        state.pair = nil
        state.ended = true
        state.signOuts += 1
        wallets[walletId] = state
        do {
            try await write(walletId) { [key = key(walletId)] in try await $0.end(key) }
        } catch {
            log("ending the session on sign-out failed, it is not used again in this run")
            await markEndedRecord(walletId, signIn: state.signIn)
            throw CardsRelayError.sessionStoreFailed
        }
    }

    /// Adopts the pair of a code verification that read `signOutsBefore` before it sent. Throws `noSession` when a
    /// sign-out happened since: before the adopt (nothing is held or saved), or while its save was awaited (the
    /// sign-out has ended the session and queued the end of its record). Throws `sessionStoreFailed`, holding nothing,
    /// when the pair could not be saved: a sign-in the device did not keep is no sign-in.
    func adopt(_ pair: CardsRelaySessionPair, for walletId: Data,
               signOutsBefore: Int) async throws -> CardsRelayCredential {
        guard signOutCount(for: walletId) == signOutsBefore else { throw CardsRelayError.noSession }
        let installed = await install(pair, for: walletId)
        guard signOutCount(for: walletId) == signOutsBefore else { throw CardsRelayError.noSession }
        guard installed.saved else { throw CardsRelayError.sessionStoreFailed }
        return installed.credential
    }

    #if DEBUG
    /// Adopts without a sign-out check; compiled in Debug builds only, for tests. Production callers use the
    /// overload with `signOutsBefore`.
    func adopt(_ pair: CardsRelaySessionPair, for walletId: Data) async -> CardsRelayCredential {
        await install(pair, for: walletId).credential
    }
    #endif

    /// Holds the new pair in memory before the save is awaited, so every writer of the replaced session fails its
    /// generation check while the save is suspended. A failed save drops the held pair again.
    private func install(_ pair: CardsRelaySessionPair,
                         for walletId: Data) async -> (credential: CardsRelayCredential, saved: Bool) {
        var state = wallets[walletId, default: WalletState()]
        state.pair = pair
        state.storeHoldsPair = false
        state.budget = PresentationBudget()
        state.generation += 1
        state.signIn += 1
        state.ended = false
        wallets[walletId] = state
        let credential = CardsRelayCredential(accessToken: pair.accessToken, generation: state.generation,
                                              signIn: state.signIn)
        do {
            try await write(walletId, savingGeneration: state.generation) { [key = key(walletId)] in
                try await $0.save(pair, for: key)
            }
        } catch {
            log("saving the new session failed, it is not used")
            await endReplacedRecord(walletId, signIn: state.signIn)
            if isCurrent(walletId, state.generation) { wallets[walletId]?.pair = nil }
            return (credential, false)
        }
        return (credential, true)
    }

    /// A sign-in whose save failed must not leave the previous account's record restorable. Ends the record on the
    /// wallet's write chain, unless another sign-in or an end replaced the adopted session meanwhile, or a later save
    /// put its pair in the store: the record then belongs to that one. When the end fails, the record is marked as
    /// renewing, so a relaunch ends it instead of restoring it; only a store that takes neither write keeps it. The
    /// caller drops the unsaved pair afterwards.
    private func endReplacedRecord(_ walletId: Data, signIn: Int) async {
        guard ownsReplacedRecord(walletId, signIn: signIn) else { return }
        do {
            try await write(walletId) { [key = key(walletId)] in try await $0.end(key) }
        } catch {
            // Checked again: a sign-in or sign-out during the end now owns the record.
            await markForRelaunchEnd(walletId, "removing the replaced session's record") {
                self.ownsReplacedRecord(walletId, signIn: signIn)
            }
        }
    }

    /// A session ended by a sign-out or by `endSession` whose record could not be ended must not be restored by a
    /// relaunch: the record is marked as renewing, so loading it ends it, unless a new sign-in replaced the ended
    /// session meanwhile (its save owns the record).
    private func markEndedRecord(_ walletId: Data, signIn: Int) async {
        await markForRelaunchEnd(walletId, "ending the session's record") {
            guard let state = self.wallets[walletId] else { return false }
            return state.ended && state.signIn == signIn
        }
    }

    /// The fallback of every failed end of a record: marks it on the wallet's write chain when `stillOwns` holds right
    /// before the mark is queued; only a store that takes neither write keeps a restorable record.
    private func markForRelaunchEnd(_ walletId: Data, _ what: String, stillOwns: () -> Bool) async {
        guard stillOwns() else { return }
        do {
            try await write(walletId) { [key = key(walletId)] in try await $0.markRenewalStarted(for: key) }
            log("\(what) failed, it is marked so a relaunch ends it")
        } catch {
            log("\(what) failed, and marking it failed too")
        }
    }

    private func ownsReplacedRecord(_ walletId: Data, signIn: Int) -> Bool {
        guard let state = wallets[walletId] else { return false }
        return !state.ended && state.pair != nil && state.signIn == signIn && !state.storeHoldsPair
    }

    /// How many callers are waiting right now on the wallet's in-flight renewal that another caller started. Read
    /// by tests to prove a call joined the renewal instead of arriving after it.
    func waitingCallers(for walletId: Data) -> Int { joinedCallers[walletId, default: 0] }

    /// How many store writes of the wallet are queued right now behind a previous write that has not finished. Read
    /// by tests to prove a write waits for the previous one instead of reaching the store at once.
    func queuedWrites(for walletId: Data) -> Int { writesBehindPrevious[walletId, default: 0] }

    #if DEBUG
    /// Awaited by every renewal task before it starts. Set by tests to let another call run on the coordinator
    /// between a refusal and the start of the renewal it started; compiled in Debug builds only.
    func setBeforeRenewal(_ hook: (@Sendable () async -> Void)?) { beforeRenewal = hook }
    #endif

    // MARK: - Refusals

    /// `credential` is the one the refused call sent. A call of another sign-in than the held one gets
    /// `authInvalid` and touches nothing; a call of the held sign-in joins the running renewal, is answered with the
    /// held credential when it is already newer, or starts the renewal.
    func sessionRefused(_ credential: CardsRelayCredential, for walletId: Data) async throws -> CardsRelayCredential {
        guard let state = wallets[walletId] else { throw CardsRelayError.noSession }
        if state.ended { throw CardsRelayError.authInvalid }
        guard let current = heldCredential(for: walletId) else { throw CardsRelayError.noSession }
        guard credential.signIn == current.signIn else { throw CardsRelayError.authInvalid }
        if let renewal = state.renewal, state.renewalGeneration == state.generation,
           state.renewalSignIn == credential.signIn {
            joinedCallers[walletId, default: 0] += 1
            defer { joinedCallers[walletId, default: 0] -= 1 }
            return try await stillHeld(renewal.value, for: walletId)
        }
        if credential.generation < current.generation { return current }

        let startGeneration = current.generation
        let startSignIn = current.signIn
        #if DEBUG
        let hook = beforeRenewal
        #endif
        let renewal = Task {
            #if DEBUG
            await hook?()
            #endif
            return try await self.renew(walletId, from: startGeneration, signIn: startSignIn)
        }
        wallets[walletId]?.renewal = renewal
        wallets[walletId]?.renewalGeneration = startGeneration
        wallets[walletId]?.renewalSignIn = startSignIn
        return try await stillHeld(renewal.value, for: walletId)
    }

    /// A renewal's credential, read again when its caller resumes: a sign-out or a new sign-in that ran on the actor
    /// between the renewal's end and this resumption makes the caller send nothing more (AC-25, AC-28).
    private func stillHeld(_ renewed: CardsRelayCredential, for walletId: Data) throws -> CardsRelayCredential {
        try supersededResult(walletId, signIn: renewed.signIn)
    }

    /// `credential` is the one the repeated call used; a refusal that belongs to another generation or sign-in
    /// than the held one, or to an ended session, ends nothing.
    func sessionRefusedAfterRepeat(_ credential: CardsRelayCredential, for walletId: Data) async throws -> Never {
        if wallets[walletId]?.ended == true { throw CardsRelayError.authInvalid }
        if let current = heldCredential(for: walletId),
           current.generation != credential.generation || current.signIn != credential.signIn {
            throw CardsRelayError.authInvalid
        }
        try await endSession(walletId)
        throw CardsRelayError.authInvalid
    }

    // MARK: - Renewal

    private func renew(_ walletId: Data, from generation: Int, signIn: Int) async throws -> CardsRelayCredential {
        defer {
            if wallets[walletId]?.renewalGeneration == generation {
                wallets[walletId]?.renewal = nil
                wallets[walletId]?.renewalGeneration = nil
                wallets[walletId]?.renewalSignIn = nil
            }
        }
        guard let baseURL = CardsRelayConstants.baseURL(for: network) else {
            throw CardsRelayError.notAvailableOnNetwork
        }
        // A renewal acts only for the session it started from: a replaced one reads, checks and marks nothing.
        guard isCurrent(walletId, generation) else { return try supersededResult(walletId, signIn: signIn) }
        guard let pair = wallets[walletId]?.pair else { throw CardsRelayError.noSession }

        // A credential whose presentations are used up, or whose window has passed, is never sent again.
        try await abandonUnlessPresentable(walletId)

        let superseding = try await markRenewalStarted(walletId, from: generation, signIn: signIn)
        if let superseding { return superseding }
        // The mark was awaited: the window is checked again right before the first send.
        try await abandonUnlessPresentable(walletId)

        while true {
            let sentAt = clock.now()
            let attempt = await sendRenewal(pair, baseURL: baseURL)
            guard isCurrent(walletId, generation) else {
                recordSuperseded(attempt)
                return try supersededResult(walletId, signIn: signIn)
            }
            switch attempt {
            case .renewed(let renewedPair):
                record(.completed)
                return try await accept(renewedPair, for: walletId, from: generation, signIn: signIn)
            case .failed(let refused):
                try await settleFailedRenewal(refused, walletId: walletId, sentAt: sentAt)
            case .notSent:
                // Counted as no presentation: the error says the request did not leave the device (see
                // `CardsRelayTransport.neverSent` for the accepted exception).
                await clearMark(walletId, after: Self.unsent)
                throw CardsRelayError.connectionFailed
            }
        }
    }

    /// Marks the record before the refresh credential is sent. Returns nil when the renewal is to be sent, the
    /// current credential when the session was replaced meanwhile; throws when it is not to be sent.
    private func markRenewalStarted(_ walletId: Data, from generation: Int,
                                    signIn: Int) async throws -> CardsRelayCredential? {
        var markFailed = false
        do {
            try await write(walletId) { [key = key(walletId)] in try await $0.markRenewalStarted(for: key) }
        } catch {
            markFailed = true
        }
        guard isCurrent(walletId, generation) else {
            if markFailed {
                log("marking a renewal as started failed, the session was replaced meanwhile")
            } else {
                await clearMarkOfReplacedSession(walletId)
            }
            return try supersededResult(walletId, signIn: signIn)
        }
        if markFailed {
            log("marking a renewal as started failed, the renewal is not sent")
            record(.failure(.sessionStoreFailed, code: nil, messageLength: nil))
            throw CardsRelayError.sessionStoreFailed
        }
        return nil
    }

    /// The wallet is still on the session a renewal started from: not ended, not replaced, not renewed.
    private func isCurrent(_ walletId: Data, _ generation: Int) -> Bool {
        guard let state = wallets[walletId] else { return false }
        return !state.ended && state.pair != nil && state.generation == generation
    }

    /// What a call gets when the renewal it waited for no longer belongs to the wallet's session.
    /// The held credential is returned only when it is of the renewal's sign-in; a session of another sign-in
    /// or an ended one gives `authInvalid`.
    private func supersededResult(_ walletId: Data, signIn: Int) throws -> CardsRelayCredential {
        if let held = heldCredential(for: walletId) {
            guard held.signIn == signIn else { throw CardsRelayError.authInvalid }
            return held
        }
        throw wallets[walletId]?.ended == true ? CardsRelayError.authInvalid : CardsRelayError.noSession
    }

    /// The stale renewal marked the record of a session that signed in meanwhile: the mark goes, unless the
    /// new session has a renewal of its own in flight or its own credential may already be spent.
    private func clearMarkOfReplacedSession(_ walletId: Data) async {
        guard let state = wallets[walletId], !state.ended, state.pair != nil, state.storeHoldsPair else { return }
        if state.renewal != nil, state.renewalGeneration == state.generation { return }
        if state.budget.unknownOutcomes > 0 { return }
        do {
            try await write(walletId) { [key = key(walletId)] in try await $0.clearRenewalMark(for: key) }
        } catch {
            log("clearing the renewal mark of the replaced session failed")
        }
    }

    /// Returns when the renewal is to be sent once more; every other outcome throws.
    private func settleFailedRenewal(_ refused: CardsRelayAPI.Refused, walletId: Data, sentAt: Date) async throws {
        let error = refused.error
        if error.kind == .signInAgain {
            record(refused)
            try await endSession(walletId)
            throw CardsRelayError.authInvalid
        }
        if case .wait = error.kind {
            // Every 429, whatever its code: CardsRelay limited the request before it looked at the credential.
            await clearMark(walletId, after: refused)
            throw error
        }
        switch error {
        case .rateLimited, .invalidInput:
            // Not a presentation: CardsRelay refused before it looked at the credential.
            await clearMark(walletId, after: refused)
            throw error
        case .authInvalid, .noSession, .renewalAbandoned,
             .serviceUnavailable, .connectionFailed, .stillProcessing, .sessionStoreFailed,
             .codeInvalid, .codeExpired, .tooManyAttempts,
             .merchantNotFound, .orderNotFound, .endpointNotFound,
             .amountBelowLimit, .amountAboveLimit, .denominationNotOffered,
             .outOfStock, .quantityAboveLimit, .mixedCartNotSupported, .dailyLimitReached,
             .cryptoUnavailable, .merchantDisabled, .orderRefused, .unpaidOrdersPaused, .idempotencyConflict,
             .clientUnknown, .methodNotAllowed, .payloadTooLarge, .regionNotAllowed,
             .notAvailableOnNetwork, .shieldedPaymentsUnavailable, .unrecognised, .unexpectedResponse, .orderMayExist:
            // The credential may have been spent: one more presentation, if the budget allows it.
            wallets[walletId]?.budget.unknownOutcomes += 1
            if wallets[walletId]?.budget.firstPresentedAt == nil {
                wallets[walletId]?.budget.firstPresentedAt = sentAt
            }
            if !canPresentAgain(walletId) {
                try await abandon(walletId, after: refused)
            }
        }
    }

    /// Ends the session, without sending, when the credential may not be presented again.
    private func abandonUnlessPresentable(_ walletId: Data) async throws {
        guard !canPresentAgain(walletId) else { return }
        let unsent = CardsRelayAPI.Refused(error: .renewalAbandoned, code: nil, messageLength: nil)
        try await abandon(walletId, after: unsent)
    }

    private func canPresentAgain(_ walletId: Data) -> Bool {
        guard let budget = wallets[walletId]?.budget else { return true }
        if budget.unknownOutcomes >= 2 { return false }
        guard let first = budget.firstPresentedAt else { return true }
        return clock.now().timeIntervalSince(first) <= Self.retryWindow
    }

    private enum RenewalAttempt {
        case renewed(CardsRelaySessionPair)
        case failed(CardsRelayAPI.Refused)
        /// The transport counted the request as never sent.
        case notSent
    }

    private static let unsent = CardsRelayAPI.Refused(error: .connectionFailed, code: nil, messageLength: nil)

    private func sendRenewal(_ pair: CardsRelaySessionPair, baseURL: URL) async -> RenewalAttempt {
        let result = await transport.send(.refreshToken(baseURL: baseURL, refreshToken: pair.refreshToken))
        switch result {
        case .connectionFailure:
            return .failed(CardsRelayAPI.Refused(error: .connectionFailed, code: nil, messageLength: nil))
        case .notSent:
            return .notSent
        case let .response(httpStatus, body):
            if (200..<300).contains(httpStatus) {
                guard let renewed = try? JSONDecoder().decode(RenewalResponse.self, from: body) else {
                    return .failed(CardsRelayAPI.Refused(error: .unexpectedResponse(httpStatus: httpStatus),
                                                         code: nil, messageLength: nil))
                }
                return .renewed(CardsRelaySessionPair(accessToken: renewed.accessToken,
                                                      refreshToken: renewed.refreshToken))
            }
            return .failed(CardsRelayAPI.refusal(httpStatus: httpStatus, body: body))
        }
    }

    /// The retry failed or came too late: the session ends, the refresh credential is never presented again.
    private func abandon(_ walletId: Data, after refused: CardsRelayAPI.Refused) async throws -> Never {
        record(.failure(.renewalAbandoned, code: refused.code, messageLength: refused.messageLength))
        try await endSession(walletId)
        throw CardsRelayError.renewalAbandoned
    }

    /// A refusal that is not about the session: the mark is cleared and the pair stays held, so the mark is
    /// never read again this run even when the store cannot clear it. When an earlier presentation of this
    /// credential had an unknown outcome the mark stays, so a relaunch ends the session; so it does when the store's
    /// record may hold another pair than the held one (a failed save): that pair may be spent.
    private func clearMark(_ walletId: Data, after refused: CardsRelayAPI.Refused) async {
        record(refused)
        guard let state = wallets[walletId], state.storeHoldsPair else { return }
        if state.budget.unknownOutcomes > 0 { return }
        do {
            try await write(walletId) { [key = key(walletId)] in try await $0.clearRenewalMark(for: key) }
        } catch {
            log("clearing the renewal mark failed, the held session is used for this run")
        }
    }

    /// Saves the renewed pair, which clears the mark, and holds it as the next generation. A failed save
    /// keeps the pair in memory; the spent refresh credential is never used again.
    private func accept(_ pair: CardsRelaySessionPair, for walletId: Data,
                        from generation: Int, signIn: Int) async throws -> CardsRelayCredential {
        guard isCurrent(walletId, generation) else { return try supersededResult(walletId, signIn: signIn) }
        var saved = true
        do {
            try await write(walletId) { [key = key(walletId)] in try await $0.save(pair, for: key) }
        } catch {
            saved = false
            log("saving the renewed session failed, it is kept in memory for this run")
        }
        guard isCurrent(walletId, generation) else { return try supersededResult(walletId, signIn: signIn) }
        var state = wallets[walletId, default: WalletState()]
        state.pair = pair
        state.storeHoldsPair = saved
        state.budget = PresentationBudget()
        state.generation += 1
        wallets[walletId] = state
        return CardsRelayCredential(accessToken: pair.accessToken, generation: state.generation, signIn: state.signIn)
    }

    private func endSession(_ walletId: Data) async throws {
        var state = wallets[walletId, default: WalletState()]
        state.pair = nil
        state.ended = true
        wallets[walletId] = state
        do {
            try await write(walletId) { [key = key(walletId)] in try await $0.end(key) }
        } catch {
            log("ending the session failed, it is not used again in this run")
            await markEndedRecord(walletId, signIn: state.signIn)
        }
        publishEndedSession()
    }

    /// The call that found the session ended may be any: the screens learn it here. Not awaited, so nothing runs in
    /// between.
    private func publishEndedSession() {
        Task { @MainActor in CardsRelaySessionCleanup.postSessionsDidChange() }
    }

    // MARK: - Helpers

    /// Sends a store write of the wallet after the previous one of that wallet has returned, whether it succeeded
    /// or failed, and rethrows the store's error to the caller. The write runs in its own task, so a cancelled
    /// caller neither stops it nor leaves the chain waiting on it. Writes of other wallets are not delayed.
    /// `writesBehindPrevious` counts a write from the moment it is queued behind an earlier one until its wait ends.
    /// `savingGeneration`: the write saves that generation's pair; once it succeeds, and the wallet is still on that
    /// generation, `storeHoldsPair` is set before any later write of the chain starts.
    private func write(_ walletId: Data, savingGeneration: Int? = nil,
                       _ operation: @escaping @Sendable (CardsRelaySessionStore) async throws -> Void) async throws {
        let previous = lastWrites[walletId]
        let store = store
        let isQueued = previous != nil
        if isQueued { writesBehindPrevious[walletId, default: 0] += 1 }
        let task = Task<Void, Error> {
            _ = await previous?.result
            if isQueued { self.writesBehindPrevious[walletId, default: 0] -= 1 }
            try await operation(store)
            if let generation = savingGeneration, self.isCurrent(walletId, generation) {
                self.wallets[walletId]?.storeHoldsPair = true
            }
        }
        lastWrites[walletId] = task
        let result = await task.result
        if lastWrites[walletId] == task { lastWrites[walletId] = nil }
        try result.get()
    }

    /// The one `refreshToken` line of a renewal outcome.
    private func record(_ refused: CardsRelayAPI.Refused) {
        record(.failure(refused.error, code: refused.code, messageLength: refused.messageLength))
    }

    /// The line of a renewal that was sent but whose session ended or was replaced meanwhile.
    private func recordSuperseded(_ attempt: RenewalAttempt) {
        switch attempt {
        case .renewed: record(.completed)
        case .failed(let refused): record(refused)
        case .notSent: record(Self.unsent)
        }
    }

    private func record(_ outcome: CardsRelayLog.Outcome) {
        log(CardsRelayLog.line(call: .refreshToken, network: network, outcome: outcome))
    }

    private func heldCredential(for walletId: Data) -> CardsRelayCredential? {
        guard let state = wallets[walletId], !state.ended, let pair = state.pair else { return nil }
        return CardsRelayCredential(accessToken: pair.accessToken, generation: state.generation, signIn: state.signIn)
    }

    private func key(_ walletId: Data) -> CardsRelaySessionKey {
        CardsRelaySessionKey(walletId: walletId, network: network)
    }
}
