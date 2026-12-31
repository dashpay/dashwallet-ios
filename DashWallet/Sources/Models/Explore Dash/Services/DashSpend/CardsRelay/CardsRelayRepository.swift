//
//  CardsRelayRepository.swift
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

import Combine
import Foundation

private let logger = AppLogger(category: "cardsrelay-repository")

/// What the merchant details screen asks of CardsRelay beyond the shared repository calls.
@MainActor
protocol CardsRelaySessionControl: DashSpendRepository {
    /// The wallet and network a sign-out the user asks for now acts on: read when the user acts, before any await.
    func signOutTarget() -> CardsRelayCallContext
    /// Signs out of the session of `target`, whatever wallet or network is active by the time it runs.
    func signOut(from target: CardsRelayCallContext) async throws
    func checkSession() async throws
    /// The session is no longer used but the device still holds it.
    var isRemovalPending: Bool { get }
    var isRemovalPendingPublisher: AnyPublisher<Bool, Never> { get }
}

/// The signed-in state of CardsRelay for the active wallet and network, and the sign-in calls the screens make.
/// One instance per app run: it owns the client's single `CardsRelaySessionCoordinators` registry.
@MainActor
final class CardsRelayRepository: CardsRelaySessionControl {
    private let api: CardsRelayAPI
    private let store: KeychainCardsRelaySessionStore
    private let callContext: CardsRelayCallContextSource
    private let registryRevision: @Sendable (WalletEnvironment.NetworkKind) -> Int

    @Published private(set) var isUserSignedIn = false
    @Published private var userEmail: String?
    @Published private(set) var isRemovalPending = false

    /// The wallet and network a login code was asked on; `verifyEmail` accepts the code for this key only.
    private var expectedContext: CardsRelaySessionKey?
    /// Where that `login` started: a switch since then closes the sign-in for `verifyEmail` too.
    private var expectedMark: SwitchMark?
    private var stagedEmail: String?
    /// Counts wallet and network switches: a sign-in step that saw one during its awaits answers nothing.
    private var contextGeneration = 0

    /// What a sign-in step compares to see a switch: the switches the repository was told of, the active-wallet
    /// registry's writes (also those no notification follows), and the context itself.
    private struct SwitchMark: Equatable {
        let generation: Int
        let registryRevision: Int
        let context: CardsRelayCallContext
    }
    /// Orders the asynchronous republishes: only the latest one may publish.
    private var republishCounter = 0
    /// The wallet and network the published state was read for.
    private var publishedKey: CardsRelaySessionKey?
    /// One sign-in step (`login` or `verifyEmail`) at a time, and the steps waiting for it: a verification saves its
    /// pair under the email staged for its key, so a login must not stage another one meanwhile, and the reverse.
    private var stepInFlight = false
    /// How many code steps `login` has armed this run: tells a step from the next one armed on the same wallet.
    private var armedSteps = 0
    private var stepWaiters: [CheckedContinuation<Void, Never>] = []
    private var observers: [NSObjectProtocol] = []

    var isUserSignedInPublisher: AnyPublisher<Bool, Never> { $isUserSignedIn.eraseToAnyPublisher() }
    var userEmailPublisher: AnyPublisher<String?, Never> { $userEmail.eraseToAnyPublisher() }
    /// The email the wallet user signed in with; `nil` when signed out or not known.
    var signInEmail: String? { userEmail }
    var isRemovalPendingPublisher: AnyPublisher<Bool, Never> { $isRemovalPending.eraseToAnyPublisher() }

