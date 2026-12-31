//
//  Created by Roman Chornyi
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

@testable import dashpay
import SwiftDashSDK
import XCTest

/// The seam-error -> outcome mapping behind the send result (AC-19, ADR-0040): Retry is offered only for a
/// failure proven to be before the money left the source; any doubt is `inFlight`.
final class SendOutcomeMappingTests: XCTestCase {
    private typealias SenderError = SwiftDashSDKTransactionSender.SendError
    private typealias CoordinatorError = ShieldedTransferCoordinator.CoordinatorError

    // MARK: - Fixtures

    // `WalletSendService` throws `NSError`s in this domain; its `ErrorCode` and `makeError` are file-private,
    // so the fixture builds the same value from the raw domain and code.
    private static let walletSendDomain = "org.dashfoundation.dash.wallet-send-service"

    private enum WalletSendCode: Int {
        case authenticationCancelled = 1
        case authenticationFailed = 2
        case coinJoinSweepUnavailable = 4
        case alreadyBroadcast = 5
        case dashPayPaymentUnavailable = 6
        case initialRestoreSync = 7
        case offline = 8
        case broadcastRejected = 9
        case broadcastUnknown = 10
        case invalidSwapMemo = 11
        case coinJoinSweepPartial = 12
        case sendInFlight = 13
        case walletStopping = 14
    }

    private static let rawSdkText = "RAW-SDK-TEXT-7f3a"

    private func walletSend(_ code: WalletSendCode) -> NSError {
        NSError(domain: Self.walletSendDomain, code: code.rawValue,
                userInfo: [NSLocalizedDescriptionKey: Self.rawSdkText])
    }

    private func outcome(_ error: Error) -> SendOutcome {
        SendOutcome(error: error)
    }

    private func assertNotSent(_ error: Error, file: StaticString = #filePath, line: UInt = #line) -> NotSentReason? {
        guard case .notSent(let reason) = outcome(error) else {
            XCTFail("expected .notSent for \(error), got \(outcome(error))", file: file, line: line)
            return nil
        }
        return reason
    }

    private func assertInFlight(_ error: Error, file: StaticString = #filePath, line: UInt = #line) {
        guard case .inFlight = outcome(error) else {
            XCTFail("expected .inFlight for \(error), got \(outcome(error))", file: file, line: line)
            return
        }
    }

    // MARK: - WalletSendService errors

    func testOfflineIsNotSentOffline() {
        guard case .offline? = assertNotSent(walletSend(.offline)) else {
            return XCTFail("expected reason .offline")
        }
    }

    /// O41: a WalletSendService refusal thrown before any transaction is built is not sent.
    func testRefusalsBeforeTheBuildAreNotSent() {
        for code in [WalletSendCode.initialRestoreSync, .coinJoinSweepUnavailable, .invalidSwapMemo] {
            guard case .failed? = assertNotSent(walletSend(code)) else {
                return XCTFail("expected reason .failed for \(code)")
            }
        }
        guard case .inFlight = outcome(walletSend(.alreadyBroadcast)) else {
            return XCTFail("an already broadcast send stays in flight")
        }
    }

    /// The one send slot refuses before the send runs (`SendInFlight.isRefusal`): nothing was sent. Another send
    /// holding it reads as an earlier payment; a stopping wallet as a plain failure.
    func testSendSlotRefusalsAreNotSent() {
        guard case .earlierPaymentPending? = assertNotSent(walletSend(.sendInFlight)) else {
            return XCTFail("expected reason .earlierPaymentPending")
        }
        guard case .failed? = assertNotSent(walletSend(.walletStopping)) else {
            return XCTFail("expected reason .failed")
        }
        // Read from a broadcast's error too, or a partial sweep: they prove nothing.
        assertInFlight(walletSend(.dashPayPaymentUnavailable))
        assertInFlight(walletSend(.coinJoinSweepPartial))
    }

    func testBroadcastRejectedIsNotSentRejected() {
        guard case .rejected? = assertNotSent(walletSend(.broadcastRejected)) else {
            return XCTFail("expected reason .rejected")
        }
    }

    func testBroadcastUnknownIsInFlight() {
        assertInFlight(walletSend(.broadcastUnknown))
    }

    func testAlreadyBroadcastIsInFlight() {
        assertInFlight(walletSend(.alreadyBroadcast))
    }

    // MARK: - SwiftDashSDKTransactionSender.SendError

    func testSenderRejectedIsNotSentRejected() {
        let error = SenderError.transactionRejected(txid: "t", reason: Self.rawSdkText)
        guard case .rejected? = assertNotSent(error) else {
            return XCTFail("expected reason .rejected")
        }
    }

    func testSenderStatusUnknownIsInFlight() {
        assertInFlight(SenderError.transactionStatusUnknown(txid: "t", reason: Self.rawSdkText))
    }

    // MARK: - PlatformWalletError

