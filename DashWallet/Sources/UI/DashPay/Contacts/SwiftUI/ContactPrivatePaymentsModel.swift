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

    /// Why private payments can be missing from the list.
    enum Gap: Equatable {
        /// The wallet has not read them to the end yet.
        case stillReading
        /// A read failed: another one can bring them.
        case readFailed
        /// One came to an address the identity gave a contact, and no request that was read says which: a newer
        /// request to that contact took the place of the one with the address.
        case contactNotKnown

        /// What the profile says, whether or not the list shows anything.
        var message: String {
            // swiftlint:disable line_length
            switch self {
            case .stillReading:
                return String(
                    localized: "Private payments are still being read. More may appear here.",
                    comment: "DashPay › Contact profile › Activity: note under the list of payments while the wallet has not finished reading private payments. 'More' = more payments.")
            case .readFailed:
                return String(
                    localized: "Private payments could not be read to the end. Some may be missing here.",
                    comment: "DashPay › Contact profile › Activity: note under the list of payments after reading private payments failed; a 'Try again' button follows. 'Some' = some payments.")
            case .contactNotKnown:
                return String(
                    localized: "A private payment came to an address you gave a contact earlier, and the wallet can't tell which contact. Some payments may be missing here.",
                    comment: "DashPay › Contact profile › Activity: note under the list of payments when the wallet received a private payment at an address from an older contact request that a newer one replaced. The address was given to one of the user's contacts, maybe not to this one.")
            }
            // swiftlint:enable line_length
        }
    }

    /// Newest first, those without a known date last.
    @Published private(set) var received: [Payment] = []
    /// In no order: the profile sorts its whole list.
    @Published private(set) var sent: [SentPayment] = []
    /// What the list as shown can be missing; nil when it is all the wallet can tell of.
    @Published private(set) var gap: Gap? = .stillReading
    @Published private(set) var isReading = false
    @Published private var isSentKnown = false

    private let payments: ReceivedPrivatePayments
    private let readSent: @MainActor () -> [SentPayment]?
    private let readRequests: @MainActor () async -> Void

    convenience init(contactId: Data) {
        let service = SwiftDashSDKContactsService.shared
        self.init(
            contactId: contactId,
            payments: PlatformAddressSyncCoordinator.shared.receivedPrivatePayments,
            requestReads: service.keyExchangeReads,
            requestReadFailures: service.keyExchangeReadFailures,
            readSent: { Self.sentPayments(toContact: contactId) },
            readRequests: { await service.syncNow() })
    }

    /// `requestReads` and `requestReadFailures` tell of the reads of the contact requests, which say whose address a
    /// payment came to. `readSent` gives the payments sent to the contact's address, nil when they cannot be read.
    init(
        contactId: Data,
        payments: ReceivedPrivatePayments,
        requestReads: AnyPublisher<KeyExchangeRead?, Never>,
        requestReadFailures: AnyPublisher<Bool, Never>,
        readSent: @escaping @MainActor () -> [SentPayment]?,
        readRequests: @escaping @MainActor () async -> Void
    ) {
        self.payments = payments
        self.readSent = readSent
        self.readRequests = readRequests
        reloadSent()
        payments.$received
            .map { Self.payments(in: $0, ofContact: contactId) }
            .removeDuplicates()
            .assign(to: &$received)
        let isReadFailed = payments.$isReadFailed.combineLatest(requestReadFailures) { $0 || $1 }
        Publishers.CombineLatest4(payments.$received, isReadFailed, $isSentKnown, requestReads)
            .map { Self.gap(received: $0, isReadFailed: $1, isSentKnown: $2, requests: $3) }
            .removeDuplicates()
            .assign(to: &$gap)
    }

    /// Reads the sent payments again: a payment was recorded, or the contact gave another address.
    func reloadSent() {
        let read = readSent()
        if let read, read != sent { sent = read }
        if isSentKnown != (read != nil) { isSentKnown = read != nil }
    }

    /// Reads everything the list is made of once more. `gap` then says what the reads left.
    func readAgain() async {
        guard !isReading else { return }
        isReading = true
        defer { isReading = false }
        await readRequests()
        payments.refresh()
        reloadSent()
    }

    static func gap(
        received: ReceivedShieldedPayments?, isReadFailed: Bool, isSentKnown: Bool, requests: KeyExchangeRead?
    ) -> Gap? {
        if isReadFailed { return .readFailed }
        guard let received, received.isEstablished else { return .stillReading }
        // Asked only now: until the wallet is loaded neither list can be read, and nothing has failed.
        guard isSentKnown else { return .readFailed }
        guard !received.isEveryContactKnown else { return nil }
        switch requests {
        case .complete, .notActive: return .contactNotKnown
        case .unsettled, .keyUnavailable, nil: return .stillReading
        }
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
