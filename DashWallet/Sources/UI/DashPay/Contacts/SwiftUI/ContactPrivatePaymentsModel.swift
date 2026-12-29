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
import SwiftData
import SwiftDashSDK

/// The private payments between the user's identity and one contact, for the
/// contact's profile: those that came to the address the identity gave the
/// contact, and those the wallet sent to the address the contact gives now.
/// The received ones follow the SDK's list, which lives in memory.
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

    struct SentPayment: Identifiable, Equatable {
        /// The entry of the wallet's Shielded history that records it.
        let id: Data
        /// nil when the wallet does not know it, as for some that a restored wallet finds.
        let amountDuffs: UInt64?
        let date: Date?
        /// Whether the network took it is not confirmed yet.
        let isPending: Bool
    }

    /// Newest first, those without a known date last.
    @Published private(set) var received: [Payment] = []
    /// In no order: the profile sorts its whole list.
    @Published private(set) var sent: [SentPayment] = []
    /// Whether an empty `received` means that nothing came.
    @Published private var isReceivedComplete = false
    /// Whether an empty `sent` means that nothing was sent.
    @Published private var isSentKnown = false
    /// Whether the list as shown is all there is.
    var isComplete: Bool { isReceivedComplete && isSentKnown }

    private let readSent: @MainActor () -> [SentPayment]?

    /// `readSent` gives the payments sent to the contact's address, nil when they cannot be read.
    init(contactId: Data, payments: ReceivedPrivatePayments, readSent: (@MainActor () -> [SentPayment]?)? = nil) {
        self.readSent = readSent ?? { Self.sentPayments(toContact: contactId) }
        payments.$received
            .map { Self.payments(in: $0, ofContact: contactId) }
            .removeDuplicates()
            .assign(to: &$received)
        payments.$received
            .map { $0.map { $0.isEstablished && $0.isEveryContactKnown } ?? false }
            .removeDuplicates()
            .assign(to: &$isReceivedComplete)
        reloadSent()
    }

    /// Reads the sent payments again: a payment was recorded, or the contact gave another address.
    func reloadSent() {
        let read = readSent()
        if let read, read != sent { sent = read }
        if isSentKnown != (read != nil) { isSentKnown = read != nil }
    }

    /// The payments the active wallet sent from Shielded to the private address the contact gives now. One sent to an
    /// address they have since replaced stays in Home's history alone, as nothing there names whose address it was.
    private static func sentPayments(toContact contactId: Data) -> [SentPayment]? {
        let address: Data
        switch LiveContactRequestAddressReader().privateAddress(of: contactId) {
        case .address(let held): address = held
        case .none: return []
        case .notKnown: return nil
        }
        guard let walletId = SwiftDashSDKHost.shared.wallet?.walletId,
              let context = SwiftDashSDKHost.shared.modelContainer?.mainContext else { return nil }
        let kind = ShieldedActivityItem.Kind.sent.rawValue
        do {
            return try sentPayments(to: address, in: context.fetch(FetchDescriptor<PersistentShieldedActivity>(
                predicate: #Predicate { $0.walletId == walletId && $0.accountIndex == 0 && $0.kindTag == kind })))
        } catch {
            DWLogger.log("Contact profile: the Shielded history could not be read (\(type(of: error)))")
            return nil
        }
    }

    /// The payments among `rows`, the wallet's own Sent rows, that went to `address`. One the network refused moved
    /// nothing and is left out.
    static func sentPayments(to address: Data, in rows: [PersistentShieldedActivity]) -> [SentPayment] {
        rows
            .filter { $0.counterparty == address && $0.status != ShieldedActivityItem.Status.failed.rawValue }
            .map { row in
                SentPayment(
                    id: row.entryId,
                    amountDuffs: ShieldedActivityItem.recordedAmountCredits(of: row)
                        .map { $0 / PlatformCreditsFormatter.creditsPerDuff },
                    date: row.createdAtMs > 0 ? Date(timeIntervalSince1970: Double(row.createdAtMs) / 1000) : nil,
                    isPending: row.status == ShieldedActivityItem.Status.pending.rawValue)
            }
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
