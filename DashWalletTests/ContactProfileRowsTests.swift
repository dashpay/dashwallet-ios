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

@testable import dashpay
import SwiftDashSDK
import XCTest

#if DASHPAY
/// The profile's «payments between us» (pay-contact-from-profile AC-08…AC-11): its Core rows with the shielded rows
/// History names for this contact's identity, newest first and «Date unknown» last, following History's passes.
@MainActor
final class ContactProfileRowsTests: XCTestCase {
    private struct AliceListed: EstablishedContactChecking {
        let contact: ContactItem

        func contact(contactIdentityId: Data) -> ContactItem? {
            contactIdentityId == contact.contactIdentityId ? contact : nil
        }
    }

    @MainActor
    private struct NoProfileReads: ContactProfileRefreshing {
        func refresh(contactIdentityId: Data) async {}
    }

    private let alice = ContactItem.fixture(idByte: 0xC1, relationship: .established, alias: "Alex",
                                            createdAt: Date(timeIntervalSince1970: 1))
    private let alex = Data(repeating: 0xC2, count: 32)
    /// The rows are paid from the wallet's Shielded account.
    private let store = ShieldedContactPayments()

    private func shielded(_ id: UInt8, contact: Data, status: ShieldedActivityItem.Status = .pending,
                          at seconds: UInt64?, notePosition: UInt64? = nil) -> ShieldedActivityItem {
        ShieldedActivityItem(row: PersistentShieldedActivity(
            walletId: Data(repeating: 0x71, count: 32), accountIndex: 0, entryId: Data(repeating: id, count: 32),
            kindTag: ShieldedActivityItem.Kind.sent.rawValue, direction: 1, status: status.rawValue,
            amount: 1_000_000_000, fee: 114_140_000, hasFee: true, blockHeight: 0, hasBlockHeight: false,
            createdAtMs: seconds.map { $0 * 1000 } ?? 0, minNotePosition: notePosition ?? 0,
            hasMinNotePosition: notePosition != nil, identityId: Data(),
            counterparty: Data(repeating: 0x17, count: 43), memo: Data(), noteCmxs: Data(repeating: id, count: 32),
            spentNullifiers: Data()),
            contact: ShieldedContactAttribution(contactIdentityId: contact, name: "Alex"))
    }

    private func core(_ txid: String, at seconds: TimeInterval) -> SwiftDashSDKContactsService.ContactPayment {
        SwiftDashSDKContactsService.ContactPayment(
            txid: txid, amountDuffs: 1_000, direction: .sent, memo: nil,
            date: Date(timeIntervalSince1970: seconds), fiatString: nil)
    }

    private func makeViewModel() -> ContactProfilePayViewModel {
        ContactProfilePayViewModel(contact: alice, profiles: NoProfileReads(), contactPayments: store,
                                   contacts: AliceListed(contact: alice),
                                   log: { _ in })
    }

    private func ids(_ rows: [ContactProfilePayViewModel.ProfilePaymentRow]) -> [String] { rows.map(\.id) }

    // MARK: - Which rows

    func testOnlyThisIdentitysRowsAreListedEvenUnderTheSameName() {
        store.replace(with: [
            shielded(1, contact: alice.contactIdentityId, at: 100), shielded(2, contact: alex, at: 200),
        ], identity: .noIdentity, generation: store.generation)
        let viewModel = makeViewModel()
        XCTAssertEqual(viewModel.shieldedRows.map(\.entryId), [Data(repeating: 1, count: 32)])
    }

    func testAnEmptyStoreListsTheCoreRowsOnly() {
        let viewModel = makeViewModel()
        let rows = viewModel.paymentRows(core: [core("aa", at: 10)])
        XCTAssertEqual(ids(rows), ["core-aa"])
    }

    // MARK: - Order (AC-08)

