//
//  Created by Roman Chornyi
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

#if DASHPAY
import Combine
@testable import dashpay
import SwiftUI
import UIKit
import XCTest

/// The screen as the unit tests see it: `isClear` false stands for anything over it, a shown error included.
@MainActor
private final class Surface: AddContactSurface {
    var isClear = true
    private(set) var errors: [String] = []

    func showError(_ message: String) -> Bool {
        guard isClear else { return false }
        errors.append(message)
        isClear = false
        return true
    }

    /// The payer taps OK.
    func closeError() { isClear = true }
}

@MainActor
private final class Service: AddContactService {
    struct Failed: Error {}

    var contacts: [ContactItem] = []
    var incomingRequests: [ContactItem] = []
    var outgoingRequests: [ContactItem] = []

    let changed = PassthroughSubject<Void, Never>()
    var changes: AnyPublisher<Void, Never> { changed.eraseToAnyPublisher() }
    let answering = CurrentValueSubject<Set<Data>, Never>([])
    var answeringRequests: AnyPublisher<Set<Data>, Never> { answering.eraseToAnyPublisher() }
    /// Whom the lists were built for, and whom a re-read builds them for.
    var listsOwner: Data? = Data([7])
    var ownerAfterRefresh: Data? = Data([7])

    /// Registered names by label, and whom each belongs to.
    var names = ["alice": Data([1]), "bob": Data([2]), "carol": Data([3])]
    /// Look-alike spellings Platform reads as a registered label.
    var spellings: [String: String] = [:]
    var eligibility: [Data: Bool] = [:]
    var searchFails = false
    /// Prefixes whose search answers only on `releaseSearch`.
    var heldPrefixes: Set<String> = []
    private var heldSearches: [String: CheckedContinuation<Void, Never>] = [:]

    func isSearchHeld(_ prefix: String) -> Bool { heldSearches[prefix] != nil }
    func releaseSearch(_ prefix: String) { heldSearches.removeValue(forKey: prefix)?.resume() }

    var sendError: Error?
    var holdPIN = false
    /// Held calls answer only on `release…`.
    var holdResolve = false
    var holdSend = false
    private(set) var resolved: [String] = []
    private(set) var sent: [Data] = []
    private(set) var accepted: [Data] = []
    private var heldResolves: [String: CheckedContinuation<Void, Never>] = [:]
    private var heldSend: CheckedContinuation<Void, Never>?
    private var heldPINs: [CheckedContinuation<Void, Never>] = []

    var isPINHeld: Bool { !heldPINs.isEmpty }

    /// The payer enters the PIN of the oldest prompt.
    func passPIN() { heldPINs.removeFirst().resume() }

    var isSendHeld: Bool { heldSend != nil }

    func isResolveHeld(_ name: String) -> Bool { heldResolves[name] != nil }
    func releaseResolve(_ name: String) { heldResolves.removeValue(forKey: name)?.resume() }

    func releaseSend() {
        heldSend?.resume()
        heldSend = nil
    }

    func findUsernames(prefix: String, limit: UInt32) async throws -> [UsernameSearch.Found] {
        if heldPrefixes.contains(prefix) { await withCheckedContinuation { heldSearches[prefix] = $0 } }
        if searchFails { throw Failed() }
        let label = spellings[prefix] ?? prefix
        return names.filter { $0.key.hasPrefix(label) }
            .map { UsernameSearch.Found(identityId: $0.value, username: $0.key + ".dash") }
    }

    func resolveUsername(_ username: String) async throws -> Data? {
        resolved.append(username)
        if holdResolve { await withCheckedContinuation { heldResolves[username] = $0 } }
        return names[spellings[username] ?? username]
    }

    func contactItem(for identityId: Data) -> ContactItem? { nil }

    /// What the local store holds, when the lists do not show it yet.
    var storedIncoming: [ContactItem]?

    func refresh() {
        listsOwner = ownerAfterRefresh
        if let storedIncoming { incomingRequests = storedIncoming }
    }

    func contactRequestEligibility(for identityIds: [Data]) async -> [Data: Bool] {
        eligibility.filter { identityIds.contains($0.key) }
    }

    func sendContactRequest(
        to recipientId: Data, usernameHint: String?, authorized: @MainActor () -> Void
    ) async throws {
        sent.append(recipientId)
        if holdPIN { await withCheckedContinuation { heldPINs.append($0) } }
        authorized()
        if holdSend { await withCheckedContinuation { heldSend = $0 } }
        if let sendError { throw sendError }
    }

    func acceptContactRequest(from senderId: Data, authorized: @MainActor () -> Void) async throws {
        accepted.append(senderId)
        if holdPIN { await withCheckedContinuation { heldPINs.append($0) } }
        authorized()
        if let sendError { throw sendError }
    }
}

private final class Container: UIViewController {
    var isGoing = false
    override var isBeingDismissed: Bool { isGoing }
}

