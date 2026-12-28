//
//  CardsRelayPurchaseLogTests.swift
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
import XCTest

/// One line per step of a purchase (AC-19): what it says, at which level, and that nothing private is in it.
final class CardsRelayPurchaseLogTests: XCTestCase {
    private typealias Log = CardsRelayPurchaseLog

    private let txId = Data([UInt8](0 ..< 32))
    private var shownTxId: String { txId.reversed().map { String(format: "%02x", $0) }.joined() }

    private func assertLine(_ step: Log.Step, _ expected: String, _ level: Log.Level,
                            file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(Log.line(for: step), expected, file: file, line: line)
        XCTAssertEqual(Log.level(of: step), level, file: file, line: line)
    }

    private var prices: Log.Prices {
        Log.Prices(quotedFiat: CardsRelayAmount(text: "23.69"), shownFiat: Decimal(string: "23.70")!,
                   quotedDuffs: 61_590_000, shownDuffs: 61_616_000)
    }

    func testStepsThatWentWell() {
        assertLine(.confirmTapped, "purchase=confirmTapped", .info)
        assertLine(.orderPlaced(order: "order-1", prices),
                   "purchase=orderPlaced order=order-1 quotedUSD=23.69 shownUSD=23.7 "
                       + "quotedDuffs=61590000 shownDuffs=61616000",
                   .info)
        assertLine(.repeated, "purchase=repeated", .info)
        assertLine(.priceAccepted(order: "order-1"), "purchase=priceAccepted order=order-1", .info)
        assertLine(.priceDeclined(order: "order-1"), "purchase=priceDeclined order=order-1", .info)
        assertLine(.saved(order: "order-1"), "purchase=saved order=order-1", .info)
        assertLine(.pinAsked(order: "order-1"), "purchase=pinAsked order=order-1", .info)
        assertLine(.paid(order: "order-1", txId: txId), "purchase=paid order=order-1 tx=\(shownTxId)", .info)
        assertLine(.linked(order: "order-1", txId: txId), "purchase=linked order=order-1 tx=\(shownTxId)", .info)
        assertLine(.removed(order: "order-1"), "purchase=removed order=order-1", .info)
    }

    func testStepsThatFailed() {
        assertLine(.refused(.outOfStock(inputs: [], available: nil)), "purchase=refused code=OUT_OF_STOCK", .error)
        assertLine(.orderUnknown(.connectionFailed), "purchase=orderUnknown code=none", .error)
        assertLine(.orderUnknown(.idempotencyConflict), "purchase=orderUnknown code=IDEMPOTENCY_CONFLICT", .error)
        assertLine(.outcomeUnknown(order: "order-1", txId: txId),
                   "purchase=outcomeUnknown order=order-1 tx=\(shownTxId)", .error)
        for (origin, level) in [(Log.Origin.purchase, Log.Level.error), (.background, .warning)] {
            assertLine(.storageFailed(order: "order-1", .markPaid, origin),
                       "purchase=storageFailed order=order-1 action=markPaid", level)
        }
    }

    func testARefusedRefundAddressIsAWalletError() {
        assertLine(.refused(.invalidInput(inputs: ["refundAddress"])),
                   "purchase=refused code=VALIDATION_ERROR walletError=refundAddress", .error)
        assertLine(.refused(.invalidInput(inputs: ["quantity"])), "purchase=refused code=VALIDATION_ERROR", .error)
    }

    func testEveryReasonToStopNamesItselfAtItsLevel() {
        let failures: [(Log.StopReason, String)] = [
            (.offline, "offline"), (.restoring, "restoring"), (.insufficientFunds, "insufficientFunds"),
            (.sessionEnded, "sessionEnded"), (.noRefundAddress, "noRefundAddress"), (.walletChanged, "walletChanged"),
            (.orderNotSent, "orderNotSent"),
            (.sessionNotRead, "sessionNotRead"), (.staleRate, "staleRate"),
            (.merchantNotRead, "merchantNotRead"),
            (.quoteNotCovered, "quoteNotCovered"), (.quoteExpired, "quoteExpired"),
            (.notSaved, "notSaved"), (.txIdNotWritten, "txIdNotWritten"),
            (.paymentNotSent, "paymentNotSent"), (.notPayable(.twoAmounts), "notPayable.twoAmounts"),
            (.notPayable(.unpayableLink), "notPayable.unpayableLink"),
        ]
        for (reason, name) in failures {
            assertLine(.stopped(reason, order: nil), "purchase=stopped reason=\(name)", .error)
        }
        for (reason, name) in [(Log.StopReason.pinCancelled, "pinCancelled"), (.screenClosed, "screenClosed"),
                               (.orderWait, "orderWait")] {
            assertLine(.stopped(reason, order: "order-1"), "purchase=stopped reason=\(name) order=order-1", .info)
        }
    }

    /// An address passes the id sanitizer, so a fiat quote is written only when it is a number.
    func testAnAddressAsTheFiatQuoteIsNotWritten() {
        let prices = Log.Prices(quotedFiat: CardsRelayAmount(text: "ybt3gVM6cM9WprG7bRTMst1YR2GnAbWGLr"),
                                shownFiat: 25, quotedDuffs: nil, shownDuffs: 1)
        assertLine(.orderPlaced(order: "order-1", prices),
                   "purchase=orderPlaced order=order-1 quotedUSD=<unreadable> shownUSD=25 "
                       + "quotedDuffs=unknown shownDuffs=1",
                   .info)
    }

    func testFreeTextOfCardsRelayNeverReachesALine() {
        let text = "Dear user\nyRefundAddressFixture"
        assertLine(.saved(order: text), "purchase=saved order=<unreadable>", .info)
        assertLine(.refused(.unrecognised(code: text, httpStatus: 422, inputs: [text])),
                   "purchase=refused code=<unreadable>", .error)
        assertLine(.refused(.invalidInput(inputs: [text])), "purchase=refused code=VALIDATION_ERROR", .error)
        let prices = Log.Prices(quotedFiat: CardsRelayAmount(text: text), shownFiat: 25, quotedDuffs: nil,
                                shownDuffs: 1)
        assertLine(.orderPlaced(order: "order-1", prices),
                   "purchase=orderPlaced order=order-1 quotedUSD=<unreadable> shownUSD=25 "
                       + "quotedDuffs=unknown shownDuffs=1",
                   .info)
    }
}
