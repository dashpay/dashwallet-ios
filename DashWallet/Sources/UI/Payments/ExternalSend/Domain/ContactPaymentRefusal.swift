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

/// Why a contact who is paid privately cannot be paid now. Every one is read from the wallet's own state before
/// anything is built, so nothing was sent.
enum ContactPaymentRefusal: Equatable {
    /// The contact replaced their private address since the payment was opened.
    case addressChanged
    /// The contact's latest request gave no private address.
    case noAddress
    /// The contact requests were not read to the end, so the address held may not be the current one.
    case requestsNotRead
    /// An earlier payment from Shielded still confirms, or whether one does is not known: the SDK would send a second
    /// payment to the same contact while the first may still land.
    case earlierPaymentConfirming

    var localizedMessage: String {
        // swiftlint:disable line_length
        switch self {
        case .addressChanged:
            return String(
                localized: "This contact's private address changed. Nothing was sent. Open the payment again to pay the new address.",
                comment: "Send › Send failed sheet: message when the contact replaced their private address while the payment to them was open.")
        case .noAddress:
            return String(
                localized: "This contact gave no private address, so it can't be paid privately. A new contact request from them can add one.",
                comment: "DashPay › Contact profile, and Send › Send failed sheet: why a contact added with a private request cannot be paid. 'one' = a private address.")
        case .requestsNotRead:
            return String(
                localized: "The wallet hasn't finished reading contact requests, so it can't tell whether this contact's private address is current.",
                comment: "DashPay › Contact profile, and Send › Send failed sheet: why this contact cannot be paid privately right now; on the profile a 'Try again' button follows.")
        case .earlierPaymentConfirming:
            return String(
                localized: "An earlier payment from Shielded is still being confirmed. Nothing was sent. Try again when it has settled.",
                comment: "Send › Enter amount and Send failed sheet: why a contact cannot be paid privately while an earlier payment from the private Shielded balance is not confirmed. 'it' = the earlier payment.")
        }
        // swiftlint:enable line_length
    }
}
