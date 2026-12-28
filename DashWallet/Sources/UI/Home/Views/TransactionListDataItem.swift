//  
//  Created by Andrei Ashikhmin
//  Copyright © 2025 Dash Core Group. All rights reserved.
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

struct TransactionGroup: Identifiable {
    let id: String
    let date: Date
    var items: [TransactionListDataItem]
    
    init(id: String, date: Date, items: [TransactionListDataItem]) {
        self.id = id
        self.date = date
        self.items = items
    }
}

enum TransactionListDataItem {
    case tx(Transaction, TxRowMetadata?)
    case shieldedActivity(ShieldedActivityItem)
    case platformActivity(PlatformAddressActivityItem)
    /// A Platform-address or identity credit send the app recorded (`CreditSendActivityStore`).
    case creditSend(CreditSendActivityItem)
    case coinjoin(CoinJoinMixingTxSet)
    case coinjoinWithdrawal(CoinJoinWithdrawalTxSet)
    /// A Buy swap order whose deposit is on record and whose Dash transaction is not in the
    /// wallet yet.
    case swapOrder(BuySwapOrderItem)
}

extension TransactionListDataItem: Identifiable {
    var id: String {
        switch self {
        case .coinjoin(let set):
            return set.id
        case .coinjoinWithdrawal(let set):
            return set.id
        case .tx(let tx, _):
            return tx.txHashHexString
        case .shieldedActivity(let item):
            return item.id
        case .platformActivity(let item):
            return item.id
        case .creditSend(let item):
            return item.id
        case .swapOrder(let item):
            return item.id
        }
    }

    var date: Date {
        switch self {
        case .coinjoin(let set):
            return set.groupDay
        case .coinjoinWithdrawal(let set):
            return set.groupDay
        case .tx(let tx, _):
            return tx.date
        case .shieldedActivity(let item):
            return item.date
        case .platformActivity(let item):
            return item.date
        case .creditSend(let item):
            return item.date
        case .swapOrder(let item):
            return item.date
        }
    }

    /// False only for restored shielded entries whose original date is
    /// not recoverable (SDK `createdAtMs == 0`); their `date` is the
    /// `.distantPast` sort sentinel and must not be rendered or used as
    /// a day-group key.
    var hasKnownDate: Bool {
        switch self {
        case .shieldedActivity(let item):
            return item.hasKnownDate
        default:
            return true
        }
    }

    /// On-chain sequence key for items whose `date` is the shared
    /// `.distantPast` sentinel: the restored shielded entries' smallest
    /// note commitment-tree position (exact append-only chain order).
    /// Nil everywhere else — dated items order by `date` alone.
    var chainOrderKey: UInt64? {
        switch self {
        case .shieldedActivity(let item):
            return item.minNotePosition
        default:
            return nil
        }
    }

    var historyOrderKey: HistoryOrderKey {
        HistoryOrderKey(date: date, chainOrderKey: chainOrderKey, id: id)
    }
}

extension Array where Element == TransactionListDataItem {
    /// History's order (`HistoryOrderKey`), used by the full rebuild and, through `insertInHistoryOrder` and
    /// `replaceInHistoryOrder`, by every in-place update of a day group.
    mutating func sortInHistoryOrder() {
        sort { HistoryOrderKey.precedes($0.historyOrderKey, $1.historyOrderKey) }
    }

    /// History's day groups, newest first, each in History's order. Restored shielded entries with no recoverable
    /// date (`hasKnownDate == false`, date == .distantPast) collect under one dedicated trailing group instead of a
    /// spurious epoch-day header; the distantPast sentinel makes both sorts place them last.
    func historyGroups() -> [TransactionGroup] {
        let unknownDateKey = String(
            localized: "Date unknown",
            comment: "History group header for restored shielded operations whose original date is not recoverable")
        var items = self
        items.sortInHistoryOrder()
        let groupedItems = Dictionary(
            grouping: items,
            by: {
                $0.hasKnownDate
                    ? DWDateFormatter.sharedInstance.dateOnly(from: $0.date)
                    : unknownDateKey
            }
        )

        return groupedItems.compactMap { key, items -> TransactionGroup? in
            guard let first = items.first else { return nil }
            return TransactionGroup(id: key, date: first.date, items: items)
        }.sorted { $0.date > $1.date }
    }

    /// History's in-place update of a day group: `item` takes its place in History's order.
    mutating func insertInHistoryOrder(_ item: TransactionListDataItem) {
        append(item)
        sortInHistoryOrder()
    }

    /// History's in-place update of the row at `index` in its day group: the changed `item` takes its place in
    /// History's order.
    mutating func replaceInHistoryOrder(at index: Int, with item: TransactionListDataItem) {
        self[index] = item
        sortInHistoryOrder()
    }
}

/// One row's place in History's order, also used by a contact's profile for the same rows: newest date first, so the
/// «Date unknown» band's `.distantPast` goes last; equal dates by on-chain position, newest (highest) first, then by
/// id, so rows of one timestamp keep one order across rebuilds.
struct HistoryOrderKey {
    let date: Date
    let chainOrderKey: UInt64?
    let id: String

    static func precedes(_ lhs: HistoryOrderKey, _ rhs: HistoryOrderKey) -> Bool {
        guard lhs.date == rhs.date else { return lhs.date > rhs.date }
        let lhsKey = lhs.chainOrderKey ?? 0
        let rhsKey = rhs.chainOrderKey ?? 0
        guard lhsKey == rhsKey else { return lhsKey > rhsKey }
        return lhs.id > rhs.id
    }
}
