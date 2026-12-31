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
/// Send to username: what follows the pay choice; Shielded opens Send with the contact as the destination.
@MainActor
final class SendToContactPayChoiceTests: XCTestCase {
    private func contact(_ relationship: ContactRelationship, username: String? = "alice") -> ContactItem {
        ContactItem.fixture(idByte: 0xC1, relationship: relationship, username: username,
                            createdAt: Date(timeIntervalSince1970: 1))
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
