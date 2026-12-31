import SwiftDashSDK
import XCTest
@testable import dashpay

@MainActor
final class PostQuantumAddressSearchTests: XCTestCase {
    private struct Failure: Error {}

    /// Stands in for the SDK: a blocked search returns only when it is released or its task is cancelled.
    private final class FakeSDK {
        var results: [Result<P2pqkhDiscovery, Error>] = []
        var isBlocked = false
        private(set) var searched: [Data] = []
        private(set) var running = 0
        private(set) var mostAtOnce = 0

        func search(_ walletId: Data) async throws -> P2pqkhDiscovery {
            searched.append(walletId)
            running += 1
            mostAtOnce = max(mostAtOnce, running)
            defer { running -= 1 }
            while isBlocked, !Task.isCancelled { await Task.yield() }
            if Task.isCancelled {
                // The step under way is finished first.
                for _ in 0..<5 { await Task.yield() }
                return Self.discovery(.stopped, showsEveryCredit: false)
            }
            return results.isEmpty ? Self.discovery(.complete, showsEveryCredit: true) : try results.removeFirst().get()
        }

        static func discovery(_ end: P2pqkhDiscoveryEnd, showsEveryCredit: Bool) -> P2pqkhDiscovery {
            P2pqkhDiscovery(end: end, derived: 20, passes: 1, showsEveryCredit: showsEveryCredit)
        }
    }

    private let walletId = Data(repeating: 1, count: 32)
    private let otherWalletId = Data(repeating: 2, count: 32)
    private let sdk = FakeSDK()
    private lazy var search = PostQuantumAddressSearch { [sdk] in try await sdk.search($0) }

    private func wait(
        until condition: () -> Bool, _ message: String, file: StaticString = #filePath, line: UInt = #line
    ) async {
        for _ in 0..<10_000 where !condition() { await Task.yield() }
        XCTAssertTrue(condition(), message, file: file, line: line)
    }

    private func waitForTheEnd(file: StaticString = #filePath, line: UInt = #line) async {
        await wait(until: { search.state != .searching && sdk.running == 0 }, "the search ends", file: file, line: line)
    }

    /// Whatever the search would still do by itself has happened after this.
    private func letTasksRun() async {
        for _ in 0..<100 { await Task.yield() }
    }

    // MARK: - Searching

    func testAStartSearchesTheWalletOnceAndLaterBalancePassesDoNot() async {
        search.start(walletId: walletId)
        XCTAssertEqual(search.state, .searching)
        await waitForTheEnd()

        search.balancePassSucceeded()
        search.balancePassSucceeded()
        await letTasksRun()

        XCTAssertEqual(sdk.searched, [walletId])
        XCTAssertEqual(search.state, .ended(FakeSDK.discovery(.complete, showsEveryCredit: true)))
        XCTAssertFalse(search.mayMissCredits)
    }

    func testAFailedSearchRunsOnceMoreAfterABalancePass() async {
        sdk.results = [.failure(Failure()), .failure(Failure())]
        search.start(walletId: walletId)
        await waitForTheEnd()
        XCTAssertEqual(search.state, .failed(willRetry: true))
        XCTAssertFalse(search.mayMissCredits, "it will run again by itself")

        search.balancePassSucceeded()
        await waitForTheEnd()
        XCTAssertEqual(search.state, .failed(willRetry: false))
        XCTAssertTrue(search.mayMissCredits)

        search.balancePassSucceeded()
        await letTasksRun()
        XCTAssertEqual(sdk.searched.count, 2)
    }

    func testARetryThatSucceedsLeavesNoWarning() async {
        sdk.results = [.failure(Failure())]
        search.start(walletId: walletId)
        await waitForTheEnd()

        search.balancePassSucceeded()
        await waitForTheEnd()

        XCTAssertEqual(search.state, .ended(FakeSDK.discovery(.complete, showsEveryCredit: true)))
        XCTAssertFalse(search.mayMissCredits)
    }

    func testANewStartMayRetryAgain() async {
        sdk.results = [.failure(Failure()), .failure(Failure()), .failure(Failure())]
        search.start(walletId: walletId)
        await waitForTheEnd()
        search.balancePassSucceeded()
        await waitForTheEnd()

        search.start(walletId: walletId)
        await waitForTheEnd()

        XCTAssertEqual(search.state, .failed(willRetry: true))
    }

    func testOnlyAnEndThatVouchesForTheBalanceLeavesNoWarning() async {
        let ends: [(P2pqkhDiscoveryEnd, showsEveryCredit: Bool)] = [
            (.complete, true), (.networkWithoutAddressType, true), (.unresolved, false), (.passLimit, false), (.notEnded, false)
        ]
        for (end, showsEveryCredit) in ends {
            sdk.results = [.success(FakeSDK.discovery(end, showsEveryCredit: showsEveryCredit))]
            search.start(walletId: walletId)
            await waitForTheEnd()
            XCTAssertEqual(search.mayMissCredits, !showsEveryCredit, "\(end)")
        }
    }

