//
//  CardsRelayOrderRead.swift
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

/// A transaction id as CardsRelay writes it, the reverse of the wallet's wire order.
enum CardsRelayTransactionId {
    /// `nil` unless the text is 64 hexadecimal characters.
    static func wire(of text: String) -> Data? {
        let digits = text.utf8.compactMap { Character(UnicodeScalar($0)).hexDigitValue }
        guard text.utf8.count == 64, digits.count == 64 else { return nil }
        let bytes = stride(from: 0, to: 64, by: 2).map { UInt8(digits[$0] << 4 | digits[$0 + 1]) }
        return Data(bytes.reversed())
    }

    static func text(of wire: Data) -> String {
        wire.reversed().map { String(format: "%02x", $0) }.joined()
    }
}

struct CardsRelayStoredCard: Codable, Equatable {
    let redeemType: String?
    let number: String?
    let pin: String?
    let barcodeValue: String?
    let barcodeFormat: String?
    let redeemUrl: String?
    let redeemUrlChallenge: String?
}

extension CardsRelayStoredCard {
    /// `barcodeUrl` is a sample picture and is not kept.
    init(_ card: CardsRelayCard) {
        self.init(redeemType: card.redeemType?.wire, number: card.number, pin: card.pin,
                  barcodeValue: card.barcodeValue, barcodeFormat: card.barcodeFormat?.wire,
                  redeemUrl: card.redeemURL, redeemUrlChallenge: card.redeemURLChallenge)
    }
}

extension CardsRelayStoredCard {
    /// Whether it carries anything the wallet user could redeem; an entry with none of these is no card yet.
    var hasSomethingToRedeem: Bool {
        [number, pin, barcodeValue, redeemUrl, redeemUrlChallenge].contains { $0?.isEmpty == false }
    }
}

extension CardsRelayStoredCard: CardsRelaySecretHolder {}

/// The wallet transaction named as an order's refund.
struct CardsRelayRefundLabel: Equatable {
    enum Basis: String {
        case txid, fit
    }

    /// Wire order.
    let txId: Data
    let basis: Basis
}

/// What CardsRelay answered about one purchase.
struct CardsRelayOrderRead: Equatable {
    /// The Core payment, wire order; `nil` for a shielded order.
    let txId: Data?
    let orderId: String
    let walletId: Data
    let network: WalletEnvironment.NetworkKind
    let status: String
    let reason: String?
    var stateReadAt: Date
    /// Empty until a card was received.
    let cards: [CardsRelayStoredCard]
    let cardsReceivedAt: Date?
    let refundTxId: String?
    let refundAmount: String?
    let refundSentAt: Date?
    let refundLabel: CardsRelayRefundLabel?
}

extension CardsRelayOrderRead {
    var purchase: GiftCardPurchaseKey { txId.map(GiftCardPurchaseKey.transaction) ?? .shieldedOrder(orderId) }
}

extension CardsRelayOrderRead: CardsRelaySecretHolder {}
