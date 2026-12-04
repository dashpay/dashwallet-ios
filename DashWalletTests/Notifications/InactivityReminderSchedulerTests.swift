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

import XCTest
import UIKit
import UserNotifications
@testable import dashpay

/// Drives the scheduler directly (and once through the app-lifecycle
/// notification it observes). The reminder is an interval trigger, so the
/// 30-day assertion needs no clock at all.
@MainActor
final class InactivityReminderSchedulerTests: XCTestCase {
    private final class FakeInactivityReminderPreferenceStore: InactivityReminderPreferenceStore {
        var isOptedOut = false
        var walletHadBalance = false
    }

    private var client: FakeUserNotificationCenterClient!
    private var notificationPreferences: FakeNotificationPreferenceStore!
    private var reminderPreferences: FakeInactivityReminderPreferenceStore!
    private var balance: UInt64? = 250_000
    private var hadBalance = true
    private var scheduler: InactivityReminderScheduler!

    override func setUp() async throws {
        try await super.setUp()
        client = FakeUserNotificationCenterClient()
        notificationPreferences = FakeNotificationPreferenceStore()
        reminderPreferences = FakeInactivityReminderPreferenceStore()
        balance = 250_000
        hadBalance = true
        let permissions = NotificationPermissionCoordinator(client: client,
                                                            preferences: notificationPreferences)
        scheduler = InactivityReminderScheduler(
            client: client,
            permissions: permissions,
            preferences: reminderPreferences,
            totalBalance: { [weak self] in self?.balance ?? nil },
            hadBalance: { [weak self] in self?.hadBalance ?? false })
    }

    override func tearDown() async throws {
        // Drop the observers registered in start() before the next test's
        // instance exists.
        scheduler = nil
        try await super.tearDown()
    }

    // MARK: Scheduling

    func testSchedulesIntervalTriggerThirtyDaysOutWithoutTheBalance() async throws {
        await scheduler.scheduleReminder(origin: .automatic)

        XCTAssertEqual(client.addedRequests.count, 1)
        let request = try XCTUnwrap(client.addedRequests.first)
        XCTAssertEqual(request.identifier, InactivityReminderScheduler.requestIdentifier)
        XCTAssertEqual(request.identifier, "system.inactivity")
        XCTAssertEqual(request.content.categoryIdentifier, NotificationTopic.system.rawValue)
        XCTAssertEqual(request.content.threadIdentifier, NotificationTopic.system.rawValue)
        // The amount must never reach OS-scheduled content: it renders in a
        // lock-screen preview 30 days later, and "Autohide Balance" cannot
        // reach it there.
        XCTAssertFalse(request.content.body.contains(UInt64(250_000).formattedDashAmount))
        XCTAssertFalse(request.content.body.contains("DASH"))
        XCTAssertEqual(DeepLinkRoute.decode(fromUserInfo: request.content.userInfo), .home)

        // An interval, not a calendar match: immune to time-zone and DST
        // changes between scheduling and firing.
        let trigger = try XCTUnwrap(request.trigger as? UNTimeIntervalNotificationTrigger)
        XCTAssertFalse(trigger.repeats)
        XCTAssertEqual(trigger.timeInterval, InactivityReminderScheduler.reminderDelay)
        XCTAssertEqual(trigger.timeInterval, 30 * 24 * 60 * 60)
    }

    /// "Remind me later" is the user's tap: its failure is an error, the app's own schedule a warning.
    func testAFailedScheduleTakesItsOriginsLevel() async {
        struct AddRefused: Error {}
        client.addError = AddRefused()
        let capture = CapturingLogger(marker: "InactivityReminderScheduler: scheduling failed: ")
        DDLog.add(capture, with: .all)
        defer { DDLog.remove(capture) }

        await scheduler.scheduleReminder(origin: .automatic)
        scheduler.handleRemindLater()
        for _ in 0 ..< 100 where capture.flags.count < 2 {
            try? await Task.sleep(for: .milliseconds(20))
            DDLog.flushLog()
        }

        XCTAssertEqual(capture.flags, [.warning, .error], "\(capture.texts)")
    }

    func testZeroBalanceSchedulesNothing() async {
        balance = 0

        await scheduler.scheduleReminder(origin: .automatic)

        XCTAssertTrue(client.addedRequests.isEmpty)
    }