    func testUnconfirmedBroadcastsAreInFlight() {
        assertInFlight(PlatformWalletError.transactionBroadcastUnconfirmed(Self.rawSdkText))
        assertInFlight(PlatformWalletError.shieldedSpendUnconfirmed(Self.rawSdkText))
        assertInFlight(PlatformWalletError.shieldedBroadcastUnconfirmed(Self.rawSdkText))
        assertInFlight(PlatformWalletError.masternodeWithdrawalUnconfirmed(Self.rawSdkText))
    }

    func testAnUnconfirmedResultIsInFlightWithOrWithoutAReceipt() {
        let receipt = VerifiedTransactionReceipt(blockHeight: 14_000, code: 40_105, gasUsed: 5_000_000)
        assertInFlight(SDKError.stateTransitionResultUnconfirmed(Self.rawSdkText))
        assertInFlight(SDKError.stateTransitionResultUnconfirmed(Self.rawSdkText, receipt: receipt))
    }

    func testAssetLockAlreadyConsumedIsInFlight() {
        // The SDK documents it as not proving the operation did not complete.
        assertInFlight(PlatformWalletError.assetLockAlreadyConsumed(Self.rawSdkText))
    }

    // Core network rejection: PlatformWalletResult.swift:633 "Core definitively rejected the transaction and its
    // input reservation was released". Rust classes it not sent; unclassified it proves nothing (in progress).
    func testCoreBroadcastRejectionIsNotSentRejected() {
        guard case .rejected? = assertNotSent(
            PlatformWalletError.transactionBroadcastRejected(Self.rawSdkText, payment: Self.finalNotSent)) else {
            return XCTFail("expected reason .rejected")
        }
        assertInFlight(PlatformWalletError.transactionBroadcastRejected(Self.rawSdkText))
    }

    // The SDK documents a shielded broadcast failure as definitively not executed, notes released and retry safe
    // (platform rs-platform-wallet-ffi/src/error.rs:137): classed not sent, the result offers Retry; unclassified it
    // proves nothing (in progress).
    func testShieldedBroadcastFailureIsNotSentFailed() {
        guard case .failed? = assertNotSent(
            PlatformWalletError.shieldedBroadcastFailed(Self.rawSdkText, payment: Self.notSentClass)) else {
            return XCTFail("expected reason .failed")
        }
        assertInFlight(PlatformWalletError.shieldedBroadcastFailed(Self.rawSdkText))
    }

    // Unclassified, the app keeps a nonce mismatch in progress, as the wallet classes it (maybe sent).
    func testAddressNonceMismatchIsInFlight() {
        assertInFlight(PlatformWalletError.addressNonceMismatch(Self.rawSdkText))
        assertInFlight(PlatformWalletError.addressNonceMismatch(Self.rawSdkText, payment: .maybeSent))
    }

    // MARK: - The wallet's payment class decides first

    private static let heldLock = PlatformPaymentClass(
        delivery: .lockHeld(AssetLockBuiltOutPoint(rawBytes: Data(repeating: 0xab, count: 36))!), isRetryable: false)
    private static let notSentClass = PlatformPaymentClass(delivery: .notSent, isRetryable: true)
    private static let finalNotSent = PlatformPaymentClass(delivery: .notSent, isRetryable: false)

    /// A case the app reads as not sent is in progress when the wallet classes it maybe sent: a resumed tracked lock
    /// refused for too many inputs, or any not-sent case the dispatch wrapper re-classes after the payment may have
    /// left. Retry could fund a second lock.
    func testANotSentCaseClassedMaybeSentIsInFlight() {
        let reclassed: [PlatformWalletError] = [
            .assetLockTooManyInputs(Self.rawSdkText, payment: .maybeSent),
            .signingKeyUnavailable(Self.rawSdkText, payment: .maybeSent),
            .invalidNetwork(Self.rawSdkText, payment: .maybeSent),
            .shieldedInsufficientBalance(Self.rawSdkText, payment: .maybeSent),
            .staleReservationToken(Self.rawSdkText, payment: .maybeSent),
            .transactionBroadcastRejected(Self.rawSdkText, payment: .maybeSent),
        ]
        for error in reclassed { assertInFlight(error) }
    }

    /// A held lock goes on only by resuming it: never a not-sent outcome with Retry, whatever the case.
    func testAHeldLockIsInFlight() {
        assertInFlight(PlatformWalletError.assetLockTooManyInputs(Self.rawSdkText, payment: Self.heldLock))
        assertInFlight(PlatformWalletError.signingKeyUnavailable(Self.rawSdkText, payment: Self.heldLock))
    }

    /// Classed not sent and retryable, it is not sent, also on a case the app reads as in progress when unclassified;
    /// the case only picks the reason's words.
    func testAFailureClassedNotSentIsNotSentWithTheCasesWords() {
        guard case .rejected? = assertNotSent(
            PlatformWalletError.transactionBroadcastRejected(Self.rawSdkText, payment: Self.notSentClass)) else {
            return XCTFail("expected reason .rejected")
        }
        guard case .failed? = assertNotSent(
            PlatformWalletError.walletOperation(Self.rawSdkText, payment: Self.notSentClass)) else {
            return XCTFail("expected reason .failed for a case the app reads as in progress")
        }
    }

