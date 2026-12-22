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

/// History's shielded Sent rows that it names for a contact, each with that contact's identity, as History's last
/// landed pass found them (pay-contact-from-profile ADR-0001, AC-09): rows paid from the wallet's Shielded account or
/// from the Identity Shielded account of the identity that pass read as active. A contact's profile lists its
/// contact's rows from here, so the profile and History never disagree about whom a payment paid and change at the
/// same pass. The store holds no identity of its own: each pass hands the active identity's account it read. Held for
/// the session only; empty before History's first pass and after a wallet, network or host change.
///
/// A singleton because History (`HomeViewModel`) and any open profile must observe one published result of one
/// read; both take it injected, so tests use their own.
@MainActor
final class ShieldedContactPayments: ObservableObject {
    struct AttributedRow: Equatable {
        let contactIdentityId: Data
        let item: ShieldedActivityItem
    }

    static let shared = ShieldedContactPayments()

    @Published private(set) var rows: [AttributedRow] = []
    /// Raised by every `clear()`. A History pass reads it when it starts, so a pass that started under an older
    /// wallet, network or runtime is dropped when it lands.
    private(set) var generation = 0
    /// Passes dropped for an older scope, this session.
    private(set) var droppedPasses = 0

    /// One History pass that started at `generation`, with the active identity's Identity Shielded account that
    /// pass read (`nil` while no identity is decided, the wallet has none, or the identity is another wallet's): its
    /// Sent rows named for a contact, paid from the wallet's Shielded account or from `activeIdentityAccount`,
    /// replace the last pass's whole; every other row (received, unnamed, an own transfer, another identity's) never
    /// enters. A pass from an older scope (another wallet, network, a stop) is dropped by its generation.
    func replace(with items: [ShieldedActivityItem], activeIdentityAccount: UInt32?, generation: Int) {
        guard generation == self.generation else {
            droppedPasses += 1
            DWLogger.log("Contacts' shielded rows: a History pass from an older scope dropped")
            return
        }
        let attributed = items.compactMap { item -> AttributedRow? in
            guard item.kind == .sent, let id = item.contactIdentityId,
                  item.accountIndex == ShieldedOwnTransferPairing.shieldedAccount
                      || item.accountIndex == activeIdentityAccount
            else { return nil }
            return AttributedRow(contactIdentityId: id, item: item)
        }
        if attributed != rows { rows = attributed }
    }

    /// A change of wallet or network, or the host stopped: the rows were another scope's.
    func clear() {
        generation += 1
        if !rows.isEmpty { rows = [] }
    }

    /// The rows History names for the contact `contactIdentityId`.
    func rows(for contactIdentityId: Data) -> [ShieldedActivityItem] {
        rows.filter { $0.contactIdentityId == contactIdentityId }.map(\.item)
    }
}
