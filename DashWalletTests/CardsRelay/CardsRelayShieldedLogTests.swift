//
//  CardsRelayShieldedLogTests.swift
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

/// The log lines of a shielded order: each one as a support engineer reads it, and nothing private in any of them.
final class CardsRelayShieldedLogTests: XCTestCase {
    private typealias Step = CardsRelayLog.ShieldedStep

    private func line(_ step: Step) -> String { CardsRelayLog.shieldedLine(step) }

    private func steps(order: String) -> [Step] {
        let states: [CardsRelayPaymentState] = [.possiblyPaid, .notSent, .paid]
        let sources: [CardsRelayPaymentState.Source] = [.start, .row, .send, .cardsRelay]
        var all: [Step] = [.saved(order: order), .removed(order: order)]
        for state in states {
            for source in sources {
                all += ([nil] + states).map { .stateChanged(order: order, from: $0, to: state, source: source) }
            }
        }
        all += CardsRelayShieldedOrders.Refusal.allCases.map { .startRefused(order: order, $0) }
        all += [.sent, .notSent, .unclear].map { .startMissing(order: order, $0) }
        all += CardsRelayLog.ShieldedAction.allCases.map { .storageFailed(order: order, $0) }
        all += CardsRelayLog.ShieldedSkip.allCases.map { .checkSkipped(order: order, $0) }
        return all
    }

    func testEveryLineEqualsTheContract() {
        XCTAssertEqual(line(.saved(order: "order-1")), "shielded=saved order=order-1 paymentNetwork=shielded")
        XCTAssertEqual(line(.stateChanged(order: "order-1", from: nil, to: .possiblyPaid, source: .start)),
                       "shielded=state order=order-1 paymentNetwork=shielded from=none to=possiblyPaid source=start")
        XCTAssertEqual(line(.stateChanged(order: "order-1", from: .possiblyPaid, to: .notSent, source: .row)),
                       "shielded=state order=order-1 paymentNetwork=shielded from=possiblyPaid to=notSent source=row")
        XCTAssertEqual(line(.stateChanged(order: "order-1", from: .notSent, to: .paid, source: .cardsRelay)),
                       "shielded=state order=order-1 paymentNetwork=shielded from=notSent to=paid source=cardsRelay")
        XCTAssertEqual(line(.startMissing(order: "order-1", .unclear)),
                       "shielded=startMissing order=order-1 paymentNetwork=shielded result=unclear")
        XCTAssertEqual(line(.checkWaiting(order: "order-1")),
                       "shielded=checkWaiting order=order-1 paymentNetwork=shielded")
        XCTAssertEqual(line(.removed(order: "order-1")), "shielded=removed order=order-1 paymentNetwork=shielded")
    }

    func testEveryReasonAndActionIsNamed() {
        XCTAssertEqual(CardsRelayShieldedOrders.Refusal.allCases.map { line(.startRefused(order: "order-1", $0)) },
                       ["orderNotSaved", "orderNotRead", "notesUnknown", "startNotWritten", "alreadyStarted"].map {
                           "shielded=startRefused order=order-1 paymentNetwork=shielded reason=\($0)"
                       })
        XCTAssertEqual(CardsRelayLog.ShieldedAction.allCases.map { line(.storageFailed(order: "order-1", $0)) },
                       ["save", "start", "report", "row", "answer", "remove"].map {
                           "shielded=storageFailed order=order-1 paymentNetwork=shielded action=\($0)"
                       })
        XCTAssertEqual(CardsRelayLog.ShieldedSkip.allCases.map { line(.checkSkipped(order: "order-1", $0)) },
                       ["signInRequired", "startedLongAgo", "walletNotActive", "askedToWait"].map {
                           "shielded=checkSkipped order=order-1 paymentNetwork=shielded reason=\($0)"
                       })
    }

    /// A read of all orders of a wallet names no order.
    func testAFailedReadOfEveryOrderNamesNone() {
        XCTAssertEqual(line(.storageFailed(order: nil, .row)),
                       "shielded=storageFailed paymentNetwork=shielded action=row")
    }

    func testAnIdThatCouldBreakTheLineIsNotWritten() {
        let id = "order-1\nCARDSRELAY :: shielded=state"
        for step in steps(order: id) {
            XCTAssertTrue(line(step).contains(" order=<unreadable> "), line(step))
            XCTAssertFalse(line(step).contains("\n"))
        }
    }

    func testOnlyAnEarlierStartMayMeanThatSomethingWasSent() {
        XCTAssertEqual(CardsRelayShieldedOrders.Refusal.allCases.filter { !$0.nothingWasSent },
                       [.orderNotRead, .alreadyStarted])
    }
}
