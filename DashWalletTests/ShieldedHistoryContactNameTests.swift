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
import SwiftData
import XCTest

#if DASHPAY
/// AC-18: a shielded Sent row names the contact whose published address it paid, worked out each time History is
/// read from the held contact list, and its details name the source balance.
@MainActor
final class ShieldedHistoryContactNameTests: XCTestCase {
    private let shielded: UInt32 = 0
    private let identity: UInt32 = 0x4000_0000
    private let otherIdentity: UInt32 = 0x4000_0001
    private let walletId = Data(repeating: 0x71, count: 32)
    private let aliceAddress = Data(repeating: 0x17, count: 43)
    private let ownAddress = Data(repeating: 0x5A, count: 43)
    private let date = Date(timeIntervalSince1970: 1_700_000_000)

    private func contact(
        _ idByte: UInt8, alias: String, address: Data?, relationship: ContactRelationship = .established
    ) -> ContactItem {
        var item = ContactItem.fixture(idByte: idByte, relationship: relationship, alias: alias, createdAt: date)
        item.shieldedAddress = address
        return item
    }

    /// History's names: the rule's attribution by address, read for its name.
    private func namesByAddress(_ contacts: [ContactItem]) -> [Data: String] {
        ShieldedHistoryContactNames.byAddress(contacts).mapValues(\.name)
    }

    private func namesByAddress(_ contacts: [ContactItem], paid: [Data: ContactPaymentRecipient]) -> [Data: String] {
        ShieldedHistoryContactNames.byAddress(contacts, paid: paid).mapValues(\.name)
    }

    private func id(_ byte: UInt8) -> Data { Data(repeating: byte, count: 32) }

    // MARK: - Whom each address paid, by identity (pay-contact-from-profile AC-09, AC-10)

    func testAnAddressOneContactPublishesIsAttributedToItsIdentity() {
        let attributions = ShieldedHistoryContactNames.byAddress([contact(1, alias: "Alice", address: aliceAddress)])
        XCTAssertEqual(attributions[aliceAddress]?.contactIdentityId, id(1))
    }

    /// The record knows whom the payment paid, whatever address that contact publishes now.
    func testARecordAttributesTheAddressToTheRecordedIdentity() {
        let attributions = ShieldedHistoryContactNames.byAddress(
            [contact(1, alias: "Alice", address: Data(repeating: 0x20, count: 43))], paid: [aliceAddress: alicePaid])
        XCTAssertEqual(attributions[aliceAddress], ShieldedContactAttribution(contactIdentityId: id(1), name: "Alice"))
    }

    func testARecordForBAtAnAddressAPublishesIsAttributedToB() {
        let bobPaid = ContactPaymentRecipient(contactIdentityId: id(2), name: "Bob")
        let attributions = ShieldedHistoryContactNames.byAddress(
            [contact(1, alias: "Alice", address: aliceAddress), contact(2, alias: "Bob", address: nil)],
            paid: [aliceAddress: bobPaid])
        XCTAssertEqual(attributions[aliceAddress], ShieldedContactAttribution(contactIdentityId: id(2), name: "Bob"))
    }

    func testAnAddressTwoContactsPublishWithoutARecordIsAttributedToNoOne() {
        let attributions = ShieldedHistoryContactNames.byAddress([
            contact(1, alias: "Alice", address: aliceAddress), contact(2, alias: "Bob", address: aliceAddress)
        ])
        XCTAssertNil(attributions[aliceAddress])
    }

    func testTwoContactsWithTheSameNameKeepTheirOwnIdentities() {
        let otherAddress = Data(repeating: 0x21, count: 43)
        let attributions = ShieldedHistoryContactNames.byAddress([
            contact(1, alias: "Alex", address: aliceAddress), contact(2, alias: "Alex", address: otherAddress)
        ])
        XCTAssertEqual(attributions[aliceAddress], ShieldedContactAttribution(contactIdentityId: id(1), name: "Alex"))
        XCTAssertEqual(attributions[otherAddress], ShieldedContactAttribution(contactIdentityId: id(2), name: "Alex"))
    }