    /// Classed not sent, a code that names its own refusal is not sent, with the case's words, whether or not the
    /// wallet would run the same call again (Retry starts a new attempt from Send).
    func testANotSentClassOnACodeOfItsOwnIsNotSent() {
        for isRetryable in [false, true] {
            let payment = PlatformPaymentClass(delivery: .notSent, isRetryable: isRetryable)
            let cases: [(PlatformWalletError, String)] = [
                (.coreInsufficientFunds(Self.rawSdkText, payment: payment), "failed"),
                (.transactionBroadcastRejected(Self.rawSdkText, payment: payment), "rejected"),
                (.signingKeyUnavailable(Self.rawSdkText, payment: payment), "signingKeyUnavailable"),
                (.assetLockTooManyInputs(Self.rawSdkText, payment: payment), "failed"),
                (.invalidParameter(Self.rawSdkText, payment: payment), "failed"),
                (.shieldedWithdrawalAmountOutOfRange(Self.rawSdkText, payment: payment), "amountOutOfRange"),
                (.withdrawalAmountOutOfRange(Self.rawSdkText, payment: payment), "failed"),
                (.shieldedPlanChanged(Self.rawSdkText, payment: payment), "failed"),
                (.networkProtocolVersionUnsupported(Self.rawSdkText, payment: payment), "failed"),
            ]
            for (error, words) in cases {
                XCTAssertEqual(assertNotSent(error)?.category, words, "\(error)")
            }
        }
    }

    /// Classed not sent, a refusal another payment may cause is in progress: that payment may be this same one. The
    /// codes of that group always; the codes the FFI folds unnamed failures into (`walletOperation`, `unknown`; an
    /// input still held by an earlier broadcast reaches Swift under either, depending on the mapper) unless the wallet
    /// allows running it again.
    func testANotSentRefusalAnotherPaymentMayCauseIsInFlight() {
        let again = PlatformPaymentClass(delivery: .notSent, isRetryable: true)
        let notAgain = PlatformPaymentClass(delivery: .notSent, isRetryable: false)
        let folded: [(PlatformPaymentClass) -> PlatformWalletError] = [
            { .walletOperation(Self.rawSdkText, payment: $0) },
            { .unknown(Self.rawSdkText, payment: $0) },
        ]
        for make in folded {
            XCTAssertEqual(assertNotSent(make(again))?.category, "failed", "\(make(again))")
            assertInFlight(make(notAgain))
            assertInFlight(CoordinatorError.transferFailed(make(notAgain)))
        }
        // A code of its own carries only refusals another payment causes, so the retry flag does not decide.
        for payment in [notAgain, again] {
            let blocked: [PlatformWalletError] = [
                .shieldedTipPending(Self.rawSdkText, payment: payment),
                .shieldedIdentityDebitPending(Self.rawSdkText, payment: payment),
                .privateContactRequestPending(Self.rawSdkText, payment: payment),
                .publicContactRequestUnconfirmed(Self.rawSdkText, payment: payment),
                .shieldedRecoveryCorrupted(Self.rawSdkText, payment: payment),
                .shieldedRecoveryKeysRequired(Self.rawSdkText, payment: payment),
            ]
            for error in blocked { assertInFlight(error) }
        }
        assertInFlight(PlatformWalletError.shieldedTipPending(Self.rawSdkText))
        assertInFlight(PlatformWalletError.shieldedIdentityDebitPending(Self.rawSdkText))
    }

    /// The class reaches through the coordinator's wrapper too.
    func testTheClassDecidesThroughTheCoordinatorsWrapper() {
        assertInFlight(CoordinatorError.transferFailed(
            PlatformWalletError.assetLockTooManyInputs(Self.rawSdkText, payment: .maybeSent)))
    }

    // Auth precedes build and sign, so it is pre-broadcast; the executor filters cancel before mapping.
    func testAuthErrorsAreNotSentFailed() {
        let errors: [Error] = [
            walletSend(.authenticationCancelled), walletSend(.authenticationFailed),
            CoordinatorError.authCancelled, CoordinatorError.authFailed,
        ]
        for error in errors {
            guard case .failed? = assertNotSent(error) else {
                return XCTFail("expected reason .failed for \(error)")
            }
        }
    }

    func testSenderPreparationFailuresAreNotSent() {
        XCTAssertNotNil(assertNotSent(SenderError.walletNotReady(Self.rawSdkText)))
        XCTAssertNotNil(assertNotSent(SenderError.invalidInput(Self.rawSdkText)))
        XCTAssertNotNil(assertNotSent(SenderError.failedBeforeSubmit(NSError(domain: "sdk", code: 1))))
    }

