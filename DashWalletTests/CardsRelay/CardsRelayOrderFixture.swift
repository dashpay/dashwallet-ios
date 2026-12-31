//
//  CardsRelayOrderFixture.swift
//  DashWalletTests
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

@testable import dashpay
import Foundation

extension CardsRelayOrder {
    /// An order as CardsRelay answers a read; each test overrides what it is about.
    static func fixture(id: String = "order-1", status: CardsRelayOrderStatus = .paid,
                        reason: CardsRelayOrderReason? = nil, refundAddress: String? = "yRefundAddressFixture",
                        cards: [CardsRelayCard]? = nil, refund: CardsRelayRefund? = nil) -> CardsRelayOrder {
        CardsRelayOrder(id: id, status: status, network: .core, reason: reason, paymentCryptoAmount: .init(text: "0.5"),
                        paymentCryptoCurrency: "DASH", paymentFiatAmount: .init(text: "25"),
                        paymentFiatCurrency: "USD", rate: .init(text: "50"), percentDiscount: .init(text: "5"),
                        savingsBasisPoints: 500, paymentURI: nil, shieldedPaymentURI: nil,
                        expiresAt: Date(timeIntervalSince1970: 1_800_000_900), refundAddress: refundAddress,
                        cards: cards, refund: refund, partialRefund: nil)
    }
}

extension CardsRelayCard {
    static func fixture(redeemType: CardsRelayRedeemType? = .barcode, number: String? = "1111-2222",
                        pin: String? = "0000", barcodeValue: String? = "1111222233334444",
                        barcodeFormat: CardsRelayBarcodeFormat? = .code128, redeemURL: String? = nil,
                        redeemURLChallenge: String? = nil) -> CardsRelayCard {
        CardsRelayCard(redeemType: redeemType, number: number, pin: pin, barcodeValue: barcodeValue,
                       barcodeFormat: barcodeFormat, barcodeURL: "https://mock.example/sample.png",
                       redeemURL: redeemURL, redeemURLChallenge: redeemURLChallenge)
    }
}

extension CardsRelayRefund {
    static func fixture(txId: String, amount: String = "0.5") -> CardsRelayRefund {
        CardsRelayRefund(txId: txId, cryptoAmount: .init(text: amount), address: "yRefundAddressFixture",
                         sentAt: Date(timeIntervalSince1970: 1_800_000_600))
    }
}
