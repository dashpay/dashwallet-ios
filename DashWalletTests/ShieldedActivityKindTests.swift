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

@testable import dashpay
import SwiftDashSDK
import XCTest

/// The Shielded activity kinds that pay the network's fee alone, and a kind
/// this app has no name for.
final class ShieldedActivityKindTests: XCTestCase {
    private let recipient = Data(repeating: 9, count: 32)
    private let feeCredits: UInt64 = 123_456_700

    private func row(kindTag: Int, direction: Int = 1, amount: UInt64? = nil, hasFee: Bool = true) -> PersistentShieldedActivity {
        PersistentShieldedActivity(
            walletId: Data(repeating: 1, count: 32), accountIndex: 0, entryId: Data(repeating: 2, count: 32),
            kindTag: kindTag, direction: direction, status: 1, amount: amount ?? feeCredits, fee: feeCredits,
            hasFee: hasFee, blockHeight: 0, hasBlockHeight: false, createdAtMs: 1_800_000_000_000,
            identityId: Data(), counterparty: recipient, memo: Data(), noteCmxs: Data(), spentNullifiers: Data())
    }

    func testAPrivateContactRequestIsItsFeeAndNamesWhoItWentTo() {
        let address = recipient.toBase58String()
        let item = ShieldedActivityItem(row: row(kindTag: 14), destinationAddress: address, isExternalDestination: true)

        XCTAssertEqual(item.kind, .privateContactRequest)
        XCTAssertEqual(item.signedDashAmount, -123_456)
        XCTAssertNil(item.feeDuffs, "The fee is the amount, not a second charge")
        XCTAssertFalse(item.isInternalMove)
        XCTAssertEqual(item.internalMoveRoute?.destination, address)
        XCTAssertNil(item.restoredNote)
    }

    func testAPrivateDocumentIsItsFee() {
        let item = ShieldedActivityItem(row: row(kindTag: 13))

        XCTAssertEqual(item.kind, .privateDocumentCreate)
        XCTAssertEqual(item.signedDashAmount, -123_456)
        XCTAssertNil(item.feeDuffs)
        XCTAssertNil(item.internalMoveRoute)
        XCTAssertNil(item.restoredNote)
    }

    /// The SDK counts a token row's amount in the token's own unit, so no
    /// amount of a kind the app does not know may show as Dash.
    func testAKindTheAppDoesNotKnowIsUnknownWithoutAnAmount() {
        for tag in [10, 11, 12, 15, 42] {
            let item = ShieldedActivityItem(row: row(kindTag: tag, amount: 5_000_000))
            XCTAssertEqual(item.kind, .unknown, "\(tag)")
            XCTAssertNil(item.amountDuffs, "\(tag)")
            XCTAssertNotEqual(item.title, ShieldedActivityItem(row: row(kindTag: 7)).title, "\(tag)")
            XCTAssertNotNil(item.restoredNote, "\(tag)")
        }
    }

    func testTheFeeOfEveryOtherKindIsStillListed() {
        XCTAssertEqual(ShieldedActivityItem(row: row(kindTag: 3)).feeDuffs, 123_457)
    }
}
