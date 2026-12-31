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

/// Anyone with a published shielded address can be paid privately (pay-any-username AC-05): a recipient carries
/// whether they were a contact, and no text of the payment flow calls a person who is not one a contact.
final class UsernameRecipientGateTests: XCTestCase {
    private let identity = Data(repeating: 0xC1, count: 32)

    func testAPersonWhoIsNotAContactIsNamedByTheDisplayNameElseTheUsername() {
        let named = ContactTarget(identityId: identity, username: "bob", displayName: "Bob Marley")
        XCTAssertEqual(named.name, "Bob Marley")
        XCTAssertEqual(named.ownName, "Bob Marley")
        XCTAssertFalse(named.wasContact)
        for repeated in [nil, "", "Bob", "@bob.DASH"] {
            let unnamed = ContactTarget(identityId: identity, username: "bob", displayName: repeated)
            XCTAssertEqual(unnamed.name, "bob", "\(repeated ?? "nil")")
            XCTAssertNil(unnamed.ownName, "\(repeated ?? "nil")")
        }
    }

    func testNoRefusalCallsTheRecipientAContact() {
        let refusals: [ContactPrepareRefusal] = [
            .notPublished, .couldNotBeChecked, .belowPlanFee(feeCredits: 114_140_001), .balance("Not enough"),
            .usernameMoved, .nameGone, .earlierPaymentMayArrive, .notActiveOnNetwork,
        ]
        let reasons: [NotSentReason] = [
            .contactAddressChanged, .anotherPaymentSending, .contactUsernameMoved, .contactNameGone,
            .earlierPaymentMayArrive, .contactCannotBePaid, .notActiveOnNetwork, .contactNoAddress,
            .contactScopeChanged,
        ]
        let texts = refusals.map { $0.message(to: "Bob") } + reasons.map { $0.localizedMessage(to: "Bob") }
            + [ContactPaymentMinimum.refusalOnSend(smallestFeeCredits: 114_140_001, to: "Bob"),
               ContactPaymentMinimum.refusalAfterPlan(feeCredits: 114_140_001, to: "Bob"),
               UnavailableReason.onlyShieldedPaysContact.localizedMessage,
               UnavailableReason.identityShieldedPaysOnlyContacts.localizedMessage]
        for text in texts {
            XCTAssertFalse(text.lowercased().contains("contact"), text)
        }
    }
    /// AC-03, §6.1: a name another user chose cannot add a line or reorder the text it is shown in.
    func testAStrangersNameHasNoLineBreakOrDirectionControl() {
        let target = ContactTarget(identityId: Data(repeating: 1, count: 32), username: "mallory.dash",
                                   displayName: "Alice\n@alice\u{202E}\u{2066}\u{200F}")
        XCTAssertEqual(target.name, "Alice @alice")
        XCTAssertEqual(target.ownName, "Alice @alice")
    }

    /// AC-03: a name with nothing to see in it is no name, and the username stands in its place.
    func testANameWithNothingVisibleIsNoName() {
        for invisible in ["\u{2800}", "\u{3164}", "\u{2060}", "\u{200C}", "\u{FE0F} \u{2800}"] {
            let target = ContactTarget(identityId: Data(repeating: 1, count: 32), username: "mallory.dash",
                                       displayName: invisible)
            XCTAssertEqual(target.name, "mallory", invisible.debugDescription)
            XCTAssertNil(target.ownName, invisible.debugDescription)
            XCTAssertEqual(invisible.asShownName, "", invisible.debugDescription)
        }
        // Joiners inside a name stay: emoji are spelled with them.
        XCTAssertEqual("\u{1F469}\u{200D}\u{1F4BB}".asShownName, "\u{1F469}\u{200D}\u{1F4BB}")
    }

    func testAContactsOwnProfileNameIsCleanedWhereItTitlesThem() {
        let contact = ContactItem.fixture(idByte: 2, relationship: .established, username: "mallory",
                                          profileDisplayName: "Bob\r\n@bob\u{202E}",
                                          createdAt: Date(timeIntervalSince1970: 1))
        XCTAssertEqual(contact.displayTitle, "Bob @bob")
    }

    /// §6.1: the names a Core History row and its details show are cleaned too; a blank one is no name.
    func testACoreHistoryRowsNamesAreCleaned() {
        let payment = DashPayPaymentTxLookup.PaymentInfo(
            amountDuffs: 1, isOutgoing: true, counterpartyIdentityId: Data(repeating: 1, count: 32),
            counterpartyName: "Bob\n@alice\u{202E}", counterpartyAlias: "   ", counterpartyAvatarURL: nil,
            counterpartyUsername: "bob")

        XCTAssertEqual(payment.counterpartyName, "Bob @alice")
        XCTAssertNil(payment.counterpartyAlias)
        XCTAssertEqual(payment.titleName, "Bob @alice")
    }
}