    /// The manager ends a search itself for a reset or a shutdown.
    func testASearchTheManagerStoppedRunsOnceMore() async {
        for end in [P2pqkhDiscoveryEnd.stopped, .syncClosed] {
            sdk.results = [.success(FakeSDK.discovery(end, showsEveryCredit: false))]
            search.start(walletId: walletId)
            await waitForTheEnd()
            XCTAssertEqual(search.state, .failed(willRetry: true), "\(end)")
        }
    }

    func testANewerSearchWaitsForTheOneItReplaces() async {
        sdk.isBlocked = true
        search.start(walletId: walletId)
        await wait(until: { sdk.running == 1 }, "the first search runs")

        sdk.isBlocked = false
        search.start(walletId: otherWalletId)
        await waitForTheEnd()

        XCTAssertEqual(sdk.searched, [walletId, otherWalletId])
        XCTAssertEqual(sdk.mostAtOnce, 1)
        XCTAssertEqual(search.state, .ended(FakeSDK.discovery(.complete, showsEveryCredit: true)))
    }

    // MARK: - Stopping

    func testAStopWaitsForTheSearchAndNothingRunsAfterIt() async {
        sdk.isBlocked = true
        search.start(walletId: walletId)
        await wait(until: { sdk.running == 1 }, "the search runs")

        await search.stopAndWait()

        XCTAssertEqual(sdk.running, 0)
        XCTAssertNil(search.state)
        search.balancePassSucceeded()
        await letTasksRun()
        XCTAssertEqual(sdk.searched.count, 1)
        XCTAssertNil(search.state)
    }

    func testASearchStoppedBeforeItsFirstStepReadsNoWallet() async {
        search.start(walletId: walletId)
        await search.stopAndWait()

        XCTAssertEqual(sdk.searched, [])
    }

    // MARK: - Pausing

    func testADeletionRunsWhileNoSearchDoesAndTheSearchStartsAgain() async throws {
        sdk.isBlocked = true
        search.start(walletId: walletId)
        await wait(until: { sdk.running == 1 }, "the search runs")

        await search.withSearchPaused {
            XCTAssertEqual(sdk.running, 0)
            sdk.isBlocked = false
            // A search asked for meanwhile waits too.
            search.start(walletId: walletId)
            await letTasksRun()
            XCTAssertEqual(sdk.searched.count, 1)
        }
        await waitForTheEnd()

        XCTAssertEqual(sdk.searched.count, 2)
        XCTAssertEqual(search.state, .ended(FakeSDK.discovery(.complete, showsEveryCredit: true)))
    }

    func testADeletedWalletIsNotSearchedAgain() async {
        sdk.isBlocked = true
        search.start(walletId: walletId)
        await wait(until: { sdk.running == 1 }, "the search runs")

        await search.withSearchPaused {
            search.forget(walletId: otherWalletId)
            XCTAssertEqual(search.state, .searching)
            search.forget(walletId: walletId)
        }
        await letTasksRun()

        XCTAssertEqual(sdk.searched.count, 1)
        XCTAssertNil(search.state)
    }

    func testAFailedDeletionStartsTheSearchAgain() async {
        sdk.isBlocked = true
        search.start(walletId: walletId)
        await wait(until: { sdk.running == 1 }, "the search runs")

        do {
            try await search.withSearchPaused {
                sdk.isBlocked = false
                throw Failure()
            }
            XCTFail("the deletion's error is passed on")
        } catch {
            XCTAssertTrue(error is Failure)
        }
        await waitForTheEnd()

        XCTAssertEqual(sdk.searched.count, 2)
    }

    func testAPauseDoesNotRepeatASearchThatEnded() async {
        search.start(walletId: walletId)
        await waitForTheEnd()

        await search.withSearchPaused {}
        search.setInBackground(true)
        search.setInBackground(false)
        await letTasksRun()

        XCTAssertEqual(sdk.searched.count, 1)
    }

    func testTheSearchStopsInTheBackgroundAndGoesOnAfterIt() async {
        sdk.isBlocked = true
        search.start(walletId: walletId)
        await wait(until: { sdk.running == 1 }, "the search runs")

        search.setInBackground(true)
        await wait(until: { sdk.running == 0 }, "the search stops")
        XCTAssertEqual(search.state, .searching)
        sdk.isBlocked = false
        search.setInBackground(false)
        await waitForTheEnd()

        XCTAssertEqual(sdk.searched.count, 2)
        XCTAssertEqual(search.state, .ended(FakeSDK.discovery(.complete, showsEveryCredit: true)))
    }
}
