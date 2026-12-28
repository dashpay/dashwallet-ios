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

/// What a typed, pasted, scanned or linked text turned out to be, for the selected network.
/// A pure value: no SDK types.
struct Destination: Equatable {
    enum Kind: Equatable {
        case coreAddress
        case shieldedAddress
        case platformAddress
        case identityID
        /// An address-less `dash:?r=…` link: the address and amount come from the merchant's request.
        case paymentRequest
        /// A DashPay contact of the active identity, paid privately: the recipient is read from the contact's
        /// profile through the tip review, never typed. Made only from a held contact (`Destination(contact:)`).
        case dashPayContact(ContactTarget)
    }

    let type: Kind
    /// The trimmed address itself, without any `dash:` scheme or query. Empty for `.paymentRequest`.
    let text: String
    /// P2SH (Core) or 0x80 (Platform) rather than P2PKH / 0xb0.
    let isScriptForm: Bool
    /// The `dash:` link's amount in duffs.
    let amountDuffs: UInt64?
    let label: String?
    let message: String?
    /// The `dash:` link's payment-request (`r=`) URL. Fetching it stays in the existing BIP70 path.
    let paymentRequestURL: URL?
    /// The link requires its payment request (`req-r=`): when the request cannot be fetched or verified, the link's
    /// own address is not paid instead (BIP21 `req-`).
    let isPaymentRequestRequired: Bool
    /// The link's `sender=` scheme, which the merchant's callback URL is built for.
    let callbackScheme: String?
    /// The link requires its callback (`req-sender=`): only a route that calls the app back may pay it.
    let isCallbackRequired: Bool
    /// The link requires InstantSend (`req-IS=`, Dash Android): only a Core payment is locked by it.
    let isInstantSendRequired: Bool
    /// `label` is the name of a payment request's merchant whose signature verified.
    let isVerifiedMerchant: Bool
    /// The payment request fetched and verified when the link was opened: Confirm shows it and the send builds and
    /// signs it, without fetching it again. It serves one send attempt; a Retry fetches the request again.
    let verifiedRequest: BIP70ConfirmationBox?

    init(type: Kind, text: String, isScriptForm: Bool = false, amountDuffs: UInt64? = nil,
         label: String? = nil, message: String? = nil, paymentRequestURL: URL? = nil,
         isPaymentRequestRequired: Bool = false, callbackScheme: String? = nil, isCallbackRequired: Bool = false,
         isInstantSendRequired: Bool = false, isVerifiedMerchant: Bool = false,
         verifiedRequest: BIP70ConfirmationBox? = nil) {
        self.type = type
        self.text = text
        self.isScriptForm = isScriptForm
        self.amountDuffs = amountDuffs
        self.label = label
        self.message = message
        self.paymentRequestURL = paymentRequestURL
        self.isPaymentRequestRequired = isPaymentRequestRequired
        self.callbackScheme = callbackScheme
        self.isCallbackRequired = isCallbackRequired
        self.isInstantSendRequired = isInstantSendRequired
        self.isVerifiedMerchant = isVerifiedMerchant
        self.verifiedRequest = verifiedRequest
    }

    /// A payment to `contact`. `text` is the contact's username; the destination carries no link fields.
    init(contact: ContactTarget) {
        self.init(type: .dashPayContact(contact), text: contact.username)
    }

    /// This link paying its own address instead of its payment request: the request is dropped and everything else
    /// the link carries (amount, label, message, its callback and whether the callback or InstantSend is required)
    /// is kept.
    func droppingPaymentRequest() -> Destination {
        Destination(type: type, text: text, isScriptForm: isScriptForm, amountDuffs: amountDuffs, label: label,
                    message: message, callbackScheme: callbackScheme, isCallbackRequired: isCallbackRequired,
                    isInstantSendRequired: isInstantSendRequired)
    }
}

/// The contact a contact payment pays: who it is and the username its recipient is read under.
struct ContactTarget: Equatable {
    /// The contact's 32-byte identity id.
    let identityId: Data
    /// The contact's DPNS username, never empty.
    let username: String
    /// The name the contact list shows for the contact: its own name, or its username in its place.
    let name: String
    /// The contact's own name as a contact payment titles it: its alias, else its profile display name, skipping one
    /// that only repeats the username (letter case, surrounding spaces, a leading «@» and «.dash» aside); nil when
    /// neither is left, so the username is never shown twice (SCR-04, SCR-07, QA Q1).
    let ownName: String?
    /// Whether the contact has a name of its own to be titled by (`ownName`).
    var hasOwnName: Bool { ownName != nil }

    /// The username as a contact payment shows it under the contact's title: the label without its «.dash», after
    /// «@» when the title is the contact's own name; alone when the title is the account it is paid on (SCR-04,
    /// SCR-07).
    var shownUsername: String { hasOwnName ? "@" + username.withoutDashSuffix : username.withoutDashSuffix }

    #if DASHPAY
    /// The target of a payment to `contact`; nil when no username is held for the contact, since the recipient is
    /// read under its username.
    init?(contact: ContactItem) {
        guard let username = contact.username, !username.isEmpty else { return nil }
        identityId = contact.contactIdentityId
        self.username = username
        name = contact.displayTitle
        ownName = [contact.alias, contact.profileDisplayName]
            .compactMap { $0 }
            .first { !Self.comparable($0).isEmpty && Self.comparable($0) != Self.comparable(username) }
    }

    /// A name or a username as the repeat check compares it: trimmed, without a leading «@» or a «.dash» in any
    /// letter case, lowercased.
    private static func comparable(_ text: String) -> String {
        var text = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if text.hasPrefix("@") { text.removeFirst() }
        if text.hasSuffix(".dash") { text.removeLast(".dash".count) }
        return text
    }
    #endif
}

enum DestinationParseError: Error, Equatable {
    /// A valid address (checksum holds) that belongs to another network.
    case wrongNetwork
    case invalid
}