    func testARecordOfAContactNoLongerListedKeepsTheRecordedIdentityAndName() {
        let attributions = ShieldedHistoryContactNames.byAddress([], paid: [aliceAddress: alicePaid])
        XCTAssertEqual(attributions[aliceAddress], ShieldedContactAttribution(contactIdentityId: id(1), name: "Alice"))
    }

    // MARK: - The name per address

    func testAnAddressOneEstablishedContactPublishesNamesThatContact() {
        let names = namesByAddress([contact(1, alias: "Alice", address: aliceAddress)])
        XCTAssertEqual(names, [aliceAddress: "Alice"])
    }

    // MARK: - What a contact-list change must reload

    /// History reads again on a contact-list change only when what its names read changed: an established contact's
    /// name or shielded address.
    func testTheNamesFactsChangeOnlyWithAnEstablishedContactsNameOrAddress() {
        let alice = contact(1, alias: "Alice", address: aliceAddress)
        let facts = ShieldedHistoryContactNames.facts([alice])
        XCTAssertEqual(ShieldedHistoryContactNames.facts([contact(1, alias: "Alice", address: aliceAddress)]), facts)
        XCTAssertEqual(
            ShieldedHistoryContactNames.facts([alice, contact(2, alias: "Bob", address: nil, relationship: .incoming)]),
            facts)
        XCTAssertNotEqual(ShieldedHistoryContactNames.facts([contact(1, alias: "Alicia", address: aliceAddress)]), facts)
        XCTAssertNotEqual(ShieldedHistoryContactNames.facts([contact(1, alias: "Alice", address: nil)]), facts)
        XCTAssertNotEqual(ShieldedHistoryContactNames.facts([]), facts)
    }

    // MARK: - The record written at the hand-over to the SDK

    private let alicePaid = ContactPaymentRecipient(contactIdentityId: Data(repeating: 1, count: 32), name: "Alice")

    /// The remembered profile still has no address (it was read before the contact published): the record names it.
    func testAnAddressARecordNamesIsNamedWhatTheProfileSays() {
        let names = namesByAddress(
            [contact(1, alias: "Alice", address: nil)], paid: [aliceAddress: alicePaid])
        XCTAssertEqual(names, [aliceAddress: "Alice"])
    }

    func testARecordNamesTheContactAsTheListNamesItNow() {
        let names = namesByAddress(
            [contact(1, alias: "Alice Cooper", address: nil)], paid: [aliceAddress: alicePaid])
        XCTAssertEqual(names, [aliceAddress: "Alice Cooper"])
    }

    func testARecordOfAContactNoLongerListedKeepsTheNameItWasPaidUnder() {
        let names = namesByAddress([], paid: [aliceAddress: alicePaid])
        XCTAssertEqual(names, [aliceAddress: "Alice"])
    }

    /// Whom the payment paid is known, so an address two contacts publish is still named for the one paid.
    func testARecordWinsOverAnAddressTwoContactsPublish() {
        let names = namesByAddress([
            contact(1, alias: "Alice", address: aliceAddress), contact(2, alias: "Bob", address: aliceAddress)
        ], paid: [aliceAddress: alicePaid])
        XCTAssertEqual(names, [aliceAddress: "Alice"])
    }

    func testAnAddressTwoContactsPublishNamesNoOne() {
        let names = namesByAddress([
            contact(1, alias: "Alice", address: aliceAddress), contact(2, alias: "Bob", address: aliceAddress)
        ])
        XCTAssertTrue(names.isEmpty)
    }

    func testOnlyEstablishedContactsWithAValidAddressAreNamed() {
        let names = namesByAddress([
            contact(1, alias: "Pending", address: aliceAddress, relationship: .outgoing),
            contact(2, alias: "Incoming", address: Data(repeating: 0x18, count: 43), relationship: .incoming),
            contact(3, alias: "No address", address: nil),
            contact(4, alias: "Short", address: Data(repeating: 0x19, count: 42))
        ])
        XCTAssertTrue(names.isEmpty)
    }

    // MARK: - The row

