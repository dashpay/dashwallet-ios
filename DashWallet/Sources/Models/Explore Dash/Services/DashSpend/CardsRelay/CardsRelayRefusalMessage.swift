//
//  CardsRelayRefusalMessage.swift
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

/// What the wallet user reads when CardsRelay refuses the order: the wallet's own text, never CardsRelay's.
struct CardsRelayRefusalMessage: Equatable {
    let text: String
    /// Whether Contact Support is offered beside Close.
    var offersSupport = false
    /// Whether Close reads the live merchant details again: what can be bought has changed.
    var readsMerchantAgain = false

    // One arm per case, no wildcard: a new error must decide. The complexity is the case count.
    /// `nil` for an error that is no refusal of CardsRelay (an unknown order, an ended session, a failure before the
    /// send): the purchase explains those itself.
    init?(_ error: CardsRelayError) { // swiftlint:disable:this cyclomatic_complexity
        if error.kind == .signInAgain { return nil }
        switch error {
        case .orderRefused:
            self.init(text: String(
                localized: "CardsRelay declined this order. Nothing was sent. Please contact support.",
                comment: "DashSpend › Buy gift card screen: error text when CardsRelay refused the order. CardsRelay = the gift card provider."), offersSupport: true)
        case .unpaidOrdersPaused(let retryAfter):
            self.init(text: Self.pausedText(retryAfter: retryAfter), offersSupport: true)
        case .dailyLimitReached:
            self.init(text: String(localized: "You've reached today's limit. Please try again tomorrow.",
                                   comment: "DashSpend › Buy gift card screen: error text when the daily purchase limit of the gift card provider is reached."), offersSupport: true)
        case .outOfStock:
            self.init(text: String(localized: "This amount is sold out. Please choose another amount or provider.",
                                   comment: "DashSpend › Buy gift card screen: error text when the chosen gift card amount is sold out."), readsMerchantAgain: true)
        case let .amountBelowLimit(_, min, max), let .amountAboveLimit(_, min, max):
            self.init(text: Self.limitsText(min: min, max: max), readsMerchantAgain: true)
        case .denominationNotOffered:
            self.init(text: Self.limitsText(min: nil, max: nil), readsMerchantAgain: true)
        case .merchantDisabled, .merchantNotFound:
            self.init(text: String(
                localized: "This merchant can't be bought from right now. Please choose another provider.",
                comment: "DashSpend › Buy gift card screen: error text when the gift card provider has turned the merchant off."))
        case .cryptoUnavailable:
            self.init(text: String(localized: "Dash payments are temporarily unavailable. Please try again later.",
                                   comment: "DashSpend › Buy gift card screen: error text when the gift card provider cannot take Dash payments for now."))
        case .rateLimited(let retryAfter):
            let time = DashSpendUserAuthViewModel.countdownText(seconds: retryAfter)
            self.init(text: String(localized: "Too many requests. Try again in \(time).",
                                   comment: "DashSpend › Buy gift card screen: error text when the gift card provider asks the user to wait. %@ = the time left as m:ss or h:mm:ss."))
        case .invalidInput, .quantityAboveLimit, .mixedCartNotSupported, .clientUnknown, .methodNotAllowed,
             .payloadTooLarge, .regionNotAllowed, .orderNotFound, .endpointNotFound, .codeInvalid, .codeExpired,
             .tooManyAttempts, .unrecognised, .shieldedPaymentsUnavailable:
            self.init(text: WalletSendService.notSentNotice, offersSupport: true)
        case .orderMayExist, .authInvalid, .noSession, .renewalAbandoned, .connectionFailed, .serviceUnavailable,
             .stillProcessing, .sessionStoreFailed, .idempotencyConflict, .notAvailableOnNetwork, .unexpectedResponse:
            return nil
        }
    }

    private init(text: String, offersSupport: Bool = false, readsMerchantAgain: Bool = false) {
        self.text = text
        self.offersSupport = offersSupport
        self.readsMerchantAgain = readsMerchantAgain
    }

    private static func pausedText(retryAfter: Int?) -> String {
        // CardsRelay's block lasts 24 hours: a longer wait is no wait to show.
        guard let retryAfter, (1 ... 86_400).contains(retryAfter) else {
            return String(
                localized:
                "New CardsRelay orders are paused because earlier ones were not paid. Please contact support.",
                comment: "DashSpend › Buy gift card screen: error text when CardsRelay pauses new orders because earlier ones were not paid. CardsRelay = the gift card provider.")
        }
        let time = DashSpendUserAuthViewModel.countdownText(seconds: retryAfter)
        return String(
            localized: """
            New CardsRelay orders are paused because earlier ones were not paid. Try again in \(time) or contact \
            support.
            """,
            comment: """
            DashSpend › Buy gift card screen: error text when CardsRelay pauses new orders because earlier ones were \
            not paid and says for how long. CardsRelay = the gift card provider. %@ = the time left as m:ss or h:mm:ss.
            """)
    }

    /// Four whole sentences, one per set of limits CardsRelay names.
    private static func limitsText(min: CardsRelayAmount?, max: CardsRelayAmount?) -> String {
        switch (min.flatMap(dollars), max.flatMap(dollars)) {
        case let (min?, max?):
            return String(
                localized: "This amount can't be bought right now. Please choose an amount from \(min) to \(max).",
                comment: "DashSpend › Buy gift card screen: error text when the chosen amount is outside the limits. The first %@ = the smallest allowed amount with its currency sign, the second %@ = the largest allowed amount with its currency sign.")
        case (let min?, nil):
            return String(localized: "This amount can't be bought right now. The minimum is \(min).",
                          comment: "DashSpend › Buy gift card screen: error text when the chosen amount is below the limit. %@ = the smallest allowed amount with its currency sign.")
        case (nil, let max?):
            return String(localized: "This amount can't be bought right now. The maximum is \(max).",
                          comment: "DashSpend › Buy gift card screen: error text when the chosen amount is above the limit. %@ = the largest allowed amount with its currency sign.")
        case (nil, nil):
            return String(localized: "This amount can't be bought right now. Please choose another amount.",
                          comment: "DashSpend › Buy gift card screen: error text when the chosen amount cannot be bought and the provider names no limits.")
        }
    }

    /// `nil` for a limit that is no positive number: it counts as not named.
    private static func dollars(_ amount: CardsRelayAmount) -> String? {
        guard let value = amount.decimal, value > 0 else { return nil }
        let formatter = NumberFormatter.fiatFormatter(currencyCode: kDefaultCurrencyCode)
        var whole = Decimal()
        var exact = value
        NSDecimalRound(&whole, &exact, 0, .plain)
        if whole == value { formatter.maximumFractionDigits = 0 }
        return formatter.string(from: NSDecimalNumber(decimal: value))
    }
}
