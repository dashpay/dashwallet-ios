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

import SQLite
import XCTest
@testable import dashpay

/// Exercises the real SQLite-backed store against a private in-memory
/// database created by the same `AddNotifiedEventsTable` migration the app
/// runs, with an injected clock for the prune-by-age behavior.
final class NotifiedEventStoreTests: XCTestCase {
    /// Mutable wall clock handed to the store.
    private final class Clock {
        var now = Date(timeIntervalSince1970: 1_700_000_000)

        func advance(days: Double) {
            now = now.addingTimeInterval(days * 24 * 60 * 60)
        }
    }

    private var clock: Clock!
    private var store: NotifiedEventStore!

    override func setUp() async throws {
        try await super.setUp()
        clock = Clock()
        let clock = clock!
        store = try NotifiedEventStore.inMemory(now: { clock.now })
    }

    func testReadingForegroundMarkerDoesNotClaimAnEventOrChangeTheBadge() async throws {
        let absent = try await store.contains(id: "marker")
        XCTAssertFalse(absent)
        await store.consume(id: "marker", topic: .transactions)
        let present = try await store.contains(id: "marker")
        let count = await store.unseenCount()
        XCTAssertTrue(present)
        XCTAssertEqual(count, 0)
    }

    func testWatchClaimSurvivesReopeningWithoutBadgingOrClaimingPhone() async throws {
        let db = try Connection(.inMemory)
        try AddNotifiedEventsTable().migrateDatabase(db)
        let first = NotifiedEventStore(connection: db)
        let admitted = try await first.markSeenIfNew(id: "watch.tx.1", topic: .transactions)
        XCTAssertTrue(admitted)

        let reopened = NotifiedEventStore(connection: db)
        let duplicate = try await reopened.markSeenIfNew(id: "watch.tx.1", topic: .transactions)
        let unseen = await reopened.unseenCount()
        let phone = await reopened.markIfNew(id: "tx.1", topic: .transactions)
        XCTAssertFalse(duplicate)
        XCTAssertEqual(unseen, 0)
        XCTAssertTrue(phone)
    }

    func testGuardedClaimConsumesLateForegroundMarkerWithoutBadging() async throws {
        let earlier = try await store.contains(id: "foreground")
        XCTAssertFalse(earlier)
        await store.consume(id: "foreground", topic: .transactions)
        let post = try await store.markIfNew(id: "tx.1", topic: .transactions, suppressedBy: "foreground")
        let duplicate = await store.markIfNew(id: "tx.1", topic: .transactions)
        let unseen = await store.unseenCount()
        XCTAssertFalse(post)
        XCTAssertFalse(duplicate)
        XCTAssertEqual(unseen, 0)
        let other = try await store.markIfNew(id: "tx.2", topic: .transactions, suppressedBy: "other")
        XCTAssertTrue(other)
    }

    func testGuardedClaimDoesNotFallBackToPostingIfTheDatabaseIsUnavailable() async throws {
        let broken = NotifiedEventStore(connection: try Connection(.inMemory))
        do {
            _ = try await broken.markIfNew(id: "tx.1", topic: .transactions, suppressedBy: "marker")
            XCTFail("An unavailable store must defer a guarded notification")
        } catch {
            // Retry after the database recovers.
        }
    }

    func testMissingTableIsNotAnAbsentForegroundMarker() async throws {
        let broken = NotifiedEventStore(connection: try Connection(.inMemory))
        do {
            _ = try await broken.contains(id: "marker")
            XCTFail("An unavailable store must report a read failure")
        } catch {
            // The producer retries this case instead of revealing a payment.
        }
    }

    func testMarkIfNewIsTrueOnceThenFalse() async {
        let first = await store.markIfNew(id: "tx.abc", topic: .transactions)
        let second = await store.markIfNew(id: "tx.abc", topic: .transactions)
        let other = await store.markIfNew(id: "tx.def", topic: .transactions)

        XCTAssertTrue(first)
        XCTAssertFalse(second)
        XCTAssertTrue(other)
    }

    /// A database that cannot record (here: the table was never migrated)
    /// still admits an event once, but not again on the next rescan.
    func testMarkIfNewOnFailingDatabaseAdmitsEachIdOncePerProcess() async throws {
        let broken = NotifiedEventStore(connection: try Connection(.inMemory))

        let first = await broken.markIfNew(id: "tx.abc", topic: .transactions)
        let repeated = await broken.markIfNew(id: "tx.abc", topic: .transactions)
        let other = await broken.markIfNew(id: "tx.def", topic: .transactions)

        XCTAssertTrue(first)
        XCTAssertFalse(repeated)
        XCTAssertTrue(other)
    }