    private func insert(
        _ context: ModelContext, id: UInt8, account: UInt32, status: ShieldedActivityItem.Status,
        counterparty: Data, kind: ShieldedActivityItem.Kind = .sent, amount: UInt64 = 1_000_000_000,
        fee: UInt64 = 114_140_000
    ) {
        context.insert(PersistentShieldedActivity(
            walletId: walletId, accountIndex: account, entryId: Data(repeating: id, count: 32),
            kindTag: kind.rawValue, direction: kind == .received ? 0 : 1, status: status.rawValue,
            amount: amount, fee: fee, hasFee: true,
            blockHeight: 0, hasBlockHeight: false, createdAtMs: 1_800_000_000_000,
            identityId: Data(), counterparty: counterparty, memo: Data(),
            noteCmxs: Data(repeating: id, count: 32), spentNullifiers: Data()))
    }

    /// History's attribution for `names`: each name a contact of its own identity byte (the name's first letter).
    private func attributions(_ names: [Data: String]) -> [Data: ShieldedContactAttribution] {
        names.mapValues {
            ShieldedContactAttribution(contactIdentityId: Data(repeating: $0.utf8.first ?? 0, count: 32), name: $0)
        }
    }

    /// The row History names for a contact carries that contact's identity, so a profile can list it (AC-09); a row
    /// to the wallet's own address carries none (AC-10).
    func testANamedRowCarriesTheContactsIdentityAndAnOwnRowNone() throws {
        let items = try read(names: [aliceAddress: "Alice", ownAddress: "Alice"]) {
            self.insert($0, id: 1, account: self.shielded, status: .pending, counterparty: self.aliceAddress)
            self.insert($0, id: 2, account: self.shielded, status: .confirmed, counterparty: self.ownAddress)
            self.insert($0, id: 3, account: self.shielded, status: .confirmed, counterparty: self.aliceAddress,
                        kind: .received)
        }
        let named = try XCTUnwrap(items.first { $0.entryId == Data(repeating: 1, count: 32) })
        XCTAssertEqual(named.contactIdentityId, Data(repeating: UInt8(ascii: "A"), count: 32))
        for item in items where item.entryId != Data(repeating: 1, count: 32) {
            XCTAssertNil(item.contactIdentityId, "\(item.kind) \(item.status)")
        }
    }

    private func read(
        names: [Data: String], owns: @escaping (UInt32, Data) -> Bool? = { _, _ in nil },
        _ seed: (ModelContext) -> Void
    ) throws -> [ShieldedActivityItem] {
        let container = try ShieldedWithdrawalHistoryFixture.makeContainer()
        let context = ModelContext(container)
        seed(context)
        try context.save()
        return SwiftDashSDKWalletSource.fetchShieldedActivity(
            container: container, walletId: walletId, ownShieldedRaw43: ownAddress,
            activeIdentityAccount: identity, walletIdentityAccounts: [identity, otherIdentity],
            contactsByAddress: attributions(names), owns: owns)
    }

