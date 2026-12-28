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

/// The Add Contact screen asks before it sends: the request goes out with the
/// step the sheet showed, and only one that was not sent is offered again.
@MainActor
final class AddContactViewModelTests: XCTestCase {
    private typealias ServiceError = SwiftDashSDKContactsService.ServiceError

    private let person = ContactCandidate(
        identityId: Data((0..<32).map { _ in UInt8.random(in: 0...255) }), fullName: "alice.dash")

    /// The steps the screen handed over, in order.
    private var sent: [ContactRequestStep] = []
    private var kept: [ContactActionNotice] = []

    private func model(
        preview: Result<ContactActionPreview, Error> = .success(ContactActionPreview(step: .keyExchange, feeCredits: 1)),
        outcome: Result<ContactActionOutcome, Error> = .success(.sent),
        eligible: Bool? = nil
    ) -> AddContactViewModel {
        var actions = AddContactViewModel.Actions()
        actions.preview = { _ in try preview.get() }
        actions.send = { _, step in
            self.sent.append(step)
            return try outcome.get()
        }
        actions.accept = { _ in XCTFail("Nothing is accepted here") }
        actions.enableDashPay = {}
        actions.addKeyExchangeKeys = {}
        actions.eligibility = { _ in eligible }
        actions.keepNotice = { self.kept.append($0) }
        let model = AddContactViewModel(actions: actions, ownIdentityId: { nil })
        model.screenAppeared()
        return model
    }

    /// Opens the sheet, waits for its answer, and takes `action`.
    private func take(_ action: AddContactViewModel.PreviewAction, on model: AddContactViewModel) async {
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
    }

    func testAddedKeysLeadBackToTheSheetAndSendNothing() async {
        for action: AddContactViewModel.PreviewAction in [.enableDashPay, .addKeyExchangeKeys] {
            let model = model(preview: .success(ContactActionPreview(step: .addKeyExchangeKeys)))
            await take(action, on: model)
            await until { model.previewTarget == self.person }
            XCTAssertTrue(sent.isEmpty)
        }
    }

    func testSomeoneWithoutTheClassicalKeysIsNotAsked() async {
        let model = model(eligible: false)
        model.checkEligibilityIfNeeded(id: person.identityId)
        await until { model.collision(identityId: self.person.identityId) == .missingDashPayKeys }
        await take(.send(.classical), on: model)
        XCTAssertTrue(sent.isEmpty)
    }
}
