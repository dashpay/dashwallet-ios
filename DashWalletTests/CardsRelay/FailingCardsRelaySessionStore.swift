//
//  FailingCardsRelaySessionStore.swift
//  DashWalletTests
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

@testable import dashpay

/// A session store whose operations can each be switched to throw. A failing operation changes nothing.
actor FailingCardsRelaySessionStore: CardsRelaySessionStore {
    enum Operation: Hashable {
        case load
        case save
        case markRenewalStarted
        case clearRenewalMark
        case end
    }

    struct OperationFailed: Error { }

    private let inner = InMemoryCardsRelaySessionStore()
    private var failing: Set<Operation> = []

    func setFailing(_ operation: Operation, _ enabled: Bool) {
        if enabled {
            failing.insert(operation)
        } else {
            failing.remove(operation)
        }
    }

    func load(_ key: CardsRelaySessionKey) async throws -> CardsRelayStoredSession? {
        try failIfSwitched(.load)
        return await inner.load(key)
    }

    func save(_ pair: CardsRelaySessionPair, for key: CardsRelaySessionKey) async throws {
        try failIfSwitched(.save)
        await inner.save(pair, for: key)
    }

    func markRenewalStarted(for key: CardsRelaySessionKey) async throws {
        try failIfSwitched(.markRenewalStarted)
        await inner.markRenewalStarted(for: key)
    }

    func clearRenewalMark(for key: CardsRelaySessionKey) async throws {
        try failIfSwitched(.clearRenewalMark)
        await inner.clearRenewalMark(for: key)
    }

    func end(_ key: CardsRelaySessionKey) async throws {
        try failIfSwitched(.end)
        await inner.end(key)
    }

    private func failIfSwitched(_ operation: Operation) throws {
        if failing.contains(operation) { throw OperationFailed() }
    }
}
