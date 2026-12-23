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
import UserNotifications
@testable import dashpay

final class NotificationDispatcherTests: XCTestCase {
    private var client: FakeUserNotificationCenterClient!
    private var store: InMemoryNotifiedEventStore!
    private var preferences: FakeNotificationPreferenceStore!
    private var dispatcher: NotificationDispatcher!

    override func setUp() {
        super.setUp()
        client = FakeUserNotificationCenterClient()
        store = InMemoryNotifiedEventStore()
        preferences = FakeNotificationPreferenceStore()
        let permissions = NotificationPermissionCoordinator(client: client, preferences: preferences)
        dispatcher = NotificationDispatcher(client: client, store: store, permissions: permissions)
    }

    private func makeNotification(id: String = "tx.test-id",
                                  topic: NotificationTopic = .transactions,
                                  route: DeepLinkRoute? = .home,
                                  behavior: NotificationForegroundBehavior = .banner) -> AppNotification {
        AppNotification(id: id,
                        topic: topic,
                        title: nil,
                        body: "body",
                        sound: nil,
                        route: route,
                        foregroundBehavior: behavior)
    }

    func testPostBuildsImmediateRequestWithTopicThreadAndCategory() async {
        await dispatcher.post(makeNotification())

        XCTAssertEqual(client.addedRequests.count, 1)
        let request = client.addedRequests[0]
        XCTAssertEqual(request.identifier, "tx.test-id")
        // Immediate delivery: a delayed trigger races the foreground return.
        XCTAssertNil(request.trigger)
        XCTAssertEqual(request.content.threadIdentifier, NotificationTopic.transactions.rawValue)
        XCTAssertEqual(request.content.categoryIdentifier, NotificationTopic.transactions.rawValue)
    }

    func testSecondPostWithSameIdIsDropped() async {
        await dispatcher.post(makeNotification(id: "tx.duplicate"))
        let duplicate = await dispatcher.postResult(makeNotification(id: "tx.duplicate"))
        XCTAssertEqual(duplicate, .duplicate)
        XCTAssertEqual(client.addedRequests.count, 1)
    }

    func testWalletSwitchAfterClaimRollsBackBeforeSubmission() async {
        let payment = makeNotification()
        let result = await dispatcher.postResult(payment, isCurrent: { [store] in
            store?.events[payment.id] == nil
        })
        XCTAssertEqual(result, .retryable)
        XCTAssertEqual(store.unmarkedIds, [payment.id])
        XCTAssertNil(store.events[payment.id])
        XCTAssertTrue(client.addedRequests.isEmpty)
        let retry = await dispatcher.postResult(payment)
        XCTAssertEqual(retry, .posted)
    }

    func testPostDroppedWhenUserDisabledNotifications() async {
        preferences.userWantsNotifications = false

        await dispatcher.post(makeNotification())

        XCTAssertTrue(client.addedRequests.isEmpty)
        // Dropped before the dedup mark: the event stays postable once the
        // user re-enables notifications.
        XCTAssertTrue(store.events.isEmpty)
    }

    func testDisabledPermissionSettlesOnlyRecordedEvents() async {
        let payment = makeNotification()
        store.seed(id: payment.id, topic: payment.topic)
        preferences.userWantsNotifications = false
        let posted = await dispatcher.postResult(payment)
        XCTAssertEqual(posted, .duplicate)
        XCTAssertEqual(store.events[payment.id]?.seen, false)

        preferences.userWantsNotifications = true
        client.authorizationStatusValue = .denied
        store.seed(id: payment.id, topic: payment.topic, seen: true)
        let consumed = await dispatcher.postResult(payment)
        XCTAssertEqual(consumed, .duplicate)
        XCTAssertEqual(store.events[payment.id]?.seen, true)

        let fresh = makeNotification(id: "tx.new")
        let unrecorded = await dispatcher.postResult(fresh)
        XCTAssertEqual(unrecorded, .retryWithinWindow)
        XCTAssertNil(store.events[fresh.id])
        store.markerReadError = NSError(domain: "test.dedup", code: 1)
        let unavailable = await dispatcher.postResult(payment)
        XCTAssertEqual(unavailable, .retryWithinWindow)
        XCTAssertTrue(client.addedRequests.isEmpty)
        XCTAssertTrue(store.unmarkedIds.isEmpty)
    }

