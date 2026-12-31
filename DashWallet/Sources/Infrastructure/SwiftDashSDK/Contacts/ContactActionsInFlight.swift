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

/// One of the wallet's identities and a contact of it.
struct ContactPair: Hashable {
    let ownerId: Data
    let contactId: Data
}

/// The contact requests and answers this process is sending, one per pair. A
/// paid one takes a minute or two and goes on when its screen is closed, so
/// every screen reads this to offer nothing for the pair meanwhile. It does not
/// outlive the process: after a restart the SDK's own holds tell what may still
/// be on its way.
@MainActor
final class ContactActionsInFlight {
    enum Stage: Equatable {
        /// The user is asked for the PIN, or the way to the contact is read.
        case preparing
        /// It is being sent and paid for.
        case paying(contactName: String?, since: Date)
    }

    private(set) var stages: [ContactPair: Stage] = [:]

    /// Runs `action`, a request or an answer, with the pair taken for it. While
    /// another one has the pair it does not run and ends as `pending`, whichever
    /// screen or tap it comes from.
    func run(
        _ pair: ContactPair, _ action: () async throws -> ContactActionOutcome
    ) async rethrows -> ContactActionOutcome {
        guard begin(pair) else { return .pending }
        defer { end(pair) }
        return try await action()
    }

    /// Takes the pair for one action; `false` while another has it.
    func begin(_ pair: ContactPair) -> Bool {
        guard stages[pair] == nil else { return false }
        stages[pair] = .preparing
        return true
    }

    func startPaying(_ pair: ContactPair, contactName: String?, at date: Date = Date()) {
        guard stages[pair] != nil else { return }
        stages[pair] = .paying(contactName: contactName, since: date)
    }

    func end(_ pair: ContactPair) {
        stages[pair] = nil
    }

    func contains(_ pair: ContactPair) -> Bool {
        stages[pair] != nil
    }

    /// The contacts `ownerId` is paying a request or an answer to.
    func payments(of ownerId: Data) -> [Data: (contactName: String?, since: Date)] {
        var payments: [Data: (contactName: String?, since: Date)] = [:]
        for case let (pair, .paying(contactName, since)) in stages where pair.ownerId == ownerId {
            payments[pair.contactId] = (contactName, since)
        }
        return payments
    }
}