    /// A Sent row shows the fee Confirm showed: the debit rounded up less the amount rounded down
    /// (`IdentityShieldedPlanDuffs`), so a Max of 2_000_000_600 credits with a fee of 114_140_700 shows 114_142, and
    /// a fee below a duff still shows. An unshield, a pool top-up of an identity (kind 9, read as a spend) and an
    /// identity create store the same figures and show the same fee; a withdrawal's stored amount is gross of the
    /// Core fee, and other tags read as a spend store no amount that arrived, so their fee rounds up.
    func testASentRowShowsTheFeeConfirmShowed() throws {
        let items = try read(names: [aliceAddress: "Alice"]) {
            self.insert($0, id: 1, account: self.shielded, status: .confirmed, counterparty: self.aliceAddress,
                        amount: 2_000_000_600, fee: 114_140_700)
            self.insert($0, id: 2, account: self.identity, status: .confirmed, counterparty: self.aliceAddress,
                        amount: 1_000_000_000, fee: 500)
        }
        let max = try XCTUnwrap(items.first { $0.accountIndex == shielded })
        XCTAssertEqual(max.amountDuffs, 2_000_000)
        XCTAssertEqual(max.feeDuffs, 114_142)
        let tiny = try XCTUnwrap(items.first { $0.accountIndex == identity })
        XCTAssertEqual(tiny.feeDuffs, 1)

        func stored(_ kindTag: Int) -> ShieldedActivityItem {
            ShieldedActivityItem(row: PersistentShieldedActivity(
                walletId: walletId, accountIndex: shielded, entryId: Data(repeating: 3, count: 32),
                kindTag: kindTag, direction: 1,
                status: ShieldedActivityItem.Status.confirmed.rawValue, amount: 2_000_000_600, fee: 114_140_700,
                hasFee: true, blockHeight: 0, hasBlockHeight: false, createdAtMs: 1_800_000_000_000,
                identityId: Data(), counterparty: Data(), memo: Data(), noteCmxs: Data(), spentNullifiers: Data()))
        }
        XCTAssertEqual(stored(ShieldedActivityItem.Kind.unshield.rawValue).feeDuffs, 114_142)
        XCTAssertEqual(stored(ShieldedActivityItem.poolIdentityTopUpKindTag).feeDuffs, 114_142, "a pool top-up")
        XCTAssertEqual(stored(ShieldedActivityItem.Kind.identityCreate.rawValue).feeDuffs, 114_142)
        XCTAssertEqual(stored(ShieldedActivityItem.Kind.withdrawal.rawValue).feeDuffs, 114_141)
        // Other tags read as a spend store no amount that arrived (a private contact request stores its fee as both).
        for tag in [10, 11, 12, 13, 14] {
            XCTAssertEqual(stored(tag).feeDuffs, 114_141, "tag \(tag)")
        }
    }

    func testASentRowIsNamedInEveryState() throws {
        let items = try read(names: [aliceAddress: "Alice"]) {
            self.insert($0, id: 1, account: self.shielded, status: .pending, counterparty: self.aliceAddress)
            self.insert($0, id: 2, account: self.shielded, status: .confirmed, counterparty: self.aliceAddress)
            self.insert($0, id: 3, account: self.shielded, status: .failed, counterparty: self.aliceAddress)
        }
        XCTAssertEqual(items.count, 3)
        for item in items {
            XCTAssertEqual(item.title, "Sent to Alice", "\(item.status)")
            XCTAssertEqual(item.contactName, "Alice")
        }
    }

    func testARowToTheWalletsOwnAddressNamesNoContact() throws {
        let items = try read(names: [ownAddress: "Alice"]) {
            self.insert($0, id: 1, account: self.shielded, status: .confirmed, counterparty: self.ownAddress)
        }
        XCTAssertEqual(items.map(\.title), ["Sent"])
        XCTAssertNil(items.first?.contactName)
    }

    /// A contact that is another identity of this wallet: a payment from the active identity's Identity Shielded to
    /// it is never paired into an Internal Transfer, and until the other account's Received row is read (while
    /// pending, before that account is scanned) only the ownership check knows the address is the wallet's own.
    func testARowToAnotherIdentityOfTheWalletNamesNoContact() throws {
        let owns: (UInt32, Data) -> Bool? = { account, address in
            account == self.otherIdentity && address == self.aliceAddress
        }
        let items = try read(names: [aliceAddress: "Alice"], owns: owns) {
            self.insert($0, id: 1, account: self.identity, status: .pending, counterparty: self.aliceAddress)
            self.insert($0, id: 2, account: self.identity, status: .confirmed, counterparty: self.aliceAddress)
        }
        XCTAssertEqual(items.map(\.title), ["Sent", "Sent"])
        XCTAssertEqual(items.compactMap(\.contactName), [])
        XCTAssertEqual(items.compactMap(\.ownTransfer).count, 0, "identity to identity is not an Internal Transfer")
        for item in items {
            assertShowsAnOwnAddress(item)
        }
    }

    /// A Sent row to an address the read knows is the wallet's own shows it as own, the same way whichever check
    /// knew it: «Shielded» on the row, «Address» with Copy in the details, no «To» with Copy (SCR-09, SCR-10).
    private func assertShowsAnOwnAddress(_ item: ShieldedActivityItem, line: UInt = #line) {
        XCTAssertFalse(item.isExternalDestination, "\(item.status)", line: line)
        XCTAssertEqual(item.detailsText, "Shielded", "\(item.status)", line: line)
        XCTAssertNotNil(item.destinationAddress, "\(item.status)", line: line)
    }

