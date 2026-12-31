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

import Combine
@testable import dashpay
import SwiftDashSDK
import SwiftUI
import XCTest

#if DASHPAY
/// SCR-02's state (AC-01, AC-02, AC-03): one fresh read per opening and per Check again, each answer a state, Core
/// always available.
@MainActor
final class ContactPayChoiceViewModelTests: XCTestCase {
    @MainActor
    private final class Reader: ContactRecipientReading {
        var answer: ContactRecipientAnswer = .couldNotBeChecked
        var hold = false
        private(set) var calls = 0
        private(set) var usernames: [String] = []
        private var held: CheckedContinuation<Void, Never>?

        var isHeld: Bool { held != nil }

        func release() {
            held?.resume()
            held = nil
        }

        private(set) var sources: [ShieldedTipSource] = []
        private(set) var askedForName: [Bool] = []

        func read(
            username: String, contactIdentityId: Data, source: ShieldedTipSource, withName: Bool
        ) async -> ContactRecipientAnswer {
            calls += 1
            usernames.append(username)
            sources.append(source)
            askedForName.append(withName)
            let mine = answer
            if hold { await withCheckedContinuation { held = $0 } }
            return mine
        }
    }

    /// The profile reads the pay choice asks for, by contact.
    @MainActor
    private final class Profiles: ContactProfileRefreshing {
        private(set) var reads: [Data] = []
        var onRead: (() -> Void)?

        func refresh(contactIdentityId: Data) async {
            reads.append(contactIdentityId)
            onRead?()
        }
    }

    /// The contact list the sheet follows.
    @MainActor
    private final class Listed: EstablishedContactChecking {
        var held: [ContactItem] = []

        func contact(contactIdentityId: Data) -> ContactItem? {
            held.first { $0.contactIdentityId == contactIdentityId }
        }
    }

    private let reader = Reader()
    private let profiles = Profiles()
    private let listed = Listed()
    private let notifications = NotificationCenter()
    private let review = ShieldedTipReview(
        recipient: ShieldedTipRecipient(identityId: Data(repeating: 0xC1, count: 32),
                                        address: Data(repeating: 0xD4, count: 43)),
        change: .new, unresolved: false)

    private func contact(username: String? = "alice") -> ContactItem {
        ContactItem.fixture(idByte: 0xC1, relationship: .established, username: username, alias: "Alice",
                            createdAt: Date(timeIntervalSince1970: 1))
    }

    private func makeViewModel(_ contact: ContactItem) -> ContactPayChoiceViewModel {
        ContactPayChoiceViewModel(contact: contact, reader: reader, profiles: profiles, contacts: listed,
                                  payer: .registered, notificationCenter: notifications)
    }

    private func opened(_ answer: ContactRecipientAnswer, username: String? = "alice") async
        -> ContactPayChoiceViewModel {
        reader.answer = answer
        let vm = makeViewModel(contact(username: username))
        await vm.open()
        return vm
    }

    // MARK: - Each state

    func testEachAnswerIsAState() async {
        let payable = await opened(.payable(review))
        XCTAssertEqual(payable.shielded, .payable)
        XCTAssertTrue(payable.shielded.isSelectable)
        let moved = await opened(.usernameMoved)
        XCTAssertEqual(moved.shielded, .usernameMoved)
        let notPublished = await opened(.notPublished)
        XCTAssertEqual(notPublished.shielded, .notPublished)
        let error = await opened(.couldNotBeChecked)
        XCTAssertEqual(error.shielded, .couldNotBeChecked)
        XCTAssertTrue(error.shielded.offersCheckAgain)
        // On the pay choice a name that no longer exists could not be checked (SCR-02).
        let gone = await opened(.nameGone)
        XCTAssertEqual(gone.shielded, .couldNotBeChecked)
        for state in [moved.shielded, notPublished.shielded] {
            XCTAssertFalse(state.isSelectable)
            XCTAssertFalse(state.offersCheckAgain)
        }
    }

