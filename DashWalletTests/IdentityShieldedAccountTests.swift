import Combine
@testable import dashpay
import SwiftDashSDK
import SwiftData
import XCTest

@MainActor
final class IdentityShieldedAccountTests: XCTestCase {
    private final class ManagerToken {}

    private struct FakeFailure: Error {}
    /// A read error a fresh read would not hit (a crossed bind, a busy store lock).
    private struct TransientFailure: Error {}

    @MainActor
    private final class FakeSDK: IdentityShieldedSDKCalling {
        var prepareError: Error?
        var readResults: [Result<IdentityShieldedBalanceReading, Error>] = []
        private(set) var prepareCalls: [IdentityShieldedScope] = []
        private(set) var readCalls: [IdentityShieldedScope] = []
        var holdReads = false
        private var heldRead: CheckedContinuation<Void, Never>?

        /// Models the SDK's scan when set: a pass scans only the accounts bound before it started, and a
        /// read answers `scannedThisSession(scanAmount)` for a scanned account, `noHistory` otherwise.
        var scanAmount: UInt64?
        private var bound: [IdentityShieldedScope] = []
        private var scanned: [IdentityShieldedScope] = []

        /// A preparation of this scope waits until `releaseHeldPreparation()`.
        var holdPreparationOf: IdentityShieldedScope?
        private var heldPreparation: CheckedContinuation<Void, Never>?

        func prepare(scope: IdentityShieldedScope) async throws {
            prepareCalls.append(scope)
            if scope == holdPreparationOf {
                await withCheckedContinuation { heldPreparation = $0 }
            }
            if let prepareError { throw prepareError }
            bound.append(scope)
        }

        var preparationIsHeld: Bool { heldPreparation != nil }

        func releaseHeldPreparation() {
            heldPreparation?.resume()
            heldPreparation = nil
        }

        /// A shielded sync pass runs over the accounts bound now.
        func runPass() {
            scanned = bound
        }

        func isTransientReadError(_ error: Error) -> Bool { error is TransientFailure }
        func mayBeLastingFailure(_ error: Error) -> Bool { error is TransientFailure }

        func readBalance(scope: IdentityShieldedScope) async throws -> IdentityShieldedBalanceReading {
            readCalls.append(scope)
            if let scanAmount {
                return scanned.contains(scope) ? .scannedThisSession(scanAmount) : .noHistory
            }
            let result = readResults.isEmpty ? .success(.noHistory) : readResults.removeFirst()
            if holdReads {
                await withCheckedContinuation { heldRead = $0 }
            }
            return try result.get()
        }

        var readIsHeld: Bool { heldRead != nil }

        func releaseHeldRead() {
            heldRead?.resume()
            heldRead = nil
        }
    }

    private let manager = ManagerToken()
    private lazy var scopeA = makeScope(identity: 1, index: 0)
    private lazy var scopeB = makeScope(identity: 2, index: 1)

    private func makeScope(identity: UInt8, index: UInt32, network: String = "testnet") -> IdentityShieldedScope {
        IdentityShieldedScope(walletId: Data(repeating: 7, count: 32),
                              network: network,
                              identityId: Data(repeating: identity, count: 32),
                              identityIndex: index,
                              managerInstance: ObjectIdentifier(manager))
    }

    private func makeStore(_ sdk: FakeSDK) -> IdentityShieldedAccountStore {
        IdentityShieldedAccountStore(sdk: sdk)
    }

    /// Lets queued main-actor work run.
    private func settle() async {
        for _ in 0..<20 { await Task.yield() }
    }

    private func waitForHeldRead(_ sdk: FakeSDK) async {
        for _ in 0..<200 where !sdk.readIsHeld { await Task.yield() }
        XCTAssertTrue(sdk.readIsHeld)
    }

    // MARK: Pass-end reads: transient errors, order, one in flight (Fable, 2026-12-20)

    func testATransientReadErrorIsReadAgainAndNeverShowsUnknown() async {
        let sdk = FakeSDK()
        sdk.readResults = [.success(.scannedThisSession(1)), .failure(TransientFailure()),
                           .failure(TransientFailure()), .success(.scannedThisSession(5))]
        let store = makeStore(sdk)
        store.setScope(scopeA)
        await store.syncPassFinished()
        var states: [IdentityShieldedState] = []
        let sink = store.$state.dropFirst().sink { states.append($0) }
        await store.syncPassFinished()
        sink.cancel()
        XCTAssertEqual(store.state, .available(5))
        XCTAssertFalse(states.contains(.unknown), "a transient error is never published")
        XCTAssertEqual(sdk.readCalls.count, 4)
    }

    func testATransientErrorOnEveryReadKeepsTheLastStateAfterThreeReads() async {
        // The SDK's contract for a busy store: keep the last usable balance and read again later.
        let sdk = FakeSDK()
        sdk.readResults = [.success(.scannedThisSession(1))] + Array(repeating: .failure(TransientFailure()), count: 4)
        let store = makeStore(sdk)
        store.setScope(scopeA)
        await store.syncPassFinished()
        await store.syncPassFinished()
        XCTAssertEqual(store.state, .available(1))
        XCTAssertEqual(sdk.readCalls.count, 4, "one read, then three for the pass that hit the busy store")
    }

    func testAReadTheSDKCancelledKeepsTheLastState() async {
        // Clear, a stop or a failed bind cancels the read; their owner applies the outcome (SDK contract).
        let sdk = FakeSDK()
        sdk.readResults = [.success(.scannedThisSession(1)), .failure(CancellationError())]
        let store = makeStore(sdk)
        store.setScope(scopeA)
        await store.syncPassFinished()
        await store.syncPassFinished()
        XCTAssertEqual(store.state, .available(1))
        XCTAssertEqual(sdk.readCalls.count, 2)
    }

    func testThreePassEndsInARowThatKeptTheStateTurnTheCardUnknown() async {
        // A lasting failure comes with the same error as a busy store: it must not keep an old amount forever.
        let sdk = FakeSDK()
        sdk.readResults = [.success(.scannedThisSession(1))] + Array(repeating: .failure(TransientFailure()), count: 9)
        let store = makeStore(sdk)
        store.setScope(scopeA)
        await store.syncPassFinished()
        await store.syncPassFinished()
        await store.syncPassFinished()
        XCTAssertEqual(store.state, .available(1), "two pass ends keep the amount")
        await store.syncPassFinished()
        XCTAssertEqual(store.state, .unknown, "the third in a row turns it Unknown")
    }

    func testCancelledReadsNeverTurnTheCardUnknown() async {
        // A cancelled read is not ambiguous: its owner (Clear, stop, a failed bind) applies the outcome.
        let sdk = FakeSDK()
        sdk.readResults = [.success(.scannedThisSession(1))] + Array(repeating: .failure(CancellationError()), count: 4)
        let store = makeStore(sdk)
        store.setScope(scopeA)
        for _ in 0..<5 { await store.syncPassFinished() }
        XCTAssertEqual(store.state, .available(1))
    }

    func testAPublishedReadStartsTheCountOfKeptPassEndsAgain() async {
        let sdk = FakeSDK()
        sdk.readResults = Array(repeating: .failure(TransientFailure()), count: 6)
            + [.success(.scannedThisSession(2))] + Array(repeating: .failure(TransientFailure()), count: 3)
        let store = makeStore(sdk)
        store.setScope(scopeA)
        await store.syncPassFinished()
        await store.syncPassFinished()
        await store.syncPassFinished()
        await store.syncPassFinished()
        XCTAssertEqual(store.state, .available(2), "a read in between: one kept pass end after it")
    }

    func testABusyStoreDuringThePassEndPreparationKeepsTheLastState() async {
        let sdk = FakeSDK()
        sdk.prepareError = TransientFailure()
        let store = makeStore(sdk)
        store.setScope(scopeA)
        await store.preparation()
        await store.syncPassFinished()
        XCTAssertEqual(store.state, .syncing, "a busy store is not a refused preparation")
        XCTAssertTrue(sdk.readCalls.isEmpty)
        sdk.prepareError = nil
        sdk.readResults = [.success(.scannedThisSession(4))]
        await store.syncPassFinished()
        XCTAssertEqual(store.state, .available(4), "the next pass end prepares again")
    }

    func testAFinalReadErrorShowsUnknownWithoutReadingAgain() async {
        let sdk = FakeSDK()
        sdk.readResults = [.failure(FakeFailure()), .success(.scannedThisSession(5))]
        let store = makeStore(sdk)
        store.setScope(scopeA)
        await store.syncPassFinished()
        XCTAssertEqual(store.state, .unknown)
        XCTAssertEqual(sdk.readCalls.count, 1)
    }

    func testOverlappingPassEndsPrepareOnce() async {
        let sdk = FakeSDK()
        sdk.prepareError = FakeFailure()
        let store = makeStore(sdk)
        store.setScope(scopeA)
        await store.preparation()
        sdk.prepareError = nil
        sdk.holdPreparationOf = scopeA
        let first = Task { await store.syncPassFinished() }
        for _ in 0..<200 where !sdk.preparationIsHeld { await Task.yield() }
        let second = Task { await store.syncPassFinished() }
        await settle()
        XCTAssertEqual(sdk.prepareCalls.count, 2, "the early preparation and one pass-end preparation")
        sdk.releaseHeldPreparation()
        await first.value
        await second.value
        XCTAssertEqual(sdk.prepareCalls.count, 2)
    }

    func testPassEndsDuringAReadAreReadOnceMoreInOrder() async {
        let sdk = FakeSDK()
        sdk.readResults = [.success(.noHistory), .success(.scannedThisSession(9))]
        sdk.holdReads = true
        let store = makeStore(sdk)
        store.setScope(scopeA)
        let first = Task { await store.syncPassFinished() }
        await waitForHeldRead(sdk)
        let later = (0..<3).map { _ in Task { await store.syncPassFinished() } }
        await settle()
        sdk.releaseHeldRead()
        await waitForHeldRead(sdk)
        sdk.releaseHeldRead()
        await first.value
        for task in later { await task.value }
        XCTAssertEqual(store.state, .available(9), "the later read is published last")
        XCTAssertEqual(sdk.readCalls.count, 2, "three pass ends during one read make one more read")
    }

    func testAScopeThatLeavesAndComesBackDropsTheOldRead() async {
        let sdk = FakeSDK()
        sdk.readResults = [.success(.scannedThisSession(5))]
        sdk.holdReads = true
        let store = makeStore(sdk)
        store.setScope(scopeA)
        let pass = Task { await store.syncPassFinished() }
        await waitForHeldRead(sdk)
        store.setScope(nil)
        store.setScope(scopeA)
        sdk.holdReads = false
        sdk.releaseHeldRead()
        await pass.value
        XCTAssertEqual(store.state, .syncing, "the old session's read is not this session's")
    }

    func testAScopeThatLeavesAndComesBackAsksForOnePass() async {
        let sdk = FakeSDK()
        let store = makeStore(sdk)
        var requests = 0
        store.passRequest = { requests += 1 }
        store.setScope(scopeA)
        store.setScope(nil)
        store.setScope(scopeA)
        await store.preparation()
        await settle()
        XCTAssertEqual(requests, 1)
    }

    func testAReadOnceMoreAfterAScopeChangeReadsTheNewScope() async {
        let sdk = FakeSDK()
        sdk.readResults = [.success(.scannedThisSession(5)), .success(.scannedThisSession(7))]
        sdk.holdReads = true
        let store = makeStore(sdk)
        store.setScope(scopeA)
        let first = Task { await store.syncPassFinished() }
        await waitForHeldRead(sdk)
        store.setScope(scopeB)
        await store.preparation()
        let second = Task { await store.syncPassFinished() }
        await settle()
        sdk.holdReads = false
        sdk.releaseHeldRead()
        await first.value
        await second.value
        XCTAssertEqual(sdk.readCalls.last, scopeB)
        XCTAssertEqual(store.state, .available(7))
    }

