//
//  CardsRelayOrderWaitTests.swift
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
import XCTest

/// The 10 seconds between two new CardsRelay orders (AC-08), on a clock the test moves.
@MainActor
final class CardsRelayOrderWaitTests: XCTestCase {
    /// A clock that only moves when the test, or the wait's own sleep, moves it.
    @MainActor
    private final class Clock {
        var now: Duration = .seconds(1_000)
        /// Holds the wait's sleep until the test releases it.
        var isHeld = true
        private var sleepers: [CheckedContinuation<Void, Never>] = []

        func sleep(_ duration: Duration) async {
            if isHeld {
                await withCheckedContinuation { sleepers.append($0) }
            } else {
                now += duration
            }
        }

        func wake() {
            let waiting = sleepers
            sleepers = []
            waiting.forEach { $0.resume() }
        }
    }

    private var clock = Clock()

    override func setUp() async throws {
        clock = Clock()
    }

    private func makeWait() -> CardsRelayOrderWait {
        let clock = clock
        return CardsRelayOrderWait(now: { clock.now }, sleep: { await clock.sleep($0) })
    }

    private func settle(until condition: () -> Bool) async {
        for _ in 0 ..< 1_000 where !condition() { await Task.yield() }
    }

    func testANewWaitIsOver() {
        let wait = makeWait()
        XCTAssertFalse(wait.isRunning)
        XCTAssertEqual(wait.secondsLeft, 0)
    }

    func testItCountsFromTenToOneAndEndsByItself() async {
        clock.isHeld = false
        let wait = makeWait()
        var shown: [Int] = []
        let subscription = wait.$secondsLeft.removeDuplicates().sink { shown.append($0) }
        wait.start()
        await settle { shown.count == 12 }
        XCTAssertEqual(shown, [0, 10, 9, 8, 7, 6, 5, 4, 3, 2, 1, 0])
        XCTAssertFalse(wait.isRunning)
        subscription.cancel()
    }

    /// The app was suspended before the countdown took its first look at the clock.
    func testAWaitThatRanOutBeforeTheCountdownBeganEnds() async {
        let wait = makeWait()
        wait.start()
        clock.now += .seconds(11)
        await settle { wait.secondsLeft == 0 }
        XCTAssertEqual(wait.secondsLeft, 0)
    }

    func testPartsOfASecondAreRoundedUp() async {
        let wait = makeWait()
        wait.start()
        XCTAssertEqual(wait.secondsLeft, 10)
        clock.now += .milliseconds(900)
        wait.refresh()
        XCTAssertEqual(wait.secondsLeft, 10, "9.1 s left")
        clock.now += .milliseconds(8_900)
        wait.refresh()
        XCTAssertEqual(wait.secondsLeft, 1, "0.2 s left")
        XCTAssertTrue(wait.isRunning)
        clock.now += .milliseconds(200)
        XCTAssertFalse(wait.isRunning)
    }

    func testStartingAgainCountsFromTheLaterStart() {
        let wait = makeWait()
        wait.start()
        clock.now += .seconds(6)
        wait.start()
        XCTAssertEqual(wait.secondsLeft, 10)
        clock.now += .seconds(9)
        XCTAssertTrue(wait.isRunning)
        clock.now += .seconds(1)
        XCTAssertFalse(wait.isRunning)
    }

    /// The app slept through the wait: its sleep ends late and the wait is over at once.
    func testAfterALongBackgroundItIsOverAtOnce() async {
        let wait = makeWait()
        wait.start()
        await Task.yield()
        clock.now += .seconds(600)
        XCTAssertFalse(wait.isRunning)
        await settle { clock.wake(); return wait.secondsLeft == 0 }
        XCTAssertEqual(wait.secondsLeft, 0)
    }

    /// The default clock is the continuous one: it counts while the device sleeps, and no change of the device's
    /// time moves it.
    func testTheDefaultClockRunsTheWait() {
        let wait = CardsRelayOrderWait()
        wait.start()
        XCTAssertTrue(wait.isRunning)
        XCTAssertEqual(wait.secondsLeft, 10)
        XCTAssertFalse(CardsRelayOrderWait().isRunning, "a new wait, as after an app restart, holds nothing back")
    }
}
