//
//  SwiftDashSDKCoreLifecycleTests.swift
//  DashWalletTests
//
//  Regression coverage for SDK lifecycle and freshness policies.
//

import XCTest
import SwiftDashSDK
@testable import dashpay

private enum CoreLifecycleTestError: Error {
    case start
}

@MainActor
final class SwiftDashSDKCoreLifecycleTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 10_000)

    /// The Core → Shielded pool fee is the shielded fee plus the asset-lock
    /// base cost, whatever protocol version produced the shielded fee.
    func testPoolFeeAddsTheAssetLockBaseCost() {
        typealias Policy = CoreToShieldedAmountPolicy
        XCTAssertEqual(Policy.poolFeeCredits(addingBaseCostTo: 162_851_200), 162_851_200 + Policy.assetLockBaseCostCredits)
        XCTAssertEqual(Policy.poolFeeCredits(addingBaseCostTo: 114_140_000), 114_140_000 + Policy.assetLockBaseCostCredits)
    }

    /// No estimate, or a sum that overflows, gives no fee: callers fail closed.
    func testPoolFeeIsNilWithoutAnEstimateOrOnOverflow() {
        XCTAssertNil(CoreToShieldedAmountPolicy.poolFeeCredits(addingBaseCostTo: nil))
        XCTAssertNil(CoreToShieldedAmountPolicy.poolFeeCredits(addingBaseCostTo: UInt64.max))
    }

    func testNameEndpointFailureDoesNotBlockAdoptingDiscoveredIdentity() async throws {
        let id = Data([1])
        var adopted = false
        let outcome = try await SameSeedIdentityRecoveryPipeline.run(
            localIdentityIds: { [id] }, discover: { XCTFail("Already discovered"); return [] },
            refreshNames: { _ in throw NSError(domain: "test", code: 1) },
            adopt: { adopted = true; return true })
        XCTAssertTrue(adopted)
        XCTAssertTrue(outcome.adopted)
        XCTAssertTrue(outcome.identitiesPersisted)
    }

    func testRestartRunsExactlyStopThenStartAndResetsBusyState() async throws {
        var events: [String] = []
        var restartingStates: [Bool] = []

        try await CoreSPVRestartOperation.run(
            setRestarting: { restartingStates.append($0) },
            stop: { events.append("stop") },
            networkSwitchPrepared: { false },
            start: { events.append("start") })

        XCTAssertEqual(events, ["stop", "start"])
        XCTAssertEqual(restartingStates, [true, false])
    }

    /// A network switch prepared while the restart's stop was awaited owns the
    /// next start: the restart throws instead of starting the outgoing network.
    func testRestartDoesNotStartAfterANetworkSwitchWasPreparedDuringItsStop() async {
        var events: [String] = []
        var restartingStates: [Bool] = []
        var prepared = false

        do {
            try await CoreSPVRestartOperation.run(
                setRestarting: { restartingStates.append($0) },
                stop: {
                    events.append("stop")
                    prepared = true
                },
                networkSwitchPrepared: { prepared },
                start: { events.append("start") })
            XCTFail("Expected the restart to stop without starting")
        } catch SwiftDashSDKSPVCoordinator.StartError.networkSwitchPending {
            // Expected.
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        XCTAssertEqual(events, ["stop"])
        XCTAssertEqual(restartingStates, [true, false])
    }

    // MARK: - Network switch preparation

    /// A preparation made before the stop, or during its await (the check
    /// runs after the await either way), keeps a failed stop from
    /// re-attaching the outgoing manager until a later start consumes it.
    func testFailedStopDoesNotReattachAfterAPreparationUntilAStartConsumesIt() {
        var gate = NetworkSwitchPreparationGate()
        XCTAssertTrue(gate.allowsReattachingAfterFailedStop)

        gate.prepare()
        XCTAssertFalse(gate.allowsReattachingAfterFailedStop)

        let token = gate.startToken()
        XCTAssertFalse(gate.isOvertaken(since: token))
        gate.consume()
        XCTAssertTrue(gate.allowsReattachingAfterFailedStop)
    }

    /// A start that a preparation overtakes while it awaits gives up, and
    /// leaves the preparation pending for the switch's own start.
    func testStartOvertakenByAPreparationDoesNotConsumeIt() {
        var gate = NetworkSwitchPreparationGate()
        let token = gate.startToken()
        gate.prepare()

        XCTAssertTrue(
            gate.isOvertaken(since: token),
            "the start must give up before it publishes a balance or starts SPV")
        XCTAssertTrue(gate.isPending, "an overtaken start must not consume the preparation")
    }

    /// A start that began after the preparation is the switch's own start:
    /// it goes ahead and consumes the preparation.
    func testStartBegunAfterAPreparationConsumesIt() {
        var gate = NetworkSwitchPreparationGate()
        gate.prepare()
        let token = gate.startToken()

        XCTAssertFalse(gate.isOvertaken(since: token))
        gate.consume()
        XCTAssertFalse(gate.isPending)
    }

    /// A start consumes the preparation before it awaits the SDK's off-main
    /// `startSpv`. A switch prepared during that await overtakes the start
    /// (so it must not re-attach the subscriptions the preparation detached)
    /// and stays pending for the switch's own start.
    func testPreparationLandingAfterConsumeOvertakesTheStartAndStaysPending() {
        var gate = NetworkSwitchPreparationGate()
        let token = gate.startToken()
        gate.consume()

        gate.prepare()

        XCTAssertTrue(
            gate.isOvertaken(since: token),
            "the start must not publish the outgoing network's progress or balance")
        XCTAssertTrue(gate.isPending, "the preparation belongs to the switch's own start")
    }

    /// A runtime refresh takes its token when it resolves its network, before
    /// its reset. A switch prepared during that reset overtakes the refresh,
    /// and the switch's own refresh, queued behind it, does the start.
    func testSwitchPreparedDuringARefreshResetOvertakesThatRefresh() {
        var gate = NetworkSwitchPreparationGate()
        let refreshToken = gate.startToken()

        gate.prepare()

        XCTAssertTrue(
            gate.isOvertaken(since: refreshToken),
            "the refresh must not start the network it resolved before the switch")
        XCTAssertTrue(gate.isPending, "the overtaken refresh must leave the preparation to the switch")

        let switchRefreshToken = gate.startToken()
        XCTAssertFalse(gate.isOvertaken(since: switchRefreshToken))
        gate.consume()
        XCTAssertFalse(gate.isPending)
    }

    // MARK: - SPV chain resync marker

    /// The start suspends for the whole store open, during which the Sync
    /// Info screen can arm a new resync for the same network. Consuming the
    /// applied marker must not take that new request with it.
    func testClearingTheAppliedResyncLeavesAResyncArmedDuringTheStartPending() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "resync.\(UUID().uuidString)"))
        let applied = SPVChainResyncMarker.Pending(
            walletId: Data([0xA1]), fromHeight: 1_000, armedBySessionId: "an earlier launch")

        // Armed during the start, by this session, for the same network.
        SPVChainResyncMarker.arm(walletId: Data([0xB2]), fromHeight: 2_000, network: .testnet, defaults: defaults)

        XCTAssertFalse(SPVChainResyncMarker.clear(applied: applied, for: .testnet, defaults: defaults))
        let pending = try XCTUnwrap(SPVChainResyncMarker.pending(for: .testnet, defaults: defaults))
        XCTAssertEqual(pending.walletId, Data([0xB2]))
        XCTAssertEqual(pending.fromHeight, 2_000)
        XCTAssertTrue(pending.armedByThisSession)
    }

    func testClearingTheAppliedResyncConsumesIt() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "resync.\(UUID().uuidString)"))
        SPVChainResyncMarker.arm(walletId: Data([0xA1]), fromHeight: 1_000, network: .testnet, defaults: defaults)
        let applied = try XCTUnwrap(SPVChainResyncMarker.pending(for: .testnet, defaults: defaults))

        XCTAssertTrue(SPVChainResyncMarker.clear(applied: applied, for: .testnet, defaults: defaults))
        XCTAssertNil(SPVChainResyncMarker.pending(for: .testnet, defaults: defaults))
        XCTAssertFalse(
            SPVChainResyncMarker.clear(applied: applied, for: .testnet, defaults: defaults),
            "nothing pending: nothing to consume")
    }

    // MARK: - Devnet start preflight

    /// The runtime discovers devnet peers before the SDK is built; the SPV
    /// start that follows reuses exactly those peers instead of fetching
    /// `/masternodes` a second time.
    func testDevnetPreflightPeersAreReusedForTheSameConfiguration() {
        let preflight = DevnetStartPreflight(
            scope: "devnet-moutai",
            quorumURL: "https://quorum.example",
            peers: ["1.2.3.4:20001"])

        XCTAssertEqual(
            preflight.peers(forScope: "devnet-moutai", quorumURL: "https://quorum.example"),
            ["1.2.3.4:20001"])
    }

    /// Devnet settings can change between a preflight and the start it was
    /// made for. Peers discovered for devnet A must never configure a client
    /// for devnet B — nor peers from a different quorum service.
    func testDevnetPreflightIsDiscardedWhenTheConfigurationChanged() {
        let preflight = DevnetStartPreflight(
            scope: "devnet-a",
            quorumURL: "https://a.example",
            peers: ["1.2.3.4:20001"])

        XCTAssertNil(preflight.peers(forScope: "devnet-b", quorumURL: "https://a.example"))
        XCTAssertNil(preflight.peers(forScope: "devnet-a", quorumURL: "https://b.example"))
    }

    /// An empty peer set is not a usable preflight: the start must rediscover
    /// rather than configure a peer-restricted client with no peers.
    func testEmptyDevnetPreflightIsNotReused() {
        let preflight = DevnetStartPreflight(
            scope: "devnet-a", quorumURL: "https://a.example", peers: [])

        XCTAssertNil(preflight.peers(forScope: "devnet-a", quorumURL: "https://a.example"))
    }

    // MARK: - Selectable wallet material memo

    /// The memo answers only for the inventory it was derived from, so a
    /// changed wallet set re-runs the classification instead of returning a
    /// stale verdict.
    func testSelectableWalletMaterialMemoAnswersOnlyForItsOwnInventory() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "memo.\(UUID().uuidString)"))
        let ids = [Data([0x01]), Data([0x02])]
        let fingerprint = WalletEnvironment.SelectableWalletMaterialMemo.fingerprint(of: ids)

        WalletEnvironment.SelectableWalletMaterialMemo(
            fingerprint: fingerprint, selectable: false).save(to: defaults)
        let loaded = try XCTUnwrap(
            WalletEnvironment.SelectableWalletMaterialMemo.load(from: defaults))

        XCTAssertEqual(loaded.verdict(for: fingerprint), false)
        let changed = WalletEnvironment.SelectableWalletMaterialMemo.fingerprint(
            of: ids + [Data([0x03])])
        XCTAssertNil(loaded.verdict(for: changed))
    }

    /// The fingerprint identifies a SET of ids: Keychain enumeration order
    /// must not invalidate a good memo and force the derivation again.
    func testSelectableWalletMaterialFingerprintIsOrderIndependent() {
        let ids = [Data([0x0a]), Data([0x0b]), Data([0xff])]

        XCTAssertEqual(
            WalletEnvironment.SelectableWalletMaterialMemo.fingerprint(of: ids),
            WalletEnvironment.SelectableWalletMaterialMemo.fingerprint(of: ids.reversed()))
    }

    func testAbsentSelectableWalletMaterialMemoLoadsAsNil() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "memo.\(UUID().uuidString)"))

        XCTAssertNil(WalletEnvironment.SelectableWalletMaterialMemo.load(from: defaults))
    }

    func testRestartPropagatesStartFailureAndAlwaysResetsBusyState() async {
        var events: [String] = []
        var restartingStates: [Bool] = []

        do {
            try await CoreSPVRestartOperation.run(
                setRestarting: { restartingStates.append($0) },
                stop: { events.append("stop") },
                networkSwitchPrepared: { false },
                start: {
                    events.append("start")
                    throw CoreLifecycleTestError.start
                })
            XCTFail("Expected restart failure")
        } catch CoreLifecycleTestError.start {
            // Expected.
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        XCTAssertEqual(events, ["stop", "start"])
        XCTAssertEqual(restartingStates, [true, false])
    }

    func testQueuedRestartsNeverOverlap() async {
        let queue = SerialAsyncLifecycleQueue()
        var events: [String] = []
        var operationsInFlight = 0
        var maximumOperationsInFlight = 0

        func operation(_ name: String) async {
            operationsInFlight += 1
            maximumOperationsInFlight = max(maximumOperationsInFlight, operationsInFlight)
            events.append("\(name)-stop")
            await Task.yield()
            events.append("\(name)-start")
            operationsInFlight -= 1
        }

        queue.enqueue { await operation("first") }
        let second = queue.enqueue { await operation("second") }
        await second.value

        XCTAssertEqual(maximumOperationsInFlight, 1)
        XCTAssertEqual(events, [
            "first-stop", "first-start",
            "second-stop", "second-start",
        ])
    }

    /// The value-returning variant is one link of the same serial chain:
    /// its result comes back to the caller, its error propagates, and ops
    /// enqueued around it stay strictly ordered.
    func testEnqueueAwaitableReturnsValueThrowsAndKeepsChainOrder() async throws {
        let queue = SerialAsyncLifecycleQueue()
        var events: [String] = []

        queue.enqueue { events.append("before") }
        let value = try await queue.enqueueAwaitable { () async throws -> Int in
            events.append("awaitable")
            return 41
        }
        queue.enqueue { events.append("after") }

        XCTAssertEqual(value, 41)
        XCTAssertEqual(events, ["before", "awaitable"])

        do {
            _ = try await queue.enqueueAwaitable { () async throws -> Int in
                events.append("throwing")
                throw CoreLifecycleTestError.start
            }
            XCTFail("Expected the enqueued error to propagate")
        } catch CoreLifecycleTestError.start {
            // Expected — and the chain must survive a thrown link.
        }

        _ = try await queue.enqueueAwaitable { () async throws -> Int in
            events.append("tail")
            return 0
        }
        XCTAssertEqual(events, ["before", "awaitable", "after", "throwing", "tail"])
    }

    func testStallMonitorClassifiesLatenciesAroundTheMicrohangFloor() {
        XCTAssertNil(MainThreadStallMonitor.stallMilliseconds(forLatency: 0.0001))
        XCTAssertNil(MainThreadStallMonitor.stallMilliseconds(forLatency: 0.249))
        XCTAssertEqual(MainThreadStallMonitor.stallMilliseconds(forLatency: 0.25), 250)
        XCTAssertEqual(MainThreadStallMonitor.stallMilliseconds(forLatency: 1.512), 1512)
    }

    func testProcessCacheInvalidateAllEvictsAndDoesNotRecacheAnOpenInFlight() async throws {
        final class Token: Sendable {}
        let cache = ProcessNetworkValueCache<Token>()
        let before = try cache.value(for: "mainnet") { Token() }

        cache.invalidateAll()

        let after = try cache.value(for: "mainnet") { Token() }
        XCTAssertFalse(after.reused)
        XCTAssertFalse(before.value === after.value)

        var resumeOpen: CheckedContinuation<Void, Never>?
        let inFlight = Task { @MainActor in
            try await cache.valueAsync(for: "testnet") {
                await withCheckedContinuation { resumeOpen = $0 }
                return Token()
            }
        }
        while resumeOpen == nil { await Task.yield() }
        cache.invalidateAll()
        resumeOpen?.resume()
        do {
            _ = try await inFlight.value
            XCTFail("An invalidated open must not escape to its caller")
        } catch ProcessNetworkValueCache<Token>.OpenError.invalidated {}
        let reopened = try await cache.valueAsync(for: "testnet") { Token() }
        XCTAssertEqual(reopened.source, .created)
    }

    func testProcessCacheWaiterAfterInvalidationCannotJoinOrRecacheOldOpen() async throws {
        final class Token: Sendable {}
        let cache = ProcessNetworkValueCache<Token>()
        var resumeOld: CheckedContinuation<Void, Never>?
        let old = Task { @MainActor in
            try await cache.valueAsync(for: "mainnet") {
                await withCheckedContinuation { resumeOld = $0 }
                return Token()
            }
        }
        while resumeOld == nil { await Task.yield() }
        cache.invalidateAll()
        let fresh = try await cache.valueAsync(for: "mainnet") { Token() }
        XCTAssertEqual(fresh.source, .created)
        resumeOld?.resume()
        do {
            _ = try await old.value
            XCTFail("Old container escaped invalidation")
        } catch ProcessNetworkValueCache<Token>.OpenError.invalidated {}
        let cached = try await cache.valueAsync(for: "mainnet") { Token() }
        XCTAssertEqual(cached.source, .cached)
        XCTAssertTrue(cached.value === fresh.value)
    }

    func testProcessCacheSuspensionDrainsOpensAndRejectsNewCallersUntilResumed() async throws {
        final class Token: Sendable {}
        let cache = ProcessNetworkValueCache<Token>()
        var resumeOld: CheckedContinuation<Void, Never>?
        let old = Task { @MainActor in
            try await cache.valueAsync(for: "mainnet") {
                await withCheckedContinuation { resumeOld = $0 }
                return Token()
            }
        }
        while resumeOld == nil { await Task.yield() }
        var started = false
        var drained = false
        let suspension = Task { @MainActor in
            started = true
            await cache.suspendAndInvalidate()
            drained = true
        }
        while !started { await Task.yield() }
        XCTAssertFalse(drained, "Deletion must wait for the old filesystem open")
        do {
            _ = try await cache.valueAsync(for: "testnet") { Token() }
            XCTFail("New opens must be rejected during deletion")
        } catch ProcessNetworkValueCache<Token>.OpenError.suspended {}
        XCTAssertThrowsError(try cache.value(for: "testnet") { Token() })
        resumeOld?.resume()
        await suspension.value
        do {
            _ = try await old.value
            XCTFail("The old caller must fail")
        } catch ProcessNetworkValueCache<Token>.OpenError.invalidated {}
        XCTAssertTrue(drained)
        cache.resumeOpens()
        let reopened = try await cache.valueAsync(for: "mainnet") { Token() }
        XCTAssertEqual(reopened.source, .created)
    }

    func testProcessCacheReusesValuesPerNetworkAndSeparatesNetworks() throws {
        final class Token: Sendable {}

        let cache = ProcessNetworkValueCache<Token>()
        let mainnetFirst = try cache.value(for: "mainnet") { Token() }
        let mainnetSecond = try cache.value(for: "mainnet") { Token() }
        let testnet = try cache.value(for: "testnet") { Token() }

        XCTAssertFalse(mainnetFirst.reused)
        XCTAssertTrue(mainnetSecond.reused)
        XCTAssertFalse(testnet.reused)
        XCTAssertTrue(mainnetFirst.value === mainnetSecond.value)
        XCTAssertFalse(mainnetFirst.value === testnet.value)
    }

    func testProcessCacheCoalescesConcurrentAsyncOpensAndRetriesFailures() async throws {
        final class Token: Sendable {}
        let cache = ProcessNetworkValueCache<Token>()
        var creates = 0
        var resumeOpen: CheckedContinuation<Void, Never>?
        let first = Task { @MainActor in
            try await cache.valueAsync(for: "testnet") {
                creates += 1
                await withCheckedContinuation { resumeOpen = $0 }
                return Token()
            }
        }
        while resumeOpen == nil { await Task.yield() }
        let second = Task { @MainActor in
            try await cache.valueAsync(for: "testnet") {
                XCTFail("An in-flight open must be reused")
                return Token()
            }
        }
        await Task.yield()
        resumeOpen?.resume()
        let initial = try await first.value
        let concurrent = try await second.value
        XCTAssertEqual(creates, 1)
        XCTAssertTrue(initial.value === concurrent.value)
        XCTAssertEqual(initial.source, .created)
        XCTAssertEqual(concurrent.source, .shared)
        let cached = try await cache.valueAsync(for: "testnet") { Token() }
        XCTAssertEqual(cached.source, .cached)
        XCTAssertTrue(cached.value === initial.value)
        do {
            _ = try await cache.valueAsync(for: "mainnet") { throw CoreLifecycleTestError.start }
            XCTFail("A failed open must throw")
        } catch CoreLifecycleTestError.start {}
        let retried = try await cache.valueAsync(for: "mainnet") { Token() }
        XCTAssertEqual(retried.source, .created)
        XCTAssertFalse(retried.value === initial.value)
    }

    func testConcurrentFailedOpenWaitersShareOneFreshRetry() async throws {
        let cache = ProcessNetworkValueCache<Int>()
        var releaseFailure: CheckedContinuation<Void, Never>?
        var releaseRetry: CheckedContinuation<Void, Never>?
        var entered = 0
        var failed = 0
        var retryCreates = 0
        let callers = (0..<8).map { _ in
            Task { @MainActor in
                entered += 1
                do {
                    _ = try await cache.valueAsync(for: "testnet") {
                        await withCheckedContinuation { releaseFailure = $0 }
                        throw CoreLifecycleTestError.start
                    }
                    XCTFail("Initial open must fail")
                    return -1
                } catch {
                    failed += 1
                    // Retry immediately, before other waiters necessarily resume.
                    return try await cache.valueAsync(for: "testnet") {
                        retryCreates += 1
                        guard retryCreates == 1 else {
                            XCTFail("An older waiter discarded the active retry")
                            return -1
                        }
                        await withCheckedContinuation { releaseRetry = $0 }
                        return 42
                    }.value
                }
            }
        }
        while entered < callers.count || releaseFailure == nil { await Task.yield() }
        releaseFailure?.resume()
        while failed < callers.count || releaseRetry == nil { await Task.yield() }
        releaseRetry?.resume()
        for caller in callers {
            let value = try await caller.value
            XCTAssertEqual(value, 42)
        }
        XCTAssertEqual(retryCreates, 1, "Old waiters must not remove or bypass the new in-flight retry")
    }

    func testSameSeedIdentityRecoveryDiscoversRefreshesAndAdoptsInOneRun() async throws {
        let identityId = Data(repeating: 0x16, count: 32)
        var storedIdentityIds: [Data] = []
        var events: [String] = []

        let outcome = try await SameSeedIdentityRecoveryPipeline.run(
            localIdentityIds: { storedIdentityIds },
            discover: {
                events.append("discover")
                storedIdentityIds = [identityId]
                return [identityId]
            },
            refreshNames: { identityIds in
                XCTAssertEqual(identityIds, [identityId])
                events.append("refresh")
            },
            adopt: {
                events.append("adopt")
                return true
            })

        XCTAssertEqual(events, ["discover", "refresh", "adopt"])
        XCTAssertEqual(
            outcome,
            .init(discoveredCount: 1, identityCount: 1, adopted: true, identitiesPersisted: true))
    }

    /// A run cancelled while its discovery is out (its start is being torn
    /// down) stops there: no name refresh and no adoption against a wallet on
    /// its way out.
    func testSameSeedIdentityRecoveryStopsBeforeNameRefreshWhenCancelled() async {
        let identityId = Data(repeating: 0x18, count: 32)

        let run = Task { @MainActor () -> (threwCancellation: Bool, refreshCalls: Int, adoptCalls: Int) in
            var refreshCalls = 0
            var adoptCalls = 0
            do {
                _ = try await SameSeedIdentityRecoveryPipeline.run(
                    localIdentityIds: { [] },
                    discover: {
                        withUnsafeCurrentTask { $0?.cancel() }
                        return [identityId]
                    },
                    refreshNames: { _ in refreshCalls += 1 },
                    adopt: {
                        adoptCalls += 1
                        return true
                    })
                return (false, refreshCalls, adoptCalls)
            } catch {
                return (error is CancellationError, refreshCalls, adoptCalls)
            }
        }

        let result = await run.value
        XCTAssertTrue(result.threwCancellation, "a run cancelled during discovery must throw CancellationError")
        XCTAssertEqual(result.refreshCalls, 0)
        XCTAssertEqual(result.adoptCalls, 0)
    }

    func testSameSeedIdentityRecoveryUsesPersistedIdentityWithoutRescanning() async throws {
        let identityId = Data(repeating: 0x17, count: 32)
        var discoveryCalls = 0
        var refreshedIdentityIds: [Data] = []

        let outcome = try await SameSeedIdentityRecoveryPipeline.run(
            localIdentityIds: { [identityId] },
            discover: {
                discoveryCalls += 1
                return []
            },
            refreshNames: { refreshedIdentityIds = $0 },
            adopt: { true })

        XCTAssertEqual(discoveryCalls, 0)
        XCTAssertEqual(refreshedIdentityIds, [identityId])
        XCTAssertEqual(
            outcome,
            .init(discoveredCount: 0, identityCount: 1, adopted: true, identitiesPersisted: true))
    }

    /// The SDK's discovery reports only identities it did not manage yet: a
    /// same-runtime retry over an empty store finds nothing new for an
    /// identity an earlier run loaded. That is no proof of absence; the
    /// managed identity is acted on, and its row stays unconfirmed.
    func testAnEmptyScanIsNoProofOfAbsenceWhileTheWalletManagesAnIdentity() async throws {
        let identityId = Data(repeating: 0x21, count: 32)
        var refreshedIdentityIds: [Data] = []

        let outcome = try await SameSeedIdentityRecoveryPipeline.run(
            localIdentityIds: { [] },
            discover: { [] },
            managedIdentityIds: { [identityId] },
            refreshNames: { refreshedIdentityIds = $0 },
            adopt: { false })

        XCTAssertEqual(refreshedIdentityIds, [identityId])
        XCTAssertEqual(outcome.identityCount, 1, "not the zero count that settles with an answer")
        XCTAssertFalse(outcome.identitiesPersisted)

        let absent = try await SameSeedIdentityRecoveryPipeline.run(
            localIdentityIds: { [] }, discover: { [] }, managedIdentityIds: { [] },
            refreshNames: { _ in XCTFail("nothing to refresh") }, adopt: { false })
        XCTAssertEqual(absent.identityCount, 0, "nothing found and nothing managed: proven absent")
    }

    /// A managed-identity read that fails leaves the run unanswered: it throws.
    func testAFailedManagedIdentityReadAnswersNothing() async {
        do {
            _ = try await SameSeedIdentityRecoveryPipeline.run(
                localIdentityIds: { [] }, discover: { [] },
                managedIdentityIds: { throw CoreLifecycleTestError.start },
                refreshNames: { _ in }, adopt: { false })
            XCTFail("expected the read's error")
        } catch {}
    }

    /// A recovery run that replaces the one in the slot starts only after
    /// that one returned, and cancelling the new one reaches the old one, so
    /// waiting on the slot waits for both.
    func testARecoveryRunWaitsForTheOneItReplaces() async {
        var events: [String] = []
        var release: CheckedContinuation<Void, Never>?
        let first = Task { @MainActor in
            await withCheckedContinuation { release = $0 }
            events.append("first ended cancelled=\(Task.isCancelled)")
        }
        while release == nil { await Task.yield() }

        let second = IdentityRecoveryRuns.chained(after: first, cancellingIt: false) {
            events.append("second ran")
        }
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(events, [], "the retry does not run beside the run it follows")

        second.cancel()
        // The cancel reaches `first` through `second`'s handler: `first` is
        // released only once it has.
        while !first.isCancelled { await Task.yield() }
        release?.resume()
        await second.value
        XCTAssertEqual(events, ["first ended cancelled=true", "second ran"])
    }

    /// A start's own run cancels the run it replaces at once, and still
    /// waits for it.
    func testAStartsRecoveryCancelsAndJoinsTheRunItReplaces() async {
        var events: [String] = []
        var release: CheckedContinuation<Void, Never>?
        let retry = Task { @MainActor in
            await withCheckedContinuation { release = $0 }
            events.append("retry ended cancelled=\(Task.isCancelled)")
        }
        while release == nil { await Task.yield() }

        let start = IdentityRecoveryRuns.chained(after: retry, cancellingIt: true) {
            events.append("start ran")
        }
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(events, [])
        release?.resume()
        await start.value
        XCTAssertEqual(events, ["retry ended cancelled=true", "start ran"])
    }

    /// A start's awaited run sits in the slot like a background one: the
    /// wiper's and a stop's cancel reaches it and waits for it.
    func testTheWipersCancelReachesTheStartsAwaitedRun() async {
        let runs = IdentityRecoveryRuns()
        var events: [String] = []
        var started = false
        let start = runs.startRun {
            started = true
            // Stands for the discovery: it checks for cancellation between steps.
            while !Task.isCancelled { await Task.yield() }
            events.append("start's run saw the cancel")
        }
        let awaitingStart = Task { @MainActor in
            await withTaskCancellationHandler { await start.value } onCancel: { start.cancel() }
            events.append("start went on")
        }
        while !started { await Task.yield() }

        await runs.cancelAndAwait()
        // The wipe's wait and `awaitingStart` both wait on the start's run;
        // which of them resumes first is not ordered, so only the run's own
        // line is asserted here.
        XCTAssertTrue(events.contains("start's run saw the cancel"), "the wiper's cancel reached the start's awaited run")
        XCTAssertNil(runs.task)
        await awaitingStart.value
        XCTAssertEqual(events, ["start's run saw the cancel", "start went on"])
    }

    /// After a stop's, a wipe's or a network switch's cancel, a retry is
    /// refused, and one queued before it does not run; a new binding allows
    /// them again once its own run is in the slot.
    func testARetryDoesNotRunAfterAStopOrWipeOrSwitch() async {
        let runs = IdentityRecoveryRuns()
        var ran = 0
        var release: CheckedContinuation<Void, Never>?
        runs.startRun { await withCheckedContinuation { release = $0 } }
        while release == nil { await Task.yield() }
        XCTAssertTrue(runs.retry(stillCurrent: { true }) { ran += 1 }, "queued behind the start's run")

        runs.cancel()  // `prepareForNetworkSwitch`
        release?.resume()
        await runs.cancelAndAwait()  // `performStop` / the wiper
        XCTAssertEqual(ran, 0, "the queued retry does not scan the wallet being torn down")
        XCTAssertFalse(runs.retry(stillCurrent: { true }) { ran += 1 })

        let admission = runs.refusals
        runs.bind()
        XCTAssertNotNil(runs.startBoundRun(admission: admission) {})
        XCTAssertTrue(runs.retry(stillCurrent: { true }) { ran += 1 })
        await runs.task?.value
        XCTAssertEqual(ran, 1)
    }

    /// A start's own run cancels a retry queued before it, so a login that
    /// asks while the start is still binding is refused instead: it asks
    /// again when that run ends. Once the run is in the slot, a retry
    /// queues behind it.
    func testABindingStartRefusesRetriesUntilItsRunIsInTheSlot() async {
        let runs = IdentityRecoveryRuns()
        var events: [String] = []
        let admission = runs.refusals
        runs.bind()
        XCTAssertFalse(runs.retry(stillCurrent: { true }) { events.append("retry") },
                       "the start's run would cancel it before it reached the ledger")

        var release: CheckedContinuation<Void, Never>?
        XCTAssertNotNil(runs.startBoundRun(admission: admission) {
            await withCheckedContinuation { release = $0 }
            events.append("start")
        })
        XCTAssertTrue(runs.retry(stillCurrent: { true }) { events.append("retry") })
        while release == nil { await Task.yield() }
        release?.resume()
        await runs.task?.value
        XCTAssertEqual(events, ["start", "retry"])
    }

    /// A wipe, stop or switch that drains the runs after a start began,
    /// before or after it bound its manager, keeps that start from putting
    /// a run in the slot: the wipe's deletion may already be going.
    func testAStartDrainedAfterItBeganStartsNoRun() async {
        for (drain, beforeBinding) in [("wipe", true), ("wipe", false), ("switch", true), ("switch", false)] {
            let runs = IdentityRecoveryRuns()
            var ran = false
            let admission = runs.refusals
            if beforeBinding {
                if drain == "wipe" { await runs.cancelAndAwait() } else { runs.cancel() }
                runs.bind()
            } else {
                runs.bind()
                if drain == "wipe" { await runs.cancelAndAwait() } else { runs.cancel() }
            }

            let label = "\(drain), before binding: \(beforeBinding)"
            XCTAssertNil(runs.startBoundRun(admission: admission) { ran = true }, label)
            XCTAssertNil(runs.task, label)
            XCTAssertTrue(runs.refusesRetries, label)
            XCTAssertFalse(ran, label)
        }
    }

    /// A queued retry that a stop, a wipe or a switch drops, or whose
    /// generation is gone, tells the reader that asked; one that runs does
    /// not.
    func testADroppedRetryTellsTheReaderThatAskedForIt() async {
        for drop in ["cancel", "wipe", "stale", "none"] {
            let runs = IdentityRecoveryRuns()
            var ran = false
            var dropped = false
            var release: CheckedContinuation<Void, Never>?
            runs.startRun { await withCheckedContinuation { release = $0 } }
            while release == nil { await Task.yield() }
            XCTAssertTrue(runs.retry(stillCurrent: { drop != "stale" }, dropped: { dropped = true }) { ran = true })

            switch drop {
            case "cancel": runs.cancel()
            case "wipe": Task { @MainActor in await runs.cancelAndAwait() }
            default: break
            }
            release?.resume()
            while !ran && !dropped { await Task.yield() }
            XCTAssertEqual(dropped, drop != "none", drop)
            XCTAssertEqual(ran, drop == "none", drop)
        }
    }

    /// A failed wipe allows the retries its own cancel refused, and only
    /// those: once a later stop or switch refused them again, they stay
    /// refused.
    func testAFailedWipeAllowsRetriesOnlyWhileItsRefusalIsTheLast() async {
        let runs = IdentityRecoveryRuns()
        let wipes = await runs.cancelAndAwait()
        runs.allowRetries(ifStillRefusedBy: wipes)
        XCTAssertFalse(runs.refusesRetries, "nothing refused them since the wipe")

        let wipesAgain = await runs.cancelAndAwait()
        runs.cancel()
        runs.allowRetries(ifStillRefusedBy: wipesAgain)
        XCTAssertTrue(runs.refusesRetries, "a stop after the wipe keeps them refused")
        XCTAssertFalse(runs.retry(stillCurrent: { true }) {})
    }

    /// A retry whose lifecycle generation is gone by the time it may run
    /// does not run.
    func testARetryForAnOldGenerationDoesNotRun() async {
        let runs = IdentityRecoveryRuns()
        var ran = false
        XCTAssertTrue(runs.retry(stillCurrent: { false }) { ran = true })
        await runs.task?.value
        XCTAssertFalse(ran)
    }

    // MARK: - StartupIdentityRecoveryPolicy

    private static let allStatuses: [WalletStartupStatus] = [
        .ready, .noIdentity, .partialNoIdentity, .partialAccountsPending,
        .discoveryFailed, .seedBindingUnverified, .identityScanIncomplete,
    ]

    private static let flags = [false, true]

    func testPipelineRunsWhenNoReadinessPassRan() {
        for discovered in Self.flags {
            XCTAssertEqual(
                StartupIdentityRecoveryPolicy.decision(
                    readinessStatus: nil, readinessIdentityId: nil, readinessDiscoveredThisStart: discovered, hasLocalIdentity: false),
                .runPipeline)
        }
    }

    func testKnownIdentityAlwaysReachesThePipeline() {
        // The guard behind adoption: whatever the status says, an identity the
        // readiness pass knows about goes through the pipeline (name refresh
        // then adopt) — past the memo when it was discovered in this start,
        // under the memo when it was already on file. Never a skip, never an
        // adoption without the name refresh.
        let identityId = Data(repeating: 0x18, count: 32)
        for status in Self.allStatuses {
            XCTAssertEqual(
                StartupIdentityRecoveryPolicy.decision(
                    readinessStatus: status, readinessIdentityId: identityId, readinessDiscoveredThisStart: false, hasLocalIdentity: true),
                .runPipeline,
                "\(status)")
            XCTAssertEqual(
                StartupIdentityRecoveryPolicy.decision(
                    readinessStatus: status, readinessIdentityId: identityId, readinessDiscoveredThisStart: true, hasLocalIdentity: false),
                .refreshNamesAndAdopt,
                "\(status) discovered")
        }
    }

    func testProvenAbsenceOnlySettlesWhenTheStoreAgrees() {
        // Rust proved the seed owns no identity, but the SwiftData mirror
        // still holds rows (or the lookup was inconclusive): adopt them
        // without a scan rather than retiring the backstop for the process.
        for discovered in Self.flags {
            for local: Bool? in [true, nil] {
                XCTAssertEqual(
                    StartupIdentityRecoveryPolicy.decision(
                        readinessStatus: .noIdentity, readinessIdentityId: nil,
                        readinessDiscoveredThisStart: discovered, hasLocalIdentity: local),
                    .runPipelineWithoutDiscovery,
                    "local=\(String(describing: local))")
            }
        }
    }

    func testOnlyProvenAbsenceSettlesTheBackstop() {
        for discovered in Self.flags {
            XCTAssertEqual(
                StartupIdentityRecoveryPolicy.decision(
                    readinessStatus: .noIdentity, readinessIdentityId: nil,
                    readinessDiscoveredThisStart: discovered, hasLocalIdentity: false),
                .skipSettled)
        }
    }

    func testLocalDiscoveryFaultRunsThePipelineWithoutAScan() {
        // The SDK says a rescan cannot answer it (`discoveryWorthRetrying ==
        // false`, `identityIsSettled == false`): no unbudgeted scan, but the
        // rows that do exist locally are still refreshed and adopted.
        for discovered in Self.flags {
            XCTAssertEqual(
                StartupIdentityRecoveryPolicy.decision(
                    readinessStatus: .discoveryFailed, readinessIdentityId: nil,
                    readinessDiscoveredThisStart: discovered, hasLocalIdentity: false),
                .runPipelineWithoutDiscovery)
        }
    }

    func testSameSeedIdentityRecoveryNeverScansWhenDiscoveryIsNotAllowed() async throws {
        let outcome = try await SameSeedIdentityRecoveryPipeline.run(
            allowDiscovery: false,
            localIdentityIds: { [] },
            discover: { XCTFail("must not scan"); return [] },
            refreshNames: { _ in XCTFail("nothing to refresh") },
            adopt: { XCTFail("nothing to adopt"); return false })
        XCTAssertEqual(
            outcome,
            .init(discoveredCount: 0, identityCount: 0, adopted: false, identitiesPersisted: false))
    }

    func testEveryOtherIdentitylessStatusRunsThePipeline() {
        // `.partialNoIdentity` (Platform or scan key unreachable, and the
        // decoder's fallback for unknown FFI statuses) is the SDK's "ask
        // again"; the settled statuses without an identity are unexpected
        // pairs and fail towards the pipeline.
        for status in Self.allStatuses where status != .noIdentity && status != .discoveryFailed {
            for discovered in Self.flags {
                XCTAssertEqual(
                    StartupIdentityRecoveryPolicy.decision(
                        readinessStatus: status, readinessIdentityId: nil,
                        readinessDiscoveredThisStart: discovered, hasLocalIdentity: false),
                    .runPipeline,
                    "\(status) discovered=\(discovered)")
            }
        }
    }

    func testProbeRerunOnlyWhenTheBudgetCutTheContactStepsShort() {
        func rerun(
            budgetExhausted: Bool = true, dashPaySyncRan: Bool = false, pending: UInt32 = 0,
            seedUnverified: Bool = false, scanIncomplete: Bool = false, found: Bool = true
        ) -> Bool {
            StartupIdentityRecoveryPolicy.probeNeedsFullRerun(
                identityFound: found, budgetExhausted: budgetExhausted, dashPaySyncRan: dashPaySyncRan,
                contactAccountsPending: pending, seedBindingUnverified: seedUnverified,
                identityScanIncomplete: scanIncomplete)
        }
        XCTAssertTrue(rerun())
        XCTAssertTrue(rerun(dashPaySyncRan: true, pending: 2))
        XCTAssertFalse(rerun(dashPaySyncRan: true, pending: 0))
        // The contact pass was degraded or failed by Platform, not cut by the
        // budget: a re-run under the default budget hits the same error.
        XCTAssertFalse(rerun(budgetExhausted: false))
        // Nothing to re-run for: the probe found no identity.
        XCTAssertFalse(rerun(found: false))
        // The drain was skipped for an unverified seed binding: the SDK fails
        // that closed on every budget, so a re-run would be pure latency.
        XCTAssertFalse(rerun(pending: 3, seedUnverified: true))
        // The probe's own scan was cut off: a re-run would rescan from scratch
        // under the default budget instead of reusing the identity.
        XCTAssertFalse(rerun(scanIncomplete: true))
    }

    func testShortStartupBudgetOnlyForGeneratedWalletKnownToHaveNoLocalIdentity() {
        XCTAssertEqual(
            StartupIdentityRecoveryPolicy.startupBudget(isGeneratedOnDevice: true, hasLocalIdentity: false),
            StartupIdentityRecoveryPolicy.generatedWalletStartupBudget)
        XCTAssertNil(StartupIdentityRecoveryPolicy.startupBudget(isGeneratedOnDevice: true, hasLocalIdentity: true))
        // Inconclusive lookup (fetch failed, no wallet row) keeps the default.
        XCTAssertNil(StartupIdentityRecoveryPolicy.startupBudget(isGeneratedOnDevice: true, hasLocalIdentity: nil))
        XCTAssertNil(StartupIdentityRecoveryPolicy.startupBudget(isGeneratedOnDevice: false, hasLocalIdentity: false))
        XCTAssertNil(StartupIdentityRecoveryPolicy.startupBudget(isGeneratedOnDevice: false, hasLocalIdentity: true))
        XCTAssertNil(StartupIdentityRecoveryPolicy.startupBudget(isGeneratedOnDevice: false, hasLocalIdentity: nil))
    }

    func testSameSeedIdentityRecoveryUsesReadinessIdentityWhenTheStoreLags() async throws {
        // Readiness discovered the identity but the persister has not landed
        // the row yet: the pipeline must refresh + adopt on the known id and
        // never run a second discovery scan.
        let identityId = Data(repeating: 0x19, count: 32)
        var discoveryCalls = 0
        var refreshedIdentityIds: [Data] = []

        let outcome = try await SameSeedIdentityRecoveryPipeline.run(
            knownIdentityIds: [identityId],
            localIdentityIds: { [] },
            discover: {
                discoveryCalls += 1
                return []
            },
            refreshNames: { refreshedIdentityIds = $0 },
            adopt: { true })

        XCTAssertEqual(discoveryCalls, 0)
        XCTAssertEqual(refreshedIdentityIds, [identityId])
        // The store never confirmed the row: the caller must not settle on it.
        XCTAssertEqual(
            outcome,
            .init(discoveredCount: 0, identityCount: 1, adopted: true, identitiesPersisted: false))
    }

    func testSameSeedIdentityRecoveryPersistenceIsPerActedOnIdentityNotPerWallet() async throws {
        // The wallet already has identity A on file; the readiness verdict
        // carries a new identity B whose row never landed. A must not vouch
        // for B.
        let identityA = Data(repeating: 0x1b, count: 32)
        let identityB = Data(repeating: 0x1c, count: 32)
        var localIds: [Data] = []
        let outcome = try await SameSeedIdentityRecoveryPipeline.run(
            knownIdentityIds: [identityB],
            localIdentityIds: {
                defer { localIds = [identityA] }   // A shows up on the re-read only
                return localIds
            },
            discover: { XCTFail("known identity must not be rediscovered"); return [] },
            refreshNames: { XCTAssertEqual($0, [identityB]) },
            adopt: { true })
        XCTAssertEqual(
            outcome,
            .init(discoveredCount: 0, identityCount: 1, adopted: true, identitiesPersisted: false))
    }

    func testSameSeedIdentityRecoveryReportsPersistenceFromTheStoreNotTheIds() async throws {
        // Discovery returned an id the persister never landed: acted on as a
        // hydration fallback, but reported as not persisted.
        let identityId = Data(repeating: 0x1a, count: 32)
        let outcome = try await SameSeedIdentityRecoveryPipeline.run(
            localIdentityIds: { [] },
            discover: { [identityId] },
            refreshNames: { _ in },
            adopt: { true })
        XCTAssertEqual(
            outcome,
            .init(discoveredCount: 1, identityCount: 1, adopted: true, identitiesPersisted: false))
    }

    // MARK: - GeneratedWalletIdentityMarker

    func testGeneratedWalletMarkerMarksClearsAndIsolatesWallets() throws {
        let suiteName = "SwiftDashSDKCoreLifecycleTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let generated = Data(repeating: 0x21, count: 32)
        let imported = Data(repeating: 0x22, count: 32)

        XCTAssertFalse(GeneratedWalletIdentityMarker.isMarked(walletId: generated, defaults: defaults))

        GeneratedWalletIdentityMarker.mark(walletId: generated, defaults: defaults)
        XCTAssertTrue(GeneratedWalletIdentityMarker.isMarked(walletId: generated, defaults: defaults))
        XCTAssertFalse(GeneratedWalletIdentityMarker.isMarked(walletId: imported, defaults: defaults))

        // Clearing is idempotent and per wallet.
        GeneratedWalletIdentityMarker.clear(walletId: imported, defaults: defaults)
        XCTAssertTrue(GeneratedWalletIdentityMarker.isMarked(walletId: generated, defaults: defaults))
        GeneratedWalletIdentityMarker.clear(walletId: generated, defaults: defaults)
        XCTAssertFalse(GeneratedWalletIdentityMarker.isMarked(walletId: generated, defaults: defaults))
        GeneratedWalletIdentityMarker.clear(walletId: generated, defaults: defaults)
        XCTAssertFalse(GeneratedWalletIdentityMarker.isMarked(walletId: generated, defaults: defaults))
    }

    func testWatchdogRefreshesOnlyAfterFullScanBecomesStale() {
        XCTAssertFalse(ShieldedSyncFreshnessPolicy.shouldRefreshForWatchdog(
            now: now,
            lastFullScanAt: now.addingTimeInterval(-89),
            monitoringStartedAt: now.addingTimeInterval(-300),
            isSyncing: false,
            refreshInFlight: false))

        XCTAssertTrue(ShieldedSyncFreshnessPolicy.shouldRefreshForWatchdog(
            now: now,
            lastFullScanAt: now.addingTimeInterval(-90),
            monitoringStartedAt: now.addingTimeInterval(-300),
            isSyncing: false,
            refreshInFlight: false))
    }

    func testWatchdogUsesMonitoringStartUntilFirstFullScan() {
        XCTAssertFalse(ShieldedSyncFreshnessPolicy.shouldRefreshForWatchdog(
            now: now,
            lastFullScanAt: nil,
            monitoringStartedAt: now.addingTimeInterval(-89),
            isSyncing: false,
            refreshInFlight: false))

        XCTAssertTrue(ShieldedSyncFreshnessPolicy.shouldRefreshForWatchdog(
            now: now,
            lastFullScanAt: nil,
            monitoringStartedAt: now.addingTimeInterval(-90),
            isSyncing: false,
            refreshInFlight: false))
    }

    func testForegroundRefreshSkipsRecentFullScan() {
        XCTAssertFalse(ShieldedSyncFreshnessPolicy.shouldRefreshOnForeground(
            now: now,
            lastFullScanAt: now.addingTimeInterval(-29),
            monitoringStartedAt: now.addingTimeInterval(-300),
            isSyncing: false,
            refreshInFlight: false))

        XCTAssertTrue(ShieldedSyncFreshnessPolicy.shouldRefreshOnForeground(
            now: now,
            lastFullScanAt: now.addingTimeInterval(-30),
            monitoringStartedAt: now.addingTimeInterval(-300),
            isSyncing: false,
            refreshInFlight: false))
    }

    func testRefreshesAreDeduplicatedAgainstActiveWork() {
        XCTAssertFalse(ShieldedSyncFreshnessPolicy.shouldRefreshForWatchdog(
            now: now,
            lastFullScanAt: now.addingTimeInterval(-300),
            monitoringStartedAt: now.addingTimeInterval(-300),
            isSyncing: true,
            refreshInFlight: false))

        XCTAssertFalse(ShieldedSyncFreshnessPolicy.shouldRefreshOnForeground(
            now: now,
            lastFullScanAt: now.addingTimeInterval(-300),
            monitoringStartedAt: now.addingTimeInterval(-300),
            isSyncing: false,
            refreshInFlight: true))
    }

    func testStoppedPlatformSyncRequiresRuntimeRearm() {
        XCTAssertTrue(
            PlatformSyncRearmPolicy.requiresRuntimeRearm(
                isRunning: false,
                hasWalletManager: false))
        XCTAssertTrue(
            PlatformSyncRearmPolicy.requiresRuntimeRearm(
                isRunning: true,
                hasWalletManager: false))
        XCTAssertFalse(
            PlatformSyncRearmPolicy.requiresRuntimeRearm(
                isRunning: true,
                hasWalletManager: true))
    }

    /// A Platform outage must not cost the user a working Core runtime: with
    /// Core up and Platform down, the triggers that fire on their own (launch,
    /// foreground, the sync strip's Retry, "Sync Now") elide the rebuild whose
    /// `fullReset` would stop SPV, clear the balance and empty the home
    /// transaction list. This is the offline-launch regression in table form.
    func testCoreOnlyTriggersElideTheRebuildWhilePlatformIsDown() {
        typealias Trigger = SwiftDashSDKWalletRuntime.RefreshTrigger

        // Core up, Platform down.
        for trigger in [Trigger.startIfReady, .platformSyncRearm] {
            XCTAssertTrue(
                RuntimeRefreshPolicy.shouldSkipRebuild(
                    trigger: trigger, isCoreReady: true, isFullyReady: false),
                "\(trigger.rawValue) must not rebuild a healthy Core because Platform is down")
        }

        // A network switch still rebuilds on Core alone — it detached the SPV
        // subscriptions that only a rebuild re-attaches.
        XCTAssertFalse(
            RuntimeRefreshPolicy.shouldSkipRebuild(
                trigger: .networkDidChange, isCoreReady: true, isFullyReady: false))
        XCTAssertTrue(
            RuntimeRefreshPolicy.shouldSkipRebuild(
                trigger: .networkDidChange, isCoreReady: true, isFullyReady: true))

        // A wallet change never elides, however ready the runtime looks.
        for trigger in [Trigger.walletMaterialChanged, .walletDidChange] {
            XCTAssertFalse(
                RuntimeRefreshPolicy.shouldSkipRebuild(
                    trigger: trigger, isCoreReady: true, isFullyReady: true),
                "\(trigger.rawValue) must always rebind the wallet")
        }

        // Nothing elides when Core itself is down.
        for trigger in [Trigger.startIfReady, .platformSyncRearm, .networkDidChange] {
            XCTAssertFalse(
                RuntimeRefreshPolicy.shouldSkipRebuild(
                    trigger: trigger, isCoreReady: false, isFullyReady: false),
                "\(trigger.rawValue) must rebuild when Core is not running")
        }
    }

    /// Only a network switch leaves the identity recovery's DAPI round trips
    /// out of the refresh its verdict waits for. A wallet switch relies on the
    /// recovery's adopt step to repoint the username mirror before the change
    /// is announced, so it and every other trigger await it.
    func testOnlyANetworkChangeRunsIdentityRecoveryInBackground() {
        typealias Trigger = SwiftDashSDKWalletRuntime.RefreshTrigger

        XCTAssertTrue(RuntimeRefreshPolicy.runsIdentityRecoveryInBackground(trigger: .networkDidChange))
        for trigger in [Trigger.startIfReady, .walletMaterialChanged, .walletDidChange, .walletRowsChanged, .platformSyncRearm] {
            XCTAssertFalse(
                RuntimeRefreshPolicy.runsIdentityRecoveryInBackground(trigger: trigger),
                "\(trigger.rawValue) must await the identity recovery")
        }
    }

    /// `switchNetwork(to:)` detaches the SPV progress/peer/balance publishers and
    /// clears wallet state BEFORE its own refresh reaches the lifecycle queue,
    /// without clearing Core's running flag. A refresh queued in that window
    /// must not elide: `isCoreRuntimeReady` reports `false` there because
    /// `subscriptionsDetached` is set, so every trigger rebuilds and the
    /// publishers are re-attached. Eliding instead would strand the runtime with
    /// no subscriptions and a cleared balance that no later refresh repairs.
    func testNoTriggerElidesWhileSwitchPreparationHasDetachedSubscriptions() {
        typealias Trigger = SwiftDashSDKWalletRuntime.RefreshTrigger
        let target = Network.testnet

        // The state `prepareForNetworkSwitch()` leaves behind: host still bound,
        // Core SPV still flagged running on the target, publishers detached.
        // Readiness is computed here rather than asserted as a literal, so
        // dropping the `subscriptionsDetached` term from the predicate fails
        // this test instead of silently restoring the defect.
        let preparedCoreReady = RuntimeReadinessPolicy.isCoreReady(
            boundNetwork: target, target: target, hasBoundWallet: true,
            isSPVRunning: true, subscriptionsDetached: true)
        XCTAssertFalse(preparedCoreReady, "detached subscriptions must make Core unready")

        let preparedFullyReady = RuntimeReadinessPolicy.isFullyReady(
            isCoreReady: preparedCoreReady, isBlastRunning: true,
            blastNetwork: target, target: target)
        XCTAssertFalse(preparedFullyReady, "full readiness must not outrank detached Core")

        // With those computed values, nothing may elide the rebuild.
        for trigger in [Trigger.startIfReady, .platformSyncRearm, .networkDidChange,
                        .walletMaterialChanged, .walletDidChange] {
            XCTAssertFalse(
                RuntimeRefreshPolicy.shouldSkipRebuild(
                    trigger: trigger, isCoreReady: preparedCoreReady, isFullyReady: preparedFullyReady),
                "\(trigger.rawValue) must rebuild while the switch preparation has detached the subscriptions")
        }

        // Re-attaching the publishers makes the same runtime ready again, and
        // the Core-only triggers go back to eliding.
        let reattachedCoreReady = RuntimeReadinessPolicy.isCoreReady(
            boundNetwork: target, target: target, hasBoundWallet: true,
            isSPVRunning: true, subscriptionsDetached: false)
        XCTAssertTrue(reattachedCoreReady, "re-attached subscriptions must restore Core readiness")

        for trigger in [Trigger.startIfReady, .platformSyncRearm] {
            XCTAssertTrue(
                RuntimeRefreshPolicy.shouldSkipRebuild(
                    trigger: trigger, isCoreReady: reattachedCoreReady, isFullyReady: false))
        }
    }

    func testWalletWithoutPlatformPaymentAccountUsesNeutralState() {
        let availability = PlatformAccountAvailabilityPolicy.resolve(
            hasWalletRecord: true,
            hasPlatformPaymentAccount: false)

        XCTAssertEqual(availability, .unavailable)
        XCTAssertNil(
            PlatformSyncStatusPresentationPolicy.visibleError(
                availability: availability,
                lastError: "Platform wallet not configured"))
    }

    func testMissingWalletRecordRemainsUnknownInsteadOfClaimingNoPlatformWallet() {
        XCTAssertEqual(
            PlatformAccountAvailabilityPolicy.resolve(
                hasWalletRecord: false,
                hasPlatformPaymentAccount: false),
            .unknown)
    }

    func testPlatformActivityConvertsCreditsToDuffsBeforeMatchingUnshield() {
        let creditedAmount: UInt64 = 10_000_000_000

        XCTAssertEqual(
            PlatformAddressActivityUnitPolicy.duffs(fromCredits: creditedAmount),
            10_000_000)
        XCTAssertTrue(PlatformAddressActivityUnitPolicy.unshieldCoversDelta(
            creditedAmountCredits: creditedAmount,
            observedDeltaDuffs: 10_000_000))
        // Non-positive deltas are never own-operation residue.
        XCTAssertFalse(PlatformAddressActivityUnitPolicy.unshieldCoversDelta(
            creditedAmountCredits: creditedAmount,
            observedDeltaDuffs: 0))
        XCTAssertFalse(PlatformAddressActivityUnitPolicy.unshieldCoversDelta(
            creditedAmountCredits: creditedAmount,
            observedDeltaDuffs: -1))
        // A credits-vs-duffs unit mixup must never pass as a match.
        XCTAssertFalse(PlatformAddressActivityUnitPolicy.unshieldCoversDelta(
            creditedAmountCredits: creditedAmount,
            observedDeltaDuffs: Int64(creditedAmount)))
    }

    func testOwnUnshieldSuppressionAcceptsOnlyLiveUnshieldWithPlatformCounterparty() {
        XCTAssertTrue(PlatformAddressActivityUnitPolicy.isOwnUnshieldCandidate(
            kindTag: ShieldedActivityItem.Kind.unshield.rawValue,
            counterpartyLength: 21))
        XCTAssertFalse(PlatformAddressActivityUnitPolicy.isOwnUnshieldCandidate(
            kindTag: ShieldedActivityItem.Kind.shieldedSpend.rawValue,
            counterpartyLength: 21))
        XCTAssertFalse(PlatformAddressActivityUnitPolicy.isOwnUnshieldCandidate(
            kindTag: ShieldedActivityItem.Kind.shieldedSpend.rawValue,
            counterpartyLength: 43))
        XCTAssertFalse(PlatformAddressActivityUnitPolicy.isOwnUnshieldCandidate(
            kindTag: ShieldedActivityItem.Kind.received.rawValue,
            counterpartyLength: 21))
    }

    func testOwnUnshieldSuppressionDoesNotMatchAnExternalReceive() {
        // Different address: never suppressed, whatever the amount.
        XCTAssertFalse(PlatformAddressActivityUnitPolicy.unshieldResidueMatches(
            destinationAddress: "tdash1own",
            observedAddress: "tdash1external",
            creditedAmountCredits: 10_000_000_000,
            observedDeltaDuffs: 10_000_000))
        // Same address, delta LARGER than the credited principal: more
        // money arrived than the own unshield explains — not residue.
        XCTAssertFalse(PlatformAddressActivityUnitPolicy.unshieldResidueMatches(
            destinationAddress: "tdash1own",
            observedAddress: "tdash1own",
            creditedAmountCredits: 10_000_000_000,
            observedDeltaDuffs: 10_000_001))
    }

    func testOwnUnshieldSuppressionCoversTopUpResidue() {
        // Shielded identity top-up: unshield lands 0.05, the top-up claims
        // most of it before the next sync, so the observed delta is the
        // small remainder — still the own operation's residue.
        XCTAssertTrue(PlatformAddressActivityUnitPolicy.unshieldResidueMatches(
            destinationAddress: "tdash1own",
            observedAddress: "tdash1own",
            creditedAmountCredits: 5_000_000_000,
            observedDeltaDuffs: 198_000))
        // The full principal (no follow-on spend) still matches.
        XCTAssertTrue(PlatformAddressActivityUnitPolicy.unshieldResidueMatches(
            destinationAddress: "tdash1own",
            observedAddress: "tdash1own",
            creditedAmountCredits: 5_000_000_000,
            observedDeltaDuffs: 5_000_000))
    }

    func testPlatformActivityUnitMigrationKeepsPrereleaseVersion() {
        XCTAssertEqual(NormalizePlatformAddressActivityUnits().version, 20260727140000)
    }

    func testPlatformActivityInitialBaselineIncludesZeroBalanceAddresses() {
        let balances = PlatformAddressActivityUnitPolicy.initialBaselineBalances(addresses: [
            DerivedPlatformAddress(
                address: "tdash1zero",
                accountIndex: 0,
                addressIndex: 0,
                isUsed: false,
                balance: 0),
            DerivedPlatformAddress(
                address: "tdash1funded",
                accountIndex: 0,
                addressIndex: 1,
                isUsed: true,
                balance: 5_000),
        ])

        XCTAssertEqual(balances["tdash1zero"], 0)
        XCTAssertEqual(balances["tdash1funded"], 5)
    }

    func testReceiveFilterAcceptsOnlySDKClassifiedExternalReceives() {
        XCTAssertTrue(ReceivedAtAddressTransactionFilter.matches(
            direction: .received,
            ownOutputAddresses: ["yReceive"],
            address: "yReceive"))
        XCTAssertFalse(ReceivedAtAddressTransactionFilter.matches(
            direction: .moved,
            ownOutputAddresses: ["yReceive"],
            address: "yReceive"))
        XCTAssertFalse(ReceivedAtAddressTransactionFilter.matches(
            direction: .received,
            ownOutputAddresses: ["yDifferent"],
            address: "yReceive"))
    }

    func testReceiveCoreContextMappingAndStatusNeverRegresses() {
        XCTAssertEqual(ReceiveReceiptPolicy.coreStatus(context: 0), .mempool)
        XCTAssertEqual(ReceiveReceiptPolicy.coreStatus(context: 1), .instantSend)
        XCTAssertEqual(ReceiveReceiptPolicy.coreStatus(context: 2), .inBlock)
        XCTAssertEqual(ReceiveReceiptPolicy.coreStatus(context: 3), .chainLocked)
        XCTAssertNil(ReceiveReceiptPolicy.coreStatus(context: 4))
        XCTAssertEqual(
            ReceiveReceiptPolicy.strongestStatus(
                current: .inBlock,
                observed: .mempool),
            .inBlock)
    }

    func testReceiveShieldedCooldownSkipIsNotProjected() {
        XCTAssertFalse(ReceiveReceiptPolicy.shouldProjectShieldedResult(
            success: true,
            cooldownSkip: true))
        XCTAssertFalse(ReceiveReceiptPolicy.shouldProjectShieldedResult(
            success: false,
            cooldownSkip: false))
        XCTAssertTrue(ReceiveReceiptPolicy.shouldProjectShieldedResult(
            success: true,
            cooldownSkip: false))
    }

    func testAttendedPlatformRefreshRequiresRunningAvailableAccount() {
        XCTAssertFalse(ReceiveReceiptPolicy.canRefreshPlatform(
            isRunning: false,
            availability: .available))
        XCTAssertFalse(ReceiveReceiptPolicy.canRefreshPlatform(
            isRunning: true,
            availability: .unknown))
        XCTAssertFalse(ReceiveReceiptPolicy.canRefreshPlatform(
            isRunning: true,
            availability: .unavailable))
        XCTAssertTrue(ReceiveReceiptPolicy.canRefreshPlatform(
            isRunning: true,
            availability: .available))
    }

    func testCoreToShieldedPoolFeeDuffsRoundsUpToCoverTheCreditFee() {
        // A 200-credit remainder rounds up to the next whole duff…
        XCTAssertEqual(
            CoreToShieldedAmountPolicy.poolFeeDuffs(poolFeeCredits: 212_851_200),
            212_852)
        // …while an exact duff multiple must NOT gain a spurious +1.
        XCTAssertEqual(
            CoreToShieldedAmountPolicy.poolFeeDuffs(poolFeeCredits: 212_851_000),
            212_851)
    }

    func testCoreToShieldedLockValueIsAmountPlusRoundedUpFee() {
        // Fee-on-top: the lock delivers the full typed amount to the pool.
        XCTAssertEqual(
            CoreToShieldedAmountPolicy.lockValueDuffs(
                forAmountDuffs: 1_000_000,
                poolFeeCredits: 212_851_200),
            1_212_852)
    }

    func testCoreToShieldedLockValueFailsClosedOnOverflow() {
        XCTAssertNil(
            CoreToShieldedAmountPolicy.lockValueDuffs(
                forAmountDuffs: UInt64.max,
                poolFeeCredits: 212_851_200))
    }

    // MARK: Core → Platform static reserve policy
    //
    // Pure reserve math for the DPP static address-funding floor. Runtime
    // failure to resolve the SDK estimate is ViewModel/coordinator state
    // handled in `InternalTransferViewModel` and exercised by the testnet
    // smoke while the unit-test target stays broken.

    private static let addressFundingReserveCredits: UInt64 = 62_000_000

    func testCoreToPlatformReserveIsTheRoundedUpStaticFundingFee() {
        XCTAssertEqual(
            CoreToPlatformAmountPolicy.reserveDuffs(
                forAmountDuffs: 5_000_000,
                reserveCredits: Self.addressFundingReserveCredits),
            62_000)
        // An exact duff multiple must NOT gain a spurious +1.
        XCTAssertEqual(
            CoreToPlatformAmountPolicy.reserveDuffs(reserveCredits: 15_000_000),
            15_000)
        XCTAssertEqual(
            CoreToPlatformAmountPolicy.reserveDuffs(reserveCredits: 15_000_001),
            15_001)
        XCTAssertEqual(
            CoreToPlatformAmountPolicy.lockValueDuffs(
                forAmountDuffs: 5_000_000,
                reserveCredits: Self.addressFundingReserveCredits),
            5_062_000)
    }

    func testCoreToPlatformTinyAmountLocksAmountPlusStaticReserve() {
        let reserve = CoreToPlatformAmountPolicy.reserveDuffs(
            forAmountDuffs: 1,
            reserveCredits: Self.addressFundingReserveCredits)
        XCTAssertEqual(reserve, 62_000)
        let lock = CoreToPlatformAmountPolicy.lockValueDuffs(
            forAmountDuffs: 1,
            reserveCredits: Self.addressFundingReserveCredits)
        XCTAssertEqual(lock, 62_001)
    }

    func testCoreToPlatformMaxAmountLockEqualsTheSpendable() {
        // Confirmation/execution consistency at Max: the amount Max fills
        // (spendable − rounded-up fee) locks EXACTLY the spendable balance
        // — the confirmed Total, the frozen submission lock, and the
        // executed lock all come from `lockValueDuffs`, so they cannot
        // diverge.
        let spendable: UInt64 = 4_043_550_440
        let maxAmount = CoreToPlatformAmountPolicy.maxAmountDuffs(
            spendableDuffs: spendable,
            reserveCredits: Self.addressFundingReserveCredits)
        XCTAssertEqual(maxAmount, spendable - 62_000)
        XCTAssertEqual(
            CoreToPlatformAmountPolicy.lockValueDuffs(
                forAmountDuffs: maxAmount,
                reserveCredits: Self.addressFundingReserveCredits),
            spendable)
    }

    func testCoreToPlatformMaxFailsClosedWhenTheBalanceCannotFund() {
        XCTAssertEqual(
            CoreToPlatformAmountPolicy.maxAmountDuffs(
                spendableDuffs: 62_000,
                reserveCredits: Self.addressFundingReserveCredits),
            0)
        XCTAssertEqual(
            CoreToPlatformAmountPolicy.maxAmountDuffs(
                spendableDuffs: 62_001,
                reserveCredits: Self.addressFundingReserveCredits),
            1)
    }

    func testCoreToPlatformMaxNeverFillsAnAmountContinueRejects() {
        // At the UInt64 boundary the duffs→credits conversion overflows, so
        // an uncapped Max would fill an amount `lockValueDuffs` refuses.
        // Max caps at the largest representable amount instead — every
        // filled amount stays submittable.
        let maxAmount = CoreToPlatformAmountPolicy.maxAmountDuffs(
            spendableDuffs: .max,
            reserveCredits: Self.addressFundingReserveCredits)
        XCTAssertEqual(maxAmount, UInt64.max / 1000)
        XCTAssertNotNil(
            CoreToPlatformAmountPolicy.lockValueDuffs(
                forAmountDuffs: maxAmount,
                reserveCredits: Self.addressFundingReserveCredits))
    }

    func testCoreToPlatformMaxHeldBackExcludesTheFundingReserve() {
        // The held-back notice describes what STAYS in Core after the Max
        // lock executes. The reserve leaves Core inside the lock, so it
        // must never be counted as held back.
        let spendable: UInt64 = 4_043_550_440
        let maxAmount = CoreToPlatformAmountPolicy.maxAmountDuffs(
            spendableDuffs: spendable,
            reserveCredits: Self.addressFundingReserveCredits)

        // Whole balance spendable: Max locks all of it — nothing stays in
        // Core, so no notice.
        XCTAssertNil(
            CoreToPlatformAmountPolicy.maxHeldBackDuffs(
                coreBalanceDuffs: spendable,
                maxAmountDuffs: maxAmount,
                reserveCredits: Self.addressFundingReserveCredits))

        // With unconfirmed coins on top of the spendable envelope, the
        // held-back value is exactly those coins.
        let unconfirmed: UInt64 = 123_456
        XCTAssertEqual(
            CoreToPlatformAmountPolicy.maxHeldBackDuffs(
                coreBalanceDuffs: spendable + unconfirmed,
                maxAmountDuffs: maxAmount,
                reserveCredits: Self.addressFundingReserveCredits),
            unconfirmed)
    }

    func testCoreToPlatformLockValueFailsClosedOnOverflow() {
        // amount × 1000 credits overflows.
        XCTAssertNil(
            CoreToPlatformAmountPolicy.reserveDuffs(
                forAmountDuffs: UInt64.max,
                reserveCredits: Self.addressFundingReserveCredits))
        XCTAssertNil(
            CoreToPlatformAmountPolicy.lockValueDuffs(
                forAmountDuffs: UInt64.max,
                reserveCredits: Self.addressFundingReserveCredits))
        // The largest amount whose credits fit still resolves (amount +
        // reserve cannot overflow once amount × 1000 fits — the checked
        // add in `lockValueDuffs` is defensive).
        let nearMax = UInt64.max / 1000
        XCTAssertNotNil(
            CoreToPlatformAmountPolicy.lockValueDuffs(
                forAmountDuffs: nearMax,
                reserveCredits: Self.addressFundingReserveCredits))
    }

    func testCoreToPlatformAddressPairUsesTwoUnusedP2PKHAddresses() throws {
        let used = try platformFundingAddress(
            hashByte: 0x01,
            addressIndex: 0,
            isUsed: true)
        let recipient = try platformFundingAddress(hashByte: 0x02, addressIndex: 1)
        let remainder = try platformFundingAddress(hashByte: 0x03, addressIndex: 2)

        let pair = try PlatformAddressSyncCoordinator.resolveCoreToPlatformAddressPair(
            from: [remainder, used, recipient])

        XCTAssertEqual(pair.recipient.row, recipient)
        XCTAssertEqual(pair.remainder.row, remainder)
    }

    func testCoreToPlatformAddressPairFallsBackToUsedRemainderAddress() throws {
        let recipient = try platformFundingAddress(hashByte: 0x01, addressIndex: 0)
        let usedRemainder = try platformFundingAddress(
            hashByte: 0x02,
            addressIndex: 1,
            isUsed: true)

        let pair = try PlatformAddressSyncCoordinator.resolveCoreToPlatformAddressPair(
            from: [usedRemainder, recipient])

        XCTAssertEqual(pair.recipient.row, recipient)
        XCTAssertEqual(pair.remainder.row, usedRemainder)
    }

    func testCoreToPlatformAddressPairRequiresTwoP2PKHAddresses() throws {
        let recipient = try platformFundingAddress(hashByte: 0x01, addressIndex: 0)
        let p2shOnly = try platformFundingAddress(
            typeByte: 0x80,
            hashByte: 0x02,
            addressIndex: 1)

        XCTAssertThrowsError(
            try PlatformAddressSyncCoordinator.resolveCoreToPlatformAddressPair(
                from: [p2shOnly, recipient]))
    }

    private func platformFundingAddress(
        typeByte: UInt8 = 0xb0,
        hashByte: UInt8,
        accountIndex: UInt32 = 0,
        addressIndex: UInt32,
        isUsed: Bool = false
    ) throws -> DerivedPlatformAddress {
        let payload = Data([typeByte] + Array(repeating: hashByte, count: 20))
        let address = try XCTUnwrap(Bech32m.encode(hrp: "tdash", data: payload))
        return DerivedPlatformAddress(
            address: address,
            accountIndex: accountIndex,
            addressIndex: addressIndex,
            isUsed: isUsed,
            balance: 0)
    }

    func testShieldedSweepChoosesPrefixWithLargestNetPayout() {
        let fees: [Int: UInt64] = [2: 100, 3: 150]

        let candidate = ShieldedSweepPlanner.bestCandidate(
            noteValues: [1_000, 1_000, 1],
            feeForActions: { fees[$0] })

        XCTAssertEqual(
            candidate,
            ShieldedSweepCandidate(
                amountCredits: 1_900,
                inputCredits: 2_000,
                feeCredits: 100,
                noteCount: 2))
        XCTAssertEqual(
            ShieldedSweepPlanner.revalidate(
                noteValues: [1_000, 1_000, 1],
                amountCredits: 1_900,
                feeForActions: { fees[$0] }),
            candidate)
    }

    func testShieldedSweepUsesSpendablePrefixWhenFullPrefixCannotPayFee() {
        let notes = [UInt64(200), 100] + Array(repeating: UInt64(1), count: 14)

        let candidate = ShieldedSweepPlanner.bestCandidate(
            noteValues: notes,
            feeForActions: { actions in actions <= 2 ? 100 : 1_000 })

        XCTAssertEqual(
            candidate,
            ShieldedSweepCandidate(
                amountCredits: 200,
                inputCredits: 300,
                feeCredits: 100,
                noteCount: 2))
    }

    func testShieldedSweepStopsAtTheActionBudget() {
        // The 20 KiB `max_state_transition_size` ceiling, not the 16-action
        // consensus cap, is what bounds a bundle: a 7-action transition is
        // ~21,699 B and DAPI rejects it. The planner must stop at the budget
        // even when every further note would raise the payout.
        let notes = Array(repeating: UInt64(1_000), count: 12)
        let budget = ShieldedActionBudget.maxActionsPerTransition

        let candidate = ShieldedSweepPlanner.bestCandidate(
            noteValues: notes,
            feeForActions: { _ in 100 })

        XCTAssertEqual(candidate?.noteCount, budget)
        XCTAssertEqual(candidate?.inputCredits, UInt64(budget) * 1_000)
        XCTAssertEqual(candidate?.amountCredits, UInt64(budget) * 1_000 - 100)
    }

    func testShieldedSweepSkipsNotesWorthLessThanTheirAction() {
        // A note below the marginal fee of the action that would spend it
        // lowers the payout, so the planner must leave it. The 1-credit note
        // here is exactly that case: taking it would cost 50 and gain 1.
        let fees: [Int: UInt64] = [2: 100, 3: 150]

        let candidate = ShieldedSweepPlanner.bestCandidate(
            noteValues: [1_000, 500, 1],
            feeForActions: { fees[$0] })

        XCTAssertEqual(candidate?.noteCount, 2)
        XCTAssertEqual(candidate?.inputCredits, 1_500)
        XCTAssertEqual(candidate?.amountCredits, 1_400)

        // And a follow-up sweep of that leftover pays out nothing, which is
        // what tells the UI to stop inviting the user to retry.
        XCTAssertNil(
            ShieldedSweepPlanner.bestCandidate(
                noteValues: [1],
                feeForActions: { fees[$0] }))
    }

    func testShieldedSpendableBalanceSubtractsFeeReserve() {
        XCTAssertEqual(
            TransferSpendAmountPolicy.spendableCredits(
                balanceCredits: 10_000_000_000,
                feeReserveCredits: 2_000_000_000),
            8_000_000_000)
        XCTAssertEqual(
            TransferSpendAmountPolicy.spendableCredits(
                balanceCredits: 1_000_000_000,
                feeReserveCredits: 2_000_000_000),
            0)
    }

    func testIdentityWithdrawalMinimumFeeMirrorsProtocolMinimums() {
        // STATE_TRANSITION_MIN_FEES_VERSION1: identity_credit_withdrawal.
        XCTAssertEqual(
            IdentityWithdrawViewModel.minimumFeeCredits(target: .transparent),
            400_000_000)
        XCTAssertEqual(
            Decimal(IdentityWithdrawViewModel.minimumFeeCredits(target: .transparent)) / 100_000_000_000,
            Decimal(string: "0.004"))
        // credit_transfer_to_addresses + one address_funds_transfer_output_cost.
        XCTAssertEqual(
            IdentityWithdrawViewModel.minimumFeeCredits(target: .platform),
            6_500_000)
        XCTAssertEqual(
            Decimal(IdentityWithdrawViewModel.minimumFeeCredits(target: .platform)) / 100_000_000_000,
            Decimal(string: "0.000065"))
    }

    func testTypedTextFitsPrecisionStopsBelowOneDuffAndOneCent() {
        XCTAssertTrue(InternalTransferViewModel.typedTextFitsPrecision("1", unit: .dash))
        XCTAssertTrue(InternalTransferViewModel.typedTextFitsPrecision("0.", unit: .dash))
        XCTAssertTrue(InternalTransferViewModel.typedTextFitsPrecision("0.00000001", unit: .dash))
        XCTAssertFalse(InternalTransferViewModel.typedTextFitsPrecision("0.000000001", unit: .dash))
        XCTAssertTrue(InternalTransferViewModel.typedTextFitsPrecision("0,00000001", unit: .dash))
        XCTAssertFalse(InternalTransferViewModel.typedTextFitsPrecision("0,000000001", unit: .dash))

        XCTAssertTrue(InternalTransferViewModel.typedTextFitsPrecision("12.34", unit: .fiat))
        XCTAssertFalse(InternalTransferViewModel.typedTextFitsPrecision("12.345", unit: .fiat))
        XCTAssertTrue(InternalTransferViewModel.typedTextFitsPrecision("12,34", unit: .fiat))
        XCTAssertFalse(InternalTransferViewModel.typedTextFitsPrecision("12,345", unit: .fiat))
    }

    func testTypedAmountIsWrittenWithTheGivenSeparatorOnly() {
        for separator in [".", ","] {
            func typed(_ value: String, _ digits: Int) -> String {
                InternalTransferViewModel.formatTyped(
                    Decimal(string: value)!, fractionDigits: digits, decimalSeparator: separator)
            }
            XCTAssertEqual(typed("17.41", 2), "17\(separator)41")
            XCTAssertEqual(typed("1234567.5", 2), "1234567\(separator)5", "no grouping, no trailing zero")
            XCTAssertEqual(typed("3", 2), "3")
            XCTAssertEqual(typed("0.00000001", 8), "0\(separator)00000001")
        }
    }

    func testTypedDecimalSeparatorIsTheRegionsWhenTheFieldsCanReadIt() {
        XCTAssertEqual(InternalTransferViewModel.typedDecimalSeparator(for: Locale(identifier: "en_US")), ".")
        XCTAssertEqual(InternalTransferViewModel.typedDecimalSeparator(for: Locale(identifier: "be_BY")), ",")
        XCTAssertEqual(InternalTransferViewModel.typedDecimalSeparator(for: Locale(identifier: "ar_EG")), ".")
    }

    /// A converted amount shares the field with what the keypad types and is compared with Confirm, so it is written
    /// with the region's separator. Run with `-testRegion BY` to check a comma region.
    func testConvertedAmountUsesTheRegionsDecimalSeparator() throws {
        let separator = try XCTUnwrap(Locale.current.decimalSeparator)
        try XCTSkipUnless([".", ","].contains(separator), "the amount fields read only a dot and a comma")
        XCTAssertEqual(
            InternalTransferViewModel.formatTyped(Decimal(string: "17.41")!, fractionDigits: 2), "17\(separator)41")
    }

    func testPlatformShieldScreenshotRegressionUsesSDKSelectableCapacity() {
        let capacity = PlatformShieldCapacity(
            canShield: true,
            accountBalanceCredits: 3_921_114_000,
            usableBalanceCredits: 3_623_849_220,
            feeReserveCredits: 1_000_000_000,
            maxShieldableCredits: 2_623_849_220)

        // Old aggregate-balance Max from the report must be rejected.
        XCTAssertFalse(PlatformShieldAmountPolicy.canSubmit(
            requestedCredits: 2_921_114_000,
            capacity: capacity))
        // The displayed Max is the SDK ceiling floored to whole duffs.
        XCTAssertEqual(
            PlatformShieldAmountPolicy.maximumDuffs(capacity: capacity),
            2_623_849)
        XCTAssertTrue(PlatformShieldAmountPolicy.canSubmit(
            requestedCredits: 2_623_849_000,
            capacity: capacity))
    }

    func testPlatformShieldRejectsOneDuffAboveDisplayedMax() {
        let capacity = PlatformShieldCapacity(
            canShield: true,
            accountBalanceCredits: 3_921_114_000,
            usableBalanceCredits: 3_623_849_220,
            feeReserveCredits: 1_000_000_000,
            maxShieldableCredits: 2_623_849_220)

        XCTAssertFalse(PlatformShieldAmountPolicy.canSubmit(
            requestedCredits: 2_623_850_000,
            capacity: capacity))
    }

    func testPlatformShieldRejectsZeroAndUnshieldableCapacity() {
        let unshieldable = PlatformShieldCapacity(
            canShield: false,
            accountBalanceCredits: 3_921_114_000,
            usableBalanceCredits: 0,
            feeReserveCredits: 1_000_000_000,
            maxShieldableCredits: 0,
            reason: "insufficient headroom")

        XCTAssertEqual(
            PlatformShieldAmountPolicy.maximumDuffs(capacity: unshieldable),
            0)
        XCTAssertFalse(PlatformShieldAmountPolicy.canSubmit(
            requestedCredits: 1_000,
            capacity: unshieldable))

        let shieldable = PlatformShieldCapacity(
            canShield: true,
            accountBalanceCredits: 3_921_114_000,
            usableBalanceCredits: 3_623_849_220,
            feeReserveCredits: 1_000_000_000,
            maxShieldableCredits: 2_623_849_220)
        XCTAssertFalse(PlatformShieldAmountPolicy.canSubmit(
            requestedCredits: 0,
            capacity: shieldable))
    }

    func testPlatformShieldMaxFloorsSubDuffCredits() {
        let capacity = PlatformShieldCapacity(
            canShield: true,
            accountBalanceCredits: 5_000,
            usableBalanceCredits: 5_000,
            feeReserveCredits: 1_000,
            maxShieldableCredits: 3_999)

        XCTAssertEqual(
            PlatformShieldAmountPolicy.maximumDuffs(capacity: capacity),
            3)
    }

    func testPlatformShieldFailsClosedWithoutResolvedPreflight() {
        XCTAssertFalse(PlatformShieldAmountPolicy.canSubmit(
            requestedCredits: 1_000,
            capacity: nil))
    }

    func testPlatformShieldStaleCacheWaitsForBalancePublication() {
        XCTAssertFalse(PlatformShieldAmountPolicy.shouldRefreshPreflight(
            after: .other,
            awaitingPlatformResync: true))
        XCTAssertTrue(PlatformShieldAmountPolicy.shouldRefreshPreflight(
            after: .balancePublished,
            awaitingPlatformResync: true))
        XCTAssertTrue(PlatformShieldAmountPolicy.shouldRefreshPreflight(
            after: .other,
            awaitingPlatformResync: false))
        XCTAssertTrue(PlatformShieldAmountPolicy.awaitingPlatformResync(
            current: true,
            after: .other))
        XCTAssertFalse(PlatformShieldAmountPolicy.awaitingPlatformResync(
            current: true,
            after: .balancePublished))
        XCTAssertTrue(PlatformShieldAmountPolicy.shouldStartManualResync(
            awaitingPlatformResync: true,
            retryInFlight: false))
        XCTAssertFalse(PlatformShieldAmountPolicy.shouldStartManualResync(
            awaitingPlatformResync: true,
            retryInFlight: true))
        XCTAssertFalse(PlatformShieldAmountPolicy.shouldStartManualResync(
            awaitingPlatformResync: false,
            retryInFlight: false))
    }

    func testPlatformShieldCapacityChangeUpdatesOnlyMaxDerivedAmount() {
        XCTAssertEqual(
            PlatformShieldAmountPolicy.amountAfterCapacityChange(
                currentDuffs: 2_921_114,
                wasMaxDerived: true,
                maxShieldableCredits: 2_623_849_220),
            2_623_849)
        XCTAssertEqual(
            PlatformShieldAmountPolicy.amountAfterCapacityChange(
                currentDuffs: 2_700_000,
                wasMaxDerived: false,
                maxShieldableCredits: 2_623_849_220),
            2_700_000)
        // A typed insufficient-balance failure followed by a failed preflight
        // must not invent a zero Max or silently alter the confirmed value.
        XCTAssertEqual(
            PlatformShieldAmountPolicy.amountAfterCapacityChange(
                currentDuffs: 2_921_114,
                wasMaxDerived: true,
                maxShieldableCredits: nil),
            2_921_114)
    }

    func testShieldedInsufficientBalanceMessageUsesSpendableAmount() {
        let message = TransferSpendAmountPolicy.insufficientBalanceMessage(
            balanceName: "Shielded",
            requestedCredits: 8_000_000_001,
            balanceCredits: 10_000_000_000,
            feeReserveCredits: 2_000_000_000)

        // Short on purpose: the From card already shows which balance fell short and by
        // how much, so the amount row carries only the verdict.
        XCTAssertEqual(message, "Insufficient balance")
        XCTAssertNil(
            TransferSpendAmountPolicy.insufficientBalanceMessage(
                balanceName: "Shielded",
                requestedCredits: 8_000_000_000,
                balanceCredits: 10_000_000_000,
                feeReserveCredits: 2_000_000_000))
    }

    func testDuffDenominatedInsufficientBalanceMessageNamesTheBalance() {
        let message = TransferSpendAmountPolicy.insufficientBalanceMessage(
            balanceName: "Transparent",
            requestedDuffs: 50_000_000,
            spendableDuffs: 40_000_000)

        XCTAssertEqual(message, "Insufficient balance")
        XCTAssertNil(
            TransferSpendAmountPolicy.insufficientBalanceMessage(
                balanceName: "Transparent",
                requestedDuffs: 40_000_000,
                spendableDuffs: 40_000_000))
    }

    func testUniqueWithdrawalAddressMatchesDespiteRestoreTimeAndAmountSkew() {
        let activityDate = Date(timeIntervalSince1970: 1_000_000)

        XCTAssertEqual(
            CoreWithdrawalReceiptMatchPolicy.selectedIndex(
                withdrawnAmountDuffs: 2_000 + WithdrawalCoreFee.feeDuffs,
                activityDate: activityDate,
                candidates: [
                    CoreWithdrawalReceiptCandidate(
                        amountDuffs: 1_950,
                        date: activityDate.addingTimeInterval(-172_800)),
                ]),
            0)
    }

    func testReusedWithdrawalAddressUsesUniqueAmountAndTimeMatch() {
        let activityDate = Date(timeIntervalSince1970: 1_000_000)

        XCTAssertEqual(
            CoreWithdrawalReceiptMatchPolicy.selectedIndex(
                withdrawnAmountDuffs: 2_000 + WithdrawalCoreFee.feeDuffs,
                activityDate: activityDate,
                candidates: [
                    CoreWithdrawalReceiptCandidate(
                        amountDuffs: 2_000,
                        date: activityDate.addingTimeInterval(-172_800)),
                    CoreWithdrawalReceiptCandidate(
                        amountDuffs: 2_000,
                        date: activityDate.addingTimeInterval(60)),
                ]),
            1)
    }

    func testAmbiguousReusedWithdrawalAddressRemainsPending() {
        let activityDate = Date(timeIntervalSince1970: 1_000_000)
        let candidates = [
            CoreWithdrawalReceiptCandidate(
                amountDuffs: 2_000,
                date: activityDate.addingTimeInterval(60)),
            CoreWithdrawalReceiptCandidate(
                amountDuffs: 2_000,
                date: activityDate.addingTimeInterval(120)),
        ]

        XCTAssertNil(
            CoreWithdrawalReceiptMatchPolicy.selectedIndex(
                withdrawnAmountDuffs: 2_000 + WithdrawalCoreFee.feeDuffs,
                activityDate: activityDate,
                candidates: candidates))
    }
}

