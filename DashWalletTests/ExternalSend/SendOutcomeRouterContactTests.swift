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
/// A contact payment's result (AC-13, AC-16, AC-17, AC-19): not sent with or without Retry by the AC-17 table,
/// in progress never as not sent, and the source the money stayed in.
final class SendOutcomeRouterContactTests: XCTestCase {
    private func request(_ route: SendRoute = .identityShieldedToContact) throws -> SendAmountRequest {
        let contact = ContactItem.fixture(idByte: 0xC1, relationship: .established, username: "alice",
                                          createdAt: Date(timeIntervalSince1970: 1))
        return SendAmountRequest(route: route, destination: Destination(contact: try XCTUnwrap(ContactTarget(
            contact: contact))), amount: 1_000_000, isMax: false,
                                 isOwnIdentityDestination: false)
    }

    private func failed(_ reason: NotSentReason, route: SendRoute = .identityShieldedToContact) throws
        -> SendFailedContent? {
        if case .sendFailed(let content) = SendOutcomeRouter().destination(
            for: .notSent(reason), request: try request(route)) {
            return content
        }
        return nil
    }

    func testRetryFollowsTheTable() throws {
        for reason in [NotSentReason.contactAddressChanged, .anotherPaymentSending, .rejected, .failed,
                       .contactNoAddress] {
            XCTAssertEqual(try failed(reason)?.offersRetry, true, "\(reason)")
        }
        for reason in [NotSentReason.contactUsernameMoved, .contactNameGone, .contactNotEstablished,
                       .earlierPaymentMayArrive, .contactCannotBePaid, .notActiveOnNetwork, .contactScopeChanged] {
            XCTAssertEqual(try failed(reason)?.offersRetry, false, "\(reason)")
        }
    }

    func testAnEarlierPaymentIsTitledNothingWasSentNow() throws {
        XCTAssertEqual(try failed(.earlierPaymentMayArrive)?.title, "Nothing was sent now")
        XCTAssertEqual(try failed(.contactAddressChanged)?.title, "Send failed")
    }

    /// An earlier payment may be this same one and may already have paid: the info line makes no claim that the money
    /// is still in the balance. It may have come from any source of the wallet, so the line names no source, whatever
    /// the route of this attempt.
    func testAnEarlierPaymentMakesNoClaimAboutTheBalanceAndNamesNoSource() throws {
        let routes: [SendRoute] = [.identityShieldedToContact, .shieldedToContact, .coreToCore, .platformToCore,
                                   .identityToCore]
        XCTAssertEqual(Set(routes.map(\.source.title)), Set(SendSource.allCases.map(\.title)))
        for route in routes {
            let info = try XCTUnwrap(try failed(.earlierPaymentMayArrive, route: route)?.info, "\(route)")
            XCTAssertEqual(info, "This payment was not sent. An earlier payment from this wallet may still arrive.",
                           "\(route)")
            for source in SendSource.allCases {
                XCTAssertFalse(info.contains("\(source.title) balance"), "\(route) names \(source)")
            }
        }
        // The same warning's other texts: the sheet's reason and the refusal under Send's amount.
        for text in [NotSentReason.earlierPaymentMayArrive.localizedMessage,
                     ContactPrepareRefusal.earlierPaymentMayArrive.message] {
            for source in SendSource.allCases {
                XCTAssertFalse(text.contains("\(source.title) balance"), "\(text) names \(source)")
            }
        }
    }

    func testTheInfoLineNamesTheSource() throws {
        XCTAssertEqual(try failed(.rejected)?.info,
                       "Nothing was sent. Your money is still in your Identity Shielded balance.")
        XCTAssertEqual(try failed(.rejected, route: .shieldedToContact)?.info,
                       "Nothing was sent. Your money is still in your Shielded balance.")
    }

    func testAnUnknownOutcomeIsInProgressWithoutRetry() throws {
        guard case .infoToast = SendOutcomeRouter().destination(for: .inFlight, request: try request()) else {
            return XCTFail("in progress is a toast with no Retry")
        }
    }
}
#endif
