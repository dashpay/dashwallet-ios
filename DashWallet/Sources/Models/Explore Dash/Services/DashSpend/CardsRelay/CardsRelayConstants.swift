//
//  CardsRelayConstants.swift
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
//

import Foundation

enum CardsRelayConstants {
    static let clientId = "dcg_ios"

    /// The explore `providerId` text that lists CardsRelay on a merchant, compared case-insensitively.
    /// TODO(cardsrelay-provider-id): confirm the text with MO-1193.
    static let exploreProviderId = "cardsrelay"

    /// CardsRelay's terms and conditions: a fixed address in the app, never one taken from the explore data.
    static let termsUrl = "https://cardsrelay.com/terms"

    /// CardsRelay's help page of one order.
    static func orderHelpUrl(orderId: String) -> URL? {
        guard !orderId.isEmpty else { return nil }
        var parts = URLComponents(string: "https://cardsrelay.com/order-help")
        parts?.queryItems = [URLQueryItem(name: "orderId", value: orderId)]
        // A server reads a bare «+» as a space.
        let query = parts?.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        parts?.percentEncodedQuery = query
        return parts?.url
    }

    /// Time limit for every call except a renewal send.
    static let ordinaryTimeout: TimeInterval = 60

    /// Time limit for one renewal send. `URLRequest.timeoutInterval` bounds the idle time between packets of one
    /// send, not the whole send, so 20 s is that per-send limit. The AC-07 deadline (the retry goes out within
    /// 60 s of the first send) is enforced by the coordinator's window check (`canPresentAgain`), not by this value.
    static let renewalTimeout: TimeInterval = 20

    /// The CardsRelay server of a network; `nil` where the wallet makes no CardsRelay call.
    static func baseURL(for network: WalletEnvironment.NetworkKind) -> URL? {
        switch network {
        case .testnet:
            return URL(string: "https://api-staging1.cardsrelay.com")
        case .mainnet:
            return URL(string: "https://api.cardsrelay.com")
        case .devnet, .local:
            return nil
        }
    }
}