final class JoinDashPayRegistrationPolicyTests: XCTestCase {
    func testSDKUsernameWinsWhenLegacyMirrorWasClearedByNetworkSwitch() {
        XCTAssertTrue(
            JoinDashPayRegistrationPolicy.hasRegisteredUsername(
                hasIdentity: true,
                sdkUsername: "alice",
                legacyRegistrationCompleted: false,
                legacyUsername: nil))
    }

    func testLegacyMirrorRemainsACompatibleFallback() {
        XCTAssertTrue(
            JoinDashPayRegistrationPolicy.hasRegisteredUsername(
                hasIdentity: true,
                sdkUsername: nil,
                legacyRegistrationCompleted: true,
                legacyUsername: "alice"))
    }

    func testIdentityWithoutOwnedUsernameStillShowsJoinFlow() {
        XCTAssertFalse(
            JoinDashPayRegistrationPolicy.hasRegisteredUsername(
                hasIdentity: false,
                sdkUsername: nil,
                legacyRegistrationCompleted: false,
                legacyUsername: nil))
    }

    func testLegacyUsernameWithoutCompletionDoesNotSuppressJoinFlow() {
        XCTAssertFalse(
            JoinDashPayRegistrationPolicy.hasRegisteredUsername(
                hasIdentity: true,
                sdkUsername: nil,
                legacyRegistrationCompleted: false,
                legacyUsername: "stale"))
    }