    /// A username held with its «.dash» is read under the full name.
    func testTheContactIsReadUnderItsFullUsername() async {
        _ = await opened(.payable(review), username: "alice.dash")
        XCTAssertEqual(reader.usernames, ["alice.dash"])
    }

    /// No source is chosen on the pay choice: its read names the wallet's Shielded account, and an earlier payment
    /// is not shown here but refused at Continue (OD-27), and a `maybePaid` one is a caution on Confirm.
    func testThePayChoiceReadsTheShieldedAccountAndShowsNoEarlierPayment() async {
        let maybePaid = ShieldedTipReview(
            recipient: review.recipient, change: .maybePaid(recipient: review.recipient), unresolved: false)
        let vm = await opened(.payable(maybePaid))
        XCTAssertEqual(reader.sources, [.account(0)])
        XCTAssertEqual(vm.shielded, .payable)
    }

    func testAContactWithoutAUsernameIsNotReadAndHasNoCheckAgain() async {
        let vm = await opened(.payable(review), username: nil)
        XCTAssertEqual(vm.shielded, .usernameNotKnown)
        XCTAssertFalse(vm.shielded.offersCheckAgain)
        XCTAssertEqual(reader.calls, 0)
    }

    func testTheReasonsAreTheScreensTexts() {
        XCTAssertEqual(ContactPayChoiceViewModel.ShieldedState.checking.reason(to: "Bob"), "Checking…")
        XCTAssertEqual(ContactPayChoiceViewModel.ShieldedState.usernameNotKnown.reason(to: "Bob"),
                       "This username is not known yet")
        XCTAssertEqual(ContactPayChoiceViewModel.ShieldedState.usernameMoved.reason(to: "Bob"),
                       "This username now belongs to someone else")
        XCTAssertEqual(ContactPayChoiceViewModel.ShieldedState.notPublished.reason(to: "Bob"),
                       "Bob has not published a shielded address")
        XCTAssertEqual(
            ContactPayChoiceViewModel.ShieldedState.couldNotBeChecked.reason(to: "Bob"), "Could not be checked")
        XCTAssertEqual(ContactPayChoiceViewModel.ShieldedState.payable.reason(to: "Bob"),
                       "Private payment. Bob won't see who sent it.")
    }

    /// The title pays a person, so it does not borrow DashSpend's "Pay %@" (pay an amount) and its translations.
    /// After a translation pull this compares real German: if the service fills "Pay %@ (contact)" with the price
    /// button's text, it fails on purpose — the title needs its own translation.
    func testTheTitleNamesTheContactUnderItsOwnKey() throws {
        let vm = makeViewModel(contact())
        XCTAssertEqual(vm.title, "Pay Alice")
        let de = try XCTUnwrap(Bundle(for: ContactPayChoiceViewModel.self)
            .path(forResource: "de", ofType: "lproj").flatMap(Bundle.init(path:)))
        let priceButton = de.localizedString(forKey: "Pay %@", value: nil, table: nil)
        XCTAssertNotEqual(priceButton, "Pay %@", "the price button is translated in German")
        let titleInGerman = ContactPayChoiceViewModel.title(of: contact(), bundle: de)
        XCTAssertNotEqual(titleInGerman, String(format: priceButton, "Alice"))
        XCTAssertTrue(titleInGerman.contains("Alice"))
    }

    // MARK: - Reads

    func testOneReadPerOpeningAndPerCheckAgain() async {
        let vm = await opened(.couldNotBeChecked)
        await vm.open()
        XCTAssertEqual(reader.calls, 1, "a second appearance of the same sheet reads nothing")
        reader.answer = .payable(review)
        await vm.checkAgain()
        XCTAssertEqual(reader.calls, 2)
        XCTAssertEqual(vm.shielded, .payable)
        await vm.checkAgain()
        XCTAssertEqual(reader.calls, 2, "Check again is offered only in the error state")
        let reopened = makeViewModel(contact())
        await reopened.open()
        XCTAssertEqual(reader.calls, 3, "every new opening reads again")
    }

