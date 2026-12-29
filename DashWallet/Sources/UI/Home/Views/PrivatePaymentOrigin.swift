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
import SwiftUI

/// What the history says of a private payment to the user's identity: which of
/// the identity's private addresses received it, by whom the user gave that
/// address to. It never says who paid, which the wallet cannot know.
enum PrivatePaymentOrigin {
    /// The lines for a row that holds `notes`; none while the SDK's list lacks
    /// its payment. `contactName` is nil for a contact without a name here.
    static func lines(
        notes: Set<Data>, received: ReceivedShieldedPayments?, contactName: (Data) -> String?
    ) -> [String] {
        let payments = received?.payments(withNotes: notes) ?? []
        var lines: [String] = []
        for payment in payments {
            let line = text(of: payment.paidTo, contactName: contactName)
            if !lines.contains(line) { lines.append(line) }
        }
        if payments.contains(where: { $0.needsOthersToSpend && !$0.isSpent }) { lines.append(needsOthersText) }
        return lines
    }

    /// Said of a payment that is smaller than the fee to move it alone.
    static var needsOthersText: String {
        String(localized: "Usable only together with other payments",
            comment: "Contact profile and history row note: this payment is smaller than the fee to move it alone.")
    }

    private static func text(of paidTo: PaidShieldedAddress, contactName: (Data) -> String?) -> String {
        switch paidTo {
        case .ofContact(let contactId):
            guard let name = contactName(contactId) else { fallthrough }
            return String(localized: "At the private address you gave \(name)",
                comment: "Home › history row and payment details: which of the user's private addresses received the payment. It names who was given the address, not who paid. %@ = the contact's name as the contact list shows it.")
        case .ofUnknownContact:
            return String(localized: "At a private address you gave a contact",
                comment: "Home › history row and payment details: which of the user's private addresses received the payment; the address was given to a contact the wallet cannot name yet.")
        case .other:
            return String(localized: "At your identity's private address",
                comment: "Home › history row and payment details: which of the user's private addresses received the payment: the identity's general one, given to no particular contact.")
        }
    }
}

/// `PrivatePaymentOrigin.lines` of one history row, kept current with the
/// SDK's list and the contacts' names.
struct PrivatePaymentOriginLines: View {
    private let notes: Set<Data>
    private let alignment: HorizontalAlignment

    @ObservedObject private var payments = PlatformAddressSyncCoordinator.shared.receivedPrivatePayments
    #if DASHPAY
    @ObservedObject private var contacts = SwiftDashSDKContactsService.shared
    #endif

    init(notes: Set<Data>, alignment: HorizontalAlignment = .leading) {
        self.notes = notes
        self.alignment = alignment
    }

    var body: some View {
        let lines = PrivatePaymentOrigin.lines(notes: notes, received: payments.received, contactName: name(of:))
        if !lines.isEmpty {
            VStack(alignment: alignment, spacing: 1) {
                ForEach(lines, id: \.self) { line in
                    Text(line)
                        .dashFont(.footnote)
                        .foregroundStyle(Color.dash.secondaryText)
                        .multilineTextAlignment(alignment == .leading ? .leading : .center)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func name(of contactId: Data) -> String? {
        #if DASHPAY
        return contacts.contactItem(for: contactId)?.displayTitle
        #else
        return nil
        #endif
    }
}
