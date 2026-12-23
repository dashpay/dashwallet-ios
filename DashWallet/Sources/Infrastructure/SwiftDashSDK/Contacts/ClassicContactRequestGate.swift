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

import Combine
import Foundation
import SwiftDashSDK

/// Whether the running network still takes the contact requests this app
/// sends: DashPay's `contactRequest` documents, encrypted with the classical
/// ENCRYPTION / DECRYPTION key pair of the identity.
///
/// A network with the key exchange contract (protocol version 16 on) refuses
/// every new one, and this app sends no other kind. There, a contact action
/// stops here: before the PIN prompt, before the identity update that adds
/// the pair (`DWIdentityKeyUpgrader`, which costs credits) and before any
/// request is signed.
///
/// The answer is the SDK's, at the protocol version the network proves now:
/// `ManagedPlatformWallet.newIdentityTakesClassicalDashPayKeys()`, `false`
/// where the network has the key exchange contract. The app holds no version
/// number and no date of its own.
///
/// The read is injected so tests run without an SDK.
@MainActor
final class ClassicContactRequestGate: ObservableObject {
    /// The running network's scope and a read of whether that network takes
    /// the classical DashPay key pair, and with it the requests built on it.
    typealias Source = (scope: String, networkTakesThem: () async throws -> Bool)

    enum Availability: Equatable {
        /// Not asked yet on the running network, or the read failed.
        case unknown
        case open
        case closed
    }

    enum Refusal: LocalizedError, Equatable {
        /// The network takes no request this app can send. Nothing was sent.
        case closed
        /// The network did not say. Nothing was sent.
        case notChecked

        var errorDescription: String? {
            switch self {
            case .closed:
                return ClassicContactRequestGate.closedNotice
            case .notChecked:
                return String(
                    localized: "Couldn't check whether contact requests are available right now. Nothing was sent. Please try again.",
                    comment: "DashPay Contacts: the network did not answer whether it still takes contact requests")
            }
        }
    }

    /// What a screen shows while the gate is closed.
    nonisolated static var closedNotice: String {
        String(
            localized: "Contact requests are temporarily unavailable on this network. Your existing contacts and payments to them work as before.",
            comment: "DashPay Contacts: the network stopped taking the contact requests this version sends")
    }

    private static let logger = AppLogger(category: "classic-contact-request-gate")

    /// The last answer, for a screen. An action never trusts it: `run` asks
    /// the network again.
    @Published private(set) var availability: Availability = .unknown

    /// The network `availability` was read on, so a switch never shows
    /// another network's answer.
    private var answeredScope: String?
    /// Reads are numbered as they start, so a read that ends after a later
    /// one has published does not put its older answer back.
    private var readsStarted = 0
    private var newestPublishedRead = 0
    private let source: @MainActor () -> Source?

    init(source: @escaping @MainActor () -> Source? = {
        guard let wallet = SwiftDashSDKHost.shared.wallet,
              let network = SwiftDashSDKHost.shared.runningNetwork else { return nil }
        return (network.persistenceScope, { try await wallet.newIdentityTakesClassicalDashPayKeys() })
    }) {
        self.source = source
    }

    /// Asks the network and publishes the answer. While no wallet runs, and
    /// when the read fails on a network that has not answered "closed", the
    /// answer is `.unknown`. A network that answered "closed" stays closed
    /// through a failed read: a protocol version does not go back.
    @discardableResult
    func refresh() async -> Availability {
        guard let (scope, networkTakesThem) = source() else {
            publish(.unknown, scope: nil)
            return .unknown
        }
        readsStarted += 1
        let read = readsStarted
        let closedBefore = answeredScope == scope && availability == .closed
        if answeredScope != scope {
            publish(.unknown, scope: scope)
        }
        let answer: Availability
        do {
            answer = try await networkTakesThem() ? .open : .closed
        } catch {
            Self.logger.warning("read failed for \(scope, privacy: .public): \(error)")
            answer = closedBefore ? .closed : .unknown
        }
        // The network may have been switched during the read: its answer
        // then belongs to no screen, only to the caller that asked. So does
        // an answer a later read has already overtaken.
        if source()?.scope == scope, read > newestPublishedRead {
            newestPublishedRead = read
            publish(answer, scope: scope)
        }
        return answer
    }

    /// Runs a contact action that ends in a classical contact request, in the
    /// one order every such action takes: the gate, the user's approval, the
    /// identity's own key pair, the request.
    ///
    /// - Throws: `Refusal` before `authorize` runs where the network takes no
    ///   such request or did not say; otherwise whatever the steps throw.
    func run<Output>(
        authorize: () async throws -> Void,
        ensureOwnKeys: () async throws -> Bool,
        send: (_ keysAdded: Bool) async throws -> Output
    ) async throws -> Output {
        switch await refresh() {
        case .open:
            break
        case .closed:
            throw Refusal.closed
        case .unknown:
            throw Refusal.notChecked
        }
        try await authorize()
        let keysAdded = try await ensureOwnKeys()
        return try await send(keysAdded)
    }

    private func publish(_ answer: Availability, scope: String?) {
        answeredScope = scope
        if availability != answer { availability = answer }
    }
}
