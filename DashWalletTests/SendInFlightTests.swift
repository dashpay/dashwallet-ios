//
//  SendInFlightTests.swift
//  DashWalletTests
//
//  Copyright © 2026 Dash Core Group. All rights reserved.
//

import SwiftDashSDK
import XCTest
@testable import dashpay

/// One confirmed send waits for the network at a time: a second one is refused, before the PIN
/// and at the broadcast, and the slot is free again as soon as the first send ends, however it
/// ends.
final class SendInFlightTests: XCTestCase {
    /// The host app shares the slot: a runtime stop it runs (a launch-time reset on a simulator
    /// that holds a wallet) keeps the slot closed for a while. Wait for it, with a bound.
    override func setUp() async throws {
        try await super.setUp()
        let deadline = Date().addingTimeInterval(60)
        while SendInFlight.currentRefusal != nil, Date() < deadline {
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTAssertNil(SendInFlight.currentRefusal, "the host app kept the send slot closed")
    }

    override func tearDown() {
        // A failed test must not leave the slot held for the next one.
        if SendInFlight.isActive { SendInFlight.end() }
        super.tearDown()
    }

    func testASecondClaimIsRefusedUntilTheFirstEnds() throws {
        try SendInFlight.begin()
        XCTAssertTrue(SendInFlight.isActive)
        XCTAssertThrowsError(try SendInFlight.begin()) { error in
            XCTAssertTrue(SendInFlight.isRefusal(error as NSError))
        }
        XCTAssertThrowsError(try SendInFlight.refuseIfActive())

        SendInFlight.end()
        XCTAssertFalse(SendInFlight.isActive)
        XCTAssertNoThrow(try SendInFlight.refuseIfActive())
    }

    func testHoldingReleasesTheSlotWhenTheWorkThrows() async {
        struct Failure: Error {}
        do {
            _ = try await SendInFlight.holding { () async throws -> Int in
                XCTAssertTrue(SendInFlight.isActive)
                throw Failure()
            }
            XCTFail("the work's error was swallowed")
        } catch {
            XCTAssertTrue(error is Failure)
        }
        XCTAssertFalse(SendInFlight.isActive)
    }

    func testHoldingRefusesWhileAnotherSendWaits() async throws {
        try SendInFlight.begin()
        var ran = false
        do {
            _ = try await SendInFlight.holding { () async throws -> Int in
                ran = true
                return 0
            }
            XCTFail("a second send started")
        } catch {
            XCTAssertTrue(SendInFlight.isRefusal(error as NSError))
        }
        XCTAssertFalse(ran)
        XCTAssertTrue(SendInFlight.isActive, "the refused claim released the first send's slot")
    }

    /// While one prepared send waits for the network, another is refused both by the check that
    /// runs before the PIN and at its own broadcast, and never reaches the network.
    func testASecondPreparedSendIsRefusedWhileTheFirstWaits() throws {
        let firstIsWaiting = DispatchSemaphore(value: 0)
        let releaseFirst = DispatchSemaphore(value: 0)
        let first = prepared(hashByte: 0xa1) {
            firstIsWaiting.signal()
            _ = releaseFirst.wait(timeout: .now() + 10)
            return .accepted(txid: String(repeating: "a1", count: 32))
        }
        // Every exit, a failed assertion's included, lets the first send's worker finish.
        defer { releaseFirst.signal() }
        var secondReachedTheNetwork = false
        let second = prepared(hashByte: 0xa2) {
            secondReachedTheNetwork = true
            return .accepted(txid: String(repeating: "a2", count: 32))
        }

        let firstDone = expectation(description: "first send's outcome")
        DispatchQueue.global().async {
            do {
                try first.broadcast()
            } catch {
                XCTFail("the first send failed: \(error)")
            }
            firstDone.fulfill()
        }
        guard firstIsWaiting.wait(timeout: .now() + 5) == .success else {
            XCTFail("the first send never reached the network")
            return
        }

        XCTAssertThrowsError(try second.checkSendable()) { XCTAssertTrue(SendInFlight.isRefusal($0 as NSError)) }
        XCTAssertThrowsError(try second.broadcast()) { XCTAssertTrue(SendInFlight.isRefusal($0 as NSError)) }
        XCTAssertFalse(secondReachedTheNetwork)

        releaseFirst.signal()
        wait(for: [firstDone], timeout: 5)
        XCTAssertFalse(SendInFlight.isActive)
        XCTAssertNoThrow(try second.checkSendable())
    }

    /// The Send screen shows the wait on its button exactly while a send waits for the network,
    /// and holds the step for that time.
    @MainActor
    func testTheSendScreenShowsTheWaitWhileASendWaits() throws {
        // Notifications an earlier test queued on the main queue are delivered first.
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        let viewModel = SendViewModel()
        var busy: [Bool] = []
        let watching = viewModel.isSendBusyPublisher.sink { busy.append($0) }
        defer { watching.cancel() }
        XCTAssertFalse(viewModel.isSendWaitingForNetwork)

        try SendInFlight.begin()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertTrue(viewModel.isSendWaitingForNetwork)

        SendInFlight.end()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertFalse(viewModel.isSendWaitingForNetwork)
        XCTAssertEqual(busy, [false, true, false])
    }

    func testAFailedBroadcastReleasesTheSlot() {
        let send = prepared(hashByte: 0xa3) { .rejected(txid: String(repeating: "a3", count: 32), reason: "not started") }
        XCTAssertThrowsError(try send.broadcast())
        XCTAssertFalse(SendInFlight.isActive)
    }

    /// A runtime stop waits for the send holding the slot, and no send starts until it is done.
    func testARuntimeStopWaitsForTheSendAndRefusesNewOnes() async throws {
        try SendInFlight.begin()
        guard let inFlight = SendInFlight.currentRefusal else {
            SendInFlight.end()
            return XCTFail("a held slot gave no refusal")
        }
        let isStopping = { (error: Error) -> Bool in
            let error = error as NSError
            return SendInFlight.isRefusal(error) && error.code != inFlight.code
        }
        let proceeded = Flag()
        let stop = Task {
            await SendInFlight.closeForRuntimeStop()
            proceeded.set()
        }

        // Wait (bounded) until the stop has closed the slot.
        var closed = false
        for _ in 0..<250 {
            if let refusal = SendInFlight.currentRefusal, isStopping(refusal) {
                closed = true
                break
            }
            await Task.yield()
            usleep(20_000)
        }
        XCTAssertTrue(closed, "the stop never closed the slot")
        XCTAssertFalse(proceeded.isSet, "the stop went on while the send still waited")
        XCTAssertThrowsError(try SendInFlight.begin()) { error in
            XCTAssertTrue(isStopping(error), "\(error)")
        }

        // The send's outcome lets the stop go on; until the stop is done no send starts.
        SendInFlight.end()
        await stop.value
        XCTAssertTrue(proceeded.isSet)
        XCTAssertThrowsError(try SendInFlight.begin()) { error in
            XCTAssertTrue(isStopping(error), "\(error)")
        }
        XCTAssertThrowsError(try SendInFlight.refuseIfActive()) { error in
            XCTAssertTrue(isStopping(error), "\(error)")
        }
        XCTAssertFalse(SendInFlight.isActive, "a refused send took the slot")
        SendInFlight.reopenAfterRuntimeStop()
        XCTAssertNil(SendInFlight.currentRefusal)
    }

    func testTheSlotOpensAgainWhenTheStopIsDone() async throws {
        await SendInFlight.closeForRuntimeStop()
        SendInFlight.reopenAfterRuntimeStop()
        XCTAssertNil(SendInFlight.currentRefusal)
        try SendInFlight.begin()
        SendInFlight.end()
    }

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
        func set() { lock.lock(); value = true; lock.unlock() }
    }

    private func prepared(
        hashByte: UInt8, broadcast: @escaping () throws -> CoreTransactionBroadcastOutcome
    ) -> PreparedStandardSend {
        PreparedStandardSend(
            txData: Data([0x01]), txHash: Data(repeating: hashByte, count: 32), fee: 226,
            address: "ybt3gVM6cM9WprG7bRTMst1YR2GnAbWGLr", amount: 100_000,
            broadcastAction: broadcast)
    }
}