    // After the asset lock is built (ShieldedTransferCoordinator.CoordinatorError drain cases).
    func testDrainRecipientErrorsAreInFlight() {
        assertInFlight(CoordinatorError.drainRecipientUnknown)
        assertInFlight(CoordinatorError.drainRecipientUnavailable)
    }

    func testTransferFailedMapsTheWrappedErrorRecursively() {
        let inner = PlatformWalletError.transactionBroadcastRejected(Self.rawSdkText, payment: Self.finalNotSent)
        let rejected = CoordinatorError.transferFailed(inner)
        guard case .rejected? = assertNotSent(rejected) else {
            return XCTFail("expected reason .rejected")
        }
        assertInFlight(CoordinatorError.transferFailed(PlatformWalletError.transactionBroadcastRejected(Self.rawSdkText)))
        assertInFlight(CoordinatorError.transferFailed(PlatformWalletError.addressNonceMismatch(Self.rawSdkText)))
    }

    /// Classed not sent, a missing signing key gets its own words; unclassified it proves nothing (in progress).
    func testSigningKeyUnavailableIsNotSentSigningKeyUnavailable() {
        let error = PlatformWalletError.signingKeyUnavailable(Self.rawSdkText, payment: Self.finalNotSent)
        guard case .signingKeyUnavailable? = assertNotSent(error) else {
            return XCTFail("expected reason .signingKeyUnavailable")
        }
        assertInFlight(PlatformWalletError.signingKeyUnavailable(Self.rawSdkText))
    }

    /// Refusals Rust classes not sent before the network are not sent; the same cases unclassified prove nothing.
    func testRefusedBeforeNetworkIsNotSent() {
        let refusals: [(PlatformPaymentClass?) -> PlatformWalletError] = [
            { .staleReservationToken(Self.rawSdkText, payment: $0) },
            { .coreInsufficientFunds(Self.rawSdkText, payment: $0) },
            { .shieldedNoRecordedAnchor(Self.rawSdkText, payment: $0) },
        ]
        for make in refusals {
            XCTAssertEqual(assertNotSent(make(Self.finalNotSent)), .failed, "\(make(Self.finalNotSent))")
            assertInFlight(make(nil))
        }
    }

    func testUnlistedPlatformWalletErrorIsInFlight() {
        assertInFlight(PlatformWalletError.walletOperation(Self.rawSdkText))
    }

    /// Classed not sent, an identity Platform does not know gets its own words; unclassified it proves nothing.
    func testIdentityNotFoundIsNotSentIdentityNotFound() {
        guard case .identityNotFound? = assertNotSent(
            PlatformWalletError.identityNotFound(Self.rawSdkText, payment: Self.finalNotSent)) else {
            return XCTFail("expected .identityNotFound")
        }
        assertInFlight(PlatformWalletError.identityNotFound(Self.rawSdkText))
    }

    /// The address top-ups read the identity from Platform before signing (dashpay/platform#5860): a failed read
    /// (80) Rust classes not sent sent nothing, so Send offers Retry instead of "Send in progress"; unclassified it
    /// proves nothing.
    func testIdentityLookupFailedIsNotSentFailed() {
        guard case .failed? = assertNotSent(
            PlatformWalletError.identityLookupFailed(Self.rawSdkText, payment: Self.finalNotSent)) else {
            return XCTFail("expected .failed for identityLookupFailed")
        }
        assertInFlight(PlatformWalletError.identityLookupFailed(Self.rawSdkText))
    }

    /// Classed not sent, these refusals are plain failures; unclassified they prove nothing.
    func testOtherRefusalsProvenBeforeSubmissionAreNotSentFailed() {
        guard case .failed? = assertNotSent(
            PlatformWalletError.invalidNetwork(Self.rawSdkText, payment: Self.finalNotSent)) else {
            return XCTFail("expected .failed for invalidNetwork")
        }
        guard case .failed? = assertNotSent(
            PlatformWalletError.shieldedInsufficientBalance(Self.rawSdkText, payment: Self.finalNotSent)) else {
            return XCTFail("expected .failed for shieldedInsufficientBalance")
        }
        assertInFlight(PlatformWalletError.invalidNetwork(Self.rawSdkText))
        assertInFlight(PlatformWalletError.shieldedInsufficientBalance(Self.rawSdkText))
    }

    /// A Shielded spend plan's own refusal (`ShieldedSpendPlanRefused`, only a plan ran) is not sent with its reason;
    /// the planning reading (`ShieldedRefusal.read`) is the only producer.
    func testARefusedShieldedSpendPlanIsNotSentWithItsReason() {
        XCTAssertEqual(assertNotSent(ShieldedSpendPlanRefused(reason: .needsRecovery)), .needsRecovery)
        XCTAssertEqual(assertNotSent(ShieldedSpendPlanRefused(reason: .failed)), .failed)
        XCTAssertEqual(assertNotSent(ShieldedSpendPlanRefused(reason: .shieldedNeedsUpdate)), .shieldedNeedsUpdate)
        XCTAssertEqual(NotSentReason.needsRecovery.localizedMessage, ShieldedRefusal.needsRecoveryText)
        XCTAssertEqual(NotSentReason.shieldedNeedsUpdate.localizedMessage, ShieldedRefusal.permanentText)
        XCTAssertEqual(ShieldedSpendPlanRefused(reason: .needsRecovery).errorDescription,
                       NotSentReason.needsRecovery.localizedMessage)
    }