    /// `unmark` re-arms an id admitted without a record too, so a caller that
    /// posts one id repeatedly is not refused for good
    /// while the database is failing.
    func testUnmarkOnFailingDatabaseReadmitsTheId() async throws {
        let broken = NotifiedEventStore(connection: try Connection(.inMemory))

        _ = await broken.markIfNew(id: "swap.result", topic: .swap)
        await broken.unmark(id: "swap.result")
        let again = await broken.markIfNew(id: "swap.result", topic: .swap)

        XCTAssertTrue(again)
    }

    func testMarkIfNewDedupsById_TopicDoesNotDisambiguate() async {
        // The id is the dedup key on its own — the same event surfacing via
        // another topic-tagged path must still be dropped.
        _ = await store.markIfNew(id: "event.1", topic: .transactions)
        let again = await store.markIfNew(id: "event.1", topic: .swap)

        XCTAssertFalse(again)
    }

    func testUnseenCountCountsUnseenAcrossTopics() async {
        _ = await store.markIfNew(id: "tx.1", topic: .transactions)
        _ = await store.markIfNew(id: "tx.2", topic: .transactions)
        _ = await store.markIfNew(id: "swap.1", topic: .swap)

        var count = await store.unseenCount()
        XCTAssertEqual(count, 3)

        await store.markAllSeen(topic: .transactions)

        count = await store.unseenCount()
        XCTAssertEqual(count, 1)
    }

    func testMarkAllSeenAffectsOnlyGivenTopicAndIsIdempotent() async {
        _ = await store.markIfNew(id: "tx.1", topic: .transactions)
        _ = await store.markIfNew(id: "swap.1", topic: .swap)

        await store.markAllSeen(topic: .swap)
        await store.markAllSeen(topic: .swap)

        let count = await store.unseenCount()
        XCTAssertEqual(count, 1)
    }

    func testMarkAllSeenWithoutTopicClearsEveryTopic() async {
        _ = await store.markIfNew(id: "tx.1", topic: .transactions)
        _ = await store.markIfNew(id: "dp.1", topic: .dashpay)
        _ = await store.markIfNew(id: "swap.1", topic: .swap)

        await store.markAllSeen()

        let count = await store.unseenCount()
        XCTAssertEqual(count, 0)
        // Seen is not forgotten: the ids stay recorded for dedup.
        let again = await store.markIfNew(id: "swap.1", topic: .swap)
        XCTAssertFalse(again)
    }

    func testConsumeRecordsSeenAndDedups() async {
        await store.consume(id: "tx.watched", topic: .transactions)

        // Consumed events never count toward the badge...
        let unseen = await store.unseenCount()
        XCTAssertEqual(unseen, 0)
        // ...and can never be notified afterwards.
        let marked = await store.markIfNew(id: "tx.watched", topic: .transactions)
        XCTAssertFalse(marked)
    }

    func testConsumeLeavesAnAlreadyRecordedEventUntouched() async {
        _ = await store.markIfNew(id: "tx.posted", topic: .transactions)

        await store.consume(id: "tx.posted", topic: .transactions)

        // The posted event stays unseen — its seen state is the
        // lifecycle's to clear, not consume's.
        let unseen = await store.unseenCount()
        XCTAssertEqual(unseen, 1)
    }

    func testUnmarkRemovesRecordSoMarkIfNewSucceedsAgain() async {
        _ = await store.markIfNew(id: "tx.failed-post", topic: .transactions)

        await store.unmark(id: "tx.failed-post")

        // The row is gone: no badge weight, and the id counts as new again.
        let unseen = await store.unseenCount()
        XCTAssertEqual(unseen, 0)
        let marked = await store.markIfNew(id: "tx.failed-post", topic: .transactions)
        XCTAssertTrue(marked)
    }

    func testCancelledClaimStaysRetryableAcrossStoreRestartWhenDeleteFails() async throws {
        let db = try Connection(.inMemory)
        try AddNotifiedEventsTable().migrateDatabase(db)
        let original = NotifiedEventStore(connection: db)
        _ = try await original.markIfNew(id: "tx.cancelled", topic: .transactions, suppressedBy: "marker")
        try db.execute("""
            CREATE TRIGGER reject_delete BEFORE DELETE ON notified_events
            BEGIN SELECT RAISE(ABORT, 'delete failed'); END;
            """)
        await original.unmark(id: "tx.cancelled")

        let restarted = NotifiedEventStore(connection: db)
        let recorded = try await restarted.contains(id: "tx.cancelled")
        let unseen = await restarted.unseenCount()
        let retry = try await restarted.markIfNew(id: "tx.cancelled", topic: .transactions, suppressedBy: "marker")
        XCTAssertFalse(recorded)
        XCTAssertEqual(unseen, 0)
        XCTAssertTrue(retry)
    }

