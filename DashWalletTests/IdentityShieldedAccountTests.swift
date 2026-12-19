import Combine
@testable import dashpay
import SwiftDashSDK
import XCTest

@MainActor
final class IdentityShieldedAccountTests: XCTestCase {
    private final class ManagerToken {}

    private struct FakeFailure: Error {}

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

    func testInitialStateIsNoIdentity() {
        XCTAssertEqual(makeStore(FakeSDK()).state, .noIdentity)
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
        let states: [IdentityShieldedState] = [.noIdentity, .syncing, .unknown, .available(1), .held(expected: 1)]
        for state in states {
            switch state {
            case .noIdentity, .syncing, .unknown, .available, .held: break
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
        XCTAssertEqual(DWIdentityRegistrationCoordinator.creatingSlot(for: .createIdentity), 0)
        XCTAssertEqual(DWIdentityRegistrationCoordinator.creatingSlot(for: .purchase(existingIdentityId: nil)), 0,
                       "a purchase without an identity creates one")
        XCTAssertNil(DWIdentityRegistrationCoordinator.creatingSlot(for: .purchase(existingIdentityId: existing)),
                     "a purchase by an existing identity creates none: the main identity stays in scope")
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
        XCTAssertEqual(store.state, .syncing, "never the amount read before")

        await store.syncPassFinished()
        XCTAssertEqual(store.state, .syncing, "a pass that reads while held shows no amount")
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
        XCTAssertEqual(store.state, .syncing, "never the amount read before the transfer")
        await waitUntil { store.state == .held(expected: 11_600) }
        XCTAssertEqual(store.state, .held(expected: 11_600))
        XCTAssertEqual(sdk.readCalls.count, 2, "the hold's start read once, without waiting for another pass")

        store.setHeld(true, missingCredits: 0)
        XCTAssertEqual(store.state, .syncing, "the read from before the change was found does not count it")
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
        XCTAssertEqual(store.state, .syncing)

        store.setHeld(true, missingCredits: 600)
        XCTAssertEqual(store.state, .syncing, "the held read is from before the note was seen spent")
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
        XCTAssertEqual(store.state, .syncing, "the read started before the figure is dropped")

        await store.syncPassFinished()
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

    /// A held read that is no balance leaves no older figure to come back.
    func testAHeldReadThatIsNoBalanceBringsNoOlderFigureBack() async {
        for answer: Result<IdentityShieldedBalanceReading, Error> in [
            .failure(CancellationError()), .success(.restored), .success(.noHistory),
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

            XCTAssertEqual(store.state, .syncing, "\(answer)")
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
        XCTAssertEqual(store.state, .syncing, "a new hold starts with no read")

        store.setScope(scopeB)
        store.setHeld(true, missingCredits: 600)
        XCTAssertEqual(store.state, .syncing, "a new scope starts with no read")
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
        XCTAssertEqual(store.state, .syncing)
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
        XCTAssertEqual(store.state, .syncing)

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
        XCTAssertEqual(store.state, .syncing)

        await waitUntil { sdk.readCalls.count == 2 }
        XCTAssertEqual(sdk.readCalls.count, 2, "the hold's start reads the identity's balance again")
        held = [:]
        // A completed pass ends a hold (precheck P1, second round).
        coordinator.evaluateShieldedHolds(trigger: "test", endsHolds: true)
        await waitUntil { sdk.readCalls.count == 3 }
        XCTAssertEqual(sdk.readCalls.count, 3, "the hold end reads the identity's balance again")
    }

    /// The coordinator hands the identity's store the figure it publishes for the identity's account:
    /// none before two passes, then the read made while held plus the figure.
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
        XCTAssertEqual(store.state, .syncing, "no figure before two passes")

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
        XCTAssertEqual(store.state, .noIdentity)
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
                isSelected: { _, _ in selected }, candidates: { candidates })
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

    /// The profiles' shielded rows are cleared on every scope change and only then (pay-contact-from-profile
    /// ADR-0001): a balance turning available is the same scope.
    func testTheContactPaymentsAreClearedOnEveryScopeChangeOnly() async {
        let sdk = FakeSDK()
        let store = makeStore(sdk)
        var changes = 0
        let subscription = HomeViewModel.scopeChanges(of: store).sink { changes += 1 }
        store.setScope(scopeA)
        XCTAssertEqual(changes, 1)
        sdk.readResults = [.success(.scannedThisSession(1))]
        await store.syncPassFinished()
        XCTAssertEqual(changes, 1, "the same scope turned available")
        store.setScope(nil)
        XCTAssertEqual(changes, 2)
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
        XCTAssertEqual(store.state, .noIdentity)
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
        XCTAssertEqual(store.state, .noIdentity)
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
        XCTAssertEqual(store.state, .noIdentity)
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