    init(api: CardsRelayAPI, store: KeychainCardsRelaySessionStore, callContext: CardsRelayCallContextSource,
         registryRevision: @escaping @Sendable (WalletEnvironment.NetworkKind) -> Int = {
             WalletEnvironment.activeWalletRevision(for: $0)
         }) {
        self.api = api
        self.store = store
        self.callContext = callContext
        self.registryRevision = registryRevision

        let center = NotificationCenter.default
        let names: [Notification.Name] = [SwiftDashSDKWalletState.activeWalletDidChangeNotification,
                                          NSNotification.Name.DWCurrentNetworkDidChange]
        observers = names.map { name in
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.contextDidChange() }
            }
        }
        // A change the cleanup made to the store (a sign-out before a wallet deletion, the launch sweep) is read again.
        observers.append(center.addObserver(forName: CardsRelaySessionCleanup.sessionsDidChange, object: nil,
                                            queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.republish() }
        })
        republish()
    }

    deinit {
        observers.forEach(NotificationCenter.default.removeObserver)
    }

    // MARK: - DashSpendRepository

    func signUp(email: String) async throws -> Bool {
        try await login(email: email)
    }

    func login(email: String) async throws -> Bool {
        // Taken before the wait for another step, so a switch during that wait closes this login too.
        let mark = switchMark()
        // A code verification still running saves its pair under the staged email of this key: a new login waits for
        // it, so its own email never labels that session; it then reads what the verification left.
        await enterStep()
        defer { leaveStep() }
        try closeArmedStepIfSwitched(call: "login")
        try ensureUnchangedOrClose(since: mark, call: "login")
        let context = mark.context
        guard let walletId = context.walletId else { throw CardsRelayError.noSession }
        let key = CardsRelaySessionKey(walletId: walletId, network: context.network)

        // A switch during any await closed this sign-in: nothing is asked or armed for it, and no answer counts.
        // A store read that fails leaves the armed code step as it was: its code still works.
        let state: CardsRelayStoredSignInState
        do {
            state = try await readState(for: key)
        } catch {
            try ensureUnchangedOrClose(since: mark, call: "login")
            throw error
        }
        try ensureUnchangedOrClose(since: mark, call: "login")
        disarm()
        switch state {
        case .signedIn:
            // The store takes a save over a live session as its renewal: a new code's session would keep this one's email.
            log("call=login outcome=skippedSignedIn")
            return false
        case .removalPending, .signedOut:
            break
        }
        await store.stageEmail(email, for: key)
        try ensureUnchangedOrClose(since: mark, call: "login")
        armedSteps += 1
        expectedContext = key
        expectedMark = mark
        stagedEmail = email
        do {
            _ = try await api.sendLoginCode(email: email, expecting: key,
                                            isStillCurrent: isUnchanged(since: mark))
        } catch {
            try ensureUnchangedOrClose(since: mark, call: "login")
            throw error
        }
        try ensureUnchangedOrClose(since: mark, call: "login")
        return true
    }

    func verifyEmail(code: String) async throws -> Bool {
        // The step this code was typed for, taken before the wait for another step: a step armed meanwhile (a new
        // login, on this wallet or after a switch) is not this code's, and nothing is sent for it.
        let stepBefore = expectedMark == nil ? nil : armedSteps
        await enterStep()
        defer { leaveStep() }
        guard let stepBefore else { throw CardsRelayError.noSession }
        guard armedSteps == stepBefore else {
            log("call=verifyEmail outcome=stepReplaced")
            throw CardsRelayError.noSession
        }
        try closeArmedStepIfSwitched(call: "verifyEmail")
        guard let key = expectedContext, let email = stagedEmail, let mark = expectedMark else {
            throw CardsRelayError.noSession
        }
        let cleaned = code.replacingOccurrences(of: " ", with: "")
        do {
            try await api.verifyLoginCode(cleaned, email: email, expecting: key,
                                          isStillCurrent: isUnchanged(since: mark))
        } catch {
            try ensureUnchangedOrClose(since: mark, call: "verifyEmail")
            // CardsRelay took the code, but no session was kept: the code is spent, so the step closes and the user asks
            // for a new code (ADR-0097).
            if (error as? CardsRelayError)?.usedTheCode == true, expectedMark == mark { disarm() }
            throw error
        }
        // The code was verified and its session saved for the wallet it was asked on. A switch from here on cancels
        // the sign-in, and AC-17 keeps no session for either wallet: the saved one is ended before the answer.
        do {
            try ensureUnchangedOrClose(since: mark, call: "verifyEmail")
            disarm()
            await publishNow()
            try ensureUnchangedOrClose(since: mark, call: "verifyEmail")
        } catch {
            await endCancelledSignIn(key)
            throw error
        }
        return true
    }

    /// Ends the session a cancelled sign-in saved, on the wallet and network it was asked on. A failed end leaves the
    /// record retired by the store, so it is never used again.
    private func endCancelledSignIn(_ key: CardsRelaySessionKey) async {
        try? await api.signOut(walletId: key.walletId, network: key.network)
        await publishNow()
    }

    /// An armed code step whose `login` saw a switch since is closed: disarmed, and answered `.noSession` so the
    /// sign-in screens close back to the merchant details. A notified switch has disarmed it already; this is a registry write
    /// that no notification followed.
    private func closeArmedStepIfSwitched(call: String) throws {
        guard let armed = expectedMark, !hasNoSwitch(since: armed) else { return }
        disarm()
        log("call=\(call) outcome=contextChanged")
        throw CardsRelayError.noSession
    }

    /// A sign-in step's check: a switch since `mark` closes the step, and disarms the code step it armed (unless a
    /// later `login` armed it since). A notified switch closes the screens itself (`CancellationError`); a registry
    /// write that no notification followed answers `.noSession`, which closes them back to the merchant details.
    private func ensureUnchangedOrClose(since mark: SwitchMark, call: String) throws {
        guard !hasNoSwitch(since: mark) else { return }
        if expectedMark == mark { disarm() }
        guard mark.generation != contextGeneration else {
            log("call=\(call) outcome=contextChanged")
            throw CardsRelayError.noSession
        }
        try ensureUnchanged(since: mark, call: call)
    }

    private func disarm() {
        expectedContext = nil
        expectedMark = nil
        stagedEmail = nil
    }

    private func switchMark() -> SwitchMark {
        let context = callContext.current()
        return SwitchMark(generation: contextGeneration, registryRevision: registryRevision(context.network),
                          context: context)
    }

    /// Whether no wallet or network switch happened since `mark` was taken, a switch and back included.
    private func hasNoSwitch(since mark: SwitchMark) -> Bool {
        mark == switchMark()
    }

    /// The same check for the client to run between its own awaits.
    private func isUnchanged(since mark: SwitchMark) -> @Sendable () async -> Bool {
        { [weak self] in await self?.hasNoSwitch(since: mark) ?? false }
    }

    /// Throws `CancellationError` when a wallet or network switch happened since `mark` was taken.
    private func ensureUnchanged(since mark: SwitchMark, call: String) throws {
        guard !hasNoSwitch(since: mark) else { return }
        log("call=\(call) outcome=contextChanged")
        throw CancellationError()
    }

    /// Signs out of the wallet and network active when the user asked, and logs the outcome.
    func logout() {
        let target = signOutTarget()
        Task { [weak self] in
            guard let self else { return }
            do {
                try await signOut(from: target)
                log("call=logout outcome=success")
            } catch {
                let outcome = (error as? CardsRelayError) == .sessionStoreFailed ? "sessionStoreFailed" : "failed"
                // The user's Log Out failed (ADR-0085).
                logger.error("\(CardsRelayLog.prefix, privacy: .public)call=logout outcome=\(outcome, privacy: .public)")
            }
        }
    }

    // MARK: - CardsRelay calls

    func signOutTarget() -> CardsRelayCallContext {
        callContext.current()
    }

    func signOut(from target: CardsRelayCallContext) async throws {
        guard let walletId = target.walletId else { return }
        do {
            try await api.signOut(walletId: walletId, network: target.network)
        } catch {
            await publishNow()
            throw error
        }
        await publishNow()
    }

    /// Reads the store first: without a stored session nothing is sent and no client line is written. The published
    /// state is not read, so a session this repository has not published yet is still checked.
    func checkSession() async throws {
        let context = callContext.current()
        // No active wallet is no session: nothing is asked, on any network.
        guard let walletId = context.walletId else {
            await publishNow()
            return
        }
        let key = CardsRelaySessionKey(walletId: walletId, network: context.network)
        switch try? await store.signInState(for: key) {
        case .signedIn, nil:
            break
        case .removalPending, .signedOut:
            await publishNow()
            return
        }
        // A switch during the store read: the stored session that was read is not the active wallet's, so the check
        // is not sent; the new key's state is published instead.
        guard callContext.current() == context else {
            await publishNow()
            return
        }
        do {
            _ = try await api.checkSession()
        } catch {
            await publishNow()
            throw error
        }
        await publishNow()
    }

    // MARK: - State

    private func contextDidChange() {
        contextGeneration += 1
        expectedContext = nil
        expectedMark = nil
        stagedEmail = nil
        republish()
    }

    private func enterStep() async {
        while stepInFlight {
            await withCheckedContinuation { stepWaiters.append($0) }
        }
        stepInFlight = true
    }

    private func leaveStep() {
        stepInFlight = false
        let waiters = stepWaiters
        stepWaiters = []
        waiters.forEach { $0.resume() }
    }

    private func republish() {
        Task { [weak self] in await self?.publishNow() }
    }

    /// Reads the state under the current key and publishes it. An unreadable store keeps the last published state
    /// while it belongs to the same key; a state published for another wallet or network is never shown for this one,
    /// so after a switch an unreadable store publishes «not signed in».
    private func publishNow() async {
        republishCounter += 1
        let ticket = republishCounter
        let context = callContext.current()
        let state: CardsRelayStoredSignInState
        let key = context.walletId.map { CardsRelaySessionKey(walletId: $0, network: context.network) }
        if let key {
            do {
                state = try await store.signInState(for: key)
            } catch {
                guard ticket == republishCounter else { return }
                // A switch that no notification followed landed during the read: read again under the new key.
                guard callContext.current() == context else { return republish() }
                // A refresh of the published state, retried by the next one (ADR-0085).
                logger.warning("\(CardsRelayLog.prefix, privacy: .public)call=readState outcome=storeUnreadable")
                guard publishedKey != key else { return }
                publishedKey = key
                isUserSignedIn = false
                userEmail = nil
                isRemovalPending = false
                return
            }
        } else {
            state = .signedOut
        }
        guard ticket == republishCounter else { return }
        // A state read for one wallet is never published while another is active.
        guard callContext.current() == context else { return republish() }
        publishedKey = key
        switch state {
        case .signedIn(let email):
            isUserSignedIn = true
            userEmail = email
            isRemovalPending = false
        case .removalPending:
            isUserSignedIn = true
            userEmail = nil
            isRemovalPending = true
        case .signedOut:
            isUserSignedIn = false
            userEmail = nil
            isRemovalPending = false
        }
    }

    private func readState(for key: CardsRelaySessionKey) async throws -> CardsRelayStoredSignInState {
        do {
            return try await store.signInState(for: key)
        } catch {
            // The user's sign-in failed (ADR-0085).
            logger.error("\(CardsRelayLog.prefix, privacy: .public)call=login outcome=storeUnreadable")
            throw CardsRelayError.sessionStoreFailed
        }
    }

    private func log(_ line: String) {
        DWLogger.log(CardsRelayLog.prefix + line)
    }
}

extension CardsRelayError {
    /// Whether a failed code step still used up the code: CardsRelay accepted it, then the session was not kept.
    /// The repository closes such a step, and the code screen then offers only a new code.
    var usedTheCode: Bool {
        switch self {
        case .sessionStoreFailed:
            return true
        case .unexpectedResponse(let status):
            return (200..<300).contains(status)
        case .authInvalid, .noSession, .renewalAbandoned,
             .serviceUnavailable, .connectionFailed, .stillProcessing,
             .rateLimited, .codeInvalid, .codeExpired, .tooManyAttempts,
             .merchantNotFound, .orderNotFound, .endpointNotFound,
             .invalidInput, .amountBelowLimit, .amountAboveLimit, .denominationNotOffered,
             .outOfStock, .quantityAboveLimit, .mixedCartNotSupported, .dailyLimitReached,
             .cryptoUnavailable, .merchantDisabled, .orderRefused, .unpaidOrdersPaused, .idempotencyConflict,
             .clientUnknown, .methodNotAllowed, .payloadTooLarge, .regionNotAllowed,
             .notAvailableOnNetwork, .shieldedPaymentsUnavailable, .unrecognised, .orderMayExist:
            return false
        }
    }
}