    func testFailedRollbackDoesNotCountOrSuppressTheRetry() async throws {
        let db = try Connection(.inMemory)
        try AddNotifiedEventsTable().migrateDatabase(db)
        let recovering = NotifiedEventStore(connection: db)
        _ = await recovering.markIfNew(id: "tx.failed", topic: .transactions)
        _ = await recovering.markIfNew(id: "tx.posted", topic: .transactions)
        try db.execute("""
            CREATE TRIGGER reject_delete BEFORE DELETE ON notified_events
            BEGIN SELECT RAISE(ABORT, 'delete failed'); END;
            CREATE TRIGGER reject_rename BEFORE UPDATE OF id ON notified_events
            BEGIN SELECT RAISE(ABORT, 'rename failed'); END;
            """)
        await recovering.unmark(id: "tx.failed")
        let count = await recovering.unseenCount()
        XCTAssertEqual(count, 1)
        let recorded = try await recovering.contains(id: "tx.failed")
        XCTAssertFalse(recorded)
        do {
            _ = try await recovering.markIfNew(id: "tx.failed", topic: .transactions, suppressedBy: "marker")
            XCTFail("An unsuccessful cleanup must leave the guarded claim retryable")
        } catch {
            // Retry once DELETE is available.
        }
        try db.execute("DROP TRIGGER reject_delete")
        let retried = try await recovering.markIfNew(id: "tx.failed", topic: .transactions, suppressedBy: "marker")
        let duplicate = await recovering.markIfNew(id: "tx.failed", topic: .transactions)
        let finalCount = await recovering.unseenCount()
        XCTAssertTrue(retried)
        XCTAssertFalse(duplicate)
        XCTAssertEqual(finalCount, 2)
    }

    func testUnguardedRetryCountsTheFailedClaimWhileDeletionStillFails() async throws {
        let db = try Connection(.inMemory)
        try AddNotifiedEventsTable().migrateDatabase(db)
        let recovering = NotifiedEventStore(connection: db)
        _ = await recovering.markIfNew(id: "tx.failed", topic: .transactions)
        try db.execute("""
            CREATE TRIGGER reject_delete BEFORE DELETE ON notified_events
            BEGIN SELECT RAISE(ABORT, 'delete failed'); END;
            CREATE TRIGGER reject_rename BEFORE UPDATE OF id ON notified_events
            BEGIN SELECT RAISE(ABORT, 'rename failed'); END;
            """)
        await recovering.unmark(id: "tx.failed")
        await recovering.markAllSeen()
        let retried = await recovering.markIfNew(id: "tx.failed", topic: .transactions)
        let recorded = try await recovering.contains(id: "tx.failed")
        let count = await recovering.unseenCount()
        let duplicate = await recovering.markIfNew(id: "tx.failed", topic: .transactions)
        XCTAssertTrue(retried)
        XCTAssertTrue(recorded)
        XCTAssertEqual(count, 1)
        XCTAssertFalse(duplicate)

        // The outstanding claim is seen before its refresh fails. An
        // admitted retry still needs its own unseen contribution.
        await recovering.unmark(id: "tx.failed")
        await recovering.markAllSeen()
        try db.execute("""
            CREATE TRIGGER reject_update BEFORE UPDATE ON notified_events
            BEGIN SELECT RAISE(ABORT, 'update failed'); END;
            """)
        let fallback = await recovering.markIfNew(id: "tx.failed", topic: .transactions)
        let exists = try await recovering.contains(id: "tx.failed")
        let afterFallback = await recovering.unseenCount()
        await recovering.markAllSeen(topic: .swap)
        let otherTopic = await recovering.unseenCount()
        await recovering.markAllSeen(topic: .transactions)
        let seen = await recovering.unseenCount()
        try db.execute("DROP TRIGGER reject_update")
        try db.execute("DROP TRIGGER reject_delete")
        let repeated = await recovering.markIfNew(id: "tx.failed", topic: .transactions)
        let reopened = NotifiedEventStore(connection: db)
        let afterRecovery = await reopened.unseenCount()
        XCTAssertTrue(fallback)
        XCTAssertTrue(exists)
        XCTAssertEqual(afterFallback, 1)
        XCTAssertEqual(otherTopic, 1)
        XCTAssertEqual(seen, 0)
        XCTAssertFalse(repeated)
        XCTAssertEqual(afterRecovery, 0)
    }

