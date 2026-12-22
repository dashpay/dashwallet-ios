//
//  Created by Andrei Ashikhmin
//  Copyright © 2022 Dash Core Group. All rights reserved.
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

import Foundation
import SwiftDashSDK

/// Source-neutral transaction view that transaction filters match on.
///
/// Built from a `PersistentTransaction` row plus a consensus decode of its raw
/// bytes (`TransactionDecoder`) — persistence materializes TXO rows only for
/// the wallet's own outputs, so seeing every output requires decoding the
/// stored bytes.
struct ObservedTransaction {
    struct Output {
        /// nil for non-standard scripts (OP_RETURN etc.).
        let address: String?
        /// duffs
        let amount: UInt64
    }

    /// 32-byte txid in wire/internal order (matches `PersistentTransaction.txid`
    /// and `Transaction.txHashData`).
    let txid: Data
    /// Explorer-style reversed-hex txid for logs.
    let txidHexDisplay: String
    let outputs: [Output]
    /// Row `firstSeen`, falling back to `blockTimestamp`; nil when both are 0.
    let timestamp: Date?
    /// Row `blockHeight` — 0 while the transaction is still unmined
    /// (mempool or InstantSend-locked only).
    let blockHeight: UInt32
    /// Row `blockTimestamp`, i.e. the timestamp of the block that mined this
    /// transaction; nil while it is unmined. Unlike `timestamp` this is
    /// consensus data, so a restore or rescan cannot re-stamp it with the
    /// device clock — the only stamp that can tell "just arrived" apart from
    /// "history replayed".
    let minedAt: Date?
    /// Own destination addresses in wire output order — DashSync's
    /// `externalAddresses(of:)` stand-in for "which of our addresses this tx
    /// paid" (own TXO rows projected onto the decoded output order).
    let ownOutputAddresses: [String]
    /// SwiftDashSDK transaction context: 0=mempool, 1=InstantSend,
    /// 2=in-block, 3=ChainLocked.
    let context: UInt32
    /// Display wrapper; supplies direction/dashAmount with the existing
    /// FFI → TransactionDirection mapping (including the outgoing → moved
    /// fee-only promotion).
    let wrapped: Transaction
    /// Captured with the store that supplied the row. Synthetic rows can omit it.
    var network: SwiftDashSDK.Network?

    var direction: TransactionDirection { wrapped.direction }
}

protocol TransactionFilter {
    func matches(_ tx: ObservedTransaction) -> Bool
}

/// Matches an external incoming Core transaction that pays the exact address
/// displayed by an attended Receive session. The SDK's direction classifier is
/// authoritative here: internal payouts such as asset unlocks are `.moved`, so
/// they cannot be mistaken for a new payment merely because they pay one of the
/// wallet's addresses.
struct ReceivedAtAddressTransactionFilter: TransactionFilter {
    let address: String

    func matches(_ tx: ObservedTransaction) -> Bool {
        Self.matches(
            direction: tx.direction,
            ownOutputAddresses: tx.ownOutputAddresses,
            address: address)
    }

    /// One attended session, including rescans after accounting arrives.
    /// Keep blocked identities in observation order. A busy wallet can push
    /// them out of the newest page before the SDK classifies the first one.
    struct Session {
        let filter: ReceivedAtAddressTransactionFilter
        private var order: [Data] = []
        private var emitted: Set<Data> = []
        private var walletId: Data?
        private var network: SwiftDashSDK.Network?

        init(filter: ReceivedAtAddressTransactionFilter) {
            self.filter = filter
        }

        mutating func matches(
            newestFirst rows: [ObservedTransaction],
            deferredRows: ([Data: Set<Data>]) -> TransactionObserver.DeferredLookup? = TransactionObserver.fetchDeferred
        ) -> [ObservedTransaction] {
            var candidates: [Data: ObservedTransaction] = [:]
            var matches: [ObservedTransaction] = []
            var known = Set(order)
            for tx in rows.reversed() {
                if let walletId, tx.wrapped.snapshotWalletId != walletId || tx.network != network { continue }
                // Only new receipts compete for the first slot. A newer
                // pending row cannot delay an earlier receipt's confirmations.
                if emitted.contains(tx.txid) {
                    if filter.matches(tx) { matches.append(tx) }
                    continue
                }
                if !known.contains(tx.txid) {
                    guard isCandidate(tx) else { continue }
                    walletId = tx.wrapped.snapshotWalletId
                    network = tx.network
                    known.insert(tx.txid)
                    order.append(tx.txid)
                }
                candidates[tx.txid] = tx
            }

            let missing = known.subtracting(candidates.keys)
            if !missing.isEmpty, let walletId {
                // A failed read or a different active wallet cannot establish
                // that the first payment disappeared. Retry on the next save.
                if let lookup = deferredRows([walletId: missing]),
                   lookup.walletId == walletId, lookup.network == network {
                    for id in missing {
                        if let tx = lookup.rows[id] { candidates[id] = tx }
                    }
                    order.removeAll { missing.contains($0) && candidates[$0] == nil && !lookup.undecodable.contains($0) }
                }
            }

            var blocked: [Data] = []
            for id in order {
                guard let tx = candidates[id] else {
                    blocked.append(id)
                    continue
                }
                guard isCandidate(tx) else { continue }
                if blocked.isEmpty && filter.matches(tx) {
                    emitted.insert(id)
                    matches.append(tx)
                } else {
                    blocked.append(id)
                }
            }
            order = blocked
            return matches
        }

        private func isCandidate(_ tx: ObservedTransaction) -> Bool {
            guard tx.ownOutputAddresses.contains(filter.address) else { return false }
            return filter.matches(tx) || (tx.wrapped.isAwaitingAccounting &&
                tx.outputs.contains { $0.address == filter.address && $0.amount > 0 })
        }
    }

    static func matches(
        direction: TransactionDirection,
        ownOutputAddresses: [String],
        address: String
    ) -> Bool {
        direction == .received && ownOutputAddresses.contains(address)
    }
}
