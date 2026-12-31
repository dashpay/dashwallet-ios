//
//  GiftCardPurchaseKey.swift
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

/// What names one bought gift card: the transaction that paid it, or the order when it was paid from the shielded
/// balance, whose payment has no transaction id.
enum GiftCardPurchaseKey: Hashable {
    /// A Core payment, wire order.
    case transaction(Data)
    /// CardsRelay's order id.
    case shieldedOrder(String)
}

/// The merchant's icon of a purchase, as the header of the card screen and the history row read it.
enum GiftCardMerchantIcon {
    /// - Returns: `nil` for a merchant without an icon, whose saved address is empty.
    static func url(_ address: String?) -> URL? { address.flatMap(URL.init(string:)) }
}