    func testCheckingWhileTheReadRunsAndCoreStaysAvailable() async {
        reader.answer = .payable(review)
        reader.hold = true
        let vm = makeViewModel(contact())
        var picked: [String] = []
        vm.onCore = { _ in picked.append("core") }
        vm.onShielded = { _, _ in picked.append("shielded") }
        let opening = Task { await vm.open() }
        for _ in 0 ..< 200 where !reader.isHeld { await Task.yield() }
        XCTAssertEqual(vm.shielded, .checking)
        vm.chooseShielded()
        XCTAssertEqual(picked, [], "Shielded cannot be chosen while checking")
        reader.release()
        await opening.value
        XCTAssertEqual(vm.shielded, .payable)
        vm.chooseShielded()
        XCTAssertEqual(picked, ["shielded"])

        let checking = makeViewModel(contact())
        checking.onCore = { _ in picked.append("core") }
        reader.hold = true
        let second = Task { await checking.open() }
        for _ in 0 ..< 200 where !reader.isHeld { await Task.yield() }
        checking.chooseCore()
        XCTAssertEqual(picked, ["shielded", "core"], "Core can be chosen while checking")
        reader.release()
        await second.value
    }

    /// One choice per sheet: the sheet closes on it, so a second tap while it closes opens nothing more.
    func testASecondTapAfterAChoiceDoesNothing() async {
        reader.answer = .payable(review)
        let vm = makeViewModel(contact())
        var picked: [String] = []
        vm.onCore = { _ in picked.append("core") }
        vm.onShielded = { _, _ in picked.append("shielded") }
        await vm.open()
        vm.chooseShielded()
        vm.chooseShielded()
        vm.chooseCore()
        XCTAssertEqual(picked, ["shielded"])
    }

    /// The sheet's natural height is its pinned header plus its rows (`ContactPayChoiceSheetHost` sizes the detent to
    /// it); an answer with Check again is no shorter than Checking.
    func testTheSheetsNaturalHeightIsTheHeaderPlusTheRows() async {
        reader.answer = .couldNotBeChecked
        let vm = makeViewModel(contact())
        let checking = ContactPayChoiceSheet.naturalHeight(of: vm, width: 390)
        XCTAssertGreaterThan(checking, CappedSheetBody<SwiftUI.EmptyView>.headerHeight)
        await vm.open()
        XCTAssertGreaterThanOrEqual(ContactPayChoiceSheet.naturalHeight(of: vm, width: 390), checking)
    }

    // MARK: - The contact's profile (MO-1237 AC-3)

    /// Every opening asks once for the contact's profile to be refreshed, through the one refresher, next to the
    /// recipient read; a second appearance and Check again ask for none.
    func testEachOpeningReadsTheContactsProfileOnce() async {
        let read = expectation(description: "the profile is read")
        profiles.onRead = { read.fulfill() }
        let vm = await opened(.couldNotBeChecked)
        await fulfillment(of: [read], timeout: 2)
        let again = expectation(description: "a second profile read")
        again.isInverted = true
        profiles.onRead = { again.fulfill() }
        await vm.open()
        await vm.checkAgain()
        await fulfillment(of: [again], timeout: 0.5)
        XCTAssertEqual(profiles.reads, [Data(repeating: 0xC1, count: 32)])
        XCTAssertEqual(reader.calls, 2)
    }

    /// The sheet shows the stored name at once, and the refreshed one in place once the contact list holds it.
    func testTheTitleFollowsTheContactListInPlace() async {
        let cached = ContactItem.fixture(idByte: 0xC1, relationship: .established, username: "alice",
                                         profileDisplayName: "Alice", createdAt: Date(timeIntervalSince1970: 1))
        let vm = makeViewModel(cached)
        XCTAssertEqual(vm.title, "Pay Alice")
        let fresh = ContactItem.fixture(idByte: 0xC1, relationship: .established, username: "alice",
                                        profileDisplayName: "Alicia", createdAt: Date(timeIntervalSince1970: 1))
        listed.held = [fresh]
        notifications.post(name: SwiftDashSDKContactsService.contactsDidChangeNotification, object: nil)
        await contactListDelivered()
        XCTAssertEqual(vm.contact, fresh)
        XCTAssertEqual(vm.title, "Pay Alicia")
    }

