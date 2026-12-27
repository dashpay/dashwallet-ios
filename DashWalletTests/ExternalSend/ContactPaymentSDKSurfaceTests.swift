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

import Foundation
import SwiftDashSDK
import XCTest

/// The SDK calls a contact payment is built on resolve at the platform tree this branch pins: the tip review, the
/// plan-bound tip, the spend plan and the fee estimate. The check is the compile; nothing is called.
@MainActor
final class ContactPaymentSDKSurfaceTests: XCTestCase {
    func testTheContactPaymentSDKCallsResolve() {
        typealias Manager = PlatformWalletManager
        let review: (Manager) -> (Data, ShieldedTipSource, String, Data?) async throws -> ShieldedTipReview =
            Manager.reviewShieldedTip(walletId:source:username:contactIdentityId:)
        let send: (Manager) -> (
            Data, ShieldedTipSource, String, ShieldedTipRecipient, Data?, UInt64, String?, MnemonicResolver,
            ShieldedSpendPlan
        ) async throws -> Void =
            Manager.sendShieldedTip(
                walletId:source:username:expectedRecipient:contactIdentityId:amount:memo:resolver:plan:)
        let plan: (Manager) -> (Data, UInt32, ShieldedSpendKind, ShieldedSpendAmount, UInt32?) async throws
            -> ShieldedSpendPlan = Manager.shieldedPlanSpend(walletId:account:kind:amount:coreFeePerByte:)
        let fee: (Manager) -> (Manager.ShieldedFeeKind, Int) throws -> UInt64 =
            Manager.estimateShieldedFee(kind:numActions:)

        XCTAssertEqual([review as Any, send as Any, plan as Any, fee as Any].count, 4)
    }
}
