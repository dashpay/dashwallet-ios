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
//


import SwiftDashSDK
import XCTest
@testable import dashpay

/// The contact requests that are on their way, or may be: one at a time per
/// pair, shown without a stored row, and never offered again unless nothing
/// was sent.
@MainActor
final class UnsettledContactRequestTests: XCTestCase {
    private let owner = Data(repeating: 1, count: 32)
    private let other = Data(repeating: 2, count: 32)
    private let contact = Data(repeating: 3, count: 32)
    private let early = Date(timeIntervalSince1970: 100)
    private let late = Date(timeIntervalSince1970: 200)

    // MARK: In flight

    func testAPairTakesOneActionAtATime() {
        let inFlight = ContactActionsInFlight()
        let pair = ContactPair(ownerId: owner, contactId: contact)
        XCTAssertTrue(inFlight.begin(pair))
        XCTAssertFalse(inFlight.begin(pair))
        XCTAssertTrue(inFlight.begin(ContactPair(ownerId: other, contactId: contact)), "Another identity's request")

        inFlight.end(pair)
        XCTAssertFalse(inFlight.contains(pair))
        XCTAssertTrue(inFlight.begin(pair))
    }

    /// Contacts and Notifications can both have the request on screen: the
    /// second accept neither pays nor waits its turn to pay.
    func testASecondAcceptOfThePairDoesNotRun() async {
        let inFlight = ContactActionsInFlight()
        let pair = ContactPair(ownerId: owner, contactId: contact)
        var paid = 0
        var finishFirst: CheckedContinuation<Void, Never>?

        let first = Task {
            await inFlight.run(pair) {
                paid += 1
                await withCheckedContinuation { finishFirst = $0 }
                return .sent
            }
        }
        while finishFirst == nil { await Task.yield() }

        let second = await inFlight.run(pair) {
            paid += 1
            return .sent
        }
        XCTAssertEqual(second, .pending)
        XCTAssertEqual(paid, 1)
        XCTAssertTrue(inFlight.contains(pair), "The refused one leaves the pair to the first")

        let another = await inFlight.run(ContactPair(ownerId: owner, contactId: other)) { .sent }
        XCTAssertEqual(another, .sent, "Someone else's request is not held up")

        finishFirst?.resume()
        let outcome = await first.value
        XCTAssertEqual(outcome, .sent)
        XCTAssertFalse(inFlight.contains(pair))
    }

    func testAPairIsFreeAgainAfterAnActionThatThrew() async {
        let inFlight = ContactActionsInFlight()
        let pair = ContactPair(ownerId: owner, contactId: contact)
        do {
            _ = try await inFlight.run(pair) { throw SwiftDashSDKContactsService.ServiceError.authCancelled }
            XCTFail("The cancelled PIN prompt was swallowed")
        } catch {}
        let again = await inFlight.run(pair) { .sent }
        XCTAssertEqual(again, .sent)
    }

    func testOnlyARequestBeingPaidForCountsAsSent() {
        let inFlight = ContactActionsInFlight()
        let pair = ContactPair(ownerId: owner, contactId: contact)
        inFlight.startPaying(pair, contactName: "alice", at: early)
        XCTAssertTrue(inFlight.payments(of: owner).isEmpty, "Nothing was begun")

        _ = inFlight.begin(pair)
        XCTAssertTrue(inFlight.payments(of: owner).isEmpty, "The PIN prompt is no payment")

        inFlight.startPaying(pair, contactName: "alice", at: early)
        XCTAssertEqual(inFlight.payments(of: owner)[contact]?.contactName, "alice")
        XCTAssertEqual(inFlight.payments(of: owner)[contact]?.since, early)
        XCTAssertTrue(inFlight.payments(of: other).isEmpty)
    }

    // MARK: Rows

    private func items(
        payments: [Data: (contactName: String?, since: Date)] = [:], maybeSent: [Data: Date] = [:],
        holds: [Data: ContactHold] = [:], stored: Set<Data> = []
    ) -> [ContactItem] {
        SwiftDashSDKContactsService.unsettledItems(
            payments: payments, maybeSent: maybeSent, holds: holds, stored: stored, username: { _ in "hint" })
    }

    func testARequestBeingPaidForHasARowUntilItIsStored() {
        let row = items(payments: [contact: ("alice", early)]).first
        XCTAssertEqual(row?.contactIdentityId, contact)
        XCTAssertEqual(row?.username, "alice")
        XCTAssertEqual(row?.hold, .sending)
        XCTAssertEqual(row?.relationship, .outgoing)

        XCTAssertEqual(items(payments: [contact: (nil, early)]).first?.username, "hint")
        XCTAssertTrue(items(payments: [contact: ("alice", early)], stored: [contact]).isEmpty)
    }

    func testARequestThatMayHaveGoneOutHasARowWhileTheSDKHoldsThePair() {
        XCTAssertTrue(items(maybeSent: [contact: early]).isEmpty, "No hold: it is settled, or another identity's")
        let held = items(maybeSent: [contact: early], holds: [contact: .mayHaveBeenSent])
        XCTAssertEqual(held.map(\.hold), [.mayHaveBeenSent])
        XCTAssertTrue(items(maybeSent: [contact: early], holds: [contact: .pending], stored: [contact]).isEmpty)

        let again = items(
            payments: [contact: ("alice", late)], maybeSent: [contact: early], holds: [contact: .pending])
        XCTAssertEqual(again.map(\.hold), [.sending], "One row per person")
    }

