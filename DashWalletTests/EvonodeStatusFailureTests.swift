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

/// What the Node status screen says when an evonode's status could not be read.
@MainActor
final class EvonodeStatusFailureTests: XCTestCase {
    /// The receipt of a refusal changes nothing on this screen, which only
    /// reads: the text and the detail are those of the error without one.
    func testAReceiptOnAnUnconfirmedResultChangesNoText() {
        let receipt = VerifiedTransactionReceipt(blockHeight: 14_000, code: 40_105, gasUsed: 5_000_000)
        let without = EvonodeStatusViewModel.failure(for: SDKError.stateTransitionResultUnconfirmed("detail"))
        let with = EvonodeStatusViewModel.failure(
            for: SDKError.stateTransitionResultUnconfirmed("detail", receipt: receipt))

        XCTAssertEqual(with, without)
        guard case .failed(_, let detail) = with else { return XCTFail("expected a failure") }
        XCTAssertEqual(detail, "detail")
    }
}
