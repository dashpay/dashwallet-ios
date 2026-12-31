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
import XCTest

/// The username payment record (ADR-0130): appended per wallet and network, and matched to a History row
/// by address and nullifiers.
final class UsernamePaymentRecordStoreTests: XCTestCase {
    private let suite = "UsernamePaymentRecordStoreTests.\(UUID().uuidString)"
    private lazy var defaults = UserDefaults(suiteName: suite) ?? UserDefaults()

    private let wallet = Data(repeating: 0x0a, count: 32)
    private let identity = Data(repeating: 0x0b, count: 32)
    private let address = Data(repeating: 0xaa, count: 43)
    private let first = Data(repeating: 1, count: 32)
    private let second = Data(repeating: 2, count: 32)
    private let third = Data(repeating: 3, count: 32)

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    private func scope(identity: Data?, hasUsername: Bool = false, network: String = "1",
                       wallet: Data? = nil) -> PayerScope {
        PayerScope(walletId: wallet ?? self.wallet, network: network,
                   managerInstance: ObjectIdentifier(self), identityId: identity, hasUsername: hasUsername)
    }

    private func record(_ nullifiers: [Data], recipient: UInt8 = 7, at handedOver: UInt64 = 100,
                        address: Data? = nil) -> UsernamePaymentRecord {
        UsernamePaymentRecord(
            recipientAddress: address ?? self.address, nullifiers: nullifiers,
            recipientIdentityId: Data(repeating: recipient, count: 32), name: "Test User",
            handedOverAtMs: handedOver)
    }

    private func row(_ nullifiers: [Data], createdAtMs: UInt64 = 200, rebuilt: Bool = false,
                     address: Data? = nil, isOwn: Bool = false) -> UsernamePaymentRow {
        UsernamePaymentRow(address: address ?? self.address, isOwnAddress: isOwn, nullifiers: Set(nullifiers),
                           createdAtMs: createdAtMs, isRebuiltBySync: rebuilt)
    }

    // MARK: - Store

    func testEveryIdentitysRecordsAreReadTogether() {
        let store = UsernamePaymentRecordStore(defaults: defaults)
        store.append(record([first]), scope: scope(identity: nil))
        store.append(record([second]), scope: scope(identity: identity, hasUsername: true))
        store.append(record([third]), scope: scope(identity: Data(repeating: 0x0c, count: 32)))
        store.append(record([third]), scope: scope(identity: nil, network: "0"))

        XCTAssertEqual(store.records(walletId: wallet, network: "1"),
                       [record([first]), record([second]), record([third])])
    }

    func testAnAppendKeepsEveryEarlierRecord() {
        let store = UsernamePaymentRecordStore(defaults: defaults)
        store.append(record([first], recipient: 7), scope: scope(identity: nil))
        store.append(record([first], recipient: 8, at: 101), scope: scope(identity: nil))

        XCTAssertEqual(store.records(walletId: wallet, network: "1"),
                       [record([first], recipient: 7), record([first], recipient: 8, at: 101)])
    }

    /// AC-12: after a switch of identity, the later payment of the same notes names its own row.
    func testAnotherIdentitysEarlierRecordDoesNotNameALaterPayment() {
        let store = UsernamePaymentRecordStore(defaults: defaults)
        store.append(record([first], recipient: 7, at: 100), scope: scope(identity: identity))
        store.append(record([first], recipient: 8, at: 150), scope: scope(identity: Data(repeating: 0x0c, count: 32)))

        let records = store.records(walletId: wallet, network: "1") ?? []
        XCTAssertEqual(row([first]).namingRecord(in: records), record([first], recipient: 8, at: 150))
    }

    /// AC-12: with a list that does not decode, History names no one, a contact publishing the address included.
    @MainActor
    func testAnUndecodableListLeavesEveryRowUnnamed() {
        let store = UsernamePaymentRecordStore(defaults: defaults)
        storeGarbage()

        XCTAssertNil(store.records(walletId: wallet, network: "1"))
        XCTAssertNil(historyNaming(store).attribution(for: row([first])))
    }

    /// AC-12: the next payment sets the unreadable list aside; the rows it may have recorded still take no contact's
    /// name, while the new record names its own row.
    @MainActor
    func testAfterAnUnreadableListIsSetAsideNoContactIsGuessed() {
        let store = UsernamePaymentRecordStore(defaults: defaults)
        storeGarbage()
        store.append(record([second], recipient: 8), scope: scope(identity: nil))

        XCTAssertNil(historyNaming(store).attribution(for: row([first])))
        XCTAssertEqual(historyNaming(store).attribution(for: row([second]))?.contactIdentityId,
                       Data(repeating: 8, count: 32))
    }

