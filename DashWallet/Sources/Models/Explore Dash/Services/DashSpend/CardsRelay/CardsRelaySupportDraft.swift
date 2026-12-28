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

/// The email to DCG support about an order CardsRelay refused: what the wallet user sees and can edit before sending.
/// It has no field for an address, a key or a credential.
struct CardsRelaySupportDraft: Equatable {
    static let supportEmail = "support@dash.org"

    let merchant: String
    /// The card value in USD.
    let amount: Decimal
    /// CardsRelay's code of the refusal; `nil` when it sent none.
    let code: String?

    /// - Parameter email: the CardsRelay sign-in email; `nil` when it is not known.
    func url(email: String?, appVersion: String) -> URL? {
        let body = [
            "Merchant: \(merchant)",
            "Amount: \(amount) USD",
            "Refusal code: \(code ?? "unknown")",
            "App version: \(appVersion)",
            "CardsRelay sign-in email: \(email ?? "unknown")",
        ].joined(separator: "\n")
        guard let subject = Self.encoded("CardsRelay Issue: Order Refused"), let text = Self.encoded(body) else {
            return nil
        }
        return URL(string: "mailto:\(Self.supportEmail)?subject=\(subject)&body=\(text)")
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
