//
//  VoteHistoryDAO.swift
//  DashWallet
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
@preconcurrency import SQLite

private let logger = AppLogger(category: "vote-history-dao")

// MARK: - CastVoteRecord

/// A vote this device cast with one of the wallet's masternodes.
///
/// Records what *we* did, not what Platform holds. Platform is the authority on
/// tallies, but it cannot cheaply answer "which of my nodes already voted
/// here": `getContestedResourceVotersForIdentity` is per contender, keyed by
/// voter identity, and cannot see abstain or lock voters at all. Voting one
/// node at a time needs that answer on every tap, so it is kept locally.
struct CastVoteRecord: Hashable {
    /// Raw wire byte order, matching `PlatformMasternode.proTxHash`.
    let proTxHash: Data
    let normalizedLabel: String
    let choice: VoteChoice
    let castAt: Date
    /// How many votes this node has spent on this contest, live vote included.
    /// The row is upserted, so it is not the number of rows — and Platform's
    /// `votes_allowed_per_masternode` ceiling counts casts, not live votes.
    var castCount: Int = 1
}

// MARK: - VoteHistoryDAO

protocol VoteHistoryDAO {
    /// Upsert — a node re-voting on the same contest replaces its own row,
    /// mirroring Platform, where a masternode has one live vote per poll.
    /// - Throws: the store's error, so a caller whose vote already landed can
    ///   still count it as a spent cast.
    func record(_ record: CastVoteRecord, network: String) async throws
    /// Votes this device cast on one contest, newest first. `nil` when the
    /// store could not be read — unknown, not "no votes".
    func votes(forContest normalizedLabel: String, network: String) async -> [CastVoteRecord]?
    /// Votes this device cast on any of `normalizedLabels`, newest first. One
    /// query for the whole list screen, which marks the user's own vote on
    /// every row. `nil` when the store could not be read — unknown, not empty.
    func votes(forContests normalizedLabels: Set<String>, network: String) async -> [CastVoteRecord]?
    func deleteAll()
}

// MARK: - VoteHistoryDAOImpl

actor VoteHistoryDAOImpl: VoteHistoryDAO {
    static let shared = VoteHistoryDAOImpl()

    /// A connection of its own for tests; the app's store otherwise.
    private let connection: Connection?

    private nonisolated var db: Connection { connection ?? DatabaseConnection.shared.db }

    init(connection: Connection? = nil) {
        self.connection = connection
    }

    func record(_ record: CastVoteRecord, network: String) async throws {
        let query = """
            INSERT INTO masternode_vote_history
                (proTxHash, normalizedLabel, network, choice, contenderIdentityId, castAt, castCount)
            VALUES (?, ?, ?, ?, ?, ?, 1)
            ON CONFLICT (proTxHash, normalizedLabel, network) DO UPDATE SET
                choice = excluded.choice,
                contenderIdentityId = excluded.contenderIdentityId,
                castAt = excluded.castAt,
                -- The row holds the LIVE vote, so a change overwrites it — but
                -- Platform counts casts, not live votes, and refuses the sixth.
                -- Counting rows could therefore never reach the ceiling.
                castCount = masternode_vote_history.castCount + 1
        """
        let bindings: [Binding?] = [
            Blob(bytes: [UInt8](record.proTxHash)),
            record.normalizedLabel,
            network,
            record.choice.storageKind,
            record.choice.storageContenderId,
            Int64(record.castAt.timeIntervalSince1970 * 1000),
        ]

        try db.run(query, bindings)
    }

    func votes(forContest normalizedLabel: String, network: String) async -> [CastVoteRecord]? {
        let query = """
            SELECT proTxHash, normalizedLabel, choice, contenderIdentityId, castAt, castCount
            FROM masternode_vote_history
            WHERE normalizedLabel = ? AND network = ?
            ORDER BY castAt DESC
        """
        do {
            return try Self.records(db.prepare(query, [normalizedLabel, network]))
        } catch {
            logger.error("VoteHistoryDAO: votes(forContest:) failed: \(error)")
            return nil
        }
    }

    func votes(forContests normalizedLabels: Set<String>, network: String) async -> [CastVoteRecord]? {
        guard !normalizedLabels.isEmpty else { return [] }
        // Bound by the open-contest list (the service caps it at 500), well
        // under SQLite's parameter limit.
        let placeholders = Array(repeating: "?", count: normalizedLabels.count).joined(separator: ", ")
        let query = """
            SELECT proTxHash, normalizedLabel, choice, contenderIdentityId, castAt, castCount
            FROM masternode_vote_history
            WHERE network = ? AND normalizedLabel IN (\(placeholders))
            ORDER BY castAt DESC
        """
        let bindings: [Binding?] = [network] + normalizedLabels.sorted().map { $0 as Binding? }
        do {
            return try Self.records(db.prepare(query, bindings))
        } catch {
            logger.error("VoteHistoryDAO: votes(forContests:) failed: \(error)")
            return nil
        }
    }

    /// Steps with `failableNext()`: the statement's own `Sequence` traps on a step error.
    private static func records(_ statement: Statement) throws -> [CastVoteRecord] {
        var records: [CastVoteRecord] = []
        while let row = try statement.failableNext() {
            if let record = record(from: row) { records.append(record) }
        }
        return records
    }

    /// One `SELECT proTxHash, normalizedLabel, choice, contenderIdentityId,
    /// castAt, castCount` row. `prepare` yields positional `[Binding?]` rows,
    /// which is what a hand-written SELECT needs; `Row` subscripting is for
    /// typed `Expression` columns.
    private static func record(from row: [Binding?]) -> CastVoteRecord? {
        guard let blob = row[0] as? Blob,
              let label = row[1] as? String,
              let kind = row[2] as? String,
              let castAt = row[4] as? Int64,
              let choice = VoteChoice(storageKind: kind, contenderId: row[3] as? String)
        else { return nil }
        return CastVoteRecord(
            proTxHash: Data(blob.bytes),
            normalizedLabel: label,
            choice: choice,
            castAt: Date(timeIntervalSince1970: Double(castAt) / 1000),
            castCount: Int(row[5] as? Int64 ?? 1))
    }

    nonisolated func deleteAll() {
        do {
            try db.run("DELETE FROM masternode_vote_history")
        } catch {
            logger.error("VoteHistoryDAO: deleteAll failed: \(error)")
        }
    }
}

// MARK: - VoteChoice storage

extension VoteChoice {
    /// Stored as a discriminator plus an optional id rather than a formatted
    /// string, so reading it back is a lookup instead of prefix-parsing.
    var storageKind: String {
        switch self {
        case .towards: return "towards"
        case .abstain: return "abstain"
        case .lock: return "lock"
        }
    }

    var storageContenderId: String? {
        if case .towards(let identityId) = self { return identityId }
        return nil
    }

    init?(storageKind: String, contenderId: String?) {
        switch storageKind {
        case "towards":
            guard let contenderId else { return nil }
            self = .towards(identityId: contenderId)
        case "abstain":
            self = .abstain
        case "lock":
            self = .lock
        default:
            return nil
        }
    }
}
