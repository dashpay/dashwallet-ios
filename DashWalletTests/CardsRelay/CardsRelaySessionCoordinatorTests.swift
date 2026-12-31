//
//  CardsRelaySessionCoordinatorTests.swift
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

@testable import dashpay
import XCTest

private final class LogRecorder: @unchecked Sendable {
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

/// A settable clock for the coordinator.
private final class CardsRelayTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current = Date(timeIntervalSince1970: 1_800_000_000)

    var now: Date {
        get { lock.lock(); defer { lock.unlock() }; return current }
        set { lock.lock(); defer { lock.unlock() }; current = newValue }
    }

    var clock: CardsRelayClock {
        CardsRelayClock(now: { [self] in now })
    }
}

/// An in-memory store that records the order of its writes together with the number of renewal sends
/// the stub had seen at that moment, and that can hold `markRenewalStarted` until released.
private actor ProbeStore: CardsRelaySessionStore {
    enum Event: Equatable {
        case mark(sendsSoFar: Int)
        case save(sendsSoFar: Int)
        case clear
        case end
    }

    let inner = FailingCardsRelaySessionStore()
    private(set) var events: [Event] = []
    private(set) var markEntries = 0
    private var holding = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private(set) var loadEntries = 0
    private var holdingLoads = false
    private var loadWaiters: [CheckedContinuation<Void, Never>] = []
    private(set) var saveEntries = 0
    private var heldSaveEntry: Int?
    private var saveWaiters: [CheckedContinuation<Void, Never>] = []
    /// Every `save` and `end` call in the order the store received it ("sent") and finished applying it ("returned").
    private(set) var calls: [String] = []
    private(set) var endEntries = 0
    private var preHeldSaveEntry: Int?
    private var preHoldsEnd = false
    private var preHeldWaiters: [CheckedContinuation<Void, Never>] = []
    private var clockStep: (clock: CardsRelayTestClock, seconds: TimeInterval)?
    private var failingSaveEntry: Int?

    private static var sends: Int { CardsRelayStubURLProtocol.requests(forPath: "/refresh-token").count }

    func holdMarks() { holding = true }

    /// Makes only the `entry`-th `save` call (1-based) throw, after any hold on it was released.
    func failSave(entry: Int) { failingSaveEntry = entry }

    /// Every `markRenewalStarted` moves `clock` forward by `seconds` after it was applied: a suspension
    /// between the budget check and the send.
    func advanceClockOnMark(_ clock: CardsRelayTestClock, by seconds: TimeInterval) {
        clockStep = (clock, seconds)
    }

    func releaseMarks() {
        holding = false
        let pending = waiters
        waiters = []
        pending.forEach { $0.resume() }
    }

    /// Holds the `entry`-th `save` call (1-based, counted over the life of the store) after it was applied.
    func holdSave(entry: Int) { heldSaveEntry = entry }

    func releaseSaves() {
        heldSaveEntry = nil
        let pending = saveWaiters
        saveWaiters = []
        pending.forEach { $0.resume() }
    }

    /// Holds the `entry`-th `save` call BEFORE applying it, until `releasePreHeldWrites`.
    func holdSaveBeforeApplying(entry: Int) { preHeldSaveEntry = entry }

    /// Holds the first `end` call BEFORE applying it, until `releasePreHeldWrites`.
    func holdEndBeforeApplying() { preHoldsEnd = true }

    func releasePreHeldWrites() {
        preHeldSaveEntry = nil
        preHoldsEnd = false
        let pending = preHeldWaiters
        preHeldWaiters = []
        pending.forEach { $0.resume() }
    }

    func holdLoads() { holdingLoads = true }

    func releaseLoads() {
        holdingLoads = false
        let pending = loadWaiters
        loadWaiters = []
        pending.forEach { $0.resume() }
    }

    /// Reads first, then waits while held: the caller gets the value as it was before the wait.
    func load(_ key: CardsRelaySessionKey) async throws -> CardsRelayStoredSession? {
        let value = try await inner.load(key)
        loadEntries += 1
        if holdingLoads {
            await withCheckedContinuation { loadWaiters.append($0) }
        }
        return value
    }

    func save(_ pair: CardsRelaySessionPair, for key: CardsRelaySessionKey) async throws {
        saveEntries += 1
        let entry = saveEntries
        calls.append("save sent")
        if preHeldSaveEntry == entry {
            await withCheckedContinuation { preHeldWaiters.append($0) }
        }
        if failingSaveEntry == entry { throw FailingCardsRelaySessionStore.OperationFailed() }
        try await inner.save(pair, for: key)
        calls.append("save returned")
        events.append(.save(sendsSoFar: Self.sends))
        if heldSaveEntry == entry {
            await withCheckedContinuation { saveWaiters.append($0) }
        }
    }

    func markRenewalStarted(for key: CardsRelaySessionKey) async throws {
        markEntries += 1
        if holding {
            await withCheckedContinuation { waiters.append($0) }
        }
        try await inner.markRenewalStarted(for: key)
        events.append(.mark(sendsSoFar: Self.sends))
        if let step = clockStep { step.clock.now = step.clock.now.addingTimeInterval(step.seconds) }
    }

    func clearRenewalMark(for key: CardsRelaySessionKey) async throws {
        try await inner.clearRenewalMark(for: key)
        events.append(.clear)
    }

    func end(_ key: CardsRelaySessionKey) async throws {
        endEntries += 1
        calls.append("end sent")
        if preHoldsEnd {
            preHoldsEnd = false
            await withCheckedContinuation { preHeldWaiters.append($0) }
        }
        try await inner.end(key)
        calls.append("end returned")
        events.append(.end)
    }
}

private actor FinishFlag {
    private(set) var value = false

    func set() { value = true }
}

/// Holds a renewal task at its start until the test opens it.
private actor RenewalGate {
    private(set) var entered = false
    private var waiter: CheckedContinuation<Void, Never>?
    private var isOpen = false

    func enter() async {
        entered = true
        if isOpen { return }
        await withCheckedContinuation { waiter = $0 }
    }

    func open() {
        isOpen = true
        waiter?.resume()
        waiter = nil
    }
}

final class CardsRelaySessionCoordinatorTests: XCTestCase {
    private let walletA = Data(repeating: 0xA1, count: 32)
    private let walletB = Data(repeating: 0xB2, count: 32)
    private let renewalPath = "/refresh-token"

    private let store = ProbeStore()
    private let testClock = CardsRelayTestClock()
    private let recorder = LogRecorder()
    /// `log:` is the seam T16 adds: every coordinator writes its lines through it.
    private lazy var coordinators = CardsRelaySessionCoordinators(
        store: store,
        clock: testClock.clock,
        transport: CardsRelayTransport(configuration: CardsRelayStubURLProtocol.makeConfiguration()),
        log: { [recorder] in recorder.append($0) })

    override func setUp() {
        super.setUp()
        CardsRelayStubURLProtocol.reset()
    }

    override func tearDown() {
        CardsRelayStubURLProtocol.reset()
        super.tearDown()
    }

    // MARK: - Helpers

    private var coordinator: CardsRelaySessionCoordinator { coordinators.coordinator(for: .testnet) }

    private func key(_ wallet: Data) -> CardsRelaySessionKey {
        CardsRelaySessionKey(walletId: wallet, network: .testnet)
    }

    private func pair(_ n: Int) -> CardsRelaySessionPair {
        CardsRelaySessionPair(accessToken: "test-access-\(n)", refreshToken: "test-refresh-\(n)")
    }

    private func seed(_ wallet: Data, _ n: Int = 1) async throws {
        try await store.inner.save(pair(n), for: key(wallet))
    }

    private func stubRenewal(answeringWith n: Int) {
        CardsRelayStubURLProtocol.stub(
            path: renewalPath, status: 200,
            body: "{\"accessToken\":\"test-access-\(n)\",\"refreshToken\":\"test-refresh-\(n)\"}")
    }

    private func stubRenewalRefused() {
        CardsRelayStubURLProtocol.stub(path: renewalPath, status: 401, body: CardsRelayGuideFixtures.errorAuthInvalid)
    }

    private var sentRefreshTokens: [String] {
        CardsRelayStubURLProtocol.requests(forPath: renewalPath).compactMap { request in
            guard let body = request.body,
                  let object = try? JSONSerialization.jsonObject(with: body) as? [String: String] else { return nil }
            return object["refreshToken"]
        }
    }

    private func assertThrows(_ expected: CardsRelayError,
                              file: StaticString = #filePath, line: UInt = #line,
                              _ operation: () async throws -> some Any) async {
        do {
            _ = try await operation()
            XCTFail("expected \(expected)", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? CardsRelayError, expected, file: file, line: line)
        }
    }

    // MARK: - Session values and endpoints show no secret

    /// Every other value that holds a secret: session credentials, a request's refund address and attempt key,
    /// and an endpoint's email, code and tokens.
    func testDumpAndMirrorOfSessionValuesRequestAndEndpointShowNoSecret() throws {
        let pair = CardsRelaySessionPair(accessToken: "test-access-SECRET", refreshToken: "test-refresh-SECRET")
        let request = CardsRelayOrderRequest(merchantId: "m-fixed", amount: .denomination(CardsRelayAmount(text: "10")),
                                             refundAddress: "yFakeRequestRefundAddrSecret000", attemptKey: "KEY-SECRET",
                                             paymentNetwork: .core)
        let url = try XCTUnwrap(URL(string: "https://example.invalid"))
        let values: [Any] = [
            pair,
            CardsRelayStoredSession(pair: pair, renewalStarted: true),
            CardsRelayCredential(accessToken: "test-access-SECRET", generation: 1),
            request,
            CardsRelayEndpoint.verifyLoginCode(baseURL: url, email: "user-SECRET@example.invalid", code: "123456"),
            CardsRelayEndpoint.refreshToken(baseURL: url, refreshToken: "test-refresh-SECRET"),
            CardsRelayEndpoint.placeOrder(baseURL: url, accessToken: "test-access-SECRET", request: request),
        ]
        for value in values {
            var dumped = ""
            dump(value, to: &dumped)
            let mirrored = String(describing: Array(Mirror(reflecting: value).children))
            for text in [dumped, mirrored] {
                XCTAssertFalse(text.contains("SECRET"), "a secret is shown: \(text)")
                XCTAssertFalse(text.contains("123456"), "the login code is shown: \(text)")
            }
        }
    }

    // MARK: - Registry and credentials (flow 4)

    func testRegistryReturnsTheSameCoordinatorForANetwork() {
        XCTAssertIdentical(coordinators.coordinator(for: .testnet), coordinators.coordinator(for: .testnet))
    }

    /// The retry window is measured on a monotonic clock: the system clock's readings count from its own start,
    /// not from the device's wall clock, and never go back.
    func testSystemClockIsMonotonicNotWallTime() {
        let first = CardsRelayClock.system.now()
        let second = CardsRelayClock.system.now()
        XCTAssertGreaterThanOrEqual(second, first)
        XCTAssertLessThan(second.timeIntervalSince(first), 1)
        // A wall-clock reading would be ~25 years after the reference date; this one counts from the clock's start.
        XCTAssertLessThan(second.timeIntervalSinceReferenceDate, Date().timeIntervalSinceReferenceDate / 2)
    }

    func testCredentialLoadsStoredSessionAsGenerationOne() async throws {
        try await seed(walletA)

        let credential = try await coordinator.credential(for: walletA)

        XCTAssertEqual(credential, CardsRelayCredential(accessToken: "test-access-1", generation: 1))
        XCTAssertTrue(CardsRelayStubURLProtocol.requests.isEmpty)
    }

    func testCredentialWithoutSessionThrowsNoSessionAndSendsNothing() async {
        await assertThrows(.noSession) { try await coordinator.credential(for: walletA) }
        XCTAssertTrue(CardsRelayStubURLProtocol.requests.isEmpty)
    }

    func testAdoptSavesThePairAndHoldsItAsGenerationOne() async throws {
        let adopted = await coordinator.adopt(pair(1), for: walletA)

        XCTAssertEqual(adopted, CardsRelayCredential(accessToken: "test-access-1", generation: 1))
        let stored = try await store.inner.load(key(walletA))
        XCTAssertEqual(stored, CardsRelayStoredSession(pair: pair(1), renewalStarted: false))
        let held = try await coordinator.credential(for: walletA)
        XCTAssertEqual(held, adopted)
    }

    // MARK: - One renewal at a time (AC-06)

    func testTwoRefusalsForGenerationOneSendExactlyOneRenewal() async throws {
        try await seed(walletA)
        _ = try await coordinator.credential(for: walletA)
        stubRenewal(answeringWith: 2)

        let (first, second) = await holdRenewalSendWithTwoCallsInside()
        let sendsWhileBothWait = sentRefreshTokens
        CardsRelayStubURLProtocol.release(path: renewalPath)

        let firstResult = try await first.value
        let secondResult = try await second.value

        let expected = CardsRelayCredential(accessToken: "test-access-2", generation: 2)
        XCTAssertEqual(firstResult, expected)
        XCTAssertEqual(secondResult, expected)
        XCTAssertEqual(sendsWhileBothWait, ["test-refresh-1"], "a second call sent its own renewal")
        XCTAssertEqual(sentRefreshTokens, ["test-refresh-1"])
        let marks = await store.events.filter { if case .mark = $0 { return true } else { return false } }
        XCTAssertEqual(marks.count, 1)
    }

    func testRefusalForReplacedGenerationReturnsCurrentCredentialWithoutRenewing() async throws {
        try await seed(walletA)
        _ = try await coordinator.credential(for: walletA)
        stubRenewal(answeringWith: 2)
        _ = try await coordinator.sessionRefused(generation: 1, for: walletA)

        let late = try await coordinator.sessionRefused(generation: 1, for: walletA)

        XCTAssertEqual(late, CardsRelayCredential(accessToken: "test-access-2", generation: 2))
        XCTAssertEqual(sentRefreshTokens, ["test-refresh-1"])
    }

    func testSpentRefreshTokenIsNeverPresentedAgain() async throws {
        try await seed(walletA)
        _ = try await coordinator.credential(for: walletA)
        stubRenewal(answeringWith: 2)
        _ = try await coordinator.sessionRefused(generation: 1, for: walletA)
        stubRenewal(answeringWith: 3)

        let next = try await coordinator.sessionRefused(generation: 2, for: walletA)

        XCTAssertEqual(next, CardsRelayCredential(accessToken: "test-access-3", generation: 3))
        XCTAssertEqual(sentRefreshTokens, ["test-refresh-1", "test-refresh-2"])
    }