    func testRefusalsNotProvenBeforeSubmissionStayInFlight() {
        assertInFlight(PlatformWalletError.invalidParameter(Self.rawSdkText))
        assertInFlight(PlatformWalletError.invalidIdentifier(Self.rawSdkText))
        assertInFlight(PlatformWalletError.identityBalanceUnavailable(Self.rawSdkText))
        // The Rust `IdentityNotFound` reaches Swift as `.unknown` at the pin; on the Core -> Identity top-up it can
        // follow the asset-lock broadcast.
        assertInFlight(PlatformWalletError.unknown("Identity not found: \(Self.rawSdkText)"))
    }

    // MARK: - ShieldedTransferCoordinator.CoordinatorError

    func testShieldedSweepWaitingIsNotSentEarlierPaymentPending() {
        guard case .earlierPaymentPending? = assertNotSent(CoordinatorError.shieldedSweepWaiting(1000)) else {
            return XCTFail("expected reason .earlierPaymentPending")
        }
    }

    func testCoordinatorPreflightFailuresAreNotSent() {
        let errors: [CoordinatorError] = [
            .noWallet, .noShieldedAddress, .shieldedBalanceUnavailable,
            .platformShieldCapacityChanged(maxShieldableCredits: nil), .coinJoinDrainRequiresSync,
        ]
        for error in errors {
            XCTAssertNotNil(assertNotSent(error), "\(error)")
        }
    }

    // Thrown by `performAssetLock` / `performFundPlatform` before any asset lock is built
    // (ShieldedTransferCoordinator.swift: noManager :1747, noNetwork :1753, noModelContainer :1756 in
    // `resolveBasicEnvironment`, which both call before authorizing; shieldedPoolFeeUnavailable :713 before
    // authorizing and :766 before the SDK call; addressFundingFeeUnavailable :1428 before authorizing; walletReloading
    // when `beginFundingCall` is refused, before authorizing).
    func testErrorsThrownBeforeTheAssetLockIsBuiltAreNotSentFailed() {
        let errors: [CoordinatorError] = [
            .noManager, .noNetwork, .noModelContainer, .shieldedPoolFeeUnavailable, .addressFundingFeeUnavailable,
            .walletReloading,
        ]
        for error in errors {
            guard case .failed? = assertNotSent(error) else {
                XCTFail("expected reason .failed for \(error)")
                continue
            }
        }
    }

    // Thrown by the Shielded/Platform-source `perform*` calls before `authorize()` and before the phase advances to
    // proving/broadcasting (ShieldedTransferCoordinator.swift: noReceiveAddress :1252 and :1579, noPlatformAddress
    // :1357, shieldedSweepChanged :1231 :1337 :1647, shieldedAmountExceedsBundle :525
    // from `rejectIfAboveSpendCeiling`, withdrawalAboveMaximum from `rejectIfOutsideWithdrawalRange`; below the range it
    // is not sent below the minimum).
    func testShieldedAndPlatformSourceErrorsBeforeAuthorizeAreNotSentFailed() {
        let errors: [CoordinatorError] = [
            .noReceiveAddress, .noPlatformAddress, .shieldedAmountExceedsBundle(1_000), .withdrawalAboveMaximum,
        ]
        for error in errors {
            guard case .failed? = assertNotSent(error) else {
                XCTFail("expected reason .failed for \(error)")
                continue
            }
        }
        XCTAssertEqual(assertNotSent(CoordinatorError.withdrawalBelowMinimum), .belowMinimum)
        XCTAssertEqual(assertNotSent(TransferStoppedBeforeLock(underlying: CoordinatorError.withdrawalBelowMinimum)),
                       .belowMinimum, "the same reason however it arrives")
    }

    /// A Max the route cannot confirm at send is a Max not confirmed (Send failed re-plans it), from every place the
    /// error can arrive: on its own, and stopped before a Core to Shielded lock. Each of these is thrown only for a
    /// Max: the drain's quote moved or could not be read again, a Shielded sweep re-priced (`submittableAmount` with
    /// `sweepAll`).
    func testErrorsThrownOnlyForAMaxAreAMaxNotConfirmed() {
        let maxOnly: [CoordinatorError] = [
            .drainBalanceChanged, .drainPreviewUnreadable(NSError(domain: "read", code: 1)), .shieldedSweepChanged,
        ]
        for error in maxOnly {
            XCTAssertEqual(assertNotSent(error), .balanceChanged, "\(error)")
            XCTAssertEqual(assertNotSent(TransferStoppedBeforeLock(underlying: error)), .balanceChanged, "\(error)")
        }
    }

