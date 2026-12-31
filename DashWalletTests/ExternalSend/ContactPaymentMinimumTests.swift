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

/// AC-07: a contact payment is always more than its own transfer fee, compared in credits with no rounding; the fee
/// is shown in credits, exactly (MO-1240 AC-1).
final class ContactPaymentMinimumTests: XCTestCase {
    private let fee: UInt64 = 114_140_000

    func testAnAmountPassesOnlyWhenItIsMoreThanTheFee() {
        XCTAssertFalse(ContactPaymentMinimum.passes(amountCredits: fee - 1, feeCredits: fee))
        XCTAssertFalse(ContactPaymentMinimum.passes(amountCredits: fee, feeCredits: fee))
        XCTAssertTrue(ContactPaymentMinimum.passes(amountCredits: fee + 1, feeCredits: fee))
        XCTAssertFalse(ContactPaymentMinimum.passes(amountCredits: 0, feeCredits: fee))
    }

    /// Every duff amount above the fee shown passes, also when the fee is not a whole duff.
    func testEveryEnterableAmountAboveTheShownFeePasses() {
        for fee in [114_140_000, 114_140_001, 114_140_999, 1, 999] as [UInt64] {
            let firstAbove = fee / 1000 + 1
            for duffs in firstAbove ... firstAbove + 2 {
                XCTAssertTrue(ContactPaymentMinimum.passes(amountCredits: duffs * 1000, feeCredits: fee),
                              "fee \(fee), amount \(duffs) duffs")
            }
        }
    }

    /// A fee that is not whole duffs is named with every credit, not rounded to a duff.
    func testTheTwoRefusalsNameTheFeeExactly() {
        let shown = PlatformCreditsFormatter.numberString(114_140_001)
        XCTAssertTrue(shown.hasSuffix("00114140001"), shown)
        XCTAssertEqual(ContactPaymentMinimum.refusalOnSend(smallestFeeCredits: 114_140_001, to: "alice"),
                       "A private payment to alice must be more than its transfer fee, which is at least "
                           + "\(shown) DASH.")
        XCTAssertEqual(ContactPaymentMinimum.refusalAfterPlan(feeCredits: 114_140_001, to: "alice"),
                       "A private payment to alice must be more than its transfer fee of \(shown) DASH.")
        XCTAssertFalse(ContactPaymentMinimum.refusalAfterPlan(feeCredits: 114_140_001, to: "alice").contains("~"))
    }
}
