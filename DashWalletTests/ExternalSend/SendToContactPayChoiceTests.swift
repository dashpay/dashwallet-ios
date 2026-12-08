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

@testable import dashpay
import XCTest

#if DASHPAY
/// Send to username: an established contact of the active identity opens the pay choice; every other row
/// does today's Core payment; Shielded opens Send with the contact as the destination.
@MainActor
final class SendToContactPayChoiceTests: XCTestCase {
    @MainActor
    private final class Contacts: EstablishedContactChecking {
        var established: [ContactItem] = []

        func contact(contactIdentityId: Data) -> ContactItem? {
            established.first { $0.contactIdentityId == contactIdentityId }
        }
    }

    private let contacts = Contacts()

    private func contact(_ relationship: ContactRelationship, username: String? = "alice") -> ContactItem {
        ContactItem.fixture(idByte: 0xC1, relationship: relationship, username: username,
                            createdAt: Date(timeIntervalSince1970: 1))
    }

    func testAnEstablishedContactOpensThePayChoice() {
        let alice = contact(.established)
        contacts.established = [alice]
        XCTAssertEqual(SendToContactEntry.route(for: alice, hasActiveIdentity: true, contacts: contacts), .payChoice)
    }

    func testEveryOtherRowDoesTodaysCorePayment() {
        let established = contact(.established)
        contacts.established = []
        for row in [contact(.outgoing), contact(.incoming), established] {
            XCTAssertEqual(SendToContactEntry.route(for: row, hasActiveIdentity: true, contacts: contacts),
                           .corePayment, "\(row.relationship)")
        }
        contacts.established = [established]
        XCTAssertEqual(SendToContactEntry.route(for: established, hasActiveIdentity: false, contacts: contacts),
                       .corePayment, "no active identity: no pay choice (AC-09)")
    }

    func testShieldedOpensSendWithTheContactAsTheDestination() throws {
        let alice = contact(.established)
        let destination = try XCTUnwrap(SendToContactEntry.shieldedDestination(for: alice))
        XCTAssertEqual(destination.type, .dashPayContact(try XCTUnwrap(ContactTarget(contact: alice))))
        XCTAssertNil(SendToContactEntry.shieldedDestination(for: contact(.established, username: nil)))
    }
}
#endif
