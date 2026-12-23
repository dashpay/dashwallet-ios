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

import Foundation
import SQLite
import SQLiteMigrationManager

private let logger = AppLogger(category: "notified-event-store")

// MARK: - NotifiedEventStoring

/// Persisted dedup and badge truth for posted notifications.
protocol NotifiedEventStoring: AnyObject {
    /// Records the event as notified. `false` means it was already recorded
    /// and the caller must not notify again.
    func markIfNew(id: String, topic: NotificationTopic) async -> Bool
    /// Atomically checks the wallet's foreground marker and claims the event.
    /// A suppressed event is recorded as seen. A database failure must be retried.
    func markIfNew(id: String, topic: NotificationTopic, suppressedBy marker: String) async throws -> Bool
    /// Atomically inserts a seen marker. Only the first writer may proceed.
    func markSeenIfNew(id: String, topic: NotificationTopic) async throws -> Bool
    /// Records the event as notified AND already seen, without a post — for
    /// an event whose content the user was watching in the app when it
    /// occurred, so a later scan cannot notify it and the badge never counts
    /// it. An id that is already recorded is left untouched.
    /// Returns true only after a successful write or an existing record.
    @discardableResult
    func consume(id: String, topic: NotificationTopic) async -> Bool
    /// Reads an existing dedup marker without claiming the id or changing the badge.
    func contains(id: String) async throws -> Bool
    /// Deletes the record for `id`, so a later `markIfNew` succeeds again —
    /// the dispatcher's rollback when handing the request to the
    /// notification center failed after the mark. An absent id is a no-op.
    func unmark(id: String) async
    /// Events recorded but not yet seen in the app, across all topics —
    /// the number the app badge shows.
    func unseenCount() async -> Int
    /// Marks every event of `topic` seen; opportunistically prunes rows
    /// older than `NotifiedEventStore.retentionInterval`.
    func markAllSeen(topic: NotificationTopic) async
    /// Marks every unseen event seen, across all topics — the store-side
    /// half of zeroing the app badge, so the next posted badge does not
    /// resurrect events the cleared badge already represented. Prunes like
    /// `markAllSeen(topic:)`.
    func markAllSeen() async
}

// MARK: - Schema

enum NotifiedEventSchema {
    static let table = Table("notified_events")

    static let colId = SQLite.Expression<String>("id")
    static let colTopic = SQLite.Expression<String>("topic")
    static let colCreatedAt = SQLite.Expression<Int64>("created_at")
    static let colSeenAt = SQLite.Expression<Int64?>("seen_at")
}

// MARK: - Migration

struct AddNotifiedEventsTable: Migration {
    var version: Int64 = 20260827100000

    func migrateDatabase(_ db: Connection) throws {
        typealias S = NotifiedEventSchema
        try db.run(S.table.create(ifNotExists: true) { t in
            t.column(S.colId, primaryKey: true)
            t.column(S.colTopic)
            t.column(S.colCreatedAt)
            t.column(S.colSeenAt)
        })
    }
}

/// Marks seen the unseen events of topics the app no longer posts, so the
/// badge never counts an event that has nowhere to open. The rows stay, so
/// their ids keep deduplicating until the store prunes them.
struct MarkRetiredNotificationTopicsSeen: Migration {
    var version: Int64 = 20261030120000

    func migrateDatabase(_ db: Connection) throws {
        typealias S = NotifiedEventSchema
        try db.run(S.table
            .filter(NotificationTopic.retiredRawValues.contains(S.colTopic) && S.colSeenAt == nil)
            .update(S.colSeenAt <- Int64(Date().timeIntervalSince1970)))
    }
}

// MARK: - NotifiedEventStore