    func testFailedAddUnmarksSoRetryReachesTheClient() async {
        client.addError = NSError(domain: "test.add", code: 1)

        let first = await dispatcher.post(makeNotification(id: "tx.retry"))

        XCTAssertFalse(first)
        XCTAssertTrue(client.addedRequests.isEmpty)
        // The dedup mark was rolled back — a failed delivery must not
        // suppress the event forever.
        XCTAssertEqual(store.unmarkedIds, ["tx.retry"])
        XCTAssertTrue(store.events.isEmpty)

        client.addError = nil
        let retry = await dispatcher.post(makeNotification(id: "tx.retry"))

        XCTAssertTrue(retry)
        XCTAssertEqual(client.addedRequests.map(\.identifier), ["tx.retry"])
    }

    func testPostDroppedWithoutClaimWhileAwaitingAuthorization() async {
        client.authorizationStatusValue = .notDetermined

        let posted = await dispatcher.post(makeNotification())

        XCTAssertFalse(posted)
        XCTAssertTrue(client.addedRequests.isEmpty)
        // The dedup id is not consumed: iOS would swallow the request while
        // authorization is undetermined, and the event must stay postable
        // for the post-grant catch-up scan.
        XCTAssertTrue(store.events.isEmpty)
        XCTAssertTrue(store.unmarkedIds.isEmpty)
    }

    func testPostDroppedWhenSystemDenied() async {
        client.authorizationStatusValue = .denied

        await dispatcher.post(makeNotification())

        XCTAssertTrue(client.addedRequests.isEmpty)
        XCTAssertTrue(store.events.isEmpty)
    }

    func testBadgeIsStoreUnseenCount() async {
        store.seed(id: "earlier.1", topic: .transactions)
        store.seed(id: "earlier.2", topic: .swap)
        store.seed(id: "already.seen", topic: .transactions, seen: true)

        await dispatcher.post(makeNotification(id: "tx.third"))

        // Two unseen seeds plus the just-posted event; the seen one is out.
        XCTAssertEqual(client.addedRequests[0].content.badge, NSNumber(value: 3))
    }

    /// No topic claims `.timeSensitive`: without the Time Sensitive
    /// Notifications entitlement iOS downgrades it anyway, so every request
    /// carries the default level.
    func testInterruptionLevelIsDefaultForEveryTopic() async {
        await dispatcher.post(makeNotification(id: "tx.a", topic: .transactions))
        await dispatcher.post(makeNotification(id: "swap.a", topic: .swap))

        XCTAssertEqual(client.addedRequests[0].content.interruptionLevel, .active)
        XCTAssertEqual(client.addedRequests[1].content.interruptionLevel, .active)
    }

    func testRouteAndForegroundBehaviorRoundTripThroughUserInfo() async {
        await dispatcher.post(makeNotification(route: .swapOrder(id: "order.1"), behavior: .suppress))

        let userInfo = client.addedRequests[0].content.userInfo
        XCTAssertEqual(DeepLinkRoute.decode(fromUserInfo: userInfo), .swapOrder(id: "order.1"))
        XCTAssertEqual(userInfo[NotificationUserInfoKey.foregroundBehavior] as? String,
                       NotificationForegroundBehavior.suppress.rawValue)
    }

    func testRegisterCategoriesRegistersOnePerTopicWithInactivityActionsOnSystem() {
        dispatcher.registerCategories()

        XCTAssertEqual(client.registeredCategorySets.count, 1)
        let categories = client.registeredCategorySets[0]
        XCTAssertEqual(Set(categories.map(\.identifier)),
                       Set(NotificationTopic.allCases.map(\.rawValue)))
        // Only the system topic carries actions: the inactivity reminder's
        // remind-later and opt-out pair.
        let system = categories.first { $0.identifier == NotificationTopic.system.rawValue }
        XCTAssertEqual(system?.actions.map(\.identifier),
                       [InactivityReminderScheduler.remindLaterActionIdentifier,
                        InactivityReminderScheduler.optOutActionIdentifier])
        XCTAssertTrue(categories
            .filter { $0.identifier != NotificationTopic.system.rawValue }
            .allSatisfy { $0.actions.isEmpty })
    }
}
