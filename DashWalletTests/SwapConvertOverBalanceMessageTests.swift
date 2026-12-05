//
//  SwapConvertOverBalanceMessageTests.swift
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
//

import XCTest
@testable import dashpay

/// The Dash DEX amount screen's message for an amount above the spendable balance.
@MainActor
final class SwapConvertOverBalanceMessageTests: XCTestCase {

    func testNothingToSpendGivesTheReason() {
        var askedForMaximum = false
        let message = SwapConvertViewModel.overBalanceMessage(
            availableDuffs: 0,
            zeroReason: { "Your Core balance is empty." },
            maximum: {
                askedForMaximum = true
                return "Max 0 DASH"
            })
        XCTAssertEqual(message, "Your Core balance is empty.")
        XCTAssertFalse(askedForMaximum)
    }

    func testABalanceKeepsTheShortMaximum() {
        let message = SwapConvertViewModel.overBalanceMessage(
            availableDuffs: 1,
            zeroReason: { XCTFail("A balance has no zero reason"); return "" },
            maximum: { "Max 0.00000001 DASH" })
        XCTAssertEqual(message, "Max 0.00000001 DASH")
    }

    /// A fiat or coin maximum written as zero is replaced by the DASH maximum.
    func testAnAmountWrittenAsZeroShowsNoAmount() {
        for text in ["0", "0.00000", "$0.00", "0,00 UAH", "UAH 0.00", "Fetching rates…", "٠٫٠٠"] {
            XCTAssertTrue(SwapConvertViewModel.showsNoAmount(text), text)
        }
        for text in ["0.00001", "$0.01", "1", "0,10 UAH", "٠٫١"] {
            XCTAssertFalse(SwapConvertViewModel.showsNoAmount(text), text)
        }
    }

    /// A change of funds re-checks only an amount above the old funds, and leaves it to a debounced
    /// input request that is still to come, so one input gets one quote request.
    func testAChangeOfFundsRequestsAQuoteOnlyWithoutAPendingInputRequest() {
        XCTAssertTrue(SwapConvertViewModel.spendableFundsChangeRequestsQuote(isOverBalance: true, isInputQuotePending: false))
        XCTAssertFalse(SwapConvertViewModel.spendableFundsChangeRequestsQuote(isOverBalance: true, isInputQuotePending: true))
        XCTAssertFalse(SwapConvertViewModel.spendableFundsChangeRequestsQuote(isOverBalance: false, isInputQuotePending: false))
        XCTAssertFalse(SwapConvertViewModel.spendableFundsChangeRequestsQuote(isOverBalance: false, isInputQuotePending: true))
    }
}