    func testRenewalSetsTheMarkBeforeSendingAndSavingClearsIt() async throws {
        try await seed(walletA)
        _ = try await coordinator.credential(for: walletA)
        stubRenewal(answeringWith: 2)

        _ = try await coordinator.sessionRefused(generation: 1, for: walletA)

        let events = await store.events
        XCTAssertEqual(events, [.mark(sendsSoFar: 0), .save(sendsSoFar: 1)])
        let stored = try await store.inner.load(key(walletA))
        XCTAssertEqual(stored, CardsRelayStoredSession(pair: pair(2), renewalStarted: false))
    }

    // MARK: - Refused session (AC-09)

    func testRenewalAnsweredAuthInvalidEndsTheSessionAndNeverSendsItsTokenAgain() async throws {
        try await seed(walletA)
        _ = try await coordinator.credential(for: walletA)
        stubRenewalRefused()

        await assertThrows(.authInvalid) { try await coordinator.sessionRefused(generation: 1, for: walletA) }

        let events = await store.events
        XCTAssertTrue(events.contains(.end))
        let stored = try await store.inner.load(key(walletA))
        XCTAssertNil(stored)
        XCTAssertEqual(sentRefreshTokens, ["test-refresh-1"])

        await assertThrows(.authInvalid) { try await coordinator.sessionRefused(generation: 1, for: walletA) }
        await assertThrows(.noSession) { try await coordinator.credential(for: walletA) }
        XCTAssertEqual(sentRefreshTokens, ["test-refresh-1"])
    }

    func testSessionRefusedAfterRepeatEndsTheSessionAndSendsNothing() async throws {
        _ = await coordinator.adopt(pair(1), for: walletA)

        await assertThrows(.authInvalid) {
            try await coordinator.sessionRefusedAfterRepeat(generation: 1, for: walletA)
        }

        let events = await store.events
        XCTAssertTrue(events.contains(.end))
        let stored = try await store.inner.load(key(walletA))
        XCTAssertNil(stored)
        await assertThrows(.authInvalid) { try await coordinator.sessionRefused(generation: 1, for: walletA) }
        XCTAssertTrue(CardsRelayStubURLProtocol.requests.isEmpty)
    }

    // MARK: - Stale mark (AC-07b)

    func testStaleMarkWithNothingHeldEndsTheSessionAndReportsRenewalAbandoned() async throws {
        try await seed(walletA)
        try await store.inner.markRenewalStarted(for: key(walletA))

        await assertThrows(.renewalAbandoned) { try await coordinator.credential(for: walletA) }

        let events = await store.events
        XCTAssertEqual(events, [.end])
        let stored = try await store.inner.load(key(walletA))
        XCTAssertNil(stored)
        XCTAssertTrue(CardsRelayStubURLProtocol.requests.isEmpty)
    }

    // MARK: - A failed store read is not an absent record (AC-11b)

    func testFailedLoadReportsSessionStoreFailedSendsNothingAndLeavesTheRecordAndTheWalletAlone() async throws {
        try await seed(walletA)
        await store.inner.setFailing(.load, true)

        await assertThrows(.sessionStoreFailed) { try await coordinator.credential(for: walletA) }

        XCTAssertTrue(CardsRelayStubURLProtocol.requests.isEmpty)
        await store.inner.setFailing(.load, false)
        let stored = try await store.inner.load(key(walletA))
        XCTAssertEqual(stored, CardsRelayStoredSession(pair: pair(1), renewalStarted: false))
        let events = await store.events
        XCTAssertFalse(events.contains(.end), "a failed read ended the session")
        let credential = try await coordinator.credential(for: walletA)
        XCTAssertEqual(credential, CardsRelayCredential(accessToken: "test-access-1", generation: 1))
    }

    func testFailedLoadOfARecordWithARenewalMarkReportsSessionStoreFailedNotRenewalAbandoned() async throws {
        try await seed(walletA)
        try await store.inner.markRenewalStarted(for: key(walletA))
        await store.inner.setFailing(.load, true)

        await assertThrows(.sessionStoreFailed) { try await coordinator.credential(for: walletA) }

        XCTAssertTrue(CardsRelayStubURLProtocol.requests.isEmpty)
        let events = await store.events
        XCTAssertFalse(events.contains(.end), "a failed read ended the session")
        await store.inner.setFailing(.load, false)
        let stored = try await store.inner.load(key(walletA))
        XCTAssertEqual(stored, CardsRelayStoredSession(pair: pair(1), renewalStarted: true))
    }

    func testStaleMarkWithAFailingEndReportsRenewalAbandonedThenNoSessionAndSendsNothing() async throws {
        try await seed(walletA)
        try await store.inner.markRenewalStarted(for: key(walletA))
        await store.inner.setFailing(.end, true)

        await assertThrows(.renewalAbandoned) { try await coordinator.credential(for: walletA) }
        await assertThrows(.noSession) { try await coordinator.credential(for: walletA) }

        XCTAssertTrue(CardsRelayStubURLProtocol.requests.isEmpty)
    }

    func testPairHeldInMemoryWinsOverAMarkInTheStore() async throws {
        let adopted = await coordinator.adopt(pair(1), for: walletA)
        try await store.inner.markRenewalStarted(for: key(walletA))

        let credential = try await coordinator.credential(for: walletA)

        XCTAssertEqual(credential, adopted)
        let events = await store.events
        XCTAssertFalse(events.contains(.end))
        XCTAssertTrue(CardsRelayStubURLProtocol.requests.isEmpty)
    }

    // MARK: - Failed save (AC-11)

    func testFailedSaveKeepsTheRenewedPairForTheRestOfTheRun() async throws {
        try await seed(walletA)
        _ = try await coordinator.credential(for: walletA)
        stubRenewal(answeringWith: 2)
        await store.inner.setFailing(.save, true)

        let renewed = try await coordinator.sessionRefused(generation: 1, for: walletA)

        XCTAssertEqual(renewed, CardsRelayCredential(accessToken: "test-access-2", generation: 2))
        let held = try await coordinator.credential(for: walletA)
        XCTAssertEqual(held, renewed)
        let stored = try await store.inner.load(key(walletA))
        XCTAssertEqual(stored?.pair, pair(1))
        XCTAssertEqual(stored?.renewalStarted, true)

        stubRenewal(answeringWith: 3)
        let next = try await coordinator.sessionRefused(generation: 2, for: walletA)
        XCTAssertEqual(next, CardsRelayCredential(accessToken: "test-access-3", generation: 3))
        XCTAssertEqual(sentRefreshTokens, ["test-refresh-1", "test-refresh-2"])
    }

    // MARK: - Independent wallets

    func testWalletsAAndBOnTestnetKeepSeparatePairsAndGenerations() async throws {
        try await seed(walletA, 1)
        try await seed(walletB, 5)
        _ = try await coordinator.credential(for: walletA)
        _ = try await coordinator.credential(for: walletB)
        stubRenewal(answeringWith: 2)

        let renewedA = try await coordinator.sessionRefused(generation: 1, for: walletA)

        XCTAssertEqual(renewedA, CardsRelayCredential(accessToken: "test-access-2", generation: 2))
        let credentialB = try await coordinator.credential(for: walletB)
        XCTAssertEqual(credentialB, CardsRelayCredential(accessToken: "test-access-5", generation: 1))
        let storedB = try await store.inner.load(key(walletB))
        XCTAssertEqual(storedB, CardsRelayStoredSession(pair: pair(5), renewalStarted: false))
        XCTAssertEqual(sentRefreshTokens, ["test-refresh-1"])
    }

    func testTwoWalletsRefusedAtOnceEachSendOneRenewalAndNeitherWaitsForTheOther() async throws {
        try await seed(walletA, 1)
        try await seed(walletB, 5)
        _ = try await coordinator.credential(for: walletA)
        _ = try await coordinator.credential(for: walletB)
        func renewed(_ n: Int) -> CardsRelayStubURLProtocol.Answer {
            let body = "{\"accessToken\":\"test-access-\(n)\",\"refreshToken\":\"test-refresh-\(n)\"}"
            return .response(status: 200, body: Data(body.utf8))
        }
        CardsRelayStubURLProtocol.stub(path: renewalPath, answers: [renewed(2), renewed(6)])
        CardsRelayStubURLProtocol.hold(path: renewalPath, requestNumber: 1)

        let refusedA = Task { try await self.coordinator.sessionRefused(generation: 1, for: self.walletA) }
        await waitUntil("wallet A's renewal request to reach the transport") {
            CardsRelayStubURLProtocol.requests(forPath: self.renewalPath).count == 1
        }
        let refusedB = Task { try await self.coordinator.sessionRefused(generation: 1, for: self.walletB) }
        // The first renewal is still held; the second wallet must complete without it.
        let finishedB = EnteredFlag()
        let watcher = Task {
            _ = try? await refusedB.value
            finishedB.raise()
        }
        await waitUntil("wallet B's renewal to complete while wallet A's is held") { finishedB.isRaised }
        let heldCount = sentRefreshTokens.count
        CardsRelayStubURLProtocol.release(path: renewalPath)
        await watcher.value

        let resultA = try await refusedA.value
        let resultB = try await refusedB.value
        XCTAssertEqual(resultA, CardsRelayCredential(accessToken: "test-access-2", generation: 2))
        XCTAssertEqual(resultB, CardsRelayCredential(accessToken: "test-access-6", generation: 2))
        XCTAssertEqual(heldCount, 2, "wallet B's renewal was not sent while wallet A's was held")
        XCTAssertEqual(sentRefreshTokens.sorted(), ["test-refresh-1", "test-refresh-5"])
        let storedA = try await store.inner.load(key(walletA))
        let storedB = try await store.inner.load(key(walletB))
        XCTAssertEqual(storedA, CardsRelayStoredSession(pair: pair(2), renewalStarted: false))
        XCTAssertEqual(storedB, CardsRelayStoredSession(pair: pair(6), renewalStarted: false))
    }

    // MARK: - One retry of a temporarily failed renewal (AC-07)

    private var temporaryAnswer: CardsRelayStubURLProtocol.Answer {
        .response(status: 503, body: Data(CardsRelayGuideFixtures.errorServiceUnavailable.utf8))
    }

    private var renewedAnswer: CardsRelayStubURLProtocol.Answer {
        let body = "{\"accessToken\":\"test-access-2\",\"refreshToken\":\"test-refresh-2\"}"
        return .response(status: 200, body: Data(body.utf8))
    }

    /// A flag a task raises on its way into the coordinator.
    private final class EnteredFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var raised = false

        func raise() {
            lock.lock()
            defer { lock.unlock() }
            raised = true
        }

