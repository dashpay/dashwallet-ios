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
/// read pass found them, kept only for the wallet and active identity they were read in (pay-contact-from-profile
/// ADR-0001, AC-09): rows of the wallet's Shielded account and of that identity's Identity Shielded account. A
/// contact's profile lists its contact's rows from here, so the profile and History never disagree about whom a
/// payment paid and change at the same pass. Held for the session only; empty before History's first pass, after a
/// wallet, network or host change, and after the active identity changed to another.
///
/// A singleton because History (`HomeViewModel`) and any open profile must observe one published result of one
/// read; both take it injected, so tests use their own.
@MainActor
final class ShieldedContactPayments: ObservableObject {
    struct AttributedRow: Equatable {
        let contactIdentityId: Data
        let item: ShieldedActivityItem
    }

    /// The active identity as the Identity Shielded store reports it.
    enum ActiveIdentity: Equatable {
        /// Not decided (launch, a stop, a network switch, missing inputs).
        case unresolved
        /// Decided: the active identity's scope, or nil for a wallet without one.
        case resolved(IdentityShieldedScope?)

        @MainActor
        init(_ store: IdentityShieldedAccountStore) {
            self = store.isResolved ? .resolved(store.scope) : .unresolved
        }
    }

    static let shared = ShieldedContactPayments()

    @Published private(set) var rows: [AttributedRow] = []
    /// The identity the rows are read in: the last one the store decided. An `.unresolved` report leaves it as it is.
    private(set) var identity: ActiveIdentity = .unresolved
    /// Raised by every `clear()` and every change of `identity`. A History pass reads it when it starts, so a pass
    /// that started under an older wallet, network or identity is dropped when it lands.
    private(set) var generation = 0
    /// Passes dropped for an older scope, this session.
    private(set) var droppedPasses = 0

    /// One History pass that started at `generation`: its Sent rows named for a contact, paid from the wallet's
    /// Shielded account or from the Identity Shielded account of `identity`, replace the last pass's whole; every other
    /// row (received, unnamed, an own transfer, another identity's) never enters. A Shielded row does not depend on an
    /// identity: it enters as History names it, also while no identity is decided; an Identity Shielded row needs the
    /// decided identity's own account. The pass is the live wallet's, and one from an older scope (another wallet, a
    /// stop) is dropped by its generation.
    func replace(with items: [ShieldedActivityItem], generation: Int) {
        guard generation == self.generation else {
            droppedPasses += 1
            DWLogger.log("Contacts' shielded rows: a History pass from an older scope dropped")
            return
        }
        let scope: IdentityShieldedScope?
        switch identity {
        case .unresolved: scope = nil
        case .resolved(let resolved): scope = resolved
        }
        let attributed = items.compactMap { item -> AttributedRow? in
            guard item.kind == .sent, let id = item.contactIdentityId, Self.isListed(item, identity: scope)
            else { return nil }
            return AttributedRow(contactIdentityId: id, item: item)
        }
        if attributed != rows { rows = attributed }
    }

    /// Whether `item` is the active identity's: with a decided identity, paid in its wallet from the Shielded account
    /// or its own Identity Shielded account; without one, from the Shielded account of the pass's (live) wallet.
    private static func isListed(_ item: ShieldedActivityItem, identity scope: IdentityShieldedScope?) -> Bool {
        guard let scope else { return item.accountIndex == ShieldedOwnTransferPairing.shieldedAccount }
        return item.walletId == scope.walletId
            && (item.accountIndex == ShieldedOwnTransferPairing.shieldedAccount
                || item.accountIndex == IdentityShieldedAccountStore.accountBase + scope.identityIndex)
    }

    /// The Identity Shielded store reported `newIdentity`. A different decided identity clears the rows and starts a
    /// new generation; `.unresolved` and the same identity again keep the rows and the pass in flight.
    func identityDidChange(to newIdentity: ActiveIdentity) {
        switch newIdentity {
        case .unresolved:
            return
        case .resolved:
            guard newIdentity != identity else { return }
            identity = newIdentity
            clear()
        }
    }

    /// A change of wallet, network or decided identity, or the host stopped: the rows were another scope's.
    func clear() {
        generation += 1
        if !rows.isEmpty { rows = [] }
    }

    /// The rows History names for the contact `contactIdentityId`.
    func rows(for contactIdentityId: Data) -> [ShieldedActivityItem] {
        rows.filter { $0.contactIdentityId == contactIdentityId }.map(\.item)
    }
}
