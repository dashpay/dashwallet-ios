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

#if DASHPAY
/// Whom a contact payment paid, written at the hand-over to the SDK, whatever its outcome, so History names it at once:
/// kept per wallet, network and identity, across a relaunch, and removed with the wallet.
final class ContactPaymentRecipientStoreTests: XCTestCase {
    private let address = Data(repeating: 0xD4, count: 43)
    private let alice = ContactPaymentRecipient(contactIdentityId: Data(repeating: 0xC1, count: 32), name: "Alice")
    private let wallet = Data(repeating: 0x71, count: 32)
    private let identity = Data(repeating: 0xA1, count: 32)

    private func isolatedDefaults() throws -> UserDefaults {
        let suite = "contact-payment-recipients-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return defaults
    }

    private func scope(wallet: Data? = nil, network: String = "1", identity: Data? = nil) -> IdentityShieldedScope {
        IdentityShieldedScope(walletId: wallet ?? self.wallet, network: network, identityId: identity ?? self.identity,
                              identityIndex: 0, managerInstance: ObjectIdentifier(NSObject()))
    }

    func testARecordIsReadBackInItsScopeAfterARelaunch() throws {
        let defaults = try isolatedDefaults()
        ContactPaymentRecipientStore(defaults: defaults).record(address: address, recipient: alice, scope: scope())
        let reopened = ContactPaymentRecipientStore(defaults: defaults)
        XCTAssertEqual(reopened.recipients(in: scope()), [address: alice])
    }

    func testAnotherWalletNetworkOrIdentityReadsNothing() throws {
        let store = ContactPaymentRecipientStore(defaults: try isolatedDefaults())
        store.record(address: address, recipient: alice, scope: scope())
        XCTAssertEqual(store.recipients(in: scope(wallet: Data(repeating: 0x72, count: 32))), [:])
        XCTAssertEqual(store.recipients(in: scope(network: "0")), [:])
        XCTAssertEqual(store.recipients(in: scope(identity: Data(repeating: 0xA2, count: 32))), [:])
    }

    func testRemovingAWalletClearsOnlyItsRecords() throws {
        let store = ContactPaymentRecipientStore(defaults: try isolatedDefaults())
        let other = Data(repeating: 0x72, count: 32)
        store.record(address: address, recipient: alice, scope: scope())
        store.record(address: address, recipient: alice, scope: scope(network: "0"))
        store.record(address: address, recipient: alice, scope: scope(wallet: other))
        store.clearForWallet(walletIdHex: wallet.map { String(format: "%02x", $0) }.joined())
        XCTAssertEqual(store.recipients(in: scope()), [:])
        XCTAssertEqual(store.recipients(in: scope(network: "0")), [:])
        XCTAssertEqual(store.recipients(in: scope(wallet: other)), [address: alice])
    }

    func testAWipeClearsEveryRecord() throws {
        let store = ContactPaymentRecipientStore(defaults: try isolatedDefaults())
        store.record(address: address, recipient: alice, scope: scope())
        store.record(address: address, recipient: alice, scope: scope(wallet: Data(repeating: 0x72, count: 32)))
        store.resetForWipe()
        XCTAssertEqual(store.recipients(in: scope()), [:])
        XCTAssertEqual(store.recipients(in: scope(wallet: Data(repeating: 0x72, count: 32))), [:])
    }

    func testANewPaymentToTheSameAddressNamesTheLatestContact() throws {
        let store = ContactPaymentRecipientStore(defaults: try isolatedDefaults())
        let bob = ContactPaymentRecipient(contactIdentityId: Data(repeating: 0xC2, count: 32), name: "Bob")
        store.record(address: address, recipient: alice, scope: scope())
        store.record(address: address, recipient: bob, scope: scope())
        XCTAssertEqual(store.recipients(in: scope()), [address: bob])
    }

    /// A record names History's rows: writing one makes History read again.
    func testARecordPostsThatHistoryShouldReadAgain() throws {
        let store = ContactPaymentRecipientStore(defaults: try isolatedDefaults())
        let posted = expectation(forNotification: .contactPaymentRecipientRecorded, object: nil)
        store.record(address: address, recipient: alice, scope: scope())
        wait(for: [posted], timeout: 1)
    }

