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
import SwiftDashSDK
import XCTest

#if DASHPAY
/// MO-1237 AC-3: opening the pay choice or a contact's profile asks the SDK for its DashPay pass, the one writer of the
/// contact's stored profile; the refresh holds nothing, and a failed request changes nothing.
@MainActor
final class ContactProfileRefresherTests: XCTestCase {
    @MainActor
    private final class Syncing: DashPaySyncRequesting {
        var failure: Error?
        private(set) var passes = 0

        func syncNow() async throws -> DashPaySyncSummary {
            passes += 1
            if let failure { throw failure }
            return DashPaySyncSummary(success: 1, errors: 0, syncUnixSeconds: 1)
        }
    }

    private struct Refused: Error {}

    private let syncing = Syncing()
    private let contact = Data(repeating: 0xC1, count: 32)

    /// Each refresh asks for one pass.
    func testEachRefreshAsksTheSDKForOnePass() async {
        let refresher = ContactProfileRefresher(syncing: syncing)
        await refresher.refresh(contactIdentityId: contact)
        XCTAssertEqual(syncing.passes, 1)
        await refresher.refresh(contactIdentityId: contact)
        XCTAssertEqual(syncing.passes, 2)
    }

    /// The log keeps the pass's wallet counts, failures included, and tells a pass that did not run apart.
    func testTheOutcomeKeepsTheWalletCountsAndANotRunPass() {
        XCTAssertEqual(ContactProfileRefresher.outcome(of: DashPaySyncSummary(success: 1, errors: 2, syncUnixSeconds: 9)),
                       "DashPay pass ran, 1 wallets synced, 2 failed")
        XCTAssertEqual(ContactProfileRefresher.outcome(of: DashPaySyncSummary(success: 0, errors: 0, syncUnixSeconds: 0)),
                       "no pass ran, one was running or the SDK was stopping")
    }

    /// A refused request ends the refresh; the next one asks again.
    func testAFailedRequestEndsTheRefreshAndTheNextOneAsksAgain() async {
        let refresher = ContactProfileRefresher(syncing: syncing)
        syncing.failure = Refused()
        await refresher.refresh(contactIdentityId: contact)
        syncing.failure = nil
        await refresher.refresh(contactIdentityId: contact)
        XCTAssertEqual(syncing.passes, 2)
    }
}
#endif
