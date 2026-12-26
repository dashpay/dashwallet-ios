//
//  PlatformRefusalTests.swift
//  DashWalletTests
//

import SwiftDashSDK
import XCTest
@testable import dashpay

final class PlatformRefusalTests: XCTestCase {
    private func consensus(_ code: UInt32, _ kind: PlatformConsensusError.Kind = .state) -> PlatformConsensusError {
        PlatformConsensusError(code: code, kind: kind)
    }

    func testEveryCodeInTheTableMapsToItsCase() {
        let table: [(UInt32, PlatformRefusal)] = [
            (10_504, .assetLockOutPointConsumed),
            (10_416, .documentTypeClosed),
            (10_541, .classicalKeyNotAllowed),
            (10_542, .temporaryKeyLimitOutOfBounds),
            (10_830, .platformAddressTypeRetired),
            (20_000, .identityNotFound),
            (20_002, .signatureInvalid),
            (40_101, .documentNotFound),
            (40_105, .duplicateUniqueIndex),
            (40_210, .identityBalanceTooLow),
            (40_223, .temporaryKeyLimitOutOfBounds),
            (40_300, .voterNotFound),
            (40_301, .votePollNotFound),
            (40_302, .votePollNotAvailable),
            (40_303, .votedTooManyTimes),
            (40_304, .voteAlreadyPresent),
            (40_305, .incorrectVotingAddress),
            (40_306, .incorrectVoterIdentityId),
            (40_601, .addressBalanceTooLow),
            (40_602, .combinedAddressBalanceTooLow),
            (41_400, .switchedOff)
        ]
        for (code, expected) in table {
            XCTAssertEqual(PlatformRefusal(code: code), expected, "\(code)")
        }
    }

    func testACodeOutsideTheTableKeepsItsNumberAndIsNoNamedCase() {
        for code: UInt32 in [10_000, 40_100, 40_106, 40_722, 49_999] {
            XCTAssertEqual(PlatformRefusal(code: code), .other(code: code))
        }
    }

    func testTheCodeIsReadFromEitherSDKErrorType() {
        XCTAssertEqual(
            PlatformRefusal.of(SDKError.consensusRejection(consensus(40_105), "rendered text")),
            .duplicateUniqueIndex)
        XCTAssertEqual(
            PlatformRefusal.of(PlatformWalletError.consensusRejection(consensus(40_105), "rendered text")),
            .duplicateUniqueIndex)
        XCTAssertEqual(
            PlatformRefusal.consensusError(in: SDKError.consensusRejection(consensus(10_504, .basic), "rendered text")),
            consensus(10_504, .basic))
    }

    func testAnErrorWithoutAConsensusCodeIsNoRefusalWhateverItsTextSays() {
        let text = "Asset lock transaction abc output 0 already completely used; duplicate unique properties"
        let errors: [Error] = [
            SDKError.internalError(text),
            SDKError.protocolError(text),
            SDKError.notFound(text),
            SDKError.unknown(text),
            SDKError.stateTransitionResultUnconfirmed(text),
            PlatformWalletError.unknown(text),
            PlatformWalletError.walletOperation(text),
            PlatformWalletError.assetLockAlreadyConsumed(text),
            URLError(.timedOut),
            CancellationError(),
            NSError(domain: "test", code: 40_105, userInfo: [NSLocalizedDescriptionKey: text])
        ]
        for error in errors {
            XCTAssertNil(PlatformRefusal.of(error), "\(error)")
            XCTAssertNil(PlatformRefusal.consensusError(in: error), "\(error)")
        }
    }

    func testACodeOnAnUnconfirmedSpendIsNoRefusal() {
        let error = PlatformWalletError.shieldedSpendUnconfirmed(
            "x", consensus: consensus(10_830, .basic), payment: .maybeSent)

        XCTAssertNotNil(error.consensusError, "the SDK's error carries the code")
        XCTAssertNil(PlatformRefusal.consensusError(in: error))
        XCTAssertNil(PlatformRefusal.of(error))
        XCTAssertNil(PlatformRefusal.storableCode(of: error))
        XCTAssertNil(PlatformRefusal.userMessage(for: error))
        XCTAssertTrue(PlatformRefusal.isUnconfirmedOutcome(error))
        XCTAssertFalse(PlatformRefusal.textMayNameRefusal(error))
        XCTAssertNil(PlatformDashConnectDataSource.consensusRefusal(from: error, at: Date()))
    }

    func testTheSameCodeOnARejectionIsStillARefusal() {
        let date = Date()
        let error = PlatformWalletError.consensusRejection(consensus(10_830, .basic), "x", payment: .maybeSent)

        XCTAssertEqual(PlatformRefusal.consensusError(in: error), consensus(10_830, .basic))
        XCTAssertEqual(PlatformRefusal.of(error), .platformAddressTypeRetired)
        XCTAssertEqual(
            PlatformDashConnectDataSource.consensusRefusal(from: error, at: date),
            AppConnect.ConsensusRefusal(code: 10_830, at: date))
    }