/// pay-any-username AC-08, AC-09: the screen shows an error or a verified scan only while nothing is over it.
@MainActor
final class AddContactViewModelTests: XCTestCase {
    private let service = Service()
    private let surface = Surface()

    private let alice = ContactCandidate(identityId: Data([1]), fullName: "alice.dash")
    private let bob = ContactCandidate(identityId: Data([2]), fullName: "bob.dash")

    /// The scanner's camera prompt may stay over the test host, which is not what these tests are about.
    private var appInFront = true

    private var identity = KnownCurrentIdentity.identity(Data([7]))

    private func makeModel(
        scannedLink: DashPayUserLink? = nil, onScreen: Bool = false, retryDelay: Duration = .milliseconds(10)
    ) -> AddContactViewModel {
        AddContactViewModel(
            scannedLink: scannedLink, service: service, surface: onScreen ? nil : surface,
            isAppInFront: { [unowned self] _ in appInFront },
            ownIdentity: { [unowned self] in identity },
            // As Platform reads a label: «a1ice» is «alice».
            normalize: { $0.lowercased().replacingOccurrences(of: "1", with: "l") },
            searchDelay: .zero, sentCardTime: .milliseconds(200), retryDelay: retryDelay)
    }

    private func code(_ name: String) -> QRScanResult {
        .dashPayUser(DashPayUserLink(identityId: service.names[name.lowercased()] ?? Data([9]), username: name))
    }

