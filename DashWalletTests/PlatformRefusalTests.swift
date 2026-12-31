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
            (40_900, .shieldedAnchorNotAccepted),
            (40_901, .shieldedNoteAlreadySpent),
            (40_902, .shieldedProofInvalid),
            (40_903, .shieldedPoolTooSmall),
            (40_904, .shieldedFeeTooLow),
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

    // MARK: - A spend from Shielded the network refused while its notes stay held

    private func unconfirmedSpend(code: UInt32?, isPlatformRefusal: Bool) -> PlatformWalletError {
        .shieldedSpendUnconfirmed(
            "x", consensus: code.map { consensus($0) },
            payment: PlatformPaymentClass(
                delivery: .maybeSent, isRetryable: false, isPlatformRefusal: isPlatformRefusal))
    }

    func testOnlyAMarkedRefusalWithACodeIsReadBehindAnUnconfirmedSpend() {
        let read = PlatformRefusal.codeBehindUnconfirmedSpend
        XCTAssertEqual(read(unconfirmedSpend(code: 40_903, isPlatformRefusal: true)), 40_903)
        XCTAssertNil(read(unconfirmedSpend(code: 40_903, isPlatformRefusal: false)))
        XCTAssertNil(read(unconfirmedSpend(code: nil, isPlatformRefusal: true)))
        XCTAssertNil(read(unconfirmedSpend(code: nil, isPlatformRefusal: false)))
        XCTAssertNil(read(PlatformWalletError.consensusRejection(consensus(40_903), "x", payment: .maybeSent)))
    }

    /// What App Connect records as refused for good does not change (ADR-0021).
    func testAMarkedRefusalOfAnUnconfirmedSpendIsStillNoRefusalElsewhere() {
        let error = unconfirmedSpend(code: 40_903, isPlatformRefusal: true)
        XCTAssertNil(PlatformRefusal.of(error))
        XCTAssertNil(PlatformRefusal.userMessage(for: error))
        XCTAssertTrue(PlatformRefusal.isUnconfirmedOutcome(error))
        XCTAssertNil(PlatformDashConnectDataSource.consensusRefusal(from: error, at: Date()))
    }

    func testARefusedSpendGivesItsReasonInWordsAndElseItsCode() throws {
        for code: UInt32 in [40_900, 40_901, 40_902, 40_903, 40_904, 41_400] {
            let reason = try XCTUnwrap(PlatformRefusal.sentence(for: PlatformRefusal(code: code)), "\(code)")
            XCTAssertTrue(PlatformRefusal.heldSpendMessage(code: code).contains(reason), "\(code)")
        }
        XCTAssertTrue(PlatformRefusal.heldSpendMessage(code: 49_999).contains("49999"))
    }

    @MainActor
    func testARefusedSpendFromShieldedEndsRefusedAndOffersNoOther() throws {
        let coordinator = ShieldedTransferCoordinator()
        XCTAssertTrue(coordinator.handleHeldRefusal(unconfirmedSpend(code: 40_902, isPlatformRefusal: true)))

        guard case .failed(let text) = coordinator.phase else { return XCTFail("\(coordinator.phase)") }
        XCTAssertEqual(text, PlatformRefusal.heldSpendMessage(code: 40_902))
        XCTAssertTrue(coordinator.lastFailureIsHeldRefusal)
        XCTAssertFalse(coordinator.lastFailureSentNothing, "the SDK may send the same spend again")
        XCTAssertFalse(coordinator.lastFailureMaySendAgain)
        XCTAssertEqual(
            SendConfirmSheet.failureText(text, sentNothing: false, isHeldRefusal: coordinator.lastFailureIsHeldRefusal),
            text)
        XCTAssertTrue(SendConfirmSheet.leavesAsSent(coordinator.phase, failureSentNothing: false))
        XCTAssertTrue(MasternodeUnbanViewModel.payoutCanArrive(after: coordinator), "no second top-up is offered")
    }

    @MainActor
    func testAnUnknownResultIsNotHandledAsARefusal() {
        let coordinator = ShieldedTransferCoordinator()
        XCTAssertFalse(coordinator.handleHeldRefusal(unconfirmedSpend(code: nil, isPlatformRefusal: false)))
        XCTAssertEqual(coordinator.phase, .idle)
        XCTAssertFalse(coordinator.lastFailureIsHeldRefusal)
    }

    @MainActor
    func testATopUpFromShieldedSaysThatItWasRefused() {
        let model = IdentityTopUpViewModel()
        XCTAssertFalse(model.notedHeldRefusal(unconfirmedSpend(code: nil, isPlatformRefusal: false), source: .shielded))
        XCTAssertFalse(model.mayHaveSent)

        XCTAssertTrue(model.notedHeldRefusal(unconfirmedSpend(code: 40_903, isPlatformRefusal: true), source: .shielded))
        XCTAssertEqual(model.errorMessage, PlatformRefusal.heldSpendMessage(code: 40_903))
        XCTAssertEqual(model.possibleSendNote, model.errorMessage)
        XCTAssertTrue(model.mayHaveSent, "no other top-up is offered")
        XCTAssertFalse(model.submittedUnconfirmed)
        XCTAssertFalse(model.failureSentNothing)
    }

    // MARK: - A top-up from Platform addresses a node refused on arrival

    private func refusedTopUp(
        code: UInt32, delivery: PlatformPaymentDelivery = .maybeSent, isPlatformRefusal: Bool = true
    ) -> PlatformWalletError {
        .consensusRejection(
            consensus(code), "x",
            payment: PlatformPaymentClass(
                delivery: delivery, isRetryable: false, isPlatformRefusal: isPlatformRefusal))
    }

    func testOnlyAMarkedRefusalThatMayHaveBeenSentIsReadBehindATopUp() {
        let read = PlatformRefusal.codeBehindRefusedTopUp
        XCTAssertEqual(read(refusedTopUp(code: 40_603)), 40_603)
        XCTAssertNil(read(refusedTopUp(code: 40_603, isPlatformRefusal: false)))
        XCTAssertNil(read(refusedTopUp(code: 40_603, delivery: .notSent)))
        XCTAssertNil(read(PlatformWalletError.consensusRejection(consensus(40_603), "x")))
        XCTAssertNil(read(SDKError.consensusRejection(consensus(40_603), "x")))
        XCTAssertNil(read(PlatformWalletError.transactionBroadcastUnconfirmed("x", payment: .maybeSent)))
        XCTAssertNil(read(unconfirmedSpend(code: 40_903, isPlatformRefusal: true)))
    }

    func testARefusedTopUpGivesItsReasonInWordsAndElseItsCode() throws {
        let known: UInt32 = 41_400
        let reason = try XCTUnwrap(PlatformRefusal.sentence(for: PlatformRefusal(code: known)))
        XCTAssertTrue(PlatformRefusal.refusedTopUpMessage(code: known).contains(reason))
        XCTAssertFalse(PlatformRefusal.refusedTopUpMessage(code: known).contains("41400"))
        XCTAssertTrue(PlatformRefusal.refusedTopUpMessage(code: 40_603).contains("40603"))
    }

    @MainActor
    func testARefusedTopUpFromPlatformIsShownAndOffersNoOther() {
        let model = IdentityTopUpViewModel()
        XCTAssertFalse(model.notedHeldRefusal(
            PlatformWalletError.transactionBroadcastUnconfirmed("x", payment: .maybeSent), source: .platform))
        XCTAssertTrue(model.canTopUp)

        XCTAssertTrue(model.notedHeldRefusal(refusedTopUp(code: 40_603), source: .platform))
        XCTAssertEqual(model.errorMessage, PlatformRefusal.refusedTopUpMessage(code: 40_603))
        XCTAssertEqual(model.possibleSendNote, model.errorMessage)
        XCTAssertTrue(model.mayHaveSent)
        XCTAssertFalse(model.canTopUp, "no source is offered again")
        XCTAssertFalse(model.failureSentNothing)
        XCTAssertFalse(model.submittedUnconfirmed, "Transfer shows the reason, not the general notice")
    }

    // MARK: - A pool too small to leave

    @MainActor
    func testASpendThatLeavesTheSharedPoolStopsWhileThePoolIsKnownToBeTooSmall() async {
        let minimum = ShieldedIdentityFundingReadiness.minimumPoolNotes
        for leavesToCore in [true, false] {
            let coordinator = ShieldedTransferCoordinator(
                authorize: { XCTFail("asked for the PIN") }, poolNoteCount: { minimum - 1 })
            if leavesToCore {
                await coordinator.performWithdraw(amountCredits: 1_000_000, quote: nil)
            } else {
                await coordinator.performUnshield(amountCredits: 1_000_000, quote: nil)
            }
            guard case ShieldedTransferCoordinator.CoordinatorError.shieldedPoolTooSmall(minimum - 1)?
                = coordinator.lastFailure else { return XCTFail("\(String(describing: coordinator.lastFailure))") }
            guard case .failed(let text) = coordinator.phase else { return XCTFail("\(coordinator.phase)") }
            XCTAssertTrue(text.hasPrefix(ShieldedIdentityFundingReadiness.poolTooSmallMessage(current: minimum - 1)))
            XCTAssertNotEqual(text, ShieldedIdentityFundingReadiness.poolTooSmallMessage(current: minimum - 1), "says that nothing was sent")
            XCTAssertTrue(coordinator.lastFailureSentNothing)
            XCTAssertTrue(coordinator.lastFailureMaySendAgain)
            XCTAssertFalse(MasternodeUnbanViewModel.payoutCanArrive(after: coordinator))
        }
    }

    /// The network's minimum is for a spend that leaves the pool. A payment to a Shielded address, a contact's too,
    /// stays in it and is never stopped by its size.
    @MainActor
    func testAPaymentToAShieldedAddressIsNotStoppedByASmallPool() async {
        let coordinator = ShieldedTransferCoordinator(
            authorize: { XCTFail("asked for the PIN") },
            poolNoteCount: { XCTFail("read the pool's size"); return 1 })
        await coordinator.performShieldedTransfer(
            amountCredits: 1_000_000, quote: nil, recipientRaw43: Data(repeating: 7, count: 43))
        if case ShieldedTransferCoordinator.CoordinatorError.shieldedPoolTooSmall? = coordinator.lastFailure {
            XCTFail("refused for the pool's size")
        }
    }

    @MainActor
    func testOnlyAnInternalTransferThatLeavesThePoolIsStoppedBeforeThePIN() {
        let small = ShieldedIdentityFundingReadiness.minimumPoolNotes - 1
        func refusal(_ kind: InternalTransferRequest.Kind, _ count: UInt64?) -> Error? {
            InternalTransferRunner.poolSizeRefusal(for: kind, poolNoteCount: count)
        }
        let topUp = IdentityTopUpTransfer(identityId: Data(repeating: 1, count: 32), source: .shielded)
        for kind: InternalTransferRequest.Kind in [.route(.shieldedToCore), .route(.shieldedToPlatform), .identityTopUp(topUp)] {
            XCTAssertNotNil(refusal(kind, small), "\(kind)")
            XCTAssertNil(refusal(kind, nil), "\(kind)")
            XCTAssertNil(refusal(kind, small + 1), "\(kind)")
        }
        for route: InternalTransferRoute in [.coreToShielded, .platformToShielded, .coreToPlatform, .platformToCore] {
            XCTAssertNil(refusal(.route(route), small), "\(route)")
        }
        XCTAssertEqual(InternalTransferConfirmViewModel.result(of: .shieldedPoolTooSmall), .refused)
    }

    @MainActor
    func testAnUnknownOrSufficientPoolStopsNothing() {
        let minimum = ShieldedIdentityFundingReadiness.minimumPoolNotes
        XCTAssertNil(ShieldedTransferCoordinator.poolSizeRefusal(poolNoteCount: nil))
        XCTAssertNil(ShieldedTransferCoordinator.poolSizeRefusal(poolNoteCount: minimum))
        XCTAssertNotNil(ShieldedTransferCoordinator.poolSizeRefusal(poolNoteCount: 0))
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

    /// A verified receipt says that Platform refused the transition and charged for it. The SDK still
    /// leaves the outcome open, so the app does too.
    func testAReceiptOnAnUnconfirmedResultSettlesNothing() {
        let receipt = VerifiedTransactionReceipt(blockHeight: 14_000, code: 40_105, gasUsed: 5_000_000)
        let errors = [
            SDKError.stateTransitionResultUnconfirmed("duplicate unique", receipt: receipt),
            SDKError.stateTransitionResultUnconfirmed(
                "duplicate unique", receipt: receipt,
                stateAroundBlock: RefusalStateAroundBlock(before: .notReadable, after: .notReadable))
        ]
        for error in errors {
            XCTAssertTrue(PlatformRefusal.isUnconfirmedOutcome(error), "\(error)")
            XCTAssertFalse(PlatformRefusal.textMayNameRefusal(error), "\(error)")
            XCTAssertNil(PlatformRefusal.consensusError(in: error), "\(error)")
            XCTAssertNil(PlatformRefusal.of(error), "\(error)")
        }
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

        XCTAssertTrue(PlatformRefusal.isUnconfirmedOutcome(
            PlatformWalletError.privateContactRequestPending("x", payment: .maybeSent)))
        XCTAssertFalse(
            PlatformRefusal.isUnconfirmedOutcome(PlatformWalletError.privateContactRequestPending("x", payment: notSent)),
            "It names an earlier request that holds the contact")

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

    func testShouldWordARefusalBesideAnEarlierOperation() throws {
        let id = Data(repeating: 0xab, count: 16)
        let inProgress = PlatformWalletError.pendingOperationInProgress(operationId: id, payment: notSent)
        let executed = PlatformWalletError.earlierOperationExecuted(operationId: id, payment: notSent)

        XCTAssertEqual(
            PlatformRefusal.userMessage(for: inProgress), NotSentReason.earlierPaymentPending.localizedMessage)
        let message = try XCTUnwrap(PlatformRefusal.userMessage(for: executed))
        XCTAssertNotEqual(message, NotSentReason.earlierPaymentPending.localizedMessage)
        XCTAssertFalse(message.contains("abab"), message)
        XCTAssertFalse(message.contains("operationId"), message)
    }

    func testShouldWordEveryRefusalOfAPrivateContactRequest() throws {
        let refusals: [PlatformWalletError] = [
            .keyExchangeNoShieldedFunds("raw text", payment: notSent),
            .keyExchangeShieldedBalanceNotKnown("raw text", payment: notSent),
            .keyExchangeSigningKeyMissing("raw text", payment: notSent),
            .keyExchangeRecipientUnavailable("raw text", payment: notSent),
            .keyExchangePending("raw text", payment: notSent),
            .keyExchangeAlreadyEstablished("raw text", payment: notSent),
            .keyExchangeReadNotSettled("raw text", payment: notSent),
            .keyExchangeSigningTurnedOff("raw text", payment: notSent),
            .privateContactPaymentsNotRestored("raw text", payment: notSent),
            .privateContactRecoveryUnsupported("raw text", payment: notSent),
            .sdkPinnedBelowProtocolVersion("raw text", payment: notSent),
        ]
        var messages: Set<String> = []
        for error in refusals {
            let message = try XCTUnwrap(PlatformRefusal.userMessage(for: error), "\(error)")
            XCTAssertFalse(message.contains("raw text"), message)
            XCTAssertTrue(message.hasSuffix("Nothing was sent."), message)
            messages.insert(message)
        }
        XCTAssertEqual(messages.count, refusals.count)

        let retryable = PlatformPaymentClass(delivery: .notSent, isRetryable: true)
        XCTAssertNotEqual(
            PlatformRefusal.userMessage(for: PlatformWalletError.keyExchangeReadNotSettled("raw", payment: retryable)),
            PlatformRefusal.userMessage(for: PlatformWalletError.keyExchangeReadNotSettled("raw", payment: notSent)))
    }

    /// It names a request that did arrive, so the general "Nothing was sent." would contradict it.
    func testShouldSayWhichRequestArrivedWhenAPublicOneWasDelivered() throws {
        let message = try XCTUnwrap(PlatformRefusal.userMessage(
            for: PlatformWalletError.publicContactRequestAlreadyDelivered("raw text", payment: notSent)))
        XCTAssertFalse(message.contains("raw text"), message)
        XCTAssertFalse(message.contains("Nothing was sent."), message)
    }

    func testShouldWordAHeldShieldedBalanceAsEveryPaymentScreenDoes() {
        XCTAssertEqual(
            PlatformRefusal.userMessage(for: PlatformWalletError.shieldedBalanceHeld("raw", payment: notSent)),
            NotSentReason.earlierPaymentPending.localizedMessage)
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
