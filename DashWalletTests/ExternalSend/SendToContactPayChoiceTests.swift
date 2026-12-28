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

    // MARK: - After Send ends (pay-contact-from-profile AC-05, AC-07)

    private func alice() throws -> (ContactItem, ContactTarget) {
        let item = contact(.established)
        return (item, try XCTUnwrap(ContactTarget(contact: item)))
    }

    func testPayViaCoreOpensTheCorePaymentWithTheCarriedAmount() throws {
        let (item, target) = try alice()
        XCTAssertEqual(SendToContactEntry.afterSend(.payViaCore(target, duffs: 50_000_000), contact: item),
                       .corePayment(presetDuffs: 50_000_000))
    }

    func testPayViaCoreAfterMaxOpensTheCorePaymentWithNoAmount() throws {
        let (item, target) = try alice()
        XCTAssertEqual(SendToContactEntry.afterSend(.payViaCore(target, duffs: nil), contact: item),
                       .corePayment(presetDuffs: nil))
    }

    func testEveryOtherEndOpensNothing() throws {
        let (item, _) = try alice()
        let ends: [ExternalSendFlow.Finish?] = [
            nil, .closed, .backToMenu, .toast(title: "Send in progress", message: "Wait"),
            .success(.toast(message: "Sent"), txidWire: nil, callbackURL: nil),
            .success(.transactionDetails, txidWire: Data([1]), callbackURL: nil),
        ]
        for end in ends {
            XCTAssertEqual(SendToContactEntry.afterSend(end, contact: item), .nothing, "\(String(describing: end))")
        }
    }

    /// A «Pay via Core» for another contact than the one the entry opened Send for opens nothing.
    func testPayViaCoreForAnotherContactOpensNothing() throws {
        let (item, _) = try alice()
        let bob = ContactItem.fixture(idByte: 0xB0, relationship: .established, username: "bob",
                                      createdAt: Date(timeIntervalSince1970: 1))
        let other = try XCTUnwrap(ContactTarget(contact: bob))
        XCTAssertEqual(SendToContactEntry.afterSend(.payViaCore(other, duffs: 1), contact: item), .nothing)
    }
}
#endif
