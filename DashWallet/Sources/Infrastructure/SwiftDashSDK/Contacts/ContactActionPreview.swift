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

import Foundation
import SwiftDashSDK

// MARK: - ContactRequestCost

/// What a contact request through a key exchange, or an answer through one,
/// takes from the Shielded balance, as far as the app can tell before it is
/// sent.
///
/// The SDK prices one private document in a payment of its own. A request to
/// someone the identity has no key exchange with writes two in one payment, the
/// exchange and the request, so what both prices hold for the payment itself is
/// taken off once. The network charges more when the payment spends more than
/// two notes, so this is an estimate and not a limit.
///
/// TODO(SwiftDashSDK): replace with the SDK's own price of a request once it
/// has one.
@MainActor
enum ContactRequestCost {
    private static let logger = AppLogger(category: "swift-sdk-migration.contacts-service")

    /// The network's own contract that keeps key exchanges, from protocol
    /// version 16, and its one document type. The Swift SDK does not expose
    /// them; they are those of the platform package `key-exchange-contract`.
    nonisolated static let keyExchangeContractId = Data([
        114, 110, 248, 108, 81, 133, 62, 67, 139, 251, 141, 63, 142, 90, 197, 13,
        72, 180, 199, 66, 10, 224, 23, 6, 239, 72, 42, 187, 83, 69, 94, 166,
    ])
    nonisolated static let keyExchangeDocumentType = "keyExchange"

    /// DashPay's type of a request written under a key exchange.
    nonisolated static let requestDocumentType = "privateContactRequestV2"

    /// The estimate in credits, or `nil` when a part has no price. `fee` is
    /// the SDK's price of one entry of a type of a contract, in a payment that
    /// spends up to two notes; `paymentFee` is its price of such a payment
    /// without an entry. Both are injected so tests run without an SDK.
    static func estimateCredits(
        hasKeyExchange: Bool,
        fee: (_ contractId: Data, _ documentType: String) async throws -> UInt64,
        paymentFee: () throws -> UInt64
    ) async -> UInt64? {
        do {
            let request = try await fee(DWDashPayIdentityKeys.dashPayContractId, requestDocumentType)
            guard !hasKeyExchange else { return request }
            let exchange = try await fee(keyExchangeContractId, keyExchangeDocumentType)
            let payment = try paymentFee()
            guard payment <= request, payment <= exchange else {
                logger.error("👥 CONTACTS :: a payment is priced above the private contact request it holds")
                return nil
            }
            let sum = request.addingReportingOverflow(exchange - payment)
            return sum.overflow ? nil : sum.partialValue
        } catch {
            logger.error("👥 CONTACTS :: a private contact request could not be priced: \(error)")
            return nil
        }
    }

    /// Why the Shielded balance cannot pay for a request now, or `nil`. What
    /// the app does not know refuses nothing: the SDK, or a node, then decides.
    static func refusal(
        estimatedCredits: UInt64?,
        balance: ShieldedBalanceState,
        poolNoteCount: UInt64?
    ) -> String? {
        if let refusal = ShieldedTransferCoordinator.poolSizeRefusal(poolNoteCount: poolNoteCount) {
            return refusal.localizedDescription
        }
        guard let credits = balance.credits, credits < max(estimatedCredits ?? 1, 1) else { return nil }
        return String(
            localized: "Your Shielded balance is too low to pay for this request. Nothing was sent. Move some Dash to Shielded, then try again.",
            comment: "DashPay › Add contact: a private contact request cannot be sent, because the private Shielded balance does not cover its fee. Shielded = the wallet's private balance.")
    }
}

// MARK: - ContactActionPreview

/// What a contact request to someone takes now, for the screen that asks the
/// user before anything is sent.
struct ContactActionPreview: Equatable {
    let step: ContactRequestStep
    /// What it is estimated to take from the Shielded balance; `nil` when the
    /// step pays nothing from it, or has no price.
    var feeCredits: UInt64?
    /// Why it cannot go out now although the contact can be reached.
    var refusal: String?
    /// An earlier request that may be on its way: no new one goes out.
    var hold: ContactHold?

    /// What the step costs, for the row beside the button that takes it.
    struct Cost: Equatable {
        /// `nil` when it has no price. The user is told what pays all the same.
        let text: String?
        /// What pays for it.
        let source: String
    }

    /// `nil` for a step that pays nothing.
    @MainActor var cost: Cost? {
        switch step {
        case .keyExchange:
            return Cost(
                // "~ 0.001 DASH (≈ $0.03)"
                text: feeCredits.map {
                    TransferCost.dashAndFiatText(duffs: PlatformWithdrawalAmountPolicy.minimumDuffs($0), .estimate)
                },
                source: String(localized: "Paid from your Shielded balance.",
                    comment: "DashPay › Add contact › user preview sheet: note under the network fee of a private contact request. Shielded = the wallet's private balance."))
        case .enableDashPay, .addKeyExchangeKeys:
            return Cost(
                text: SwiftDashSDKContactsService.identityKeysFeeText,
                source: String(localized: "Paid from your identity's credit balance.", comment: "DashPay: fee source note of the Enable DashPay confirmation"))
        case .classical, .notAvailable:
            return nil
        }
    }
}
