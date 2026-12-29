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

/// A DashPay contact a payment goes to, named as the contact list names them.
struct ContactTarget: Equatable, Hashable {
    /// 32-byte Platform identity ID.
    let identityId: Data
    /// The contact's DPNS name; nil when the wallet does not know one.
    let username: String?
    let name: String
}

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
        /// A contact paid at the private address their latest contact request gave. `text` is that address as the
        /// wallet held it when the payment was opened. No text is read into it: only a contact's screen opens it.
        case dashPayContact(ContactTarget)
    }

    let type: Kind
    /// The trimmed address itself, without any `dash:` scheme or query. Empty for `.paymentRequest`.
    let text: String
    /// P2SH (Core), or 0x80 / 0xd8 (Platform) rather than P2PKH, or 0xb0 / 0x00.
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

    /// The contact the payment goes to; nil for every other destination.
    var contact: ContactTarget? {
        guard case .dashPayContact(let contact) = type else { return nil }
        return contact
    }

    /// The family of a Platform address, which decides whether the network credits it (`PlatformRecipientPolicy`);
    /// nil for every other destination and for a text that is no Platform address. Read from the text, so no copy of
    /// a destination can lose it.
    var platformGeneration: DashAddressClassifier.PlatformGeneration? {
        guard type == .platformAddress else { return nil }
        return DashAddressClassifier.decodeBech32m(text)?.platformGeneration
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

enum DestinationParseError: Error, Equatable {
    /// A valid address (checksum holds) that belongs to another network.
    case wrongNetwork
    case invalid
}