        var isRaised: Bool {
            lock.lock()
            defer { lock.unlock() }
            return raised
        }
    }

    /// Gates the renewal send itself: the first call's request is held at the transport, a second call for the same
    /// refused generation is started and waited for until it is inside the coordinator. The caller releases the
    /// request with `CardsRelayStubURLProtocol.release(path:)`.
    private func holdRenewalSendWithTwoCallsInside(
        file: StaticString = #filePath, line: UInt = #line
    ) async -> (first: Task<CardsRelayCredential, Error>, second: Task<CardsRelayCredential, Error>) {
        CardsRelayStubURLProtocol.hold(path: renewalPath, requestNumber: 1)
        let first = Task { try await self.coordinator.sessionRefused(generation: 1, for: self.walletA) }
        await waitUntil("the renewal request to reach the transport", file: file, line: line) {
            CardsRelayStubURLProtocol.requests(forPath: self.renewalPath).count == 1
        }
        let entered = EnteredFlag()
        let second = Task {
            entered.raise()
            return try await self.coordinator.sessionRefused(generation: 1, for: self.walletA)
        }
        await waitUntil("the second call to start", file: file, line: line) { entered.isRaised }
        // The second call is inside once the coordinator counts it as waiting on the first call's renewal.
        await waitUntil("the second call to join the renewal", file: file, line: line) {
            await self.coordinator.waitingCallers(for: self.walletA) == 1
        }
        return (first, second)
    }

    private func holdSession() async throws {
        try await seed(walletA)
        _ = try await coordinator.credential(for: walletA)
    }

    private func assertSessionEndedAndNeverSentAgain(sends: Int, line: UInt = #line) async throws {
        let events = await store.events
        XCTAssertTrue(events.contains(.end), line: line)
        XCTAssertEqual(sentRefreshTokens.count, sends, line: line)
        await assertThrows(.noSession, line: line) { try await coordinator.credential(for: walletA) }
        _ = try? await coordinator.sessionRefused(generation: 1, for: walletA)
        XCTAssertEqual(sentRefreshTokens.count, sends, line: line)
    }

    func testTemporaryFirstFailureIsRetriedOnceWithTheSameToken() async throws {
        try await holdSession()
        CardsRelayStubURLProtocol.stub(path: renewalPath, answers: [temporaryAnswer, renewedAnswer])

        let renewed = try await coordinator.sessionRefused(generation: 1, for: walletA)

        XCTAssertEqual(renewed, CardsRelayCredential(accessToken: "test-access-2", generation: 2))
        XCTAssertEqual(sentRefreshTokens, ["test-refresh-1", "test-refresh-1"])
        let stored = try await store.inner.load(key(walletA))
        XCTAssertEqual(stored, CardsRelayStoredSession(pair: pair(2), renewalStarted: false))
        let events = await store.events
        XCTAssertFalse(events.contains(.end))
        XCTAssertEqual(events.last, .save(sendsSoFar: 2))
    }

    func testTimeoutThenTemporaryFailureEndsTheSessionWithoutAThirdSend() async throws {
        try await holdSession()
        CardsRelayStubURLProtocol.stub(path: renewalPath, answers: [.failure(.timedOut), temporaryAnswer])

        await assertThrows(.renewalAbandoned) { try await coordinator.sessionRefused(generation: 1, for: walletA) }

        XCTAssertEqual(sentRefreshTokens, ["test-refresh-1", "test-refresh-1"])
        let stored = try await store.inner.load(key(walletA))
        XCTAssertNil(stored)
        try await assertSessionEndedAndNeverSentAgain(sends: 2)
    }

    /// The first send times out `seconds` after it started; the retry is answered with a new pair.
    private func renewAfterFirstSendTimedOut(after seconds: TimeInterval) async throws {
        try await holdSession()
        let testClock = self.testClock
        CardsRelayStubURLProtocol.onRequest(path: renewalPath) { count in
            if count == 1 { testClock.now = testClock.now.addingTimeInterval(seconds) }
        }
        CardsRelayStubURLProtocol.stub(path: renewalPath, answers: [.failure(.timedOut), renewedAnswer])
    }

    func testRetryTwentySecondsAfterTheFirstSendIsSentWithTheSameToken() async throws {
        try await renewAfterFirstSendTimedOut(after: 20)

        let renewed = try await coordinator.sessionRefused(generation: 1, for: walletA)

        XCTAssertEqual(renewed, CardsRelayCredential(accessToken: "test-access-2", generation: 2))
        XCTAssertEqual(sentRefreshTokens, ["test-refresh-1", "test-refresh-1"])
    }

    func testRetryFiftyNineSecondsAfterTheFirstSendIsSentWithTheSameToken() async throws {
        try await renewAfterFirstSendTimedOut(after: 59)

        let renewed = try await coordinator.sessionRefused(generation: 1, for: walletA)

        XCTAssertEqual(renewed, CardsRelayCredential(accessToken: "test-access-2", generation: 2))
        XCTAssertEqual(sentRefreshTokens, ["test-refresh-1", "test-refresh-1"])
    }

    func testRetryExactlySixtySecondsAfterTheFirstSendIsSentWithTheSameToken() async throws {
        try await renewAfterFirstSendTimedOut(after: 60)

        let renewed = try await coordinator.sessionRefused(generation: 1, for: walletA)

        XCTAssertEqual(renewed, CardsRelayCredential(accessToken: "test-access-2", generation: 2))
        XCTAssertEqual(sentRefreshTokens, ["test-refresh-1", "test-refresh-1"])
    }

    func testClockSixtyPointZeroZeroOneSecondsBeforeTheRetrySendsNoRetry() async throws {
        try await renewAfterFirstSendTimedOut(after: 60.001)

        await assertThrows(.renewalAbandoned) { try await coordinator.sessionRefused(generation: 1, for: walletA) }

        XCTAssertEqual(sentRefreshTokens, ["test-refresh-1"])
        let stored = try await store.inner.load(key(walletA))
        XCTAssertNil(stored)
        try await assertSessionEndedAndNeverSentAgain(sends: 1)
    }

    func testClockPastSixtySecondsBeforeTheRetrySendsNoRetry() async throws {
        try await renewAfterFirstSendTimedOut(after: 61)

        await assertThrows(.renewalAbandoned) { try await coordinator.sessionRefused(generation: 1, for: walletA) }

        XCTAssertEqual(sentRefreshTokens, ["test-refresh-1"])
        let stored = try await store.inner.load(key(walletA))
        XCTAssertNil(stored)
        try await assertSessionEndedAndNeverSentAgain(sends: 1)
    }

    func testEndFailingAfterAFailedRetryStillReportsRenewalAbandonedAndDropsTheSession() async throws {
        try await holdSession()
        await store.inner.setFailing(.end, true)
        CardsRelayStubURLProtocol.stub(path: renewalPath, answers: [.failure(.timedOut), temporaryAnswer])

        await assertThrows(.renewalAbandoned) { try await coordinator.sessionRefused(generation: 1, for: walletA) }

        XCTAssertEqual(sentRefreshTokens, ["test-refresh-1", "test-refresh-1"])
        await assertThrows(.noSession) { try await coordinator.credential(for: walletA) }
        _ = try? await coordinator.sessionRefused(generation: 1, for: walletA)
        XCTAssertEqual(sentRefreshTokens.count, 2)
    }

    // MARK: - A renewal that never left the device is no presentation (review T5)

    func testRenewalThatNeverLeftTheDeviceSpendsNoPresentationAndClearsTheMark() async throws {
        try await holdSession()
        for _ in 0..<3 {
            CardsRelayStubURLProtocol.stub(path: renewalPath, answer: .failure(.notConnectedToInternet))
            await assertThrows(.connectionFailed) { try await coordinator.sessionRefused(generation: 1, for: walletA) }
            let stored = try await store.inner.load(key(walletA))
            XCTAssertEqual(stored, CardsRelayStoredSession(pair: pair(1), renewalStarted: false),
                           "the mark of a renewal that was never sent is kept")
        }
        XCTAssertEqual(sentRefreshTokens.count, 3, "an unsent renewal ended the session or skipped a send")
        stubRenewal(answeringWith: 2)
        let renewed = try await coordinator.sessionRefused(generation: 1, for: walletA)
        XCTAssertEqual(renewed.accessToken, "test-access-2")
    }

    /// A send whose outcome is unknown still counts: after it, an unsent one does not reset the budget.
    func testRenewalThatNeverLeftTheDeviceAfterAnUnknownOutcomeKeepsTheMark() async throws {
        try await holdSession()
        CardsRelayStubURLProtocol.stub(path: renewalPath, answers: [.failure(.timedOut), .failure(.cannotFindHost)])

        await assertThrows(.connectionFailed) { try await coordinator.sessionRefused(generation: 1, for: walletA) }

        let stored = try await store.inner.load(key(walletA))
        XCTAssertEqual(stored?.renewalStarted, true, "the credential may be spent, yet a relaunch would restore it")
    }

    /// Every 429 is a wait that CardsRelay answered before it looked at the credential: no presentation, mark cleared.
    func testRenewalLimitedWithAnotherCodeThanRateLimitedSpendsNoPresentation() async throws {
        try await holdSession()
        let limited = #"{"code": "BRAND_NEW_LIMIT", "retryAfter": 5}"#
        for _ in 0..<3 {
            CardsRelayStubURLProtocol.stub(path: renewalPath, status: 429, body: limited)
            await assertThrows(.unrecognised(code: "BRAND_NEW_LIMIT", httpStatus: 429, inputs: [], retryAfter: 5)) {
                try await self.coordinator.sessionRefused(generation: 1, for: self.walletA)
            }
            let stored = try await store.inner.load(key(walletA))
            XCTAssertEqual(stored?.renewalStarted, false, "the mark of a limited renewal is kept")
        }
        XCTAssertEqual(sentRefreshTokens.count, 3)
        stubRenewal(answeringWith: 2)
        let renewed = try await coordinator.sessionRefused(generation: 1, for: walletA)
        XCTAssertEqual(renewed.accessToken, "test-access-2")
    }

    // MARK: - A failed end marks the record so a relaunch ends it (review T7)

    private func relaunchedCredential() async throws -> CardsRelayCredential {
        let relaunched = CardsRelaySessionCoordinators(
            store: store, clock: testClock.clock,
            transport: CardsRelayTransport(configuration: CardsRelayStubURLProtocol.makeConfiguration()),
            log: { _ in })
        return try await relaunched.coordinator(for: .testnet).credential(for: walletA)
    }

    func testSignOutWhoseEndFailsMarksTheRecordSoARelaunchEndsIt() async throws {
        try await holdSession()
        await store.inner.setFailing(.end, true)

        await assertThrows(.sessionStoreFailed) { try await coordinator.signOut(walletA) }

        await store.inner.setFailing(.end, false)
        await assertThrows(.renewalAbandoned) { try await self.relaunchedCredential() }
        XCTAssertTrue(CardsRelayStubURLProtocol.requests.isEmpty, "the signed-out session was used after a relaunch")
        XCTAssertEqual(recorder.lines.filter { $0.contains("ending the session's record failed, it is marked") }.count,
                       1, "\(recorder.lines)")
    }

    /// `endSession` with an unmarked record (a refusal after the call's renewal): only the fallback marks it.
    func testSignInAgainAfterTheCallsRenewalWhoseEndFailsMarksTheRecordSoARelaunchEndsIt() async throws {
        try await holdSession()
        await store.inner.setFailing(.end, true)

        await assertThrows(.authInvalid) {
            try await self.coordinator.sessionRefusedAfterRepeat(generation: 1, for: self.walletA)
        }

        let stored = try await store.inner.load(key(walletA))
        XCTAssertEqual(stored, CardsRelayStoredSession(pair: pair(1), renewalStarted: true),
                       "the ended session's record is unmarked, so a relaunch would restore it")
        await store.inner.setFailing(.end, false)
        await assertThrows(.renewalAbandoned) { try await self.relaunchedCredential() }
        XCTAssertTrue(sentRefreshTokens.isEmpty)
    }

    func testSignOutWhoseEndAndMarkFailLogsBoth() async throws {
        try await holdSession()
        await store.inner.setFailing(.end, true)
        await store.inner.setFailing(.markRenewalStarted, true)

        await assertThrows(.sessionStoreFailed) { try await coordinator.signOut(walletA) }

        let both = "ending the session's record failed, and marking it failed too"
        XCTAssertEqual(recorder.lines.filter { $0.contains(both) }.count, 1, "\(recorder.lines)")
    }

    /// A sign-in while the sign-out's end is suspended owns the record: the failed end's fallback mark must not land on
    /// the new sign-in's record (review T7).
    func testFailedEndOfASignOutDoesNotMarkTheRecordOfASignInDuringTheEnd() async throws {
        try await holdSession()
        await store.holdEndBeforeApplying()
        await store.inner.setFailing(.end, true)
        let signingOut = Task { try await self.coordinator.signOut(self.walletA) }
        await waitUntil("the sign-out's end to reach the store") { await self.store.endEntries >= 1 }
        let adopting = Task { await self.coordinator.adopt(self.pair(2), for: self.walletA) }
        await waitUntil("the sign-in's save to queue behind the end") {
            await self.coordinator.queuedWrites(for: self.walletA) >= 1
        }

        await store.releasePreHeldWrites()
        let signOutResult = await signingOut.result
        let signedIn = await adopting.value

        if case .success = signOutResult { XCTFail("the failed end was reported as a sign-out") }
        let stored = try await store.inner.load(key(walletA))
        XCTAssertEqual(stored, CardsRelayStoredSession(pair: pair(2), renewalStarted: false),
                       "the sign-out's fallback mark landed on the new sign-in's record")
        let held = try await coordinator.credential(for: walletA)
        XCTAssertEqual(held, signedIn)
    }

    /// A sign-in after the failed sign-out owns the record: it is saved unmarked and restored by a relaunch.
    func testSignInAfterASignOutWhoseEndFailedIsRestoredByARelaunch() async throws {
        try await holdSession()
        await store.inner.setFailing(.end, true)
        await assertThrows(.sessionStoreFailed) { try await coordinator.signOut(walletA) }

        _ = try await coordinator.adopt(pair(2), for: walletA, signOutsBefore: 1)

        let stored = try await store.inner.load(key(walletA))
        XCTAssertEqual(stored, CardsRelayStoredSession(pair: pair(2), renewalStarted: false))
        let restored = try await relaunchedCredential()
        XCTAssertEqual(restored.accessToken, "test-access-2")
    }

    // MARK: - A refusal that is not about the session (AC-07c)

    /// Two calls wait on one renewal that is answered with `status`/`body`; checks the state afterwards and
    /// that the next refusal renews again with the same refresh token. Returns what the waiting calls got.
    private func refuseRenewalWhileTwoCallsWait(status: Int, body: String) async throws -> [CardsRelayError?] {
        try await holdSession()
        CardsRelayStubURLProtocol.stub(path: renewalPath, status: status, body: body)

        let (first, second) = await holdRenewalSendWithTwoCallsInside()
        XCTAssertEqual(sentRefreshTokens, ["test-refresh-1"], "a second call sent its own renewal")
        CardsRelayStubURLProtocol.release(path: renewalPath)

        let results = [await first.result, await second.result].map { result -> CardsRelayError? in
            if case let .failure(error) = result { return error as? CardsRelayError }
            return nil
        }

        let events = await store.events
        XCTAssertTrue(events.contains(.clear))
        XCTAssertFalse(events.contains(.end))
        XCTAssertEqual(sentRefreshTokens, ["test-refresh-1"])
        let stored = try await store.inner.load(key(walletA))
        XCTAssertEqual(stored, CardsRelayStoredSession(pair: pair(1), renewalStarted: false))
        let held = try await coordinator.credential(for: walletA)
        XCTAssertEqual(held, CardsRelayCredential(accessToken: "test-access-1", generation: 1))

        CardsRelayStubURLProtocol.stub(path: renewalPath, answer: renewedAnswer)
        let renewed = try await coordinator.sessionRefused(generation: 1, for: walletA)
        XCTAssertEqual(renewed, CardsRelayCredential(accessToken: "test-access-2", generation: 2))
        XCTAssertEqual(sentRefreshTokens, ["test-refresh-1", "test-refresh-1"])
        return results
    }

    func testRenewalAnsweredRateLimitedKeepsTheSessionAndTellsEveryWaitingCall() async throws {
        let errors = try await refuseRenewalWhileTwoCallsWait(
            status: 429, body: CardsRelayGuideFixtures.errorRateLimited)

        XCTAssertEqual(errors, [.rateLimited(retryAfter: 30), .rateLimited(retryAfter: 30)])
    }

    func testRenewalAnsweredValidationErrorKeepsTheSessionAndTellsEveryWaitingCall() async throws {
        let errors = try await refuseRenewalWhileTwoCallsWait(
            status: 400, body: CardsRelayGuideFixtures.errorValidation)

        XCTAssertEqual(errors.count, 2)
        for error in errors {
            guard case .invalidInput = error else {
                XCTFail("expected invalidInput, got \(String(describing: error))")
                continue
            }
        }
    }

    // MARK: - Every answer that may have spent the credential counts as a presentation (AC-07, AC-07b, AC-07c)

    private func answer(_ status: Int, _ body: String = "") -> CardsRelayStubURLProtocol.Answer {
        .response(status: status, body: Data(body.utf8))
    }

    /// The first send is answered with `first`; the retry carries the same token and fails temporarily:
    /// the session ends, the token is sent twice and never a third time.
    private func assertUnknownOutcomeIsRetriedOnceThenAbandoned(
        _ first: CardsRelayStubURLProtocol.Answer, line: UInt = #line
    ) async throws {
        try await holdSession()
        CardsRelayStubURLProtocol.stub(path: renewalPath, answers: [first, temporaryAnswer])

        await assertThrows(.renewalAbandoned, line: line) {
            try await coordinator.sessionRefused(generation: 1, for: walletA)
        }

        XCTAssertEqual(sentRefreshTokens, ["test-refresh-1", "test-refresh-1"], line: line)
        let stored = try await store.inner.load(key(walletA))
        XCTAssertNil(stored, line: line)
        try await assertSessionEndedAndNeverSentAgain(sends: 2, line: line)
    }

    func testRequestInProgressOnTheFirstSendIsRetriedOnceThenTheSessionEnds() async throws {
        try await assertUnknownOutcomeIsRetriedOnceThenAbandoned(
            answer(409, CardsRelayGuideFixtures.errorRequestInProgress))
    }

    func testRequestInProgressTwiceEndsTheSessionWithoutAThirdSend() async throws {
        try await holdSession()
        let inProgress = answer(409, CardsRelayGuideFixtures.errorRequestInProgress)
        CardsRelayStubURLProtocol.stub(path: renewalPath, answers: [inProgress, inProgress])

        await assertThrows(.renewalAbandoned) { try await coordinator.sessionRefused(generation: 1, for: walletA) }

        XCTAssertEqual(sentRefreshTokens, ["test-refresh-1", "test-refresh-1"])
        try await assertSessionEndedAndNeverSentAgain(sends: 2)
    }

    func testRequestInProgressThenReadableSuccessRenews() async throws {
        try await holdSession()
        CardsRelayStubURLProtocol.stub(
            path: renewalPath,
            answers: [answer(409, CardsRelayGuideFixtures.errorRequestInProgress), renewedAnswer])

        let renewed = try await coordinator.sessionRefused(generation: 1, for: walletA)

        XCTAssertEqual(renewed, CardsRelayCredential(accessToken: "test-access-2", generation: 2))
        XCTAssertEqual(sentRefreshTokens, ["test-refresh-1", "test-refresh-1"])
    }

    func testUnreadableSuccessBodyIsAnUnknownOutcome() async throws {
        try await assertUnknownOutcomeIsRetriedOnceThenAbandoned(answer(200, "{}"))
    }

    func testSuccessWithoutBodyIsAnUnknownOutcome() async throws {
        try await assertUnknownOutcomeIsRetriedOnceThenAbandoned(answer(204))
    }

    func testReadablePairWithStatus201IsASuccess() async throws {
        try await holdSession()
        let body = "{\"accessToken\":\"test-access-2\",\"refreshToken\":\"test-refresh-2\"}"
        CardsRelayStubURLProtocol.stub(path: renewalPath, status: 201, body: body)

        let renewed = try await coordinator.sessionRefused(generation: 1, for: walletA)

        XCTAssertEqual(renewed, CardsRelayCredential(accessToken: "test-access-2", generation: 2))
        XCTAssertEqual(sentRefreshTokens, ["test-refresh-1"])
        let stored = try await store.inner.load(key(walletA))
        XCTAssertEqual(stored, CardsRelayStoredSession(pair: pair(2), renewalStarted: false))
    }

    func testEndpointNotFoundIsAnUnknownOutcome() async throws {
        try await assertUnknownOutcomeIsRetriedOnceThenAbandoned(answer(404, CardsRelayGuideFixtures.errorNotFound))
    }

    func testClientErrorWithoutBodyIsAnUnknownOutcome() async throws {
        try await assertUnknownOutcomeIsRetriedOnceThenAbandoned(answer(400))
    }

    func testClientUnknownIsAnUnknownOutcome() async throws {
        try await assertUnknownOutcomeIsRetriedOnceThenAbandoned(
            answer(403, CardsRelayGuideFixtures.errorClientUnknown))
    }

    func testRateLimitedAfterATemporaryFailureKeepsTheMarkAndTheNextRenewalAfterSixtySecondsSendsNothing()
        async throws {
        try await holdSession()
        CardsRelayStubURLProtocol.stub(
            path: renewalPath,
            answers: [temporaryAnswer, answer(429, CardsRelayGuideFixtures.errorRateLimited)])

        await assertThrows(.rateLimited(retryAfter: 30)) {
            try await coordinator.sessionRefused(generation: 1, for: walletA)
        }

        XCTAssertEqual(sentRefreshTokens, ["test-refresh-1", "test-refresh-1"])
        var events = await store.events
        XCTAssertFalse(events.contains(.clear))
        XCTAssertFalse(events.contains(.end))
        var stored = try await store.inner.load(key(walletA))
        XCTAssertEqual(stored?.renewalStarted, true)

        // A relaunch finds the mark and ends the session without sending.
        let relaunched = CardsRelaySessionCoordinators(
            store: store, clock: testClock.clock,
            transport: CardsRelayTransport(configuration: CardsRelayStubURLProtocol.makeConfiguration()))
        await assertThrows(.renewalAbandoned) {
            try await relaunched.coordinator(for: .testnet).credential(for: walletA)
        }
        XCTAssertEqual(sentRefreshTokens.count, 2)
    }

    func testRefusedCallSixtySecondsAfterAnUnknownPresentationSendsNothingAndEndsTheSession() async throws {
        try await holdSession()
        CardsRelayStubURLProtocol.stub(
            path: renewalPath,
            answers: [temporaryAnswer, answer(429, CardsRelayGuideFixtures.errorRateLimited)])
        await assertThrows(.rateLimited(retryAfter: 30)) {
            try await coordinator.sessionRefused(generation: 1, for: walletA)
        }
        testClock.now = testClock.now.addingTimeInterval(61)

        await assertThrows(.renewalAbandoned) { try await coordinator.sessionRefused(generation: 1, for: walletA) }

        XCTAssertEqual(sentRefreshTokens, ["test-refresh-1", "test-refresh-1"])
        let events = await store.events
        XCTAssertTrue(events.contains(.end))
        let stored = try await store.inner.load(key(walletA))
        XCTAssertNil(stored)
    }

    /// 503 (a presentation with an unknown outcome), then 429 on the retry (not a presentation); the call gets
    /// `.rateLimited`, the mark stays, 30 s pass.
    private func holdSessionAfterRateLimitedRetry() async throws {
        try await holdSession()
        CardsRelayStubURLProtocol.stub(
            path: renewalPath,
            answers: [temporaryAnswer, answer(429, CardsRelayGuideFixtures.errorRateLimited)])
        await assertThrows(.rateLimited(retryAfter: 30)) {
            try await coordinator.sessionRefused(generation: 1, for: walletA)
        }
        testClock.now = testClock.now.addingTimeInterval(30)
    }

    func testOnePresentationIsLeftWithinSixtySecondsAfterRateLimitedAndSucceedsWithTheSameToken() async throws {
        try await holdSessionAfterRateLimitedRetry()
        CardsRelayStubURLProtocol.stub(path: renewalPath, answer: renewedAnswer)

        let renewed = try await coordinator.sessionRefused(generation: 1, for: walletA)

        XCTAssertEqual(renewed, CardsRelayCredential(accessToken: "test-access-2", generation: 2))
        XCTAssertEqual(sentRefreshTokens, ["test-refresh-1", "test-refresh-1", "test-refresh-1"])
        let stored = try await store.inner.load(key(walletA))
        XCTAssertEqual(stored, CardsRelayStoredSession(pair: pair(2), renewalStarted: false))
    }

    func testRefusedCallExactlySixtySecondsAfterTheFirstPresentationSendsOneMorePresentation() async throws {
        try await holdSessionAfterRateLimitedRetry()
        testClock.now = testClock.now.addingTimeInterval(30)
        CardsRelayStubURLProtocol.stub(path: renewalPath, answer: renewedAnswer)

        let renewed = try await coordinator.sessionRefused(generation: 1, for: walletA)

        XCTAssertEqual(renewed, CardsRelayCredential(accessToken: "test-access-2", generation: 2))
        XCTAssertEqual(sentRefreshTokens, ["test-refresh-1", "test-refresh-1", "test-refresh-1"])
    }

    func testRefusedCallSixtyPointZeroZeroOneSecondsAfterTheFirstPresentationSendsNothing() async throws {
        try await holdSessionAfterRateLimitedRetry()
        testClock.now = testClock.now.addingTimeInterval(30.001)

        await assertThrows(.renewalAbandoned) { try await coordinator.sessionRefused(generation: 1, for: walletA) }

        XCTAssertEqual(sentRefreshTokens, ["test-refresh-1", "test-refresh-1"])
        let events = await store.events
        XCTAssertTrue(events.contains(.end))
        let stored = try await store.inner.load(key(walletA))
        XCTAssertNil(stored)
    }

    func testLastPresentationAnsweredTemporarilyEndsTheSessionWithoutAnotherSend() async throws {
        try await holdSessionAfterRateLimitedRetry()
        CardsRelayStubURLProtocol.stub(path: renewalPath, answer: temporaryAnswer)

        await assertThrows(.renewalAbandoned) { try await coordinator.sessionRefused(generation: 1, for: walletA) }

        XCTAssertEqual(sentRefreshTokens, ["test-refresh-1", "test-refresh-1", "test-refresh-1"])
        let stored = try await store.inner.load(key(walletA))
        XCTAssertNil(stored)
        try await assertSessionEndedAndNeverSentAgain(sends: 3)
    }

    func testRateLimitedOnTheFirstSendClearsTheMarkAndTheNextRenewalKeepsTwoPresentations() async throws {
        try await holdSession()
        CardsRelayStubURLProtocol.stub(path: renewalPath, status: 429, body: CardsRelayGuideFixtures.errorRateLimited)

        await assertThrows(.rateLimited(retryAfter: 30)) {
            try await coordinator.sessionRefused(generation: 1, for: walletA)
        }

        let events = await store.events
        XCTAssertTrue(events.contains(.clear))
        let stored = try await store.inner.load(key(walletA))
        XCTAssertEqual(stored, CardsRelayStoredSession(pair: pair(1), renewalStarted: false))

        CardsRelayStubURLProtocol.stub(path: renewalPath, answers: [temporaryAnswer, renewedAnswer])
        let renewed = try await coordinator.sessionRefused(generation: 1, for: walletA)
        XCTAssertEqual(renewed, CardsRelayCredential(accessToken: "test-access-2", generation: 2))
    }

    // MARK: - Session store failures (AC-11b)

    func testFailedMarkSendsNothingAndKeepsTheSession() async throws {
        try await holdSession()
        await store.inner.setFailing(.markRenewalStarted, true)

        await assertThrows(.sessionStoreFailed) { try await coordinator.sessionRefused(generation: 1, for: walletA) }

        XCTAssertTrue(CardsRelayStubURLProtocol.requests.isEmpty)
        let held = try await coordinator.credential(for: walletA)
        XCTAssertEqual(held, CardsRelayCredential(accessToken: "test-access-1", generation: 1))
        let stored = try await store.inner.load(key(walletA))
        XCTAssertEqual(stored, CardsRelayStoredSession(pair: pair(1), renewalStarted: false))
    }

    func testFailedClearAfterARateLimitedRenewalKeepsTheSessionAndDoesNotReadTheMarkAgain() async throws {
        try await holdSession()
        await store.inner.setFailing(.clearRenewalMark, true)
        CardsRelayStubURLProtocol.stub(path: renewalPath, status: 429, body: CardsRelayGuideFixtures.errorRateLimited)

        await assertThrows(.rateLimited(retryAfter: 30)) {
            try await coordinator.sessionRefused(generation: 1, for: walletA)
        }

        let stored = try await store.inner.load(key(walletA))
        XCTAssertEqual(stored?.renewalStarted, true)
        let held = try await coordinator.credential(for: walletA)
        XCTAssertEqual(held, CardsRelayCredential(accessToken: "test-access-1", generation: 1))
        let events = await store.events
        XCTAssertFalse(events.contains(.end))

        CardsRelayStubURLProtocol.stub(path: renewalPath, answer: renewedAnswer)
        let renewed = try await coordinator.sessionRefused(generation: 1, for: walletA)
        XCTAssertEqual(renewed, CardsRelayCredential(accessToken: "test-access-2", generation: 2))
        XCTAssertEqual(sentRefreshTokens, ["test-refresh-1", "test-refresh-1"])
    }

    // MARK: - Renewals and ends tied to their own session (T14: AC-06, AC-09, AC-11b, AC-02)

    /// The one place that calls `sessionRefusedAfterRepeat`; `generation` is the caller's renewed generation.
    private func refusedAfterRepeat(generation: Int, line: UInt = #line) async {
        await assertThrows(.authInvalid, line: line) {
            try await coordinator.sessionRefusedAfterRepeat(generation: generation, for: walletA)
        }
    }

    private func waitUntil(_ what: String, file: StaticString = #filePath, line: UInt = #line,
                           _ condition: () async -> Bool) async {
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if await condition() { return }
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        XCTFail("timed out waiting for \(what)", file: file, line: line)
    }

    /// The session has ended in memory: `credential` no longer returns the held pair. The store write that follows the
    /// switch may still be waiting behind an earlier write of the wallet.
    private func waitUntilEndedInMemory() async {
        await waitUntil("the session to end in memory") {
            (try? await self.coordinator.credential(for: self.walletA)) == nil
        }
    }

    private func startHeldRenewal(_ credential: CardsRelayCredential) async -> Task<CardsRelayCredential, Error> {
        await store.holdMarks()
        let renewal = Task { try await self.coordinator.sessionRefused(credential, for: self.walletA) }
        await waitUntil("the renewal to reach the store") { await self.store.markEntries >= 1 }
        return renewal
    }

    private var saveEvents: [ProbeStore.Event] {
        get async {
            await store.events.filter { if case .save = $0 { return true } else { return false } }
        }
    }

    func testRenewalInFlightEndedByAnotherCallIsNotSavedOrHeldWhenItSucceeds() async throws {
        try await seed(walletA)
        let held = try await coordinator.credential(for: walletA)
        stubRenewal(answeringWith: 2)
        let renewal = await startHeldRenewal(held)

        let ending = Task { await self.refusedAfterRepeat(generation: held.generation) }
        await waitUntilEndedInMemory()
        await store.releaseMarks()
        await ending.value
        _ = await renewal.result

        XCTAssertTrue(sentRefreshTokens.isEmpty, "a renewal of an ended session was sent: \(sentRefreshTokens)")
        let stored = try await store.inner.load(key(walletA))
        XCTAssertNil(stored, "an ended session came back in the store")
        let saves = await saveEvents
        XCTAssertTrue(saves.isEmpty, "the renewed pair was saved after the session ended")
        await assertThrows(.noSession) { try await coordinator.credential(for: walletA) }
    }

    /// The renewal in flight started from a session the user replaced by signing in again.
    private func assertSignInAgainDuringRenewalKeepsTheNewPair(
        renewalAnswer: CardsRelayStubURLProtocol.Answer, line: UInt = #line
    ) async throws {
        try await seed(walletA)
        let old = try await coordinator.credential(for: walletA)
        CardsRelayStubURLProtocol.stub(path: renewalPath, answer: renewalAnswer)
        let renewal = await startHeldRenewal(old)

        let adopting = Task { await self.coordinator.adopt(self.pair(9), for: self.walletA) }
        await waitUntil("the new pair to be held in memory") {
            (try? await self.coordinator.credential(for: self.walletA))?.accessToken == "test-access-9"
        }
        await store.releaseMarks()
        let fresh = await adopting.value
        let renewalResult = await renewal.result

        if case .success(let credential) = renewalResult {
            XCTFail("the replaced session's renewal got a credential: \(credential)", line: line)
        }
        if case .failure(let error) = renewalResult {
            XCTAssertEqual(error as? CardsRelayError, .authInvalid, line: line)
        }
        XCTAssertTrue(sentRefreshTokens.isEmpty, "a renewal of a replaced session was sent: \(sentRefreshTokens)",
                      line: line)
        let current = try await coordinator.credential(for: walletA)
        XCTAssertEqual(current, fresh, "the new session was replaced or ended", line: line)
        let stored = try await store.inner.load(key(walletA))
        XCTAssertEqual(stored?.pair, pair(9), "the store no longer holds the new pair", line: line)
        XCTAssertEqual(stored?.renewalStarted, false,
                       "the replaced session's renewal marked the new session's record", line: line)
        let events = await store.events
        XCTAssertFalse(events.contains(.end), "the new session was ended", line: line)
    }

    func testRenewalInFlightThenSignInAgainThenRenewalSucceedsKeepsTheNewPair() async throws {
        try await assertSignInAgainDuringRenewalKeepsTheNewPair(renewalAnswer: renewedAnswer)
    }

    func testRenewalInFlightThenSignInAgainThenRenewalRefusedKeepsTheNewPair() async throws {
        try await assertSignInAgainDuringRenewalKeepsTheNewPair(
            renewalAnswer: answer(401, CardsRelayGuideFixtures.errorAuthInvalid))
    }

    func testEndingTheSessionWhileTheStoreLoadIsSuspendedDoesNotHoldTheLoadedPair() async throws {
        try await seed(walletA)
        await store.holdLoads()
        let loading = Task { try await self.coordinator.credential(for: self.walletA) }
        await waitUntil("the load to start") { await self.store.loadEntries >= 1 }

        await refusedAfterRepeat(generation: 1)
        await store.releaseLoads()

        switch await loading.result {
        case .success(let credential):
            XCTFail("the call returned \(credential) for a session that ended while it loaded")
        case .failure(let error):
            XCTAssertEqual(error as? CardsRelayError, .noSession)
        }
        await assertThrows(.noSession) { try await coordinator.credential(for: walletA) }
        let stored = try await store.inner.load(key(walletA))
        XCTAssertNil(stored)
    }

    /// A first session that ended, then the user signs in again; returns the old and the new credential.
    private func endedThenSignedInAgain() async -> (old: CardsRelayCredential, fresh: CardsRelayCredential) {
        let old = await coordinator.adopt(pair(1), for: walletA)
        await refusedAfterRepeat(generation: old.generation)
        let fresh = await coordinator.adopt(pair(2), for: walletA)
        return (old, fresh)
    }

    /// T35 (AC-25, AC-06): a call stays on the sign-in it first sent; after a re-sign-in it gets «sign in again»
    /// instead of the new sign-in's credential, and the new session is not renewed, ended or rewritten.
    func testRefusalFromTheOldSignInAfterSignInAgainIsAuthInvalidWithoutRenewingAndLeavesTheNewPair() async throws {
        let (old, fresh) = await endedThenSignedInAgain()
        stubRenewal(answeringWith: 3)
        let savesBefore = await saveEvents.count

        await assertThrows(.authInvalid) { try await coordinator.sessionRefused(old, for: walletA) }

        XCTAssertTrue(sentRefreshTokens.isEmpty, "the new session was renewed for a stale call: \(sentRefreshTokens)")
        let current = try await coordinator.credential(for: walletA)
        XCTAssertEqual(current, fresh, "the new session was replaced or ended")
        let stored = try await store.inner.load(key(walletA))
        XCTAssertEqual(stored, CardsRelayStoredSession(pair: pair(2), renewalStarted: false))
        let savesAfter = await saveEvents.count
        XCTAssertEqual(savesAfter, savesBefore, "the new session's record was rewritten")
    }

    func testRefusalFromTheOldSignInAfterSignInAgainOverAHeldSessionIsAuthInvalidAndTheNewPairStays() async throws {
        let old = await coordinator.adopt(pair(1), for: walletA)
        let fresh = await coordinator.adopt(pair(2), for: walletA)
        stubRenewal(answeringWith: 3)

        await assertThrows(.authInvalid) { try await coordinator.sessionRefused(old, for: walletA) }

        XCTAssertTrue(sentRefreshTokens.isEmpty, "the new session was renewed for a stale call: \(sentRefreshTokens)")
        let current = try await coordinator.credential(for: walletA)
        XCTAssertEqual(current, fresh)
        let events = await store.events
        XCTAssertFalse(events.contains(.end), "the new session was ended")
    }

    /// A renewal of the same sign-in is followed: the call gets the renewed credential without renewing again.
    func testRefusalFromTheSameSignInAfterAnotherCallRenewedIsAnsweredWithTheRenewedCredential() async throws {
        let first = await coordinator.adopt(pair(1), for: walletA)
        stubRenewal(answeringWith: 2)
        let renewed = try await coordinator.sessionRefused(first, for: walletA)

        let late = try await coordinator.sessionRefused(first, for: walletA)

        XCTAssertEqual(late, renewed)
        XCTAssertEqual(sentRefreshTokens, ["test-refresh-1"], "the same sign-in was renewed twice")
    }

    /// T35: the renewal of sign-in 1 is overtaken by a re-sign-in; the starter and a joined caller both get
    /// «sign in again», and the new pair is neither renewed nor ended.
    func testRenewalOvertakenBySignInAgainTellsTheStarterAndEveryJoinedCallerAuthInvalid() async throws {
        let old = await coordinator.adopt(pair(1), for: walletA)
        stubRenewal(answeringWith: 2)
        CardsRelayStubURLProtocol.hold(path: renewalPath, requestNumber: 1)
        let starter = Task { try await self.coordinator.sessionRefused(old, for: self.walletA) }
        await waitUntil("the renewal request to reach the transport") {
            CardsRelayStubURLProtocol.requests(forPath: self.renewalPath).count == 1
        }
        let joined = Task { try await self.coordinator.sessionRefused(old, for: self.walletA) }
        await waitUntil("the second call to join the renewal") {
            await self.coordinator.waitingCallers(for: self.walletA) == 1
        }

        let fresh = await coordinator.adopt(pair(9), for: walletA)
        CardsRelayStubURLProtocol.release(path: renewalPath)
        let results = [await starter.result, await joined.result]

        for result in results {
            switch result {
            case .success(let credential):
                XCTFail("a call of the old sign-in got a credential: \(credential)")
            case .failure(let error):
                XCTAssertEqual(error as? CardsRelayError, .authInvalid)
            }
        }
        XCTAssertEqual(sentRefreshTokens, ["test-refresh-1"], "the new session was renewed")
        let current = try await coordinator.credential(for: walletA)
        XCTAssertEqual(current, fresh, "the new session was replaced or ended")
        let stored = try await store.inner.load(key(walletA))
        XCTAssertEqual(stored, CardsRelayStoredSession(pair: pair(9), renewalStarted: false))
        let events = await store.events
        XCTAssertFalse(events.contains(.end), "the new session was ended")
    }

    func testStaleRepeatRefusedAfterAnotherCallRenewedDoesNotEndTheNewerSession() async throws {
        let first = await coordinator.adopt(pair(1), for: walletA)
        stubRenewal(answeringWith: 2)
        let renewed = try await coordinator.sessionRefused(first, for: walletA)
        XCTAssertGreaterThan(renewed.generation, first.generation)

        await refusedAfterRepeat(generation: first.generation)

        let current = try await coordinator.credential(for: walletA)
        XCTAssertEqual(current, renewed, "the newer session was ended by a stale repeat")
        let stored = try await store.inner.load(key(walletA))
        XCTAssertEqual(stored?.pair, pair(2))
        let events = await store.events
        XCTAssertFalse(events.contains(.end))
    }

    func testStaleRepeatRefusedAfterSignInAgainDoesNotEndTheNewSession() async throws {
        let (old, fresh) = await endedThenSignedInAgain()
        let endsBefore = await store.events.filter { $0 == .end }.count

        await refusedAfterRepeat(generation: old.generation)

        let current = try await coordinator.credential(for: walletA)
        XCTAssertEqual(current, fresh, "the new session was ended by a stale repeat")
        let endsAfter = await store.events.filter { $0 == .end }.count
        XCTAssertEqual(endsAfter, endsBefore)
    }

    func testReSignInAfterAnEndedSessionRenewsWithTheNewRefreshToken() async throws {
        let (_, fresh) = await endedThenSignedInAgain()
        stubRenewal(answeringWith: 3)

        let renewed = try await coordinator.sessionRefused(fresh, for: walletA)

        XCTAssertEqual(renewed.accessToken, "test-access-3")
        XCTAssertEqual(sentRefreshTokens, ["test-refresh-2"])
    }

    // MARK: - A new sign-in takes over in memory before it is saved (T19: AC-02, AC-07b, AC-09, AC-11b, AC-25)

    private var endEvents: [ProbeStore.Event] {
        get async { await store.events.filter { $0 == .end } }
    }

    /// The renewal's request is recorded and held at the transport.
    private func startRenewalHeldAtTransport(
        _ credential: CardsRelayCredential
    ) async -> Task<CardsRelayCredential, Error> {
        CardsRelayStubURLProtocol.hold(path: renewalPath, requestNumber: 1)
        let renewal = Task { try await self.coordinator.sessionRefused(credential, for: self.walletA) }
        await waitUntil("the renewal request to reach the transport") {
            CardsRelayStubURLProtocol.requests(forPath: self.renewalPath).count == 1
        }
        return renewal
    }

    /// Signs in with `pair(9)`; returns once adopt's save was applied (the new pair is stored) and is held there.
    private func startAdoptWithHeldSave() async -> Task<CardsRelayCredential, Never> {
        await store.holdSave(entry: 1)
        let adopting = Task { await self.coordinator.adopt(self.pair(9), for: self.walletA) }
        await waitUntil("adopt's save to be applied and held") { await !self.saveEvents.isEmpty }
        return adopting
    }

    /// After the held save was released: the store holds only the new pair, nothing of the replaced session wrote.
    private func assertOnlyTheNewSessionWasWritten(_ fresh: CardsRelayCredential, line: UInt = #line) async throws {
        XCTAssertEqual(fresh.accessToken, "test-access-9", line: line)
        let stored = try await store.inner.load(key(walletA))
        XCTAssertEqual(stored, CardsRelayStoredSession(pair: pair(9), renewalStarted: false),
                       "the store does not hold the new session as the only record", line: line)
        let saves = await saveEvents
        XCTAssertEqual(saves.count, 1, "a replaced session saved: \(saves)", line: line)
        let ends = await endEvents
        XCTAssertTrue(ends.isEmpty, "a replaced session ended the store record", line: line)
        let current = try await coordinator.credential(for: walletA)
        XCTAssertEqual(current, fresh, "the new session is not the one held", line: line)
    }

    /// Awaits `task` while the adopt's save is held. A stale operation that wrongly queued a write behind the held
    /// save never finishes: after a bounded wait the failure is recorded and the save released, so the test ends.
    private func resultWhileSaveHeld<Value>(_ task: Task<Value, Error>, _ what: String,
                                            line: UInt = #line) async -> Result<Value, Error> {
        let finished = FinishFlag()
        Task { _ = await task.result; await finished.set() }
        await waitUntil(what, line: line) { await finished.value }
        if await !finished.value {
            await store.releaseSaves()
            await store.releasePreHeldWrites()
        }
        return await task.result
    }

    private func assertStaleRenewalAnsweredWhileAdoptIsSaving(
        _ renewalAnswer: CardsRelayStubURLProtocol.Answer, line: UInt = #line
    ) async throws {
        try await seed(walletA)
        let old = try await coordinator.credential(for: walletA)
        CardsRelayStubURLProtocol.stub(path: renewalPath, answer: renewalAnswer)
        let renewal = await startRenewalHeldAtTransport(old)
        let adopting = await startAdoptWithHeldSave()

        CardsRelayStubURLProtocol.release(path: renewalPath)
        let renewalResult = await resultWhileSaveHeld(renewal, "the stale renewal to finish", line: line)
        await store.releaseSaves()
        let fresh = await adopting.value

        if case .success(let credential) = renewalResult {
            XCTFail("the stale renewal got a credential: \(credential)", line: line)
        }
        if case .failure(let error) = renewalResult {
            XCTAssertEqual(error as? CardsRelayError, .authInvalid, line: line)
        }
        try await assertOnlyTheNewSessionWasWritten(fresh, line: line)
        XCTAssertEqual(sentRefreshTokens, ["test-refresh-1"], line: line)
    }

    func testRenewalAnsweredWhileSignInAgainIsBeingSavedIsNotAcceptedAndSavesNothing() async throws {
        try await assertStaleRenewalAnsweredWhileAdoptIsSaving(renewedAnswer)
    }

    func testRenewalRefusedWhileSignInAgainIsBeingSavedDoesNotEndTheNewSession() async throws {
        try await assertStaleRenewalAnsweredWhileAdoptIsSaving(
            answer(401, CardsRelayGuideFixtures.errorAuthInvalid))
    }

    func testRepeatRefusedOfTheOldGenerationWhileSignInAgainIsBeingSavedEndsNothing() async throws {
        try await seed(walletA)
        let old = try await coordinator.credential(for: walletA)
        let adopting = await startAdoptWithHeldSave()

        let generation = old.generation
        let repeated = Task {
            try await self.coordinator.sessionRefusedAfterRepeat(generation: generation, for: self.walletA)
        }
        let repeatResult = await resultWhileSaveHeld(repeated, "the stale repeat to finish")
        await store.releaseSaves()
        let fresh = await adopting.value

        if case .failure(let error) = repeatResult { XCTAssertEqual(error as? CardsRelayError, .authInvalid) }
        try await assertOnlyTheNewSessionWasWritten(fresh)
        XCTAssertTrue(CardsRelayStubURLProtocol.requests.isEmpty)
    }

    func testRefusalOfTheOldGenerationWhileSignInAgainIsBeingSavedRenewsNothing() async throws {
        try await seed(walletA)
        let old = try await coordinator.credential(for: walletA)
        stubRenewal(answeringWith: 2)
        let adopting = await startAdoptWithHeldSave()

        let refusal = Task { try await self.coordinator.sessionRefused(old, for: self.walletA) }
        let late = await resultWhileSaveHeld(refusal, "the stale refusal to finish")
        await store.releaseSaves()
        let fresh = await adopting.value

        if case .success(let credential) = late { XCTFail("a stale refusal got a credential: \(credential)") }
        if case .failure(let error) = late { XCTAssertEqual(error as? CardsRelayError, .authInvalid) }
        XCTAssertTrue(sentRefreshTokens.isEmpty, "the new session was renewed for a stale call: \(sentRefreshTokens)")
        try await assertOnlyTheNewSessionWasWritten(fresh)
    }

    func testStaleMarkReadAtLoadWhileSignInAgainIsBeingSavedDoesNotEndTheNewSession() async throws {
        try await seed(walletA)
        try await store.inner.markRenewalStarted(for: key(walletA))
        await store.holdLoads()
        let loading = Task { try await self.coordinator.credential(for: self.walletA) }
        await waitUntil("the load to start") { await self.store.loadEntries >= 1 }
        let adopting = await startAdoptWithHeldSave()

        await store.releaseLoads()
        let loaded = try? await loading.value
        await store.releaseSaves()
        let fresh = await adopting.value

        XCTAssertEqual(loaded, fresh, "the load ended a session that signed in meanwhile")
        try await assertOnlyTheNewSessionWasWritten(fresh)
    }

    // The renewal is sent and held at the transport; the session ends or is replaced while it is in flight.

    func testRenewalSentThenSessionEndedIsNotSavedWhenAnsweredSuccessfully() async throws {
        try await seed(walletA)
        let held = try await coordinator.credential(for: walletA)
        stubRenewal(answeringWith: 2)
        let renewal = await startRenewalHeldAtTransport(held)

        await refusedAfterRepeat(generation: held.generation)
        CardsRelayStubURLProtocol.release(path: renewalPath)
        let result = await renewal.result

        if case .success(let credential) = result { XCTFail("the ended session got \(credential)") }
        let saves = await saveEvents
        XCTAssertTrue(saves.isEmpty, "the renewed pair was saved after the session ended")
        let stored = try await store.inner.load(key(walletA))
        XCTAssertNil(stored, "an ended session came back in the store")
        await assertThrows(.noSession) { try await coordinator.credential(for: walletA) }
        XCTAssertEqual(sentRefreshTokens, ["test-refresh-1"])
    }

    func testRenewalSentThenSessionEndedAndAnsweredSignInAgainEndsTheRecordOnlyOnce() async throws {
        try await seed(walletA)
        let held = try await coordinator.credential(for: walletA)
        stubRenewalRefused()
        let renewal = await startRenewalHeldAtTransport(held)

        await refusedAfterRepeat(generation: held.generation)
        CardsRelayStubURLProtocol.release(path: renewalPath)
        _ = await renewal.result

        let ends = await endEvents
        XCTAssertEqual(ends.count, 1, "the ended session was ended a second time")
        let stored = try await store.inner.load(key(walletA))
        XCTAssertNil(stored)
        await assertThrows(.noSession) { try await coordinator.credential(for: walletA) }
    }

    private func assertSignInAgainWhileRenewalIsInFlightKeepsTheNewPair(
        _ renewalAnswer: CardsRelayStubURLProtocol.Answer, line: UInt = #line
    ) async throws {
        try await seed(walletA)
        let old = try await coordinator.credential(for: walletA)
        CardsRelayStubURLProtocol.stub(path: renewalPath, answer: renewalAnswer)
        let renewal = await startRenewalHeldAtTransport(old)

        let fresh = await coordinator.adopt(pair(9), for: walletA)
        CardsRelayStubURLProtocol.release(path: renewalPath)
        let renewalResult = await renewal.result

        if case .success(let credential) = renewalResult {
            XCTFail("the replaced session's renewal got a credential: \(credential)", line: line)
        }
        if case .failure(let error) = renewalResult {
            XCTAssertEqual(error as? CardsRelayError, .authInvalid, line: line)
        }
        let current = try await coordinator.credential(for: walletA)
        XCTAssertEqual(current, fresh, "the new session was replaced or ended", line: line)
        let stored = try await store.inner.load(key(walletA))
        XCTAssertEqual(stored, CardsRelayStoredSession(pair: pair(9), renewalStarted: false), line: line)
        let ends = await endEvents
        XCTAssertTrue(ends.isEmpty, "the new session was ended", line: line)
        XCTAssertEqual(sentRefreshTokens, ["test-refresh-1"], line: line)
    }

    func testRenewalSentThenSignInAgainThenAnsweredSuccessfullyKeepsTheNewPair() async throws {
        try await assertSignInAgainWhileRenewalIsInFlightKeepsTheNewPair(renewedAnswer)
    }

    func testRenewalSentThenSignInAgainThenAnsweredSignInAgainKeepsTheNewPair() async throws {
        try await assertSignInAgainWhileRenewalIsInFlightKeepsTheNewPair(
            answer(401, CardsRelayGuideFixtures.errorAuthInvalid))
    }

    func testSessionEndedWhileTheRenewedPairIsBeingSavedDoesNotHoldTheRenewedPair() async throws {
        try await seed(walletA)
        let held = try await coordinator.credential(for: walletA)
        stubRenewal(answeringWith: 2)
        await store.holdSave(entry: 1)
        let renewal = Task { try await self.coordinator.sessionRefused(held, for: self.walletA) }
        await waitUntil("the renewed pair's save to reach the store") { await self.store.saveEntries >= 1 }

        let ending = Task { await self.refusedAfterRepeat(generation: held.generation) }
        await waitUntilEndedInMemory()
        await waitUntilNewerWriteIsSentOrQueued(storeCalls: 3)
        let callsWhileSaveIsHeld = await store.calls
        await store.releaseSaves()
        await ending.value
        let result = await renewal.result

        XCTAssertEqual(callsWhileSaveIsHeld, ["save sent", "save returned"],
                       "the end was sent while the renewed save had not returned")
        let callsAfter = await store.calls
        XCTAssertEqual(callsAfter, ["save sent", "save returned", "end sent", "end returned"])

        if case .success(let credential) = result { XCTFail("the ended session got \(credential)") }
        let stored = try await store.inner.load(key(walletA))
        XCTAssertNil(stored, "an ended session came back in the store")
        await assertThrows(.noSession) { try await coordinator.credential(for: walletA) }
    }

    // MARK: - Sign-out from outside (T37: AC-28, AC-24, AC-27)

    func testSignOutOfAHeldAndStoredSessionRemovesTheRecordAndEndsTheSession() async throws {
        try await seed(walletA)
        _ = try await coordinator.credential(for: walletA)

        try await coordinator.signOut(walletA)

        let stored = try await store.inner.load(key(walletA))
        XCTAssertNil(stored, "the record is still in the store")
        await assertThrows(.noSession) { try await coordinator.credential(for: walletA) }
        XCTAssertTrue(CardsRelayStubURLProtocol.requests.isEmpty, "a sign-out sends nothing")
    }

    func testSignOutWhileARenewalIsInFlightSavesNothingAndTellsItsCallersAuthInvalid() async throws {
        try await seed(walletA)
        let held = try await coordinator.credential(for: walletA)
        stubRenewal(answeringWith: 2)
        let renewal = await startHeldRenewal(held)

        let signingOut = Task { try await self.coordinator.signOut(self.walletA) }
        await waitUntilEndedInMemory()
        await store.releaseMarks()
        try await signingOut.value
        let renewalResult = await renewal.result

        switch renewalResult {
        case .success(let credential): XCTFail("the renewal of a signed-out session got \(credential)")
        case .failure(let error): XCTAssertEqual(error as? CardsRelayError, .authInvalid)
        }
        XCTAssertTrue(sentRefreshTokens.isEmpty, "a renewal of a signed-out session was sent: \(sentRefreshTokens)")
        let saves = await saveEvents
        XCTAssertTrue(saves.isEmpty, "the renewed pair was saved after the sign-out")
        let stored = try await store.inner.load(key(walletA))
        XCTAssertNil(stored, "the record came back in the store")
        await assertThrows(.noSession) { try await coordinator.credential(for: walletA) }
    }

    func testSignOutWhileASaveOfTheWalletIsHeldEndsTheRecordAfterIt() async throws {
        try await seed(walletA)
        let held = try await coordinator.credential(for: walletA)
        stubRenewal(answeringWith: 2)
        await store.holdSave(entry: 1)
        let renewal = Task { try await self.coordinator.sessionRefused(held, for: self.walletA) }
        await waitUntil("the renewed pair's save to reach the store") { await self.store.saveEntries >= 1 }

        let signingOut = Task { try await self.coordinator.signOut(self.walletA) }
        await waitUntilEndedInMemory()
        await waitUntilNewerWriteIsSentOrQueued(storeCalls: 3)
        let callsWhileSaveIsHeld = await store.calls
        await store.releaseSaves()
        try await signingOut.value
        _ = await renewal.result

        XCTAssertEqual(callsWhileSaveIsHeld, ["save sent", "save returned"],
                       "the end was sent while the earlier save had not returned")
        let callsAfter = await store.calls
        XCTAssertEqual(callsAfter, ["save sent", "save returned", "end sent", "end returned"])
        let stored = try await store.inner.load(key(walletA))
        XCTAssertNil(stored, "the record is still in the store")
        await assertThrows(.noSession) { try await coordinator.credential(for: walletA) }
    }

    func testSignOutWithAFailingEndThrowsSessionStoreFailedAndAnotherSignOutRemovesTheRecord() async throws {
        try await seed(walletA)
        _ = try await coordinator.credential(for: walletA)
        await store.inner.setFailing(.end, true)

        await assertThrows(.sessionStoreFailed) { try await coordinator.signOut(walletA) }

        let kept = try await store.inner.load(key(walletA))
        XCTAssertEqual(kept, CardsRelayStoredSession(pair: pair(1), renewalStarted: true),
                       "a failed end leaves the record unmarked, so a relaunch would restore it")
        do {
            let credential = try await coordinator.credential(for: walletA)
            XCTFail("the session was used after the sign-out: \(credential)")
        } catch {
            let code = error as? CardsRelayError
            XCTAssertTrue(code == .noSession || code == .authInvalid, "unexpected \(error)")
        }
        XCTAssertTrue(CardsRelayStubURLProtocol.requests.isEmpty, "the signed-out session was used")

        await store.inner.setFailing(.end, false)
        try await coordinator.signOut(walletA)

        let stored = try await store.inner.load(key(walletA))
        XCTAssertNil(stored, "the repeated sign-out left the record")
        await assertThrows(.noSession) { try await coordinator.credential(for: walletA) }
    }

    func testAdoptAfterASignOutSignsInAndSavesTheNewPair() async throws {
        try await seed(walletA)
        _ = try await coordinator.credential(for: walletA)
        try await coordinator.signOut(walletA)

        let adopted = await coordinator.adopt(pair(5), for: walletA)

        XCTAssertEqual(adopted.accessToken, "test-access-5")
        let held = try await coordinator.credential(for: walletA)
        XCTAssertEqual(held, adopted)
        let stored = try await store.inner.load(key(walletA))
        XCTAssertEqual(stored?.pair, pair(5), "the new sign-in was not saved")
    }

    /// The replaced session's mark is queued before the new sign-in's save, so the save clears it. While that save
    /// has not returned the store's record is not the new pair (PR review R3): the mark is not cleared by key.
    func testMarkOfAReplacedSessionIsLeftToTheNewSessionsSaveAndNeverClearedByKey() async throws {
        try await seed(walletA)
        let old = try await coordinator.credential(for: walletA)
        stubRenewal(answeringWith: 2)
        let renewal = await startHeldRenewal(old)
        await store.inner.setFailing(.clearRenewalMark, true)
        await store.holdSaveBeforeApplying(entry: 1)

        let adopting = Task { await self.coordinator.adopt(self.pair(9), for: self.walletA) }
        await waitUntil("the new pair to be held in memory") {
            (try? await self.coordinator.credential(for: self.walletA))?.accessToken == "test-access-9"
        }
        await store.releaseMarks()
        let renewalResult = await resultWhileSaveHeld(renewal, "the replaced session's renewal to finish")
        await store.releasePreHeldWrites()
        _ = await adopting.value

        if case .success(let credential) = renewalResult { XCTFail("the replaced renewal got \(credential)") }
        XCTAssertTrue(sentRefreshTokens.isEmpty, "a renewal of a replaced session was sent: \(sentRefreshTokens)")
        let clears = await store.events.filter { $0 == .clear }
        XCTAssertTrue(clears.isEmpty, "the mark was cleared by key: \(clears)")
        let stored = try await store.inner.load(key(walletA))
        XCTAssertEqual(stored, CardsRelayStoredSession(pair: pair(9), renewalStarted: false))
        XCTAssertFalse(recorder.lines.contains { $0.contains("clearing") }, "\(recorder.lines)")
        assertNoSecrets()
    }

    // MARK: - A renewal acts only for its own generation, and the window is checked at the send (T25)

    /// S2: the sign-in runs on the coordinator after `sessionRefused` started its renewal and before the renewal
    /// task reads the pair; the renewal of the replaced session must read, check and mark nothing.
    func testRenewalOfAReplacedSessionStartedBeforeItsFirstReadMarksAndSendsNothing() async throws {
        try await seed(walletA)
        let old = try await coordinator.credential(for: walletA)
        stubRenewal(answeringWith: 2)
        let gate = RenewalGate()
        await coordinator.setBeforeRenewal { await gate.enter() }

        let refused = Task { try await self.coordinator.sessionRefused(old, for: self.walletA) }
        await waitUntil("the renewal task started") { await gate.entered }
        let fresh = await coordinator.adopt(pair(9), for: walletA)
        await gate.open()
        let renewalResult = await refused.result

        let marks = await store.events.filter { if case .mark = $0 { return true } else { return false } }
        let markEntries = await store.markEntries
        XCTAssertTrue(marks.isEmpty, "a renewal of a replaced session marked the new record: \(marks)")
        XCTAssertEqual(markEntries, 0, "a renewal of a replaced session reached the store's mark")
        XCTAssertTrue(sentRefreshTokens.isEmpty, "a renewal of a replaced session was sent: \(sentRefreshTokens)")
        if case .success(let credential) = renewalResult { XCTFail("the caller got a credential: \(credential)") }
        if case .failure(let error) = renewalResult { XCTAssertEqual(error as? CardsRelayError, .authInvalid) }
        XCTAssertEqual(fresh.accessToken, "test-access-9")
        let stored = try await store.inner.load(key(walletA))
        XCTAssertEqual(stored, CardsRelayStoredSession(pair: pair(9), renewalStarted: false))
    }

    /// S3: exactly 60 s after the first presentation the check passes, the mark then takes 0.001 s more.
    func testRenewalWhoseMarkMovesTheClockPastSixtySecondsSendsNothingAndEndsTheSession() async throws {
        try await holdSessionAfterRateLimitedRetry()
        testClock.now = testClock.now.addingTimeInterval(30)
        CardsRelayStubURLProtocol.stub(path: renewalPath, answer: renewedAnswer)
        await store.advanceClockOnMark(testClock, by: 0.001)

        await assertThrows(.renewalAbandoned) { try await coordinator.sessionRefused(generation: 1, for: walletA) }

        XCTAssertEqual(sentRefreshTokens, ["test-refresh-1", "test-refresh-1"],
                       "the refresh token was presented later than 60 s after its first presentation")
        let events = await store.events
        XCTAssertTrue(events.contains(.end))
        let stored = try await store.inner.load(key(walletA))
        XCTAssertNil(stored, "the record of the abandoned session is still stored")
    }

    /// S5(a): the mark failed and the session was replaced meanwhile.
    func testFailedMarkOfAReplacedSessionIsLoggedOnceWithoutTokens() async throws {
        try await seed(walletA)
        let old = try await coordinator.credential(for: walletA)
        stubRenewal(answeringWith: 2)
        await store.inner.setFailing(.markRenewalStarted, true)
        let renewal = await startHeldRenewal(old)

        let adopting = Task { await self.coordinator.adopt(self.pair(9), for: self.walletA) }
        await waitUntil("the new pair to be held in memory") {
            (try? await self.coordinator.credential(for: self.walletA))?.accessToken == "test-access-9"
        }
        await store.releaseMarks()
        _ = await adopting.value
        _ = await renewal.result

        XCTAssertTrue(sentRefreshTokens.isEmpty, "a renewal of a replaced session was sent: \(sentRefreshTokens)")
        assertOneStoreLine("marking")
        assertNoSecrets()
    }

    // MARK: - Log lines through the injected sink (T16: AC-02, AC-11, AC-11b, AC-26)

    private var refreshLines: [String] { recorder.lines.filter { $0.contains("call=refreshToken") } }
    private var storeLines: [String] { recorder.lines.filter { !$0.contains("call=refreshToken") } }

    private func assertNoSecrets(file: StaticString = #filePath, line: UInt = #line) {
        let hidden = ["test-access-", "test-refresh-", CardsRelayGuideFixtures.errorMessageText]
        for text in recorder.lines {
            for value in hidden {
                XCTAssertFalse(text.contains(value), "a line carries \(value): \(text)", file: file, line: line)
            }
        }
    }

    private func assertOneStoreLine(_ keyword: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(storeLines.count, 1, "one store-failure line: \(recorder.lines)", file: file, line: line)
        let text = storeLines.first ?? ""
        XCTAssertTrue(text.contains(keyword) && text.contains("failed"), text, file: file, line: line)
    }

    func testFailedSaveOnAdoptIsLoggedThroughTheSink() async {
        await store.inner.setFailing(.save, true)

        _ = await coordinator.adopt(pair(1), for: walletA)

        assertOneStoreLine("saving")
        assertNoSecrets()
    }

    func testFailedSaveOfARenewedPairIsLoggedThroughTheSink() async throws {
        try await holdSession()
        stubRenewal(answeringWith: 2)
        await store.inner.setFailing(.save, true)

        _ = try await coordinator.sessionRefused(generation: 1, for: walletA)

        assertOneStoreLine("saving")
        XCTAssertEqual(refreshLines.count, 1, "one refreshToken line: \(recorder.lines)")
        assertNoSecrets()
    }

    func testFailedClearIsLoggedThroughTheSinkWithTheRefusalCodeAndMessageLength() async throws {
        try await holdSession()
        await store.inner.setFailing(.clearRenewalMark, true)
        CardsRelayStubURLProtocol.stub(path: renewalPath, status: 429, body: CardsRelayGuideFixtures.errorRateLimited)

        await assertThrows(.rateLimited(retryAfter: 30)) {
            try await coordinator.sessionRefused(generation: 1, for: walletA)
        }

        assertOneStoreLine("clearing")
        XCTAssertEqual(refreshLines.count, 1, "one refreshToken line: \(recorder.lines)")
        let refreshLine = refreshLines.first ?? ""
        XCTAssertTrue(refreshLine.contains("code=RATE_LIMITED"), refreshLine)
        let expectedLength = "messageLength=\(CardsRelayGuideFixtures.errorMessageText.count)"
        XCTAssertTrue(refreshLine.contains(expectedLength), refreshLine)
        assertNoSecrets()
    }

    func testFailedEndIsLoggedThroughTheSink() async {
        _ = await coordinator.adopt(pair(1), for: walletA)
        await store.inner.setFailing(.end, true)

        await assertThrows(.authInvalid) {
            try await coordinator.sessionRefusedAfterRepeat(generation: 1, for: walletA)
        }

        XCTAssertEqual(storeLines, ["ending the session failed, it is not used again in this run",
                                    "ending the session's record failed, it is marked so a relaunch ends it"])
        assertNoSecrets()
    }

    func testFailedMarkIsLoggedThroughTheSinkAsOneRefreshTokenLine() async throws {
        try await holdSession()
        await store.inner.setFailing(.markRenewalStarted, true)

        await assertThrows(.sessionStoreFailed) { try await coordinator.sessionRefused(generation: 1, for: walletA) }

        XCTAssertEqual(refreshLines.count, 1, "one refreshToken line: \(recorder.lines)")
        XCTAssertTrue(refreshLines.first?.contains("outcome=sessionStoreFailed") ?? false, "\(refreshLines)")
        XCTAssertTrue(storeLines.contains { $0.contains("marking") }, "\(recorder.lines)")
        assertNoSecrets()
    }

    func testStaleMarkAtLoadWritesOneRefreshTokenLineThroughTheSink() async throws {
        try await seed(walletA)
        try await store.inner.markRenewalStarted(for: key(walletA))

        await assertThrows(.renewalAbandoned) { try await coordinator.credential(for: walletA) }

        XCTAssertEqual(refreshLines.count, 1, "one refreshToken line: \(recorder.lines)")
        XCTAssertTrue(refreshLines.first?.contains("outcome=renewalAbandoned") ?? false, "\(refreshLines)")
        XCTAssertTrue(storeLines.isEmpty, "\(storeLines)")
        assertNoSecrets()
    }

    func testStaleMarkWithAFailingEndLogsTheFailedEndAndTheRefreshTokenLine() async throws {
        try await seed(walletA)
        try await store.inner.markRenewalStarted(for: key(walletA))
        await store.inner.setFailing(.end, true)

        await assertThrows(.renewalAbandoned) { try await coordinator.credential(for: walletA) }

        assertOneStoreLine("ending")
        XCTAssertEqual(refreshLines.count, 1, "one refreshToken line: \(recorder.lines)")
        assertNoSecrets()
    }

    func testAbandonedRenewalWritesOneRefreshTokenLineWithCodeAndMessageLength() async throws {
        try await holdSession()
        CardsRelayStubURLProtocol.stub(path: renewalPath, answers: [temporaryAnswer, temporaryAnswer])

        await assertThrows(.renewalAbandoned) { try await coordinator.sessionRefused(generation: 1, for: walletA) }

        XCTAssertEqual(refreshLines.count, 1, "one refreshToken line: \(recorder.lines)")
        let text = refreshLines.first ?? ""
        XCTAssertTrue(text.contains("code=SERVICE_UNAVAILABLE"), text)
        XCTAssertTrue(text.contains("messageLength=\(CardsRelayGuideFixtures.errorMessageText.count)"), text)
        assertNoSecrets()
    }

    func testSuccessfulRenewalWritesOneRefreshTokenLine() async throws {
        try await holdSession()
        stubRenewal(answeringWith: 2)

        _ = try await coordinator.sessionRefused(generation: 1, for: walletA)

        XCTAssertEqual(refreshLines.count, 1, "one refreshToken line: \(recorder.lines)")
        let text = refreshLines.first ?? ""
        XCTAssertTrue(text.contains("network=testnet"), text)
        XCTAssertTrue(text.contains("outcome=success"), text)
        XCTAssertTrue(storeLines.isEmpty, "\(storeLines)")
        assertNoSecrets()
    }

    func testRenewalRetriedAfterAnUnknownOutcomeThenSucceedingWritesOneRefreshTokenLine() async throws {
        try await holdSession()
        CardsRelayStubURLProtocol.stub(path: renewalPath, answers: [temporaryAnswer, renewedAnswer])

        _ = try await coordinator.sessionRefused(generation: 1, for: walletA)

        XCTAssertEqual(refreshLines.count, 1, "one refreshToken line: \(recorder.lines)")
        XCTAssertTrue(refreshLines.first?.contains("outcome=success") ?? false, "\(refreshLines)")
        assertNoSecrets()
    }

    func testRenewalSentThenSupersededBySignInAgainWritesOneRefreshTokenLine() async throws {
        try await holdSession()
        let old = try await coordinator.credential(for: walletA)
        CardsRelayStubURLProtocol.stub(path: renewalPath, answer: renewedAnswer)
        CardsRelayStubURLProtocol.hold(path: renewalPath, requestNumber: 1)
        let renewal = Task { try await self.coordinator.sessionRefused(old, for: self.walletA) }
        await waitUntil("the renewal to be sent") {
            CardsRelayStubURLProtocol.requests(forPath: self.renewalPath).count >= 1
        }

        _ = await coordinator.adopt(pair(9), for: walletA)
        CardsRelayStubURLProtocol.release(path: renewalPath)
        _ = await renewal.result

        XCTAssertEqual(refreshLines.count, 1, "a renewal that was sent writes one refreshToken line: \(recorder.lines)")
        XCTAssertTrue((refreshLines.first ?? "").contains("outcome=success"), recorder.lines.joined(separator: "\n"))
        assertNoSecrets()
    }

    func testRenewalAnsweredSignInAgainWritesOneRefreshTokenLineWithItsCode() async throws {
        try await holdSession()
        stubRenewalRefused()

        await assertThrows(.authInvalid) { try await coordinator.sessionRefused(generation: 1, for: walletA) }

        XCTAssertEqual(refreshLines.count, 1, "one refreshToken line: \(recorder.lines)")
        let text = refreshLines.first ?? ""
        XCTAssertTrue(text.contains("kind=signInAgain"), text)
        XCTAssertTrue(text.contains("code=AUTH_INVALID"), text)
        XCTAssertTrue(text.contains("messageLength=\(CardsRelayGuideFixtures.errorMessageText.count)"), text)
        assertNoSecrets()
    }

    func testRenewalRefusedRateLimitedLineCarriesCodeAndMessageLength() async throws {
        try await holdSession()
        CardsRelayStubURLProtocol.stub(path: renewalPath, status: 429, body: CardsRelayGuideFixtures.errorRateLimited)

        await assertThrows(.rateLimited(retryAfter: 30)) {
            try await coordinator.sessionRefused(generation: 1, for: walletA)
        }

        XCTAssertEqual(refreshLines.count, 1, "one refreshToken line: \(recorder.lines)")
        let text = refreshLines.first ?? ""
        XCTAssertTrue(text.contains("code=RATE_LIMITED"), text)
        XCTAssertTrue(text.contains("messageLength=\(CardsRelayGuideFixtures.errorMessageText.count)"), text)
        assertNoSecrets()
    }

    func testNoRenewalLineWhenNothingWasSent() async throws {
        await assertThrows(.noSession) { try await coordinator.sessionRefused(generation: 1, for: walletA) }
        XCTAssertTrue(refreshLines.isEmpty, "\(refreshLines)")
    }

    // MARK: - One wallet's store writes are sent one at a time (T24: AC-02, AC-09, AC-11b, AC-25)

    /// Returns once the newer write of the wallet either reached the store (the store has `sends` calls) or is
    /// queued behind the held one; the caller then asserts it has not reached the store.
    private func waitUntilNewerWriteIsSentOrQueued(storeCalls sends: Int) async {
        await waitUntil("the newer write to reach the store or queue behind the held one") {
            let sent = await self.store.calls.count >= sends
            let queued = await self.coordinator.queuedWrites(for: self.walletA) >= 1
            return sent || queued
        }
    }

    func testSignInAgainIsSavedOnlyAfterAStaleRenewedSaveReturnedSoTheNewPairStays() async throws {
        try await seed(walletA)
        let old = try await coordinator.credential(for: walletA)
        stubRenewal(answeringWith: 2)
        await store.holdSaveBeforeApplying(entry: 1)
        let renewal = Task { try await self.coordinator.sessionRefused(old, for: self.walletA) }
        await waitUntil("the stale renewed save to reach the store") { await self.store.saveEntries >= 1 }

        let adopting = Task { await self.coordinator.adopt(self.pair(9), for: self.walletA) }
        await waitUntil("the new pair to be held in memory") {
            (try? await self.coordinator.credential(for: self.walletA))?.accessToken == "test-access-9"
        }
        await waitUntilNewerWriteIsSentOrQueued(storeCalls: 2)
        let callsWhileStaleIsHeld = await store.calls
        await store.releasePreHeldWrites()
        let fresh = await adopting.value
        _ = await renewal.result

        XCTAssertEqual(callsWhileStaleIsHeld, ["save sent"],
                       "the new save was sent while the stale save had not returned")
        let calls = await store.calls
        XCTAssertEqual(calls, ["save sent", "save returned", "save sent", "save returned"])
        let stored = try await store.inner.load(key(walletA))
        XCTAssertEqual(stored, CardsRelayStoredSession(pair: pair(9), renewalStarted: false),
                       "a stale save landed after the new session's save")
        let current = try await coordinator.credential(for: walletA)
        XCTAssertEqual(current, fresh)
        XCTAssertEqual(fresh.accessToken, "test-access-9")
    }

    func testSignInAgainIsSavedOnlyAfterAStaleEndReturnedSoTheNewPairStays() async throws {
        try await seed(walletA)
        let old = try await coordinator.credential(for: walletA)
        await store.holdEndBeforeApplying()
        let ending = Task {
            try? await self.coordinator.sessionRefusedAfterRepeat(generation: old.generation, for: self.walletA)
        }
        await waitUntil("the stale end to reach the store") { await self.store.endEntries >= 1 }

        let adopting = Task { await self.coordinator.adopt(self.pair(9), for: self.walletA) }
        await waitUntil("the new pair to be held in memory") {
            (try? await self.coordinator.credential(for: self.walletA))?.accessToken == "test-access-9"
        }
        await waitUntilNewerWriteIsSentOrQueued(storeCalls: 2)
        let callsWhileStaleIsHeld = await store.calls
        await store.releasePreHeldWrites()
        let fresh = await adopting.value
        _ = await ending.value

        XCTAssertEqual(callsWhileStaleIsHeld, ["end sent"],
                       "the new save was sent while the stale end had not returned")
        let calls = await store.calls
        XCTAssertEqual(calls, ["end sent", "end returned", "save sent", "save returned"])
        let stored = try await store.inner.load(key(walletA))
        XCTAssertEqual(stored, CardsRelayStoredSession(pair: pair(9), renewalStarted: false),
                       "a stale end removed the new session's record")
        let current = try await coordinator.credential(for: walletA)
        XCTAssertEqual(current, fresh)
    }

    func testAFailedWriteDoesNotBlockTheNextWriteAndIsLoggedOnce() async throws {
        try await seed(walletA, 0)
        await store.inner.setFailing(.save, true)
        await store.holdSaveBeforeApplying(entry: 1)
        let adopting = Task { await self.coordinator.adopt(self.pair(1), for: self.walletA) }
        await waitUntil("the failing save to reach the store") { await self.store.saveEntries >= 1 }
        let first = try await coordinator.credential(for: walletA)

        let ending = Task { await self.refusedAfterRepeat(generation: first.generation) }
        await waitUntil("the end to queue behind the failing save") {
            await self.coordinator.queuedWrites(for: self.walletA) >= 1
        }
        await store.releasePreHeldWrites()
        _ = await adopting.value
        await ending.value

        let events = await store.events
        XCTAssertEqual(events, [.end], "the end was not applied after the failed save")
        let stored = try await store.inner.load(key(walletA))
        XCTAssertNil(stored, "the record is still there")
        assertOneStoreLine("saving")
    }

    func testAHeldWriteOfWalletADoesNotDelayAWriteOfWalletB() async throws {
        await store.holdSaveBeforeApplying(entry: 1)
        let adoptingA = Task { await self.coordinator.adopt(self.pair(1), for: self.walletA) }
        await waitUntil("wallet A's save to reach the store") { await self.store.saveEntries >= 1 }

        let finishedB = EnteredFlag()
        let adoptingB = Task {
            let credential = await self.coordinator.adopt(self.pair(8), for: self.walletB)
            finishedB.raise()
            return credential
        }
        await waitUntil("wallet B's save to finish while wallet A's is held") { finishedB.isRaised }
        let storedB = try await store.inner.load(key(walletB))
        await store.releasePreHeldWrites()
        _ = await adoptingA.value
        _ = await adoptingB.value

        XCTAssertEqual(storedB, CardsRelayStoredSession(pair: pair(8), renewalStarted: false))
        let storedA = try await store.inner.load(key(walletA))
        XCTAssertEqual(storedA, CardsRelayStoredSession(pair: pair(1), renewalStarted: false))
    }

    // MARK: - A failed save ends the replaced record (T36: AC-02)

    /// A sign-in whose save failed is no sign-in: the code verification fails, nothing is held, and the previous
    /// account's record is ended (review R8).
    func testAdoptWhoseSaveFailsThrowsEndsThePreviousAccountsRecordAndHoldsNothing() async throws {
        try await seed(walletA, 1)
        await store.inner.setFailing(.save, true)

        do {
            _ = try await coordinator.adopt(pair(2), for: walletA, signOutsBefore: 0)
            XCTFail("a sign-in whose save failed reported success")
        } catch {
            XCTAssertEqual(error as? CardsRelayError, .sessionStoreFailed)
        }

        let stored = try await store.inner.load(key(walletA))
        XCTAssertNil(stored, "the previous account's record is still in the store: \(String(describing: stored))")
        await store.inner.setFailing(.save, false)
        do {
            let held = try await coordinator.credential(for: walletA)
            XCTFail("the unsaved pair is still held: \(held)")
        } catch {
            XCTAssertEqual(error as? CardsRelayError, .noSession)
        }
        XCTAssertEqual(recorder.lines.filter { $0.contains("saving the new session failed") }.count, 1)
    }

    func testAdoptWhoseSaveAndEndFailLogsBothThrowsAndHoldsNothing() async throws {
        try await seed(walletA, 1)
        await store.inner.setFailing(.save, true)
        await store.inner.setFailing(.end, true)

        do {
            _ = try await coordinator.adopt(pair(2), for: walletA, signOutsBefore: 0)
            XCTFail("a sign-in whose save failed reported success")
        } catch {
            XCTAssertEqual(error as? CardsRelayError, .sessionStoreFailed)
        }

        XCTAssertEqual(recorder.lines.filter { $0.contains("saving the new session failed") }.count, 1)
        XCTAssertEqual(recorder.lines.filter { $0.contains("removing the replaced session's record failed") }.count, 1,
                       "no line for the failed removal: \(recorder.lines)")
        await store.inner.setFailing(.save, false)
        await store.inner.setFailing(.end, false)
        let held = try? await coordinator.credential(for: walletA)
        XCTAssertNotEqual(held?.accessToken, "test-access-2", "the unsaved pair is still held")
    }

    /// A store that takes neither the save nor the end still takes the mark: a relaunch ends the previous account's
    /// session instead of restoring it.
    func testAdoptWhoseSaveAndEndFailMarksThePreviousRecordSoARelaunchEndsIt() async throws {
        try await seed(walletA, 1)
        await store.inner.setFailing(.save, true)
        await store.inner.setFailing(.end, true)

        _ = await coordinator.adopt(pair(2), for: walletA)

        let stored = try await store.inner.load(key(walletA))
        XCTAssertEqual(stored, CardsRelayStoredSession(pair: pair(1), renewalStarted: true))
        await store.inner.setFailing(.end, false)
        let relaunched = CardsRelaySessionCoordinators(
            store: store, clock: testClock.clock,
            transport: CardsRelayTransport(configuration: CardsRelayStubURLProtocol.makeConfiguration()),
            log: { _ in })
        await assertThrows(.renewalAbandoned) {
            try await relaunched.coordinator(for: .testnet).credential(for: self.walletA)
        }
    }

    /// The end of B's replaced record fails while sign-in C runs: the fallback mark must not land on C's record.
    func testFailedEndOfAReplacedRecordDoesNotMarkTheRecordOfALaterSignIn() async throws {
        try await seed(walletA, 1)
        await store.failSave(entry: 1)
        await store.holdEndBeforeApplying()
        await store.inner.setFailing(.end, true)
        let adoptingB = Task { await self.coordinator.adopt(self.pair(2), for: self.walletA) }
        await waitUntil("B's end of the old record to reach the store") { await self.store.endEntries >= 1 }
        let adoptingC = Task { await self.coordinator.adopt(self.pair(3), for: self.walletA) }
        await waitUntil("C's save to queue behind the end") {
            await self.coordinator.queuedWrites(for: self.walletA) >= 1
        }

        await store.releasePreHeldWrites()
        _ = await adoptingB.value
        let signedInC = await adoptingC.value

        let stored = try await store.inner.load(key(walletA))
        XCTAssertEqual(stored, CardsRelayStoredSession(pair: pair(3), renewalStarted: false),
                       "B's fallback mark landed on C's record")
        let held = try await coordinator.credential(for: walletA)
        XCTAssertEqual(held, signedInC)
    }

    // MARK: - A mark is cleared only on a record that holds the held pair (PR review R3)

    func testRateLimitedRenewalAfterARenewalWhoseSaveFailedKeepsTheMarkOfTheSpentPair() async throws {
        try await seed(walletA, 1)
        _ = try await coordinator.credential(for: walletA)
        stubRenewal(answeringWith: 2)
        await store.failSave(entry: 1)
        let renewed = try await coordinator.sessionRefused(generation: 1, for: walletA)
        XCTAssertEqual(renewed.accessToken, "test-access-2")
        let afterRenewal = try await store.inner.load(key(walletA))
        XCTAssertEqual(afterRenewal, CardsRelayStoredSession(pair: pair(1), renewalStarted: true))

        CardsRelayStubURLProtocol.stub(path: renewalPath, status: 429, body: CardsRelayGuideFixtures.errorRateLimited)
        await assertThrows(.rateLimited(retryAfter: 30)) {
            try await self.coordinator.sessionRefused(renewed, for: self.walletA)
        }

        let stored = try await store.inner.load(key(walletA))
        XCTAssertEqual(stored, CardsRelayStoredSession(pair: pair(1), renewalStarted: true),
                       "the spent pair 1 lost its mark and would be restored after a relaunch")
    }

    func testRateLimitedRenewalOfAStoredPairStillClearsItsMark() async throws {
        try await seed(walletA, 1)
        let held = try await coordinator.credential(for: walletA)
        CardsRelayStubURLProtocol.stub(path: renewalPath, status: 429, body: CardsRelayGuideFixtures.errorRateLimited)

        await assertThrows(.rateLimited(retryAfter: 30)) {
            try await self.coordinator.sessionRefused(held, for: self.walletA)
        }

        let stored = try await store.inner.load(key(walletA))
        XCTAssertEqual(stored, CardsRelayStoredSession(pair: pair(1), renewalStarted: false))
    }

    /// An adopt whose save failed holds nothing, so its credential has no renewal to run: nothing is sent, and the
    /// previous account's record keeps the mark the failed end left.
    func testRefusalOfAnAdoptWhoseSaveAndEndFailedSendsNoRenewalAndKeepsTheMark() async throws {
        try await seed(walletA, 1)
        await store.failSave(entry: 1)
        await store.inner.setFailing(.end, true)
        let adopted = await coordinator.adopt(pair(2), for: walletA)
        CardsRelayStubURLProtocol.stub(path: renewalPath, status: 429, body: CardsRelayGuideFixtures.errorRateLimited)

        await assertThrows(.noSession) {
            try await self.coordinator.sessionRefused(adopted, for: self.walletA)
        }

        XCTAssertTrue(CardsRelayStubURLProtocol.requests(forPath: renewalPath).isEmpty,
                      "a renewal was sent for a pair that was never kept")
        let stored = try await store.inner.load(key(walletA))
        XCTAssertEqual(stored?.renewalStarted, true, "the previous account's record lost its mark")
    }

    // MARK: - A sign-out during the adopt's save (PR review R5)

    func testSignOutWhileTheAdoptSaveIsAwaitedMakesTheAdoptThrowNoSession() async throws {
        await store.holdSaveBeforeApplying(entry: 1)
        let adopting = Task { try await self.coordinator.adopt(self.pair(2), for: self.walletA, signOutsBefore: 0) }
        await waitUntil("the adopt's save to reach the store") { await self.store.saveEntries >= 1 }
        let signingOut = Task { try await self.coordinator.signOut(self.walletA) }
        await waitUntil("the sign-out's end to queue behind the save") {
            await self.coordinator.queuedWrites(for: self.walletA) >= 1
        }

        await store.releasePreHeldWrites()

        await assertThrows(.noSession) { try await adopting.value }
        try await signingOut.value
        await assertThrows(.noSession) { try await self.coordinator.credential(for: self.walletA) }
        let stored = try await store.inner.load(key(walletA))
        XCTAssertNil(stored)
    }

    func testEndQueuedByAFailedSaveIsSkippedWhenAnotherSignInReplacedIt() async throws {
        try await seed(walletA, 1)
        await store.failSave(entry: 1)
        await store.holdSaveBeforeApplying(entry: 1)
        let adoptingB = Task { await self.coordinator.adopt(self.pair(2), for: self.walletA) }
        await waitUntil("B's save to reach the store") { await self.store.saveEntries >= 1 }
        let adoptingC = Task { await self.coordinator.adopt(self.pair(3), for: self.walletA) }
        await waitUntil("C's save to queue behind B's") { await self.coordinator.queuedWrites(for: self.walletA) >= 1 }

        await store.releasePreHeldWrites()
        _ = await adoptingB.value
        let signedInC = await adoptingC.value

        let stored = try await store.inner.load(key(walletA))
        XCTAssertEqual(stored, CardsRelayStoredSession(pair: pair(3), renewalStarted: false),
                       "B's end removed the record of the later sign-in C")
        let held = try await coordinator.credential(for: walletA)
        XCTAssertEqual(held, signedInC)
    }
}

// MARK: - Literal-generation helpers

/// Tests that name a credential by its generation only run on the first sign-in of their wallet, so the helpers
/// below build it with `signIn` 1. A test that crosses a re-sign-in passes the real credential instead.
extension CardsRelayCredential {
    init(accessToken: String, generation: Int) {
        self.init(accessToken: accessToken, generation: generation, signIn: 1)
    }
}

extension CardsRelaySessionCoordinator {
    func sessionRefused(generation: Int, for walletId: Data) async throws -> CardsRelayCredential {
        try await sessionRefused(CardsRelayCredential(accessToken: "", generation: generation), for: walletId)
    }

    func sessionRefusedAfterRepeat(generation: Int, for walletId: Data) async throws -> Never {
        try await sessionRefusedAfterRepeat(CardsRelayCredential(accessToken: "", generation: generation),
                                            for: walletId)
    }
}
