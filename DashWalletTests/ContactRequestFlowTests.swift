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

/// A screen asks before it sends or accepts what is paid from Shielded: the
/// request or answer goes out with the step the sheet showed, and only one that
/// was not sent is offered again.
@MainActor
final class ContactRequestFlowTests: XCTestCase {
    private typealias ServiceError = SwiftDashSDKContactsService.ServiceError

    private let person = ContactCandidate(
        identityId: Data((0..<32).map { _ in UInt8.random(in: 0...255) }), fullName: "alice.dash")

    /// The steps the screen handed over, in order.
    private var sent: [ContactRequestStep] = []
    /// The steps the user agreed to for an answer, in order.
    private var answered: [ContactRequestStep] = []
    private var kept: [ContactActionNotice] = []
    /// The identities the kept notices are for, in the same order.
    private var keptFor: [Data?] = []
    /// The identity of the wallet that is active.
    private var owner = Data(repeating: 1, count: 32)
    /// What the lists hold about `person`.
    private var row: ContactItem?

    private func incoming(hold: ContactHold? = nil) -> ContactItem {
        .fixture(relationship: .incoming, createdAt: Date(timeIntervalSince1970: 0), requestKind: .keyExchange, hold: hold)
    }

    private func model(
        preview: Result<ContactActionPreview, Error> = .success(ContactActionPreview(step: .keyExchange, feeCredits: 1)),
        answer: Result<ContactActionPreview?, Error> = .success(nil),
        outcome: Result<ContactActionOutcome, Error> = .success(.sent),
        eligible: Bool? = nil
    ) -> ContactRequestFlow {
        var actions = ContactRequestFlow.Actions()
        actions.preview = { _ in try preview.get() }
        actions.send = { _, step in
            self.sent.append(step)
            return try outcome.get()
        }
        actions.previewAnswer = { _ in try answer.get() }
        actions.accept = { _, step in
            self.answered.append(step)
            return try outcome.get()
        }
        actions.contact = { $0 == self.person.identityId ? self.row : nil }
        actions.enableDashPay = {}
        actions.addKeyExchangeKeys = {}
        actions.eligibility = { _ in eligible }
        actions.keepNotice = {
            self.kept.append($0)
            self.keptFor.append($1)
        }
        let model = ContactRequestFlow(actions: actions, ownIdentityId: { self.owner })
        model.screenAppeared()
        return model
    }

    /// Opens the sheet, waits for its answer, and takes `action`.
    private func take(_ action: ContactRequestFlow.PreviewAction, on model: ContactRequestFlow) async {
        model.previewTarget = person
        await model.loadPreview(for: person)
        model.choose(action)
        XCTAssertNil(model.previewTarget, "The sheet leaves before the PIN prompt")
        model.performQueuedAction()
    }

    private func until(_ condition: @escaping () -> Bool, _ message: String = "", line: UInt = #line) async {
        for _ in 0..<200 where !condition() { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition(), message, line: line)
    }

    func testTheRequestGoesOutWithTheStepTheSheetShowed() async {
        let model = model()
        await take(.send(.keyExchange), on: model)
        await until { model.sentToUsername == "alice" }
        XCTAssertEqual(sent, [.keyExchange])
        XCTAssertNil(model.notice)
        XCTAssertTrue(model.busyIds.isEmpty)
    }

    func testARepeatedDismissalSendsOnce() async {
        let model = model()
        await take(.send(.classical), on: model)
        model.performQueuedAction()
        await until { model.sentToUsername != nil }
        XCTAssertEqual(sent, [.classical])
    }

    func testASheetNeverShowsTheAnswerAboutSomeoneElse() async {
        let model = model()
        model.previewTarget = person
        await model.loadPreview(for: person)
        XCTAssertEqual(model.preview, .ready(ContactActionPreview(step: .keyExchange, feeCredits: 1)))

        model.previewTarget = ContactCandidate(identityId: Data(person.identityId.reversed()), fullName: "bob.dash")
        XCTAssertEqual(model.preview, .loading)
        await model.loadPreview(for: person)
        XCTAssertEqual(model.preview, .loading, "A late answer about the first person")
    }

    func testAnAnswerThatCouldNotBeReadOffersNothingToSend() async {
        let model = model(preview: .failure(ServiceError.requestsNotRead))
        model.previewTarget = person
        await model.loadPreview(for: person)
        XCTAssertEqual(model.preview, .failed(ServiceError.requestsNotRead.localizedDescription))
    }