    func testTheNewestRowComesFirst() {
        let rows = items(
            payments: [contact: ("alice", early)], maybeSent: [other: late], holds: [other: .pending])
        XCTAssertEqual(rows.map(\.contactIdentityId), [other, contact])
    }

    // MARK: Notices

    private func notice(
        _ outcome: ContactActionOutcome, of action: ContactActionNotice.Action = .request
    ) -> ContactActionNotice? {
        ContactActionNotice(outcome: outcome, of: action, contactId: contact, name: "alice")
    }

    func testAMissedNoticeIsToldOnlyToTheIdentityThatSent() throws {
        let missed = try XCTUnwrap(notice(.mayHaveBeenSent))
        let answer = try XCTUnwrap(notice(.pending, of: .answer))
        var notices = MissedContactNotices()
        notices.keep(missed, for: owner)
        XCTAssertNil(notices.notice(for: other))
        XCTAssertNil(notices.notice(for: nil))
        XCTAssertEqual(notices.notice(for: owner), missed)

        notices.keep(answer, for: other)
        notices.drop(for: other)
        XCTAssertNil(notices.notice(for: other))
        XCTAssertEqual(notices.notice(for: owner), missed, "Still waits for its own wallet")
    }

    func testOnlyARequestThatWasNotSentIsOfferedAgain() {
        for action: ContactActionNotice.Action in [.request, .answer] {
            XCTAssertNil(notice(.sent, of: action))
            XCTAssertEqual(notice(.notSent("why"), of: action)?.offersRetry, true)
            for outcome: ContactActionOutcome in [.alreadySent, .paidNotReadBack, .mayHaveBeenSent, .pending, .refused("why")] {
                XCTAssertEqual(notice(outcome, of: action)?.offersRetry, false, outcome.logName)
            }
        }
    }

    func testEveryNoticeHasItsOwnWords() {
        let named: [ContactActionOutcome] = [.alreadySent, .paidNotReadBack, .mayHaveBeenSent, .pending]
        for action: ContactActionNotice.Action in [.request, .answer] {
            let messages = named.compactMap { notice($0, of: action)?.message }
            XCTAssertEqual(Set(messages).count, named.count)
            XCTAssertTrue(messages.allSatisfy { $0.contains("alice") }, "\(messages)")
            XCTAssertEqual(notice(.refused("why"), of: action)?.message, "why")
            XCTAssertEqual(notice(.notSent("why"), of: action)?.message, "why")
        }
    }

    func testAnAnswerIsNotCalledARequestSentTwice() {
        for outcome: ContactActionOutcome in [.alreadySent, .paidNotReadBack, .mayHaveBeenSent] {
            XCTAssertNotEqual(notice(outcome, of: .answer)?.message, notice(outcome)?.message, outcome.logName)
        }
        XCTAssertNotEqual(notice(.notSent("why"), of: .answer)?.title, notice(.notSent("why"))?.title)
    }

    func testOnlyAnUnsettledOutcomeHoldsThePair() {
        XCTAssertEqual(ContactActionOutcome.paidNotReadBack.hold, .pending)
        XCTAssertEqual(ContactActionOutcome.pending.hold, .pending)
        XCTAssertEqual(ContactActionOutcome.mayHaveBeenSent.hold, .mayHaveBeenSent)
        for outcome: ContactActionOutcome in [.sent, .alreadySent, .refused("why"), .notSent("why")] {
            XCTAssertNil(outcome.hold, outcome.logName)
        }
    }

    // MARK: The request to answer

    func testARequestIsAnsweredOnlyWhileItWaits() {
        var asked = 0
        func find(incoming: String?, isContact: Bool) -> RequestToAnswer<String> {
            .find(incoming: { incoming }, isContact: { asked += 1; return isContact })
        }
        guard case .waiting("theirs") = find(incoming: "theirs", isContact: true) else { return XCTFail("It waits") }
        XCTAssertEqual(asked, 0, "The request itself is enough")
        guard case .answered = find(incoming: nil, isContact: true) else { return XCTFail("The two are contacts") }
        guard case .missing = find(incoming: nil, isContact: false) else { return XCTFail("The wallet has neither") }
    }

    func testAFailedReadIsNotTakenForAMissingRequest() {
        struct Failed: Error {}
        XCTAssertThrowsError(try RequestToAnswer<String>.find(incoming: { throw Failed() }, isContact: { true }))
        XCTAssertThrowsError(try RequestToAnswer<String>.find(incoming: { nil }, isContact: { throw Failed() }))
    }

    func testWhatMayHaveReachedTheContactIsKept() {
        for outcome: ContactActionOutcome in [.sent, .alreadySent, .paidNotReadBack, .mayHaveBeenSent, .pending] {
            XCTAssertTrue(outcome.mayHaveReachedContact, outcome.logName)
        }
        for outcome: ContactActionOutcome in [.refused("why"), .notSent("why")] {
            XCTAssertFalse(outcome.mayHaveReachedContact, outcome.logName)
        }
    }
}
