//
//  Created by Dash Core Group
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

import XCTest
@testable import dashpay

final class ImportedWalletBackupStateTests: XCTestCase {
    private let phrase = "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about"

    func testMainnetAndTestnetImportsCoverBothNetworks() throws {
        let fromMainnet = try SwiftDashSDKWalletCreator.provisionedWalletIdHexes(mnemonic: phrase, network: .mainnet)
        let fromTestnet = try SwiftDashSDKWalletCreator.provisionedWalletIdHexes(mnemonic: phrase, network: .testnet)

        XCTAssertEqual(fromMainnet.count, 2)
        XCTAssertEqual(Set(fromMainnet).count, 2, "the two networks have distinct wallet ids")
        XCTAssertEqual(Set(fromMainnet), Set(fromTestnet))
    }

    func testDevnetImportCoversOnlyItself() throws {
        let ids = try SwiftDashSDKWalletCreator.provisionedWalletIdHexes(mnemonic: phrase, network: .devnet)
        let mainnetAndTestnet = try SwiftDashSDKWalletCreator.provisionedWalletIdHexes(mnemonic: phrase, network: .mainnet)

        XCTAssertEqual(ids.count, 1)
        XCTAssertTrue(Set(ids).isDisjoint(with: mainnetAndTestnet))
    }

    func testLocalNetworkImportCoversOnlyItself() throws {
        let ids = try SwiftDashSDKWalletCreator.provisionedWalletIdHexes(mnemonic: phrase, network: .regtest)
        let mainnetAndTestnet = try SwiftDashSDKWalletCreator.provisionedWalletIdHexes(mnemonic: phrase, network: .mainnet)

        XCTAssertEqual(ids.count, 1)
        XCTAssertTrue(Set(ids).isDisjoint(with: mainnetAndTestnet))
    }

    func testPerWalletFlagIsWrittenForAnyWalletId() {
        let hex = String(repeating: "ab", count: 32)
        let key = "DW_WALLET_NEEDS_BACKUP_" + hex
        let defaults = UserDefaults.standard
        defer { defaults.removeObject(forKey: key) }

        DWGlobalOptions.sharedInstance().setWalletNeedsBackup(false, forWalletIdHex: hex)
        XCTAssertEqual(defaults.object(forKey: key) as? Bool, false)

        DWGlobalOptions.sharedInstance().setWalletNeedsBackup(true, forWalletIdHex: hex)
        XCTAssertEqual(defaults.object(forKey: key) as? Bool, true)
    }

    func testEmptyWalletIdWritesNothing() {
        let before = UserDefaults.standard.dictionaryRepresentation().keys.filter { $0.hasPrefix("DW_WALLET_NEEDS_BACKUP_") }
        DWGlobalOptions.sharedInstance().setWalletNeedsBackup(false, forWalletIdHex: "")
        let after = UserDefaults.standard.dictionaryRepresentation().keys.filter { $0.hasPrefix("DW_WALLET_NEEDS_BACKUP_") }
        XCTAssertEqual(Set(before), Set(after))
    }

    func testAnImportBacksUpEveryProvisionedWallet() throws {
        let hexes = SwiftDashSDKWalletCreator.backedUpWalletIdHexes(isImported: true, mnemonic: phrase, network: .mainnet)
        let provisioned = try SwiftDashSDKWalletCreator.provisionedWalletIdHexes(mnemonic: phrase, network: .mainnet)

        XCTAssertFalse(hexes.isEmpty)
        XCTAssertEqual(hexes, provisioned)
    }

    func testANewWalletBacksUpNothing() {
        XCTAssertEqual(SwiftDashSDKWalletCreator.backedUpWalletIdHexes(isImported: false, mnemonic: phrase, network: .mainnet), [])
    }

    @MainActor
    func testClearingTheFlagsLeavesAnUnrelatedWalletAlone() throws {
        let hexes = SwiftDashSDKWalletCreator.backedUpWalletIdHexes(isImported: true, mnemonic: phrase, network: .mainnet)
        let keys = hexes.map { "DW_WALLET_NEEDS_BACKUP_" + $0 }
        let other = "DW_WALLET_NEEDS_BACKUP_" + String(repeating: "cd", count: 32)
        let defaults = UserDefaults.standard
        defer { (keys + [other]).forEach { defaults.removeObject(forKey: $0) } }
        (keys + [other]).forEach { defaults.set(true, forKey: $0) }

        SwiftDashSDKWalletCreator.clearBackupFlags(ofWalletsWithIdHex: hexes)

        XCTAssertEqual(keys.map { defaults.object(forKey: $0) as? Bool }, keys.map { _ in false })
        XCTAssertEqual(defaults.object(forKey: other) as? Bool, true)
    }
}
