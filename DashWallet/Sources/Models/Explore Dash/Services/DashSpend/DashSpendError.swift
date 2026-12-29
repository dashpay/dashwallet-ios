//  
//  Created by Andrei Ashikhmin
//  Copyright © 2025 Dash Core Group. All rights reserved.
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

enum DashSpendError: Error, LocalizedError {
    case networkError
    case parsingError
    case invalidCode
    case invalidCredentials
    case unauthorized
    case tokenRefreshFailed
    case insufficientFunds
    case invalidMerchant
    case invalidAmount
    case merchantUnavailable
    case transactionRejected
    case purchaseLimitExceeded
    /// The amount is above what the buyer may still spend with the provider.
    case purchaseAllowanceExceeded
    /// The provider no longer offers the discount the price was built from.
    case discountChanged
    /// The provider refused because of too many requests or code attempts.
    case tooManyRequests
    case serverError
    case customError(String)
    case unknown
    case paymentProcessingError(String)
    case previousSwapPending
    case swapAwaitingInstantLock
    case authenticationCancelled
    /// A gift card purchase that ended with nothing sent and nothing to tell the buyer: a
    /// higher price was declined, the purchase screen went away before the payment was
    /// authorized, or the start was a repeat of a purchase already running or of a sheet
    /// already cancelled.
    case purchaseCancelled
    /// The Dash payment was broadcast but the network returned no acceptance verdict in time.
    /// The order is NOT lost: the gift card is recorded against `txIdWire` so the details
    /// poller can pick it up once the provider fulfils it. CTX also holds the signed
    /// transaction; for PiggyCards the wallet keeps trying to broadcast while it is open.
    case paymentStatusUnknown(txIdWire: Data, reason: String)
    /// CTX never acknowledged the payment, so it is unknown whether the order was received at
    /// all. The purchase is still recorded against `txIdWire`: if CTX did receive the signed
    /// transaction it broadcasts it and fulfils the order, and the card must not be lost.
    case paymentNotAcknowledged(txIdWire: Data, reason: String)
    /// The CardsRelay session ended before the purchase was paid: the screen closes and the merchant details say so.
    case cardsRelaySessionEnded
    /// A CardsRelay purchase that ended with nothing sent, with what the wallet user is told.
    case cardsRelayPurchaseFailed(CardsRelayPurchaseDialog)

    var errorDescription: String? {
        switch self {
        case .networkError:
            return String(localized: "Network error. Please check your connection and try again.",
                comment: "DashSpend (gift cards): error when the gift card service could not be reached because of a network problem.")
        case .parsingError:
            return String(localized: "Error processing server response. Please try again later.",
                comment: "DashSpend: error message when the gift card provider's server answer could not be read.")
        case .invalidCode:
            return String(localized: "Invalid verification code. Please try again.", comment: "DashSpend › Log in: error message when the one-time code from the email is wrong.")
        case .invalidCredentials:
            return String(localized: "Invalid email or password.", comment: "DashSpend › Log in: error message when the gift card provider rejects the sign-in details.")
        case .unauthorized:
            return String(localized: "Please sign in to your DashSpend account.",
                comment: "DashSpend: error message when the user is not signed in to the gift card provider. DashSpend is a feature name.")
        case .tokenRefreshFailed:
            return String(localized: "Your session expired", comment: "DashSpend: error message or dialog title when the sign-in to the gift card provider is no longer valid.")
        case .insufficientFunds:
            return String(localized: "You do not have sufficient funds to complete this transaction",
                comment: "DashSpend: error message when the wallet balance is too low to pay for the gift card.")
        case .invalidMerchant:
            return String(localized: "This merchant is currently unavailable.", comment: "DashSpend: error message when the gift card provider does not accept this store.")
        case .invalidAmount:
            return String(localized: "Invalid amount. Please check merchant limits.",
                comment: "DashSpend: error message when the gift card amount is outside the store's minimum and maximum.")
        case .merchantUnavailable:
            return String(localized: "This merchant is currently unavailable. Please try again later or choose a different merchant.",
                comment: "DashSpend: error message when the store's gift cards cannot be bought right now.")
        case .transactionRejected:
            return String(localized: "Your transaction was rejected. Please try again or contact support if the problem persists.",
                comment: "DashSpend: error message when the gift card provider refused the payment.")
        case .purchaseLimitExceeded:
            return String(localized: "The purchase limits for this merchant have changed. Please contact CTX Support for more information.",
                comment: "DashSpend: error message when the store's amount limits changed. CTX is the name of a gift card provider.")
        case .purchaseAllowanceExceeded:
            return String(localized: "This amount is above your remaining purchase limit with CTX. Please choose a smaller amount or contact CTX Support.",
                comment: "DashSpend: error message when the gift card amount is above what the buyer may still spend with the provider. CTX is the name of a gift card provider.")
        case .discountChanged:
            return String(localized: "The discount for this merchant has changed. Please try again.",
                comment: "DashSpend: error message when the gift card provider no longer offers the discount the price was based on.")
        case .tooManyRequests:
            return String(localized: "Too many attempts. Please wait a few minutes and try again.",
                comment: "DashSpend: error message when the gift card provider refused because of too many requests or verification code attempts.")
        case .serverError:
            return String(localized: "Server error occurred. Please try again later.", comment: "DashSpend: error message when the gift card provider's server failed.")
        case .customError(let message):
            return message
        case .unknown:
            return String(localized: "An unknown error occurred. Please try again later.", comment: "DashSpend: error message for a failure with no known cause.")
        case .paymentNotAcknowledged:
            return String(
                localized: "We could not confirm this purchase with CTX. If the payment went through, the gift card will appear in your transaction list shortly — please check there before buying again.",
                comment: "DashSpend: error message when the provider did not confirm a sent payment. CTX is the name of a gift card provider."
            )
        case .paymentStatusUnknown:
            return String(
                localized: "Your payment was sent, but the network has not confirmed it yet. Your gift card will appear as soon as it is confirmed.",
                comment: "DashSpend: message when the Dash payment for a gift card is sent but not yet confirmed by the Dash network."
            )
        case .paymentProcessingError(let details):
            return String(localized: "Payment processing error: \(details)",
                comment: "DashSpend: error message when paying for a gift card failed. %@ = the reason, a short English or translated error text.")
        case .previousSwapPending:
            return String(
                localized: "A previous Dash conversion is still confirming. Please wait for it to confirm (about 2–5 minutes) before starting a new one.",
                comment: "Dash DEX swap: error message when the user starts a swap while the previous one is still being confirmed by the network."
            )
        case .swapAwaitingInstantLock:
            return String(
                localized: "Your previous swap is still locking in. Please wait a few seconds before starting another one.",
                comment: "Dash DEX swap: error message when the previous swap's Dash payment is not yet locked by the network (InstantSend). Locking in = getting final."
            )
        case .authenticationCancelled:
            return String(localized: "Authentication cancelled", comment: "DashSpend and Dash DEX: error when the user cancelled the PIN or biometric check before paying.")
        case .cardsRelaySessionEnded:
            return Self.tokenRefreshFailed.errorDescription
        case .cardsRelayPurchaseFailed(let dialog):
            return dialog.text
        case .purchaseCancelled:
            // Never shown: the buyer declined, left the screen, or tapped Confirm twice.
            return nil
        }
    }
}