    func testLegacyMirrorCannotLeakAcrossNetworkWithoutIdentity() {
        XCTAssertFalse(
            JoinDashPayRegistrationPolicy.hasRegisteredUsername(
                hasIdentity: false,
                sdkUsername: nil,
                legacyRegistrationCompleted: true,
                legacyUsername: "testnet-alice"))
    }
}

final class JoinDashPayBannerPolicyTests: XCTestCase {
    func testDismissalHidesBannerBeforeIdentityExists() {
        XCTAssertFalse(
            JoinDashPayBannerPolicy.shouldShow(
                contextReady: true,
                syncDone: true,
                dismissed: true,
                hasRegisteredUsername: false,
                hasRegistrationInProgress: false))
    }

    func testEligibleUndismissedWalletShowsBanner() {
        XCTAssertTrue(
            JoinDashPayBannerPolicy.shouldShow(
                contextReady: true,
                syncDone: true,
                dismissed: false,
                hasRegisteredUsername: false,
                hasRegistrationInProgress: false))
    }

    /// The regression this parameter exists for: the instant companion
    /// registers, so the wallet "has a username", while the contested name it
    /// was created alongside is still out for a vote. The row reports that
    /// vote, so it must stay.
    func testPendingVoteKeepsBannerAfterCompanionUsernameRegisters() {
        XCTAssertTrue(
            JoinDashPayBannerPolicy.shouldShow(
                contextReady: true,
                syncDone: true,
                dismissed: false,
                hasRegisteredUsername: true,
                hasRegistrationInProgress: true,
                hasVotePending: true))
    }

