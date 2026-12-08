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
/// AC-10: only an established contact of the active identity is paid, decided from the held contact list.
@MainActor
final class EstablishedContactCheckingTests: XCTestCase {
    private let date = Date(timeIntervalSince1970: 1_700_000_000)
    private let id = Data(repeating: 0xc1, count: 32)

    private func contact(_ relationship: ContactRelationship, idByte: UInt8 = 0xc1) -> ContactItem {
        ContactItem.fixture(idByte: idByte, relationship: relationship, createdAt: date)
    }

    func testAnEstablishedContactIsEstablished() {
        let checker = LiveEstablishedContacts { [self] in [contact(.established)] }
        XCTAssertTrue(checker.isEstablished(contactIdentityId: id))
        XCTAssertEqual(checker.contact(contactIdentityId: id)?.contactIdentityId, id)
    }

    func testARequestOneSideSentIsNotEstablished() {
        for relationship in [ContactRelationship.outgoing, .incoming] {
            let checker = LiveEstablishedContacts { [self] in [contact(relationship)] }
            XCTAssertFalse(checker.isEstablished(contactIdentityId: id), "\(relationship)")
            XCTAssertNil(checker.contact(contactIdentityId: id), "\(relationship)")
        }
    }

    func testAContactNotHeldIsNotEstablished() {
        let checker = LiveEstablishedContacts { [self] in [contact(.established, idByte: 0xc2)] }
        XCTAssertFalse(checker.isEstablished(contactIdentityId: id))
    }

    /// A change of the identity, wallet or network clears the held list: the contact reads as not established, at
    /// every later question, without a check of its own.
    func testAListClearedByAScopeChangeIsNotEstablished() {
        var held = [contact(.established)]
        let checker = LiveEstablishedContacts { held }
        XCTAssertTrue(checker.isEstablished(contactIdentityId: id))
        held = []
        XCTAssertFalse(checker.isEstablished(contactIdentityId: id))
    }
}
#endif
