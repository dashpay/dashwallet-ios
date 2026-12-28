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

/// What the wiper removes of the DashPay contacts: the Keychain items the
/// deletion without an SDK manager has to name itself, and the names kept for
/// contacts.
final class WiperRemovesContactDataTests: XCTestCase {
    private let suiteName = "WiperRemovesContactDataTests.\(UUID().uuidString)"
    private var walletIds: [Data] = []

    override func tearDown() {
        for walletId in walletIds {
            try? SwiftDashSDKWalletWiper.deleteSharedSecrets(of: walletId)
        }
        UserDefaults.standard.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    private func randomId() -> Data {
        Data((0..<32).map { _ in UInt8.random(in: 0...255) })
    }

    /// A wallet with the three items the Keychain holds once per wallet.
    private func makeStoredWallet() throws -> Data {
        let walletId = randomId()
        walletIds.append(walletId)
        let storage = WalletStorage()
        try storage.storeMnemonic("not a recovery phrase", for: walletId)
        try storage.setMetadata(WalletKeychainMetadata(name: "test"), for: walletId)
        guard case .stored = KeychainKeyExchangeWrappingKeyStorage().storeWrappingKey(randomId(), walletId: walletId) else {
            throw Unstored()
        }
        return walletId
    }

    private struct Unstored: Error {}

    private func hasWrappingKey(_ walletId: Data) -> Bool? {
        switch KeychainKeyExchangeWrappingKeyStorage().readWrappingKey(walletId: walletId) {
        case .found: return true
        case .notFound: return false
        default: return nil
        }
    }

    func testTheDeletionWithoutAManagerRemovesEveryKeychainItemOfTheWallet() throws {
        let removed = try makeStoredWallet()
        let kept = try makeStoredWallet()

        try SwiftDashSDKWalletWiper.deleteSharedSecrets(of: removed)

        let storage = WalletStorage()
        XCTAssertEqual(hasWrappingKey(removed), false)
        XCTAssertNil(try storage.metadata(for: removed))
        XCTAssertThrowsError(try storage.retrieveMnemonicUTF8Bytes(for: removed))

        XCTAssertEqual(hasWrappingKey(kept), true)
        XCTAssertNotNil(try storage.metadata(for: kept))
        XCTAssertNoThrow(try storage.retrieveMnemonicUTF8Bytes(for: kept))
    }

    func testTheDeletionWithoutAManagerCanBeRepeated() throws {
        let walletId = try makeStoredWallet()
        try SwiftDashSDKWalletWiper.deleteSharedSecrets(of: walletId)
        XCTAssertNoThrow(try SwiftDashSDKWalletWiper.deleteSharedSecrets(of: walletId))
    }

    func testRemovingAWalletRemovesTheNamesOfItsContactsOnEveryNetwork() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let owner = randomId()
        let contact = randomId()
        let removed = [0, 1].map {
            ContactNameHints.key(
                prefix: ContactNameHints.keyPrefix(networkRawValue: $0, ownerId: owner), contactId: contact)
        }
        // Another wallet's identity that has the removed one as its contact.
        let kept = ContactNameHints.key(
            prefix: ContactNameHints.keyPrefix(networkRawValue: 1, ownerId: contact), contactId: owner)
        for key in removed + [kept] { defaults.set("alice", forKey: key) }

        ContactNameHints.remove(ownerIds: [owner], from: defaults)

        for key in removed { XCTAssertNil(defaults.string(forKey: key), key) }
        XCTAssertEqual(defaults.string(forKey: kept), "alice")
    }

    func testTheFullWipeRemovesTheNamesOfAllContacts() {
        let key = ContactNameHints.key(
            prefix: ContactNameHints.keyPrefix(networkRawValue: 1, ownerId: randomId()), contactId: randomId())
        UserDefaults.standard.set("alice", forKey: key)
        defer { UserDefaults.standard.removeObject(forKey: key) }

        SwiftDashSDKWalletWiper.resetUserDefaultsStoresForWipe()

        XCTAssertNil(UserDefaults.standard.string(forKey: key))
    }
}
