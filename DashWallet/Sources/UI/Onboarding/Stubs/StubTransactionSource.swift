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

import Foundation

/// The numbers the onboarding carousel's demo wallet shows. There is no
/// wallet and often no exchange rate yet when the carousel plays, so the demo
/// carries its own: a balance split between Dash Wallet and Shielded, and a
/// fixed US dollar price for every fiat amount it shows.
enum OnboardingDemoFixtures {
    /// Demo price of one DASH, in US dollars.
    static let usdPerDash: Decimal = 30
    static let fiatCurrencyCode = "USD"

    /// Dash Wallet: 8.2 DASH.
    static let coreDuffs: UInt64 = 820_000_000
    /// Shielded: 4.3 DASH.
    static let shieldedDuffs: UInt64 = 430_000_000

    /// The Pay with Ease page: 2.5 DASH typed on the Send screen, to a
    /// shielded address. The address is display-only: the demo never parses
    /// or pays it.
    static let sendAmountText = "2.5"
    static let sendShieldedAddress =
        "dash1z8qf3hd2v0m6kx4w7n9c5yt2lr8gj6ue3pa4s0d7k9mh2xq5vw3nf6rc8tz4yb2lj7e"

    /// A duff amount in US dollars at the demo price, signed when asked.
    static func usdString(duffs: Int64, signed: Bool = false) -> String {
        let dash = Decimal(duffs) / 100_000_000
        let usd = dash * usdPerDash
        let formatter = NumberFormatter.fiatFormatter(currencyCode: fiatCurrencyCode)
        let text = formatter.string(from: abs(usd) as NSDecimalNumber) ?? ""
        guard signed, duffs != 0 else { return text }
        return (duffs < 0 ? "-" : "+") + text
    }
}

/// Fabricated transactions for the pre-wallet onboarding demo. Pure synthetic
/// `.sdk`-shaped wrappers — no DashSync objects, no persisted rows. Amounts,
/// directions and date spacing mirror the legacy `DWTransactionStub` fixture.
class StubTransactionSource: TransactionSource {
    /// Fixtures — nothing here reacts to the wallet, so a view model built on
    /// this must not wire itself to live notifications.
    var isLiveWalletSource: Bool { false }

    /// (duffs, isSent) fixture rows, newest first.
    private static let fixtures: [(amount: Int64, sent: Bool)] = [
        (314_000_000, true),    // 3.14 sent
        (271_000_000, false),   // 2.71 received
        (161_800_000, true),    // 1.618 sent
        (4_404_800_000, false), // 44.048 received
    ]

    var allTransactions: Array<Transaction> {
        Self.fixtures.enumerated().map { index, fixture in
            Transaction(
                syntheticTxid: Data((0..<32).map { _ in UInt8.random(in: .min ... .max) }),
                directionRaw: fixture.sent ? 1 : 0,
                netAmount: fixture.sent ? -fixture.amount : fixture.amount,
                fee: nil,
                contextRaw: 3, // chainLocked — demo rows render as settled
                date: Date(timeIntervalSinceNow: -Double(index) * 100_000),
                fixedFiatAmount: OnboardingDemoFixtures.usdString(duffs: fixture.amount)
            )
        }
    }
}
