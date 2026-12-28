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

/// What a tap on a row of Send to username does (AC-01, AC-09, AC-10): an established
/// contact of the active identity gets the pay choice; every other row does what it does today.
enum SendToContactEntry {
    enum Route: Equatable {
        /// SCR-02: Core or Shielded.
        case payChoice
        /// Today's Core payment to the contact, unchanged.
        case corePayment
    }

    @MainActor
    static func route(
        for contact: ContactItem, hasActiveIdentity: Bool, contacts: EstablishedContactChecking
    ) -> Route {
        guard hasActiveIdentity, contacts.isEstablished(contactIdentityId: contact.contactIdentityId) else {
            return .corePayment
        }
        return .payChoice
    }

    /// The destination Send opens with when the payer picks Shielded: the contact, made from the held contact list;
    /// nil without a username, which the pay choice never offers Shielded for.
    static func shieldedDestination(for contact: ContactItem) -> Destination? {
        ContactTarget(contact: contact).map(Destination.init(contact:))
    }
}
#endif