    func testARequestThatWasNotSentLeadsBackToTheSheet() async {
        let model = model(outcome: .success(.of(ServiceError.requestWayChanged, sentOn: nil)))
        await take(.send(.keyExchange), on: model)
        await until { model.notice != nil }
        XCTAssertTrue(model.noticeOffersRetry)
        XCTAssertEqual(model.notice?.message, ServiceError.requestWayChanged.localizedDescription)

        model.retryAfterNotice()
        XCTAssertNil(model.notice)
        XCTAssertEqual(model.previewTarget, person)
        XCTAssertEqual(model.preview, .loading, "What the request takes is asked anew")
        XCTAssertEqual(sent.count, 1, "Another try sends nothing by itself")
    }

    func testARequestThatMayHaveBeenSentIsNotOfferedAgain() async {
        let model = model(outcome: .success(.mayHaveBeenSent))
        await take(.send(.keyExchange), on: model)
        await until { model.notice != nil }
        XCTAssertFalse(model.noticeOffersRetry)
    }

    func testBackingOutOfThePinSaysNothing() async {
        let model = model(outcome: .failure(ServiceError.authCancelled))
        await take(.send(.keyExchange), on: model)
        await until { self.sent.count == 1 && model.busyIds.isEmpty }
        XCTAssertNil(model.notice)
        XCTAssertNil(model.errorMessage)
        XCTAssertNil(model.sentToUsername)
    }

    func testTheResultOfAClosedScreenIsKeptForTheNextOne() async {
        let model = model(outcome: .success(.mayHaveBeenSent))
        model.previewTarget = person
        await model.loadPreview(for: person)
        model.choose(.send(.keyExchange))
        model.screenDisappeared()
        model.performQueuedAction()
        await until { !self.kept.isEmpty }
        XCTAssertNil(model.notice)
        XCTAssertEqual(kept.map(\.contactId), [person.identityId])
        XCTAssertEqual(keptFor, [owner])
    }

    /// The user switches to another wallet while the request is on its way.
    func testAnotherWalletIsNotToldHowTheRequestEnded() async {
        let sender = owner
        for outcome: ContactActionOutcome in [.mayHaveBeenSent, .sent] {
            owner = sender
            let model = model(outcome: .success(outcome))
            await take(.send(.keyExchange), on: model)
            owner = Data(repeating: 2, count: 32)
            await until { model.busyIds.isEmpty }
            XCTAssertNil(model.notice)
            XCTAssertNil(model.sentToUsername)
        }
        XCTAssertEqual(kept.map(\.contactId), [person.identityId], "The one that went out simply has no message")
        XCTAssertEqual(keptFor, [sender])
    }

    func testAddedKeysLeadBackToTheSheetAndSendNothing() async {
        for action: ContactRequestFlow.PreviewAction in [.enableDashPay, .addKeyExchangeKeys] {
            let model = model(preview: .success(ContactActionPreview(step: .addKeyExchangeKeys)))
            await take(action, on: model)
            await until { model.previewTarget == self.person }
            XCTAssertTrue(sent.isEmpty)
        }
    }

    // MARK: Accept

    func testAFreeAnswerGoesOutWithoutASheet() async {
        row = incoming()
        let model = model(answer: .success(ContactActionPreview(step: .classical)))
        model.accept(person)
        await until { model.acceptedId == self.person.identityId && model.busyIds.isEmpty }
        XCTAssertEqual(answered, [.classical])
        XCTAssertNil(model.previewTarget)
        XCTAssertNil(model.notice)
        XCTAssertNil(model.sentToUsername, "No request was sent")
    }

    func testEveryPaidAnswerAsksFirst() async {
        row = incoming()
        let asked = ContactActionPreview(step: .keyExchange, feeCredits: 1)
        let model = model(answer: .success(asked))
        for round in 1...2 {
            model.accept(person)
            await until { model.previewTarget == self.person && model.busyIds.isEmpty }
            XCTAssertEqual(model.preview, .ready(asked), "The sheet opens with what was read")
            await model.loadPreview(for: person)
            XCTAssertEqual(answered.count, round - 1, "Nothing is paid without the user's word")

            model.choose(.accept(.keyExchange))
            model.performQueuedAction()
            await until { self.answered.count == round && model.busyIds.isEmpty }
        }
        XCTAssertEqual(answered, [.keyExchange, .keyExchange])
        XCTAssertTrue(sent.isEmpty)
    }

    /// Two taps on one screen: the second finds the first still running.
    func testADoubleTapAnswersOnce() async {
        row = incoming()
        let model = model(answer: .success(ContactActionPreview(step: .classical)))
        model.accept(person)
        model.accept(person)
        await until { model.acceptedId != nil && model.busyIds.isEmpty }
        XCTAssertEqual(answered, [.classical])
    }