    func testRowsAreNewestFirstWithDateUnknownLast() {
        store.replace(with: [
            shielded(1, contact: alice.contactIdentityId, at: nil, notePosition: 5),
            shielded(2, contact: alice.contactIdentityId, at: 300),
        ], identity: .noIdentity, generation: store.generation)
        let viewModel = makeViewModel()
        let rows = viewModel.paymentRows(core: [core("aa", at: 100), core("bb", at: 400)])
        XCTAssertEqual(ids(rows), ["core-bb", "shielded-\(shieldedId(2))", "core-aa", "shielded-\(shieldedId(1))"])
    }

    /// «Date unknown» rows, and rows of one timestamp, in History's order: newest on-chain position first, then by
    /// id; not in the order the store's fetch returned them (review-2026-12-11 R5).
    func testUndatedAndEqualDateRowsAreInHistorysOrder() {
        store.replace(with: [
            shielded(1, contact: alice.contactIdentityId, at: nil, notePosition: 5),
            shielded(3, contact: alice.contactIdentityId, at: nil, notePosition: 1),
            shielded(4, contact: alice.contactIdentityId, at: nil, notePosition: 9),
            shielded(6, contact: alice.contactIdentityId, at: 300),
            shielded(7, contact: alice.contactIdentityId, at: 300),
        ], identity: .noIdentity, generation: store.generation)
        let rows = makeViewModel().paymentRows(core: [])
        XCTAssertEqual(ids(rows), [UInt8]([7, 6, 4, 1, 3]).map { "shielded-\(shieldedId($0))" })
    }

    /// History and the profile order the same rows by one rule.
    func testTheProfileOrdersShieldedRowsAsHistoryDoes() {
        let items = [
            shielded(1, contact: alice.contactIdentityId, at: nil, notePosition: 5),
            shielded(3, contact: alice.contactIdentityId, at: nil, notePosition: 1),
            shielded(4, contact: alice.contactIdentityId, at: nil, notePosition: 9),
            shielded(6, contact: alice.contactIdentityId, at: 300),
            shielded(7, contact: alice.contactIdentityId, at: 300),
            shielded(8, contact: alice.contactIdentityId, at: 200, notePosition: 2),
        ]
        store.replace(with: items, identity: .noIdentity, generation: store.generation)
        var history = items.map { TransactionListDataItem.shieldedActivity($0) }
        history.sortInHistoryOrder()
        XCTAssertEqual(ids(makeViewModel().paymentRows(core: [])), history.map { "shielded-\($0.id)" })
    }

    /// History's in-place update adds a row to a day group (a new row, or one moved there by a date change) through
    /// one function, which leaves the group in History's order: equal dates by on-chain position, then id (re-review
    /// P9, Q4).
    func testARowAddedToADayGroupTakesHistorysPlace() {
        let rows = [
            shielded(6, contact: alice.contactIdentityId, at: 300, notePosition: 1),
            shielded(7, contact: alice.contactIdentityId, at: 300, notePosition: 4),
            shielded(8, contact: alice.contactIdentityId, at: 300),
            shielded(9, contact: alice.contactIdentityId, at: 200),
        ].map { TransactionListDataItem.shieldedActivity($0) }
        var group = [rows[2], rows[3]]
        group.insertInHistoryOrder(rows[0])
        group.insertInHistoryOrder(rows[1])
        XCTAssertEqual(group.map(\.id), [UInt8]([7, 6, 8, 9]).map(shieldedId))
        var rebuilt = rows
        rebuilt.sortInHistoryOrder()
        XCTAssertEqual(group.map(\.id), rebuilt.map(\.id), "the same order the full rebuild gives")
    }

