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
import SwiftDashSDK

/// The private payments between the user's identity and one contact, for the
/// contact's profile: those that came to the address the identity gave the
/// contact. Follows the SDK's list, which lives in memory.
@MainActor
final class ContactPrivatePaymentsModel: ObservableObject {
    struct Payment: Identifiable, Equatable {
        /// The commitment of the note that holds it.
        let id: Data
        let amountDuffs: UInt64
        /// nil when the wallet does not know it, as for what a restored wallet finds.
        let date: Date?
        /// Smaller than the fee to move it alone.
        let needsOthersToSpend: Bool
    }

    /// Newest first, those without a known date last.
    @Published private(set) var received: [Payment] = []
    /// Whether an empty `received` means that nothing came.
    @Published private(set) var isComplete = false

    init(contactId: Data, payments: ReceivedPrivatePayments) {
        payments.$received
            .map { Self.payments(in: $0, ofContact: contactId) }
            .removeDuplicates()
            .assign(to: &$received)
        payments.$received
            .map { $0.map { $0.isEstablished && $0.isEveryContactKnown } ?? false }
            .removeDuplicates()
            .assign(to: &$isComplete)
    }

    private static func payments(in received: ReceivedShieldedPayments?, ofContact contactId: Data) -> [Payment] {
        (received?.payments(ofContact: contactId) ?? [])
            .map {
                Payment(
                    id: $0.noteCommitment, amountDuffs: $0.credits / PlatformCreditsFormatter.creditsPerDuff,
                    date: $0.firstSeen, needsOthersToSpend: $0.needsOthersToSpend && !$0.isSpent)
            }
            .sorted { isNewer($0.date, than: $1.date) }
    }

    /// Orders an activity list newest first, with the undated last.
    nonisolated static func isNewer(_ first: Date?, than second: Date?) -> Bool {
        guard let first else { return false }
        return second.map { first > $0 } ?? true
    }
}
