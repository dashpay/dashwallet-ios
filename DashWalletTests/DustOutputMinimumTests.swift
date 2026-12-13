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

    #if DASHPAY
    func testAContactPaymentIsRefusedBeforeItIsPrepared() async {
        do {
            let contactIdentityId = Data(repeating: 1, count: 32)
            _ = try await WalletSendService.shared.prepareContactPayment(
                contactIdentityId: contactIdentityId, amount: 100,
                recipient: Self.paymentRecipient(for: contactIdentityId))
            XCTFail("a contact payment below the minimum was prepared")
        } catch {
            assertIsOutputBelowMinimum(error)
        }
    }
    #endif

    func testTheRefusalNamesTheMinimum() {
        XCTAssertEqual(
            SwiftDashSDKTransactionSender.SendError.outputBelowMinimum.errorDescription,
            CoreTxConstants.minimumOutputMessage)
    }

    #if DASHPAY
    /// The Send screen names the minimum before the PIN on the Core → Core
    /// route — here a contact payment, which rides that route.
    func testTheSendScreenNamesTheMinimumOnTheCoreRoute() {
        let contact = ContactItem.fixture(relationship: .established, createdAt: Date(timeIntervalSince1970: 0))
        let viewModel = SendViewModel(contactLookup: { _ in contact })
        viewModel.setContactRecipient(contact, paymentRecipient: Self.paymentRecipient(for: contact.contactIdentityId))
        XCTAssertEqual(viewModel.route, .coreToCore)

        viewModel.amountText = "0.0000001"
        XCTAssertEqual(viewModel.amountValidationMessage, CoreTxConstants.minimumOutputMessage)
        XCTAssertFalse(viewModel.canContinue)

        viewModel.amountText = "0.00000546"
        XCTAssertNotEqual(viewModel.amountValidationMessage, CoreTxConstants.minimumOutputMessage)
    }

    private static func paymentRecipient(for contactIdentityId: Data) -> ContactPaymentRecipient {
        ContactPaymentRecipient(
            identityId: contactIdentityId, displayName: "",
            walletId: Data(repeating: 2, count: 32), ownerIdentityId: Data(repeating: 3, count: 32),
            network: .testnet)
    }
    #endif

    /// The refusal stays recognisable across the Objective-C boundary, where the lock screen
    /// and the swap screen decide whether to show its own text.
    func testTheRefusalIsRecognisedAsAnNSError() {
        let error = SwiftDashSDKTransactionSender.SendError.outputBelowMinimum as NSError
        XCTAssertTrue(WalletSendService.isOutputBelowMinimumError(error))
        XCTAssertFalse(WalletSendService.isOutputBelowMinimumError(
            SwiftDashSDKTransactionSender.SendError.signerChanged as NSError))
        XCTAssertEqual(error.localizedDescription, CoreTxConstants.minimumOutputMessage)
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
