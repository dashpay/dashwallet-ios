//
//  CardsRelayPaymentStateTests.swift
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

/// The rules that decide whether a shielded order is paid, over every combination of what the wallet can know.
final class CardsRelayPaymentStateTests: XCTestCase {
    private typealias State = CardsRelayPaymentState
    private typealias Reason = CardsRelayOrderReason

    private let unpaidStates: [State?] = [nil, .possiblyPaid, .notSent]
    private let results: [CardsRelaySendResult?] = [nil, .sent, .notSent, .unclear]
    private let rows: [State.Row] = [.none, .pending, .confirmed, .failed, .unknown]
    private let statuses: [CardsRelayOrderStatus] = [.unpaid, .paid, .fulfilled, .rejected, .unrecognised("shipped")]
    private let reasons: [Reason?] = [nil, .quoteExpired, .underpaid, .cancelled, .refundPending, .refunded,
                                      .fulfilmentFailed, .unrecognised("LOST")]

    /// «state source» for a row next to how the send ended, for an order that is not paid yet.
    private let byRow: [State.Row: [CardsRelaySendResult?: String]] = [
        .none: [nil: "possiblyPaid row", .sent: "paid send", .notSent: "notSent send", .unclear: "possiblyPaid send"],
        .pending: [nil: "possiblyPaid row", .sent: "paid send", .notSent: "possiblyPaid row",
                   .unclear: "possiblyPaid row"],
        .confirmed: [nil: "paid row", .sent: "paid send", .notSent: "paid row", .unclear: "paid row"],
        .failed: [nil: "notSent row", .sent: "paid send", .notSent: "notSent row", .unclear: "notSent row"],
        .unknown: [nil: "possiblyPaid row", .sent: "paid send", .notSent: "possiblyPaid row",
                   .unclear: "possiblyPaid row"],
    ]

    private func decided(_ evidence: State.Evidence, current: State?, sendResult: CardsRelaySendResult?) -> String? {
        State.decide(evidence, current: current, sendResult: sendResult).map { "\($0.state) \($0.source)" }
    }

    func testARowDecidesNextToTheResultReportedEarlier() throws {
        for current in unpaidStates {
            for row in rows {
                for result in results {
                    let expected = try XCTUnwrap(byRow[row]?[result])
                    XCTAssertEqual(decided(.row(row), current: current, sendResult: result), expected,
                                   "row \(row), result \(String(describing: result))")
                }
            }
        }
    }

    func testAResultDecidesNextToItsRowWhateverWasReportedEarlier() throws {
        for current in unpaidStates {
            for row in rows {
                for result in results.compactMap({ $0 }) {
                    let expected = try XCTUnwrap(byRow[row]?[result])
                    for earlier in results {
                        XCTAssertEqual(decided(.send(result, row), current: current, sendResult: earlier), expected,
                                       "row \(row), result \(result), earlier \(String(describing: earlier))")
                    }
                }
            }
        }
    }

    func testAnAnswerDecidesOnlyWhenCardsRelayReceivedThePayment() {
        let received: [Reason?] = [.underpaid, .refundPending, .refunded, .fulfilmentFailed]
        for current in unpaidStates {
            for result in results {
                for status in statuses {
                    for reason in reasons {
                        let isReceived = status == .paid || status == .fulfilled
                            || (status == .rejected && received.contains(reason))
                        XCTAssertEqual(decided(.answer(status, reason), current: current, sendResult: result),
                                       isReceived ? "paid cardsRelay" : nil,
                                       "\(status), \(String(describing: reason))")
                    }
                }
            }
        }
    }

    func testPaidIsFinal() {
        let evidence = rows.map(State.Evidence.row)
            + rows.flatMap { row in results.compactMap { $0 }.map { State.Evidence.send($0, row) } }
            + statuses.flatMap { status in reasons.map { State.Evidence.answer(status, $0) } }
        for piece in evidence {
            for result in results {
                XCTAssertNil(decided(piece, current: .paid, sendResult: result), "\(piece)")
            }
        }
    }

    func testACorrectedRowIsFollowed() {
        XCTAssertEqual(decided(.row(.failed), current: .possiblyPaid, sendResult: nil), "notSent row")
        XCTAssertEqual(decided(.row(.confirmed), current: .notSent, sendResult: nil), "paid row")
    }

    /// The texts of the columns `sendResult`, `paymentState` and `paymentStateSource`: saved orders hold them.
    func testTheStoredTextsStay() {
        XCTAssertEqual([CardsRelaySendResult.sent, .notSent, .unclear].map(\.rawValue), ["sent", "notSent", "unclear"])
        XCTAssertEqual([State.possiblyPaid, .notSent, .paid].map(\.rawValue), ["possiblyPaid", "notSent", "paid"])
        XCTAssertEqual([State.Source.start, .row, .send, .cardsRelay].map(\.rawValue),
                       ["start", "row", "send", "cardsRelay"])
    }
}