    func testTheCandidatesAreTheGivenWalletsIdentitiesOnly() throws {
        // The scope's candidates come from the scope's own wallet, never from another wallet in the store.
        let container = try ModelContainer(
            for: Schema(DashModelContainer.modelTypes),
            configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        let walletA = Data(repeating: 0xA1, count: 32), walletB = Data(repeating: 0xB2, count: 32)
        let identityA = Data(repeating: 0x1A, count: 32), identityB = Data(repeating: 0x2B, count: 32)
        for (walletId, identityId) in [(walletA, identityA), (walletB, identityB)] {
            let wallet = PersistentWallet(walletId: walletId, network: .testnet)
            container.mainContext.insert(wallet)
            let identity = PersistentIdentity(identityId: identityId, mainDpnsName: nil, network: .testnet)
            identity.wallet = wallet
            container.mainContext.insert(identity)
        }
        try container.mainContext.save()
        let candidates = DWCurrentUserIdentityInfo.shared.identityShieldedCandidates(
            walletId: walletA, network: .testnet, container: container)
        XCTAssertEqual(candidates?.map(\.identityId), [identityA])
    }

    func testOnlyACrossedBindOrABusyStoreIsATransientReadError() {
        let calls = SwiftDashSDKIdentityShieldedCalls(manager: { nil }, resolver: MnemonicResolver())
        XCTAssertTrue(calls.isTransientReadError(ShieldedLocalBalanceReadError.bindingChanged))
        XCTAssertTrue(calls.isTransientReadError(PlatformWalletError.walletOperation("busy")))
        XCTAssertFalse(calls.isTransientReadError(CancellationError()))
        XCTAssertFalse(calls.isTransientReadError(SwiftDashSDKIdentityShieldedCalls.CallError.managerChanged))
        XCTAssertFalse(calls.isTransientReadError(FakeFailure()))
        XCTAssertTrue(calls.mayBeLastingFailure(PlatformWalletError.walletOperation("busy")))
        XCTAssertFalse(calls.mayBeLastingFailure(ShieldedLocalBalanceReadError.bindingChanged))
        XCTAssertFalse(calls.mayBeLastingFailure(CancellationError()))
    }

    func testInitialStateIsUnresolved() {
        XCTAssertEqual(makeStore(FakeSDK()).state, .unresolved)
        XCTAssertFalse(makeStore(FakeSDK()).isResolved)
    }

    // Home's total: deciding that there is no identity publishes, even though the scope stays nil.
    func testDecidingNoIdentityFromUnresolvedPublishes() {
        let store = makeStore(FakeSDK())
        store.setScope(nil)
        XCTAssertEqual(store.state, .noIdentity)
        XCTAssertTrue(store.isResolved)
    }

    func testMarkUnresolvedDropsTheScopeAndTheHold() async {
        let sdk = FakeSDK()
        sdk.readResults = [.success(.scannedThisSession(5))]
        let store = makeStore(sdk)
        store.setScope(scopeA)
        await store.syncPassFinished()
        store.setHeld(true, missingCredits: 600)
        store.markUnresolved()
        XCTAssertEqual(store.state, .unresolved)
        XCTAssertNil(store.scope)
        XCTAssertFalse(store.isResolved)
        store.setScope(nil)
        XCTAssertEqual(store.state, .noIdentity, "a scope decided again publishes")
    }

    func testHoldStartIsHeldWithNoFigure() async {
        let sdk = FakeSDK()
        sdk.readResults = [.success(.scannedThisSession(5))]
        let store = makeStore(sdk)
        store.setScope(scopeA)
        await store.syncPassFinished()
        store.setHeld(true)
        XCTAssertEqual(store.state, .held(expected: nil))
    }

    func testANotReadYetAnswerWhileHeldStaysHeld() async {
        for answer in [IdentityShieldedBalanceReading.restored, .noHistory] {
            let sdk = FakeSDK()
            let store = makeStore(sdk)
            store.setScope(scopeA)
            store.setHeld(true, missingCredits: 600)
            sdk.readResults = [.success(answer)]
            await store.syncPassFinished()
            XCTAssertEqual(store.state, .held(expected: nil), "\(answer)")
        }
    }

    // AC-02: a failed read says Unknown, held or not.
    func testAFailedReadWhileHeldIsUnknown() async {
        for answer in [IdentityShieldedBalanceReading.accountMissing, .unbound] {
            let sdk = FakeSDK()
            let store = makeStore(sdk)
            store.setScope(scopeA)
            // The hold's start reads at once, and so does the pass: both fail.
            sdk.readResults = [.success(answer), .success(answer)]
            store.setHeld(true, missingCredits: 600)
            await store.syncPassFinished()
            await waitUntil { sdk.readCalls.count == 2 }
            XCTAssertEqual(store.state, .unknown, "\(answer)")
        }
    }

    func testAFailedReadWhileHeldStaysUnknownWhenTheFigureChanges() async {
        let sdk = FakeSDK()
        sdk.readResults = [.success(.unbound), .success(.unbound)]
        let store = makeStore(sdk)
        store.setScope(scopeA)
        store.setHeld(true, missingCredits: 600)
        await store.syncPassFinished()
        await waitUntil { sdk.readCalls.count == 2 }
        XCTAssertEqual(store.state, .unknown)
        store.setHeld(true, missingCredits: 900)
        XCTAssertEqual(store.state, .unknown)
    }

    func testAFigureChangeWhileHeldReadsAgainAndShowsTheNewExpectedBalance() async {
        let sdk = FakeSDK()
        sdk.readResults = [.success(.scannedThisSession(1_000)), .success(.scannedThisSession(1_000))]
        let store = makeStore(sdk)
        store.setScope(scopeA)
        store.setHeld(true, missingCredits: 600)
        await waitUntil { store.state == .held(expected: 1_600) }
        XCTAssertEqual(store.state, .held(expected: 1_600))

        store.setHeld(true, missingCredits: 900)

        await waitUntil { store.state == .held(expected: 1_900) }
        XCTAssertEqual(store.state, .held(expected: 1_900), "a read starts with the new figure, no pass end needed")
    }

    func testAReadDroppedByAHoldChangeIsNotAKeptPassEnd() async {
        let sdk = FakeSDK()
        sdk.readResults = [.success(.scannedThisSession(1))]
        let store = makeStore(sdk)
        store.setScope(scopeA)
        await store.syncPassFinished()
        XCTAssertEqual(store.state, .available(1))

        // The busy store answers every read: three reads per pass end, the first pass end's read is overtaken by a
        // hold start.
        sdk.readResults = Array(repeating: .failure(TransientFailure()), count: 9)
        sdk.holdReads = true
        let overtaken = Task { await store.syncPassFinished() }
        await waitForHeldRead(sdk)
        store.setHeld(true)
        sdk.holdReads = false
        sdk.releaseHeldRead()
        await overtaken.value
        await store.syncPassFinished()

        XCTAssertEqual(store.state, .held(expected: nil), "two kept pass ends of this hold, not three")
    }

    func testASuccessfulReadWhileHeldReplacesUnknown() async {
        let sdk = FakeSDK()
        // The hold start's read and the pass end's read may be one read (one read runs at a time): every read of
        // this part fails.
        sdk.readResults = [.success(.unbound), .success(.unbound)]
        let store = makeStore(sdk)
        store.setScope(scopeA)
        store.setHeld(true)
        await store.syncPassFinished()
        await settle()
        XCTAssertEqual(store.state, .unknown)
        sdk.readResults = [.success(.scannedThisSession(500))]
        await store.syncPassFinished()
        XCTAssertEqual(store.state, .held(expected: nil), "a read answered; the hold's figure is not known")
    }

    func testAHoldEndWithNoFigureStaysHeldUntilItsRead() async {
        let sdk = FakeSDK()
        sdk.holdReads = true
        let store = makeStore(sdk)
        store.setScope(scopeA)
        store.setHeld(true)
        XCTAssertEqual(store.state, .held(expected: nil))
        store.setHeld(false)
        XCTAssertEqual(store.state, .held(expected: nil), "until the hold end's read answers")
        XCTAssertNil(makeStore(FakeSDK()).scope)
    }

    func testNilScopeIsNoIdentityWithNoSDKCall() async {
        let sdk = FakeSDK()
        let store = makeStore(sdk)
        store.setScope(scopeA)
        store.setScope(nil)
        await store.syncPassFinished()
        XCTAssertEqual(store.state, .noIdentity)
        XCTAssertNil(store.scope)
        XCTAssertTrue(sdk.prepareCalls.isEmpty)
        XCTAssertTrue(sdk.readCalls.isEmpty)
    }

    func testNewScopeIsSyncingAndExposesScopeAndAccountIndex() {
        let store = makeStore(FakeSDK())
        store.setScope(scopeB)
        XCTAssertEqual(store.state, .syncing)
        XCTAssertEqual(store.scope, scopeB)
        XCTAssertEqual(store.accountIndex, 0x4000_0000 + 1)
    }

    func testScannedThisSessionIsAvailableWithAmount() async {
        let sdk = FakeSDK()
        sdk.readResults = [.success(.scannedThisSession(12_345))]
        let store = makeStore(sdk)
        store.setScope(scopeA)
        await store.syncPassFinished()
        XCTAssertEqual(store.state, .available(12_345))
    }

    func testKnownZeroIsAvailableZero() async {
        let sdk = FakeSDK()
        sdk.readResults = [.success(.scannedThisSession(0))]
        let store = makeStore(sdk)
        store.setScope(scopeA)
        await store.syncPassFinished()
        XCTAssertEqual(store.state, .available(0))
    }

    func testRestoredStaysSyncing() async {
        let sdk = FakeSDK()
        sdk.readResults = [.success(.restored)]
        let store = makeStore(sdk)
        store.setScope(scopeA)
        await store.syncPassFinished()
        XCTAssertEqual(store.state, .syncing)
    }

    // AC-02: bound but not scanned yet is «not read yet in this session», not a failed read.
    func testNoHistoryStaysSyncing() async {
        let sdk = FakeSDK()
        sdk.readResults = [.success(.noHistory)]
        let store = makeStore(sdk)
        store.setScope(scopeA)
        await store.syncPassFinished()
        XCTAssertEqual(store.state, .syncing)
    }

    func testNoHistoryAfterAnEarlierReadIsSyncingWithNoOldAmount() async {
        let sdk = FakeSDK()
        sdk.readResults = [.success(.scannedThisSession(500)), .success(.noHistory)]
        let store = makeStore(sdk)
        store.setScope(scopeA)
        await store.syncPassFinished()
        await store.syncPassFinished()
        XCTAssertEqual(store.state, .syncing)
    }

    // NFR first-session balance: the account is bound when its scope is known, before the next pass.
    func testSettingAScopePreparesItsAccountBeforeAnyPass() async {
        let sdk = FakeSDK()
        let store = makeStore(sdk)
        store.setScope(scopeA)
        await store.preparation()
        XCTAssertEqual(sdk.prepareCalls, [scopeA])
        XCTAssertTrue(sdk.readCalls.isEmpty)
        XCTAssertEqual(store.state, .syncing)
    }

    func testAPassAfterTheEarlyPreparationOnlyReads() async {
        let sdk = FakeSDK()
        sdk.readResults = [.success(.scannedThisSession(3))]
        let store = makeStore(sdk)
        store.setScope(scopeA)
        await store.preparation()
        await store.syncPassFinished()
        XCTAssertEqual(sdk.prepareCalls, [scopeA])
        XCTAssertEqual(store.state, .available(3))
    }

    func testAFailedEarlyPreparationStaysSyncingAndThePassPreparesAgain() async {
        // Before the wallet's shielded bind the SDK refuses a preparation; the pass end tries again.
        let sdk = FakeSDK()
        sdk.prepareError = FakeFailure()
        let store = makeStore(sdk)
        store.setScope(scopeA)
        await store.preparation()
        XCTAssertEqual(store.state, .syncing)

        sdk.prepareError = nil
        sdk.readResults = [.success(.scannedThisSession(4))]
        await store.syncPassFinished()
        XCTAssertEqual(sdk.prepareCalls, [scopeA, scopeA])
        XCTAssertEqual(store.state, .available(4))
    }

    func testAnEarlyPreparationOfAnOlderScopeDoesNotCountForTheNewOne() async {
        let sdk = FakeSDK()
        let store = makeStore(sdk)
        store.setScope(scopeA)
        store.setScope(scopeB)
        await store.preparation()
        sdk.readResults = [.success(.scannedThisSession(6))]
        await store.syncPassFinished()
        XCTAssertEqual(sdk.prepareCalls.filter { $0 == scopeB }.count, 1)
        XCTAssertEqual(sdk.readCalls, [scopeB])
        XCTAssertEqual(store.state, .available(6))
    }

    func testALatePreparationOfAnOlderScopeDoesNotMarkTheCurrentOnePrepared() async {
        // A's preparation ends after B became the scope and was prepared: B is prepared once, A's end changes nothing.
        let sdk = FakeSDK()
        sdk.holdPreparationOf = scopeA
        let store = makeStore(sdk)
        store.setScope(scopeA)
        for _ in 0..<1000 where !sdk.preparationIsHeld { await Task.yield() }
        XCTAssertTrue(sdk.preparationIsHeld, "A's preparation never started")
        store.setScope(scopeB)
        await store.preparation()
        sdk.releaseHeldPreparation()
        for _ in 0..<100 { await Task.yield() }
        sdk.readResults = [.success(.scannedThisSession(8))]
        await store.syncPassFinished()
        XCTAssertEqual(sdk.prepareCalls, [scopeA, scopeB], "the pass end does not prepare B again")
        XCTAssertEqual(store.state, .available(8))
    }

    func testAccountMissingIsUnknown() async {
        let sdk = FakeSDK()
        sdk.readResults = [.success(.accountMissing)]
        let store = makeStore(sdk)
        store.setScope(scopeA)
        await store.syncPassFinished()
        XCTAssertEqual(store.state, .unknown)
    }

    func testReadErrorIsUnknown() async {
        let sdk = FakeSDK()
        sdk.readResults = [.failure(FakeFailure())]
        let store = makeStore(sdk)
        store.setScope(scopeA)
        await store.syncPassFinished()
        XCTAssertEqual(store.state, .unknown)
    }

    func testSuccessThenFailureIsUnknownAndEarlierAmountIsNotKept() async {
        let sdk = FakeSDK()
        sdk.readResults = [.success(.scannedThisSession(500)), .failure(FakeFailure())]
        let store = makeStore(sdk)
        store.setScope(scopeA)
        await store.syncPassFinished()
        XCTAssertEqual(store.state, .available(500))
        await store.syncPassFinished()
        XCTAssertEqual(store.state, .unknown)
    }

    func testNewScopeDropsEarlierReadBackToSyncing() async {
        let sdk = FakeSDK()
        sdk.readResults = [.success(.scannedThisSession(500))]
        let store = makeStore(sdk)
        store.setScope(scopeA)
        await store.syncPassFinished()
        store.setScope(scopeB)
        XCTAssertEqual(store.state, .syncing)
    }

    func testScopeChangeDuringInFlightReadDropsLateResult() async {
        let sdk = FakeSDK()
        sdk.holdReads = true
        sdk.readResults = [.success(.scannedThisSession(999))]
        let store = makeStore(sdk)
        store.setScope(scopeA)
        let pass = Task { await store.syncPassFinished() }
        for _ in 0..<1000 where !sdk.readIsHeld { await Task.yield() }
        XCTAssertTrue(sdk.readIsHeld, "the read never started")
        store.setScope(scopeB)
        sdk.releaseHeldRead()
        await pass.value
        XCTAssertEqual(store.state, .syncing)
        XCTAssertEqual(store.scope, scopeB)
    }

    func testPrepareThrowsIsUnknownAndRetriedOnNextPassOfSameScope() async {
        let sdk = FakeSDK()
        sdk.prepareError = FakeFailure()
        let store = makeStore(sdk)
        store.setScope(scopeA)
        await store.preparation()
        await store.syncPassFinished()
        XCTAssertEqual(store.state, .unknown)
        XCTAssertTrue(sdk.readCalls.isEmpty)

        sdk.prepareError = nil
        sdk.readResults = [.success(.scannedThisSession(7))]
        await store.syncPassFinished()
        XCTAssertEqual(sdk.prepareCalls.count, 3)
        XCTAssertEqual(store.state, .available(7))
    }

    func testPrepareRunsOncePerScope() async {
        let sdk = FakeSDK()
        sdk.readResults = [.success(.scannedThisSession(1)), .success(.scannedThisSession(2))]
        let store = makeStore(sdk)
        store.setScope(scopeA)
        await store.syncPassFinished()
        await store.syncPassFinished()
        XCTAssertEqual(sdk.prepareCalls, [scopeA])
        XCTAssertEqual(sdk.readCalls, [scopeA, scopeA])

        store.setScope(scopeB)
        await store.preparation()
        await store.syncPassFinished()
        XCTAssertEqual(sdk.prepareCalls, [scopeA, scopeB])
    }

    func testSameScopeSetAgainKeepsState() async {
        let sdk = FakeSDK()
        sdk.readResults = [.success(.scannedThisSession(42))]
        let store = makeStore(sdk)
        store.setScope(scopeA)
        await store.syncPassFinished()
        store.setScope(scopeA)
        XCTAssertEqual(store.state, .available(42))
    }

    func testNetworkChangeIsANewScope() async {
        let sdk = FakeSDK()
        sdk.readResults = [.success(.scannedThisSession(42))]
        let store = makeStore(sdk)
        store.setScope(scopeA)
        await store.syncPassFinished()
        store.setScope(makeScope(identity: 1, index: 0, network: "mainnet"))
        XCTAssertEqual(store.state, .syncing)
    }

    func testEveryStateCaseIsNamedExplicitly() {
        let states: [IdentityShieldedState] = [
            .unresolved, .noIdentity, .syncing, .unknown, .available(1), .held(expected: 1), .held(expected: nil),
        ]
        for state in states {
            switch state {
            case .unresolved, .noIdentity, .syncing, .unknown, .available, .held: break
            }
        }
    }

    // MARK: - Scope resolution

    private let walletId = Data(repeating: 7, count: 32)

    private func candidate(_ identity: UInt8, index: UInt32, registered: Bool = true,
                           main: Bool) -> IdentityShieldedIdentityCandidate {
        IdentityShieldedIdentityCandidate(identityId: Data(repeating: identity, count: 32),
                                          identityIndex: index, isRegistered: registered, isMain: main)
    }

    private func makeCoordinator(_ store: IdentityShieldedAccountStore) -> PlatformAddressSyncCoordinator {
        PlatformAddressSyncCoordinator(identityShieldedStore: store)
    }

    private func resolve(_ candidates: [IdentityShieldedIdentityCandidate],
                         walletId: Data? = Data(repeating: 7, count: 32),
                         network: String? = "testnet",
                         managerInstance: ObjectIdentifier? = nil) -> IdentityShieldedScope? {
        IdentityShieldedScopeResolver.scope(walletId: walletId, network: network, candidates: candidates,
                                            managerInstance: managerInstance ?? ObjectIdentifier(manager))
    }

    // AC-05: the main registered identity is the scope.
    func testResolverPicksTheMainRegisteredIdentity() {
        let scope = resolve([candidate(1, index: 0, main: false), candidate(2, index: 1, main: true)])
        XCTAssertEqual(scope, makeScope(identity: 2, index: 1))
    }

    // AC-04: no identity, registration in progress, or none main -> no scope.
    func testResolverGivesNilWithoutIdentities() {
        XCTAssertNil(resolve([]))
    }

    func testResolverGivesNilWhileRegistrationInProgress() {
        XCTAssertNil(resolve([candidate(1, index: 0, registered: false, main: true)]))
    }

    func testResolverGivesNilWhenNoIdentityIsMain() {
        XCTAssertNil(resolve([candidate(1, index: 0, main: false), candidate(2, index: 1, main: false)]))
    }

    func testResolverGivesNilWithoutWalletNetworkOrManager() {
        let identities = [candidate(1, index: 0, main: true)]
        XCTAssertNil(resolve(identities, walletId: nil))
        XCTAssertNil(resolve(identities, network: nil))
        XCTAssertNil(IdentityShieldedScopeResolver.scope(walletId: walletId, network: "testnet",
                                                         candidates: identities, managerInstance: nil))
    }

    // MARK: Which identity a running registration leaves out (AC-05, AC-01, AC-14)

    private func candidates(main: UInt8, creating: UInt32?) -> [IdentityShieldedIdentityCandidate] {
        DWCurrentUserIdentityInfo.identityShieldedCandidates(
            identities: [(Data(repeating: 1, count: 32), 0), (Data(repeating: 2, count: 32), 2)],
            mainId: Data(repeating: main, count: 32), creatingIdentityIndex: creating)
    }

    func testAnAttemptThatCreatesNoIdentityKeepsTheMainIdentityInScope() {
        // A name purchase, a name registration or a top-up for an existing identity creates none.
        let scope = resolve(candidates(main: 1, creating: nil))
        XCTAssertEqual(scope?.identityId, Data(repeating: 1, count: 32))
        XCTAssertEqual(scope?.identityIndex, 0)
    }

    func testOnlyTheIdentityBeingCreatedIsNotRegistered() {
        let listed = candidates(main: 2, creating: 0)
        XCTAssertEqual(listed.map(\.isRegistered), [false, true])
        XCTAssertEqual(resolve(listed)?.identityIndex, 2, "a main identity in another slot stays in scope")
        XCTAssertNil(resolve(candidates(main: 1, creating: 0)), "the identity being created has no scope yet")
    }

    // MARK: Log-line capture (spec §6.1, NFR first-session balance)

    private func identityShieldedLogLines(_ run: () async -> Void) async -> [String] {
        let capture = CapturingLogger(marker: "IDENTITY-SHIELDED")
        DDLog.add(capture, with: .all)
        await run()
        DDLog.flushLog()
        DDLog.remove(capture)
        return capture.texts
    }

    // MARK: Every failed read or preparation says why; each SDK answer maps to its reading

    func testEveryFailedPreparationAndReadLogsItsReason() async {
        let sdk = FakeSDK()
        sdk.prepareError = FakeFailure()
        let store = makeStore(sdk)
        let prepared = await identityShieldedLogLines {
            store.setScope(scopeA)
            await store.preparation()
            await store.syncPassFinished()
        }
        XCTAssertEqual(store.state, .unknown)
        XCTAssertEqual(prepared.filter { $0.contains("prepare failed") && $0.contains("FakeFailure") }.count, 2,
                       "the early preparation and the pass end's: \(prepared)")

        sdk.prepareError = nil
        sdk.readResults = [.failure(FakeFailure()), .success(.accountMissing), .success(.unbound)]
        let read = await identityShieldedLogLines {
            await store.syncPassFinished()
            await store.syncPassFinished()
            await store.syncPassFinished()
        }
        XCTAssertEqual(store.state, .unknown, "an unbound store is a failed read too (AC-02)")
        for reason in ["FakeFailure", "reason=account missing", "reason=unbound"] {
            XCTAssertEqual(read.filter { $0.contains("balance read failed") && $0.contains(reason) }.count, 1,
                           "\(reason): \(read)")
        }
        XCTAssertFalse(read.contains { $0.lowercased().contains("0101") }, "no identity id: \(read)")
    }

    // A manager that is not running is not a changed manager, in the store's calls and the ownership calls.
    func testAMissingManagerIsNotAChangedOne() async throws {
        typealias CallError = SwiftDashSDKIdentityShieldedCalls.CallError
        let running = NSObject()
        let expected = ObjectIdentifier(running)
        let none: NSObject? = nil
        XCTAssertThrowsError(try SwiftDashSDKIdentityShieldedCalls.checkedManager(none, expected: expected)) {
            guard case CallError.noManager = $0 else { return XCTFail("\($0)") }
        }
        XCTAssertThrowsError(try SwiftDashSDKIdentityShieldedCalls.checkedManager(NSObject(), expected: expected)) {
            guard case CallError.managerChanged = $0 else { return XCTFail("\($0)") }
        }
        XCTAssertTrue(try SwiftDashSDKIdentityShieldedCalls.checkedManager(running, expected: expected) === running)

        let ownership = SwiftDashSDKShieldedOwnershipCalls(manager: { nil })
        let scope = ShieldedOwnershipScope(walletId: Data(repeating: 1, count: 32), network: "testnet",
                                           managerInstance: expected)
        XCTAssertThrowsError(try ownership.isOwn(scope: scope, account: 0, address: Data(count: 43))) {
            guard case CallError.noManager = $0 else { return XCTFail("\($0)") }
        }
        let replaced = SwiftDashSDKShieldedOwnershipCalls(manager: { PlatformWalletManager() })
        XCTAssertThrowsError(try replaced.isOwn(scope: scope, account: 0, address: Data(count: 43))) {
            guard case CallError.managerChanged = $0 else { return XCTFail("\($0)") }
        }

        // The store's own calls go through the same check, and refuse a manager other than the scope's.
        let calls = SwiftDashSDKIdentityShieldedCalls(manager: { nil }, resolver: MnemonicResolver())
        let replacedCalls = SwiftDashSDKIdentityShieldedCalls(manager: { PlatformWalletManager() },
                                                              resolver: MnemonicResolver())
        let storeScope = scopeA
        let noManagerPrepare = await thrownError { try await calls.prepare(scope: storeScope) }
        let noManagerRead = await thrownError { _ = try await calls.readBalance(scope: storeScope) }
        let replacedPrepare = await thrownError { try await replacedCalls.prepare(scope: storeScope) }
        let replacedRead = await thrownError { _ = try await replacedCalls.readBalance(scope: storeScope) }
        XCTAssertEqual(noManagerPrepare, "noManager", "prepare, no manager")
        XCTAssertEqual(noManagerRead, "noManager", "readBalance, no manager")
        XCTAssertEqual(replacedPrepare, "managerChanged", "prepare, replaced manager")
        XCTAssertEqual(replacedRead, "managerChanged", "readBalance, replaced manager")
    }

    /// The `CallError` case `operation` threw, by name; another error by its description; nil if it did not throw.
    private func thrownError(_ operation: () async throws -> Void) async -> String? {
        do {
            try await operation()
            return nil
        } catch let error as SwiftDashSDKIdentityShieldedCalls.CallError {
            return "\(error)"
        } catch {
            return "other: \(error)"
        }
    }

    // Every state of the SDK's local balance snapshot maps to its own reading of the identity's account.
    func testEverySnapshotStateMapsToItsReading() {
        let index: UInt32 = 2
        let account = IdentityShieldedAccountStore.accountBase + index
        func ready(_ source: ShieldedBalanceSource, credits: UInt64 = 7,
                   at key: UInt32? = nil) -> ShieldedLocalBalanceState {
            .ready(ShieldedLocalBalanceSnapshot(accounts: [
                key ?? account: ShieldedLocalAccountBalance(spendableCredits: credits, lastScannedIndex: 1,
                                                            source: source),
            ]))
        }
        let cases: [(ShieldedLocalBalanceState, IdentityShieldedBalanceReading)] = [
            (.unbound, .unbound),
            (.restoreIncomplete, .restored),
            (ready(.scannedThisSession, at: IdentityShieldedAccountStore.accountBase), .accountMissing),
            (ready(.scannedThisSession, at: 0), .accountMissing),
            (ready(.noHistory), .noHistory),
            (ready(.restored), .restored),
            (ready(.scannedThisSession, credits: 42), .scannedThisSession(42)),
            (ready(.scannedThisSession, credits: 0), .scannedThisSession(0)),
        ]
        for (state, expected) in cases {
            XCTAssertEqual(SwiftDashSDKIdentityShieldedCalls.reading(state, identityIndex: index), expected, "\(state)")
        }
    }

    // MARK: Which slot a registration attempt creates an identity in

    func testOnlyAnAttemptThatCreatesAnIdentityNamesASlot() {
        let existing = Data(repeating: 0x0E, count: 32)
        XCTAssertEqual(DWIdentityRegistrationCoordinator.creatingSlot(for: .createIdentity(existingIdentityId: nil)), 0)
        XCTAssertNil(DWIdentityRegistrationCoordinator.creatingSlot(for: .createIdentity(existingIdentityId: existing)),
                     "a resumed registration whose identity exists creates none: it stays registered")
        XCTAssertEqual(DWIdentityRegistrationCoordinator.creatingSlot(for: .purchase(existingIdentityId: nil)), 0,
                       "a purchase without an identity creates one")
        XCTAssertNil(DWIdentityRegistrationCoordinator.creatingSlot(for: .purchase(existingIdentityId: existing)),
                     "a purchase by an existing identity creates none: the main identity stays in scope")
    }

    func testTheCreatingSlotBelongsOnlyToTheAttemptsWalletAndNetwork() {
        let mine = Data(repeating: 0x0A, count: 32), other = Data(repeating: 0x0B, count: 32)
        func slot(active: Bool = true, walletId: Data = mine, network: Network = .testnet) -> UInt32? {
            DWIdentityRegistrationCoordinator.creatingSlot(
                attemptActive: active, slot: 3, attemptWalletId: mine, attemptNetwork: .testnet,
                walletId: walletId, network: network)
        }
        XCTAssertEqual(slot(), 3)
        XCTAssertNil(slot(active: false), "an ended attempt creates nothing")
        XCTAssertNil(slot(walletId: other), "another wallet's identity in the same slot stays registered")
        XCTAssertNil(slot(network: .mainnet), "the same wallet on another network stays registered")
    }

    // MARK: Pass counting and log lines

    func testEveryShieldedSyncPassIsCountedWithOrWithoutAnIdentity() async {
        // History retries an unanswered ownership question once per pass, also when no identity is in scope.
        let coordinator = makeCoordinator(makeStore(FakeSDK()))
        let before = coordinator.shieldedPassCount
        await coordinator.identityShieldedSyncPassFinished()
        XCTAssertEqual(coordinator.shieldedPassCount, before + 1)
    }

    func testTheActiveIdentityLogLineCarriesNoIdentifier() async {
        let coordinator = makeCoordinator(makeStore(FakeSDK()))
        let lines = await identityShieldedLogLines {
            coordinator.updateIdentityShieldedScope(walletId: walletId, network: "testnet",
                                                    candidates: [candidate(0xAB, index: 0, main: true)],
                                                    managerInstance: ObjectIdentifier(manager))
        }
        let known = lines.filter { $0.contains("active identity known") }
        XCTAssertEqual(known.count, 1)
        XCTAssertFalse(known.contains { $0.contains("id=") || $0.lowercased().contains("abab") }, "\(known)")
    }

    func testTheFirstReadLineIsWrittenOnlyWhenABalanceIsRead() async {
        let sdk = FakeSDK()
        sdk.readResults = [.failure(FakeFailure()), .success(.scannedThisSession(7))]
        let coordinator = makeCoordinator(makeStore(sdk))
        let lines = await identityShieldedLogLines {
            coordinator.updateIdentityShieldedScope(walletId: walletId, network: "testnet",
                                                    candidates: [candidate(1, index: 0, main: true)],
                                                    managerInstance: ObjectIdentifier(manager))
            await coordinator.identityShieldedSyncPassFinished()
            await coordinator.identityShieldedSyncPassFinished()
        }
        XCTAssertEqual(lines.filter { $0.contains("balance first read") }.map { $0.contains("passes=2") }, [true],
                       "\(lines)")
    }

    // MARK: The coordinator's store, its reads and the scope's accounts (AC-03, AC-04, AC-13)

    func testCoordinatorExposesTheInjectedStore() {
        let store = makeStore(FakeSDK())
        XCTAssertIdentical(makeCoordinator(store).identityShielded, store)
    }

    // AC-04: without an active identity the store says noIdentity.
    func testCoordinatorWithoutActiveIdentityIsNoIdentity() {
        let store = makeStore(FakeSDK())
        let coordinator = makeCoordinator(store)
        let pending = candidate(1, index: 0, registered: false, main: true)
        coordinator.updateIdentityShieldedScope(walletId: walletId, network: "testnet",
                                                candidates: [pending],
                                                managerInstance: ObjectIdentifier(manager))
        XCTAssertEqual(store.state, .noIdentity)
        XCTAssertNil(store.scope)
    }

    // AC-03: identity becomes known, the next sync pass reads the balance, no relaunch.
    func testIdentityKnownThenSyncPassPublishesBalance() async {
        let sdk = FakeSDK()
        sdk.readResults = [.success(.scannedThisSession(99))]
        let store = makeStore(sdk)
        let coordinator = makeCoordinator(store)
        coordinator.updateIdentityShieldedScope(walletId: walletId, network: "testnet",
                                                candidates: [candidate(1, index: 0, main: true)],
                                                managerInstance: ObjectIdentifier(manager))
        XCTAssertEqual(store.state, .syncing)
        await coordinator.identityShieldedSyncPassFinished()
        XCTAssertEqual(store.state, .available(99))
    }

    // NFR «≤ 1 finished shielded sync pass»: a scope known before a pass is scanned by that pass.
    func testAnIdentityKnownBeforeAPassIsReadAfterThatOnePass() async {
        let sdk = FakeSDK()
        sdk.scanAmount = 12
        let store = makeStore(sdk)
        let coordinator = makeCoordinator(store)
        let lines = await identityShieldedLogLines {
            coordinator.updateIdentityShieldedScope(walletId: walletId, network: "testnet",
                                                    candidates: [candidate(1, index: 0, main: true)],
                                                    managerInstance: ObjectIdentifier(manager))
            await store.preparation()
            sdk.runPass()
            await coordinator.identityShieldedSyncPassFinished()
        }
        XCTAssertEqual(store.state, .available(12))
        XCTAssertEqual(lines.filter { $0.contains("balance first read") }.map { $0.contains("passes=1") }, [true],
                       "\(lines)")
    }

    // AC-13: History asks every registered identity of the wallet in scope, main or not.
    func testTheScopeRecordsTheShieldedAccountsOfTheWalletsRegisteredIdentities() {
        let coordinator = makeCoordinator(makeStore(FakeSDK()))
        coordinator.updateIdentityShieldedScope(
            walletId: walletId, network: "testnet",
            candidates: [candidate(1, index: 0, main: false), candidate(2, index: 1, main: true),
                         candidate(3, index: 2, registered: false, main: false)],
            managerInstance: ObjectIdentifier(manager))
        let base = IdentityShieldedAccountStore.accountBase
        XCTAssertEqual(coordinator.identityShieldedAccounts(ofWallet: walletId), [base, base + 1])
        XCTAssertEqual(coordinator.identityShieldedAccounts(ofWallet: Data(repeating: 8, count: 32)), [],
                       "another wallet's read asks none of them")
        coordinator.resetIdentityShieldedScopeForWipe()
        XCTAssertEqual(coordinator.identityShieldedAccounts(ofWallet: walletId), [])
    }

    // AC-13: the bind scans every identity account of the wallet, so History asks them with no identity in scope.
    func testTheWalletsRegisteredIdentitiesAreRecordedWithoutAnActiveIdentity() {
        let coordinator = makeCoordinator(makeStore(FakeSDK()))
        coordinator.updateIdentityShieldedScope(
            walletId: walletId, network: "testnet",
            candidates: [candidate(1, index: 1, main: false), candidate(2, index: 0, registered: false, main: true)],
            managerInstance: ObjectIdentifier(manager))
        XCTAssertNil(coordinator.identityShielded.scope, "the main identity is still being created")
        XCTAssertEqual(coordinator.identityShieldedAccounts(ofWallet: walletId),
                       [IdentityShieldedAccountStore.accountBase + 1])
    }

    // MARK: - The production scope wiring

    private func inputs(
        _ candidates: [IdentityShieldedIdentityCandidate]
    ) -> PlatformAddressSyncCoordinator.IdentityShieldedScopeInputs {
        .init(walletId: walletId, network: "testnet", managerInstance: ObjectIdentifier(manager),
              candidates: candidates)
    }

    // MARK: Held balance (T71, AC-01, AC-02, AC-06): Syncing while the published hold holds the account

    func testHeldIsSyncingEvenWithAnEarlierAmount() async {
        let sdk = FakeSDK()
        sdk.readResults = [.success(.scannedThisSession(12_345)), .success(.scannedThisSession(12_345))]
        let store = makeStore(sdk)
        store.setScope(scopeA)
        await store.syncPassFinished()
        XCTAssertEqual(store.state, .available(12_345))

        store.setHeld(true)
        XCTAssertEqual(store.state, .held(expected: nil), "never the amount read before")

        await store.syncPassFinished()
        XCTAssertEqual(store.state, .held(expected: nil), "a pass that reads while held shows no amount")
    }

    /// Held after a transfer, the card shows the balance once the transfer's own outputs are found, with Syncing:
    /// a read made while held, plus what the hold still has to find. The read
    /// from before the transfer may still count its spent notes, so the hold's start reads again at once.
    func testHeldShowsTheReadWhileHeldPlusWhatTheHoldStillHasToFind() async {
        let sdk = FakeSDK()
        sdk.readResults = [.success(.scannedThisSession(12_345)), .success(.scannedThisSession(11_000)),
                           .success(.scannedThisSession(11_600))]
        let store = makeStore(sdk)
        store.setScope(scopeA)
        await store.syncPassFinished()

        store.setHeld(true, missingCredits: 600)
        XCTAssertEqual(store.state, .held(expected: nil), "never the amount read before the transfer")
        await waitUntil { store.state == .held(expected: 11_600) }
        XCTAssertEqual(store.state, .held(expected: 11_600))
        XCTAssertEqual(sdk.readCalls.count, 2, "the hold's start read once, without waiting for another pass")

        store.setHeld(true, missingCredits: 0)
        XCTAssertEqual(store.state, .held(expected: nil), "the read from before the change was found does not count it")
        await store.syncPassFinished()
        XCTAssertEqual(store.state, .held(expected: 11_600), "the change was found: nothing left to add")
    }

    /// A figure is added only to a read started after it became known: the pass that first sees the spent note spent
    /// publishes the figure before its own read, and the read from before it still counts that note.
    func testAFigureThatTurnsKnownWaitsForTheNextRead() async {
        let sdk = FakeSDK()
        sdk.readResults = [.success(.scannedThisSession(12_345)), .success(.scannedThisSession(10_000)),
                           .success(.scannedThisSession(9_000))]
        let store = makeStore(sdk)
        store.setScope(scopeA)
        await store.syncPassFinished()
        store.setHeld(true, missingCredits: nil)
        await waitUntil { sdk.readCalls.count == 2 }
        XCTAssertEqual(store.state, .held(expected: nil))

        store.setHeld(true, missingCredits: 600)
        XCTAssertEqual(store.state, .held(expected: nil), "the held read is from before the note was seen spent")
        await store.syncPassFinished()
        XCTAssertEqual(store.state, .held(expected: 9_600))
    }

    /// A read that started before the figure changed is dropped like one from before the hold.
    func testAReadStartedBeforeTheFigureChangedIsNotTheHeldRead() async {
        let sdk = FakeSDK()
        sdk.readResults = [.success(.scannedThisSession(12_345)), .success(.scannedThisSession(10_000))]
        let store = makeStore(sdk)
        store.setScope(scopeA)
        await store.syncPassFinished()
        store.setHeld(true, missingCredits: nil)
        await waitUntil { sdk.readCalls.count == 2 }
        sdk.readResults = [.success(.scannedThisSession(10_000)), .success(.scannedThisSession(9_000))]
        sdk.holdReads = true
        let early = Task { await store.syncPassFinished() }
        await waitUntil { sdk.readIsHeld }

        sdk.holdReads = false
        store.setHeld(true, missingCredits: 600)
        sdk.releaseHeldRead()
        await early.value
        await waitUntil { sdk.readCalls.count == 4 }
        // The read started before the figure (10 000) is dropped; the one the figure change starts answers.
        XCTAssertEqual(store.state, .held(expected: 9_600))
    }

    /// A read that started before the hold may still count the spent notes: it never becomes the held read.
    func testAReadStartedBeforeTheHoldIsNotTheHeldRead() async {
        let sdk = FakeSDK()
        sdk.readResults = [.success(.scannedThisSession(10_000))]
        let store = makeStore(sdk)
        store.setScope(scopeA)
        await store.syncPassFinished()
        sdk.readResults = [.success(.scannedThisSession(12_345)), .success(.scannedThisSession(11_000))]
        sdk.holdReads = true
        let early = Task { await store.syncPassFinished() }
        await waitUntil { sdk.readIsHeld }

        sdk.holdReads = false
        store.setHeld(true, missingCredits: 600)
        await waitUntil { store.state == .held(expected: 11_600) }
        sdk.releaseHeldRead()
        await early.value

        XCTAssertEqual(store.state, .held(expected: 11_600), "the read from before the hold is dropped")
    }

    /// A held read that is no balance leaves no older figure to come back. A read the SDK cancelled keeps the
    /// last state (SDK contract), and the figure's change drops the held read under it all the same.
    func testAHeldReadThatIsNoBalanceBringsNoOlderFigureBack() async {
        for answer: Result<IdentityShieldedBalanceReading, Error> in [
            .failure(FakeFailure()), .failure(CancellationError()), .success(.restored), .success(.noHistory),
        ] {
            let sdk = FakeSDK()
            sdk.readResults = [.success(.scannedThisSession(12_345)), .success(.scannedThisSession(11_000)), answer]
            let store = makeStore(sdk)
            store.setScope(scopeA)
            await store.syncPassFinished()
            store.setHeld(true, missingCredits: 600)
            await waitUntil { store.state == .held(expected: 11_600) }
            await store.syncPassFinished()

            store.setHeld(true, missingCredits: 0)

            // A failed read keeps saying Unknown (AC-02); a not-read-yet answer leaves the account held.
            let failedForGood = if case .failure(let error) = answer { error is FakeFailure } else { false }
            let expected: IdentityShieldedState = failedForGood ? .unknown : .held(expected: nil)
            XCTAssertEqual(store.state, expected, "\(answer)")
        }
    }

    func testAScopeChangeOrAHoldEndDropsTheHeldFigure() async {
        let sdk = FakeSDK()
        sdk.readResults = [.success(.scannedThisSession(12_345)), .success(.scannedThisSession(11_000)),
                           .success(.scannedThisSession(9_000))]
        let store = makeStore(sdk)
        store.setScope(scopeA)
        await store.syncPassFinished()
        store.setHeld(true, missingCredits: 600)
        await waitUntil { store.state == .held(expected: 11_600) }

        store.setHeld(false)
        await waitUntil { store.state == .available(9_000) }
        sdk.readResults = [.success(.noHistory), .success(.noHistory)]
        store.setHeld(true, missingCredits: 600)
        XCTAssertEqual(store.state, .held(expected: nil), "a new hold starts with no read")

        store.setScope(scopeB)
        store.setHeld(true, missingCredits: 600)
        XCTAssertEqual(store.state, .held(expected: nil), "a new scope starts with no read")
    }

    func testAHoldWhoseMissingCreditsAreUnknownShowsNoAmount() async {
        let sdk = FakeSDK()
        sdk.readResults = [.success(.scannedThisSession(12_345)), .success(.scannedThisSession(11_000)),
                           .success(.scannedThisSession(11_000))]
        let store = makeStore(sdk)
        store.setScope(scopeA)
        await store.syncPassFinished()
        store.setHeld(true, missingCredits: nil)
        await waitUntil { sdk.readCalls.count == 2 }
        await store.syncPassFinished()
        XCTAssertEqual(store.state, .held(expected: nil))
    }

    func testHoldEndReadsAgainAndShowsTheNewAmount() async {
        let sdk = FakeSDK()
        sdk.readResults = [.success(.scannedThisSession(12_345)), .success(.scannedThisSession(11_000)),
                           .success(.scannedThisSession(9_000))]
        let store = makeStore(sdk)
        store.setScope(scopeA)
        await store.syncPassFinished()
        store.setHeld(true)
        await waitUntil { sdk.readCalls.count == 2 }

        store.setHeld(false)
        await waitUntil { store.state == .available(9_000) }

        XCTAssertEqual(store.state, .available(9_000))
        XCTAssertEqual(sdk.readCalls.count, 3, "the hold's start and its end each read once, without another pass")
    }

    func testAScopeChangeDuringAHoldDropsIt() async {
        let sdk = FakeSDK()
        sdk.readResults = [.success(.scannedThisSession(4)), .success(.scannedThisSession(5))]
        let store = makeStore(sdk)
        store.setScope(scopeA)
        await store.syncPassFinished()
        store.setHeld(true)
        XCTAssertEqual(store.state, .held(expected: nil))

        store.setScope(scopeB)
        await store.syncPassFinished()

        XCTAssertEqual(store.state, .available(5), "the new identity's account is not held")
    }

    func testTheCoordinatorHoldsOnlyTheIdentitysAccount() async throws {
        let sdk = FakeSDK()
        sdk.readResults = [.success(.scannedThisSession(7)), .success(.scannedThisSession(7))]
        let store = makeStore(sdk)
        var held: [UInt32: ShieldedBalanceHold] = [:]
        let since = Date(timeIntervalSince1970: 1)
        let coordinator = PlatformAddressSyncCoordinator(
            identityShieldedStore: store, notificationCenter: NotificationCenter(),
            identityShieldedScopeInputs: { _ in self.inputs([self.candidate(1, index: 0, main: true)]) },
            shieldedHoldReading: { _ in
                ShieldedHoldRead(
                    scope: ShieldedOwnershipScope(
                        walletId: Data(repeating: 7, count: 32), network: "testnet",
                        managerInstance: ObjectIdentifier(self.manager)),
                    held: held)
            },
            holdLog: { _ in })
        coordinator.refreshIdentityShieldedScope(trigger: "test")
        await store.syncPassFinished()
        XCTAssertEqual(store.state, .available(7))

        held = [0: ShieldedBalanceHold(reason: .awaitingScan, since: since)]
        coordinator.evaluateShieldedHolds(trigger: "test")
        XCTAssertEqual(store.state, .available(7), "a hold of Shielded alone leaves the identity's state alone")

        held = [IdentityShieldedAccountStore.accountBase: ShieldedBalanceHold(reason: .pending, since: since)]
        coordinator.evaluateShieldedHolds(trigger: "test")
        XCTAssertEqual(store.state, .held(expected: nil))

        await waitUntil { sdk.readCalls.count == 2 }
        XCTAssertEqual(sdk.readCalls.count, 2, "the hold's start reads the identity's balance again")
        held = [:]
        // A completed pass ends a hold (precheck P1, second round).
        coordinator.evaluateShieldedHolds(trigger: "test", endsHolds: true)
        await waitUntil { sdk.readCalls.count == 3 }
        XCTAssertEqual(sdk.readCalls.count, 3, "the hold end reads the identity's balance again")
    }

    // Before sync binds, the stored identities decide: none active is no identity; an active one waits.
    func testStoredIdentitiesDecideBeforeSyncBinds() {
        for (local, expected): ([IdentityShieldedIdentityCandidate]?, IdentityShieldedState) in [
            ([], .noIdentity),
            ([candidate(1, index: 0, registered: false, main: true)], .noIdentity),
            ([candidate(1, index: 0, main: false)], .noIdentity),
            ([candidate(1, index: 0, main: true)], .unresolved),
            (nil, .unresolved),
        ] {
            let store = makeStore(FakeSDK())
            let coordinator = PlatformAddressSyncCoordinator(
                identityShieldedStore: store, notificationCenter: NotificationCenter(),
                identityShieldedScopeInputs: { _ in nil },
                localIdentityCandidates: { _ in local.map { (self.walletId, $0) } })
            coordinator.decideNoIdentityFromStoredIdentities(trigger: "test")
            XCTAssertEqual(store.state, expected, "\(String(describing: local))")
            XCTAssertNil(store.scope)
        }
    }

    // A refresh without scope inputs: the selected host wallet's stored identities decide, as at launch; without
    // them (a switch that may still hold the previous wallet) the store stays unresolved.
    func testARefreshWithoutInputsUsesOnlyTheSelectedHostWallet() {
        for (local, expected): ([IdentityShieldedIdentityCandidate]?, IdentityShieldedState) in [
            ([], .noIdentity), (nil, .unresolved), ([candidate(1, index: 0, main: true)], .unresolved),
        ] {
            let store = makeStore(FakeSDK())
            let coordinator = PlatformAddressSyncCoordinator(
                identityShieldedStore: store, notificationCenter: NotificationCenter(),
                identityShieldedScopeInputs: { _ in nil },
                localIdentityCandidates: { _ in local.map { (self.walletId, $0) } })
            coordinator.decideNoIdentityFromStoredIdentities(trigger: "local-state")
            coordinator.refreshIdentityShieldedScope(trigger: "identity-change")
            XCTAssertEqual(store.state, expected, "a refresh before the bind keeps the local decision")
        }
    }

    // A scope already decided is not overruled by stored identities.
    func testStoredIdentitiesNeverOverruleADecidedScope() {
        let store = makeStore(FakeSDK())
        let coordinator = PlatformAddressSyncCoordinator(
            identityShieldedStore: store, notificationCenter: NotificationCenter(),
            identityShieldedScopeInputs: { _ in self.inputs([self.candidate(1, index: 0, main: true)]) },
            localIdentityCandidates: { _ in (self.walletId, []) })
        coordinator.refreshIdentityShieldedScope(trigger: "test")
        coordinator.decideNoIdentityFromStoredIdentities(trigger: "test")
        XCTAssertEqual(store.scope, makeScope(identity: 1, index: 0))
    }

    // Missing inputs during a hold, then the same identity again: the store turns unresolved, then held again.
    func testTheSameScopeResolvedAgainDuringAHoldIsHeld() async {
        let store = makeStore(FakeSDK())
        let since = Date(timeIntervalSince1970: 1)
        let scope = ShieldedOwnershipScope(
            walletId: Data(repeating: 7, count: 32), network: "testnet", managerInstance: ObjectIdentifier(manager))
        var current: PlatformAddressSyncCoordinator.IdentityShieldedScopeInputs? =
            inputs([candidate(1, index: 0, main: true)])
        let coordinator = PlatformAddressSyncCoordinator(
            identityShieldedStore: store, notificationCenter: NotificationCenter(),
            identityShieldedScopeInputs: { _ in current },
            shieldedHoldReading: { _ in ShieldedHoldRead(
                scope: scope,
                held: [IdentityShieldedAccountStore.accountBase: ShieldedBalanceHold(reason: .pending, since: since)])
            },
            holdLog: { _ in })
        coordinator.refreshIdentityShieldedScope(trigger: "test")
        XCTAssertEqual(store.state, .held(expected: nil))

        current = nil
        coordinator.refreshIdentityShieldedScope(trigger: "test")
        XCTAssertEqual(store.state, .unresolved)
        XCTAssertNil(store.scope)

        current = inputs([candidate(1, index: 0, main: true)])
        coordinator.refreshIdentityShieldedScope(trigger: "test")
        XCTAssertEqual(store.state, .held(expected: nil))
        XCTAssertEqual(store.scope, makeScope(identity: 1, index: 0))
    }

    /// The coordinator hands the identity's store the figure it publishes for the identity's account:
    /// held with no amount before two passes, then the read made while held plus the figure.
    func testTheCoordinatorGivesTheStoreTheFigureItPublishes() async throws {
        let sdk = FakeSDK()
        sdk.readResults = Array(repeating: .success(.scannedThisSession(7)), count: 8)
        let store = makeStore(sdk)
        let account = IdentityShieldedAccountStore.accountBase
        let coordinator = PlatformAddressSyncCoordinator(
            identityShieldedStore: store, notificationCenter: NotificationCenter(),
            identityShieldedScopeInputs: { _ in self.inputs([self.candidate(1, index: 0, main: true)]) },
            shieldedHoldReading: { _ in
                ShieldedHoldRead(
                    scope: ShieldedOwnershipScope(
                        walletId: Data(repeating: 7, count: 32), network: "testnet",
                        managerInstance: ObjectIdentifier(self.manager)),
                    held: [account: ShieldedBalanceHold(
                        reason: .awaitingScan, since: Date(timeIntervalSince1970: 1), missingCredits: 5)])
            },
            holdLog: { _ in })
        coordinator.refreshIdentityShieldedScope(trigger: "test")
        await store.syncPassFinished()
        coordinator.evaluateShieldedHolds(trigger: "outcome")
        await waitUntil { sdk.readCalls.count == 2 }
        XCTAssertEqual(store.state, .held(expected: nil), "no figure before two passes")

        coordinator.shieldedPassCompleted()
        coordinator.shieldedPassCompleted()
        await waitUntil { store.state == .held(expected: 12) }
        XCTAssertEqual(store.state, .held(expected: 12))
    }

    /// History names a contact payment from its record only for the active identity's scope of the wallet read
    /// (the wiring of `paid:`).
    func testHistoryNamesFromTheRecordsOfTheActiveIdentityOfTheWalletItReads() throws {
        let suite = "IdentityShieldedAccountTests.records.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let records = ContactPaymentRecipientStore(defaults: defaults)
        let store = makeStore(FakeSDK())
        let coordinator = PlatformAddressSyncCoordinator(
            identityShieldedStore: store, notificationCenter: NotificationCenter(),
            identityShieldedScopeInputs: { _ in self.inputs([self.candidate(1, index: 0, main: true)]) },
            holdLog: { _ in })
        let address = Data(repeating: 0x43, count: 43)
        let alice = ContactPaymentRecipient(contactIdentityId: Data(repeating: 0xA1, count: 32), name: "alice")

        XCTAssertTrue(SwiftDashSDKWalletSource.historyContacts(
            walletId: walletId, contacts: [], coordinator: coordinator, store: records).isEmpty, "no scope yet")
        coordinator.refreshIdentityShieldedScope(trigger: "test")
        let scope = try XCTUnwrap(store.scope)
        records.record(address: address, recipient: alice, scope: scope)

        XCTAssertEqual(SwiftDashSDKWalletSource.historyContacts(
            walletId: walletId, contacts: [], coordinator: coordinator, store: records).mapValues(\.name),
            [address: "alice"])
        XCTAssertTrue(SwiftDashSDKWalletSource.historyContacts(
            walletId: Data(repeating: 8, count: 32), contacts: [], coordinator: coordinator, store: records).isEmpty,
            "another wallet's History")
    }

    func testAFailedHoldReadKeepsThePublishedHolds() async throws {
        let store = makeStore(FakeSDK())
        let since = Date(timeIntervalSince1970: 1)
        let scope = ShieldedOwnershipScope(
            walletId: Data(repeating: 7, count: 32), network: "testnet", managerInstance: ObjectIdentifier(manager))
        let identityAccount = IdentityShieldedAccountStore.accountBase
        var read = ShieldedHoldRead(
            scope: scope, held: [identityAccount: ShieldedBalanceHold(reason: .pending, since: since)])
        var lines: [String] = []
        let coordinator = PlatformAddressSyncCoordinator(
            identityShieldedStore: store, notificationCenter: NotificationCenter(),
            identityShieldedScopeInputs: { _ in self.inputs([self.candidate(1, index: 0, main: true)]) },
            shieldedHoldReading: { _ in read },
            holdLog: { lines.append($0) })
        coordinator.evaluateShieldedHolds(trigger: "test")
        XCTAssertTrue(coordinator.shieldedHolds.isHeld(IdentityShieldedAccountStore.accountBase))

        read = ShieldedHoldRead(
            scope: scope, held: [0: ShieldedBalanceHold(reason: .awaitingScan, since: since)], readFailed: true)
        coordinator.evaluateShieldedHolds(trigger: "test")

        XCTAssertEqual(
            coordinator.shieldedHolds.reason(of: IdentityShieldedAccountStore.accountBase), .pending,
            "a failed read never ends a hold")
        XCTAssertTrue(coordinator.shieldedHolds.isHeld(0), "a failed read holds every candidate")
        XCTAssertFalse(lines.contains { $0.hasPrefix("SHIELDED-HOLD end") })
        XCTAssertTrue(lines.contains("SHIELDED-HOLD read failed trigger=test"))
    }

    // Precheck P1, second round: a hold ends only at a completed pass, after its balance was applied; a trigger
    // without a pass (an outcome, a scope refresh, a finished preparation) never ends one.
    func testOnlyACompletedPassEndsAHold() async throws {
        let store = makeStore(FakeSDK())
        let since = Date(timeIntervalSince1970: 1)
        let scope = ShieldedOwnershipScope(
            walletId: Data(repeating: 7, count: 32), network: "testnet", managerInstance: ObjectIdentifier(manager))
        var held: [UInt32: ShieldedBalanceHold] = [0: ShieldedBalanceHold(reason: .awaitingScan, since: since)]
        var lines: [String] = []
        let coordinator = PlatformAddressSyncCoordinator(
            identityShieldedStore: store, notificationCenter: NotificationCenter(),
            identityShieldedScopeInputs: { _ in nil },
            shieldedHoldReading: { _ in ShieldedHoldRead(scope: scope, held: held) },
            holdLog: { lines.append($0) })
        coordinator.evaluateShieldedHolds(trigger: "outcome")
        XCTAssertTrue(coordinator.shieldedHolds.isHeld(0))

        held = [:]
        for trigger in ["outcome", "identity-prepared", "identity-change"] {
            coordinator.evaluateShieldedHolds(trigger: trigger)
            XCTAssertTrue(coordinator.shieldedHolds.isHeld(0), "\(trigger) ends no hold")
        }
        XCTAssertFalse(lines.contains { $0.hasPrefix("SHIELDED-HOLD end") })

        coordinator.shieldedPassCompleted()
        XCTAssertFalse(coordinator.shieldedHolds.isHeld(0), "the completed pass ends it")
        XCTAssertTrue(lines.contains { $0.hasPrefix("SHIELDED-HOLD end") })
    }

    // MARK: First pass after preparation (T72, AC-03)

    func testASuccessfulPreparationAsksForOnePassOncePerScope() async {
        let store = makeStore(FakeSDK())
        var requests = 0
        store.passRequest = { requests += 1 }

        store.setScope(scopeA)
        await store.preparation()
        await store.syncPassFinished()

        XCTAssertEqual(requests, 1, "once per scope, not again at the pass end")
        store.setScope(scopeB)
        await store.preparation()
        XCTAssertEqual(requests, 2)
    }

    func testARefusedPreparationAsksForNoPass() async {
        let sdk = FakeSDK()
        sdk.prepareError = FakeFailure()
        let store = makeStore(sdk)
        var requests = 0
        store.passRequest = { requests += 1 }

        store.setScope(scopeA)
        await store.preparation()

        XCTAssertEqual(requests, 0)
    }

    private func countingCoordinator(
        _ store: IdentityShieldedAccountStore, running: @escaping () -> Bool
    ) -> PlatformAddressSyncCoordinator {
        PlatformAddressSyncCoordinator(
            identityShieldedStore: store, notificationCenter: NotificationCenter(),
            identityShieldedScopeInputs: { _ in self.inputs([self.candidate(1, index: 0, main: true)]) },
            shieldedHoldReading: { _ in nil }, holdLog: { _ in },
            isShieldedPassRunning: { _ in running() })
    }

    func testAPassRunningWhenTheIdentityBecomesKnownIsNotCounted() async {
        let sdk = FakeSDK()
        sdk.readResults = [.success(.noHistory), .success(.scannedThisSession(3))]
        let store = makeStore(sdk)
        let coordinator = countingCoordinator(store, running: { true })

        coordinator.refreshIdentityShieldedScope(trigger: "identity-change")
        await coordinator.identityShieldedSyncPassFinished()
        XCTAssertEqual(coordinator.identityShieldedPassesSinceKnown, 0, "the pass already running is not counted")

        await coordinator.identityShieldedSyncPassFinished()
        XCTAssertEqual(coordinator.identityShieldedPassesSinceKnown, 1)
    }

    // T90 (EF6): the running pass is skipped however it ends; the next completed pass counts.
    func testARunningPassThatEndsAnyOtherWayIsStillTheOneSkipped() async {
        let ends: [PlatformAddressSyncCoordinator.ShieldedSyncEventFacts.Result] = [
            .init(success: false, skipped: false, cooldownSkip: false),
            .init(success: true, skipped: true, cooldownSkip: false),
            .init(success: true, skipped: false, cooldownSkip: true),
        ]
        for end in ends {
            let sdk = FakeSDK()
            sdk.readResults = [.success(.scannedThisSession(3))]
            let store = makeStore(sdk)
            let coordinator = countingCoordinator(store, running: { true })
            coordinator.refreshIdentityShieldedScope(trigger: "identity-change")

            coordinator.handleShieldedSyncEvent(.init(isCurrent: true, result: end), applyBalance: {})
            await coordinator.identityShieldedSyncPassFinished()

            XCTAssertEqual(coordinator.identityShieldedPassesSinceKnown, 1, "\(end)")
        }
    }

    func testARelaunchWithNoPassRunningCountsTheFirstPass() async {
        let sdk = FakeSDK()
        sdk.readResults = [.success(.scannedThisSession(3))]
        let store = makeStore(sdk)
        let coordinator = countingCoordinator(store, running: { false })

        coordinator.refreshIdentityShieldedScope(trigger: "sync-start")
        await coordinator.identityShieldedSyncPassFinished()

        XCTAssertEqual(coordinator.identityShieldedPassesSinceKnown, 1)
    }

    private func waitUntil(_ condition: () -> Bool) async {
        for _ in 0..<400 where !condition() { try? await Task.sleep(nanoseconds: 5_000_000) }
    }

    // AC-05: «Set as Main Identity» ends in the registration-status notification; the scope follows it.
    func testTheRegistrationStatusNotificationMovesTheScopeToTheNewMainIdentity() async {
        let center = NotificationCenter()
        let store = makeStore(FakeSDK())
        var current: PlatformAddressSyncCoordinator.IdentityShieldedScopeInputs? =
            inputs([candidate(1, index: 0, main: true), candidate(2, index: 1, main: false)])
        let coordinator = PlatformAddressSyncCoordinator(
            identityShieldedStore: store, notificationCenter: center, identityShieldedScopeInputs: { _ in current })
        center.post(name: .DWDashPayRegistrationStatusUpdated, object: nil)
        await waitUntil { store.scope != nil }
        XCTAssertEqual(store.scope, makeScope(identity: 1, index: 0))

        current = inputs([candidate(1, index: 0, main: false), candidate(2, index: 1, main: true)])
        center.post(name: .DWDashPayRegistrationStatusUpdated, object: nil)
        await waitUntil { store.scope == self.makeScope(identity: 2, index: 1) }
        XCTAssertEqual(store.scope, makeScope(identity: 2, index: 1))
        XCTAssertEqual(store.state, .syncing)
        withExtendedLifetime(coordinator) {}
    }

    func testTheWalletChangeNotificationWithoutAScopeToHoldDropsTheScope() async {
        let center = NotificationCenter()
        let store = makeStore(FakeSDK())
        var current: PlatformAddressSyncCoordinator.IdentityShieldedScopeInputs? =
            inputs([candidate(1, index: 0, main: true)])
        let coordinator = PlatformAddressSyncCoordinator(
            identityShieldedStore: store, notificationCenter: center, identityShieldedScopeInputs: { _ in current })
        center.post(name: SwiftDashSDKWalletState.activeWalletDidChangeNotification, object: nil)
        await waitUntil { store.scope != nil }
        XCTAssertNotNil(store.scope)

        current = nil
        center.post(name: SwiftDashSDKWalletState.activeWalletDidChangeNotification, object: nil)
        await waitUntil { store.scope == nil }
        XCTAssertNil(store.scope)
        XCTAssertEqual(store.state, .unresolved)
        XCTAssertEqual(coordinator.identityShieldedAccounts(ofWallet: walletId), [])
    }

    func testTheLiveInputsNeedTheSelectedWalletOnItsNetworkWithTheHostsManager() {
        final class Manager {}
        let bound = Manager()
        let candidates = [candidate(1, index: 0, main: true)]
        func read(
            manager: AnyObject? = bound, host: AnyObject? = bound, walletId: Data? = Data(repeating: 7, count: 32),
            network: Network? = .testnet, selected: Bool = true,
            candidates: [IdentityShieldedIdentityCandidate]? = candidates
        ) -> PlatformAddressSyncCoordinator.IdentityShieldedScopeInputs? {
            PlatformAddressSyncCoordinator.identityShieldedScopeInputs(
                managers: (bound: manager, host: host), walletId: walletId, network: network,
                isSelected: { _, _ in selected }, candidates: { _, _ in candidates })
        }
        let all = read()
        XCTAssertEqual(all?.walletId, walletId)
        XCTAssertEqual(all?.network, IdentityShieldedScope.networkKey(.testnet))
        XCTAssertEqual(all?.managerInstance, ObjectIdentifier(bound))
        XCTAssertEqual(all?.candidates, candidates)
        XCTAssertNil(read(manager: nil), "no bound manager")
        XCTAssertNil(read(host: Manager()), "a manager that is not the host's")
        XCTAssertNil(read(walletId: nil), "no bound wallet")
        XCTAssertNil(read(network: nil), "no running network")
        XCTAssertNil(read(selected: false), "not the selected wallet on that network")
        XCTAssertNil(read(candidates: nil), "the wallet's identities cannot be read")
        var asked: (Data, Network)?
        _ = PlatformAddressSyncCoordinator.identityShieldedScopeInputs(
            managers: (bound: bound, host: bound), walletId: walletId, network: .testnet,
            isSelected: { _, _ in true }, candidates: { asked = ($0, $1); return candidates })
        XCTAssertEqual(asked?.0, walletId, "the candidates are the scope's own wallet's")
        XCTAssertEqual(asked?.1, .testnet)
    }

    // MARK: - Sync passes reach the identity's read

    // A shielded sync event reaches the identity's read only for the selected wallet's completed pass.
    func testASyncEventIsACompletedPassOnlyForTheSelectedWalletsSuccessfulScan() {
        typealias Facts = PlatformAddressSyncCoordinator.ShieldedSyncEventFacts
        let completed = Facts(isCurrent: true, result: .init(success: true, skipped: false, cooldownSkip: false))
        XCTAssertEqual(PlatformAddressSyncCoordinator.routing(of: completed), .completedPass)
        XCTAssertEqual(PlatformAddressSyncCoordinator.routing(
            of: Facts(isCurrent: false, result: completed.result)), .ignore, "another manager, wallet or network")
        XCTAssertEqual(PlatformAddressSyncCoordinator.routing(of: Facts(isCurrent: true, result: nil)), .ignore,
                       "no result for this wallet")
        XCTAssertEqual(PlatformAddressSyncCoordinator.routing(
            of: Facts(isCurrent: true, result: .init(success: false, skipped: false, cooldownSkip: false))),
                       .failedPass)
        XCTAssertEqual(PlatformAddressSyncCoordinator.routing(
            of: Facts(isCurrent: true, result: .init(success: true, skipped: true, cooldownSkip: false))), .ignore)
        XCTAssertEqual(PlatformAddressSyncCoordinator.routing(
            of: Facts(isCurrent: true, result: .init(success: true, skipped: false, cooldownSkip: true))), .ignore)
    }

    func testACompletedPassReadsTheIdentitysBalance() async {
        let sdk = FakeSDK()
        sdk.readResults = [.success(.scannedThisSession(21))]
        let store = makeStore(sdk)
        let coordinator = makeCoordinator(store)
        coordinator.updateIdentityShieldedScope(walletId: walletId, network: "testnet",
                                                candidates: [candidate(1, index: 0, main: true)],
                                                managerInstance: ObjectIdentifier(manager))
        let before = coordinator.shieldedPassCount
        coordinator.shieldedPassCompleted()
        await waitUntil { store.state == .available(21) }
        XCTAssertEqual(store.state, .available(21))
        XCTAssertEqual(coordinator.shieldedPassCount, before + 1)
    }

    // An event's facts and the handler, driven together: only the coordinator's own pass reads the balance.
    func testASyncEventOfTheCoordinatorsOwnWalletReadsTheBalanceAndAForeignOneDoesNot() async {
        final class Manager {}
        let bound = Manager()
        let sdk = FakeSDK()
        sdk.readResults = [.success(.scannedThisSession(13))]
        let store = makeStore(sdk)
        let coordinator = makeCoordinator(store)
        coordinator.updateIdentityShieldedScope(walletId: walletId, network: "testnet",
                                                candidates: [candidate(1, index: 0, main: true)],
                                                managerInstance: ObjectIdentifier(manager))
        let scanned = PlatformAddressSyncCoordinator.ShieldedSyncEventFacts.Result(
            success: true, skipped: false, cooldownSkip: false)
        let failed = PlatformAddressSyncCoordinator.ShieldedSyncEventFacts.Result(
            success: false, skipped: false, cooldownSkip: false)
        func facts(
            event: AnyObject, network: Network? = .testnet, selected: Bool = true,
            result: PlatformAddressSyncCoordinator.ShieldedSyncEventFacts.Result? = nil
        ) -> PlatformAddressSyncCoordinator.ShieldedSyncEventFacts {
            PlatformAddressSyncCoordinator.syncEventFacts(
                managers: (bound: bound, event: event), walletId: walletId, network: network,
                isSelected: { _, _ in selected }, result: result ?? scanned)
        }
        var applied = 0
        let before = coordinator.shieldedPassCount
        let notRead = [
            facts(event: Manager()), facts(event: bound, network: nil), facts(event: bound, selected: false),
            facts(event: bound, result: failed),
        ]
        for foreign in notRead {
            coordinator.handleShieldedSyncEvent(foreign, applyBalance: { applied += 1 })
        }
        for _ in 0..<50 { await Task.yield() }
        XCTAssertEqual(applied, 0)
        XCTAssertEqual(coordinator.shieldedPassCount, before, "a foreign event or a failed pass counts no pass")
        XCTAssertEqual(store.state, .syncing)

        coordinator.handleShieldedSyncEvent(facts(event: bound), applyBalance: { applied += 1 })
        await waitUntil { store.state == .available(13) }
        XCTAssertEqual(applied, 1)
        XCTAssertEqual(coordinator.shieldedPassCount, before + 1)
        XCTAssertEqual(store.state, .available(13))
    }

    // MARK: - History follows the scope

    // History reloads when the scope changes or the balance turns available, once each.
    func testHistoryReloadsOnAScopeChangeAndWhenTheBalanceTurnsAvailable() async {
        let sdk = FakeSDK()
        let store = makeStore(sdk)
        var reloads = 0
        let subscription = HomeViewModel.historyReloads(for: store).sink { reloads += 1 }
        XCTAssertEqual(reloads, 0, "subscribing alone reloads nothing")
        store.setScope(scopeA)
        XCTAssertEqual(reloads, 1)
        sdk.readResults = [.success(.scannedThisSession(1)), .success(.scannedThisSession(2)),
                           .success(.noHistory), .success(.scannedThisSession(3))]
        await store.syncPassFinished()
        XCTAssertEqual(reloads, 2, "turned available")
        await store.syncPassFinished()
        XCTAssertEqual(reloads, 2, "still available")
        await store.syncPassFinished()
        await store.syncPassFinished()
        XCTAssertEqual(reloads, 3, "available again after syncing")
        store.setScope(nil)
        XCTAssertEqual(reloads, 4)
        subscription.cancel()
    }

    func testHistoryPairsWithTheActiveAndTheWalletsIdentityAccountsOfItsOwnWallet() {
        let store = makeStore(FakeSDK())
        let coordinator = makeCoordinator(store)
        coordinator.updateIdentityShieldedScope(
            walletId: walletId, network: "testnet",
            candidates: [candidate(1, index: 0, main: false), candidate(2, index: 1, main: true)],
            managerInstance: ObjectIdentifier(manager))
        let base = IdentityShieldedAccountStore.accountBase
        let own = SwiftDashSDKWalletSource.historyIdentityAccounts(walletId: walletId, coordinator: coordinator)
        XCTAssertEqual(own.active, base + 1)
        XCTAssertEqual(own.wallet, [base, base + 1])
        let other = SwiftDashSDKWalletSource.historyIdentityAccounts(
            walletId: Data(repeating: 8, count: 32), coordinator: coordinator)
        XCTAssertEqual(other.wallet, [])
        XCTAssertNil(other.active, "another wallet's read never asks this wallet's active identity")
    }

    /// While the identity is not decided (launch, a stop, a network switch), History pairs with no active account.
    func testHistoryPairsWithNoActiveAccountWhileTheIdentityIsUnresolved() {
        let store = makeStore(FakeSDK())
        let coordinator = makeCoordinator(store)
        coordinator.updateIdentityShieldedScope(
            walletId: walletId, network: "testnet", candidates: [candidate(2, index: 1, main: true)],
            managerInstance: ObjectIdentifier(manager))
        store.markUnresolved()
        let unresolved = SwiftDashSDKWalletSource.historyIdentityAccounts(walletId: walletId, coordinator: coordinator)
        XCTAssertNil(unresolved.active)
        XCTAssertEqual(unresolved.identity, .syncing, "the profiles show Identity Shielded syncing")
    }

    /// The contacts' profiles take the active identity from History's read: its account once decided, no identity
    /// once the wallet is decided to have none, syncing while not decided or decided only for another wallet
    /// (owner, 2026-12-22).
    func testHistorysReadGivesTheProfilesSyncingOnlyWhileTheIdentityIsNotDecided() {
        let store = makeStore(FakeSDK())
        let coordinator = makeCoordinator(store)
        let read = { (wallet: Data) in
            SwiftDashSDKWalletSource.historyIdentityAccounts(walletId: wallet, coordinator: coordinator).identity
        }
        XCTAssertEqual(read(walletId), .syncing, "nothing decided yet")
        store.setScope(nil, noIdentityWallet: walletId)
        XCTAssertEqual(read(walletId), .noIdentity)
        coordinator.updateIdentityShieldedScope(
            walletId: walletId, network: "testnet", candidates: [candidate(2, index: 1, main: true)],
            managerInstance: ObjectIdentifier(manager))
        XCTAssertEqual(read(walletId), .decided(account: IdentityShieldedAccountStore.accountBase + 1))
        XCTAssertEqual(read(Data(repeating: 8, count: 32)), .syncing, "another wallet's identity is not this one's")
        store.markUnresolved()
        XCTAssertEqual(read(walletId), .syncing)
    }

    /// A "no identity" verdict belongs to the wallet it was decided for: read for another wallet it is syncing, as is
    /// one decided with no wallet named; deciding none for another wallet moves it there (owner, 2026-12-22).
    func testANoIdentityVerdictIsOnlyTheWalletsItWasDecidedFor() {
        let store = makeStore(FakeSDK())
        let coordinator = makeCoordinator(store)
        let walletB = Data(repeating: 8, count: 32)
        let read = { (wallet: Data) in
            SwiftDashSDKWalletSource.historyIdentityAccounts(walletId: wallet, coordinator: coordinator).identity
        }
        store.setScope(nil, noIdentityWallet: walletId)
        XCTAssertEqual(read(walletId), .noIdentity)
        XCTAssertEqual(read(walletB), .syncing, "wallet A's verdict is not wallet B's")
        store.setScope(nil, noIdentityWallet: walletB)
        XCTAssertEqual(read(walletB), .noIdentity)
        XCTAssertEqual(read(walletId), .syncing)
        store.markUnresolved()
        XCTAssertNil(store.noIdentityWalletId, "an unresolved store holds no wallet's verdict")
        store.setScope(nil)
        XCTAssertEqual(read(walletId), .syncing, "none decided for no wallet is no wallet's verdict")
    }

    /// Every path of the sync owner that decides none names the wallet: the scope inputs' wallet without an active
    /// identity, and the selected host wallet whose stored identities decide before sync binds.
    func testEveryNoIdentityDecisionOfTheSyncOwnerNamesItsWallet() {
        let fromInputs = makeStore(FakeSDK())
        PlatformAddressSyncCoordinator(
            identityShieldedStore: fromInputs, notificationCenter: NotificationCenter(),
            identityShieldedScopeInputs: { _ in self.inputs([self.candidate(1, index: 0, main: false)]) },
            localIdentityCandidates: { _ in nil })
            .refreshIdentityShieldedScope(trigger: "test")
        XCTAssertEqual(fromInputs.state, .noIdentity)
        XCTAssertEqual(fromInputs.noIdentityWalletId, walletId)

        let walletB = Data(repeating: 8, count: 32)
        let fromStored = makeStore(FakeSDK())
        let coordinator = PlatformAddressSyncCoordinator(
            identityShieldedStore: fromStored, notificationCenter: NotificationCenter(),
            identityShieldedScopeInputs: { _ in nil }, localIdentityCandidates: { _ in (walletB, []) })
        coordinator.decideNoIdentityFromStoredIdentities(trigger: "local-state")
        XCTAssertEqual(fromStored.state, .noIdentity)
        XCTAssertEqual(fromStored.noIdentityWalletId, walletB)
        XCTAssertNil(coordinator.identityShieldedWalletAccounts, "stored identities record no wallet accounts")

        // The same verdict for another wallet is a new decision: it moves to that wallet.
        coordinator.updateIdentityShieldedScope(walletId: walletId, network: "testnet", candidates: [],
                                                managerInstance: ObjectIdentifier(manager))
        XCTAssertEqual(fromStored.noIdentityWalletId, walletId)
    }

    /// History's pass hands the contacts' profiles its rows with the active account the same read paired them with
    /// (pay-contact-from-profile AC-09): the active identity's account, and none once it is not decided.
    func testHistorysPassReturnsItsRowsWithTheActiveAccountItRead() throws {
        let store = makeStore(FakeSDK())
        let coordinator = makeCoordinator(store)
        coordinator.updateIdentityShieldedScope(
            walletId: walletId, network: "testnet", candidates: [candidate(2, index: 1, main: true)],
            managerInstance: ObjectIdentifier(manager))
        let base = IdentityShieldedAccountStore.accountBase
        let container = try ShieldedWithdrawalHistoryFixture.makeContainer()
        let context = ModelContext(container)
        context.insert(PersistentShieldedActivity(
            walletId: walletId, accountIndex: base + 1, entryId: Data(repeating: 1, count: 32),
            kindTag: ShieldedActivityItem.Kind.sent.rawValue, direction: 1,
            status: ShieldedActivityItem.Status.pending.rawValue, amount: 1_000_000_000, fee: 114_140_000,
            hasFee: true, blockHeight: 0, hasBlockHeight: false, createdAtMs: 1_800_000_000_000, identityId: Data(),
            counterparty: Data(repeating: 0x17, count: 43), memo: Data(), noteCmxs: Data(repeating: 1, count: 32),
            spentNullifiers: Data()))
        try context.save()

        let pass = SwiftDashSDKWalletSource.fetchShieldedActivityPass(
            container: container, walletId: walletId, coordinator: coordinator)
        XCTAssertEqual(pass.identity, .decided(account: base + 1))
        XCTAssertEqual(pass.items.map(\.entryId), [Data(repeating: 1, count: 32)])

        store.markUnresolved()
        let unresolved = SwiftDashSDKWalletSource.fetchShieldedActivityPass(
            container: container, walletId: walletId, coordinator: coordinator)
        XCTAssertEqual(unresolved.identity, .syncing)
        XCTAssertEqual(unresolved.items.map(\.entryId), [Data(repeating: 1, count: 32)])
    }

    // AC-13: History reads again at each event that can answer an ownership question it could not answer, and a
    // completed pass, which answers nothing by itself, reads again only when its recheck ended a hold.
    func testHistoryReloadsWhenAnUnansweredOwnershipQuestionCanBeAnswered() async {
        final class Unbound: ShieldedAddressOwnershipSDKCalling {
            var answer: Bool?
            private(set) var calls = 0

            func isOwn(scope: ShieldedOwnershipScope, account: UInt32, address: Data) throws -> Bool? {
                calls += 1
                return answer
            }
        }
        let store = makeStore(FakeSDK())
        let ownership = Unbound()
        let cache = ShieldedAddressOwnership(sdk: ownership)
        let passes = CurrentValueSubject<Int, Never>(0)
        let binds = CurrentValueSubject<Int, Never>(0)
        let accounts = CurrentValueSubject<IdentityShieldedWalletAccounts?, Never>(nil)
        let scope = ShieldedOwnershipScope(walletId: walletId, network: "testnet",
                                           managerInstance: ObjectIdentifier(manager))
        var reloads = 0
        let subscription = HomeViewModel.ownershipReloads(
            store: store,
            events: HomeViewModel.OwnershipEvents(
                passes: passes.eraseToAnyPublisher(), binds: binds.eraseToAnyPublisher(),
                walletAccounts: accounts.eraseToAnyPublisher()),
            cache: cache, liveScope: { _ in scope }
        ).sink { reloads += 1 }
        let question = ShieldedOwnTransferPairing.OwnershipQuestion(
            account: IdentityShieldedAccountStore.accountBase, address: Data(repeating: 1, count: 43))
        XCTAssertEqual(cache.answer([question], scope: scope), [:], "the account is not bound yet")
        XCTAssertEqual(reloads, 0, "subscribing alone reloads nothing")

        for pass in 1...10 { passes.send(pass) }
        XCTAssertEqual(reloads, 0, "a pass that answers nothing reads nothing again")
        XCTAssertEqual(ownership.calls, 11, "one recheck call per pass")
        ownership.answer = true
        passes.send(11)
        XCTAssertEqual(reloads, 1, "the recheck answered: History reads again")
        passes.send(12)
        XCTAssertEqual(reloads, 1)
        XCTAssertEqual(ownership.calls, 12, "nothing held: a pass asks nothing")

        let other = ShieldedOwnTransferPairing.OwnershipQuestion(
            account: IdentityShieldedAccountStore.accountBase + 1, address: Data(repeating: 2, count: 43))
        ownership.answer = nil
        _ = cache.answer([other], scope: scope)
        binds.send(1)
        XCTAssertEqual(reloads, 2, "the shielded wallet was bound")
        XCTAssertFalse(cache.hasUnanswered, "a bind asks again what was held")

        _ = cache.answer([other], scope: scope)
        store.setScope(scopeA)
        XCTAssertEqual(reloads, 3, "the scope changed")
        XCTAssertFalse(cache.hasUnanswered)

        _ = cache.answer([other], scope: scope)
        accounts.send(IdentityShieldedWalletAccounts(walletId: walletId, accounts: [1]))
        XCTAssertEqual(reloads, 4, "the wallet's identity accounts changed")
        XCTAssertFalse(cache.hasUnanswered)
        accounts.send(IdentityShieldedWalletAccounts(walletId: walletId, accounts: [1]))
        XCTAssertEqual(reloads, 4)
        subscription.cancel()
    }

    // AC-13: accounts published and a bind made before History subscribed answer as much as later ones: the cache asks
    // again and History reads again at subscription.
    func testEventsPublishedBeforeHistorySubscribedAskAgain() async {
        final class Answering: ShieldedAddressOwnershipSDKCalling {
            var answer: Bool?
            func isOwn(scope: ShieldedOwnershipScope, account: UInt32, address: Data) throws -> Bool? { answer }
        }
        let scope = ShieldedOwnershipScope(walletId: walletId, network: "testnet",
                                           managerInstance: ObjectIdentifier(manager))
        let question = ShieldedOwnTransferPairing.OwnershipQuestion(
            account: IdentityShieldedAccountStore.accountBase, address: Data(repeating: 1, count: 43))
        let early: [(name: String, binds: Int, accounts: IdentityShieldedWalletAccounts?)] = [
            ("accounts", 0, IdentityShieldedWalletAccounts(walletId: walletId, accounts: [1])),
            ("bind", 1, nil),
        ]
        for event in early {
            let ownership = Answering()
            let cache = ShieldedAddressOwnership(sdk: ownership)
            _ = cache.answer([question], scope: scope)
            XCTAssertTrue(cache.hasUnanswered, event.name)
            var reloads = 0
            let subscription = HomeViewModel.ownershipReloads(
                store: makeStore(FakeSDK()),
                events: HomeViewModel.OwnershipEvents(
                    passes: CurrentValueSubject<Int, Never>(0).eraseToAnyPublisher(),
                    binds: CurrentValueSubject<Int, Never>(event.binds).eraseToAnyPublisher(),
                    walletAccounts: CurrentValueSubject(event.accounts).eraseToAnyPublisher()),
                cache: cache, liveScope: { _ in scope }
            ).sink { reloads += 1 }
            XCTAssertEqual(reloads, 1, "\(event.name) published before History subscribed")
            XCTAssertFalse(cache.hasUnanswered, "\(event.name): the cache asks again")
            subscription.cancel()
        }
    }

    // MARK: - Scope edges: a pass before the identity, a main change, a network switch, a wipe

    // Edge: a pass that finishes before the identity is known reads nothing.
    func testSyncPassBeforeIdentityKnownDoesNotRead() async {
        let sdk = FakeSDK()
        let store = makeStore(sdk)
        let coordinator = makeCoordinator(store)
        await coordinator.identityShieldedSyncPassFinished()
        XCTAssertTrue(sdk.readCalls.isEmpty)
        XCTAssertTrue(sdk.prepareCalls.isEmpty)
        XCTAssertEqual(store.state, .unresolved)
    }

    // AC-05: another identity becomes main -> syncing for the new one, old read dropped.
    func testMainIdentityChangeResetsToSyncingForTheNewIdentity() async {
        let sdk = FakeSDK()
        sdk.readResults = [.success(.scannedThisSession(5))]
        let store = makeStore(sdk)
        let coordinator = makeCoordinator(store)
        let manager = ObjectIdentifier(self.manager)
        coordinator.updateIdentityShieldedScope(walletId: walletId, network: "testnet",
                                                candidates: [candidate(1, index: 0, main: true),
                                                             candidate(2, index: 1, main: false)],
                                                managerInstance: manager)
        await coordinator.identityShieldedSyncPassFinished()
        XCTAssertEqual(store.state, .available(5))
        coordinator.updateIdentityShieldedScope(walletId: walletId, network: "testnet",
                                                candidates: [candidate(1, index: 0, main: false),
                                                             candidate(2, index: 1, main: true)],
                                                managerInstance: manager)
        XCTAssertEqual(store.state, .syncing)
        XCTAssertEqual(store.scope, makeScope(identity: 2, index: 1))
        XCTAssertEqual(store.accountIndex, IdentityShieldedAccountStore.accountBase + 1)
    }

    // Edge: switching network is a new scope; the other network's read is never shown.
    func testNetworkSwitchPreparationDropsTheScope() async {
        let sdk = FakeSDK()
        sdk.readResults = [.success(.scannedThisSession(5))]
        let store = makeStore(sdk)
        let coordinator = makeCoordinator(store)
        coordinator.updateIdentityShieldedScope(walletId: walletId, network: "testnet",
                                                candidates: [candidate(1, index: 0, main: true)],
                                                managerInstance: ObjectIdentifier(manager))
        await coordinator.identityShieldedSyncPassFinished()
        coordinator.prepareForNetworkSwitch()
        XCTAssertEqual(store.state, .unresolved)
        XCTAssertNil(store.scope)
    }

    // Edge: wipe during a read -> scope nil, the late read is dropped.
    func testWipeResetDuringReadDropsLateResult() async {
        let sdk = FakeSDK()
        sdk.holdReads = true
        sdk.readResults = [.success(.scannedThisSession(5))]
        let store = makeStore(sdk)
        let coordinator = makeCoordinator(store)
        coordinator.updateIdentityShieldedScope(walletId: walletId, network: "testnet",
                                                candidates: [candidate(1, index: 0, main: true)],
                                                managerInstance: ObjectIdentifier(manager))
        let pass = Task { await coordinator.identityShieldedSyncPassFinished() }
        while !sdk.readIsHeld { await Task.yield() }
        coordinator.resetIdentityShieldedScopeForWipe()
        sdk.releaseHeldRead()
        await pass.value
        XCTAssertEqual(store.state, .unresolved)
        XCTAssertNil(store.scope)
    }

    // MARK: - The active identity is the one the app resolves as main

    // «active identity — the wallet's main DashPay identity, the one More, contacts and the
    // username belong to» (CONTEXT.md). The scope must use the same pick as
    // DWCurrentUserIdentityInfo, so one shared resolution, not a second copy.

    private let idA = Data(repeating: 0xA1, count: 32)
    private let idB = Data(repeating: 0xB2, count: 32)
    private let idC = Data(repeating: 0xC3, count: 32)

    func testTheStoredMainPickWinsWhenItNamesOneOfTheWalletsIdentities() {
        let main = DWCurrentUserIdentityInfo.resolveMainIdentityId(
            identities: [(idA, 0), (idB, 1)], mainPick: idB, pinnedIndex: 0)
        XCTAssertEqual(main, idB)
    }

    func testWithoutAStoredPickTheIdentityAtThePinnedIndexIsMain() {
        // One identity, «Set as Main Identity» never tapped: it is still the active identity.
        let main = DWCurrentUserIdentityInfo.resolveMainIdentityId(
            identities: [(idB, 1), (idA, 0)], mainPick: nil, pinnedIndex: 0)
        XCTAssertEqual(main, idA)
    }

    func testAStalePickFallsBackToThePinnedIndex() {
        let main = DWCurrentUserIdentityInfo.resolveMainIdentityId(
            identities: [(idA, 0), (idB, 1)], mainPick: idC, pinnedIndex: 0)
        XCTAssertEqual(main, idA)
    }

    func testWithoutThePinnedIndexTheLowestIndexIsMain() {
        let main = DWCurrentUserIdentityInfo.resolveMainIdentityId(
            identities: [(idC, 5), (idB, 2)], mainPick: nil, pinnedIndex: 0)
        XCTAssertEqual(main, idB)
    }

    func testNoIdentitiesResolveNoMain() {
        XCTAssertNil(DWCurrentUserIdentityInfo.resolveMainIdentityId(identities: [], mainPick: idA, pinnedIndex: 0))
    }
}
