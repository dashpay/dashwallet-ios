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
@testable import dashpay

// MARK: - FakeUserNotificationCenterClient

final class FakeUserNotificationCenterClient: UserNotificationCenterClient {
    var authorizationStatusValue: UNAuthorizationStatus = .authorized
    var requestAuthorizationResult: Result<Bool, Error> = .success(true)
    var deliveredSummaries: [DeliveredNotificationSummary] = []
    /// When set, `add` throws instead of recording the request.
    var addError: Error?

    private(set) var addedRequests: [UNNotificationRequest] = []
    private(set) var removedDeliveredIdentifiers: [[String]] = []
    private(set) var removedPendingIdentifiers: [[String]] = []
    private(set) var badgeCounts: [Int] = []
    private(set) var registeredCategorySets: [Set<UNNotificationCategory>] = []
    private(set) var requestedAuthorizationOptions: [UNAuthorizationOptions] = []

    var onSetBadgeCount: ((Int) -> Void)?
    var onAdd: ((UNNotificationRequest) -> Void)?
    var onAuthorizationStatus: (() -> Void)?
    var onRemovePendingIdentifiers: (([String]) -> Void)?

    func add(_ request: UNNotificationRequest) async throws {
        if let addError {
            throw addError
        }
        addedRequests.append(request)
        onAdd?(request)
    }

    func deliveredNotificationSummaries() async -> [DeliveredNotificationSummary] {
        deliveredSummaries
    }

    func removeDeliveredNotifications(withIdentifiers identifiers: [String]) {
        removedDeliveredIdentifiers.append(identifiers)
    }

    func removePendingNotificationRequests(withIdentifiers identifiers: [String]) {
        removedPendingIdentifiers.append(identifiers)
        onRemovePendingIdentifiers?(identifiers)
    }

    func setBadgeCount(_ count: Int) {
        badgeCounts.append(count)
        onSetBadgeCount?(count)
    }

    func authorizationStatus() async -> UNAuthorizationStatus {
        onAuthorizationStatus?()
        return authorizationStatusValue
    }

    func requestAuthorization(options: UNAuthorizationOptions) async throws -> Bool {
        requestedAuthorizationOptions.append(options)
        return try requestAuthorizationResult.get()
    }

    func setNotificationCategories(_ categories: Set<UNNotificationCategory>) {
        registeredCategorySets.append(categories)
    }
}

// MARK: - InMemoryNotifiedEventStore

final class InMemoryNotifiedEventStore: NotifiedEventStoring {
    struct Event {
        let topic: NotificationTopic
        var seen: Bool
    }

    private(set) var events: [String: Event] = [:]
    private(set) var markAllSeenTopics: [NotificationTopic] = []
    private(set) var markAllSeenCalls = 0
    private(set) var unmarkedIds: [String] = []

    func seed(id: String, topic: NotificationTopic, seen: Bool = false) {
        events[id] = Event(topic: topic, seen: seen)
    }

    func markIfNew(id: String, topic: NotificationTopic) async -> Bool {
        if events[id] != nil {
            return false
        }
        events[id] = Event(topic: topic, seen: false)
        return true
    }

    func markIfNew(id: String, topic: NotificationTopic, suppressedBy marker: String) async throws -> Bool {
        if events[id] != nil { return false }
        if let markerReadError { throw markerReadError }
        let suppressed = events[marker] != nil
        events[id] = Event(topic: topic, seen: suppressed)
        return !suppressed
    }

    func markSeenIfNew(id: String, topic: NotificationTopic) async throws -> Bool {
        guard events[id] == nil else { return false }
        events[id] = Event(topic: topic, seen: true)
        return true
    }

    var failingConsumptionID: String?

    @discardableResult
    func consume(id: String, topic: NotificationTopic) async -> Bool {
        if id == failingConsumptionID { return false }
        if events[id] == nil {
            events[id] = Event(topic: topic, seen: true)
        }
        return true
    }

    var markerReadError: Error?

    func contains(id: String) async throws -> Bool {
        if let markerReadError { throw markerReadError }
        return events[id] != nil
    }