    func testTheTextOfAnUnconfirmedResultOrOfACodedErrorNamesNoRefusal() {
        let unconfirmed: [Error] = [
            SDKError.stateTransitionResultUnconfirmed("duplicate unique"),
            PlatformWalletError.transactionBroadcastUnconfirmed("duplicate unique"),
            PlatformWalletError.shieldedSpendUnconfirmed("x"),
            PlatformWalletError.shieldedBroadcastUnconfirmed("x"),
            PlatformWalletError.masternodeWithdrawalUnconfirmed("x"),
            PlatformWalletError.publicContactRequestUnconfirmed("x")
        ]
        for error in unconfirmed {
            XCTAssertTrue(PlatformRefusal.isUnconfirmedOutcome(error), "\(error)")
            XCTAssertFalse(PlatformRefusal.textMayNameRefusal(error), "\(error)")
        }
        let coded = PlatformWalletError.consensusRejection(PlatformConsensusError(code: 40_210, kind: .state), "x")
        XCTAssertFalse(PlatformRefusal.isUnconfirmedOutcome(coded))
        XCTAssertFalse(PlatformRefusal.textMayNameRefusal(coded))

        XCTAssertFalse(PlatformRefusal.isUnconfirmedOutcome(PlatformWalletError.unknown("x")))
        XCTAssertTrue(PlatformRefusal.textMayNameRefusal(PlatformWalletError.unknown("x")))
    }

    // MARK: Wording

    private let notSent = PlatformPaymentClass(delivery: .notSent, isRetryable: false)

    func testShouldSayNothingWasSentOnlyWhereTheSDKClassesTheErrorSo() throws {
        let refused = try XCTUnwrap(PlatformRefusal.userMessage(
            for: PlatformWalletError.consensusRejection(consensus(10_830, .basic), "raw", payment: notSent)))
        let maybe = try XCTUnwrap(PlatformRefusal.userMessage(
            for: PlatformWalletError.consensusRejection(consensus(10_830, .basic), "raw", payment: .maybeSent)))

        XCTAssertTrue(refused.hasSuffix("Nothing was sent."), refused)
        XCTAssertEqual(refused, maybe + " Nothing was sent.")
    }

    func testShouldWordAClosedDocumentTypeTheSameFromTheWalletAndFromANode() {
        XCTAssertEqual(
            PlatformRefusal.userMessage(for: PlatformWalletError.documentTypeClosedToNewDocuments("raw")),
            PlatformRefusal.userMessage(for: SDKError.consensusRejection(consensus(10_416, .basic), "raw")))
    }

    func testShouldNameTheNewFeeWhenItRoseAboveTheConfirmedOne() throws {
        let message = try XCTUnwrap(PlatformRefusal.userMessage(
            for: PlatformWalletError.addressFeeAboveLimit(feeCredits: 200_000_000, maxFeeCredits: 100_000_000)))

        XCTAssertTrue(message.contains(UInt64(200_000).formattedDashAmountWithoutCurrencySymbol), message)
    }

    func testShouldNotInviteASecondPaymentWhenKeysAreRefusedUnderAFundedLock() throws {
        let fresh = try XCTUnwrap(PlatformRefusal.userMessage(
            for: PlatformWalletError.newIdentityKeysRefused("raw", payment: notSent)))
        let funded = try XCTUnwrap(PlatformRefusal.userMessage(
            for: PlatformWalletError.newIdentityKeysRefused("raw", payment: .maybeSent)))

        XCTAssertTrue(fresh.hasSuffix("Nothing was sent."), fresh)
        XCTAssertTrue(funded.hasSuffix("Do not pay again."), funded)
    }

    func testShouldNeverShowTheSDKsRawTextForARefusalItWords() {
        for code: UInt32 in [10_416, 10_541, 10_542, 10_830, 20_002, 40_223, 41_400] {
            let message = PlatformRefusal.userMessage(for: SDKError.consensusRejection(consensus(code), "raw text"))
            XCTAssertNotNil(message, "\(code)")
            XCTAssertFalse(message?.contains("raw text") ?? true, "\(code)")
        }
    }

    func testShouldLeaveTheCallersWordingForAnErrorItDoesNotWord() {
        XCTAssertNil(PlatformRefusal.userMessage(for: SDKError.consensusRejection(consensus(40_105), "raw")))
        XCTAssertNil(PlatformRefusal.userMessage(for: PlatformWalletError.unknown("raw")))
    }

    func testShouldSayContactRequestsAreUnavailableWhenTheSendMeetsAClosedType() {
        typealias ServiceError = SwiftDashSDKContactsService.ServiceError
        XCTAssertEqual(
            ServiceError.sdk(PlatformWalletError.documentTypeClosedToNewDocuments("raw")).errorDescription,
            ServiceError.requestsClosedNotice)
        XCTAssertEqual(
            ServiceError.sdk(PlatformWalletError.consensusRejection(consensus(10_416, .basic), "raw")).errorDescription,
            ServiceError.requestsClosedNotice)
    }

