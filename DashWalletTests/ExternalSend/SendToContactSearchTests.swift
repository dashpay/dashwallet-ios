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
import SwiftDashSDK
import XCTest

/// pay-any-username AC-01, AC-02: Send to username's «Other users» under the contacts, in every state.
@MainActor
final class SendToContactSearchTests: XCTestCase {
    private let lookup = StubLookup()

    private func contact(_ byte: UInt8, _ username: String) -> ContactItem {
        ContactItem.fixture(idByte: byte, relationship: .established, username: username,
                            createdAt: Date(timeIntervalSince1970: 1))
    }

    private func found(_ byte: UInt8, _ name: String) -> UsernameSearch.Found {
        UsernameSearch.Found(identityId: Data(repeating: byte, count: 32), username: name + ".dash")
    }

    private func makeViewModel(
        _ contacts: [ContactItem], payer: @escaping @MainActor () -> PayerUsername = { .registered },
        identityChanges: AnyPublisher<Void, Never> = Empty().eraseToAnyPublisher()
    ) -> SendToContactPickerViewModel {
        // Platform's folding: letter case, and «o» read as zero.
        let normalize: @MainActor (String) -> String? = { $0.lowercased().replacingOccurrences(of: "o", with: "0") }
        let search = UsernameSearch(lookup: lookup, ownIdentityId: { nil }, normalize: normalize, sleep: { seconds in
            if seconds == 30 { try? await Task.sleep(for: .seconds(3600)) }
        })
        return SendToContactPickerViewModel(contacts: Just(contacts).eraseToAnyPublisher(), search: search,
                                            normalize: normalize, payer: payer,
                                            identityChanges: identityChanges)
    }

    private func type(_ text: String, into vm: SendToContactPickerViewModel) async {
        vm.searchText = text
        for _ in 0 ..< 500 where vm.others == .searching { await Task.yield() }
    }

    func testAPickIsLoggedWithItsKindAndNothingAboutThePerson() {
        var lines: [String] = []
        let vm = SendToContactPickerViewModel(contacts: Just([]).eraseToAnyPublisher(), log: { lines.append($0) })

        vm.logPick(isContact: true)
        vm.logPick(isContact: false)

        XCTAssertEqual(lines, ["Send to username: picked a contact",
                               "Send to username: picked a person who is not a contact"])
    }

    func testNothingTypedShowsTheContactsOnlyAndOneOrTwoCharactersSayToTypeMore() async {
        let vm = makeViewModel([contact(1, "bob"), contact(2, "carol")])
        XCTAssertEqual(vm.others, .none)
        await type("bo", into: vm)
        XCTAssertEqual(vm.others, .hint)
        XCTAssertEqual(vm.visibleContacts.map(\.item.username), ["bob"])
        XCTAssertTrue(lookup.searches.isEmpty)
    }

    func testOtherUsersAreListedWithoutTheContacts() async {
        let vm = makeViewModel([contact(1, "bob")])
        lookup.found = [found(1, "bob"), found(3, "bobby")]
        vm.searchText = "bob"
        XCTAssertEqual(vm.others, .searching)
        await type("bob", into: vm)
        XCTAssertEqual(vm.others, .users([found(3, "bobby")], hasMore: false))
        XCTAssertEqual(vm.visibleContacts.count, 1)
    }

    func testContactsMatchAsPlatformComparesNames() {
        let vm = makeViewModel([contact(1, "bob")])
        vm.searchText = "B0B"
        XCTAssertEqual(vm.visibleContacts.map(\.item.username), ["bob"])
    }

    func testNobodyElseAndNobodyAtAllAreToldApart() async {
        let vm = makeViewModel([contact(1, "bob")])
        lookup.found = [found(1, "bob")]
        await type("bob", into: vm)
        XCTAssertEqual(vm.others, .noOthers)
        lookup.found = []
        await type("zzz", into: vm)
        XCTAssertEqual(vm.others, .nobody)
    }

    func testAPageOfContactsOnlyStillSaysToTypeMore() async {
        let vm = makeViewModel((1 ... 21).map { contact(UInt8($0), "user\($0)") })
        lookup.found = (1 ... 21).map { found(UInt8($0), "user\($0)") }
        await type("user", into: vm)
        XCTAssertEqual(vm.others, .users([], hasMore: true))
    }

    func testAFailedSearchKeepsTheContactsAndTryAgainSearchesAgain() async {
        let vm = makeViewModel([contact(1, "bob")])
        lookup.searchError = PlatformWalletError.unknown("offline")
        await type("bob", into: vm)
        XCTAssertEqual(vm.others, .failed)
        XCTAssertEqual(vm.visibleContacts.count, 1)
        lookup.searchError = nil
        lookup.found = [found(3, "bobby")]
        vm.retrySearch()
        for _ in 0 ..< 500 where vm.others == .searching { await Task.yield() }
        XCTAssertEqual(vm.others, .users([found(3, "bobby")], hasMore: false))
    }

