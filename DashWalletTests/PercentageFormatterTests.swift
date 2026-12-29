//
//  PercentageFormatterTests.swift
//  DashWalletTests
//
//  `PercentageFormatter.formatUpToTwoDecimals` is the percentage format of the cost line and the
//  Confirm sheet: the figure only, up to 2 decimals, no trailing zeros, a 3rd decimal truncated so
//  a discount is never shown higher than the provider's figure. The older `format` functions
//  (at most 1 decimal, used by the merchant details' savings figure) are pinned as unchanged.
//

@testable import dashpay
import XCTest

final class PercentageFormatterTests: XCTestCase {
    private func twoDecimals(_ text: String) -> String? {
        Decimal(string: text, locale: Locale(identifier: "en_US_POSIX")).map {
            PercentageFormatter.formatUpToTwoDecimals(percent: $0)
        }
    }

    func testTwoDecimalsAreShown() {
        XCTAssertEqual(twoDecimals("4.75"), "4.75")
    }

    func testOneDecimalHasNoTrailingZero() {
        XCTAssertEqual(twoDecimals("4.5"), "4.5")
        XCTAssertEqual(twoDecimals("1.5"), "1.5")
    }

    func testWholeNumberHasNoDecimals() {
        XCTAssertEqual(twoDecimals("5"), "5")
        XCTAssertEqual(twoDecimals("5.00"), "5")
        XCTAssertEqual(twoDecimals("100"), "100")
    }

    func testZeroReadsZero() {
        XCTAssertEqual(twoDecimals("0"), "0")
    }

    func testSmallestStepIsKept() {
        XCTAssertEqual(twoDecimals("0.01"), "0.01")
    }

    func testThirdDecimalIsTruncatedNeverRoundedUp() {
        XCTAssertEqual(twoDecimals("4.756"), "4.75")
    }

    /// AC-08: CTX's explore seed and PiggyCards' discounts reach the formatter through `Double`, whose binary noise
    /// (4.35 → 4.3499999…) must not cost a hundredth. Every figure of whole basis points reads exactly.
    func testAFigureThatPassedThroughDoubleReadsExactly() {
        for basisPoints in 0...10000 {
            let viaDouble = Decimal(Double(basisPoints) / 10000) * 100
            let exact = Decimal(basisPoints) / 100
            XCTAssertEqual(PercentageFormatter.formatUpToTwoDecimals(percent: viaDouble),
                           PercentageFormatter.formatUpToTwoDecimals(percent: exact), "\(basisPoints) bps")
        }
        XCTAssertEqual(PercentageFormatter.formatUpToTwoDecimals(percent: Decimal(4.35)), "4.35")
    }

    func testOldFormatIsUnchanged() {
        XCTAssertEqual(PercentageFormatter.format(percent: 4.75), "4.8%")
        XCTAssertEqual(PercentageFormatter.format(basisPoints: 475), "4.8%")
    }
}
