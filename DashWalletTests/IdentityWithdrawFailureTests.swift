//
//  IdentityWithdrawFailureTests.swift
//  DashWalletTests
//

import SwiftDashSDK
import XCTest
@testable import dashpay

/// How a withdrawal from the identity that threw is reported.
@MainActor
final class IdentityWithdrawFailureTests: XCTestCase {
    private typealias ViewModel = IdentityWithdrawViewModel

    private let notSent = PlatformPaymentClass(delivery: .notSent, isRetryable: false)
    private let raw = "raw SDK text"

    private func maybeSent() -> PlatformWalletError { .unknown(raw, payment: .maybeSent) }

    private func message(_ failure: ViewModel.Failure) -> String? {
        if case .failed(let message) = failure { return message }
        return nil
    }

    func testShouldReportAnUnknownOutcomeWhileTheRecordIsOpen() {
        XCTAssertEqual(ViewModel.failure(for: maybeSent(), record: .dispatched), .unconfirmed)
        let refused = PlatformWalletError.consensusRejection(
            PlatformConsensusError(code: 40_210, kind: .state), raw, payment: .maybeSent)
        XCTAssertEqual(
            ViewModel.failure(for: refused, record: .dispatched), .unconfirmed,
            "a node's refusal does not close the operation")
    }

    func testShouldReportAnUnknownOutcomeWhenNoRecordSettlesIt() {
        for record: PendingOperationStatus? in [nil, .landed(height: 1), .unattributed(height: 1), .abandoned, .unreadable] {
            XCTAssertEqual(ViewModel.failure(for: maybeSent(), record: record), .unconfirmed, "\(String(describing: record))")
        }
    }

    func testShouldReportAFailureOnceTheRecordProvesTheWithdrawalCannotExecute() {
        let failures = [
            ViewModel.failure(for: maybeSent(), record: .cannotLand),
            ViewModel.failure(for: maybeSent(), record: .failedPaid(height: 1, code: 40_999)),
            ViewModel.failure(for: maybeSent(), record: .failedPaid(height: 1, code: 40_210)),
        ].map(message)

        XCTAssertFalse(failures.contains(nil))
        XCTAssertEqual(Set(failures).count, 3)
        XCTAssertFalse(failures.contains { $0?.contains(raw) == true })
    }

    func testShouldReportANetworkVerdictOnATransferThatKeepsNoRecord() {
        let retired = PlatformWalletError.consensusRejection(
            PlatformConsensusError(code: 10_830, kind: .basic), raw, payment: .maybeSent)

        XCTAssertEqual(
            ViewModel.failure(for: retired, record: nil),
            .failed(message: PlatformRefusal.userMessage(for: retired) ?? ""))
    }

    func testShouldSayAnEarlierWithdrawalHoldsThisOne() throws {
        let id = Data(repeating: 1, count: 16)
        let inProgress = try XCTUnwrap(message(ViewModel.failure(
            for: PlatformWalletError.pendingOperationInProgress(operationId: id, payment: notSent), record: nil)))
        let executed = try XCTUnwrap(message(ViewModel.failure(
            for: PlatformWalletError.earlierOperationExecuted(operationId: id, payment: notSent), record: nil)))

        XCTAssertNotEqual(inProgress, executed)
        for message in [inProgress, executed] {
            XCTAssertFalse(message.contains("0101"), "the operation id is not for the user: \(message)")
        }
    }

    func testShouldKeepTheSDKsTextForAnUnnamedErrorThatWasNotSent() {
        let error = PlatformWalletError.unknown(raw, payment: notSent)

        XCTAssertEqual(ViewModel.failure(for: error, record: nil), .failed(message: error.localizedDescription))
    }
}