    /// pay-any-username AC-06, AC-07: a payer without a username has no contact list; everyone, the contacts included,
    /// is found by the search and paid as anyone else.
    func testAPayerWithoutAUsernameGetsTheSearchOnly() async {
        let vm = makeViewModel([contact(1, "bob")], payer: { PayerUsername.none })
        XCTAssertTrue(vm.hasNoContacts)
        XCTAssertTrue(vm.visibleContacts.isEmpty)
        XCTAssertEqual(vm.others, .none)
        lookup.found = [found(1, "bob")]
        await type("bob", into: vm)
        XCTAssertEqual(vm.others, .users([found(1, "bob")], hasMore: false))
    }

    /// pay-any-username AC-01: a contact found by a name the list does not match, a second name or one not cached
    /// yet, is listed among the contacts, never dropped from both groups.
    func testAContactFoundByAnotherNameIsListedAmongTheContacts() async {
        let unnamed = ContactItem.fixture(idByte: 2, relationship: .established, username: nil,
                                          createdAt: Date(timeIntervalSince1970: 1))
        for person in [contact(2, "alice"), unnamed] {
            let vm = makeViewModel([person])
            lookup.found = [found(2, "bobby")]
            vm.searchText = ""
            await type("bobby", into: vm)
            XCTAssertEqual(vm.visibleContacts.map(\.id), [person.contactIdentityId])
            XCTAssertEqual(vm.visibleContacts.map(\.item.username), ["bobby.dash"], "shown and paid by the name found")
            XCTAssertEqual(vm.others, .noOthers)
        }
    }

    func testAContactFoundBySearchDoesNotMoveTheContactsAlreadyListed() async {
        let vm = makeViewModel([contact(1, "alice"), contact(2, "bobcat")])
        lookup.found = [found(1, "bob")]
        await type("bob", into: vm)
        let listed = [contact(2, "bobcat"), contact(1, "alice")]
        XCTAssertEqual(vm.visibleContacts.map(\.id), listed.map(\.id))
        XCTAssertEqual(vm.visibleContacts.map(\.item.username), ["bobcat", "bob.dash"],
                       "a name that shows the typed text stays; the other takes the one found")
    }

    /// pay-any-username AC-02: «not known yet» is not «no username».
    func testAPayerNotKnownYetKeepsTheContacts() {
        let vm = makeViewModel([contact(1, "bob")], payer: { .unknown })
        XCTAssertEqual(vm.visibleContacts.count, 1)
    }

    /// What answers «not known yet» is heard: each of these asks about the payer's username again.
    func testTheListAsksAgainAboutThePayerWhenTheIdentityCanAnswer() async {
        let names: [Notification.Name] = [
            Notification.Name("DWDashPayRegistrationStatusUpdatedNotification"),
            DWIdentityRegistrationBridge.stateChangedNotification,
            SwiftDashSDKWalletState.activeWalletDidChangeNotification,
            SwiftDashSDKHost.runtimeDidStartNotification,
            .DWCurrentNetworkDidChange,
        ]
        for name in names {
            var payer = PayerUsername.unknown
            let vm = SendToContactPickerViewModel(
                contacts: Just([contact(1, "bob")]).eraseToAnyPublisher(), payer: { payer })
            payer = .none
            NotificationCenter.default.post(name: name, object: nil)
            for _ in 0 ..< 200 where !vm.contacts.isEmpty { try? await Task.sleep(for: .milliseconds(5)) }
            XCTAssertTrue(vm.contacts.isEmpty, name.rawValue)
        }
    }

    /// AC-14: the first known answer stays; a later change does not rearrange the open list or search.
    func testTheListTakesTheFirstKnownAnswerAboutThePayersUsername() async {
        for (answer, listed) in [(PayerUsername.none, 0), (.registered, 1)] {
            var payer = PayerUsername.unknown
            let changes = PassthroughSubject<Void, Never>()
            let vm = makeViewModel([contact(1, "bob")], payer: { payer },
                                   identityChanges: changes.eraseToAnyPublisher())
            XCTAssertEqual(vm.contacts.count, 1, "not known yet keeps the list")

            payer = answer
            changes.send()
            XCTAssertEqual(vm.contacts.count, listed, "\(answer)")

            payer = answer == .registered ? PayerUsername.none : .registered
            changes.send()
            XCTAssertEqual(vm.contacts.count, listed, "a later change waits for the next opening")
        }
    }
}
#endif
