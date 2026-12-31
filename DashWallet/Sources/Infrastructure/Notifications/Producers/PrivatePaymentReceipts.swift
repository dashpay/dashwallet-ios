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

import Combine
import Foundation

/// A private payment the user's identity received, as its notification needs it.
struct PrivatePaymentReceipt: Equatable {
    /// The commitment of the note that holds the payment: the payment's identity.
    let noteCommitment: Data
    let amountDuffs: UInt64
    /// nil when the wallet does not know it, as for what a restored wallet
    /// finds. Such a payment is never announced.
    let firstSeen: Date?
}

/// Where `TransactionNotificationProducer` learns of private payments. A seam
/// for tests.
protocol PrivatePaymentReceiptSource {
    /// Fires when the list may have changed.
    var changes: AnyPublisher<Void, Never> { get }
    func receipts() async -> [PrivatePaymentReceipt]
}

/// The SDK's list of what the active identity received in its own shielded
/// account. The user's own moves are not in it: they leave that account.
struct IdentityPrivatePaymentReceipts: PrivatePaymentReceiptSource {
    var changes: AnyPublisher<Void, Never> {
        SwiftDashSDKWalletSource.onMain {
            PlatformAddressSyncCoordinator.shared.receivedPrivatePayments.$received
                .removeDuplicates()
                .map { _ in }
                .eraseToAnyPublisher()
        }
    }

    func receipts() async -> [PrivatePaymentReceipt] {
        await MainActor.run {
            (PlatformAddressSyncCoordinator.shared.receivedPrivatePayments.received?.payments ?? []).map {
                PrivatePaymentReceipt(
                    noteCommitment: $0.noteCommitment,
                    amountDuffs: $0.credits / PlatformCreditsFormatter.creditsPerDuff,
                    firstSeen: $0.firstSeen)
            }
        }
    }
}
