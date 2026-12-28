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

#if DASHPAY
/// Whether a contact is an established contact of the active identity: the one place the pay choice, Continue and
/// the send ask it (ADR of pay-contact-shielded, OD-15). Decided from the contact list the app holds for the active
/// identity, which a change of the identity, wallet or network clears and reloads. A relationship ended on another
/// device and not yet synced here still reads as established (OD-40).
@MainActor
protocol EstablishedContactChecking {
    /// The established contact `contactIdentityId`; nil when the held list has none.
    func contact(contactIdentityId: Data) -> ContactItem?
}

extension EstablishedContactChecking {
    func isEstablished(contactIdentityId: Data) -> Bool {
        contact(contactIdentityId: contactIdentityId) != nil
    }
}

/// The held contact list of `SwiftDashSDKContactsService`.
@MainActor
struct LiveEstablishedContacts: EstablishedContactChecking {
    private let heldContacts: @MainActor () -> [ContactItem]

    nonisolated init(
        heldContacts: @escaping @MainActor () -> [ContactItem] = { SwiftDashSDKContactsService.shared.contacts }
    ) {
        self.heldContacts = heldContacts
    }

    func contact(contactIdentityId: Data) -> ContactItem? {
        heldContacts().first { $0.contactIdentityId == contactIdentityId && $0.relationship == .established }
    }
}
#else
/// Whether a contact is an established contact of the active identity. A wallet without DashPay holds no contacts,
/// so none is.
@MainActor
protocol EstablishedContactChecking {
    func isEstablished(contactIdentityId: Data) -> Bool
}

@MainActor
struct LiveEstablishedContacts: EstablishedContactChecking {
    // Nonisolated as the DashPay one's, so a default argument outside the main actor can make it.
    // swiftlint:disable:next unneeded_synthesized_initializer
    nonisolated init() {}

    func isEstablished(contactIdentityId: Data) -> Bool { false }
}
#endif
