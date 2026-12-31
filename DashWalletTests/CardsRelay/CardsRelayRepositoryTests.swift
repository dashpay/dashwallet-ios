//
//  CardsRelayRepositoryTests.swift
//  DashWalletTests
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
@testable import dashpay
import Security
import XCTest

/// A call context the test moves between wallets and networks, with the active-wallet registry's revision.
private final class MutableCallContext: CardsRelayCallContextSource, @unchecked Sendable {
    private let lock = NSLock()
    private var value: CardsRelayCallContext
    private var registryRevisions: [WalletEnvironment.NetworkKind: Int] = [:]
    private var beforeFirstReadOffMain: (() -> Void)?

    init(_ value: CardsRelayCallContext) { self.value = value }

    func set(_ value: CardsRelayCallContext) {
        lock.lock()
        defer { lock.unlock() }
        self.value = value
    }

    /// A write of the active-wallet registry of `network` (the current one when `nil`), as
    /// `WalletEnvironment.setActiveWalletId` makes it: that network's revision moves, and the wallet changes when it is
    /// the current network; no notification is posted.
    func writeRegistry(_ wallet: Data?, network: WalletEnvironment.NetworkKind? = nil) {
        lock.lock()
        defer { lock.unlock() }
        let target = network ?? value.network
        if target == value.network { value = CardsRelayCallContext(walletId: wallet, network: target) }
        registryRevisions[target, default: 0] += 1
    }

    func revision(for network: WalletEnvironment.NetworkKind) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return registryRevisions[network, default: 0]
    }

    /// Runs once, inside the first read made off the main thread (the client's), before the read answers.
    func onFirstReadOffMain(_ action: @escaping () -> Void) {
        lock.lock()
        defer { lock.unlock() }
        beforeFirstReadOffMain = action
    }

    func current() -> CardsRelayCallContext {
        if !Thread.isMainThread, let action = takeBeforeFirstReadOffMain() { action() }
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    private func takeBeforeFirstReadOffMain() -> (() -> Void)? {
        lock.lock()
        defer { lock.unlock() }
        defer { beforeFirstReadOffMain = nil }
        return beforeFirstReadOffMain
    }
}

/// Fails Keychain read or delete on demand; everything else goes to the live Keychain.
private final class FailingKeychain: @unchecked Sendable {
    struct Failure: Error { }

    private let lock = NSLock()
    private var failRead = false
    private var failDelete = false
    private var failAdd = false
    private var beforeNextRead: (() -> Void)?
    private var failAccounts = false
    private var afterFirstFoundRead: (() -> Void)?
    private var afterNextAdd: (() -> Void)?
    private var accountsScript: [() throws -> Void] = []

    /// Runs once, on the next Keychain read, before the read.
    func onNextRead(_ action: @escaping () -> Void) {
        lock.lock()
        defer { lock.unlock() }
        beforeNextRead = action
    }

    /// Runs once, after the next Keychain add succeeds.
    func onNextAdd(_ action: @escaping () -> Void) {
        lock.lock()
        defer { lock.unlock() }
        afterNextAdd = action
    }

    private func takeAfterNextAdd() -> (() -> Void)? {
        lock.lock()
        defer { lock.unlock() }
        defer { afterNextAdd = nil }
        return afterNextAdd
    }

    /// Runs once, after the first Keychain read that finds an item.
    func onFirstReadFindingAnItem(_ action: @escaping () -> Void) {
        lock.lock()
        defer { lock.unlock() }
        afterFirstFoundRead = action
    }

    private func takeAfterFoundRead() -> (() -> Void)? {
        lock.lock()
        defer { lock.unlock() }
        defer { afterFirstFoundRead = nil }
        return afterFirstFoundRead
    }

    private func takeBeforeNextRead() -> (() -> Void)? {
        lock.lock()
        defer { lock.unlock() }
        defer { beforeNextRead = nil }
        return beforeNextRead
    }

    func set(read: Bool? = nil, delete: Bool? = nil, add: Bool? = nil, accounts: Bool? = nil) {
        lock.lock()
        defer { lock.unlock() }
        if let read { failRead = read }
        if let delete { failDelete = delete }
        if let add { failAdd = add }
        if let accounts { failAccounts = accounts }
    }

    /// Runs one step per Keychain account listing, in order, in place of the listing's failure flag.
    func onNextAccountListings(_ steps: [() throws -> Void]) {
        lock.lock()
        defer { lock.unlock() }
        accountsScript = steps
    }

    private func takeAccountsStep() -> (() throws -> Void)? {
        lock.lock()
        defer { lock.unlock() }
        if !accountsScript.isEmpty { return accountsScript.removeFirst() }
        return failAccounts ? { throw Failure() } : nil
    }

    private struct Flags {
        let read: Bool
        let delete: Bool
        let add: Bool
    }

    private func flags() -> Flags {
        lock.lock()
        defer { lock.unlock() }
        return Flags(read: failRead, delete: failDelete, add: failAdd)
    }

    var seam: CardsRelayKeychain {
        let live = CardsRelayKeychain.live
        return CardsRelayKeychain(
            read: { [self] service, account in
                takeBeforeNextRead()?()
                if flags().read { throw Failure() }
                let data = try live.read(service, account)
                if data != nil { takeAfterFoundRead()?() }
                return data
            },
            add: { [self] service, account, data in
                if flags().add { throw Failure() }
                try live.add(service, account, data)
                takeAfterNextAdd()?()
            },
            delete: { [self] service, account in
                if flags().delete { throw Failure() }
                try live.delete(service, account)
            },
            accounts: { [self] service in
                try takeAccountsStep()?()
                return try live.accounts(service)
            }
        )
    }
}

private final class LineRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []

    func append(_ line: String) {
        lock.lock()
        defer { lock.unlock() }
        recorded.append(line)
    }

    var lines: [String] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }
}

/// `CardsRelayRepository` over the stub transport, a Keychain store on a test service and a movable call context
/// (AC-01, AC-05, AC-11, AC-12, AC-13, AC-17).
@MainActor
final class CardsRelayRepositoryTests: XCTestCase {
    private static let installSweptKey = "cardsRelaySession.v1.installSwept"

    private let walletA = Data(repeating: 0xA1, count: 32)
    private let walletB = Data(repeating: 0xB2, count: 32)
    private let emailA = "reader-a@example.invalid"
    private let emailB = "reader-b@example.invalid"

    private var service = ""
    private var suiteName = ""
    private var defaults = UserDefaults.standard
    private var failing = FailingKeychain()
    private var store: KeychainCardsRelaySessionStore?
    private var context = MutableCallContext(CardsRelayCallContext(walletId: nil, network: .testnet))
    private var apiLines = LineRecorder()
    private var cancellables = Set<AnyCancellable>()

    override func setUp() {
        super.setUp()
        let id = UUID().uuidString
        service = "org.dash.cardsrelay.session.repo-test-\(id)"
        suiteName = service
        defaults = UserDefaults(suiteName: suiteName) ?? .standard
        defaults.set(true, forKey: Self.installSweptKey)
        failing = FailingKeychain()
        store = KeychainCardsRelaySessionStore(service: service, defaults: defaults, keychain: failing.seam)
        context = MutableCallContext(CardsRelayCallContext(walletId: walletA, network: .testnet))
        apiLines = LineRecorder()
        cancellables = []
        CardsRelayStubURLProtocol.reset()
        CardsRelayStubURLProtocol.stub(path: "/login", status: 202, body: "{\"expiresIn\": 600}")
        CardsRelayStubURLProtocol.stub(path: "/verify-email", status: 200,
                                       body: "{\"accessToken\":\"test-access-1\",\"refreshToken\":\"test-refresh-1\"}")
    }