/// SQLite-backed store over the app's shared `store.db` (or any injected
/// connection). An `actor`, so every database access is serialized on its
/// executor — the same pattern as `SwapOrdersDAOImpl`, and the table is tiny,
/// so synchronous SQLite on the actor's executor is cheap and race-free.
actor NotifiedEventStore: NotifiedEventStoring {
    /// Rows older than this are deleted: dedup for month-old events is no
    /// longer meaningful, and the table must not grow unbounded.
    static let retentionInterval: TimeInterval = 30 * 24 * 60 * 60

    private let connection: Connection
    private let now: () -> Date
    /// A fail-open post can have no row or a stale, already seen row.
    /// Its in-memory state takes precedence until the write succeeds.
    /// Keep its identity through subsequent outages until unmark or expiry.
    private struct FallbackAdmission {
        let topic: NotificationTopic
        let createdAt: Int64
        var seenAt: Int64?
        var needsWrite = true
    }
    private var fallbackAdmissions: [String: FallbackAdmission] = [:]
    /// Keep a failed foreground observation until it can be persisted.
    /// Unlike a fallback post, it must never overwrite an existing badge.
    private var pendingConsumptions: [String: (topic: NotificationTopic, stamp: Int64)] = [:]
    /// The notification center rejected these submissions, but deleting
    /// the provisional claims failed. They cannot count as delivered.
    private var failedRollbacks: Set<String> = []

    init(connection: Connection, now: @escaping () -> Date = Date.init) {
        self.connection = connection
        self.now = now
    }

    /// The production store, over the app's shared database. The
    /// `notified_events` table is created by the `AddNotifiedEventsTable`
    /// migration `DatabaseConnection.migrateIfNeeded()` runs at launch.
    static func onSharedDatabase() -> NotifiedEventStore {
        NotifiedEventStore(connection: DatabaseConnection.shared.db)
    }

    /// A store over a private in-memory database with the schema migrated —
    /// full isolation for tests.
    static func inMemory(now: @escaping () -> Date = Date.init) throws -> NotifiedEventStore {
        let db = try Connection(.inMemory)
        try AddNotifiedEventsTable().migrateDatabase(db)
        return NotifiedEventStore(connection: db, now: now)
    }

    // MARK: NotifiedEventStoring

    func markIfNew(id: String, topic: NotificationTopic) async -> Bool {
        do {
            return try claim(id: id, topic: topic, marker: nil)
        } catch {
            logger.error("NotifiedEventStore: markIfNew(\(id, privacy: .public)) failed: \(error)")
            guard fallbackAdmissions[id] == nil, pendingConsumptions[id] == nil else { return false }
            fallbackAdmissions[id] = FallbackAdmission(topic: topic, createdAt: epochSeconds(now()))
            failedRollbacks.remove(id)
            return true
        }
    }

    func markIfNew(id: String, topic: NotificationTopic, suppressedBy marker: String) async throws -> Bool {
        // Never use the unguarded fallback if suppression could not be checked.
        try claim(id: id, topic: topic, marker: marker)
    }

    func markSeenIfNew(id: String, topic: NotificationTopic) async throws -> Bool {
        try claim(id: id, topic: topic, marker: nil, initiallySeen: true)
    }

    /// Reconcile an earlier fail-open post without changing its badge.
    private func recoverAdmission(id: String) throws -> Bool {
        typealias S = NotifiedEventSchema
        guard let admission = fallbackAdmissions[id] else { return false }
        if admission.needsWrite {
            try connection.run(S.table.insert(or: .replace,
                S.colId <- id,
                S.colTopic <- admission.topic.rawValue,
                S.colCreatedAt <- admission.createdAt,
                S.colSeenAt <- admission.seenAt))
            fallbackAdmissions[id]?.needsWrite = false
        }
        return true
    }

    private func claim(id: String, topic: NotificationTopic, marker: String?,
                       initiallySeen: Bool = false) throws -> Bool {
        typealias S = NotifiedEventSchema
        if try recoverAdmission(id: id) { return false }
        // A foreground write may have failed during the permission check.
        // Retry before deciding whether either id is absent.
        if let marker { try flushConsumption(id: marker) }
        if pendingConsumptions[id] != nil {
            try flushConsumption(id: id)
            return false
        }
        // Existence check, then a plain insert, inside one transaction.
        // NOT `insert(or: .ignore)` + `connection.changes`: `changes` is
        // `sqlite3_changes` on the app-wide shared connection, read
        // after `run` has released the connection queue, so any other
        // DAO's statement landing in between replaces the count — a
        // real insert could read as a duplicate (event suppressed for
        // good) and a duplicate as a real insert (posted twice). The
        // transaction holds the connection queue for both statements,
        // and this actor is the table's only writer, so the check
        // cannot go stale before the insert.
        var shouldPost = false
        try connection.transaction {
            if failedRollbacks.contains(id) {
                // A failed claim may have been marked seen in the meantime.
                // Refresh it in place for an unguarded retry, even when the
                // original DELETE is still failing.
                let previous = S.table.filter(S.colId == id)
                if marker == nil, try connection.scalar(previous.count) > 0 {
                    let stamp = epochSeconds(now())
                    let seenAt: Int64? = initiallySeen ? stamp : nil
                    try connection.run(previous.update(
                        S.colTopic <- topic.rawValue,
                        S.colCreatedAt <- stamp,
                        S.colSeenAt <- seenAt))
                    shouldPost = true
                    return
                }
                try connection.run(previous.delete())
            }
            let exists = try connection.scalar(S.table.filter(S.colId == id).count) > 0
            guard !exists else { return }
            // A foreground scan may have recorded the marker while the
            // dispatcher awaited permission. Read it under the same lock.
            let suppressed: Bool
            if let marker {
                suppressed = try connection.scalar(S.table.filter(S.colId == marker).count) > 0
            } else {
                suppressed = false
            }
            let stamp = epochSeconds(now())
            let seenAt: Int64? = (initiallySeen || suppressed) ? stamp : nil
            try connection.run(S.table.insert(
                S.colId <- id,
                S.colTopic <- topic.rawValue,
                S.colCreatedAt <- stamp,
                S.colSeenAt <- seenAt))
            shouldPost = !suppressed
        }
        // Only a committed claim clears the retry. A failed insert also
        // rolls back the deletion of the previous claim.
        failedRollbacks.remove(id)
        return shouldPost
    }

    @discardableResult
    func consume(id: String, topic: NotificationTopic) async -> Bool {
        do {
            if try recoverAdmission(id: id) { return true }
            if pendingConsumptions[id] == nil {
                pendingConsumptions[id] = (topic, epochSeconds(now()))
            }
            try flushConsumption(id: id)
            return true
        } catch {
            logger.error("NotifiedEventStore: consume failed: \(error)")
            return false
        }
    }

    private func flushConsumption(id: String) throws {
        typealias S = NotifiedEventSchema
        guard let observation = pendingConsumptions[id] else { return }
        // Preserve posted events, but settle failed submissions as seen.
        try connection.run(S.table.insert(
            or: failedRollbacks.contains(id) ? .replace : .ignore,
            S.colId <- id,
            S.colTopic <- observation.topic.rawValue,
            S.colCreatedAt <- observation.stamp,
            S.colSeenAt <- observation.stamp))
        failedRollbacks.remove(id)
        pendingConsumptions.removeValue(forKey: id)
    }

    func contains(id: String) async throws -> Bool {
        typealias S = NotifiedEventSchema
        if fallbackAdmissions[id] != nil { return true }
        try flushConsumption(id: id)
        if failedRollbacks.contains(id) { return false }
        return try connection.scalar(S.table.filter(S.colId == id).count) > 0
    }

    func unmark(id: String) async {
        typealias S = NotifiedEventSchema
        // Re-arms the id on both paths `markIfNew` can admit it through —
        // otherwise, while the database is failing, a caller that unmarks
        // to post the same id again would see every later post refused as
        // a duplicate.
        fallbackAdmissions.removeValue(forKey: id)
        pendingConsumptions.removeValue(forKey: id)
        do {
            try connection.run(S.table.filter(S.colId == id).delete())
            failedRollbacks.remove(id)
        } catch {
            // If DELETE alone is unavailable, retire the row under an
            // unrelated id. This frees the original id across relaunches,
            // excludes it from the badge and lets normal pruning remove it.
            do {
                try connection.run(S.table.filter(S.colId == id).update(
                    S.colId <- "cancelled.\(UUID().uuidString)",
                    S.colSeenAt <- epochSeconds(now())))
                failedRollbacks.remove(id)
            } catch {
                failedRollbacks.insert(id)
                logger.error("NotifiedEventStore: unmark(\(id, privacy: .public)) failed: \(error)")
            }
        }
    }

    func unseenCount() async -> Int {
        typealias S = NotifiedEventSchema
        let pending = fallbackAdmissions.filter { $0.value.needsWrite }
        let extra = pending.values.filter { $0.seenAt == nil }.count
        do {
            let unseen = S.table.filter(S.colSeenAt == nil)
            guard !failedRollbacks.isEmpty || !pending.isEmpty else { return try connection.scalar(unseen.count) }
            // Count each id once, even when a stale row is itself unseen.
            // Avoid binding one SQL parameter per failed write during an outage.
            var count = extra
            for row in try connection.prepare(unseen.select(S.colId)) {
                let id = row[S.colId]
                if pending[id] == nil && !failedRollbacks.contains(id) { count += 1 }
            }
            return count
        } catch {
            logger.error("NotifiedEventStore: unseenCount failed: \(error)")
            return fallbackAdmissions.values.filter { $0.seenAt == nil }.count
        }
    }

    func markAllSeen(topic: NotificationTopic) async {
        markSeen(topic: topic)
    }

    func markAllSeen() async {
        markSeen(topic: nil)
    }

    // MARK: Private

    private func markSeen(topic: NotificationTopic?) {
        typealias S = NotifiedEventSchema
        let stamp = epochSeconds(now())
        var unseen = S.table.filter(S.colSeenAt == nil)
        if let topic { unseen = unseen.filter(S.colTopic == topic.rawValue) }
        var writeFailed = false
        do {
            try connection.run(unseen.update(S.colSeenAt <- stamp))
        } catch {
            writeFailed = true
            logger.error("NotifiedEventStore: markAllSeen failed: \(error)")
        }
        for (id, event) in fallbackAdmissions where event.seenAt == nil && (topic == nil || event.topic == topic) {
            fallbackAdmissions[id]?.seenAt = stamp
            if writeFailed { fallbackAdmissions[id]?.needsWrite = true }
        }
        pruneExpired()
    }

    /// Deletes rows older than `retentionInterval`, seen or not.
    private func pruneExpired() {
        typealias S = NotifiedEventSchema
        let cutoff = epochSeconds(now().addingTimeInterval(-Self.retentionInterval))
        pendingConsumptions = pendingConsumptions.filter { $0.value.stamp >= cutoff }
        fallbackAdmissions = fallbackAdmissions.filter { $0.value.createdAt >= cutoff }
        do {
            try connection.run(S.table.filter(S.colCreatedAt < cutoff).delete())
        } catch {
            logger.error("NotifiedEventStore: prune failed: \(error)")
        }
    }

    private func epochSeconds(_ date: Date) -> Int64 {
        Int64(date.timeIntervalSince1970)
    }
}