    /// Dismissal still wins on Home, which is the only surface with a close
    /// control; More passes `dismissed: false` and so keeps the row.
    func testDismissalHidesTheVotingBanner() {
        XCTAssertFalse(
            JoinDashPayBannerPolicy.shouldShow(
                contextReady: true,
                syncDone: true,
                dismissed: true,
                hasRegisteredUsername: true,
                hasRegistrationInProgress: true,
                hasVotePending: true))
    }

    /// A registered user with no vote pending keeps the row hidden — the
    /// vote flag is the only thing that overrides an existing username.
    func testRegisteredWalletWithoutVoteHidesBanner() {
        XCTAssertFalse(
            JoinDashPayBannerPolicy.shouldShow(
                contextReady: true,
                syncDone: true,
                dismissed: false,
                hasRegisteredUsername: true,
                hasRegistrationInProgress: false))
    }

    func testDismissalStorageIsScopedByNetworkAndWallet() {
        let testnetWalletA = JoinDashPayDismissalScope.storageKey(
            networkRawValue: WalletEnvironment.NetworkKind.testnet.rawValue,
            walletIdHex: "wallet-a")
        let mainnetWalletA = JoinDashPayDismissalScope.storageKey(
            networkRawValue: WalletEnvironment.NetworkKind.mainnet.rawValue,
            walletIdHex: "wallet-a")
        let testnetWalletB = JoinDashPayDismissalScope.storageKey(
            networkRawValue: WalletEnvironment.NetworkKind.testnet.rawValue,
            walletIdHex: "wallet-b")

        XCTAssertNotEqual(testnetWalletA, mainnetWalletA)
        XCTAssertNotEqual(testnetWalletA, testnetWalletB)
        XCTAssertEqual(
            testnetWalletA,
            JoinDashPayDismissalScope.storageKey(
                networkRawValue: WalletEnvironment.NetworkKind.testnet.rawValue,
                walletIdHex: "wallet-a"))
    }
}