    override func tearDown() {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service]
        SecItemDelete(query as CFDictionary)
        defaults.removePersistentDomain(forName: suiteName)
        CardsRelayStubURLProtocol.reset()
        cancellables = []
        store = nil
        super.tearDown()
    }

    // MARK: - Helpers

    private var sessionStore: KeychainCardsRelaySessionStore {
        guard let store else { preconditionFailure("setUp creates the store") }
        return store
    }

    private func key(_ wallet: Data, _ network: WalletEnvironment.NetworkKind = .testnet) -> CardsRelaySessionKey {
        CardsRelaySessionKey(walletId: wallet, network: network)
    }

    private func makeRepository() -> CardsRelayRepository {
        let transport = CardsRelayTransport(configuration: CardsRelayStubURLProtocol.makeConfiguration())
        let coordinators = CardsRelaySessionCoordinators(store: sessionStore, transport: transport)
        let recorder = apiLines
        let api = CardsRelayAPI(callContext: context, coordinators: coordinators, transport: transport,
                                log: { recorder.append($0) })
        let context = context
        return CardsRelayRepository(api: api, store: sessionStore, callContext: context,
                                    registryRevision: { context.revision(for: $0) })
    }

    /// A signed-in record written the way a verified code writes it: the email staged, then the pair saved.
    private func seedSignedIn(_ wallet: Data, email: String,
                              network: WalletEnvironment.NetworkKind = .testnet) async throws {
        let target = key(wallet, network)
        await sessionStore.stageEmail(email, for: target)
        let pair = CardsRelaySessionPair(accessToken: "test-access-seed", refreshToken: "test-refresh-seed")
        try await sessionStore.save(pair, for: target)
    }

    /// A record whose delete failed: retired, so the state is `.removalPending`.
    private func seedRemovalPending(_ wallet: Data, email: String) async throws {
        try await seedSignedIn(wallet, email: email)
        failing.set(delete: true)
        _ = try? await sessionStore.end(key(wallet))
        failing.set(delete: false)
    }

    private func eventually(timeout: TimeInterval = 3, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return condition()
    }

    private func settle() async {
        try? await Task.sleep(nanoseconds: 150_000_000)
    }

    private func observe(_ repository: CardsRelayRepository) -> Observed {
        let observed = Observed()
        repository.isUserSignedInPublisher.sink { observed.signedIn.append($0) }.store(in: &cancellables)
        repository.userEmailPublisher.sink { observed.emails.append($0) }.store(in: &cancellables)
        return observed
    }

    private final class Observed {
        var signedIn: [Bool] = []
        var emails: [String?] = []

        /// Whether the last published email is `email` (`nil` meaning published as no email).
        func published(_ email: String?) -> Bool {
            guard let last = emails.last else { return false }
            return last == email
        }
    }

    private func switchWallet(to wallet: Data?, network: WalletEnvironment.NetworkKind = .testnet) {
        context.set(CardsRelayCallContext(walletId: wallet, network: network))
        context.writeRegistry(wallet)
        NotificationCenter.default.post(name: SwiftDashSDKWalletState.activeWalletDidChangeNotification, object: nil)
    }

    private func switchNetwork(to network: WalletEnvironment.NetworkKind) {
        context.set(CardsRelayCallContext(walletId: walletA, network: network))
        NotificationCenter.default.post(name: NSNotification.Name.DWCurrentNetworkDidChange, object: nil)
    }

    private func assertThrows(_ expected: CardsRelayError, file: StaticString = #filePath, line: UInt = #line,
                              _ body: () async throws -> some Any) async {
        do {
            _ = try await body()
            XCTFail("expected \(expected)", file: file, line: line)
        } catch let error as CardsRelayError {
            XCTAssertEqual(error, expected, file: file, line: line)
        } catch {
            XCTFail("unexpected error \(error)", file: file, line: line)
        }
    }

    private func capturedLines(_ body: () async throws -> Void) async rethrows -> [String] {
        let capture = CapturingLogger(marker: CardsRelayLog.prefix)
        DDLog.add(capture, with: .all)
        defer { DDLog.remove(capture) }
        try await body()
        DDLog.flushLog()
        return capture.texts
    }

    private func requests(_ path: String) -> [CardsRelayRecordedRequest] {
        CardsRelayStubURLProtocol.requests(forPath: path)
    }

    // MARK: - Published state per signInState

    // MARK: - Self-review pass 1

    /// An unreadable store after a switch never shows the previous wallet's state for the new one (S2, AC-17).
    func testAfterASwitchAnUnreadableStoreShowsNotSignedInInsteadOfThePreviousWallet() async throws {
        try await seedSignedIn(walletA, email: emailA)
        let repository = makeRepository()
        let observed = observe(repository)
        _ = await eventually { observed.published(self.emailA) }
        XCTAssertTrue(repository.isUserSignedIn)
        failing.set(read: true)
        defer { failing.set(read: false) }

        switchWallet(to: walletB)

        let cleared = await eventually { !repository.isUserSignedIn && observed.published(nil) }
        XCTAssertTrue(cleared, "wallet B shows wallet A's sign-in: \(observed.emails)")
    }

    /// A wallet switch that no notification followed, landing while the state is read: the previous wallet's state is
    /// not published for the new one (PR #1649 review).
    func testARegistryWriteDuringTheStateReadPublishesTheNewWallet() async throws {
        try await seedSignedIn(walletA, email: emailA)
        let repository = makeRepository()
        let observed = observe(repository)
        _ = await eventually { observed.published(self.emailA) }

        let registry = context
        let walletB = walletB
        failing.onNextRead { registry.writeRegistry(walletB) }
        NotificationCenter.default.post(name: CardsRelaySessionCleanup.sessionsDidChange, object: nil)

        let cleared = await eventually { !repository.isUserSignedIn && observed.published(nil) }
        XCTAssertTrue(cleared, "wallet B shows wallet A's sign-in: \(observed.emails)")
    }

    /// The same, with an unreadable store: wallet A's state is not kept for wallet B (PR #1649 review).
    func testARegistryWriteDuringAnUnreadableStateReadDoesNotKeepThePreviousWallet() async throws {
        try await seedSignedIn(walletA, email: emailA)
        let repository = makeRepository()
        let observed = observe(repository)
        _ = await eventually { observed.published(self.emailA) }
        failing.set(read: true)
        defer { failing.set(read: false) }

        let registry = context
        let walletB = walletB
        failing.onNextRead { registry.writeRegistry(walletB) }
        NotificationCenter.default.post(name: CardsRelaySessionCleanup.sessionsDidChange, object: nil)

        let cleared = await eventually { !repository.isUserSignedIn && observed.published(nil) }
        XCTAssertTrue(cleared, "wallet B shows wallet A's sign-in: \(observed.emails)")
    }

    /// The same wallet with an unreadable store keeps what it published (OQ-1).
    func testAnUnreadableStoreForTheSameWalletKeepsItsPublishedState() async throws {
        try await seedSignedIn(walletA, email: emailA)
        let repository = makeRepository()
        let observed = observe(repository)
        _ = await eventually { observed.published(self.emailA) }
        failing.set(read: true)
        defer { failing.set(read: false) }
        let emailsBefore = observed.emails.count
        let readRan = ReadFlag()
        failing.onNextRead { readRan.value = true }

        NotificationCenter.default.post(name: CardsRelaySessionCleanup.sessionsDidChange, object: nil)
        _ = await eventually { readRan.value }
        await settle()

        XCTAssertTrue(readRan.value, "the republish never read the store")
        XCTAssertTrue(repository.isUserSignedIn)
        XCTAssertTrue(observed.published(emailA))
        XCTAssertEqual(observed.emails.count, emailsBefore, "an unreadable store republished for the same wallet")
    }

    /// A login while a code verification is still running waits for it: its email never labels that session, and
    /// it then finds the wallet signed in (S3).
    func testALoginDuringAVerificationWaitsAndNeverRelabelsItsSession() async throws {
        let repository = makeRepository()
        _ = try await repository.login(email: emailA)
        CardsRelayStubURLProtocol.hold(path: "/verify-email", requestNumber: 1)
        let verify = Task { try await repository.verifyEmail(code: "123456") }
        let deadline = Date().addingTimeInterval(5)
        while requests("/verify-email").isEmpty, Date() < deadline { try await Task.sleep(nanoseconds: 1_000_000) }
        let second = Task { try await repository.login(email: self.emailB) }
        await settle()
        XCTAssertEqual(requests("/login").count, 1, "the second login did not wait for the verification")

        CardsRelayStubURLProtocol.release(path: "/verify-email")
        let verified = try await verify.value
        let sent = try await second.value

        XCTAssertTrue(verified)
        XCTAssertFalse(sent, "the second login asked for a code on a signed-in wallet")
        let state = try await sessionStore.signInState(for: key(walletA))
        XCTAssertEqual(state, .signedIn(email: emailA), "the verified session was labeled with another email")
    }

    /// «Send a new code» whose store read fails keeps the code step: the code the user already has still works (S4).
    func testANewCodeRequestWhoseStoreReadFailsKeepsTheCodeStep() async throws {
        let repository = makeRepository()
        _ = try await repository.login(email: emailA)
        failing.set(read: true)
        await assertThrows(.sessionStoreFailed) { try await repository.login(email: self.emailA) }
        failing.set(read: false)

        let verified = try await repository.verifyEmail(code: "123456")

        XCTAssertTrue(verified)
        XCTAssertEqual(requests("/login").count, 1)
    }

    /// The cleanup's sign-out before a wallet deletion reaches the repository's published state (S8): a wipe that
    /// signed out and then failed shows signed out.
    func testTheCleanupsSignOutIsPublishedByTheRepository() async throws {
        try await seedSignedIn(walletA, email: emailA)
        let repository = makeRepository()
        let observed = observe(repository)
        _ = await eventually { repository.isUserSignedIn }
        let transport = CardsRelayTransport(configuration: CardsRelayStubURLProtocol.makeConfiguration())
        let cleanupAPI = CardsRelayAPI(callContext: context,
                                       coordinators: CardsRelaySessionCoordinators(store: sessionStore,
                                                                                   transport: transport),
                                       transport: transport)
        let cleanup = CardsRelaySessionCleanup(api: cleanupAPI, store: sessionStore)

        await cleanup.signOutEverywhere(walletId: walletA)

        let cleared = await eventually { !repository.isUserSignedIn && observed.published(nil) }
        XCTAssertTrue(cleared, "the repository still shows the session the cleanup ended")
    }

    /// A purchase calls the client, not the repository: a session it finds ended is published all the same, so the
    /// merchant details offer the sign-in (cardsrelay-purchase, AC-17).
    func testASessionAnyCallFindsEndedIsPublishedByTheRepository() async throws {
        try await seedSignedIn(walletA, email: emailA)
        let transport = CardsRelayTransport(configuration: CardsRelayStubURLProtocol.makeConfiguration())
        let api = CardsRelayAPI(callContext: context,
                                coordinators: CardsRelaySessionCoordinators(store: sessionStore, transport: transport),
                                transport: transport)
        let repository = CardsRelayRepository(api: api, store: sessionStore, callContext: context)
        let observed = observe(repository)
        _ = await eventually { repository.isUserSignedIn }
        let refused = "{\"code\":\"AUTH_INVALID\",\"message\":\"\"}"
        for path in ["/gift-cards", "/refresh-token"] {
            CardsRelayStubURLProtocol.stub(path: path, status: 401, body: refused)
        }

        let request = CardsRelayOrderRequest(merchantId: "mock-number-fixed",
                                             amount: .denomination(CardsRelayAmount(text: "25")),
                                             refundAddress: "ybt3gVM6cM9WprG7bRTMst1YR2GnAbWGLr", attemptKey: UUID().uuidString,
                                             paymentNetwork: .core)
        do {
            _ = try await api.placeOrder(request, expecting: key(walletA))
            XCTFail("the order was placed")
        } catch let error as CardsRelayError {
            XCTAssertEqual(error.kind, .signInAgain)
        }

        let cleared = await eventually { !repository.isUserSignedIn && observed.published(nil) }
        XCTAssertTrue(cleared, "the merchant details still show the session that ended")
    }

    /// The app was closed during a renewal: the first call that loads the session ends it, whichever that is.
    func testASessionEndedForItsUnfinishedRenewalIsPublishedByTheRepository() async throws {
        try await seedSignedIn(walletA, email: emailA)
        try await sessionStore.markRenewalStarted(for: key(walletA))
        let transport = CardsRelayTransport(configuration: CardsRelayStubURLProtocol.makeConfiguration())
        let api = CardsRelayAPI(callContext: context,
                                coordinators: CardsRelaySessionCoordinators(store: sessionStore, transport: transport),
                                transport: transport)
        let repository = CardsRelayRepository(api: api, store: sessionStore, callContext: context)
        let observed = observe(repository)
        let shown = await eventually { repository.isUserSignedIn }
        XCTAssertTrue(shown)
        do {
            _ = try await api.signIn(for: key(walletA))
            XCTFail("the session is still there")
        } catch let error as CardsRelayError {
            XCTAssertEqual(error, .renewalAbandoned)
        }
        let cleared = await eventually { !repository.isUserSignedIn && observed.published(nil) }
        XCTAssertTrue(cleared, "the merchant details still show the session that ended")
    }

    /// A switch while a login waits for a running verification closes that login: no code is asked and nothing is
    /// armed for the new wallet (pass 2, AC-17).
    func testASwitchWhileALoginWaitsForAVerificationClosesTheLogin() async throws {
        let repository = makeRepository()
        _ = try await repository.login(email: emailA)
        CardsRelayStubURLProtocol.hold(path: "/verify-email", requestNumber: 1)
        let verify = Task { try await repository.verifyEmail(code: "123456") }
        let deadline = Date().addingTimeInterval(5)
        while requests("/verify-email").isEmpty, Date() < deadline { try await Task.sleep(nanoseconds: 1_000_000) }
        let second = Task { try await repository.login(email: self.emailB) }
        await settle()

        switchWallet(to: walletB)
        CardsRelayStubURLProtocol.release(path: "/verify-email")
        _ = await verify.result
        let result = await second.result

        if case .success(let sent) = result { XCTFail("the waiting login answered \(sent) after a switch") }
        XCTAssertEqual(requests("/login").count, 1, "a code was asked for the wallet switched to")
        await assertThrows(.noSession) { try await repository.verifyEmail(code: "123456") }
    }

    /// A verification started while a login reads the store waits for that login, and the step it was typed for
    /// is replaced by the login's new one: it sends nothing (passes 2-3).
    func testAVerificationStartedDuringALoginWaitsAndSendsNothingForTheReplacedStep() async throws {
        let repository = makeRepository()
        let observed = observe(repository)
        // The init's own publish reads the store: it is done before the hook is set, so the hook takes the login's read.
        _ = await eventually { observed.signedIn.count >= 2 }
        _ = try await repository.login(email: emailA)
        await settle()
        let started = VerifyBox()
        failing.onNextRead {
            let entered = DispatchSemaphore(value: 0)
            started.task = Task { @MainActor in
                entered.signal()
                return try await repository.verifyEmail(code: "123456")
            }
            entered.wait()
        }

        let sent = try await repository.login(email: emailB)
        let result = await started.task?.result

        XCTAssertTrue(sent)
        XCTAssertNotNil(result, "no verification started during the login's store read")
        switch result {
        case .success(let verified)?: XCTFail("a code typed for the replaced step verified: \(verified)")
        case .failure(let error)?: XCTAssertEqual(error as? CardsRelayError, .noSession)
        case nil: break
        }
        XCTAssertTrue(requests("/verify-email").isEmpty, "the verification ran inside the login or for its new step")
        XCTAssertEqual(requests("/login").count, 2)
    }

    private final class ReadFlag: @unchecked Sendable {
        var value = false
    }

    private final class VerifyBox: @unchecked Sendable {
        var task: Task<Bool, Error>?
    }

    func testSignedInStatePublishesTrueAndEmail() async throws {
        try await seedSignedIn(walletA, email: emailA)
        let repository = makeRepository()
        let observed = observe(repository)
        let reached = await eventually { repository.isUserSignedIn }
        XCTAssertTrue(reached)
        _ = await eventually { observed.published(self.emailA) }
        XCTAssertTrue(observed.signedIn.last ?? false)
        XCTAssertTrue(observed.published(emailA))
    }

    func testRemovalPendingStatePublishesTrueAndNoEmail() async throws {
        try await seedRemovalPending(walletA, email: emailA)
        let repository = makeRepository()
        let observed = observe(repository)
        let reached = await eventually { repository.isUserSignedIn }
        XCTAssertTrue(reached, "Log Out stays offered while the removal is pending")
        await settle()
        XCTAssertTrue(observed.signedIn.last ?? false)
        XCTAssertTrue(observed.published(nil))
    }

    func testSignedOutStatePublishesFalseAndNoEmail() async throws {
        let repository = makeRepository()
        let observed = observe(repository)
        await settle()
        XCTAssertFalse(repository.isUserSignedIn)
        XCTAssertFalse(observed.signedIn.last ?? true)
        XCTAssertTrue(observed.published(nil))
    }

    // MARK: - login

    func testLoginWhileSignedInReturnsFalseStagesAndSendsNothingAndLogsOneLine() async throws {
        try await seedSignedIn(walletA, email: emailA)
        let repository = makeRepository()
        _ = await eventually { repository.isUserSignedIn }

        var result = true
        let lines = try await capturedLines { result = try await repository.login(email: emailB) }

        XCTAssertFalse(result)
        XCTAssertTrue(requests("/login").isEmpty, "nothing is sent")
        XCTAssertEqual(lines.count, 1, "one log line: \(lines)")
        XCTAssertFalse(lines.contains { $0.contains(emailB) || $0.contains(emailA) })
        // Nothing staged: the next save under this key keeps the live email.
        try await sessionStore.save(CardsRelaySessionPair(accessToken: "test-access-2", refreshToken: "test-refresh-2"),
                                    for: key(walletA))
        let state = try await sessionStore.signInState(for: key(walletA))
        XCTAssertEqual(state, .signedIn(email: emailA))
    }

    func testLoginWithNoActiveWalletThrowsNoSessionAndSendsNothing() async {
        context.set(CardsRelayCallContext(walletId: nil, network: .testnet))
        let repository = makeRepository()
        await assertThrows(.noSession) { try await repository.login(email: emailA) }
        XCTAssertTrue(requests("/login").isEmpty)
    }

    func testLoginOtherwiseReturnsTrueAndSendsTheCodeRequest() async throws {
        let repository = makeRepository()
        let result = try await repository.login(email: emailA)
        XCTAssertTrue(result)
        XCTAssertEqual(requests("/login").count, 1)
    }

    func testSignUpBehavesAsLogin() async throws {
        let repository = makeRepository()
        let result = try await repository.signUp(email: emailA)
        XCTAssertTrue(result)
        XCTAssertEqual(requests("/login").count, 1)
    }

    func testSecondLoginSendsAnotherCodeRequest() async throws {
        let repository = makeRepository()
        _ = try await repository.login(email: emailA)
        _ = try await repository.login(email: emailA)
        XCTAssertEqual(requests("/login").count, 2, "AC-05: asking again re-sends")
    }

    // MARK: - verifyEmail

    func testVerifyEmailWithoutACodeAskedThrowsNoSession() async {
        let repository = makeRepository()
        await assertThrows(.noSession) { try await repository.verifyEmail(code: "123456") }
        XCTAssertTrue(requests("/verify-email").isEmpty)
    }

    func testVerifyEmailRemovesSpacesBeforeTheClientCall() async throws {
        let repository = makeRepository()
        _ = try await repository.login(email: emailA)
        let result = try await repository.verifyEmail(code: " 12 34 56 ")
        XCTAssertTrue(result)
        let sent = requests("/verify-email").first?.body
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: String] }
        XCTAssertEqual(sent?["code"], "123456")
    }

    func testVerifyEmailSuccessRepublishesSignedInWithTheEmail() async throws {
        let repository = makeRepository()
        let observed = observe(repository)
        _ = try await repository.login(email: emailA)
        _ = try await repository.verifyEmail(code: "123456")
        let reached = await eventually { repository.isUserSignedIn && observed.published(self.emailA) }
        XCTAssertTrue(reached)
        XCTAssertTrue(observed.signedIn.last ?? false)
        let state = try await sessionStore.signInState(for: key(walletA))
        XCTAssertEqual(state, .signedIn(email: emailA))
    }

    // MARK: - Switches between login and verifyEmail (AC-17)

    /// A verified code whose session could not be stored is a temporary problem, not a sign-in (review R8).
    func testVerifyEmailWhoseSaveFailsThrowsSessionStoreFailedAndStaysSignedOut() async throws {
        let repository = makeRepository()
        _ = try await repository.login(email: emailA)
        failing.set(add: true)
        await assertThrows(.sessionStoreFailed) { try await repository.verifyEmail(code: "123456") }
        failing.set(add: false)
        await settle()
        XCTAssertFalse(repository.isUserSignedIn)
        let state = try await sessionStore.signInState(for: key(walletA))
        XCTAssertEqual(state, .signedOut)
    }

    /// A verified code whose session could not be saved closes its step: a retry sends nothing, the user asks for a
    /// new code (PR #1649 review, ADR-0097).
    func testAVerificationWhoseSaveFailedClosesTheStepAndARetrySendsNothing() async throws {
        let repository = makeRepository()
        _ = try await repository.login(email: emailA)
        failing.set(add: true)
        await assertThrows(.sessionStoreFailed) { try await repository.verifyEmail(code: "123456") }
        failing.set(add: false)
        let sent = requests("/verify-email").count

        await assertThrows(.noSession) { try await repository.verifyEmail(code: "123456") }

        XCTAssertEqual(requests("/verify-email").count, sent, "the retry sent the code again")
        XCTAssertFalse(repository.isUserSignedIn)
    }

    /// The same for a code CardsRelay accepted with an answer the client could not read: the code is spent too.
    func testAVerificationAcceptedWithAnUnreadableAnswerClosesTheStep() async throws {
        let repository = makeRepository()
        _ = try await repository.login(email: emailA)
        CardsRelayStubURLProtocol.stub(path: "/verify-email", status: 200, body: "not json")
        await assertThrows(.unexpectedResponse(httpStatus: 200)) { try await repository.verifyEmail(code: "123456") }
        let sent = requests("/verify-email").count

        await assertThrows(.noSession) { try await repository.verifyEmail(code: "123456") }

        XCTAssertEqual(requests("/verify-email").count, sent, "the retry sent the spent code again")
    }

    /// A failed save whose clean-up delete also fails leaves no trace of a sign-in that never happened (review C1).
    func testVerifyEmailWhoseSaveAndDeleteFailStaysSignedOutNotRemovalPending() async throws {
        let repository = makeRepository()
        _ = try await repository.login(email: emailA)
        failing.set(delete: true, add: true)
        await assertThrows(.sessionStoreFailed) { try await repository.verifyEmail(code: "123456") }
        failing.set(delete: false, add: false)
        try await repository.checkSession()
        XCTAssertFalse(repository.isUserSignedIn)
        XCTAssertFalse(repository.isRemovalPending, "the details show «Logging out didn't finish»")
        let state = try await sessionStore.signInState(for: key(walletA))
        XCTAssertEqual(state, .signedOut)
    }

    func testWalletSwitchBetweenLoginAndVerifyThrowsNoSessionAndStoresNothing() async throws {
        let repository = makeRepository()
        _ = try await repository.login(email: emailA)
        switchWallet(to: walletB)
        await settle()
        await assertThrows(.noSession) { try await repository.verifyEmail(code: "123456") }
        XCTAssertTrue(requests("/verify-email").isEmpty)
        let stateA = try await sessionStore.signInState(for: key(walletA))
        let stateB = try await sessionStore.signInState(for: key(walletB))
        XCTAssertEqual(stateA, .signedOut)
        XCTAssertEqual(stateB, .signedOut)
    }

    /// A switch and a switch back during the read still closed the sign-in it started (review C4).
    func testWalletSwitchAndBackWhileLoginReadsTheStoreSendsNoCodeAndLogsTheReason() async throws {
        let repository = makeRepository()
        await settle()
        failing.onNextRead { [self] in
            switchWallet(to: walletB)
            switchWallet(to: walletA)
        }
        let lines = await capturedLines {
            do {
                let sent = try await repository.login(email: emailA)
                XCTFail("login answered \(sent) after a switch closed its sign-in")
            } catch {
                XCTAssertTrue(error is CancellationError, "unexpected \(error)")
            }
        }
        XCTAssertTrue(requests("/login").isEmpty, "a code was asked for a sign-in a switch closed")
        await assertThrows(.noSession) { try await repository.verifyEmail(code: "123456") }
        XCTAssertTrue(lines.contains { $0.contains("call=login outcome=contextChanged") }, "\(lines)")
    }

    /// The code request answers after a switch closed its sign-in: nothing is armed (review C4).
    func testWalletSwitchWhileTheCodeIsAskedForAnswersCancellationAndArmsNoVerify() async throws {
        let repository = makeRepository()
        await settle()
        CardsRelayStubURLProtocol.hold(path: "/login", requestNumber: 1)
        let login = Task { try await repository.login(email: self.emailA) }
        let deadline = Date().addingTimeInterval(5)
        while requests("/login").isEmpty, Date() < deadline { try await Task.sleep(nanoseconds: 1_000_000) }
        switchWallet(to: walletB)
        switchWallet(to: walletA)
        CardsRelayStubURLProtocol.release(path: "/login")
        let result = await login.result
        switch result {
        case .success(let sent): XCTFail("login answered \(sent) after a switch closed its sign-in")
        case .failure(let error): XCTAssertTrue(error is CancellationError, "unexpected \(error)")
        }
        await assertThrows(.noSession) { try await repository.verifyEmail(code: "123456") }
    }

    /// A verify that answers after a switch closed its sign-in changes nothing on the screen (review C4).
    func testWalletSwitchWhileTheCodeIsVerifiedAnswersCancellation() async throws {
        let repository = makeRepository()
        _ = try await repository.login(email: emailA)
        CardsRelayStubURLProtocol.hold(path: "/verify-email", requestNumber: 1)
        let verify = Task { try await repository.verifyEmail(code: "123456") }
        let deadline = Date().addingTimeInterval(5)
        while requests("/verify-email").isEmpty, Date() < deadline { try await Task.sleep(nanoseconds: 1_000_000) }
        switchWallet(to: walletB)
        CardsRelayStubURLProtocol.release(path: "/verify-email")
        let result = await verify.result
        switch result {
        case .success(let verified): XCTFail("verify answered \(verified) after a switch closed its sign-in")
        case .failure(let error): XCTAssertTrue(error is CancellationError, "unexpected \(error)")
        }
    }

    func testWalletSwitchWhileLoginReadsTheStoreSendsNoCodeAndArmsNoVerify() async throws {
        let repository = makeRepository()
        await settle()
        failing.onNextRead { [context, walletB] in
            context.set(CardsRelayCallContext(walletId: walletB, network: .testnet))
        }
        // No notification has closed the screens yet: the answer closes the sign-in (review C15).
        await assertThrows(.noSession) { try await repository.login(email: emailA) }
        XCTAssertTrue(requests("/login").isEmpty, "a code was asked for the previous wallet")
        await assertThrows(.noSession) { try await repository.verifyEmail(code: "123456") }
    }

    /// A switch during the read closes the sign-in even when the read fails (review N1).
    func testWalletSwitchWhileLoginReadsAnUnreadableStoreAnswersCancellation() async throws {
        let repository = makeRepository()
        await settle()
        failing.onNextRead { [self] in
            switchWallet(to: walletB)
            failing.set(read: true)
        }
        let lines = await capturedLines {
            do {
                let sent = try await repository.login(email: emailA)
                XCTFail("login answered \(sent) after a switch closed its sign-in")
            } catch {
                XCTAssertTrue(error is CancellationError, "unexpected \(error)")
            }
        }
        failing.set(read: false)
        XCTAssertTrue(requests("/login").isEmpty)
        XCTAssertTrue(lines.contains { $0.contains("call=login outcome=contextChanged") }, "\(lines)")
    }

    /// A switch during the read closes the sign-in even when the old key reads as signed in (review N1).
    func testWalletSwitchWhileLoginReadsASignedInKeyAnswersCancellation() async throws {
        try await seedSignedIn(walletA, email: emailA)
        let repository = makeRepository()
        await settle()
        failing.onNextRead { [self] in switchWallet(to: walletB) }
        do {
            let sent = try await repository.login(email: emailB)
            XCTFail("login answered \(sent) after a switch closed its sign-in")
        } catch {
            XCTAssertTrue(error is CancellationError, "unexpected \(error)")
        }
        XCTAssertTrue(requests("/login").isEmpty)
    }

    /// A switch and a switch back while the email is staged: no code is asked, nothing is armed (review N2).
    func testWalletSwitchAndBackWhileLoginStagesTheEmailSendsNoCodeAndArmsNoVerify() async throws {
        defaults.removeObject(forKey: Self.installSweptKey)
        failing.set(accounts: true)
        let repository = makeRepository()
        await settle()
        // The store read's install sweep fails, so staging runs it again; the switch lands in that second one.
        failing.onNextAccountListings([
            { throw FailingKeychain.Failure() },
            { [self] in
                switchWallet(to: walletB)
                switchWallet(to: walletA)
                throw FailingKeychain.Failure()
            },
        ])
        do {
            let sent = try await repository.login(email: emailA)
            XCTFail("login answered \(sent) after a switch closed its sign-in")
        } catch {
            XCTAssertTrue(error is CancellationError, "unexpected \(error)")
        }
        failing.set(accounts: false)
        XCTAssertTrue(requests("/login").isEmpty, "a code was asked for a sign-in a switch closed")
        await assertThrows(.noSession) { try await repository.verifyEmail(code: "123456") }
    }

    /// A code request that fails after a switch closed its sign-in answers the switch, not the failure (review N2).
    func testWalletSwitchWhileAFailingCodeRequestIsAnsweredAnswersCancellation() async throws {
        let repository = makeRepository()
        await settle()
        CardsRelayStubURLProtocol.stub(path: "/login", status: 503)
        CardsRelayStubURLProtocol.hold(path: "/login", requestNumber: 1)
        let login = Task { try await repository.login(email: self.emailA) }
        let deadline = Date().addingTimeInterval(5)
        while requests("/login").isEmpty, Date() < deadline { try await Task.sleep(nanoseconds: 1_000_000) }
        switchWallet(to: walletB)
        CardsRelayStubURLProtocol.release(path: "/login")
        let result = await login.result
        switch result {
        case .success(let sent): XCTFail("login answered \(sent) after a switch closed its sign-in")
        case .failure(let error): XCTAssertTrue(error is CancellationError, "unexpected \(error)")
        }
    }

    /// A verify that fails after a switch closed its sign-in answers the switch, not the failure (review N2).
    func testWalletSwitchWhileAFailingVerifyIsAnsweredAnswersCancellation() async throws {
        let repository = makeRepository()
        _ = try await repository.login(email: emailA)
        CardsRelayStubURLProtocol.stub(path: "/verify-email", status: 503)
        CardsRelayStubURLProtocol.hold(path: "/verify-email", requestNumber: 1)
        let verify = Task { try await repository.verifyEmail(code: "123456") }
        let deadline = Date().addingTimeInterval(5)
        while requests("/verify-email").isEmpty, Date() < deadline { try await Task.sleep(nanoseconds: 1_000_000) }
        switchWallet(to: walletB)
        CardsRelayStubURLProtocol.release(path: "/verify-email")
        let result = await verify.result
        switch result {
        case .success(let verified): XCTFail("verify answered \(verified) after a switch closed its sign-in")
        case .failure(let error): XCTAssertTrue(error is CancellationError, "unexpected \(error)")
        }
    }

    /// A switch while the verified sign-in is published answers the switch, not a sign-in (review N2).
    func testWalletSwitchWhileAVerifiedSignInIsPublishedAnswersCancellation() async throws {
        let repository = makeRepository()
        _ = try await repository.login(email: emailA)
        // The pair is saved before the state is read again; the first read that finds it is the publish's.
        failing.onFirstReadFindingAnItem { [self] in switchWallet(to: walletB) }
        do {
            let verified = try await repository.verifyEmail(code: "123456")
            XCTFail("verify answered \(verified) after a switch closed its sign-in")
        } catch {
            XCTAssertTrue(error is CancellationError, "unexpected \(error)")
        }
        try await assertNoSessionForEitherWallet()
    }

    /// A switch while the verified pair is being saved: the sign-in is cancelled and the saved session ended, so
    /// neither wallet keeps one (precheck P3, AC-17).
    func testWalletSwitchWhileTheVerifiedPairIsSavedKeepsNoSession() async throws {
        let repository = makeRepository()
        _ = try await repository.login(email: emailA)
        failing.onNextAdd { [self] in switchWallet(to: walletB) }
        do {
            let verified = try await repository.verifyEmail(code: "123456")
            XCTFail("verify answered \(verified) after a switch closed its sign-in")
        } catch {
            XCTAssertTrue(error is CancellationError, "unexpected \(error)")
        }
        try await assertNoSessionForEitherWallet()
    }

    /// AC-17: a cancelled sign-in keeps no session for either wallet, in the store or in the client.
    private func assertNoSessionForEitherWallet(file: StaticString = #filePath, line: UInt = #line) async throws {
        let stateA = try await sessionStore.signInState(for: key(walletA))
        let stateB = try await sessionStore.signInState(for: key(walletB))
        XCTAssertEqual(stateA, .signedOut, "a session was kept for a sign-in a switch cancelled", file: file, line: line)
        XCTAssertEqual(stateB, .signedOut, file: file, line: line)
    }

    /// A switch and back while the code is verified: the pair CardsRelay answers is kept for neither wallet
    /// (review C6, AC-17).
    func testWalletSwitchAndBackWhileTheCodeIsVerifiedKeepsNoSession() async throws {
        let repository = makeRepository()
        _ = try await repository.login(email: emailA)
        CardsRelayStubURLProtocol.hold(path: "/verify-email", requestNumber: 1)
        let verify = Task { try await repository.verifyEmail(code: "123456") }
        let deadline = Date().addingTimeInterval(5)
        while requests("/verify-email").isEmpty, Date() < deadline { try await Task.sleep(nanoseconds: 1_000_000) }
        switchWallet(to: walletB)
        switchWallet(to: walletA)
        CardsRelayStubURLProtocol.release(path: "/verify-email")
        let result = await verify.result
        switch result {
        case .success(let verified): XCTFail("verify answered \(verified) after a switch closed its sign-in")
        case .failure(let error): XCTAssertTrue(error is CancellationError, "unexpected \(error)")
        }
        let stateA = try await sessionStore.signInState(for: key(walletA))
        let stateB = try await sessionStore.signInState(for: key(walletB))
        XCTAssertEqual(stateA, .signedOut, "a session was kept for a sign-in a switch and back closed")
        XCTAssertEqual(stateB, .signedOut)
    }

    /// A wallet switch that fails after writing the registry posts nothing; «Switch Back» writes it again. A pair
    /// CardsRelay answers across those writes is kept for neither wallet (review C9, AC-17).
    func testRegistryWritesWithNoNotificationWhileTheCodeIsVerifiedKeepNoSession() async throws {
        let repository = makeRepository()
        _ = try await repository.login(email: emailA)
        CardsRelayStubURLProtocol.hold(path: "/verify-email", requestNumber: 1)
        let verify = Task { try await repository.verifyEmail(code: "123456") }
        let deadline = Date().addingTimeInterval(5)
        while requests("/verify-email").isEmpty, Date() < deadline { try await Task.sleep(nanoseconds: 1_000_000) }
        context.writeRegistry(walletB)
        context.writeRegistry(walletA)
        CardsRelayStubURLProtocol.release(path: "/verify-email")
        // No notification closes the screens: the answer itself closes the sign-in, back to the email (review C11).
        await assertThrows(.noSession) { try await verify.value }
        let stateA = try await sessionStore.signInState(for: key(walletA))
        let stateB = try await sessionStore.signInState(for: key(walletB))
        XCTAssertEqual(stateA, .signedOut, "a session was kept for a sign-in the registry writes closed")
        XCTAssertEqual(stateB, .signedOut)
        await assertThrows(.noSession) { try await repository.verifyEmail(code: "123456") }
        XCTAssertEqual(requests("/verify-email").count, 1, "the closed sign-in verified a code again")
    }

    /// «Send a new code» on a code step that registry writes closed with no notification: no code is asked for the
    /// wallet now active, and the sign-in closes back to the email (review C11, AC-17).
    func testSendANewCodeAfterRegistryWritesWithNoNotificationClosesTheSignIn() async throws {
        let repository = makeRepository()
        _ = try await repository.login(email: emailA)
        context.writeRegistry(walletB)
        await assertThrows(.noSession) { try await repository.login(email: emailA) }
        XCTAssertEqual(requests("/login").count, 1, "a new code was asked after the registry writes closed the sign-in")
        await assertThrows(.noSession) { try await repository.verifyEmail(code: "123456") }
    }

    /// «Send a new code» whose store read fails after a write of the registry that no notification followed: the
    /// sign-in closes back to the email, no code is asked, and the step is disarmed (review C19, AC-17).
    func testSendANewCodeWhoseStoreReadFailsAfterARegistryWriteWithNoNotificationClosesTheSignIn() async throws {
        let repository = makeRepository()
        await settle()
        _ = try await repository.login(email: emailA)
        failing.onNextRead { [self] in
            context.writeRegistry(walletB)
            failing.set(read: true)
        }
        await assertThrows(.noSession) { try await repository.login(email: emailA) }
        failing.set(read: false)
        XCTAssertEqual(requests("/login").count, 1, "a code was asked after the sign-in closed")
        await assertThrows(.noSession) { try await repository.verifyEmail(code: "123456") }
    }

    /// A write of the registry that no notification follows while login stages the email: the sign-in closes back to
    /// the email and no code is asked (review C19, AC-17).
    func testARegistryWriteWithNoNotificationWhileLoginStagesTheEmailClosesTheSignIn() async throws {
        defaults.removeObject(forKey: Self.installSweptKey)
        failing.set(accounts: true)
        let repository = makeRepository()
        await settle()
        // The store read's install sweep fails, so staging runs it again; the write lands in that second one.
        failing.onNextAccountListings([
            { throw FailingKeychain.Failure() },
            { [context, walletB] in
                context.writeRegistry(walletB)
                throw FailingKeychain.Failure()
            },
        ])
        await assertThrows(.noSession) { try await repository.login(email: emailA) }
        failing.set(accounts: false)
        XCTAssertTrue(requests("/login").isEmpty, "a code was asked for a sign-in a registry write closed")
        await assertThrows(.noSession) { try await repository.verifyEmail(code: "123456") }
    }

    /// After a registry write with no notification closed «Send a new code», the step is disarmed: the user's next
    /// Continue on the email, now for the new wallet, sends its code instead of closing once more (review C20, AC-17).
    func testASignInClosedByARegistryWriteWithNoNotificationLeavesNoStaleStepBehind() async throws {
        let repository = makeRepository()
        _ = try await repository.login(email: emailA)
        CardsRelayStubURLProtocol.hold(path: "/login", requestNumber: 2)
        let resend = Task { try await repository.login(email: emailA) }
        let deadline = Date().addingTimeInterval(5)
        while requests("/login").count < 2, Date() < deadline { try await Task.sleep(nanoseconds: 1_000_000) }
        context.writeRegistry(walletB)
        CardsRelayStubURLProtocol.release(path: "/login")
        await assertThrows(.noSession) { try await resend.value }
        _ = try await repository.login(email: emailB)
        XCTAssertEqual(requests("/login").count, 3, "the next sign-in was closed by the previous one's stale step")
    }

    /// «Send a new code» whose own request is answered after a write of the registry that no notification followed:
    /// the sign-in closes back to the email, disarmed, and nothing more is asked (review C15, AC-17).
    func testSendANewCodeWhoseRequestOutlivesARegistryWriteWithNoNotificationClosesTheSignIn() async throws {
        let repository = makeRepository()
        _ = try await repository.login(email: emailA)
        CardsRelayStubURLProtocol.hold(path: "/login", requestNumber: 2)
        let resend = Task { try await repository.login(email: emailA) }
        let deadline = Date().addingTimeInterval(5)
        while requests("/login").count < 2, Date() < deadline { try await Task.sleep(nanoseconds: 1_000_000) }
        context.writeRegistry(walletB)
        CardsRelayStubURLProtocol.release(path: "/login")
        await assertThrows(.noSession) { try await resend.value }
        await assertThrows(.noSession) { try await repository.verifyEmail(code: "123456") }
        XCTAssertEqual(requests("/login").count, 2)
        XCTAssertTrue(requests("/verify-email").isEmpty)
    }

    /// A write of the registry that no notification follows, right after the verified pair is saved: the sign-in
    /// closes back to the email and the step is disarmed (review C17, AC-17).
    func testARegistryWriteWithNoNotificationAfterTheVerifyAnswerClosesTheSignIn() async throws {
        let repository = makeRepository()
        _ = try await repository.login(email: emailA)
        failing.onNextAdd { [context, walletB] in context.writeRegistry(walletB) }
        await assertThrows(.noSession) { try await repository.verifyEmail(code: "123456") }
        await assertThrows(.noSession) { try await repository.verifyEmail(code: "123456") }
        XCTAssertEqual(requests("/verify-email").count, 1)
        try await assertNoSessionForEitherWallet()
    }

    /// A write of the registry that no notification follows while the verified sign-in is published: the sign-in
    /// closes back to the email (review C17, AC-17).
    func testARegistryWriteWithNoNotificationWhileTheVerifiedSignInIsPublishedClosesTheSignIn() async throws {
        let repository = makeRepository()
        _ = try await repository.login(email: emailA)
        failing.onNextAdd { [failing, context, walletB] in
            failing.onFirstReadFindingAnItem { context.writeRegistry(walletB) }
        }
        await assertThrows(.noSession) { try await repository.verifyEmail(code: "123456") }
        XCTAssertEqual(requests("/verify-email").count, 1)
        try await assertNoSessionForEitherWallet()
    }

    /// A write on another network's registry (a wallet removed there) is no switch for this sign-in: its code is
    /// verified (review C10, AC-17).
    func testARegistryWriteOnAnotherNetworkKeepsAnOrdinaryVerify() async throws {
        let repository = makeRepository()
        _ = try await repository.login(email: emailA)
        CardsRelayStubURLProtocol.hold(path: "/verify-email", requestNumber: 1)
        let verify = Task { try await repository.verifyEmail(code: "123456") }
        let deadline = Date().addingTimeInterval(5)
        while requests("/verify-email").isEmpty, Date() < deadline { try await Task.sleep(nanoseconds: 1_000_000) }
        context.writeRegistry(nil, network: .mainnet)
        CardsRelayStubURLProtocol.release(path: "/verify-email")
        let verified = try await verify.value
        XCTAssertTrue(verified)
        let stateA = try await sessionStore.signInState(for: key(walletA))
        XCTAssertEqual(stateA, .signedIn(email: emailA), "a write on another network cancelled the sign-in")
    }

    /// A network switch and back while the code is verified moves neither the context nor the registry; the switches
    /// the repository was told of still close the sign-in (review C12, AC-17).
    func testNetworkSwitchAndBackWhileTheCodeIsVerifiedKeepsNoSession() async throws {
        let repository = makeRepository()
        _ = try await repository.login(email: emailA)
        CardsRelayStubURLProtocol.hold(path: "/verify-email", requestNumber: 1)
        let verify = Task { try await repository.verifyEmail(code: "123456") }
        let deadline = Date().addingTimeInterval(5)
        while requests("/verify-email").isEmpty, Date() < deadline { try await Task.sleep(nanoseconds: 1_000_000) }
        switchNetwork(to: .mainnet)
        switchNetwork(to: .testnet)
        CardsRelayStubURLProtocol.release(path: "/verify-email")
        let result = await verify.result
        if case .success(let verified) = result { XCTFail("verify answered \(verified) after a network switch and back") }
        let stateA = try await sessionStore.signInState(for: key(walletA))
        XCTAssertEqual(stateA, .signedOut, "a session was kept for a sign-in a network switch and back closed")
    }

    /// A first `login` that a switch closed after a later `login` armed the code step leaves that later arm in place
    /// (review C13, AC-17).
    func testALoginClosedAfterALaterLoginArmedKeepsTheLaterArm() async throws {
        let repository = makeRepository()
        await settle()
        CardsRelayStubURLProtocol.hold(path: "/login", requestNumber: 1)
        let first = Task { try await repository.login(email: emailA) }
        let deadline = Date().addingTimeInterval(5)
        while requests("/login").isEmpty, Date() < deadline { try await Task.sleep(nanoseconds: 1_000_000) }
        switchWallet(to: walletB)
        let second = try await repository.login(email: emailB)
        XCTAssertTrue(second)
        CardsRelayStubURLProtocol.release(path: "/login")
        let firstResult = await first.result
        if case .success(let sent) = firstResult { XCTFail("the first login answered \(sent) after a switch") }
        let verified = try await repository.verifyEmail(code: "123456")
        XCTAssertTrue(verified, "the later sign-in was disarmed by the earlier one")
        let stateB = try await sessionStore.signInState(for: key(walletB))
        XCTAssertEqual(stateB, .signedIn(email: emailB))
    }

    /// A switch and back in the hop from `login` into the client: the client runs login's own switch check and asks
    /// no code (review C7, AC-17).
    func testWalletSwitchAndBackAsTheClientStartsTheCodeRequestSendsNoCode() async throws {
        let repository = makeRepository()
        await settle()
        context.onFirstReadOffMain { [context, walletA, walletB] in
            context.writeRegistry(walletB)
            context.writeRegistry(walletA)
        }
        // No notification closes the screens: the answer itself closes the sign-in, back to the email (review C15).
        await assertThrows(.noSession) { try await repository.login(email: emailA) }
        XCTAssertTrue(requests("/login").isEmpty, "a code was asked for a sign-in a switch and back closed")
        await assertThrows(.noSession) { try await repository.verifyEmail(code: "123456") }
    }

    /// Registry writes that post nothing between `login` and `verifyEmail` (a failed switch, then «Switch Back»): the
    /// code is not verified and nothing is kept (review C9, AC-17).
    func testRegistryWritesWithNoNotificationBetweenLoginAndVerifyDropTheSignIn() async throws {
        let repository = makeRepository()
        _ = try await repository.login(email: emailA)
        context.writeRegistry(walletB)
        context.writeRegistry(walletA)
        // No notification closes the screens: the answer itself closes the sign-in, back to the email (review C11).
        await assertThrows(.noSession) { try await repository.verifyEmail(code: "123456") }
        await assertThrows(.noSession) { try await repository.verifyEmail(code: "123456") }
        XCTAssertTrue(requests("/verify-email").isEmpty, "a code was verified for a closed sign-in")
        XCTAssertFalse(apiLines.lines.contains { $0.contains("call=verifyLoginCode") },
                       "the client was called for a sign-in closed before it (review C17): \(apiLines.lines)")
        let stateA = try await sessionStore.signInState(for: key(walletA))
        XCTAssertEqual(stateA, .signedOut)
    }

    func testWalletSwitchAndBackBetweenLoginAndVerifyStillDropsTheSignIn() async throws {
        let repository = makeRepository()
        _ = try await repository.login(email: emailA)
        switchWallet(to: walletB)
        await settle()
        switchWallet(to: walletA)
        await settle()
        await assertThrows(.noSession) { try await repository.verifyEmail(code: "123456") }
        XCTAssertTrue(requests("/verify-email").isEmpty)
    }

    func testNetworkSwitchBetweenLoginAndVerifyThrowsNoSessionAndStoresNothing() async throws {
        let repository = makeRepository()
        _ = try await repository.login(email: emailA)
        switchNetwork(to: .mainnet)
        await settle()
        await assertThrows(.noSession) { try await repository.verifyEmail(code: "123456") }
        XCTAssertTrue(requests("/verify-email").isEmpty)
        let testnetState = try await sessionStore.signInState(for: key(walletA, .testnet))
        let mainnetState = try await sessionStore.signInState(for: key(walletA, .mainnet))
        XCTAssertEqual(testnetState, .signedOut)
        XCTAssertEqual(mainnetState, .signedOut)
    }

    // MARK: - Wallet switch republish (AC-12)

    func testSwitchToWalletBAndBackRepublishesPerKeyAndRemovesNothing() async throws {
        try await seedSignedIn(walletA, email: emailA)
        let repository = makeRepository()
        let observed = observe(repository)
        _ = await eventually { repository.isUserSignedIn }

        switchWallet(to: walletB)
        let signedOutOnB = await eventually { !repository.isUserSignedIn }
        XCTAssertTrue(signedOutOnB, "wallet B is not signed in")
        XCTAssertTrue(observed.published(nil))

        switchWallet(to: walletA)
        let backOnA = await eventually { repository.isUserSignedIn && observed.published(self.emailA) }
        XCTAssertTrue(backOnA, "wallet A is signed in with its own email")
        let state = try await sessionStore.signInState(for: key(walletA))
        XCTAssertEqual(state, .signedIn(email: emailA), "a switch removes no session")
    }

    func testNetworkSwitchRepublishesUnderTheNewKey() async throws {
        try await seedSignedIn(walletA, email: emailA)
        let repository = makeRepository()
        _ = await eventually { repository.isUserSignedIn }
        switchNetwork(to: .mainnet)
        let signedOut = await eventually { !repository.isUserSignedIn }
        XCTAssertTrue(signedOut)
        switchNetwork(to: .testnet)
        let signedIn = await eventually { repository.isUserSignedIn }
        XCTAssertTrue(signedIn)
    }

    // MARK: - signOut

    func testSignOutSuccessPublishesSignedOut() async throws {
        try await seedSignedIn(walletA, email: emailA)
        let repository = makeRepository()
        let observed = observe(repository)
        _ = await eventually { repository.isUserSignedIn }
        try await repository.signOut(from: repository.signOutTarget())
        let reached = await eventually { !repository.isUserSignedIn }
        XCTAssertTrue(reached)
        XCTAssertFalse(observed.signedIn.last ?? true)
        XCTAssertTrue(observed.published(nil))
        let state = try await sessionStore.signInState(for: key(walletA))
        XCTAssertEqual(state, .signedOut)
    }

    func testSignOutWithNoActiveWalletReturnsAndRemovesNothing() async throws {
        try await seedSignedIn(walletA, email: emailA)
        context.set(CardsRelayCallContext(walletId: nil, network: .testnet))
        let repository = makeRepository()
        try await repository.signOut(from: repository.signOutTarget())
        let state = try await sessionStore.signInState(for: key(walletA))
        XCTAssertEqual(state, .signedIn(email: emailA))
    }

    func testSignOutFailureThrowsSessionStoreFailedAndPublishesRemovalPending() async throws {
        try await seedSignedIn(walletA, email: emailA)
        let repository = makeRepository()
        let observed = observe(repository)
        _ = await eventually { repository.isUserSignedIn }
        failing.set(delete: true)
        await assertThrows(.sessionStoreFailed) { try await repository.signOut(from: repository.signOutTarget()) }
        failing.set(delete: false)
        let reached = await eventually { observed.published(nil) }
        XCTAssertTrue(reached, "the email is no longer published")
        XCTAssertTrue(repository.isUserSignedIn, "Log Out stays offered")
        XCTAssertTrue(repository.isRemovalPending)
        XCTAssertTrue(observed.signedIn.last ?? false)
    }

    /// The device was locked during the first Log Out: the item could be neither read nor deleted.
    func testASecondSignOutAfterAFailedUnreadableOnePublishesSignedOut() async throws {
        try await seedSignedIn(walletA, email: emailA)
        let repository = makeRepository()
        _ = await eventually { repository.isUserSignedIn }
        failing.set(read: true, delete: true)
        await assertThrows(.sessionStoreFailed) { try await repository.signOut(from: repository.signOutTarget()) }
        failing.set(read: false, delete: false)
        let pending = await eventually { repository.isRemovalPending }
        XCTAssertTrue(pending)

        try await repository.signOut(from: repository.signOutTarget())

        let reached = await eventually { !repository.isUserSignedIn && !repository.isRemovalPending }
        XCTAssertTrue(reached, "Log Out succeeded and the row still reads «Logging out didn't finish»")
    }

    /// `logout()` signs out of the wallet active when it was called, not of the one active when its task runs
    /// (PR #1649 review).
    func testLogoutSignsOutTheWalletActiveWhenItWasCalled() async throws {
        try await seedSignedIn(walletA, email: emailA)
        try await seedSignedIn(walletB, email: emailB)
        let repository = makeRepository()
        _ = await eventually { repository.isUserSignedIn }

        repository.logout()
        context.writeRegistry(walletB)

        var a = try await sessionStore.signInState(for: key(walletA))
        for _ in 0..<150 where a != .signedOut {
            try? await Task.sleep(nanoseconds: 20_000_000)
            a = try await sessionStore.signInState(for: key(walletA))
        }
        let b = try await sessionStore.signInState(for: key(walletB))
        XCTAssertEqual(a, .signedOut, "the wallet of the tap is still signed in")
        XCTAssertEqual(b, .signedIn(email: emailB), "the wallet active later was signed out")
    }

    /// A failed Log Out is the user's failed action: written as an error (ADR-0085).
    func testAFailedLogoutIsWrittenAsAnError() async throws {
        try await seedSignedIn(walletA, email: emailA)
        let repository = makeRepository()
        _ = await eventually { repository.isUserSignedIn }
        failing.set(delete: true)
        defer { failing.set(delete: false) }
        let lines = await capturedLines {
            repository.logout()
            _ = await self.eventually { repository.isRemovalPending }
            await self.settle()
        }
        let logout = lines.filter { $0.contains("call=logout outcome=") }
        XCTAssertEqual(logout.count, 1, "\(lines)")
        XCTAssertTrue(logout.allSatisfy { $0.contains("ERROR") }, "\(logout)")
    }

    func testLogoutPerformsTheSignOut() async throws {
        try await seedSignedIn(walletA, email: emailA)
        let repository = makeRepository()
        _ = await eventually { repository.isUserSignedIn }
        repository.logout()
        let reached = await eventually { !repository.isUserSignedIn }
        XCTAssertTrue(reached, "logout() is not a no-op")
        let state = try await sessionStore.signInState(for: key(walletA))
        XCTAssertEqual(state, .signedOut)
    }

    func testSignOutThenSignInWithAnotherEmailKeepsOnlyTheNewEmail() async throws {
        let repository = makeRepository()
        let observed = observe(repository)
        _ = try await repository.login(email: emailA)
        _ = try await repository.verifyEmail(code: "123456")
        try await repository.signOut(from: repository.signOutTarget())
        let out = await eventually { !repository.isUserSignedIn }
        XCTAssertTrue(out)

        _ = try await repository.login(email: emailB)
        _ = try await repository.verifyEmail(code: "654321")
        let reached = await eventually { repository.isUserSignedIn && observed.published(self.emailB) }
        XCTAssertTrue(reached)
        let state = try await sessionStore.signInState(for: key(walletA))
        XCTAssertEqual(state, .signedIn(email: emailB))
    }

    // MARK: - signInState throws

    func testUnreadableKeychainKeepsTheLastPublishedStateAndLogsOneLine() async throws {
        try await seedSignedIn(walletA, email: emailA)
        let repository = makeRepository()
        let observed = observe(repository)
        _ = await eventually { repository.isUserSignedIn && observed.published(self.emailA) }

        failing.set(read: true)
        let lines = await capturedLines {
            self.switchWallet(to: self.walletA)
            await self.settle()
        }
        failing.set(read: false)

        XCTAssertTrue(repository.isUserSignedIn)
        XCTAssertTrue(observed.published(emailA))
        XCTAssertEqual(lines.count, 1, "one log line: \(lines)")
        XCTAssertFalse(lines.contains { $0.contains(emailA) })
        // A refresh of the published state, retried by the next one (ADR-0085).
        XCTAssertTrue(lines.allSatisfy { $0.contains("WARNING") }, "\(lines)")
    }

    // MARK: - checkSession

    func testCheckSessionRepublishesFromTheStoreAndRethrowsTheClientsError() async throws {
        try await seedSignedIn(walletA, email: emailA)
        let repository = makeRepository()
        let started = await eventually { repository.isUserSignedIn }
        XCTAssertTrue(started)
        // The access credential is not a readable JWT, so the check renews; CardsRelay refuses the renewal.
        CardsRelayStubURLProtocol.stub(path: "/refresh-token", status: 401,
                                       body: CardsRelayGuideFixtures.errorAuthInvalid)
        await assertThrows(.authInvalid) { try await repository.checkSession() }
        let reached = await eventually { !repository.isUserSignedIn }
        XCTAssertTrue(reached, "republished in every outcome, also a failing one")
    }

    /// No active wallet is no session on any network: nothing is asked, nothing is thrown (PR #1649 review).
    func testCheckSessionWithNoActiveWalletOnDevnetSendsNothingAndPublishesSignedOut() async throws {
        context.set(CardsRelayCallContext(walletId: nil, network: .devnet))
        let repository = makeRepository()
        try await repository.checkSession()
        XCTAssertFalse(repository.isUserSignedIn)
        XCTAssertEqual(CardsRelayStubURLProtocol.requests.count, 0)
    }

    /// A switch to no wallet while the check reads the store: nothing is sent and the client writes no line.
    func testASwitchDuringTheChecksStoreReadSendsNothing() async throws {
        try await seedSignedIn(walletA, email: emailA)
        let repository = makeRepository()
        _ = await eventually { repository.isUserSignedIn }
        let before = apiLines.lines.count
        let registry = context
        failing.onNextRead { registry.writeRegistry(nil) }

        try await repository.checkSession()

        XCTAssertEqual(CardsRelayStubURLProtocol.requests.count, 0)
        XCTAssertEqual(apiLines.lines.count, before, "\(apiLines.lines)")
    }

    func testCheckSessionWithNoSessionRepublishesSignedOut() async throws {
        let repository = makeRepository()
        let observed = observe(repository)
        try await repository.checkSession()
        XCTAssertFalse(repository.isUserSignedIn)
        XCTAssertFalse(observed.signedIn.last ?? true)
    }

    /// The check reads the store, not the published state: a session the repository has not published yet is
    /// checked, and no session means nothing sent and no client line.
    func testCheckSessionWithoutAStoredSessionSendsNothingAndWritesNoLine() async throws {
        let repository = makeRepository()
        try await repository.checkSession()
        XCTAssertEqual(CardsRelayStubURLProtocol.requests.count, 0)
        XCTAssertFalse(apiLines.lines.contains { $0.contains("call=checkSession") }, "\(apiLines.lines)")
    }

    func testCheckSessionWithARemovalPendingSendsNothing() async throws {
        try await seedRemovalPending(walletA, email: emailA)
        let repository = makeRepository()
        try await repository.checkSession()
        XCTAssertEqual(CardsRelayStubURLProtocol.requests.count, 0)
        XCTAssertTrue(repository.isRemovalPending)
    }

    func testCheckSessionRightAfterTheRepositoryIsBuiltRenewsTheStoredSession() async throws {
        try await seedSignedIn(walletA, email: emailA)
        CardsRelayStubURLProtocol.stub(path: "/refresh-token", status: 200,
                                       body: "{\"accessToken\":\"test-access-2\",\"refreshToken\":\"test-refresh-2\"}")
        let repository = makeRepository()
        try await repository.checkSession()
        XCTAssertEqual(requests("/refresh-token").count, 1)
        XCTAssertTrue(repository.isUserSignedIn)
    }

    func testCheckSessionRethrowsTheClientsError() async throws {
        // Devnet has no CardsRelay server in this build: the client throws before anything is sent.
        try await seedSignedIn(walletA, email: emailA, network: .devnet)
        context.set(CardsRelayCallContext(walletId: walletA, network: .devnet))
        let repository = makeRepository()
        await assertThrows(.notAvailableOnNetwork) { try await repository.checkSession() }
    }

    // MARK: - Log content

    func testRepositoryLogLinesCarryNoEmailCodeOrToken() async throws {
        let repository = makeRepository()
        let lines = try await capturedLines {
            _ = try await repository.login(email: emailA)
            _ = try await repository.verifyEmail(code: " 12 34 56 ")
            _ = try await repository.login(email: emailB)
            try await repository.signOut(from: repository.signOutTarget())
            repository.logout()
            try? await repository.checkSession()
            await settle()
        }
        XCTAssertFalse(lines.isEmpty, "the repository logs the outcome of its sign-out")
        for line in lines {
            XCTAssertFalse(line.contains(emailA), line)
            XCTAssertFalse(line.contains(emailB), line)
            XCTAssertFalse(line.contains("123456"), line)
            XCTAssertFalse(line.contains("test-access"), line)
            XCTAssertFalse(line.contains("test-refresh"), line)
        }
    }
}

