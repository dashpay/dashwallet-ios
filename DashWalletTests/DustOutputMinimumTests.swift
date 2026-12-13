//
//  DustOutputMinimumTests.swift
//  DashWalletTests
//
//  Copyright © 2026 Dash Core Group. All rights reserved.
//

import XCTest
@testable import dashpay

/// Every Core send that signs a payment output refuses an output below the
/// dust threshold before it builds anything: nodes drop such a transaction
/// without answering, so it would only end as an unknown outcome.
@MainActor
final class DustOutputMinimumTests: XCTestCase {
    func testTheMinimumIsTheDustThreshold() {
        XCTAssertNotNil(CoreTxConstants.belowMinimumOutputMessage(duffs: 0))
        XCTAssertNotNil(CoreTxConstants.belowMinimumOutputMessage(duffs: 10))
        XCTAssertNotNil(CoreTxConstants.belowMinimumOutputMessage(duffs: CoreTxConstants.minOutputAmount - 1))
        XCTAssertNil(CoreTxConstants.belowMinimumOutputMessage(duffs: CoreTxConstants.minOutputAmount))
        XCTAssertNil(CoreTxConstants.belowMinimumOutputMessage(duffs: 100_000_000))
    }

    func testAnyOutputBelowTheMinimumRefusesThePayment() {
        assertRefused { try SwiftDashSDKTransactionSender.refuseOutputsBelowMinimum([10]) }
        assertRefused { try SwiftDashSDKTransactionSender.refuseOutputsBelowMinimum([1_000, 545]) }
        XCTAssertNoThrow(try SwiftDashSDKTransactionSender.refuseOutputsBelowMinimum([546, 1_000]))
    }

    func testAStandardSendIsRefusedBeforeItIsBuilt() {
        assertRefused { _ = try SwiftDashSDKTransactionSender.buildAndSign(address: "unused", amount: 10) }
    }

    func testAMultiOutputSendIsRefusedBeforeItIsBuilt() {
        assertRefused {
            _ = try SwiftDashSDKTransactionSender.buildAndSign(
                recipients: [(address: "unused", amountDuffs: 100_000), (address: "unused", amountDuffs: 100)])
        }
    }

    func testASwapDepositIsRefusedBeforeItIsBuilt() {
        assertRefused {
            _ = try SwiftDashSDKTransactionSender.buildAndSignSwapDeposit(vaultAddress: "unused", amountDuffs: 100, memo: "")
        }
    }

    func testAContactPaymentIsRefusedBeforeItIsPrepared() async {
        do {
            _ = try await WalletSendService.shared.prepareContactPayment(
                contactIdentityId: Data(repeating: 1, count: 32), amount: 100)
            XCTFail("a contact payment below the minimum was prepared")
        } catch {
            assertIsOutputBelowMinimum(error)
        }
    }

    func testTheRefusalNamesTheMinimum() {
        XCTAssertEqual(
            SwiftDashSDKTransactionSender.SendError.outputBelowMinimum.errorDescription,
            CoreTxConstants.minimumOutputMessage)
    }

    private func assertRefused(_ body: () throws -> Void, line: UInt = #line) {
        do {
            try body()
            XCTFail("an output below the minimum was not refused", line: line)
        } catch {
            assertIsOutputBelowMinimum(error, line: line)
        }
    }

    private func assertIsOutputBelowMinimum(_ error: Error, line: UInt = #line) {
        guard case .outputBelowMinimum = error as? SwiftDashSDKTransactionSender.SendError else {
            return XCTFail("expected outputBelowMinimum, got \(error)", line: line)
        }
    }
}
