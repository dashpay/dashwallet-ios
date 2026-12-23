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
import UserNotifications

private let logger = AppLogger(category: "notification-dispatcher")

/// The only component that turns an `AppNotification` into a scheduled
/// `UNNotificationRequest`. Every feature posts through here, so permission
/// gating, dedup, grouping, and the badge number are applied in one place.
final class NotificationDispatcher {
    /// The notification center requests are handed to.
    private let client: UserNotificationCenterClient
    private let store: NotifiedEventStoring
    private let permissions: NotificationPermissionCoordinator
    /// Runs each submission to completion before the next one starts.
    ///
    /// The unseen-count read and the `client.add` that carries it are one
    /// logical operation, and nothing above enforces that:
    /// `TransactionNotificationProducer` explicitly allows overlapping
    /// scans. Two posts could read counts 1 and 2 and then reach the
    /// notification center in the opposite order, leaving the badge at 1
    /// with two unseen events in the store — and the store is what every
    /// later badge is computed from, so the drift persisted.
    ///
    /// An actor alone would not fix it: actors are reentrant at `await`, so
    /// a multi-await sequence still interleaves. Chaining each unit onto the
    /// previous one is what makes the sequence atomic.
    private let submissions: NotificationSerialQueue

    /// `submissions` is shared with `NotificationLifecycle` by the composition
    /// root: posting and clearing are two halves of one ordering problem, and a
    /// queue private to this class only orders the first half.
    init(client: UserNotificationCenterClient,
         store: NotifiedEventStoring,
         permissions: NotificationPermissionCoordinator,
         submissions: NotificationSerialQueue = NotificationSerialQueue()) {
        self.client = client
        self.store = store
        self.permissions = permissions
        self.submissions = submissions
    }

    /// Registers one `UNNotificationCategory` per topic, so every request's
    /// `categoryIdentifier` resolves. Called once from the composition root.
    /// The `system` topic carries the inactivity reminder's two actions
    /// (`InactivityReminderScheduler` schedules the request;
    /// `NotificationLifecycle.didReceive` dispatches the action identifiers
    /// back to the scheduler); no other topic defines actions yet.
    func registerCategories() {
        let inactivityActions = [
            UNNotificationAction(identifier: InactivityReminderScheduler.remindLaterActionIdentifier,
                                 title: String(localized: "Remind me later", comment: "Inactivity reminder"),
                                 options: []),
            UNNotificationAction(identifier: InactivityReminderScheduler.optOutActionIdentifier,
                                 title: String(localized: "Don't remind me again", comment: "Inactivity reminder"),
                                 options: []),
        ]
        let categories = Set(NotificationTopic.allCases.map { topic in
            UNNotificationCategory(identifier: topic.rawValue,
                                   actions: topic == .system ? inactivityActions : [],
                                   intentIdentifiers: [],
                                   options: [])
        })
        client.setNotificationCategories(categories)
    }

    /// Posts the event, unless the permission gate or the dedup store drops
    /// it. Returns whether a request was actually handed to the notification
    /// center — callers that mirror posted notifications elsewhere (the
    /// producers' watch bridge) key off this.
    @discardableResult
    func post(_ notification: AppNotification) async -> Bool {
        await postResult(notification) == .posted
    }

    enum PostResult: Sendable, Equatable {
        case posted, duplicate, retryable
    }

    /// A duplicate is settled. Permission and submission failures leave
    /// the event eligible for a later scan.
    func postResult(_ notification: AppNotification,
                    suppressedBy marker: String? = nil,
                    isCurrent: @escaping () -> Bool = { true }) async -> PostResult {
        let state = await permissions.effectiveState()
        guard state == .on else {
            // Dropped before the dedup mark on purpose: for
            // `.awaitingAuthorization` (and the off/blocked states) the OS
            // would swallow the request, so consuming the id here would
            // suppress the event forever — it stays postable for the
            // post-grant catch-up scan instead.
            DWLogger.log("NotificationDispatcher: dropped \(notification.id) — permission state \(state)")
            return .retryable
        }
        // Serialized end to end: the mark, the count it implies, and the
        // request that carries that count must not interleave with another
        // post's, or the badge lands out of order (see `submissions`).
        return await submissions.run { [store, client] in
            // Permission resolution and earlier submissions can both outlive
            // the wallet that supplied this notification.
            guard isCurrent() else { return .retryable }
            let claimed: Bool
            if let marker {
                do {
                    claimed = try await store.markIfNew(
                        id: notification.id, topic: notification.topic, suppressedBy: marker)
                } catch {
                    logger.warning("NotificationDispatcher: could not check foreground suppression: \(error)")
                    return .retryable
                }
            } else {
                claimed = await store.markIfNew(id: notification.id, topic: notification.topic)
            }
            guard claimed else {
                DWLogger.log("NotificationDispatcher: dropped \(notification.id) (duplicate or suppressed)")
                return .duplicate
            }
            // The just-marked event is unseen, so the count includes it.
            let unseen = await store.unseenCount()

            let content = UNMutableNotificationContent()
            if let title = notification.title {
                content.title = title
            }
            content.body = notification.body
            content.sound = notification.sound
            content.threadIdentifier = notification.topic.rawValue
            content.categoryIdentifier = notification.topic.rawValue
            // Badge truth is the store's unseen count — never incremental
            // arithmetic on `applicationIconBadgeNumber`, so
            // `NotificationLifecycle` can reconcile it to zero.
            content.badge = NSNumber(value: unseen)

            var userInfo: [String: Any] = [
                NotificationUserInfoKey.foregroundBehavior: notification.foregroundBehavior.rawValue,
            ]
            if let routeData = notification.route?.encodedForUserInfo() {
                userInfo[NotificationUserInfoKey.route] = routeData
            }
            content.userInfo = userInfo

            // Deliver immediately: a delayed trigger races the user's return
            // to the foreground.
            let request = UNNotificationRequest(identifier: notification.id, content: content, trigger: nil)
            // A foreground scan can record a receipt after the claim while
            // we await the badge. Retire our provisional unseen row first.
            if let marker {
                guard let observed = try? await store.contains(id: marker) else {
                    await store.unmark(id: notification.id)
                    return .retryable
                }
                if observed {
                    await store.unmark(id: notification.id)
                    guard isCurrent() else { return .retryable }
                    let recorded = await store.consume(id: notification.id, topic: notification.topic)
                    return recorded ? .duplicate : .retryable
                }
            }
            guard isCurrent() else {
                await store.unmark(id: notification.id)
                return .retryable
            }
            do {
                try await client.add(request)
                DWLogger.log("NotificationDispatcher: posted \(notification.id) (topic \(notification.topic.rawValue))")
                return .posted
            } catch {
                logger.warning("NotificationDispatcher: failed to post \(notification.id, privacy: .public): \(error)")
                // Roll the dedup mark back: nothing was delivered, so a retry
                // post must be able to reach the center. (The mark stays
                // before `add` above — it is the concurrent-duplicate guard.)
                await store.unmark(id: notification.id)
                return .retryable
            }
        }
    }
}