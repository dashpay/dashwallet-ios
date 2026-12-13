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
            releaseFirst.wait()
            return .accepted(txid: String(repeating: "a1", count: 32))
        }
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
        firstIsWaiting.wait()

        XCTAssertThrowsError(try second.checkSendable()) { XCTAssertTrue(SendInFlight.isRefusal($0 as NSError)) }
        XCTAssertThrowsError(try second.broadcast()) { XCTAssertTrue(SendInFlight.isRefusal($0 as NSError)) }
        XCTAssertFalse(secondReachedTheNetwork)

        releaseFirst.signal()
        wait(for: [firstDone], timeout: 5)
        XCTAssertFalse(SendInFlight.isActive)
        XCTAssertNoThrow(try second.checkSendable())
    }

    func testAFailedBroadcastReleasesTheSlot() {
        let send = prepared(hashByte: 0xa3) { .rejected(txid: String(repeating: "a3", count: 32), reason: "not started") }
        XCTAssertThrowsError(try send.broadcast())
        XCTAssertFalse(SendInFlight.isActive)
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