    /// History's in-place update of a row whose date changed inside its day group leaves the group in History's
    /// order, as the full rebuild does (re-review S2).
    func testARowChangedInsideItsDayGroupTakesHistorysPlace() {
        let earlier = shielded(6, contact: alice.contactIdentityId, at: 300)
        let changing = shielded(9, contact: alice.contactIdentityId, at: 200)
        let changed = shielded(9, contact: alice.contactIdentityId, at: 400)
        var group = [earlier, changing].map { TransactionListDataItem.shieldedActivity($0) }
        group.replaceInHistoryOrder(at: 1, with: .shieldedActivity(changed))
        XCTAssertEqual(group.map(\.id), [UInt8]([9, 6]).map(shieldedId))
        var rebuilt = [earlier, changed].map { TransactionListDataItem.shieldedActivity($0) }
        rebuilt.sortInHistoryOrder()
        XCTAssertEqual(group.map(\.id), rebuilt.map(\.id), "the same order the full rebuild gives")
    }

    private func shieldedId(_ byte: UInt8) -> String {
        ShieldedActivityItem.id(entryId: Data(repeating: byte, count: 32), accountIndex: 0)
    }

    // MARK: - Freshness (AC-11)

    func testAPassMovingARowToSentUpdatesTheOpenProfile() {
        store.replace(with: [shielded(1, contact: alice.contactIdentityId, status: .pending, at: 100)],
                      identity: .noIdentity, generation: store.generation)
        let viewModel = makeViewModel()
        store.replace(with: [shielded(1, contact: alice.contactIdentityId, status: .confirmed, at: 100)],
                      identity: .noIdentity, generation: store.generation)
        XCTAssertEqual(viewModel.shieldedRows.map(\.status), [.confirmed])
    }

    func testANewPendingRowFromAnotherEntryAppears() {
        let viewModel = makeViewModel()
        XCTAssertTrue(viewModel.shieldedRows.isEmpty)
        store.replace(with: [shielded(4, contact: alice.contactIdentityId, at: 500)],
                      identity: .noIdentity, generation: store.generation)

        XCTAssertEqual(viewModel.shieldedRows.count, 1)
    }

    func testAScopeChangeEmptiesTheProfilesShieldedRows() {
        store.replace(with: [shielded(1, contact: alice.contactIdentityId, at: 100)],
                      identity: .noIdentity, generation: store.generation)

        let viewModel = makeViewModel()
        store.clear()
        XCTAssertTrue(viewModel.shieldedRows.isEmpty)
    }

    /// A payment made while the Send flow covered the profile is listed when the payer is back: History's pass
    /// reached the open profile through the store while the flow was up, with no read of its own on the return.
    func testAPassWhileSendCoversTheProfileIsListedOnTheReturn() throws {
        let viewModel = makeViewModel()
        _ = viewModel.tapPay()
        let host = try XCTUnwrap(viewModel.presenter.chooseShielded())
        store.replace(with: [shielded(5, contact: alice.contactIdentityId, at: 600)],
                      identity: .noIdentity, generation: store.generation)
        XCTAssertEqual(viewModel.shieldedRows.count, 1, "listed while the flow is up")

        _ = viewModel.presenter.sendEnded(
            .success(.toast(message: "Sent"), txidWire: nil, callbackURL: nil), contact: alice, host: host)
        XCTAssertEqual(viewModel.shieldedRows.count, 1)
    }

    // MARK: - Identity Shielded syncing (owner, 2026-12-22)

