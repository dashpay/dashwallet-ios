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

#endif
