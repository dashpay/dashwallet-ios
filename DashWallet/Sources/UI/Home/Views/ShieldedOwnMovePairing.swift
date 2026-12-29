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

import Foundation
import SwiftDashSDK

/// Finds the user's own moves from an identity's shielded account to the
/// wallet's Shielded balance (account 0) among the stored activity rows of one
/// wallet. The SDK keeps a move as two rows, a Sent of the identity's account
/// and a Received of account 0; the history shows it once, as money that stayed
/// the user's.
///
/// The two belong together by their note commitments: the Received row's notes
/// are among the Sent row's, and the Received rows that match account for the
/// whole amount that was sent. A Sent row that also paid someone else therefore
/// stays a Sent row, and what it brought to account 0 stays listed.
enum ShieldedOwnMovePairing {
    struct Row: Equatable {
        let key: Key
        let kind: ShieldedActivityItem.Kind
        let isFailed: Bool
        let amountCredits: UInt64
        let noteCommitments: Set<Data>
        /// The recipient of a Sent row; empty where it is not known.
        let counterparty: Data
    }

    /// Rows of two accounts of a wallet can share an entry id.
    struct Key: Hashable {
        let entryId: Data
        let accountIndex: UInt32
    }

    struct Result: Equatable {
        /// The Sent rows that are moves.
        var moves: Set<Key> = []
        /// The Received rows a move already shows.
        var arrivals: Set<Key> = []
    }

    static let shieldedAccount: UInt32 = 0

    /// `ownAddress` is the raw default address of account 0, nil while it is
    /// not known: a move is told by it before its Received row is there.
    /// `rows` are one wallet's.
    static func pair(_ rows: [Row], ownAddress: Data?) -> Result {
        var result = Result()
        var sentByCommitment: [Data: Row] = [:]
        for row in rows where row.kind == .sent && row.key.accountIndex != shieldedAccount && !row.isFailed {
            if let ownAddress, row.counterparty == ownAddress { result.moves.insert(row.key) }
            for commitment in row.noteCommitments { sentByCommitment[commitment] = row }
        }

        var arrivalsBySent: [Key: (sent: Row, arrivals: [Row])] = [:]
        for row in rows where row.kind == .received && row.key.accountIndex == shieldedAccount {
            guard let commitment = row.noteCommitments.first, let sent = sentByCommitment[commitment],
                  row.noteCommitments.isSubset(of: sent.noteCommitments) else { continue }
            arrivalsBySent[sent.key, default: (sent, [])].arrivals.append(row)
        }
        for (key, pair) in arrivalsBySent {
            let arrived = pair.arrivals.reduce(UInt64(0)) { $0.addingReportingOverflow($1.amountCredits).partialValue }
            guard arrived == pair.sent.amountCredits else {
                // It paid someone else too, whatever its first recipient is.
                result.moves.remove(key)
                continue
            }
            result.moves.insert(key)
            result.arrivals.formUnion(pair.arrivals.map(\.key))
        }
        return result
    }
}

extension ShieldedOwnMovePairing.Row {
    init(_ row: PersistentShieldedActivity) {
        self.init(
            key: .init(entryId: row.entryId, accountIndex: row.accountIndex),
            kind: ShieldedActivityItem.Kind(rawValue: row.kindTag) ?? .unknown,
            isFailed: row.status == ShieldedActivityItem.Status.failed.rawValue,
            amountCredits: row.amount,
            noteCommitments: SwiftDashSDKWalletSource.noteCmxs(of: row),
            counterparty: row.counterparty)
    }
}