    /// The profile's Activity list leads with the syncing row exactly while History's last pass read the identity as
    /// not decided, with the Shielded rows under it; it goes once the identity is decided, and never shows for a
    /// wallet with no identity.
    func testTheActivityListHasTheSyncingRowExactlyWhileSyncing() {
        let viewModel = makeViewModel()
        let ordered = ["shielded-1", "request-1"]
        XCTAssertEqual(viewModel.activityList(ordered, syncingRow: "syncing", relationship: .established), ordered, "no pass yet")

        store.replace(with: [shielded(1, contact: alice.contactIdentityId, at: 100)],
                      identity: .syncing, generation: store.generation)
        XCTAssertTrue(viewModel.showsIdentitySyncing)
        XCTAssertEqual(viewModel.activityList(ordered, syncingRow: "syncing", relationship: .established), ["syncing"] + ordered)
        let noRows: [String] = []
        XCTAssertEqual(viewModel.activityList(noRows, syncingRow: "syncing", relationship: .established), ["syncing"],
                       "with no rows the syncing row is the list, not «No payments»")
        XCTAssertEqual(viewModel.shieldedRows.count, 1, "the Shielded row stays listed")

        store.replace(with: [], identity: .decided(account: IdentityShieldedAccountStore.accountBase),
                      generation: store.generation)
        XCTAssertEqual(viewModel.activityList(ordered, syncingRow: "syncing", relationship: .established), ordered)

        store.replace(with: [], identity: .noIdentity, generation: store.generation)
        XCTAssertEqual(viewModel.activityList(ordered, syncingRow: "syncing", relationship: .established), ordered)

        store.replace(with: [], identity: .syncing, generation: store.generation)
        store.clear()
        XCTAssertFalse(viewModel.showsIdentitySyncing, "a scope change takes it away until the next pass")
    }

    /// AC-09's Given: only an established contact can have been paid privately by the identity. On the profile of
    /// an incoming or outgoing request there is no syncing row while syncing, and an empty list stays empty
    /// («No payments with this contact yet»); an established contact keeps it.
    func testTheSyncingRowShowsOnlyOnAnEstablishedContactsProfile() {
        let viewModel = makeViewModel()
        store.replace(with: [], identity: .syncing, generation: store.generation)
        XCTAssertTrue(viewModel.showsIdentitySyncing)
        let ordered = ["request-1"]
        let empty: [String] = []
        for relationship in [ContactRelationship.incoming, .outgoing] {
            XCTAssertEqual(viewModel.activityList(ordered, syncingRow: "syncing", relationship: relationship),
                           ordered, "\(relationship)")
            XCTAssertEqual(viewModel.activityList(empty, syncingRow: "syncing", relationship: relationship), [],
                           "\(relationship): the list is empty, so the profile shows «No payments with this contact yet»")
        }
        XCTAssertEqual(viewModel.activityList(empty, syncingRow: "syncing", relationship: .established), ["syncing"])
    }

    /// pay-any-username AC-15: beside the payments named for a request's sender the list says it may be short.
    func testARequestsPaymentsAreLedByTheSyncingRow() {
        let viewModel = makeViewModel()
        store.replace(with: [shielded(1, contact: alice.contactIdentityId, at: 100)],
                      identity: .syncing, generation: store.generation)
        for relationship in [ContactRelationship.incoming, .outgoing] {
            XCTAssertEqual(viewModel.activityList(["shielded-1"], syncingRow: "syncing", relationship: relationship),
                           ["syncing", "shielded-1"], "\(relationship)")
        }
    }

    /// The Add contact preview reads the same flag, and lists no card without a payment to show.
    func testThePreviewsCardNeedsPayAndAPaymentAndFollowsSyncing() {
        let item = shielded(1, contact: alice.contactIdentityId, at: 100)
        XCTAssertTrue(AddContactPreviewSheet.showsActivity(.none, rows: [item]))
        XCTAssertFalse(AddContactPreviewSheet.showsActivity(.none, rows: []))
        XCTAssertFalse(AddContactPreviewSheet.showsActivity(.established, rows: [item]))

        let person = PersonPaymentsViewModel(identityId: alice.contactIdentityId, contactPayments: store)
        XCTAssertFalse(person.showsIdentitySyncing)
        store.replace(with: [], identity: .syncing, generation: store.generation)
        XCTAssertTrue(person.showsIdentitySyncing)
    }

    /// VoiceOver reads the syncing row as one element: «Identity Shielded, Syncing…».
    func testTheSyncingRowReadsIdentityShieldedSyncing() {
        XCTAssertEqual(ContactProfileIdentitySyncingRow().spokenText, "Identity Shielded, Syncing…")
    }