    /// The sheet's button and its dismissal can both come twice.
    func testAPaidAnswerGoesOutOnceHoweverOftenItIsTapped() async {
        row = incoming()
        let model = model(answer: .success(ContactActionPreview(step: .keyExchange, feeCredits: 1)))
        model.accept(person)
        await until { model.previewTarget != nil && model.busyIds.isEmpty }
        model.choose(.accept(.keyExchange))
        model.choose(.accept(.keyExchange))
        model.performQueuedAction()
        model.performQueuedAction()
        await until { model.acceptedId != nil && model.busyIds.isEmpty }
        XCTAssertEqual(answered, [.keyExchange])
    }

    func testAClosedSheetAnswersNothing() async {
        row = incoming()
        let model = model(answer: .success(ContactActionPreview(step: .keyExchange)))
        model.accept(person)
        await until { model.previewTarget != nil }
        model.previewTarget = nil
        model.performQueuedAction()
        await until { model.busyIds.isEmpty }
        XCTAssertTrue(answered.isEmpty)
    }

    func testAnythingButAFreeAnswerOpensTheSheet() async {
        row = incoming()
        for preview in [
            ContactActionPreview(step: .enableDashPay), ContactActionPreview(step: .addKeyExchangeKeys),
            ContactActionPreview(step: .notAvailable(.contactHasNoKeys)), ContactActionPreview(step: .classical, hold: .mayHaveBeenSent)
        ] {
            let model = model(answer: .success(preview))
            model.accept(person)
            await until { model.previewTarget == self.person }
            XCTAssertEqual(model.preview, .ready(preview))
        }
        XCTAssertTrue(answered.isEmpty)
    }

    func testARequestAnsweredBeforePaysNothing() async {
        let model = model(answer: .success(nil))
        model.accept(person)
        await until { model.notice != nil }
        XCTAssertTrue(answered.isEmpty)
        XCTAssertEqual(
            model.notice,
            ContactActionNotice(outcome: .alreadySent, of: .answer, contactId: person.identityId, name: "alice"))
        XCTAssertFalse(model.noticeOffersRetry)
    }

    func testTheSheetOfSomeoneWhoAskedReadsTheAnswer() async {
        row = incoming()
        let model = model(
            preview: .failure(ServiceError.contactAskedFirst),
            answer: .success(ContactActionPreview(step: .keyExchange, feeCredits: 2)))
        model.previewTarget = person
        await model.loadPreview(for: person)
        XCTAssertEqual(model.collision(identityId: person.identityId), .theyAskedUs)
        XCTAssertEqual(model.preview, .ready(ContactActionPreview(step: .keyExchange, feeCredits: 2)))

        row = incoming(hold: .sending)
        XCTAssertEqual(model.collision(identityId: person.identityId), .unsettled(.sending))
        model.choose(.accept(.keyExchange))
        model.performQueuedAction()
        XCTAssertTrue(model.busyIds.isEmpty, "An answer is on its way already")
        XCTAssertTrue(answered.isEmpty)
    }

    func testAnAnswerThatWasNotSentLeadsBackToTheSheet() async {
        row = incoming()
        let model = model(
            answer: .success(ContactActionPreview(step: .keyExchange)),
            outcome: .success(.of(ServiceError.requestWayChanged, sentOn: nil)))
        model.accept(person)
        await until { model.previewTarget != nil && model.busyIds.isEmpty }
        model.choose(.accept(.keyExchange))
        model.performQueuedAction()
        await until { model.notice != nil }
        XCTAssertTrue(model.noticeOffersRetry)
        XCTAssertNil(model.acceptedId)
        model.retryAfterNotice()
        XCTAssertEqual(model.previewTarget, person)
        XCTAssertEqual(model.preview, .loading)
    }

    func testACoveredScreenLeavesTheResultToAnother() async {
        row = incoming()
        let other = ContactCandidate(identityId: Data(person.identityId.reversed()), fullName: "bob.dash")
        let model = model(
            answer: .success(ContactActionPreview(step: .classical)), outcome: .success(.mayHaveBeenSent))
        model.accept(person)
        model.previewTarget = other
        await until { !self.kept.isEmpty }
        XCTAssertNil(model.notice, "The sheet about someone else covers it")
        XCTAssertEqual(model.previewTarget, other)
        XCTAssertEqual(kept.map(\.contactId), [person.identityId])
    }

    func testSomeoneWithoutTheClassicalKeysIsNotAsked() async {
        let model = model(eligible: false)
        model.checkEligibilityIfNeeded(id: person.identityId)
        await until { model.collision(identityId: self.person.identityId) == .missingDashPayKeys }
        await take(.send(.classical), on: model)
        XCTAssertTrue(sent.isEmpty)
    }
}