    /// The Platform to Shielded capacity check at send fails a typed amount too: alone it is a plain failure, never "the
    /// maximum could not be confirmed"; the executor reads it as a Max not confirmed only for a Max on that route.
    func testTheShieldCapacityCheckIsAMaxNotConfirmedOnlyForAPlatformToShieldedMax() {
        let capacityErrors: [CoordinatorError] = [
            .platformShieldCapacityChanged(maxShieldableCredits: 5), .platformShieldCapacityChanged(maxShieldableCredits: nil),
            .platformShieldPreflightFailed(NSError(domain: "preflight", code: 1)),
            .platformFeeUnavailable, .platformFeeRose(feeCredits: 5),
        ]
        for error in capacityErrors {
            XCTAssertEqual(assertNotSent(error), .failed, "a typed amount: \(error)")
            XCTAssertEqual(assertNotSent(TransferStoppedBeforeLock(underlying: error)), .failed, "\(error)")
            let max = LiveShieldedPlatformSend.maxRead(error, route: .platformToShielded, isMax: true)
            XCTAssertEqual(assertNotSent(max), .balanceChanged, "a Max: \(error)")
            let typed = LiveShieldedPlatformSend.maxRead(error, route: .platformToShielded, isMax: false)
            XCTAssertEqual(assertNotSent(typed), .failed, "\(error)")
            let otherRoute = LiveShieldedPlatformSend.maxRead(error, route: .platformToPlatform, isMax: true)
            XCTAssertEqual(assertNotSent(otherRoute), .failed, "\(error)")
        }
        // Any other failure of a Platform to Shielded Max keeps its own reading.
        let auth = LiveShieldedPlatformSend.maxRead(
            CoordinatorError.authCancelled, route: .platformToShielded, isMax: true)
        XCTAssertEqual(assertNotSent(auth), .failed)
    }

    /// A Shielded spend the network refused while the SDK keeps its notes held is never "nothing was sent", however the
    /// error arrives; its code stays, for the notice.
    func testARefusedShieldedSpendWithHeldNotesKeepsItsCode() {
        let refused = CoordinatorError.shieldedSpendRefused(code: 10_500)
        let read = LiveCoreTwoStepSend.verdictRead(refused, sentNothing: false)
        for error in [refused as Error, PaymentMayHaveLeft(underlying: refused), read,
                      TransferStoppedBeforeLock(underlying: refused)] {
            guard case .heldRefusal(10_500) = SendOutcome(error: error) else {
                XCTFail("\(error): \(SendOutcome(error: error))")
                continue
            }
        }
        XCTAssertEqual(SendOutcome(error: refused).logName, "heldRefusal(10500)")
    }

    /// Refusals of the coordinator before a Shielded spend reserves or sends anything.
    func testAShieldedSpendRefusedBeforeItStartsIsNotSent() {
        for error in [CoordinatorError.shieldedPlanChanged, .shieldedPoolTooSmall(current: 3)] {
            XCTAssertEqual(assertNotSent(error), .failed, "\(error)")
            XCTAssertEqual(assertNotSent(TransferStoppedBeforeLock(underlying: error)), .failed, "\(error)")
        }
    }

    /// A Shielded spend's SDK plan that no longer holds at send (`shieldedPlanChanged`), read as the base reads every
    /// execute failure (#1642): classed not sent, a Max is a Max not confirmed (Send failed, the Max planned again) and
    /// a typed amount a plain failure; unclassified or classed maybe sent, it stays in progress, Max or not. The plan's
    /// other refusals keep the base reading too, with a withdrawal outside its bounds named where it is not sent.
    func testAChangedShieldedPlanIsAMaxNotConfirmedOnlyForAShieldedMaxTheWalletClassesNotSent() {
        let shieldedRoutes: [SendRoute] = [.shieldedToCore, .shieldedToShielded, .shieldedToPlatform, .shieldedToIdentity]
        let changed = CoordinatorError.transferFailed(
            PlatformWalletError.shieldedPlanChanged(Self.rawSdkText, payment: Self.notSentClass))
        for route in shieldedRoutes {
            let max = LiveShieldedPlatformSend.maxRead(changed, route: route, isMax: true)
            XCTAssertEqual(assertNotSent(max), .balanceChanged, "a Max: \(route)")
            let typed = LiveShieldedPlatformSend.maxRead(changed, route: route, isMax: false)
            XCTAssertEqual(assertNotSent(typed), .failed, "typed: \(route)")
        }
        for payment in [nil, PlatformPaymentClass(delivery: .maybeSent, isRetryable: false)] {
            let undecided = CoordinatorError.transferFailed(
                PlatformWalletError.shieldedPlanChanged(Self.rawSdkText, payment: payment))
            for isMax in [true, false] {
                assertInFlight(LiveShieldedPlatformSend.maxRead(undecided, route: .shieldedToCore, isMax: isMax))
            }
        }
        let outside = CoordinatorError.transferFailed(
            PlatformWalletError.shieldedWithdrawalAmountOutOfRange(Self.rawSdkText, payment: Self.notSentClass))
        XCTAssertEqual(assertNotSent(LiveShieldedPlatformSend.maxRead(outside, route: .shieldedToCore, isMax: true)),
                       .amountOutOfRange)
        assertInFlight(PlatformWalletError.shieldedWithdrawalAmountOutOfRange(Self.rawSdkText))
        assertInFlight(PlatformWalletError.shieldedSpendTooManyNotes(Self.rawSdkText))
        XCTAssertEqual(assertNotSent(PlatformWalletError.shieldedSpendTooManyNotes(
            Self.rawSdkText, payment: Self.notSentClass)), .failed)
    }