    // MARK: - VoiceOver

    /// VoiceOver reads every line the row shows: the amount in the user's currency too, and no gap without a rate.
    func testTheSpokenRowReadsTheFiatLineItShows() {
        let item = shielded(1, contact: alice.contactIdentityId, at: 100)
        let withRate = ContactProfileShieldedRow(item: item, fiatText: "$0.31").spokenText
        XCTAssertTrue(withRate.contains(", $0.31, "), withRate)

        let withoutRate = ContactProfileShieldedRow(item: item, fiatText: "").spokenText
        XCTAssertFalse(withoutRate.contains(", , "), withoutRate)
        XCTAssertEqual(withoutRate.components(separatedBy: ", ").count,
                       withRate.components(separatedBy: ", ").count - 1)
    }

    // MARK: - A person who is not a contact (pay-any-username AC-15)

    /// The list is History's rows for that identity, in History's order, «Date unknown» last.
    func testAPersonsListIsThatIdentitysRowsInHistorysOrder() {
        store.replace(with: [
            shielded(1, contact: alex, at: nil, notePosition: 5), shielded(2, contact: alex, at: 300),
            shielded(3, contact: alice.contactIdentityId, at: 400), shielded(4, contact: alex, at: 500),
        ], identity: .noIdentity, generation: store.generation)

        let person = PersonPaymentsViewModel(identityId: alex, contactPayments: store)

        XCTAssertEqual(person.rows.map(\.id), [UInt8(4), 2, 1].map { shieldedId($0) })
    }

    func testAPersonsListFollowsHistorysPasses() {
        let person = PersonPaymentsViewModel(identityId: alex, contactPayments: store)
        XCTAssertTrue(person.rows.isEmpty)

        store.replace(with: [shielded(1, contact: alex, status: .pending, at: 100)],
                      identity: .noIdentity, generation: store.generation)
        XCTAssertEqual(person.rows.map(\.status), [.pending])
        store.replace(with: [shielded(1, contact: alex, status: .failed, at: 100)],
                      identity: .noIdentity, generation: store.generation)
        XCTAssertEqual(person.rows.map(\.status), [.failed])

        store.clear()
        XCTAssertTrue(person.rows.isEmpty)
    }

    /// An established contact's profile always has its card; a request's only when there is a payment to list.
    func testARequestProfileHasTheActivityCardOnlyWithAPayment() {
        let viewModel = makeViewModel()
        XCTAssertTrue(viewModel.showsActivity(relationship: .established))
        XCTAssertFalse(viewModel.showsActivity(relationship: .incoming))
        XCTAssertFalse(viewModel.showsActivity(relationship: .outgoing))

        store.replace(with: [shielded(1, contact: alice.contactIdentityId, at: 100)],
                      identity: .noIdentity, generation: store.generation)

        XCTAssertTrue(viewModel.showsActivity(relationship: .incoming))
        XCTAssertTrue(viewModel.showsActivity(relationship: .outgoing))
    }

    // MARK: - Answered requests

    /// While the stored rows still read incoming, the sender is listed by the answer given this session.
    func testAnAnsweredRequestIsListedByItsAnswerUntilTheRowsCatchUp() {
        let listed = { SwiftDashSDKContactsService.listedRelationship($0, answer: $1) }
        XCTAssertEqual(listed(.incoming, nil), .incoming)
        XCTAssertEqual(listed(.incoming, .accepted(Date())), .established)
        XCTAssertNil(listed(.incoming, .ignored))
        for answer in [nil, .accepted(Date()), .ignored] as [SwiftDashSDKContactsService.Answer?] {
            XCTAssertEqual(listed(.outgoing, answer), .outgoing)
            XCTAssertEqual(listed(.established, answer), .established)
        }
    }
}
#endif