    func testUnmarkOfAbsentIdIsNoOp() async {
        _ = await store.markIfNew(id: "tx.kept", topic: .transactions)

        await store.unmark(id: "tx.never-recorded")

        // Nothing else was touched.
        let unseen = await store.unseenCount()
        XCTAssertEqual(unseen, 1)
        let markedAgain = await store.markIfNew(id: "tx.kept", topic: .transactions)
        XCTAssertFalse(markedAgain)
    }

    func testPruneRemovesRowsOlderThanThirtyDays() async {
        _ = await store.markIfNew(id: "tx.old", topic: .transactions)

        clock.advance(days: 31)
        // Prune runs opportunistically on markAllSeen.
        await store.markAllSeen(topic: .transactions)

        let unseen = await store.unseenCount()
        XCTAssertEqual(unseen, 0)
        // The row is gone entirely, so the id counts as new again.
        let markedAgain = await store.markIfNew(id: "tx.old", topic: .transactions)
        XCTAssertTrue(markedAgain)
    }

    /// A database that failed and then RECOVERED inside the same process must
    /// not re-admit what it already let through. The banner went out on the
    /// failing write; the insert that now succeeds is the missing record, not
    /// a second event.
    func testAnIdAdmittedWhileTheDatabaseWasBrokenIsNotAdmittedAgainOnRecovery() async throws {
        let db = try Connection(.inMemory)
        let recovering = NotifiedEventStore(connection: db)

        // No table yet: the write fails and the id is admitted once.
        let whileBroken = await recovering.markIfNew(id: "tx.abc", topic: .transactions)
        let whileStillBroken = await recovering.markIfNew(id: "tx.abc", topic: .transactions)

        try AddNotifiedEventsTable().migrateDatabase(db)
        let afterRecovery = await recovering.markIfNew(id: "tx.abc", topic: .transactions)
        // And the record is there now, so the next scan is deduped by the row.
        let afterRecord = await recovering.markIfNew(id: "tx.abc", topic: .transactions)
        // An id the broken run never saw is still a genuine first sighting.
        let fresh = await recovering.markIfNew(id: "tx.def", topic: .transactions)

        XCTAssertTrue(whileBroken)
        XCTAssertFalse(whileStillBroken)
        XCTAssertFalse(afterRecovery)
        XCTAssertFalse(afterRecord)
        XCTAssertTrue(fresh)

        // A second outage must not re-admit the same banner.
        try db.execute("DROP TABLE notified_events")
        let brokenAgain = await recovering.markIfNew(id: "tx.abc", topic: .transactions)
        XCTAssertFalse(brokenAgain)
    }

    func testConsumeRecoversFallbackWithOriginalBadgeAndTimestampAcrossRestart() async throws {
        typealias S = NotifiedEventSchema
        let db = try Connection(.inMemory)
        let clock = Clock()
        let created = Int64(clock.now.timeIntervalSince1970)
        let recovering = NotifiedEventStore(connection: db, now: { clock.now })
        for id in ["swap.unseen", "tx.seen"] {
            let admitted = await recovering.markIfNew(id: id, topic: id == "tx.seen" ? .transactions : .swap)
            XCTAssertTrue(admitted)
        }
        clock.advance(days: 1)
        await recovering.markAllSeen(topic: .transactions)
        let failed = await recovering.consume(id: "swap.unseen", topic: .swap)
        XCTAssertFalse(failed)

        try AddNotifiedEventsTable().migrateDatabase(db)
        for id in ["swap.unseen", "tx.seen"] {
            let recorded = await recovering.consume(id: id, topic: .transactions)
            XCTAssertTrue(recorded)
            let row = try XCTUnwrap(db.pluck(S.table.filter(S.colId == id)))
            XCTAssertEqual(row[S.colCreatedAt], created)
            XCTAssertEqual(row[S.colSeenAt] == nil, id == "swap.unseen")
        }
        let reopened = NotifiedEventStore(connection: db, now: { clock.now })
        let duplicate = await reopened.markIfNew(id: "swap.unseen", topic: .swap)
        XCTAssertFalse(duplicate)
        let count = await reopened.unseenCount()
        XCTAssertEqual(count, 1)
        await reopened.markAllSeen(topic: .swap)
        let cleared = await reopened.unseenCount()
        XCTAssertEqual(cleared, 0)
    }