    /// AC-11: History names from the wallet's records, and from the contact publishing the address where none does.
    @MainActor
    func testHistoryNamesFromTheRecordsOfTheWalletAndNetworkItReads() {
        let store = UsernamePaymentRecordStore(defaults: defaults)
        store.append(record([first], recipient: 8), scope: scope(identity: identity))

        let naming = historyNaming(store)
        XCTAssertEqual(naming.attribution(for: row([first]))?.contactIdentityId, Data(repeating: 8, count: 32))
        XCTAssertEqual(naming.attribution(for: row([second]))?.contactIdentityId, contactId)
        XCTAssertEqual(historyNaming(store, network: "0").attribution(for: row([first]))?.contactIdentityId, contactId)
    }

    /// AC-12: without a running network the records cannot be read, so no one is named.
    @MainActor
    func testWithoutARunningNetworkNoOneIsNamed() {
        let store = UsernamePaymentRecordStore(defaults: defaults)
        XCTAssertNil(historyNaming(store, network: nil).attribution(for: row([first])))
    }

    private var contactId: Data { Data(repeating: 0x05, count: 32) }

    /// History's names for `wallet` with one contact publishing `address`.
    @MainActor
    private func historyNaming(_ store: UsernamePaymentRecordStore, network: String? = "1") -> ShieldedHistoryNaming {
        var contact = ContactItem.fixture(idByte: 0x05, relationship: .established, alias: "Alice",
                                          createdAt: Date(timeIntervalSince1970: 1_700_000_000))
        contact.shieldedAddress = address
        return SwiftDashSDKWalletSource.historyNaming(
            walletId: wallet, contacts: [contact], network: network, store: store)
    }

    private func storeGarbage() {
        defaults.set(Data("not a list".utf8),
                     forKey: "usernamePaymentRecords.v1_\(String(repeating: "0a", count: 32))_1")
    }

    func testAnAppendPostsANotification() {
        let store = UsernamePaymentRecordStore(defaults: defaults)
        expectation(forNotification: .usernamePaymentRecorded, object: nil)
        store.append(record([first]), scope: scope(identity: nil))
        waitForExpectations(timeout: 1)
    }

    func testRemovingAWalletDeletesOnlyItsRecords() {
        let store = UsernamePaymentRecordStore(defaults: defaults)
        let other = Data(repeating: 0x0d, count: 32)
        store.append(record([first]), scope: scope(identity: nil))
        store.append(record([second]), scope: scope(identity: identity, network: "0"))
        store.append(record([third]), scope: scope(identity: nil, wallet: other))

        store.clearForWallet(walletIdHex: String(repeating: "0a", count: 32))

        XCTAssertEqual(store.records(walletId: wallet, network: "1"), [])
        XCTAssertEqual(store.records(walletId: wallet, network: "0"), [])
        XCTAssertEqual(store.records(walletId: other, network: "1"), [record([third])])
    }

    func testAFullWipeDeletesEveryRecord() {
        let store = UsernamePaymentRecordStore(defaults: defaults)
        store.append(record([first]), scope: scope(identity: nil))
        store.append(record([second]), scope: scope(identity: identity, wallet: Data(repeating: 0x0d, count: 32)))

        store.resetForWipe()

        XCTAssertTrue(defaults.dictionaryRepresentation().keys.allSatisfy {
            !$0.hasPrefix("usernamePaymentRecords.v1_")
        })
    }

    /// The records earlier test builds wrote are removed with the wallet, as the new ones are.
    func testTheWipesRemoveTheReplacedContactRecords() {
        let store = UsernamePaymentRecordStore(defaults: defaults)
        let mine = "contactPaymentRecipients.v1_" + String(repeating: "0a", count: 32) + "_1_"
        let other = "contactPaymentRecipients.v1_" + String(repeating: "0d", count: 32) + "_1_"
        defaults.set(Data([1]), forKey: mine)
        defaults.set(Data([1]), forKey: other)

        store.clearForWallet(walletIdHex: String(repeating: "0a", count: 32))
        XCTAssertNil(defaults.object(forKey: mine))
        XCTAssertNotNil(defaults.object(forKey: other))

        store.resetForWipe()
        XCTAssertNil(defaults.object(forKey: other))
    }

