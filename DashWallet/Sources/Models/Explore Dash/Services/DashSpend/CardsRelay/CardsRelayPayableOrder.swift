//
//  CardsRelayPayableOrder.swift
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

/// An order of CardsRelay that may be paid: what the payment needs, taken from an answer that passed `check`.
struct CardsRelayPayableOrder: Equatable {
    let id: String
    let paymentAddress: String
    /// The exact amount to pay, in duffs.
    let amount: UInt64
    /// Not checked here: an order can expire while its price or the PIN is being answered.
    let expiresAt: Date

    /// Why an answer may not be paid. The names go to the log.
    enum Refusal: String, Error {
        case notAwaitingPayment
        case notInDash
        case noPaymentAddress
        case addressNotOnNetwork
        case noPositiveAmount
        case twoAmounts
        case unpayableLink
        case noRefundAddress
        case otherRefundAddress
        case unusableId
    }

    /// - Parameters:
    ///   - sentRefundAddress: the refund address the order was placed with.
    ///   - network: the network the order was placed for.
    static func check(_ order: CardsRelayOrder, sentRefundAddress: String,
                      network: WalletEnvironment.NetworkKind) -> Result<CardsRelayPayableOrder, Refusal> {
        // The order is saved and read back by its id.
        guard CardsRelayAPI.isResourceId(order.id) else { return .failure(.unusableId) }
        switch order.status {
        case .unpaid: break
        case .paid, .fulfilled, .rejected, .unrecognised: return .failure(.notAwaitingPayment)
        }
        guard order.paymentCryptoCurrency == "DASH" else { return .failure(.notInDash) }

        guard let link = order.paymentURI, let uri = BIP70URI(link), uri.scheme == "dash",
              let address = uri.address else {
            return .failure(.noPaymentAddress)
        }
        guard ScriptAddressCodec.scriptPubKey(forAddress: address,
                                              network: PaymentNetworkResolver.token(for: network)) != nil else {
            return .failure(.addressNotOnNetwork)
        }

        guard let dash = GiftCardPaymentGuard.dashAmount(fromQuotedString: order.paymentCryptoAmount.text),
              let amount = GiftCardPaymentGuard.duffs(fromDashAmount: dash) else {
            return .failure(.noPositiveAmount)
        }
        // The link may name no amount; an amount it names is the only one and reads like the quote, to the duff.
        guard uri.amountTexts.count <= 1, uri.amountTexts.allSatisfy({
            GiftCardPaymentGuard.dashAmount(fromQuotedString: $0).flatMap(GiftCardPaymentGuard.duffs) == amount
        }) else {
            return .failure(.twoAmounts)
        }
        // The one judgement of a link's terms every reader that pays one makes (`BIP70URI.amountSource`). This reader
        // pays the link's own address, fetches no payment request and calls no app back, so a link that asks for a
        // request, a callback (`req-sender`) or a requirement the wallet cannot meet is not paid.
        guard uri.amountSource == .link, uri.paymentRequestCount == 0, !uri.hasUnsupportedRequirement,
              !uri.requiredFields.contains("sender") else {
            return .failure(.unpayableLink)
        }

        guard let refundAddress = order.refundAddress else { return .failure(.noRefundAddress) }
        guard refundAddress == sentRefundAddress else { return .failure(.otherRefundAddress) }

        return .success(CardsRelayPayableOrder(id: order.id, paymentAddress: address, amount: amount,
                                               expiresAt: order.expiresAt))
    }
}

/// The payment address is never logged.
extension CardsRelayPayableOrder: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    var description: String {
        "CardsRelayPayableOrder(id: \(CardsRelayLog.clean(id)), amount: \(amount), payment address hidden)"
    }

    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: ["id": CardsRelayLog.clean(id), "amount": amount]) }
}