    // `highestBalanceRow` (PlatformAddressSyncCoordinator.swift:742, called by `transfer` and `withdrawAllToCore`
    // before the signer or the SDK call) and `withdrawToCore` (:863, before `addressWallet.withdraw`) throw
    // `noFundedAddress` before anything is signed or submitted. `mnemonicUnavailable` and `keyDecodeFailed` are
    // thrown nowhere in the app sources, so their own answer (`isRaisedBeforeItsSDKCall`, the one every reader uses)
    // proves nothing and they stay `inFlight`.
    func testNoFundedPlatformAddressIsNotSentFailed() {
        guard case .failed? = assertNotSent(PlatformAddressSyncCoordinator.SendError.noFundedAddress) else {
            return XCTFail("expected reason .failed")
        }
        for error: PlatformAddressSyncCoordinator.SendError in [.mnemonicUnavailable, .keyDecodeFailed("x")] {
            XCTAssertFalse(error.isRaisedBeforeItsSDKCall, "\(error)")
            assertInFlight(error)
        }
    }

    // `AssetLockInputLimit.requireFits` refuses before authorizing and before any lock
    // (ShieldedTransferCoordinator.swift :733 and :1437); the error says nothing was broadcast.
    func testTooManyInputsRefusalIsNotSentFailed() {
        let check = AssetLockInputLimit.Check(
            amountDuffs: 1_000_000, inputBudget: AssetLockInputPolicy.platformInputBudget)
        guard case .failed? = assertNotSent(AssetLockInputLimit.TooManyInputsError(check: check)) else {
            return XCTFail("expected reason .failed")
        }
    }

    // `BIP70PaymentService` throws `.expired` before it claims, POSTs or broadcasts anything.
    func testExpiredPaymentRequestIsNotSentExpiredWithAMessage() throws {
        let reason = try XCTUnwrap(assertNotSent(BIP70Error.expired))

        XCTAssertEqual(reason.category, "expired")
        XCTAssertFalse(reason.localizedMessage.isEmpty)
    }

    func testTransferFailedWrappingUnconfirmedIsInFlight() {
        assertInFlight(CoordinatorError.transferFailed(PlatformWalletError.shieldedSpendUnconfirmed(Self.rawSdkText)))
    }

    // MARK: - Unknown errors

    func testUnknownErrorIsInFlight() {
        struct Unlisted: Error {}
        assertInFlight(Unlisted())
        assertInFlight(NSError(domain: "unlisted.domain", code: 42))
        assertInFlight(NSError(domain: Self.walletSendDomain, code: 9999))
    }

    func testTransferFailedWrappingUnknownIsInFlight() {
        struct Unlisted: Error {}
        assertInFlight(CoordinatorError.transferFailed(Unlisted()))
    }

    // MARK: - Localized text

    func testEveryNotSentReasonHasLocalizedTextWithoutRawSdkText() {
        let errors: [Error] = [
            walletSend(.offline), walletSend(.broadcastRejected),
            PlatformWalletError.transactionBroadcastRejected(Self.rawSdkText, payment: Self.finalNotSent),
            PlatformWalletError.signingKeyUnavailable(Self.rawSdkText, payment: Self.finalNotSent),
            CoordinatorError.shieldedSweepWaiting(1000),
            PlatformWalletError.coreInsufficientFunds(Self.rawSdkText, payment: Self.finalNotSent),
            PlatformWalletError.identityNotFound(Self.rawSdkText, payment: Self.finalNotSent),
        ]
        for error in errors {
            guard let reason = assertNotSent(error) else { continue }
            XCTAssertFalse(reason.localizedMessage.isEmpty, "\(error)")
            XCTAssertFalse(reason.localizedMessage.contains(Self.rawSdkText), "raw SDK text leaked for \(error)")
        }
    }

    func testMinimumAmountRefusalIsNotSentBelowMinimumWithAMessage() throws {
        let reason = try XCTUnwrap(assertNotSent(MinimumAmountRefusal(minimumCredits: 1_000_000)))

        XCTAssertEqual(reason.category, "belowMinimum")
        XCTAssertFalse(reason.localizedMessage.isEmpty)
    }

