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
        XCTAssertEqual(ViewModel.failure(for: maybeSent(), target: .transparent, record: .dispatched), .unconfirmed)
        let refused = PlatformWalletError.consensusRejection(
            PlatformConsensusError(code: 40_210, kind: .state), raw, payment: .maybeSent)
        XCTAssertEqual(
            ViewModel.failure(for: refused, target: .transparent, record: .dispatched), .unconfirmed,
            "a node's refusal does not close the operation")
    }

    func testShouldReportAnUnknownOutcomeWhenNoRecordSettlesIt() {
        for record: PendingOperationStatus? in [nil, .landed(height: 1), .unattributed(height: 1), .abandoned, .unreadable] {
            XCTAssertEqual(ViewModel.failure(for: maybeSent(), target: .transparent, record: record), .unconfirmed, "\(String(describing: record))")
        }
    }

    func testShouldReportAFailureOnceTheRecordProvesTheWithdrawalCannotExecute() {
        let failures = [
            ViewModel.failure(for: maybeSent(), target: .transparent, record: .cannotLand),
            ViewModel.failure(for: maybeSent(), target: .transparent, record: .failedPaid(height: 1, code: 40_999)),
            ViewModel.failure(for: maybeSent(), target: .transparent, record: .failedPaid(height: 1, code: 40_210)),
        ].map(message)

        XCTAssertFalse(failures.contains(nil))
        XCTAssertEqual(Set(failures).count, 3)
        XCTAssertFalse(failures.contains { $0?.contains(raw) == true })
    }

    func testShouldReportANetworkVerdictOnATransferThatKeepsNoRecord() {
        let retired = PlatformWalletError.consensusRejection(
            PlatformConsensusError(code: 10_830, kind: .basic), raw, payment: .maybeSent)

        XCTAssertEqual(
            ViewModel.failure(for: retired, target: .platform, record: nil),
            .failed(message: PlatformRefusal.userMessage(for: retired) ?? ""))
    }

    func testShouldSayTheBalanceIsTooLowOnATransferTheNetworkRefusedForIt() {
        let tooLow = PlatformWalletError.insufficientIdentityCredits(
            identityId: "identity", required: 2, available: 1, payment: .maybeSent)

        XCTAssertEqual(
            ViewModel.failure(for: tooLow, target: .platform, record: nil),
            .failed(message: ViewModel.userFacingMessage(for: tooLow)))
        for record: PendingOperationStatus? in [nil, .dispatched] {
            XCTAssertEqual(
                ViewModel.failure(for: tooLow, target: .transparent, record: record), .unconfirmed,
                "a node's refusal does not close the operation")
        }
    }

    func testShouldSayTheFeeWasChargedWheneverTheBlockHoldsTheFailedWithdrawal() throws {
        let other = try XCTUnwrap(message(ViewModel.failure(
            for: maybeSent(), target: .transparent, record: .failedPaid(height: 1, code: 40_999))))
        let tooLow = try XCTUnwrap(message(ViewModel.failure(
            for: maybeSent(), target: .transparent, record: .failedPaid(height: 1, code: 40_210))))

        XCTAssertTrue(tooLow.hasPrefix(other), tooLow)
        XCTAssertGreaterThan(tooLow.count, other.count, "it also says the balance is too low")
    }

    func testShouldTakeOnlyTheRecordThisWithdrawalMade() {
        let identity = Data(repeating: 1, count: 32)
        let earlier = operation(1, .identityCreditWithdrawal(identityId: identity), .cannotLand)
        let this = operation(2, .identityCreditWithdrawal(identityId: identity), .dispatched)
        let ofAnother = operation(3, .identityCreditWithdrawal(identityId: Data(repeating: 9, count: 32)), .cannotLand)
        let topUp = operation(4, .identityTopUpFromAddresses(identityId: identity), .cannotLand)
        func found(_ operations: [PendingOperation], besides ids: Set<Data>) -> PendingOperation? {
            ViewModel.newWithdrawal(of: identity, in: operations, besides: ids)
        }

        XCTAssertEqual(found([this, earlier, ofAnother, topUp], besides: [earlier.id]), this)
        XCTAssertNil(found([earlier, ofAnother, topUp], besides: [earlier.id]), "its own is not recorded yet")
        XCTAssertNil(found([earlier, this], besides: []), "nothing tells which one is this one's")
    }

    /// Every operation is made in the same second, so nothing but the id tells them apart.
    private func operation(
        _ id: UInt8, _ kind: PendingOperationKind, _ status: PendingOperationStatus
    ) -> PendingOperation {
        PendingOperation(
            id: Data(repeating: id, count: 16), walletId: Data(repeating: 7, count: 32), kind: kind, status: status,
            isOpen: status == .dispatched, outcomeApplied: false, isStalled: false, canAbandon: false,
            createdAt: Date(timeIntervalSince1970: 1_800_000_000), lastAttemptAt: nil, closedAt: nil, rebroadcasts: 0)
    }

    func testShouldSayAnEarlierWithdrawalHoldsThisOne() throws {
        let id = Data(repeating: 1, count: 16)
        let inProgress = try XCTUnwrap(message(ViewModel.failure(
            for: PlatformWalletError.pendingOperationInProgress(operationId: id, payment: notSent), target: .transparent, record: nil)))
        let executed = try XCTUnwrap(message(ViewModel.failure(
            for: PlatformWalletError.earlierOperationExecuted(operationId: id, payment: notSent), target: .transparent, record: nil)))

        XCTAssertNotEqual(inProgress, executed)
        for message in [inProgress, executed] {
            XCTAssertFalse(message.contains("0101"), "the operation id is not for the user: \(message)")
        }
    }

    func testShouldReportAnUnknownOutcomeForAnUnclassifiedErrorUnlessItCameBeforeTheSpendCall() {
        let error = PlatformWalletError.unknown(raw)

        XCTAssertEqual(ViewModel.failure(for: error, target: .platform, record: nil), .unconfirmed)
        XCTAssertEqual(
            ViewModel.failure(for: error, target: .platform, record: nil, sentNothing: true),
            .failed(message: error.localizedDescription))
    }

    func testShouldKeepTheSDKsTextForAnUnnamedErrorThatWasNotSent() {
        let error = PlatformWalletError.unknown(raw, payment: notSent)

        XCTAssertEqual(ViewModel.failure(for: error, target: .transparent, record: nil), .failed(message: error.localizedDescription))
    }
}