    func testShouldWordRefusedIdentityKeysWithoutTheSDKsText() throws {
        let message = try XCTUnwrap(PlatformRefusal.userMessage(
            for: PlatformWalletError.identityKeysUpdateRefused("raw", payment: notSent)))

        XCTAssertFalse(message.contains("raw"), message)
        XCTAssertTrue(message.hasSuffix("Nothing was sent."), message)
    }

    func testShouldKeepAnErrorsOwnTextWhenItHasNoSentence() {
        let error = PlatformWalletError.unknown("raw")
        XCTAssertEqual(PlatformRefusal.text(for: error), error.localizedDescription)
    }

    @MainActor
    func testShouldWordARefusalInsideEveryRegistrationFailure() {
        typealias Failure = DWIdentityRegistrationCoordinator.CoordinatorError
        let refusal = PlatformWalletError.consensusRejection(consensus(41_400), "raw", payment: .maybeSent)
        let failures: [Failure] = [
            .keyDerivation(refusal), .identityRegistration(refusal), .dpnsRegistration(refusal),
            .availabilityCheck(refusal), .identityTopUp(refusal),
        ]
        for failure in failures {
            XCTAssertEqual(failure.localizedDescription, PlatformRefusal.userMessage(for: refusal), "\(failure)")
        }
    }

    @MainActor
    func testShouldWordARefusalOfAShieldedTransfer() {
        let refusal = PlatformWalletError.consensusRejection(consensus(41_400), "raw", payment: notSent)
        let shown = PlatformRefusal.userMessage(for: refusal)

        XCTAssertNotNil(shown)
        XCTAssertEqual(ShieldedTransferCoordinator.failureMessage(for: refusal, sentNothing: true), shown)
        XCTAssertEqual(ShieldedTransferCoordinator.CoordinatorError.transferFailed(refusal).localizedDescription, shown)
    }

    @MainActor
    func testShouldTellTheUserWhyDashConnectKeysWereRefused() throws {
        let refused = PlatformWalletError.identityKeysUpdateRefused("raw", payment: notSent)
        let failure = PlatformDashConnectDataSource.approvalFailure(after: refused)
        let message = try XCTUnwrap(failure as? AppConnect.Refusal).reason

        XCTAssertTrue(message.hasPrefix(PlatformRefusal.text(for: refused)), message)
        XCTAssertFalse(message.contains("raw"), message)
    }

    func testShouldTellTheUserWhyTheNetworkRefusedADashConnectSignIn() throws {
        let reason = try XCTUnwrap(PlatformRefusal.sentence(for: .switchedOff))
        let spent = DashConnectPlatformError.sessionKeyUnusable.localizedDescription

        XCTAssertEqual(DashConnectPlatformError.networkRefused(code: 41_400).localizedDescription, "\(reason) \(spent)")
        XCTAssertFalse(DashConnectPlatformError.networkRefused(code: 40_100).localizedDescription.contains(spent))
    }

    func testShouldKeepTheReasonOfAFailedInstantUsername() throws {
        let refused = PlatformWalletError.consensusRejection(consensus(41_400), "raw", payment: notSent)
        let closed = PlatformWalletError.documentTypeClosedToNewDocuments("raw", payment: notSent)
        for (error, refusal) in [(refused, PlatformRefusal.switchedOff), (closed, .documentTypeClosed)] {
            let failed = UsernamePrefs.FailedCompanion(
                username: "alice1", contestedLabel: "alice", reason: "raw",
                refusalCode: PlatformRefusal.storableCode(of: error))
            let stored = try JSONDecoder().decode(
                UsernamePrefs.FailedCompanion.self, from: JSONEncoder().encode(failed))
            XCTAssertEqual(
                UsernameRegistrationFailureWording.recognisedCause(of: stored), PlatformRefusal.sentence(for: refusal))
        }
    }

    func testShouldReadAFailedInstantUsernameStoredWithoutACode() throws {
        let stored = Data(#"{"username":"alice1","contestedLabel":"alice","reason":"raw"}"#.utf8)
        let failed = try JSONDecoder().decode(UsernamePrefs.FailedCompanion.self, from: stored)

        XCTAssertNil(failed.refusalCode)
        XCTAssertNil(UsernameRegistrationFailureWording.recognisedCause(of: failed), "an unknown cause is not shown raw")
    }

    func testShouldUnwrapARegistrationFailureToTheRefusalInside() {
        let keys = PlatformWalletError.newIdentityKeysRefused("raw", payment: notSent)
        let failure = DWIdentityRegistrationCoordinator.CoordinatorError.identityRegistration(keys)

        for shielded in [true, false] {
            XCTAssertEqual(
                UsernameRegistrationFailureWording.message(for: failure, username: "alice", paidFromShielded: shielded),
                PlatformRefusal.userMessage(for: keys))
        }
    }
}
