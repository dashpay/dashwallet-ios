//
//  CardsRelaySessionStore.swift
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

import Foundation

/// A CardsRelay session belongs to one wallet on one network.
struct CardsRelaySessionKey: Hashable {
    let walletId: Data
    let network: WalletEnvironment.NetworkKind
}

/// The access and refresh credentials of a session. Secrets: the description names neither.
struct CardsRelaySessionPair: Equatable, CustomStringConvertible {
    let accessToken: String
    let refreshToken: String

    var description: String { "CardsRelaySessionPair(<redacted>)" }
}

extension CardsRelaySessionPair: CustomReflectable {
    var customMirror: Mirror { Mirror(self, children: [:]) }
}

struct CardsRelayStoredSession: Equatable, CustomStringConvertible {
    let pair: CardsRelaySessionPair
    let renewalStarted: Bool

    var description: String { "CardsRelayStoredSession(renewalStarted: \(renewalStarted), <redacted>)" }
}

extension CardsRelayStoredSession: CustomReflectable {
    var customMirror: Mirror { Mirror(self, children: ["renewalStarted": renewalStarted]) }
}

/// A store applies the calls for one key one at a time, in call order.
protocol CardsRelaySessionStore: Sendable {
    /// Throws when the record cannot be read; a missing record is `nil`.
    func load(_ key: CardsRelaySessionKey) async throws -> CardsRelayStoredSession?
    /// Writes the pair and clears the renewal mark together.
    func save(_ pair: CardsRelaySessionPair, for key: CardsRelaySessionKey) async throws
    /// Throws when the record cannot be read, rather than doing nothing. A missing record is not a failure: the
    /// call does nothing, because a session held only in memory (its save failed) has no record and still renews.
    func markRenewalStarted(for key: CardsRelaySessionKey) async throws
    /// Like `markRenewalStarted`: throws when the record cannot be read; a missing record: does nothing.
    func clearRenewalMark(for key: CardsRelaySessionKey) async throws
    /// Deletes the record.
    func end(_ key: CardsRelaySessionKey) async throws
}

struct CardsRelayCallContext: Equatable {
    /// `nil`: no active wallet, treated as no session.
    let walletId: Data?
    let network: WalletEnvironment.NetworkKind
}

protocol CardsRelayCallContextSource: Sendable {
    /// Read once per call.
    func current() -> CardsRelayCallContext
}

struct LiveCardsRelayCallContextSource: CardsRelayCallContextSource {
    func current() -> CardsRelayCallContext {
        let network = WalletEnvironment.networkKind
        return CardsRelayCallContext(walletId: WalletEnvironment.activeWalletId(for: network), network: network)
    }
}

/// A store that keeps sessions in memory.
actor InMemoryCardsRelaySessionStore: CardsRelaySessionStore {
    private var sessions: [CardsRelaySessionKey: CardsRelayStoredSession] = [:]

    init() { }

    /// Never throws: memory is always readable; `nil` means no record.
    func load(_ key: CardsRelaySessionKey) -> CardsRelayStoredSession? {
        sessions[key]
    }

    func save(_ pair: CardsRelaySessionPair, for key: CardsRelaySessionKey) {
        sessions[key] = CardsRelayStoredSession(pair: pair, renewalStarted: false)
    }

    func markRenewalStarted(for key: CardsRelaySessionKey) {
        guard let stored = sessions[key] else { return }
        sessions[key] = CardsRelayStoredSession(pair: stored.pair, renewalStarted: true)
    }

    func clearRenewalMark(for key: CardsRelaySessionKey) {
        guard let stored = sessions[key] else { return }
        sessions[key] = CardsRelayStoredSession(pair: stored.pair, renewalStarted: false)
    }

    func end(_ key: CardsRelaySessionKey) {
        sessions[key] = nil
    }
}
