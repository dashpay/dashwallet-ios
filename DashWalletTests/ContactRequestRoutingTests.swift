//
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

import SwiftDashSDK
import XCTest
@testable import dashpay

/// What a contact request takes, and what the read of the requests through key
/// exchanges and the SDK's holds mean for a contact row.
final class ContactRequestRoutingTests: XCTestCase {
    func testTheSDKsRouteDecidesWhereTheNetworkHasKeyExchanges() {
        let expected: [(ContactRequestRoute, ContactRequestStep)] = [
            (.classical, .classical),
            (.keyExchange, .keyExchange),
            (.classicalKeysMissing, .enableDashPay),
            (.keyExchangeKeysMissing, .addKeyExchangeKeys),
        ]
        for (route, step) in expected {
            for eligible in [true, false, nil] {
                XCTAssertEqual(
                    ContactRequestStep.step(route: route, eligibleClassically: eligible), step,
                    "\(route), eligible: \(String(describing: eligible))")
            }
        }
    }

    func testTheContactsKeysDecideWhereTheNetworkHasNoKeyExchanges() {
        XCTAssertEqual(ContactRequestStep.step(route: nil, eligibleClassically: true), .classical)
        XCTAssertEqual(
            ContactRequestStep.step(route: nil, eligibleClassically: false), .notAvailable(.contactHasNoKeys))
        XCTAssertEqual(
            ContactRequestStep.step(route: nil, eligibleClassically: nil), .classical,
            "A contact whose keys could not be read stays reachable: the send says so itself")
    }

    func testAReadThatMetALockedDeviceIsNotTakenForAnyOther() {
        for disposition: KeyExchangeReadDisposition in [.complete, .blocked, .readAgain] {
            XCTAssertEqual(
                KeyExchangeRead(disposition: disposition, wrappingKeyUnavailable: true), .keyUnavailable)
        }
        XCTAssertEqual(KeyExchangeRead(disposition: .complete, wrappingKeyUnavailable: false), .complete)
        for disposition: KeyExchangeReadDisposition in [.blocked, .readAgain] {
            XCTAssertEqual(
                KeyExchangeRead(disposition: disposition, wrappingKeyUnavailable: false), .unsettled(disposition))
        }
    }

    func testARowShowsTheContactsRequestAndTheUsersOwnOnlyWhileItIsTheOnlyOne() {
        let state = ContactRequestState(sentKind: .older, receivedKind: .keyExchange)
        XCTAssertEqual(state.kind(for: .incoming), .keyExchange)
        XCTAssertEqual(state.kind(for: .established), .keyExchange)
        XCTAssertEqual(state.kind(for: .outgoing), .older)
    }

    func testARequestTheWalletDoesNotTrackHasNoKnownKind() {
        XCTAssertEqual(ContactRequestKind(LatestContactRequest.none), .unknown)
        XCTAssertEqual(ContactRequestKind(LatestContactRequest.olderType), .older)
        XCTAssertEqual(ContactRequestKind(LatestContactRequest.throughKeyExchange), .keyExchange)
    }

    func testTheThreeReadsOfTheSDKAddUpToOneHold() {
        func hold(_ unconfirmed: Bool, _ held: Bool, _ pending: Bool) -> ContactHold? {
            ContactHold.hold(publicRequestUnconfirmed: unconfirmed, privatePairHeld: held, keyExchangePending: pending)
        }
        XCTAssertNil(hold(false, false, false))
        XCTAssertEqual(hold(false, true, false), .pending)
        XCTAssertEqual(hold(false, false, true), .pending)
        XCTAssertEqual(hold(false, true, true), .pending)
        for others in [(false, false), (true, false), (false, true), (true, true)] {
            XCTAssertEqual(hold(true, others.0, others.1), .mayHaveBeenSent, "\(others)")
        }
    }
}