    /// History reads again when a record is written, so the row is named at once.
    func testAWrittenRecordMakesHistoryReadAgain() {
        let center = NotificationCenter()
        let reload = expectation(description: "History reads again")
        let cancellable = HomeViewModel.recordReloads(from: center).sink { reload.fulfill() }
        defer { cancellable.cancel() }

        center.post(name: .usernamePaymentRecorded, object: nil)

        wait(for: [reload], timeout: 1)
    }

    /// The wiper's full wipe clears the shared store; the standard domain is the one it writes to.
    @MainActor
    func testTheWalletWipersResetClearsTheSharedStore() {
        let wallet = Data(repeating: 0xf1, count: 32)
        let scope = scope(identity: nil, wallet: wallet)
        UsernamePaymentRecordStore.shared.append(record([first]), scope: scope)

        SwiftDashSDKWalletWiper.resetUserDefaultsStoresForWipe()

        XCTAssertEqual(UsernamePaymentRecordStore.shared.records(walletId: wallet, network: "1"), [])
    }

    // MARK: - Matching a row

    func testAnOwnAddressIsNamedByNoRecord() {
        XCTAssertNil(row([first], isOwn: true).namingRecord(in: [record([first])]))
    }

    func testALiveRowNeedsTheSameAddressAndTheSameNullifierSet() {
        let records = [record([second, first])]
        XCTAssertEqual(row([first, second]).namingRecord(in: records), records[0])
        XCTAssertNil(row([first]).namingRecord(in: records))
        XCTAssertNil(row([first, second, third]).namingRecord(in: records))
        XCTAssertNil(row([]).namingRecord(in: records))
        XCTAssertNil(row([first, second], address: Data(repeating: 0xbb, count: 43)).namingRecord(in: records))
    }

    func testOfARetrysRecordsTheLatestMadeBeforeTheRowNamesIt() {
        let records = [record([first], recipient: 7, at: 100), record([first], recipient: 8, at: 150),
                       record([first], recipient: 9, at: 250)]
        XCTAssertEqual(row([first], createdAtMs: 200).namingRecord(in: records), records[1])
        XCTAssertEqual(row([first], createdAtMs: 150).namingRecord(in: records), records[1])
        XCTAssertNil(row([first], createdAtMs: 99).namingRecord(in: records))
    }

    /// AC-12: a later payment never renames an earlier row.
    func testALaterRecordDoesNotChangeWhichRecordNamesAnEarlierRow() {
        let earlier = [record([first], recipient: 7, at: 100)]
        let later = earlier + [record([second], recipient: 8, at: 300), record([first], recipient: 9, at: 400)]
        XCTAssertEqual(row([first]).namingRecord(in: later), row([first]).namingRecord(in: earlier))
    }

    /// AC-11, AC-12: a rebuilt row may hold only some of the spent notes, so no record names it, whatever it shares.
    func testARowRebuiltBySyncIsNamedByNoRecord() {
        let records = [record([first, second])]
        XCTAssertNil(row([first], rebuilt: true).namingRecord(in: records))
        XCTAssertNil(row([first, second], rebuilt: true).namingRecord(in: records))
        XCTAssertNil(row([first, second], createdAtMs: 0, rebuilt: true).namingRecord(in: records))
    }

    /// AC-11: a list that does not decode is kept, not overwritten by the next payment.
    func testAnUndecodableListIsSetAsideAndRecordingGoesOn() {
        let store = UsernamePaymentRecordStore(defaults: defaults)
        let key = "usernamePaymentRecords.v1_\(String(repeating: "0a", count: 32))_1"
        let unreadable = Data("not a list".utf8)
        defaults.set(unreadable, forKey: key)

        store.append(record([first]), scope: scope(identity: nil))

        XCTAssertEqual(store.records(walletId: wallet, network: "1"), [record([first])])
        let aside = defaults.dictionaryRepresentation().keys.filter { $0.hasPrefix("\(key).unreadable.") }
        XCTAssertEqual(aside.compactMap { defaults.data(forKey: $0) }, [unreadable])
        store.clearForWallet(walletIdHex: String(repeating: "0a", count: 32))
        XCTAssertTrue(aside.allSatisfy { defaults.object(forKey: $0) == nil }, "a wipe takes it too")
    }
}