    func testFailedForegroundWritesAreRetriedBeforeLookupAndGuardedClaim() async throws {
        let db = try Connection(.inMemory)
        let recovering = NotifiedEventStore(connection: db)
        for marker in ["early", "late"] {
            let recorded = await recovering.consume(id: marker, topic: .transactions)
            XCTAssertFalse(recorded)
        }
        try AddNotifiedEventsTable().migrateDatabase(db)
        let observed = try await recovering.contains(id: "early")
        XCTAssertTrue(observed)
        let post = try await recovering.markIfNew(id: "tx.1", topic: .transactions, suppressedBy: "late")
        XCTAssertFalse(post)
        let reopened = NotifiedEventStore(connection: db)
        for id in ["early", "late", "tx.1"] {
            let present = try await reopened.contains(id: id)
            XCTAssertTrue(present)
        }
        let unseen = await reopened.unseenCount()
        XCTAssertEqual(unseen, 0)
    }

    func testFallbackBadgeRespectsRollbackAndGlobalSeenBeforeRecovery() async throws {
        let db = try Connection(.inMemory)
        let recovering = NotifiedEventStore(connection: db)
        _ = await recovering.markIfNew(id: "tx.admitted", topic: .transactions)
        _ = await recovering.markIfNew(id: "swap.cancelled", topic: .swap)
        let admitted = await recovering.unseenCount()
        await recovering.unmark(id: "swap.cancelled")
        let rolledBack = await recovering.unseenCount()
        await recovering.markAllSeen()
        let cleared = await recovering.unseenCount()
        try AddNotifiedEventsTable().migrateDatabase(db)
        let duplicate = await recovering.markIfNew(id: "tx.admitted", topic: .transactions)
        let reopened = NotifiedEventStore(connection: db)
        let afterRecovery = await reopened.unseenCount()
        XCTAssertEqual(admitted, 2)
        XCTAssertEqual(rolledBack, 1)
        XCTAssertEqual(cleared, 0)
        XCTAssertFalse(duplicate)
        XCTAssertEqual(afterRecovery, 0)
    }

    /// `unmark` re-arms an id on BOTH paths, so a recovered database does not
    /// refuse the re-post it was unmarked for.
    func testUnmarkReArmsAnIdAdmittedWhileTheDatabaseWasBroken() async throws {
        let db = try Connection(.inMemory)
        let recovering = NotifiedEventStore(connection: db)
        _ = await recovering.markIfNew(id: "tx.result", topic: .transactions)

        try AddNotifiedEventsTable().migrateDatabase(db)
        await recovering.unmark(id: "tx.result")
        let afterUnmark = await recovering.markIfNew(id: "tx.result", topic: .transactions)

        XCTAssertTrue(afterUnmark)
    }

    func testPruneKeepsRowsWithinThirtyDays() async {
        _ = await store.markIfNew(id: "tx.recent", topic: .transactions)

        clock.advance(days: 29)
        await store.markAllSeen(topic: .transactions)

        // Still recorded: seen (count 0) but not pruned, so still deduped.
        let unseen = await store.unseenCount()
        XCTAssertEqual(unseen, 0)
        let markedAgain = await store.markIfNew(id: "tx.recent", topic: .transactions)
        XCTAssertFalse(markedAgain)
    }

    /// Events of a retired topic, left unseen by an older build, stop
    /// counting toward the badge; their ids still deduplicate, and other
    /// topics are untouched.
    func testRetiredTopicMigrationMarksItsEventsSeenAndKeepsThem() async throws {
        let db = try Connection(.inMemory)
        try AddNotifiedEventsTable().migrateDatabase(db)
        try db.run("INSERT INTO notified_events (id, topic, created_at, seen_at) VALUES (?, ?, ?, NULL)",
                   "tx.ab", "crowdnode", Int64(Date().timeIntervalSince1970))
        let retiredStore = NotifiedEventStore(connection: db)
        _ = await retiredStore.markIfNew(id: "tx.1", topic: .transactions)

        try MarkRetiredNotificationTopicsSeen().migrateDatabase(db)

        let unseen = await retiredStore.unseenCount()
        XCTAssertEqual(unseen, 1)
        let again = await retiredStore.markIfNew(id: "tx.ab", topic: .transactions)
        XCTAssertFalse(again)
    }
}
