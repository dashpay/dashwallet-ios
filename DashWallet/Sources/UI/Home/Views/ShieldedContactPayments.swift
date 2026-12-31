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

import Combine
import Foundation

/// History's shielded Sent rows that it names for a person (a contact or not), each with that person's identity, as
/// History's last landed pass found them (pay-contact-from-profile ADR-0001): the rows of every account, whichever
/// identity of the wallet paid (pay-any-username AC-11, AC-15). A person's screen lists their rows from here, so the
/// screen and History never disagree about whom a payment paid and change at the same pass. The store holds no
/// identity of its own: it keeps only whether the last pass read the active identity as not decided (the syncing
/// row). Held for the session only; empty before History's first pass and after a wallet, network or host change.
///
/// A singleton because History (`HomeViewModel`) and any open profile must observe one published result of one
/// read; both take it injected, so tests use their own.
@MainActor
final class ShieldedContactPayments: ObservableObject {
    struct AttributedRow: Equatable {
        let contactIdentityId: Data
        let item: ShieldedActivityItem
    }

    /// The active identity as one History pass read it from the Identity Shielded store.
    enum PassIdentity: Equatable {
        /// Decided: the identity's Identity Shielded account.
        case decided(account: UInt32)
        /// Decided: the wallet has no active identity.
        case noIdentity
        /// Not decided yet (an offline launch, a transient refresh without inputs, a stop), or decided only for
        /// another wallet: some of that identity's payments may not be named yet.
        case syncing
    }

    static let shared = ShieldedContactPayments()

    @Published private(set) var rows: [AttributedRow] = []
    /// Whether the last landed pass read the identity as not decided: a profile then shows «Identity Shielded ·
    /// Syncing…» beside the listed payments (owner, 2026-12-22). False before the first pass and after
    /// `clear()`.
    @Published private(set) var showsIdentitySyncing = false
    /// Raised by every `clear()`. A History pass reads it when it starts, so a pass that started under an older
    /// wallet, network or runtime is dropped when it lands.
    private(set) var generation = 0
    /// Passes dropped for an older scope, this session.
    private(set) var droppedPasses = 0

    /// One History pass that started at `generation`, with the active identity it read (`identity`): its Sent rows
    /// named for a person replace the last pass's whole; every other row (received, unnamed, an own transfer) never
    /// enters. A pass from an older scope (another wallet, network, a stop) is dropped by its generation.
    func replace(with items: [ShieldedActivityItem], identity: PassIdentity, generation: Int) {
        guard generation == self.generation else {
            droppedPasses += 1
            DWLogger.log("Contacts' shielded rows: a History pass from an older scope dropped")
            return
        }
        let syncing: Bool
        switch identity {
        case .decided, .noIdentity: syncing = false
        case .syncing: syncing = true
        }
        let attributed = items.compactMap { item -> AttributedRow? in
            guard item.kind == .sent, let id = item.contactIdentityId else { return nil }
            return AttributedRow(contactIdentityId: id, item: item)
        }
        // History's rows come in no fixed order: an unchanged pass, sorted by row, republishes nothing.
        .sorted { $0.item.id < $1.item.id }
        if attributed != rows { rows = attributed }
        if syncing != showsIdentitySyncing { showsIdentitySyncing = syncing }
    }

    /// A change of wallet or network, or the host stopped: the rows were another scope's.
    func clear() {
        generation += 1
        if !rows.isEmpty { rows = [] }
        if showsIdentitySyncing { showsIdentitySyncing = false }
    }

    /// The rows History names for the contact `contactIdentityId`.
    func rows(for contactIdentityId: Data) -> [ShieldedActivityItem] {
        rows.filter { $0.contactIdentityId == contactIdentityId }.map(\.item)
    }
}
