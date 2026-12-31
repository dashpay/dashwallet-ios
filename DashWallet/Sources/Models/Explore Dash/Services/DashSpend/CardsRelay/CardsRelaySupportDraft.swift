//
//  CardsRelaySupportDraft.swift
//  DashWallet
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

import Foundation

/// The email to CardsRelay and DCG support about a CardsRelay purchase, refused or paid: what the wallet user sees and can edit
/// before sending.
/// It has no field for an address, a key or a credential.
struct CardsRelaySupportDraft: Equatable {
    /// CardsRelay's own address and DCG's: CardsRelay is who can find an order or lift a block.
    static let supportEmails = ["dash@support.cardsrelay.com", "support@dash.org"]
    /// Both as one text, for a wallet user to read or paste into an email's recipients.
    static let supportAddresses = supportEmails.joined(separator: ", ")

    /// `nil` when it is not known.
    let merchant: String?
    /// The card value in USD; `nil` when it is not known.
    let amount: Decimal?
    /// CardsRelay's code of the refusal, or on the card screen of the rejection or the last failed check;
    /// `nil` when there is none.
    let code: String?
    /// The paid order the card screen shows; `nil` for a refused purchase.
    var order: Order?

    struct Order: Equatable {
        /// `nil` while the app holds none.
        let id: String?
        let payment: Payment
        /// CardsRelay's order status; `nil` while it never answered.
        let status: String?

        enum Payment: Equatable {
            /// A Core payment, as a block explorer writes it.
            case transaction(String)
            /// Names the way of payment only: nothing about the shielded payment itself goes into an email.
            case shieldedBalance

            fileprivate var line: String {
                switch self {
                case .transaction(let txId): return "Payment transaction: \(txId)"
                case .shieldedBalance: return "Payment method: shielded balance"
                }
            }
        }
    }

    /// - Parameter email: the CardsRelay sign-in email; `nil` when it is not known.
    func url(email: String?, appVersion: String) -> URL? {
        var lines = ["Merchant: \(merchant ?? "unknown")", "Amount: \(amount.map { "\($0) USD" } ?? "unknown")"]
        if let order {
            lines += [
                "Order id: \(order.id ?? "unknown")",
                order.payment.line,
                "Order state: \(order.status ?? "unknown")",
                "Error code: \(code ?? "none")",
            ]
        } else {
            lines.append("Refusal code: \(code ?? "unknown")")
        }
        lines += ["App version: \(appVersion)", "CardsRelay sign-in email: \(email ?? "unknown")"]
        let body = lines.joined(separator: "\n")
        let title = order == nil ? "CardsRelay Issue: Order Refused" : "CardsRelay Issue: Gift Card Order"
        guard let subject = Self.encoded(title), let text = Self.encoded(body) else {
            return nil
        }
        return URL(string: "mailto:\(Self.supportEmails.joined(separator: ","))?subject=\(subject)&body=\(text)")
    }

    /// Everything but letters, digits and `-._~` is percent-encoded, so no «&», «+» or line break of a value ends it.
    private static func encoded(_ value: String) -> String? {
        value.addingPercentEncoding(withAllowedCharacters: CharacterSet(
            charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"))
    }
}

/// The «Purchase Failed» dialog of a CardsRelay purchase: its text, and Contact Support when the refusal offers it.
struct CardsRelayPurchaseDialog: Equatable {
    let text: String
    var support: CardsRelaySupportDraft?
    /// Whether Close reads the live merchant details again.
    var readsMerchantAgain = false
}
