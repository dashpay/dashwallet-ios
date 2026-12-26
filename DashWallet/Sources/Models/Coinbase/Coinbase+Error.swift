//
//  Created by tkhp
//  Copyright © 2022 Dash Core Group. All rights reserved.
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

extension Coinbase {
    /// A type representing an error value that can be thrown by Coinbase
    ///
    /// `Coinbase.Error` is the error type returned/throwned by Coinbase. It encompasses a few different types of errors, each with
    /// their own associated reasons.
    enum Error: Swift.Error, LocalizedError {
        enum GeneralFailureReason: LocalizedError {
            case noActiveUser
            case revokedToken
            case noPaymentMethods
            case noCashAccount
            case rateNotFound
            case depositFailed

            var errorDescription: String? {
                switch self {
                case .noActiveUser:
                    return String(localized: "No active user", comment: "Coinbase: error message when no Coinbase account is signed in.")
                case .revokedToken:
                    return String(localized: "For your security, you have been signed out.",
                        comment: "Coinbase: error message when Coinbase ended the session; the user has to link the account again.")
                case .noPaymentMethods:
                    return String(localized: "Please add a payment method on Coinbase",
                        comment: "Coinbase › Buy Dash: alert message when the Coinbase account has no payment method.")
                case .noCashAccount:
                    return String(localized: "No cash account found",
                        comment: "Coinbase: error message when the Coinbase account has no account for money such as dollars or euros.")
                case .rateNotFound:
                    return String(localized: "Could not find exchange rate.", comment: "Coinbase: error message when the exchange rate needed for the order is not available.")
                case .depositFailed:
                    return String(localized: "Couldn't complete the transfer", comment: "Coinbase › Transfer Dash: error when moving Dash from Coinbase to the wallet failed.")
                }
            }
            
            var failureReason: String? {
                switch self {
                case .noPaymentMethods:
                    return String(localized: "No payment methods found", comment: "Coinbase › Buy Dash: title of the alert shown when the Coinbase account has no payment method.")
                default:
                    return ""
                }
            }
            
            var recoverySuggestion: String? {
                switch self {
                case .noPaymentMethods:
                    return String(localized: "Add", comment: "Coinbase › Buy Dash: button in the 'no payment method' alert, a verb: add a payment method in Coinbase.")
                default:
                    return ""
                }
            }
        }

        enum AuthFailureReason: LocalizedError {
            case failedToStartAuthSession
            case failedToRetrieveCode

            var errorDescription: String? {
                switch self {
                case .failedToStartAuthSession:
                    return String(localized: "Failed to start auth session", comment: "Coinbase: error message when the Coinbase sign-in page could not be opened.")
                case .failedToRetrieveCode:
                    return String(localized: "oAuth failed", comment: "Coinbase: error message when signing in to Coinbase failed. OAuth is the name of a sign-in method.")
                }
            }
        }

        enum TransactionFailureReason: LocalizedError, Identifiable, Equatable {
            static func == (lhs: Coinbase.Error.TransactionFailureReason, rhs: Coinbase.Error.TransactionFailureReason) -> Bool {
                lhs.id == rhs.id
            }

            var id: Int {
                switch self {
                case .failedToObtainNewAddress:
                    return 0
                case .twoFactorRequired:
                    return 1
                case .invalidVerificationCode:
                    return 2
                case .notEnoughFunds:
                    return 3
                case .enteredAmountTooLow:
                    return 4
                case .limitExceded:
                    return 5
                case .unknown:
                    return 6
                case .message:
                    return 7
                case .invalidAmount:
                    return 8
                }
            }

            case invalidAmount
            case failedToObtainNewAddress
            case twoFactorRequired(idem: UUID)
            case invalidVerificationCode
            case notEnoughFunds
            case enteredAmountTooLow(minimumAmount: String)
            case limitExceded
            case unknown(any Swift.Error)
            case message(String)

            var errorDescription: String? {
                switch self {
                case .invalidAmount:
                    let amountString = CoreTxConstants.minOutputAmount.formattedDashAmount
                    return String(localized: "Dash payments can't be less than \(amountString)",
                        comment: "Coinbase › Transfer Dash: error, the amount is below the smallest amount the network accepts. %@ = that minimum with the Dash sign.")
                case .failedToObtainNewAddress:
                    return String(localized: "There was an error while obtaining new address",
                        comment: "Coinbase: error message when the wallet address to receive the Dash could not be obtained.")
                case .twoFactorRequired:
                    return String(localized: "Two factor auth required", comment: "Coinbase: error message when Coinbase asks for a two-factor authentication code.")
                case .invalidVerificationCode:
                    return String(localized: "The code is incorrect. Please check and try again!",
                        comment: "Coinbase › Two-factor code screen: error shown when the entered code is wrong.")
                case .notEnoughFunds:
                    return String(localized: "Insufficient funds", comment: "Coinbase › Transfer Dash: error when the Coinbase account has too little money for the amount.")
                case .enteredAmountTooLow(let minAmount):
                    return String(localized: "The minimum amount you can send is \(minAmount)",
                        comment: "Coinbase › Transfer Dash: error message when the amount is too small. %@ = a Dash amount with its currency code (e.g. DASH 0.1).")
                case .limitExceded:
                    return String(localized: "You exceeded the authorization limit on Coinbase.",
                        comment: "Coinbase: error message when the amount is over the limit allowed for this wallet's access to Coinbase. Limit = the largest amount allowed.")
                case .unknown:
                    return String(localized: "There was an error, please try again later",
                        comment: "Coinbase: general error message when a Coinbase request failed for an unknown reason.")
                case .message(let msg):
                    return msg
                }
            }
        }

        case userSessionRevoked
        case general(GeneralFailureReason)
        case authFailed(AuthFailureReason)
        case transactionFailed(TransactionFailureReason)
        case unknownError

        var errorDescription: String? {
            switch self {
            case .userSessionRevoked:
                return String(localized: "For your security, you have been signed out.",
                    comment: "Coinbase: error message when Coinbase ended the session; the user has to link the account again.")
            case .general(let r):
                return r.localizedDescription
            case .authFailed(let r):
                return r.localizedDescription
            case .transactionFailed(let r):
                return r.localizedDescription
            case .unknownError:
                return String(localized: "Unknown", comment: "Shown when a value is not known (a status, a date, a network name, an error type). Adjective.")
            }
        }
    }
}