    func testARowToAnotherIdentityWhoseReceivedRowIsReadNamesNoContact() throws {
        let items = try read(names: [aliceAddress: "Alice"]) {
            self.insert($0, id: 1, account: self.identity, status: .confirmed, counterparty: self.aliceAddress)
            self.insert(
                $0, id: 1, account: self.otherIdentity, status: .confirmed, counterparty: Data(), kind: .received)
        }
        let sent = items.filter { $0.kind == .sent }
        XCTAssertEqual(sent.map(\.title), ["Sent"])
        XCTAssertNil(sent.first?.contactName)
        try assertShowsAnOwnAddress(XCTUnwrap(sent.first))
    }

    /// Another address of the paying account itself (not the default one) is the wallet's own too.
    func testARowToAnotherAddressOfThePayingAccountNamesNoContact() throws {
        let owns: (UInt32, Data) -> Bool? = { account, address in
            account == self.shielded && address == self.aliceAddress
        }
        let items = try read(names: [aliceAddress: "Alice"], owns: owns) {
            self.insert($0, id: 1, account: self.shielded, status: .confirmed, counterparty: self.aliceAddress)
        }
        XCTAssertEqual(items.map(\.title), ["Sent"])
        XCTAssertNil(items.first?.contactName)
        try assertShowsAnOwnAddress(XCTUnwrap(items.first))
    }

    /// A contact's address every account of the wallet answers it does not own is named, from either source and in
    /// every state, and stays an external recipient.
    func testARowEveryAccountAnswersItDoesNotOwnIsNamed() throws {
        let notOwn: (UInt32, Data) -> Bool? = { _, _ in false }
        let items = try read(names: [aliceAddress: "Alice"], owns: notOwn) {
            self.insert($0, id: 1, account: self.shielded, status: .pending, counterparty: self.aliceAddress)
            self.insert($0, id: 2, account: self.shielded, status: .confirmed, counterparty: self.aliceAddress)
            self.insert($0, id: 3, account: self.shielded, status: .failed, counterparty: self.aliceAddress)
            self.insert($0, id: 4, account: self.identity, status: .pending, counterparty: self.aliceAddress)
            self.insert($0, id: 5, account: self.identity, status: .confirmed, counterparty: self.aliceAddress)
            self.insert($0, id: 6, account: self.identity, status: .failed, counterparty: self.aliceAddress)
        }
        XCTAssertEqual(items.count, 6)
        for item in items {
            XCTAssertEqual(item.title, "Sent to Alice", "\(item.accountIndex) \(item.status)")
            XCTAssertTrue(item.isExternalDestination, "\(item.accountIndex) \(item.status)")
        }
    }

    /// The named address is asked of every account of the wallet, in the read's one ownership call.
    func testANamedAddressIsAskedOfEveryAccountInTheReadsOneCall() throws {
        let container = try ShieldedWithdrawalHistoryFixture.makeContainer()
        let context = ModelContext(container)
        insert(context, id: 1, account: identity, status: .confirmed, counterparty: aliceAddress)
        try context.save()
        var calls: [[ShieldedOwnTransferPairing.OwnershipQuestion]] = []
        _ = SwiftDashSDKWalletSource.fetchShieldedActivity(
            container: container, walletId: walletId, ownShieldedRaw43: ownAddress,
            activeIdentityAccount: identity, walletIdentityAccounts: [identity, otherIdentity],
            contactsByAddress: attributions([aliceAddress: "Alice"]),
            answering: { questions in
                calls.append(questions)
                return [:]
            })
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(Set((calls.first ?? []).filter { $0.address == aliceAddress }.map(\.account)),
                       [shielded, identity, otherIdentity])
    }

    /// Ownership that could not be answered is not taken as own: the contact is named, as before the check.
    func testARowWhoseOwnershipIsUnansweredIsNamed() throws {
        let unanswered: (UInt32, Data) -> Bool? = { _, _ in nil }
        let items = try read(names: [aliceAddress: "Alice"], owns: unanswered) {
            self.insert($0, id: 1, account: self.identity, status: .confirmed, counterparty: self.aliceAddress)
        }
        XCTAssertEqual(items.map(\.title), ["Sent to Alice"])
    }