    /// History's reload events: one for a contact payment's record and one for a credit send's: the
    /// subscription, not only its list.
    func testHistoryReadsAgainOnARecord() {
        let center = NotificationCenter()
        let reloads = expectation(description: "a reload per record")
        reloads.expectedFulfillmentCount = 2
        let watch = HomeViewModel.recordReloads(from: center).sink { reloads.fulfill() }
        center.post(name: .contactPaymentRecipientRecorded, object: nil)
        center.post(name: .creditSendActivityRecorded, object: nil)
        wait(for: [reloads], timeout: 1)
        watch.cancel()
    }

    /// History reads again when a record is written: through Home's own subscription, not only the event list. Each
    /// History pass asks the source for its filter gates once. A second Home on another record center is the
    /// control: Home's other triggers (saves, balance, sync state) reach both, so a pass that is not the record's
    /// shows on the control too and fails the test, whatever the timing.
    @MainActor
    func testHomeReadsHistoryAgainWhenARecordIsWritten() async {
        let center = NotificationCenter()
        let source = CountingTransactionSource()
        let controlSource = CountingTransactionSource()
        let home = HomeViewModel(transactionSource: source, recordCenter: center, walletCenter: NotificationCenter(),
                                 contactPayments: ShieldedContactPayments())
        let control = HomeViewModel(transactionSource: controlSource, recordCenter: NotificationCenter(),
                                    walletCenter: NotificationCenter(), contactPayments: ShieldedContactPayments())
        let settled = Date().addingTimeInterval(3)
        while source.passes == 0 || controlSource.passes == 0, Date() < settled {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertGreaterThan(source.passes, 0, "the first load")
        XCTAssertGreaterThan(controlSource.passes, 0, "the control's first load")
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        let before = source.passes
        let controlBefore = controlSource.passes

        center.post(name: .contactPaymentRecipientRecorded, object: nil)
        let deadline = Date().addingTimeInterval(5)
        while source.passes == before, Date() < deadline { try? await Task.sleep(nanoseconds: 10_000_000) }
        // Past the reload throttle, so a trigger that reached Home reaches the control's pass too.
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        XCTAssertGreaterThan(source.passes, before, "a record makes History read again")
        XCTAssertEqual(controlSource.passes, controlBefore, "no other trigger ran a pass in the same window")
        withExtendedLifetime((home, control)) {}
    }

    /// The full wipe and a wallet's removal clear the records (the wiper's calls).
    @MainActor
    func testTheWiperClearsTheRecords() throws {
        let shared = ContactPaymentRecipientStore.shared
        let wipedWallet = Data([0xab]) + Data(repeating: 0x31, count: 31)
        let removedWallet = Data([0xcd]) + Data(repeating: 0x32, count: 31)
        let wiped = scope(wallet: wipedWallet)
        let removed = scope(wallet: removedWallet)
        addTeardownBlock {
            shared.clearForWallet(walletIdHex: wipedWallet.map { String(format: "%02x", $0) }.joined())
            shared.clearForWallet(walletIdHex: removedWallet.map { String(format: "%02x", $0) }.joined())
        }
        shared.record(address: address, recipient: alice, scope: removed)
        try SwiftDashSDKWalletWiper.deleteWalletFromSDK(
            removedWallet, deleteWallet: { _ in }, scope: "testnet",
            drainStore: CoreShieldedDrainFileStore(
                directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)))
        XCTAssertTrue(shared.recipients(in: removed).isEmpty, "a wallet's removal")

        shared.record(address: address, recipient: alice, scope: wiped)
        SwiftDashSDKWalletWiper.resetUserDefaultsStoresForWipe()
        XCTAssertTrue(shared.recipients(in: wiped).isEmpty, "the full wipe")
    }
}

/// A live-looking source with no rows that counts History's passes (each asks for the filter gates once).
private final class CountingTransactionSource: TransactionSource {
    private let lock = NSLock()
    private var count = 0
    var passes: Int { lock.withLock { count } }
    var allTransactions: [Transaction] { [] }
    var isLiveWalletSource: Bool { true }

    func filterCategoryGates() -> (hasRewards: Bool, hasMasternodes: Bool)? {
        lock.withLock { count += 1 }
        return nil
    }
}

#endif