    /// A username that arrives while the sheet is open is checked: the Shielded row answers for the title's username.
    func testAUsernameArrivingWhileOpenIsChecked() async {
        reader.answer = .payable(review)
        let vm = makeViewModel(contact(username: nil))
        await vm.open()
        XCTAssertEqual(vm.shielded, .usernameNotKnown)
        XCTAssertEqual(reader.calls, 0)

        listed.held = [contact(username: "alice")]
        notifications.post(name: SwiftDashSDKContactsService.contactsDidChangeNotification, object: nil)
        await contactListDelivered()
        for _ in 0 ..< 200 where vm.shielded != .payable { await Task.yield() }

        XCTAssertEqual(reader.usernames, ["alice"])
        XCTAssertEqual(vm.shielded, .payable)
    }

    /// A username that arrives before the sheet opens is the one the opening reads.
    func testAUsernameArrivingBeforeTheOpeningIsTheOneRead() async {
        reader.answer = .payable(review)
        let vm = makeViewModel(contact(username: nil))
        XCTAssertEqual(vm.shielded, .usernameNotKnown)
        listed.held = [contact(username: "alice")]
        notifications.post(name: SwiftDashSDKContactsService.contactsDidChangeNotification, object: nil)
        await contactListDelivered()
        XCTAssertEqual(vm.shielded, .checking)
        XCTAssertEqual(reader.calls, 0)

        await vm.open()
        XCTAssertEqual(reader.usernames, ["alice"])
        XCTAssertEqual(vm.shielded, .payable)
    }

    /// The answer for an earlier username, landing after the read for the changed one, is dropped.
    func testAnAnswerForAnEarlierUsernameIsDropped() async {
        reader.answer = .payable(review)
        reader.hold = true
        let vm = makeViewModel(contact(username: "alice"))
        let opening = Task { await vm.open() }
        for _ in 0 ..< 200 where !reader.isHeld { await Task.yield() }
        XCTAssertTrue(reader.isHeld)

        reader.hold = false
        reader.answer = .notPublished
        listed.held = [contact(username: "alicia")]
        notifications.post(name: SwiftDashSDKContactsService.contactsDidChangeNotification, object: nil)
        await contactListDelivered()
        for _ in 0 ..< 200 where vm.shielded != .notPublished { await Task.yield() }
        XCTAssertEqual(vm.shielded, .notPublished)

        reader.release()
        await opening.value
        XCTAssertEqual(reader.usernames, ["alice", "alicia"])
        XCTAssertEqual(vm.shielded, .notPublished, "alice's answer came last and is dropped")
    }