    func testARowToAnUnnamedAddressStaysPlain() throws {
        let items = try read(names: [:]) {
            self.insert($0, id: 1, account: self.shielded, status: .confirmed, counterparty: self.aliceAddress)
        }
        XCTAssertEqual(items.map(\.title), ["Sent"])
    }

    /// An address no contact publishes is asked only for the pairing (Shielded ↔ an identity account): one of another
    /// identity's, paid from Identity Shielded, is not asked of that identity and shows as an external recipient, as
    /// before this feature (SCR-09).
    func testAnOwnAddressNoContactPublishesIsNotAskedAndShowsAsExternal() throws {
        var asked: [ShieldedOwnTransferPairing.OwnershipQuestion] = []
        let container = try ShieldedWithdrawalHistoryFixture.makeContainer()
        let context = ModelContext(container)
        insert(context, id: 1, account: identity, status: .confirmed, counterparty: aliceAddress)
        try context.save()
        let items = SwiftDashSDKWalletSource.fetchShieldedActivity(
            container: container, walletId: walletId, ownShieldedRaw43: ownAddress,
            activeIdentityAccount: identity, walletIdentityAccounts: [identity, otherIdentity],
            contactsByAddress: [:],
            answering: { questions in
                asked += questions
                return Dictionary(uniqueKeysWithValues: questions.map { ($0, $0.account != self.shielded) })
            })
        XCTAssertEqual(asked.filter { $0.address == aliceAddress }.map(\.account), [shielded])
        XCTAssertEqual(items.map(\.title), ["Sent"])
        XCTAssertEqual(items.first?.isExternalDestination, true)
    }

    // MARK: - The source balance

    func testTheDetailsNameTheSourceBalanceOfEverySentRow() throws {
        let items = try read(names: [aliceAddress: "Alice"]) {
            self.insert($0, id: 1, account: self.shielded, status: .confirmed, counterparty: self.aliceAddress)
            self.insert($0, id: 2, account: self.identity, status: .confirmed, counterparty: self.aliceAddress)
            self.insert($0, id: 3, account: self.shielded, status: .confirmed, counterparty: Data())
        }
        let byAccount = Dictionary(grouping: items, by: \.accountIndex)
        XCTAssertEqual(byAccount[shielded]?.compactMap(\.sentSourceText), ["Shielded", "Shielded"])
        XCTAssertEqual(byAccount[identity]?.compactMap(\.sentSourceText), ["Identity Shielded"])
    }

    // MARK: - A named row's address (SCR-09, SCR-10)

    /// A row named for a contact shows only the name on the row: no pill (nor what VoiceOver reads from it) and no
    /// «Type» in the details. Its details still show the full address the payment went to, with Copy, because the
    /// name may come from an address a contact only publishes. The same address on a plain row keeps its pill.
    func testANamedRowShowsTheAddressOnlyInItsDetails() throws {
        let named = try XCTUnwrap(read(names: [aliceAddress: "Alice"]) {
            self.insert($0, id: 1, account: self.shielded, status: .confirmed, counterparty: self.aliceAddress)
        }.first)
        XCTAssertEqual(named.title, "Sent to Alice")
        XCTAssertNil(named.detailsText)
        let namedAddress = try XCTUnwrap(named.destinationAddress)
        XCTAssertTrue(named.isExternalDestination)
        XCTAssertEqual(named.internalMoveRoute?.source, "Shielded")
        XCTAssertEqual(named.internalMoveRoute?.destination, namedAddress)

        let plain = try XCTUnwrap(read(names: [:]) {
            self.insert($0, id: 1, account: self.shielded, status: .confirmed, counterparty: self.aliceAddress)
        }.first)
        let address = try XCTUnwrap(plain.destinationAddress)
        XCTAssertEqual(address, namedAddress)
        XCTAssertEqual(plain.detailsText, ShieldedActivityItem.shortAddress(address))
        XCTAssertEqual(plain.internalMoveRoute?.destination, address)
    }
}
#endif