    private func settled(_ what: String = "", _ condition: () -> Bool) async {
        for _ in 0 ..< 200 where !condition() { try? await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(condition(), what)
    }

    /// Long enough for anything that may be shown to have been shown.
    private func idle() async { try? await Task.sleep(for: .milliseconds(50)) }

    /// A scan of `name`, checked.
    private func scanned(_ model: AddContactViewModel, _ name: String = "alice") async {
        model.scanned(code(name))
        await settled("verified") { !model.isVerifyingScan }
    }

    /// The payer taps `bob`'s row while the scan of `alice` is still being checked.
    private func scannedUnderATappedRow(_ model: AddContactViewModel) async {
        model.scanned(code("alice"))
        model.open(bob)
        await settled("verified") { !model.isVerifyingScan }
        XCTAssertEqual(model.cover, .preview(bob))
    }

    private func failSearch(_ model: AddContactViewModel, _ query: String = "al") async {
        service.searchFails = true
        model.query = query
        await idle()
    }

    /// AC-08: a request another screen is answering offers no second tap.
    func testARequestAnsweredElsewhereTakesNoTap() async {
        service.incomingRequests = [asking(alice)]
        let model = makeModel()
        service.answering.value = [alice.identityId]
        XCTAssertTrue(model.isBusy(alice.identityId))
        model.queue(.accept(alice))
        await idle()
        XCTAssertTrue(service.accepted.isEmpty)
        service.answering.value = []
        XCTAssertFalse(model.isBusy(alice.identityId), "a failed answer leaves the request answerable")
    }

    /// AC-08: while a picked request waits, its row is busy and the screen takes no other tap.
    func testAPickedRequestHoldsTheOtherControls() async {
        service.holdPIN = true
        service.incomingRequests = [asking(alice), asking(bob)]
        let model = makeModel()
        XCTAssertFalse(model.isAwaitingPIN)

        model.queue(.accept(alice))
        XCTAssertTrue(model.isBusy(alice.identityId))
        XCTAssertTrue(model.isAwaitingPIN)
        model.queue(.accept(bob))
        model.showScanner()
        XCTAssertNil(model.cover)
        await settled("PIN up") { service.isPINHeld }
        XCTAssertEqual(service.accepted, [alice.identityId])

        service.passPIN()
        await settled("PIN entered") { !model.isAwaitingPIN }
    }

    /// AC-09: each error is shown once, in turn, and only while nothing is over the screen.
    func testAScreensErrorsWaitAndNoneReplacesAnother() async {
        let errors = ScreenErrors(surface: surface, retryDelay: .milliseconds(5))
        surface.isClear = false
        errors.raise("first")
        errors.raise("second")
        await idle()
        XCTAssertEqual(surface.errors, [])
        surface.isClear = true
        await settled("first") { surface.errors == ["first"] }
        await idle()
        XCTAssertEqual(surface.errors, ["first"])
        surface.closeError()
        await settled("second") { surface.errors == ["first", "second"] }
    }

    func testAScreensErrorWaitsWhileTheScreenHoldsIt() async {
        let errors = ScreenErrors(surface: surface, retryDelay: .milliseconds(5))
        var mayShow = false
        errors.mayShow = { mayShow }
        errors.raise("failed")
        await idle()
        XCTAssertEqual(surface.errors, [])
        mayShow = true
        await settled("shown") { surface.errors == ["failed"] }
    }

    func testAScanOnAClearScreenOpensUnderTheRegisteredName() async {
        service.spellings = ["a1ice": "alice"]
        let model = makeModel()
        model.scanned(.dashPayUser(DashPayUserLink(identityId: Data([1]), username: "a1ice")))
        await settled { model.cover == .preview(self.alice) }
    }

    /// The PIN prompt and the Send flow are not the screen's own: only the surface knows of them.
    func testAScanAndAnErrorWaitForWhateverIsOverTheScreen() async {
        let model = makeModel()
        surface.isClear = false
        await scanned(model)
        await idle()
        XCTAssertNil(model.cover)
        surface.isClear = true
        await settled("no model event tells it") { model.cover == .preview(self.alice) }
        model.closeCover()

        surface.isClear = false
        await failSearch(model)
        XCTAssertTrue(surface.errors.isEmpty)
        surface.isClear = true
        await settled { self.surface.errors.count == 1 }
    }

    func testAScanWaitsForEachSheetAndOpensOnceItHasClosed() async {
        let sheets: [(AddContactViewModel) -> Void] = [
            { $0.open(self.bob) }, { $0.showMyQR() }, { $0.showScanner() },
        ]
        for (index, show) in sheets.enumerated() {
            let model = makeModel()
            service.holdResolve = true
            model.scanned(code("alice"))
            show(model)
            surface.isClear = false
            let covering = model.cover
            await settled { self.service.isResolveHeld("alice") }
            service.releaseResolve("alice")
            await settled { !model.isVerifyingScan }
            await idle()
            XCTAssertEqual(model.cover, covering, "\(index)")
            model.closeCover()
            await idle()
            XCTAssertNil(model.cover, "\(index): still closing")
            surface.isClear = true
            model.coverDismissed()
            await settled("\(index)") { model.cover == .preview(self.alice) }
            model.closeCover()
            model.coverDismissed()
            await idle()
            XCTAssertNil(model.cover, "\(index): once")
        }
    }

    func testAScanWaitsForTheRequestAndItsCard() async {
        let model = makeModel()
        service.holdSend = true
        model.queue(.send(bob))
        await settled { self.service.isSendHeld }
        await scanned(model)
        await idle()
        XCTAssertNil(model.cover, "the request")
        service.releaseSend()
        await settled { model.sentToUsername != nil }
        await idle()
        XCTAssertNil(model.cover, "the card")
        await settled { model.cover == .preview(self.alice) }
    }

    func testAQueuedRequestStartsBeforeAWaitingScan() async {
        let model = makeModel()
        await scannedUnderATappedRow(model)
        service.holdSend = true
        model.queue(.send(bob))
        await settled { self.service.isSendHeld }
        XCTAssertEqual(model.sendingIds, [bob.identityId])
        XCTAssertNil(model.cover)
        service.releaseSend()
        await settled { model.cover == .preview(self.alice) }
    }

    /// The PIN is never presented from a controller that is disappearing.
    func testAQueuedRequestWaitsForThePreviewToHaveClosed() async {
        let model = makeModel()
        model.open(bob)
        surface.isClear = false
        model.queue(.send(bob))
        await idle()
        XCTAssertTrue(service.sent.isEmpty)
        surface.isClear = true
        await settled { self.service.sent == [self.bob.identityId] }
    }

    func testAnErrorWaitsForThePINNotForTheWholeRequest() async {
        let model = makeModel()
        service.holdPIN = true
        service.holdSend = true
        model.queue(.send(bob))
        await settled { self.service.isPINHeld }
        await scanned(model)
        await failSearch(model)
        XCTAssertTrue(surface.errors.isEmpty, "the PIN")
        service.passPIN()
        await settled("the request is still on the network") { self.surface.errors.count == 1 }
        XCTAssertNil(model.cover)
        surface.closeError()
        await idle()
        XCTAssertNil(model.cover, "the scan waits for the request")
        service.releaseSend()
        await settled { model.cover == .preview(self.alice) }
    }

    func testEveryFailedRequestIsReported() async {
        let model = makeModel()
        service.sendError = Service.Failed()
        service.holdPIN = true
        service.incomingRequests = [alice, bob].map { asking($0) }
        for (index, target) in [alice, bob].enumerated() {
            surface.isClear = true
            model.queue(.accept(target))
            await settled { self.service.accepted.count == index + 1 }
            surface.isClear = false
            service.passPIN()
            await settled { model.sendingIds.isEmpty }
        }
        surface.isClear = true
        await settled { self.surface.errors.count == 1 }
        surface.closeError()
        await settled { self.surface.errors.count == 2 }
    }

    func testAnOlderSearchsAnswerLeavesTheNewerOneSearching() async {
        let model = makeModel()
        service.heldPrefixes = ["al", "ali"]
        model.query = "al"
        await settled { self.service.isSearchHeld("al") }
        model.query = "ali"
        await settled { self.service.isSearchHeld("ali") }
        service.releaseSearch("al")
        await idle()
        XCTAssertTrue(model.isSearching)
        service.releaseSearch("ali")
        await settled { !model.isSearching }
        XCTAssertEqual(model.results, [alice])
    }

    /// A row can be acted on, so it goes as soon as the field asks for something else: at once, not after the lookup.
    func testAChangedQueryDropsTheRowsOfTheOneBeforeAtOnce() async {
        let model = makeModel()
        model.query = "al"
        await settled { model.results == [self.alice] }
        service.heldPrefixes = ["bob"]

        model.query = "bob"

        XCTAssertTrue(model.results.isEmpty)
        XCTAssertTrue(model.isSearching)
        await settled { self.service.isSearchHeld("bob") }
        XCTAssertTrue(model.results.isEmpty)
        service.releaseSearch("bob")
        await settled { !model.isSearching }
        XCTAssertEqual(model.results.map(\.fullName), ["bob.dash"])
    }

    func testTheSameQuerySearchedAgainKeepsItsRows() async {
        let model = makeModel()
        model.query = "al"
        await settled { model.results == [self.alice] }
        service.heldPrefixes = ["al"]

        model.query = "al "

        XCTAssertEqual(model.results, [alice])
        await settled { self.service.isSearchHeld("al") }
        service.releaseSearch("al")
        await settled { !model.isSearching }
        XCTAssertEqual(model.results, [alice])
    }

    func testANewerSearchDropsTheOlderSearchsError() async {
        let model = makeModel()
        surface.isClear = false
        await failSearch(model)
        service.searchFails = false
        model.query = "ali"
        await settled { model.results == [self.alice] }
        surface.isClear = true
        await idle()
        XCTAssertTrue(surface.errors.isEmpty)
    }

    func testANewerScanDropsTheOlderScansError() async throws {
        let payment = QRScanResult.invitation(try XCTUnwrap(URL(string: "https://example.org/invite")))
        for next in [code("alice"), payment] {
            let model = makeModel()
            surface.isClear = false
            await scanned(model, "nobody")
            model.scanned(next)
            _ = model.takeRedirect()
            await settled { !model.isVerifyingScan }
            surface.isClear = true
            await idle()
            XCTAssertTrue(surface.errors.isEmpty)
            model.closeCover()
        }
    }

    /// The long retry delay: the request starts because the dismissal is reported, not on a later look.
    func testAQueuedRequestStartsAsSoonAsThePreviewHasClosed() async {
        let model = makeModel(retryDelay: .seconds(60))
        model.open(bob)
        surface.isClear = false
        model.queue(.send(bob))
        await idle()
        surface.isClear = true
        model.coverDismissed()
        await settled { self.service.sent == [self.bob.identityId] }
    }

    func testNothingElseOpensFromAPickedRequestUntilItsPIN() async {
        let model = makeModel()
        service.holdPIN = true
        surface.isClear = false
        model.queue(.send(bob))
        assertNothingOpens(model, "before the request starts")
        surface.isClear = true
        await settled { self.service.isPINHeld }
        assertNothingOpens(model, "before the PIN")
        await idle()
        XCTAssertTrue(service.accepted.isEmpty)
        service.passPIN()
        await idle()
        model.open(alice)
        XCTAssertEqual(model.cover, .preview(alice), "open again once the PIN has passed")
    }

    /// A row's Accept may sync before its PIN.
    func testNothingElseOpensBetweenARowsAcceptAndItsPIN() async {
        let model = makeModel()
        service.holdPIN = true
        service.incomingRequests = [asking(alice)]
        model.queue(.accept(alice))
        await settled { self.service.isPINHeld }
        assertNothingOpens(model, "before the PIN")
        await idle()
        XCTAssertEqual(service.accepted, [alice.identityId])
        service.passPIN()
        await idle()
        model.showScanner()
        XCTAssertEqual(model.cover, .scanner)
    }

    private func assertNothingOpens(_ model: AddContactViewModel, _ when: String) {
        model.open(alice)
        model.showMyQR()
        model.showScanner()
        model.queue(.accept(alice))
        XCTAssertNil(model.cover, when)
    }

    /// A wipe or a wallet switch: what the screen holds belonged to the identity it opened for.
    func testNothingHeldOutlivesTheIdentity() async {
        for next in [KnownCurrentIdentity.none, .identity(Data([8]))] {
            identity = .identity(Data([7]))
            let model = makeModel()
            surface.isClear = false
            await holdAScanAnErrorAndARequest(model)
            identity = next
            surface.isClear = true
            await idle()
            XCTAssertNil(model.cover, "\(next)")
            XCTAssertTrue(surface.errors.isEmpty, "\(next)")
            XCTAssertTrue(service.sent.isEmpty, "\(next)")
            XCTAssertFalse(model.isWatching, "\(next)")
        }
    }

    /// A runtime rebuild: the same identity is unreadable for a moment.
    func testHeldThingsWaitOutAnUnknownIdentity() async {
        let model = makeModel()
        surface.isClear = false
        await holdAScanAnErrorAndARequest(model)
        identity = .unknown
        surface.isClear = true
        await idle()
        XCTAssertNil(model.cover)
        XCTAssertTrue(surface.errors.isEmpty)
        XCTAssertTrue(service.sent.isEmpty)
        identity = .identity(Data([7]))
        await settled("the request") { self.service.sent == [self.bob.identityId] }
        await settled("the error") { self.surface.errors.count == 1 }
        surface.closeError()
        await settled("the scan") { model.cover == .preview(self.alice) }
    }

    func testAScreenOpenedWhileTheIdentityIsUnknownStillDropsAtAWipe() async {
        identity = .unknown
        let model = makeModel()
        surface.isClear = false
        await scanned(model)
        identity = .identity(Data([7]))
        await idle()
        identity = .none
        surface.isClear = true
        await idle()
        XCTAssertNil(model.cover)
        XCTAssertFalse(model.isWatching)
    }

    private func asking(_ target: ContactCandidate) -> ContactItem {
        ContactItem(
            contactIdentityId: target.identityId, relationship: .incoming, username: target.fullName,
            profileDisplayName: nil, alias: nil, note: nil, isHidden: false, paymentChannelBroken: false,
            avatarURL: nil, publicMessage: nil, createdAt: Date(timeIntervalSince1970: 1),
            incomingCreatedAt: nil, outgoingCreatedAt: nil)
    }

    /// pay-any-username AC-08: a rebuild empties the lists, and the preview offers what the relationship allows.
    func testAHeldScanOpensOnListsReadAgain() async {
        let model = makeModel()
        surface.isClear = false
        await scanned(model)
        service.listsOwner = nil
        surface.isClear = true
        await settled { model.cover == .preview(self.alice) }
        XCTAssertEqual(model.collision(identityId: alice.identityId), .none)
    }

    func testNoRelationshipIsReadFromListsThatAreNotTheScreens() async {
        let model = makeModel()
        service.ownerAfterRefresh = nil
        for owner in [nil, Data([8])] {
            service.listsOwner = owner
            XCTAssertEqual(model.collision(identityId: alice.identityId), .unknown)
            XCTAssertNil(model.contactItem(for: alice.identityId))
            XCTAssertFalse(AddContactPreviewSheet.offersPay(model.collision(identityId: alice.identityId)))
        }
        // Nothing but the screen tells the lists to fill again.
        service.ownerAfterRefresh = Data([7])
        service.changed.send()
        await settled { model.collision(identityId: self.alice.identityId) == .none }
        await settled { !model.isWatching }
    }

    func testARowsAcceptWaitsForListsThatCanBeRead() async {
        let model = makeModel()
        service.incomingRequests = [asking(alice)]
        identity = .unknown
        model.queue(.accept(alice))
        await idle()
        XCTAssertTrue(service.accepted.isEmpty, "identity unknown")
        service.listsOwner = nil
        service.ownerAfterRefresh = nil
        identity = .identity(Data([7]))
        await idle()
        XCTAssertTrue(service.accepted.isEmpty, "lists not read")
        service.ownerAfterRefresh = Data([7])
        await settled { self.service.accepted == [self.alice.identityId] }
    }

    func testAScreenOpenedWhileTheIdentityIsUnknownKnowsItsOwnName() async {
        identity = .unknown
        service.listsOwner = nil
        let model = makeModel()
        model.appeared()
        await idle()
        XCTAssertEqual(model.collision(identityId: alice.identityId), .unknown)
        service.ownerAfterRefresh = alice.identityId
        identity = .identity(alice.identityId)
        await settled { model.collision(identityId: self.alice.identityId) == .isSelf }
    }

    func testAHeldErrorAloneIsDroppedForAnotherIdentity() async {
        let model = makeModel()
        surface.isClear = false
        await failSearch(model)
        identity = .none
        surface.isClear = true
        await idle()
        XCTAssertTrue(surface.errors.isEmpty)
        XCTAssertFalse(model.isWatching)
    }

    func testAHeldScanAloneWaitsOutAnUnknownIdentity() async {
        let model = makeModel()
        surface.isClear = false
        await scanned(model)
        identity = .unknown
        surface.isClear = true
        await idle()
        XCTAssertNil(model.cover)
        identity = .identity(Data([7]))
        await settled { model.cover == .preview(self.alice) }
    }

    private func holdAScanAnErrorAndARequest(_ model: AddContactViewModel) async {
        await scanned(model)
        await failSearch(model)
        model.queue(.send(bob))
    }

    func testTheWatchEndsOnceNothingWaits() async {
        let model = makeModel()
        surface.isClear = false
        await scanned(model)
        XCTAssertTrue(model.isWatching)
        surface.isClear = true
        await settled { model.cover == .preview(self.alice) }
        await settled { !model.isWatching }
    }

    func testTheWatchDoesNotKeepTheScreenAlive() async {
        weak var released: AddContactViewModel?
        surface.isClear = false
        do {
            let model = makeModel()
            released = model
            await scanned(model)
            await idle()
        }
        await settled { released == nil }
    }

    func testACancelledPINFreesTheWaitingScan() async {
        let model = makeModel()
        service.sendError = SwiftDashSDKContactsService.ServiceError.authCancelled
        await scannedUnderATappedRow(model)
        model.queue(.send(bob))
        await settled { model.cover == .preview(self.alice) }
        XCTAssertTrue(surface.errors.isEmpty)
    }

    func testARowTappedWhileASheetClosesIsNotReplaced() async {
        let model = makeModel()
        model.showMyQR()
        surface.isClear = false
        await scanned(model)
        model.closeCover()
        model.open(bob)
        surface.isClear = true
        model.coverDismissed()
        await idle()
        XCTAssertEqual(model.cover, .preview(bob))
        model.closeCover()
        model.coverDismissed()
        await settled { model.cover == .preview(self.alice) }
    }

    func testANewerScanDropsTheWaitingOneAlsoWhenItFails() async {
        let model = makeModel()
        surface.isClear = false
        await scanned(model)
        await scanned(model, "nobody")
        surface.isClear = true
        await settled { self.surface.errors.count == 1 }
        surface.closeError()
        await idle()
        XCTAssertNil(model.cover)
    }

    func testANewerScanCancelsTheOneStillBeingChecked() async {
        let model = makeModel()
        service.holdResolve = true
        model.scanned(code("alice"))
        await settled { self.service.isResolveHeld("alice") }
        model.scanned(code("bob"))
        await settled { self.service.isResolveHeld("bob") }
        service.releaseResolve("alice")
        await idle()
        XCTAssertNil(model.cover)
        XCTAssertTrue(model.isVerifyingScan, "the spinner is the newer scan's")
        service.releaseResolve("bob")
        await settled { model.cover == .preview(self.bob) }
    }

    func testAPaymentCodeDropsBothScansAndIsRoutedOnce() async throws {
        let payment = QRScanResult.invitation(try XCTUnwrap(URL(string: "https://example.org/invite")))
        for heldStill in [true, false] {
            let model = makeModel()
            service.holdResolve = heldStill
            surface.isClear = false
            model.scanned(code("alice"))
            if heldStill {
                await settled { self.service.isResolveHeld("alice") }
            } else {
                await settled { !model.isVerifyingScan }
            }
            model.showScanner()
            model.scanned(payment)
            XCTAssertFalse(model.isVerifyingScan)
            service.releaseResolve("alice")
            surface.isClear = true
            model.coverDismissed()
            XCTAssertNotNil(model.takeRedirect())
            XCTAssertNil(model.takeRedirect())
            await idle()
            XCTAssertNil(model.cover, "\(heldStill)")
        }
    }

    /// The route presents its flow in the turn it is taken, so an error held under the scanner comes after it.
    func testAHeldErrorIsNotShownBeforeTheRoutedCodeIsTaken() async throws {
        let model = makeModel()
        model.showScanner()
        await failSearch(model)
        model.scanned(.invitation(try XCTUnwrap(URL(string: "https://example.org/invite"))))
        model.coverDismissed()
        await idle()
        XCTAssertTrue(surface.errors.isEmpty)
        XCTAssertNotNil(model.takeRedirect())
        await settled { self.surface.errors.count == 1 }
    }

    func testARoutedLinkIsCheckedOnce() async {
        let model = makeModel(scannedLink: DashPayUserLink(identityId: Data([1]), username: "alice"))
        model.appeared()
        await settled { model.cover == .preview(self.alice) }
        model.appeared()
        await idle()
        XCTAssertEqual(service.resolved, ["alice"])
    }

    func testAQueuedActionReadsTheRelationshipAgain() async {
        let model = makeModel()
        service.contacts = [ContactItem.fixture(idByte: 0x02, relationship: .established, username: "bob",
                                                createdAt: Date(timeIntervalSince1970: 1))]
        let known = ContactCandidate(identityId: service.contacts[0].contactIdentityId, fullName: "bob.dash")
        model.queue(.send(known))
        await idle()
        model.queue(.accept(alice))
        await idle()
        XCTAssertTrue(service.sent.isEmpty)
        XCTAssertTrue(service.accepted.isEmpty)

        service.eligibility = [bob.identityId: false]
        model.checkEligibility(id: bob.identityId)
        await settled { model.eligibilityById[self.bob.identityId] == false }
        model.queue(.send(bob))
        await settled { self.surface.errors.count == 1 }
        XCTAssertTrue(service.sent.isEmpty)
    }

    /// A rebuild empties the lists, and nothing tells them to fill again.
    func testAPickedAcceptReadsTheListsAgain() async {
        let model = makeModel()
        let stored = ContactItem.fixture(idByte: 0x02, relationship: .incoming, username: "bob",
                                         createdAt: Date(timeIntervalSince1970: 1))
        service.storedIncoming = [stored]
        let asking = ContactCandidate(identityId: stored.contactIdentityId, fullName: "bob.dash")
        model.queue(.accept(asking))
        await settled { self.service.accepted == [asking.identityId] }
    }

    func testAnIncomingRequestIsAcceptedFromTheRowAndFromThePreview() async {
        let model = makeModel()
        service.incomingRequests = [ContactItem.fixture(idByte: 0x02, relationship: .incoming, username: "bob",
                                                        createdAt: Date(timeIntervalSince1970: 1))]
        let asking = ContactCandidate(identityId: service.incomingRequests[0].contactIdentityId, fullName: "bob.dash")
        model.queue(.accept(asking))
        await settled { self.service.accepted == [asking.identityId] && model.sendingIds.isEmpty }
        model.queue(.accept(asking))
        await settled { self.service.accepted.count == 2 }
    }

    func testTheSearchListsTheFoundNames() async {
        let model = makeModel()
        model.query = "al"
        await settled { model.results == [self.alice] }
        await failSearch(model, "ali")
        await settled { self.surface.errors.count == 1 }
        XCTAssertTrue(model.results.isEmpty)
    }

    // MARK: The screen itself

    /// The lock screen is a window of its own, which UIKit's presentation chain does not show.
    func testNothingIsShownWhileTheAppIsNotInFront() async throws {
        appInFront = false
        let model = makeModel(onScreen: true)
        let (window, controller) = try host(model)
        defer { window.isHidden = true }
        await scanned(model)
        await idle()
        XCTAssertNil(model.cover)
        appInFront = true
        await settled { model.cover == .preview(self.alice) }
        await atRest(controller)
        model.closeCover()
    }

    private func host(_ model: AddContactViewModel) throws -> (UIWindow, UIViewController) {
        try host(UIHostingController(rootView: AddContactScreen(model: model)))
    }

    /// AC-09: nothing of the screen's own goes over it while it is still being presented or dismissed.
    func testTheSurfaceIsNotClearWhileTheScreenIsMoving() async throws {
        let model = makeModel(onScreen: true)
        let surface = AddContactScreenSurface(anchor: model.anchor, isAppInFront: { _ in true })
        XCTAssertFalse(surface.isClear, "not on screen yet")
        let screen = UIHostingController(rootView: AddContactScreen(model: model))
        let (window, root) = try host(UIViewController())
        defer { window.isHidden = true }
        root.present(screen, animated: true)
        await settled { model.anchor.controller?.view.window != nil }
        XCTAssertFalse(surface.isClear, "being presented")
        await atRest(screen)
        XCTAssertTrue(surface.isClear)
        root.dismiss(animated: true)
        XCTAssertFalse(surface.isClear, "being dismissed")
    }

    /// A container that is going reports it before, and without, any transition coordinator.
    func testTheSurfaceIsNotClearInsideAContainerThatIsBeingDismissed() async throws {
        let model = makeModel(onScreen: true)
        let surface = AddContactScreenSurface(anchor: model.anchor, isAppInFront: { _ in true })
        let container = Container()
        let screen = UIHostingController(rootView: AddContactScreen(model: model))
        container.addChild(screen)
        container.view.addSubview(screen.view)
        screen.view.frame = container.view.bounds
        screen.didMove(toParent: container)
        let (window, _) = try host(container)
        defer { window.isHidden = true }
        await settled { model.anchor.controller?.view.window != nil }
        await settled("on screen") { surface.isClear }
        container.isGoing = true
        XCTAssertFalse(surface.isClear)
    }

    /// The scene's state is passed in: the test host's own scene is not always active.
    func testTheAppIsNotInFrontUnderTheLockScreenOrBeforeTheLockDecision() {
        // A lock decision made while the app is not active leaves an earlier pending mark in place.
        let isApplicationActive = WalletLifecycleOverlayPresenter.shared.isApplicationActive
        WalletLifecycleOverlayPresenter.shared.isApplicationActive = { true }
        defer {
            WalletLifecycleOverlayPresenter.shared.setLockScreenVisible(false)
            WalletLifecycleOverlayPresenter.shared.isApplicationActive = isApplicationActive
        }
        WalletLifecycleOverlayPresenter.shared.setLockScreenVisible(false)
        XCTAssertTrue(AddContactScreenSurface.isAppInFront(sceneState: .foregroundActive))
        XCTAssertFalse(AddContactScreenSurface.isAppInFront(sceneState: .foregroundInactive))
        WalletLifecycleOverlayPresenter.shared.setLockScreenVisible(true)
        XCTAssertFalse(AddContactScreenSurface.isAppInFront(sceneState: .foregroundActive))
        WalletLifecycleOverlayPresenter.shared.setLockScreenVisible(false)
        WalletLifecycleOverlayPresenter.shared.markLockDecisionPending()
        XCTAssertFalse(AddContactScreenSurface.isAppInFront(sceneState: .foregroundActive))
    }

    func testAScanOfAScreenThatHasGoneIsShownNowhere() async throws {
        let model = makeModel(onScreen: true)
        let (window, _) = try host(model)
        defer { window.isHidden = true }
        service.holdResolve = true
        model.scanned(code("alice"))
        await settled { self.service.isResolveHeld("alice") }
        window.rootViewController = UIViewController()
        service.releaseResolve("alice")
        await settled { !model.isVerifyingScan }
        await idle()
        XCTAssertNil(model.cover)
    }

    private func host(_ controller: UIViewController) throws -> (UIWindow, UIViewController) {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        return (window, controller)
    }

    private func alert(over host: UIViewController) -> UIAlertController? {
        var top = host
        while let next = top.presentedViewController { top = next }
        return top as? UIAlertController
    }

    /// Waits until no presentation is animating. The simulator has no camera, so the scanner raises its own alert
    /// a moment after it appears, and UIKit asserts on a dismissal that cuts into it.
    private func atRest(_ host: UIViewController) async {
        var quiet = 0
        for _ in 0 ..< 200 where quiet < 100 {
            var top = host
            while let next = top.presentedViewController { top = next }
            let moving = top.transitionCoordinator != nil || top.isBeingPresented || top.isBeingDismissed
            quiet = moving ? 0 : quiet + 5
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    /// AC-09: the PIN prompt and the Send flow are UIKit controllers the screen did not present.
    func testAnErrorNeverClosesAControllerOverTheScreen() async throws {
        for style in [UIModalPresentationStyle.pageSheet, .overFullScreen, .fullScreen] {
            let model = makeModel(onScreen: true)
            let (window, controller) = try host(model)
            defer { window.isHidden = true }
            let over = UIViewController()
            over.modalPresentationStyle = style
            controller.present(over, animated: false)
            await atRest(controller)
            await failSearch(model)
            await atRest(controller)
            XCTAssertIdentical(controller.presentedViewController, over, "\(style.rawValue): still up")
            XCTAssertNil(over.presentedViewController, "\(style.rawValue): nothing over it")
            over.dismiss(animated: false)
            await settled("\(style.rawValue): then the error") { self.alert(over: controller) != nil }
            await atRest(controller)
            alert(over: controller)?.dismiss(animated: false)
        }
    }

    func testASecondErrorIsShownAfterTheFirstIsRead() async throws {
        let model = makeModel(onScreen: true)
        let (window, controller) = try host(model)
        defer { window.isHidden = true }
        await failSearch(model)
        await settled { self.alert(over: controller) != nil }
        XCTAssertEqual(alert(over: controller)?.actions.map(\.style), [.cancel], "the payer can close it")
        await atRest(controller)
        await scanned(model, "nobody")
        alert(over: controller)?.dismiss(animated: true)
        await settled("the second") { self.alert(over: controller)?.message?.hasPrefix("nobody") == true }
        await atRest(controller)
        alert(over: controller)?.dismiss(animated: true)
        await settled { controller.presentedViewController == nil }
        service.searchFails = false
        model.scanned(code("alice"))
        await settled("nothing stays blocked") { model.cover == .preview(self.alice) }
        model.closeCover()
    }

    func testAFailedSearchLeavesTheScreensPreviewUp() async throws {
        let model = makeModel(onScreen: true)
        let (window, controller) = try host(model)
        defer { window.isHidden = true }
        model.open(bob)
        await atRest(controller)
        await failSearch(model)
        await atRest(controller)
        XCTAssertEqual(model.cover, .preview(bob))
        XCTAssertNil(alert(over: controller))
        model.closeCover()
        await settled { self.alert(over: controller) != nil }
    }

    /// The screen's `onAppear` hands a code scanned elsewhere to the model.
    func testTheScreenChecksARoutedLinkOnAppearing() async throws {
        let model = makeModel(scannedLink: DashPayUserLink(identityId: Data([1]), username: "alice"), onScreen: true)
        let (window, _) = try host(model)
        defer { window.isHidden = true }
        await settled { model.cover == .preview(self.alice) }
        model.closeCover()
    }

    /// The screen's own scanner and My QR cover it without ending the check of a code scanned before.
    func testAScanOutlivesTheScreensOwnSheetsAndOpensOnceTheyHaveClosed() async throws {
        let sheets: [(AddContactViewModel) -> Void] = [
            { $0.open(self.bob) }, { $0.showMyQR() }, { $0.showScanner() },
        ]
        for (index, show) in sheets.enumerated() {
            let model = makeModel(onScreen: true)
            let (window, controller) = try host(model)
            defer { window.isHidden = true }

            service.holdResolve = true
            model.scanned(code("alice"))
            await settled { self.service.isResolveHeld("alice") }
            show(model)
            await settled("\(index): presented") { controller.presentedViewController != nil }
            await atRest(controller)
            XCTAssertTrue(model.isVerifyingScan, "\(index): still checking")
            service.releaseResolve("alice")
            await settled { !model.isVerifyingScan }
            model.closeCover()
            await settled("\(index): opens") { model.cover == .preview(self.alice) }
            await settled("\(index): on screen") { controller.presentedViewController != nil }
            await atRest(controller)
            model.closeCover()
            await settled("\(index): gone") { controller.presentedViewController == nil }
        }
    }
}
#endif
