//
//  DetailsDialogQueuePurchaseTests.swift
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

/// The message of a purchase whose CardsRelay session ended, on the merchant details: one dialog with the purchase's
/// text, also when the screen finds the session ended by itself (AC-17).
@MainActor
final class DetailsDialogQueuePurchaseTests: XCTestCase {
    private func turns(_ queue: DetailsDialogQueue) -> [DetailsDialog] {
        var shown: [DetailsDialog] = []
        while let dialog = queue.next(stillHolds: { _ in true }) {
            shown.append(dialog)
            queue.answered()
        }
        return shown
    }

    func testAWaitingSessionDialogOfCardsRelayIsReplaced() {
        let queue = DetailsDialogQueue()
        queue.request(.sessionExpired([.cardsRelay]))
        queue.request(.purchaseSessionEnded)
        XCTAssertEqual(turns(queue), [.purchaseSessionEnded])
    }

    func testTheScreensOwnCheckAddsNoSecondDialog() {
        let queue = DetailsDialogQueue()
        queue.request(.purchaseSessionEnded)
        queue.request(.sessionExpired([.cardsRelay]))
        XCTAssertEqual(turns(queue), [.purchaseSessionEnded])

        queue.request(.purchaseSessionEnded)
        _ = queue.next { _ in true }
        queue.request(.sessionExpired([.cardsRelay]))
        queue.answered()
        XCTAssertEqual(turns(queue), [], "while the purchase's dialog was on screen")
    }

    func testAShownSessionDialogOfCardsRelayIsEnough() {
        let queue = DetailsDialogQueue()
        queue.request(.sessionExpired([.cardsRelay]))
        _ = queue.next { _ in true }
        queue.request(.purchaseSessionEnded)
        queue.answered()
        XCTAssertEqual(turns(queue), [])
    }

    func testAnotherProvidersSessionKeepsItsOwnDialog() {
        let queue = DetailsDialogQueue()
        queue.request(.sessionExpired([.ctx, .cardsRelay]))
        queue.request(.purchaseSessionEnded)
        XCTAssertEqual(turns(queue), [.sessionExpired([.ctx]), .purchaseSessionEnded])

        queue.request(.purchaseSessionEnded)
        queue.request(.sessionExpired([.ctx, .cardsRelay]))
        XCTAssertEqual(turns(queue), [.purchaseSessionEnded, .sessionExpired([.ctx])])
    }

    func testAnAnsweredDialogTakesNothingWithIt() {
        let queue = DetailsDialogQueue()
        queue.request(.sessionExpired([.cardsRelay]))
        _ = queue.next { _ in true }
        queue.shownWasAnswered()
        queue.request(.purchaseSessionEnded)
        queue.finish(answered: true)
        XCTAssertEqual(turns(queue), [.purchaseSessionEnded])
    }

    func testTwoPurchasesAreOneDialog() {
        let queue = DetailsDialogQueue()
        queue.request(.purchaseSessionEnded)
        queue.request(.purchaseSessionEnded)
        XCTAssertEqual(turns(queue), [.purchaseSessionEnded])
    }
}