    func unmark(id: String) async {
        unmarkedIds.append(id)
        events.removeValue(forKey: id)
    }

    var onUnseenCount: (() -> Void)?

    func unseenCount() async -> Int {
        onUnseenCount?()
        return events.values.filter { !$0.seen }.count
    }

    func markAllSeen(topic: NotificationTopic) async {
        markAllSeenTopics.append(topic)
        for (id, event) in events where event.topic == topic {
            events[id]?.seen = true
        }
    }

    func markAllSeen() async {
        markAllSeenCalls += 1
        for id in events.keys {
            events[id]?.seen = true
        }
    }
}

// MARK: - FakeNotificationPreferenceStore

final class FakeNotificationPreferenceStore: NotificationPreferenceStore {
    var userWantsNotifications = true
}

// MARK: - FakeAppStateProvider

final class FakeAppStateProvider: AppStateProvider {
    var isApplicationActive = false
}

// MARK: - FakeBackgroundTaskScheduler

final class FakeBackgroundTaskScheduler: BackgroundTaskScheduling {
    struct Submission {
        let identifier: String
        let earliestBeginDate: Date?
    }

    private(set) var registeredIdentifiers: [String] = []
    private(set) var launchHandlers: [String: (BackgroundRefreshTaskHandle) -> Void] = [:]
    private(set) var submissions: [Submission] = []
    private(set) var cancelledIdentifiers: [String] = []
    var registerResult = true
    var submitError: Error?
    var onSubmit: ((Submission) -> Void)?

    func register(identifier: String, launchHandler: @escaping (BackgroundRefreshTaskHandle) -> Void) -> Bool {
        registeredIdentifiers.append(identifier)
        launchHandlers[identifier] = launchHandler
        return registerResult
    }

    func submit(identifier: String, earliestBeginDate: Date?) throws {
        if let submitError {
            throw submitError
        }
        let submission = Submission(identifier: identifier, earliestBeginDate: earliestBeginDate)
        submissions.append(submission)
        onSubmit?(submission)
    }

    func cancel(identifier: String) {
        cancelledIdentifiers.append(identifier)
    }
}

// MARK: - FakeBackgroundRefreshTask

/// Stands in for `BGAppRefreshTask`, which has no public initializer.
final class FakeBackgroundRefreshTask: BackgroundRefreshTaskHandle {
    var expirationHandler: (() -> Void)?
    private(set) var completions: [Bool] = []
    var onSetTaskCompleted: ((Bool) -> Void)?

    func setTaskCompleted(success: Bool) {
        completions.append(success)
        onSetTaskCompleted?(success)
    }
}

// MARK: - RecordingNotificationRouter

@MainActor
final class RecordingNotificationRouter: NotificationRouting {
    private(set) var openedRoutes: [DeepLinkRoute] = []

    func open(_ route: DeepLinkRoute) {
        openedRoutes.append(route)
    }
}

#if DASHPAY

// MARK: - ContactItem fixture

extension ContactItem {
    /// Synthetic contact row with the display/flag fields defaulted —
    /// shared by the read-state, search-filter, and contacts-producer
    /// tests, which only vary identity, relationship, names, and dates.
    static func fixture(idByte: UInt8 = 0xaa,
                        relationship: ContactRelationship,
                        username: String? = "alice",
                        profileDisplayName: String? = nil,
                        alias: String? = nil,
                        createdAt: Date,
                        incomingCreatedAt: Date? = nil,
                        outgoingCreatedAt: Date? = nil) -> ContactItem {
        ContactItem(
            contactIdentityId: Data(repeating: idByte, count: 32),
            relationship: relationship,
            username: username,
            profileDisplayName: profileDisplayName,
            alias: alias,
            note: nil,
            isHidden: false,
            paymentChannelBroken: false,
            avatarURL: nil,
            publicMessage: nil,
            createdAt: createdAt,
            incomingCreatedAt: incomingCreatedAt,
            outgoingCreatedAt: outgoingCreatedAt)
    }
}

#endif
