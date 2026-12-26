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

/// The four rows of the confirm sheet's summary card, resolved for whichever
/// of the three transfers is being confirmed.
///
/// The sheet takes a balance route, an identity top-up or an identity
/// withdrawal, and exactly one is ever set.
///
/// Every figure fails closed: an unavailable estimate becomes an em dash
/// rather than a number the sheet cannot stand behind. `canContinue` has
/// already refused the transfer by the time that could matter.
@MainActor
struct TransferConfirmSummary {
    /// Placeholder for a figure that cannot be produced.
    static let unavailable = "—"

    let from: String
    let to: String
    /// What the fee row is called — a balance route to Platform pays a
    /// Platform-side funding fee rather than an L1 network fee.
    let networkFeeLabel: String
    let networkFee: String
    let total: String

    /// `cost` is the ViewModel's, frozen into the submission at Continue (fee
    /// math is banned inside View structs, and a re-resolve here could show a
    /// Total other than the one that executes).
    init(
        route: InternalTransferRoute?,
        identityTopUp: IdentityTopUpTransfer?,
        identityWithdrawal: IdentityWithdrawalTransfer?,
        cost: TransferCost
    ) {
        let identityName = InternalTransferSummaryFigures.identityEndpointName
        networkFeeLabel = InternalTransferSummaryFigures.feeRowLabel(route: route)

        if let identityTopUp {
            from = InternalTransferSummaryFigures.balanceName(identityTopUp.source)
            to = identityName
        } else if let identityWithdrawal {
            from = identityName
            to = InternalTransferSummaryFigures.balanceName(identityWithdrawal.target.network)
        } else if let route {
            let endpoints = InternalTransferSummaryFigures.endpoints(of: route)
            from = InternalTransferSummaryFigures.balanceName(endpoints.from)
            to = InternalTransferSummaryFigures.balanceName(endpoints.to)
        } else {
            from = Self.unavailable
            to = Self.unavailable
            networkFee = Self.unavailable
            total = Self.unavailable
            return
        }
        networkFee = cost.feeText ?? Self.unavailable
        total = cost.totalText ?? Self.unavailable
    }
}