    /// The moment the title shows another username, Shielded stops being selectable for the earlier one.
    func testAChangedUsernameStopsShieldedAtOnce() async {
        reader.answer = .payable(review)
        let vm = makeViewModel(contact(username: "alice"))
        var picked: [String] = []
        vm.onShielded = { _, _ in picked.append("shielded") }
        await vm.open()
        XCTAssertEqual(vm.shielded, .payable)

        reader.hold = true
        listed.held = [contact(username: "alicia")]
        notifications.post(name: SwiftDashSDKContactsService.contactsDidChangeNotification, object: nil)
        // The first main-queue turn after the change's delivery, before any task the delivery started: a tap here
        // must already find the row checking.
        let tapped = expectation(description: "a tap right after the change")
        var stateAtTap: ContactPayChoiceViewModel.ShieldedState?
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                stateAtTap = vm.shielded
                vm.chooseShielded()
            }
            tapped.fulfill()
        }
        await fulfillment(of: [tapped], timeout: 2)
        XCTAssertEqual(stateAtTap, .checking)
        XCTAssertEqual(picked, [], "no Shielded on alice's answer under alicia's title")
        for _ in 0 ..< 200 where !reader.isHeld { await Task.yield() }
        reader.release()
        for _ in 0 ..< 200 where vm.shielded != .payable { await Task.yield() }
        XCTAssertEqual(reader.usernames, ["alice", "alicia"])
    }

    /// Shielded hands its host the contact the row was checked for: after a username change, the one re-read.
    func testShieldedHandsOverTheContactItsRowChecked() async {
        reader.answer = .payable(review)
        let vm = makeViewModel(contact(username: "alice"))
        var paid: [String?] = []
        vm.onShielded = { destination, _ in
            if case .dashPayContact(let target) = destination.type { paid.append(target.username) }
        }
        await vm.open()

        listed.held = [contact(username: "alicia")]
        notifications.post(name: SwiftDashSDKContactsService.contactsDidChangeNotification, object: nil)
        await contactListDelivered()
        for _ in 0 ..< 200 where vm.shielded != .payable { await Task.yield() }
        vm.chooseShielded()

        XCTAssertEqual(reader.usernames, ["alice", "alicia"])
        XCTAssertEqual(paid, ["alicia"])
    }

    /// A shielded address the contact publishes while the sheet is open is read again, with the username unchanged:
    /// the fresh recipient read decides the Shielded row, not the cached address.
    func testAnAddressPublishedWhileOpenIsReadAgain() async {
        let vm = await opened(.notPublished)
        XCTAssertEqual(vm.shielded, .notPublished)
        reader.answer = .payable(review)
        var published = contact()
        published.shieldedAddress = Data(repeating: 0xD4, count: 43)
        listed.held = [published]
        notifications.post(name: SwiftDashSDKContactsService.contactsDidChangeNotification, object: nil)
        await contactListDelivered()
        for _ in 0 ..< 200 where vm.shielded != .payable { await Task.yield() }
        XCTAssertEqual(reader.calls, 2, "a published address was not read again")
        XCTAssertEqual(vm.shielded, .payable)
    }

    /// An address the contact removes while the sheet is open is read again too.
    func testAnAddressRemovedWhileOpenIsReadAgain() async {
        reader.answer = .payable(review)
        var published = contact()
        published.shieldedAddress = Data(repeating: 0xD4, count: 43)
        let vm = makeViewModel(published)
        await vm.open()
        XCTAssertEqual(vm.shielded, .payable)
        reader.answer = .notPublished
        listed.held = [contact()]
        notifications.post(name: SwiftDashSDKContactsService.contactsDidChangeNotification, object: nil)
        await contactListDelivered()
        for _ in 0 ..< 200 where vm.shielded != .notPublished { await Task.yield() }
        XCTAssertEqual(reader.calls, 2, "a removed address was not read again")
        XCTAssertEqual(vm.shielded, .notPublished)
    }

    /// The same recipient listed again reads nothing more.
    func testAnUnchangedRecipientReadsNothingMore() async {
        let vm = await opened(.payable(review))
        listed.held = [contact()]
        notifications.post(name: SwiftDashSDKContactsService.contactsDidChangeNotification, object: nil)
        await contactListDelivered()
        for _ in 0 ..< 50 { await Task.yield() }
        XCTAssertEqual(reader.calls, 1)
        XCTAssertEqual(vm.shielded, .payable)
    }

    /// After a choice the sheet is closing: a changed username reads nothing more.
    func testAChangedUsernameAfterAChoiceReadsNothing() async {
        reader.answer = .payable(review)
        let vm = makeViewModel(contact(username: "alice"))
        await vm.open()
        vm.chooseCore()
        listed.held = [contact(username: "alicia")]
        notifications.post(name: SwiftDashSDKContactsService.contactsDidChangeNotification, object: nil)
        await contactListDelivered()
        for _ in 0 ..< 50 { await Task.yield() }
        XCTAssertEqual(reader.calls, 1)
    }

    /// AC-01, US-05: from the search row through the pay choice to the Core step, a re-read of the contact list
    /// keeps the name found.
    func testAFoundUsernameIsKeptFromTheSearchRowToTheCoreStep() async throws {
        reader.answer = .payable(review)
        let lookup = StubLookup()
        lookup.found = [UsernameSearch.Found(identityId: Data(repeating: 0xC1, count: 32), username: "bobby")]
        let search = UsernameSearch(lookup: lookup, ownIdentityId: { nil }, normalize: { $0 }, sleep: { seconds in
            if seconds == 30 { try? await Task.sleep(for: .seconds(3600)) }
        })
        let picker = SendToContactPickerViewModel(
            contacts: Just([contact()]).eraseToAnyPublisher(), search: search, normalize: { $0 },
            payer: { .registered }, identityChanges: Empty().eraseToAnyPublisher())
        picker.searchText = "bobby"
        for _ in 0 ..< 500 where picker.others == .searching { await Task.yield() }
        let row = try XCTUnwrap(picker.visibleContacts.first)

        let vm = ContactPayChoiceViewModel(picked: row, reader: reader, profiles: profiles, contacts: listed,
                                           payer: .registered, notificationCenter: notifications)
        var core: PickedContact?
        var shieldedName: String?
        await vm.open()
        listed.held = [contact()]
        notifications.post(name: SwiftDashSDKContactsService.contactsDidChangeNotification, object: nil)
        await contactListDelivered()
        for _ in 0 ..< 50 { await Task.yield() }
        XCTAssertEqual(reader.usernames, ["bobby"])
        XCTAssertEqual(chosen(vm)?.username, "bobby")

        // `chosen` spent the first sheet's one choice.
        let forCore = ContactPayChoiceViewModel(picked: row, reader: reader, profiles: profiles, contacts: listed,
                                                payer: .registered, notificationCenter: notifications)
        forCore.onCore = { core = $0 }
        forCore.chooseCore()
        let second = ContactPayChoiceViewModel(picked: row, reader: reader, profiles: profiles, contacts: listed,
                                               payer: .registered, notificationCenter: notifications)
        second.onShielded = { _, picked in shieldedName = picked?.item.username }
        await second.open()
        second.chooseShielded()
        XCTAssertEqual(shieldedName, "bobby")
        let listedNow = contact()
        let send = SendViewModel(contactLookup: { _ in listedNow })
        send.setContactRecipient(try XCTUnwrap(core))
        XCTAssertEqual(send.contactRecipient?.username, "bobby", "the immediate re-read")
        NotificationCenter.default.post(name: SwiftDashSDKContactsService.contactsDidChangeNotification, object: nil)
        await contactListDelivered()
        XCTAssertEqual(send.contactRecipient?.username, "bobby")
    }

    /// A contact picked by the list's own name follows the list.
    func testAPickByTheListsNameFollowsTheList() {
        var picked = PickedContact(contact(username: "alice"))
        picked.follow(contact(username: "alicia"))
        XCTAssertEqual(picked.item.username, "alicia")
    }

    /// AC-07: with no identity to read, the sheet's own answer offers no Core.
    func testAPayerNobodyKnowsIsOfferedNoCore() {
        let vm = ContactPayChoiceViewModel(contact: contact(), reader: reader, profiles: profiles, contacts: listed,
                                           notificationCenter: notifications)
        XCTAssertFalse(vm.offersCore)
    }

    /// A contact gone from the list keeps what the sheet shows; its choices refuse it further on.
    func testAContactNoLongerListedKeepsTheShownValues() async {
        let vm = makeViewModel(contact())
        notifications.post(name: SwiftDashSDKContactsService.contactsDidChangeNotification, object: nil)
        await contactListDelivered()
        XCTAssertEqual(vm.contact, contact())
    }

    /// The contact list's change reaches the sheet on the main queue: one turn of it after the post.
    private func contactListDelivered() async {
        let delivered = expectation(description: "the main queue turned")
        DispatchQueue.main.async { delivered.fulfill() }
        await fulfillment(of: [delivered], timeout: 2)
    }

    /// Close ends the sheet's choices: a row tapped while it closes opens nothing.
    func testARowTappedAfterCloseDoesNothing() async {
        reader.answer = .payable(review)
        let vm = makeViewModel(contact())
        var events: [String] = []
        vm.onCore = { _ in events.append("core") }
        vm.onShielded = { _, _ in events.append("shielded") }
        vm.onClose = { events.append("close") }
        await vm.open()
        vm.close()
        vm.chooseCore()
        vm.chooseShielded()
        vm.close()
        XCTAssertEqual(events, ["close"])
    }
    // MARK: - Any recipient (pay-any-username AC-03, AC-04, AC-07, AC-10)

    private let strangerId = Data(repeating: 0xE5, count: 32)

    private func stranger() -> ContactPayChoiceViewModel {
        ContactPayChoiceViewModel(identityId: strangerId, username: "carol.dash", reader: reader, profiles: profiles)
    }

    private func chosen(_ vm: ContactPayChoiceViewModel) -> ContactTarget? {
        var target: ContactTarget?
        vm.onShielded = { destination, _ in
            if case .dashPayContact(let found) = destination.type { target = found }
        }
        vm.chooseShielded()
        return target
    }

    func testSomeoneWhoIsNotAContactGetsShieldedOnly() async {
        reader.answer = .payable(review, displayName: "Carol Jones")
        let vm = stranger()
        XCTAssertFalse(vm.offersCore)
        XCTAssertEqual(vm.title, "Pay carol", "the username until the read names them")
        XCTAssertEqual(vm.usernameLine, "carol")
        var core = 0
        vm.onCore = { _ in core += 1 }
        await vm.open()
        XCTAssertEqual(reader.usernames, ["carol.dash"])
        XCTAssertEqual(reader.askedForName, [true])
        XCTAssertTrue(profiles.reads.isEmpty, "no contact's profile to refresh")
        XCTAssertEqual(vm.shielded, .payable)
        XCTAssertEqual(vm.title, "Pay Carol Jones")
        XCTAssertEqual(vm.usernameLine, "carol")
        vm.chooseCore()
        XCTAssertEqual(core, 0)
        let target = chosen(vm)
        XCTAssertEqual(target?.identityId, strangerId)
        XCTAssertEqual(target?.name, "Carol Jones")
        XCTAssertEqual(target?.wasContact, false)
        XCTAssertEqual(target?.hasCoreWay, false)
    }

    func testSomeoneWhoCannotBePaidPrivatelyHasNoWayAtAll() async {
        reader.answer = .notPublished
        let vm = stranger()
        await vm.open()
        XCTAssertEqual(vm.shielded, .notPublished)
        XCTAssertFalse(vm.offersCore)
        XCTAssertNil(chosen(vm))
    }

    func testAContactWithABrokenCoreChannelGetsShieldedOnly() async {
        reader.answer = .payable(review)
        let broken = ContactItem.fixture(idByte: 0xC1, relationship: .established, username: "alice", alias: "Alice",
                                         createdAt: Date(timeIntervalSince1970: 1), paymentChannelBroken: true)
        let vm = makeViewModel(broken)
        XCTAssertFalse(vm.offersCore)
        XCTAssertNil(vm.usernameLine)
        await vm.open()
        XCTAssertEqual(reader.askedForName, [false])
        let target = chosen(vm)
        XCTAssertEqual(target?.wasContact, true)
        XCTAssertEqual(target?.hasCoreWay, false, "no «Pay via Core» on a later refusal")
    }

    func testAWorkingContactKeepsBothWaysAndAPayerWithoutAUsernameHasNoCore() async {
        reader.answer = .payable(review)
        let vm = makeViewModel(contact())
        XCTAssertTrue(vm.offersCore)
        XCTAssertNil(vm.usernameLine)
        await vm.open()
        XCTAssertEqual(chosen(vm)?.hasCoreWay, true)

        let unnamed = ContactPayChoiceViewModel(
            contact: contact(), reader: reader, profiles: profiles, contacts: listed, payer: PayerUsername.none,
            notificationCenter: notifications)
        XCTAssertFalse(unnamed.offersCore)
        await unnamed.open()
        XCTAssertEqual(chosen(unnamed)?.hasCoreWay, false)
    }
}
#endif
