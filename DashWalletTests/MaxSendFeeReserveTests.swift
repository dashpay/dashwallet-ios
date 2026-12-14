//
//  MaxSendFeeReserveTests.swift
//  DashWalletTests
//
//  Copyright © 2026 Dash Core Group. All rights reserved.
//

import XCTest
@testable import dashpay

/// Pins the Max fee reserve to the previous build's size model: base 10 + 148
/// per input + 34 × 2 outputs, priced at the SDK's Core fee rate, plus half of
/// that as a margin.
final class MaxSendFeeReserveTests: XCTestCase {
    func testEstimatedSizeMatchesThePreviousFormula() {
        XCTAssertEqual(SwiftDashSDKTransactionSender.estimatedSizeBytes(inputCount: 1), 226)
        XCTAssertEqual(SwiftDashSDKTransactionSender.estimatedSizeBytes(inputCount: 2), 374)
        XCTAssertEqual(SwiftDashSDKTransactionSender.estimatedSizeBytes(inputCount: 10), 1558)
        XCTAssertEqual(SwiftDashSDKTransactionSender.estimatedSizeBytes(inputCount: 250), 37078)
    }

    func testEstimatedFeePricesTheSizeAtTheSDKRate() {
        XCTAssertEqual(SwiftDashSDKTransactionSender.feeRateSatPerKb, 100_000)
        XCTAssertEqual(SwiftDashSDKTransactionSender.estimatedFee(inputCount: 1), 22_600)
        XCTAssertEqual(SwiftDashSDKTransactionSender.estimatedFee(inputCount: 2), 37_400)
        XCTAssertEqual(SwiftDashSDKTransactionSender.estimatedFee(inputCount: 10), 155_800)
        XCTAssertEqual(SwiftDashSDKTransactionSender.estimatedFee(inputCount: 250), 3_707_800)
    }

    func testMaxReserveIsTheFeePlusHalf() {
        XCTAssertEqual(SwiftDashSDKTransactionSender.maxSendFeeReserve(forInputCount: 1), 33_900)
        XCTAssertEqual(SwiftDashSDKTransactionSender.maxSendFeeReserve(forInputCount: 2), 56_100)
        XCTAssertEqual(SwiftDashSDKTransactionSender.maxSendFeeReserve(forInputCount: 10), 233_700)
        XCTAssertEqual(SwiftDashSDKTransactionSender.maxSendFeeReserve(forInputCount: 250), 5_561_700)
    }

    /// The SDK-priced reserve is exactly the send-all fee: Max then pays out
    /// everything but the fee, and nothing is left for the miner.
    func testSendAllFeeIsWhatMaxCannotPayOut() {
        XCTAssertEqual(SwiftDashSDKTransactionSender.sendAllFee(spendable: 100_000_000, maxSendable: 99_980_900), 19_100)
        XCTAssertEqual(SwiftDashSDKTransactionSender.sendAllFee(spendable: 10_000, maxSendable: 0), 10_000)
        XCTAssertNil(SwiftDashSDKTransactionSender.sendAllFee(spendable: 0, maxSendable: 0))
    }
}