    // MARK: - The outcome log line (SendDecision)

    func testTheLineOfATypedErrorNamesTheRouteTheTypeTheCaseAndTheOutcome() {
        let line = SendDecision.decided(by: CoordinatorError.noWallet).logLine(route: .shieldedToCore, isMax: false)
        XCTAssertEqual(
            line,
            "External send outcome: notSent(failed) route=shieldedToCore max=false "
                + "cause=ShieldedTransferCoordinator.CoordinatorError.noWallet")
    }

    func testTheLineOfAnUntypedNSErrorNamesItsDomainAndCodeOnly() {
        let decision = SendDecision.decided(by: walletSend(.broadcastUnknown))
        let line = decision.logLine(route: .coreToCore, isMax: true)
        XCTAssertEqual(
            line,
            "External send outcome: inFlight route=coreToCore max=true "
                + "cause=NSError(\(Self.walletSendDomain):\(WalletSendCode.broadcastUnknown.rawValue))")
        XCTAssertFalse(line.contains(Self.rawSdkText), line)
    }

    func testTheLineOfACaseWithAStringPayloadLeavesThePayloadOut() {
        let error = CoordinatorError.transferFailed(PlatformWalletError.walletOperation(Self.rawSdkText))
        let line = SendDecision.decided(by: error).logLine(route: .shieldedToCore, isMax: false)
        XCTAssertEqual(
            line,
            "External send outcome: inFlight route=shieldedToCore max=false "
                + "cause=ShieldedTransferCoordinator.CoordinatorError.transferFailed("
                + "PlatformWalletError.walletOperation)")
        XCTAssertFalse(line.contains(Self.rawSdkText), line)
        XCTAssertEqual(
            SendDecision.errorName(SenderError.transactionRejected(txid: "t", reason: Self.rawSdkText)),
            "SwiftDashSDKTransactionSender.SendError.transactionRejected")
        XCTAssertEqual(SendDecision.errorName(MinimumAmountRefusal(minimumCredits: 123_456)), "MinimumAmountRefusal")
    }

    func testTheLineOfAHandedOverFailureIsInFlightAndSaysWhy() {
        // Proven unsent on its own, but the seam handed the spend over.
        let decision = SendDecision.decided(by: CoordinatorError.authCancelled, after: .handedOver)
        guard case .inFlight = decision.outcome else { return XCTFail("\(decision.outcome)") }
        XCTAssertEqual(
            decision.logLine(route: .platformToCore, isMax: false),
            "External send outcome: inFlight route=platformToCore max=false "
                + "cause=ShieldedTransferCoordinator.CoordinatorError.authCancelled after=handedOver")
    }

    /// The identity top-up from Platform credits plans its inputs before any credits move.
    func testATopUpPlanningRefusalIsNotSentAndNamedWithoutItsFigures() {
        let error = PlatformPaymentIdentityFundingPolicy.PlanningError.insufficient(required: 7_654_321, available: 12)
        guard case .failed? = assertNotSent(error) else { return XCTFail("expected reason .failed") }
        XCTAssertEqual(
            SendDecision.errorName(error), "PlatformPaymentIdentityFundingPolicy.PlanningError.insufficient")
    }

    /// The refusal of a Platform recipient by the network's version (ADR-0102) is not sent, in its own words, bare or
    /// in the coordinator's wrapper; a lock whose own remainder address needs the unknown version is the same refusal.
    func testARefusedPlatformRecipientIsNotSentWithItsReason() {
        typealias Refusal = PlatformRecipientPolicy.Refusal
        let table: [(Error, Refusal)] = [
            (Refusal.retired, .retired), (Refusal.notActiveYet, .notActiveYet), (Refusal.versionUnknown, .versionUnknown),
            (PlatformRecipientPolicy.OwnFundingRefusal.versionUnknown, .versionUnknown)
        ]
        for (error, refusal) in table {
            for thrown in [error, CoordinatorError.transferFailed(error)] {
                guard case .platformRecipient(refusal)? = assertNotSent(thrown) else {
                    return XCTFail("expected platformRecipient(\(refusal)) for \(thrown)")
                }
                XCTAssertTrue(SpendFailureProof.sentNothing(thrown, afterSpendCall: true), "\(thrown)")
            }
            XCTAssertEqual(NotSentReason.platformRecipient(refusal).localizedMessage, refusal.localizedDescription)
        }
        XCTAssertEqual(NotSentReason.platformRecipient(.retired).category, "platformRecipient.retired")
    }

    func testTheLineOfAnOutcomeWithoutAnErrorHasNoCause() {
        XCTAssertEqual(
            SendDecision(.sent).logLine(route: .identityToIdentity, isMax: false),
            "External send outcome: sent route=identityToIdentity max=false")
    }
}