    func testUnknownBalanceStillSchedulesWhenTheWalletHeldFunds() async {
        // A background cold launch from "Remind me later": the runtime has
        // not published a balance yet. Treating that as zero dropped the
        // reminder the user just asked to postpone.
        balance = nil
        hadBalance = true

        await scheduler.scheduleReminder(origin: .automatic)

        XCTAssertEqual(client.addedRequests.count, 1)
    }

    func testUnknownBalanceSchedulesNothingForAWalletThatNeverHeldFunds() async {
        balance = nil
        hadBalance = false

        await scheduler.scheduleReminder(origin: .automatic)

        XCTAssertTrue(client.addedRequests.isEmpty)
    }

    func testLatchedEligibilitySurvivesTheLegacyFlagBeingErased() async {
        // `BalanceModel.reloadBalance` maps an unavailable SDK balance to zero
        // and writes `userHasBalance = false`, which a cold launch can do
        // before this scheduler runs. Eligibility must come from what the
        // scheduler itself last saw, not from that flag.
        balance = 250_000
        await scheduler.scheduleReminder(origin: .automatic)
        XCTAssertTrue(reminderPreferences.walletHadBalance)

        let requestsBefore = client.addedRequests.count
        balance = nil
        hadBalance = false

        await scheduler.scheduleReminder(origin: .automatic)

        XCTAssertEqual(client.addedRequests.count, requestsBefore + 1)
    }

    func testKnownEmptyBalanceClearsTheLatch() async {
        balance = 250_000
        await scheduler.scheduleReminder(origin: .automatic)
        XCTAssertTrue(reminderPreferences.walletHadBalance)

        let requestsBefore = client.addedRequests.count
        balance = 0

        await scheduler.scheduleReminder(origin: .automatic)

        XCTAssertFalse(reminderPreferences.walletHadBalance)
        XCTAssertEqual(client.addedRequests.count, requestsBefore)
    }

    func testOptedOutSchedulesNothing() async {
        reminderPreferences.isOptedOut = true

        await scheduler.scheduleReminder(origin: .automatic)

        XCTAssertTrue(client.addedRequests.isEmpty)
    }

    func testOffByUserSchedulesNothing() async {
        notificationPreferences.userWantsNotifications = false

        await scheduler.scheduleReminder(origin: .automatic)

        XCTAssertTrue(client.addedRequests.isEmpty)
    }

    func testSystemDeniedSchedulesNothing() async {
        client.authorizationStatusValue = .denied

        await scheduler.scheduleReminder(origin: .automatic)

        XCTAssertTrue(client.addedRequests.isEmpty)
    }

    func testReschedulingReplacesUnderTheSameIdentifier() async {
        await scheduler.scheduleReminder(origin: .automatic)
        await scheduler.scheduleReminder(origin: .automatic)

        // Same identifier both times — UNUserNotificationCenter replaces
        // the pending request, so only one reminder can ever be pending.
        XCTAssertEqual(client.addedRequests.count, 2)
        XCTAssertEqual(Set(client.addedRequests.map(\.identifier)), ["system.inactivity"])
    }

    // MARK: Cancellation

    func testCancelRemovesThePendingRequest() {
        scheduler.cancelPendingReminder()

        XCTAssertEqual(client.removedPendingIdentifiers, [["system.inactivity"]])
    }

    // MARK: Category actions

    func testOptOutActionPersistsAndCancels() {
        scheduler.handleOptOut()

        XCTAssertTrue(reminderPreferences.isOptedOut)
        XCTAssertEqual(client.removedPendingIdentifiers, [["system.inactivity"]])
    }

    func testRemindLaterActionReschedules() {
        let rescheduled = expectation(description: "request added")
        client.onAdd = { _ in rescheduled.fulfill() }

        scheduler.handleRemindLater()

        wait(for: [rescheduled], timeout: 2)
        XCTAssertEqual(client.addedRequests.first?.identifier, "system.inactivity")
    }

    // MARK: Lifecycle observation

    func testDidEnterBackgroundNotificationSchedules() {
        let scheduled = expectation(description: "request added")
        client.onAdd = { _ in scheduled.fulfill() }
        scheduler.start()

        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)

        wait(for: [scheduled], timeout: 2)
    }

    func testDidBecomeActiveNotificationCancels() {
        let cancelled = expectation(description: "pending removed")
        client.onRemovePendingIdentifiers = { identifiers in
            if identifiers == ["system.inactivity"] {
                cancelled.fulfill()
            }
        }
        scheduler.start()

        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)

        wait(for: [cancelled], timeout: 2)
    }
}
