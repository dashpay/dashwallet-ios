//
//  CardsRelayPaymentMessage.swift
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

/// What the card screen says while there is no card: what the wallet knows of its own payment first, then what
/// CardsRelay said of the order. A paid order has the texts of `CardsRelayOrderState`. No text of an order that is not
/// known to be paid promises a card or offers to pay.
enum CardsRelayPaymentMessage {
    typealias Message = CardsRelayCardState.Message

    /// - Parameter order: CardsRelay's last known answer; a missing one is `.waiting`.
    static func message(payment: CardsRelayPaymentState, order: CardsRelayOrderState, takingLonger: Bool,
                        notice: CardsRelayOrderWatch.Condition?) -> Message {
        switch payment {
        case .paid: return paid(order, takingLonger: takingLonger, notice: notice)
        case .possiblyPaid:
            // Another account is told nothing CardsRelay said.
            return withSignIn(notice == .otherAccount ? checking : possiblyPaid(order), notice)
        case .notSent: return withSignIn(notSent, notice)
        }
    }

    /// The texts of an order that counts as paid, a Core one included.
    static func paid(_ order: CardsRelayOrderState, takingLonger: Bool,
                     notice: CardsRelayOrderWatch.Condition?) -> Message {
        let text = message(of: order, takingLonger: takingLonger)
        switch notice {
        case .otherAccount:
            return Message(title: String(localized: "This account doesn't have this purchase",
                                         comment: "DashSpend › Gift card details: heading shown when the signed-in CardsRelay account is not the one that bought this gift card."),
                           lines: [String(localized: "Sign in with the email you bought it with.",
                                          comment: "DashSpend › Gift card details: second line under the heading about another account. Sign in is a verb phrase; the email is the sign-in address of the account.")])
        case .signInRequired:
            let signIn = String(localized: "Sign in to CardsRelay on the merchant's screen to see your card.",
                                comment: "DashSpend › Gift card details: text shown when the user is signed out of CardsRelay. CardsRelay is a provider name; the merchant's screen is the screen of the store.")
            return Message(title: text.title, lines: text.lines + [signIn])
        case nil:
            return text
        }
    }

    private static func message(of order: CardsRelayOrderState, takingLonger: Bool = false) -> Message {
        Message(title: order.title, lines: [order.detail(takingLonger: takingLonger)].compactMap { $0 })
    }

    private static func possiblyPaid(_ order: CardsRelayOrderState) -> Message {
        switch order {
        case .waiting: return checking
        case .rejected:
            return Message(title: checking.title,
                           lines: checking.lines + [order.detail(takingLonger: false)].compactMap { $0 })
        // Expired and cancelled also say not to pay again. After the other three the order counts as paid, so they
        // are met only until the stored state is read again.
        case .expired, .cancelled, .underpaid, .refundPending, .refunded: return message(of: order)
        }
    }

    private static var checking: Message {
        Message(title: String(localized: "We're checking your payment",
                              comment: "DashSpend › Gift card details: heading shown while it is not known yet whether the payment for the gift card went through. We = the wallet app."),
                lines: [String(localized: "It's not clear yet whether it went through. Don't buy this card again.",
                               comment: "DashSpend › Gift card details: line under the heading about a payment that is being checked. It = the payment; to go through = to succeed.")])
    }

    private static var notSent: Message {
        Message(title: String(localized: "Your payment didn't go through",
                              comment: "DashSpend › Gift card details: heading shown when the payment for the gift card failed. To go through = to succeed."),
                lines: [String(localized: "The Dash stayed in your Shielded balance.",
                               comment: "DashSpend › Gift card details: line under the heading about a payment that failed. Shielded balance = the private balance it was made from.")])
    }

    private static func withSignIn(_ message: Message, _ notice: CardsRelayOrderWatch.Condition?) -> Message {
        let line: String
        switch notice {
        case nil: return message
        case .signInRequired?:
            line = String(localized: "Sign in to CardsRelay on the merchant's screen to check this order.",
                          comment: "DashSpend › Gift card details: last line when the user is signed out of CardsRelay, a provider. The merchant's screen = the screen of the store.")
        case .otherAccount?:
            line = String(localized: "This CardsRelay account doesn't have this order. Sign in with the email you used for it.",
                          comment: "DashSpend › Gift card details: last line when the signed-in account of CardsRelay, a provider, did not place the order. It = the order.")
        }
        return Message(title: message.title, lines: message.lines + [line])
    }
}
