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

/// MO-1241 AC-3: on the recipient's side a received shielded payment's History row is dated when the wallet first saw
/// it (the SDK row's `createdAtMs`) and leads History when it is the newest, one row per payment; only a restored row
/// (`createdAtMs == 0`, chain data holds no time for it) goes under «Date unknown», which comes last.
final class ShieldedReceivedHistoryDateTests: XCTestCase {
    private func received(_ id: UInt8, kind: ShieldedActivityItem.Kind = .received, firstSeenMs: UInt64,
                          notePosition: UInt64? = nil) -> TransactionListDataItem {
        .shieldedActivity(ShieldedActivityItem(row: PersistentShieldedActivity(
            walletId: Data(repeating: 0x71, count: 32), accountIndex: 0, entryId: Data(repeating: id, count: 32),
            kindTag: kind.rawValue, direction: ShieldedActivityItem.Direction.incoming.rawValue,
            status: ShieldedActivityItem.Status.confirmed.rawValue, amount: 1_000_000_000, fee: 0, hasFee: false,
            blockHeight: 0, hasBlockHeight: false, createdAtMs: firstSeenMs, minNotePosition: notePosition ?? 0,
            hasMinNotePosition: notePosition != nil, identityId: Data(), counterparty: Data(), memo: Data(),
            noteCmxs: Data(repeating: id, count: 32), spentNullifiers: Data())))
    }

    private let firstSeenMs: UInt64 = 1_798_000_000_000
    /// History's header for the rows without a date, as the tests' English build shows it.
    private let dateUnknown = "Date unknown"

    private func day(_ ms: UInt64) -> String {
        DWDateFormatter.sharedInstance.dateOnly(from: Date(timeIntervalSince1970: Double(ms) / 1000))
    }

    func testALiveReceivedRowIsDatedWhenFirstSeenAndLeadsHistory() throws {
        let live = received(0x01, firstSeenMs: firstSeenMs)
        let older = received(0x02, kind: .shield, firstSeenMs: firstSeenMs - 86_400_000)
        let restored = received(0x03, firstSeenMs: 0, notePosition: 7)

        let groups = [older, restored, live].historyGroups()

        let first = try XCTUnwrap(groups.first)
        XCTAssertEqual(first.id, day(firstSeenMs))
        XCTAssertEqual(first.items.first?.id, live.id, "the newest received payment is History's first row")
        XCTAssertEqual(live.date, Date(timeIntervalSince1970: Double(firstSeenMs) / 1000))
        XCTAssertTrue(live.hasKnownDate)
        XCTAssertNotEqual(first.id, dateUnknown)
    }

    func testOnlyARestoredRowGoesUnderDateUnknownLast() throws {
        let live = received(0x01, firstSeenMs: firstSeenMs)
        let restoredEarlier = received(0x03, firstSeenMs: 0, notePosition: 7)
        let restoredLater = received(0x04, firstSeenMs: 0, notePosition: 9)

        let groups = [restoredEarlier, live, restoredLater].historyGroups()

        XCTAssertEqual(groups.map(\.id), [day(firstSeenMs), dateUnknown])
        let unknown = try XCTUnwrap(groups.last)
        XCTAssertEqual(unknown.items.map(\.id), [restoredLater.id, restoredEarlier.id],
                       "restored rows keep chain order, newest first")
        XCTAssertFalse(restoredEarlier.hasKnownDate)
        XCTAssertEqual(groups.first?.items.map(\.id), [live.id])
    }

    /// Two received entries stay two rows, newest first, each under its own first-seen time. That the SDK records one
    /// entry per received payment, dated when first seen, is rs-platform-wallet's
    /// `should_date_each_payment_received_after_the_first_scan_by_when_it_was_seen`.
    func testTwoReceivedEntriesStayTwoRowsNewestFirst() {
        let first = received(0x01, firstSeenMs: firstSeenMs)
        let second = received(0x02, firstSeenMs: firstSeenMs + 60_000)

        let groups = [first, second].historyGroups()

        XCTAssertEqual(groups.flatMap(\.items).map(\.id), [second.id, first.id])
    }
}
