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

/// The lock-held sheet's Finish: it resumes the held lock through the resume seam (in the app,
/// `AssetLockRecoveryService.retry`, the Rebroadcast resume) and reports what the resume established. The seam is a
/// fake; the ViewModel is the real one.
@MainActor
final class SendLockHeldViewModelTests: XCTestCase {
    private struct ResumeFailure: Error {}

    private final class FakeResumer: HeldAssetLockResuming {
        var result: Result<AssetLockRecoveryService.Outcome, Error> = .success(.completed)
        private(set) var resumed: [HeldAssetLock] = []
        /// Runs inside `resume`, before it answers.
        var onResume: (() async -> Void)?

        func resume(_ lock: HeldAssetLock) async throws -> AssetLockRecoveryService.Outcome {
            resumed.append(lock)
            await onResume?()
            return try result.get()
        }
    }

    private let lock = HeldAssetLock(fundingTypeRaw: 5, txidWire: Data(repeating: 0x2A, count: 32), vout: 1)
    private let resumer = FakeResumer()
    private var results: [SendLockHeldViewModel.Result] = []

    private func makeViewModel() -> SendLockHeldViewModel {
        let viewModel = SendLockHeldViewModel(lock: lock, resumer: resumer)
        viewModel.onFinished = { [unowned self] in results.append($0) }
        return viewModel
    }

    func testLiveResumerPassesTheHeldOutpointAndFundingTypeToTheRetry() async throws {
        for fundingTypeRaw in [4, 5] {
            let held = HeldAssetLock(fundingTypeRaw: fundingTypeRaw, txidWire: Data(repeating: 0x2A, count: 32), vout: 3)
            var calls: [(Int, Data, UInt32)] = []
            let live = LiveHeldAssetLockResumer { type, txid, vout in
                calls.append((type, txid, vout))
                return .completed
            }

            let outcome = try await live.resume(held)

            XCTAssertEqual(outcome, .completed)
            XCTAssertEqual(calls.count, 1)
            XCTAssertEqual(calls.first?.0, fundingTypeRaw)
            XCTAssertEqual(calls.first?.1, held.txidWire)
            XCTAssertEqual(calls.first?.2, 3)
        }
    }

    func testFinishResumesTheHeldLockAndReportsCompleted() async {
        let viewModel = makeViewModel()

        await viewModel.finish()

        XCTAssertEqual(resumer.resumed, [lock])
        XCTAssertEqual(results, [.completed])
        XCTAssertEqual(viewModel.state, .ready)
    }

    func testAnUnconfirmedResumeReportsWhatTheResumeEstablished() async {
        let cases: [(AssetLockRecoveryService.Outcome, String)] = [
            (.addedToOwnShielded, "Funds added to your Shielded balance"),
            (.completionUnconfirmed, "Couldn't confirm the transfer finished. Check it in the original transaction's details."),
            (.submittedAwaitingSync, "Submitted — waiting for the network to confirm"),
        ]
        for (outcome, text) in cases {
            results = []
            resumer.result = .success(outcome)
            await makeViewModel().finish()
            XCTAssertEqual(results, [.info(text)], "\(outcome)")
        }
    }

    /// Backing out of the PIN prompt is not a failure: the sheet stays as it was and Finish can be tapped again.
    func testACancelledPromptLeavesTheSheetReady() async {
        resumer.result = .failure(DWIdentityAuthorizer.AuthError.cancelled)
        let viewModel = makeViewModel()

        await viewModel.finish()

        XCTAssertEqual(viewModel.state, .ready)
        XCTAssertNil(viewModel.failureMessage)
        XCTAssertTrue(results.isEmpty)
    }

    func testAFailedResumeKeepsTheSheetWithItsFailureAndFinishAgainResumesTheSameLock() async {
        resumer.result = .failure(ResumeFailure())
        let viewModel = makeViewModel()

        await viewModel.finish()

        XCTAssertEqual(viewModel.state, .failed)
        XCTAssertNotNil(viewModel.failureMessage)
        XCTAssertTrue(results.isEmpty)

        resumer.result = .success(.completed)
        await viewModel.finish()

        XCTAssertEqual(resumer.resumed, [lock, lock])
        XCTAssertEqual(results, [.completed])
    }

    /// Another attempt is consuming the lock now: a refusal that can change, so the sheet keeps Try again.
    func testAResumeRefusedAsInProgressKeepsTryAgain() async {
        resumer.result = .failure(AssetLockRecoveryService.RecoveryError.inProgress("busy"))
        let viewModel = makeViewModel()

        await viewModel.finish()

        XCTAssertEqual(viewModel.failureMessage, "busy", "the coordinator's text, not the plain failure")
        XCTAssertTrue(results.isEmpty)
    }

    /// After the holder left the sheet every ending is reported once through `onLateResult`, never `onFinished`.
    func testEveryEndingAfterTheHolderLeftIsReportedOnceLate() async {
        let cases: [(Result<AssetLockRecoveryService.Outcome, Error>, ExternalSendFlow.Finish)] = [
            (.success(.completed), .success(.toast(message: "Sent"), txidWire: nil, callbackURL: nil)),
            (.success(.submittedAwaitingSync), .toast(title: "", message: "Submitted — waiting for the network to confirm")),
            (.failure(AssetLockRecoveryService.RecoveryError.failed("x")), SendLockHeldViewModel.leftFinish),
            (.failure(DWIdentityAuthorizer.AuthError.cancelled), SendLockHeldViewModel.leftFinish),
            (.failure(AssetLockRecoveryService.RecoveryError.inProgress("busy")), SendLockHeldViewModel.leftFinish),
            (.failure(AssetLockRecoveryService.RecoveryError.unsupportedRoute), .toast(
                title: "", message: "This transfer can't be finished here. Check it in the original transaction's details.")),
        ]
        for (outcome, expected) in cases {
            results = []
            resumer.result = outcome
            let viewModel = makeViewModel()
            var late: [ExternalSendFlow.Finish] = []
            viewModel.onLateResult = { late.append($0) }
            resumer.onResume = { XCTAssertTrue(viewModel.leave(), "a Finish runs") }

            await viewModel.finish()
            await viewModel.finish()

            XCTAssertEqual(late, [expected], "\(outcome)")
            XCTAssertTrue(results.isEmpty, "\(outcome)")
        }
        resumer.onResume = nil
    }

    /// The lock's recorded recipient refuses the resume: Try again could never pass, so the sheet ends with where to
    /// look instead of offering it again.
    func testARecipientRefusalEndsTheSheetInsteadOfOfferingTryAgain() async {
        let refusals: [Error] = [
            ShieldedTransferCoordinator.CoordinatorError.resumeRecipientMismatch,
            ShieldedTransferCoordinator.CoordinatorError.drainRecipientUnknown,
            PlatformWalletError.assetLockRecipientMismatch("x"),
            ShieldedTransferCoordinator.CoordinatorError.transferFailed(PlatformWalletError.assetLockRecipientMismatch("x")),
            ShieldedTransferCoordinator.CoordinatorError.assetLockRowMissing,
            PlatformWalletError.assetLockNotTracked("x"),
        ]
        for refusal in refusals {
            results = []
            resumer.result = .failure(AssetLockRecoveryService.RecoveryError.failed("x", underlying: refusal))
            let viewModel = makeViewModel()

            await viewModel.finish()

            XCTAssertNil(viewModel.failureMessage, "\(refusal)")
            XCTAssertEqual(results, [.info(
                "This transfer can't be finished here. Check it in the original transaction's details.")], "\(refusal)")
        }
    }

    /// A lock that pays someone else and records no recipient now can never be finished: a Platform funding without
    /// its recipients and an unbound top-up without its identity end the sheet, wrapped by the recovery or thrown as
    /// they are (the identity top-up resume rethrows the SDK's error); a recipients read that failed keeps Try again.
    func testALockWithoutItsRecipientEndsTheSheetWrappedOrNot() async {
        let refusals: [Error] = [
            PlatformAddressSyncCoordinator.SendError.externalLockWithoutRecipients,
            ShieldedTransferCoordinator.CoordinatorError.transferFailed(
                PlatformAddressSyncCoordinator.SendError.externalLockWithoutRecipients),
            PlatformWalletError.assetLockRecipientUnknown("x"),
        ]
        for refusal in refusals {
            for thrown in [AssetLockRecoveryService.RecoveryError.failed("x", underlying: refusal), refusal] {
                results = []
                resumer.result = .failure(thrown)
                let viewModel = makeViewModel()

                await viewModel.finish()

                XCTAssertNil(viewModel.failureMessage, "\(thrown)")
                XCTAssertEqual(results, [.info(
                    "This transfer can't be finished here. Check it in the original transaction's details.")],
                               "\(thrown)")
            }
        }
        results = []
        resumer.result = .failure(AssetLockRecoveryService.RecoveryError.failed(
            "x", underlying: PlatformAddressSyncCoordinator.SendError.recordedRecipientsUnreadable))
        let viewModel = makeViewModel()
        await viewModel.finish()
        XCTAssertNotNil(viewModel.failureMessage, "an unreadable read can pass later")
        XCTAssertTrue(results.isEmpty)
    }

    /// A recipient only unavailable for now (the wallet reloading) is no refusal: the sheet keeps Try again.
    func testARecipientUnavailableForNowKeepsTryAgain() async {
        resumer.result = .failure(AssetLockRecoveryService.RecoveryError.failed(
            "x", underlying: ShieldedTransferCoordinator.CoordinatorError.drainRecipientUnavailable))
        let viewModel = makeViewModel()

        await viewModel.finish()

        XCTAssertNotNil(viewModel.failureMessage)
        XCTAssertTrue(results.isEmpty)
    }

    func testASecondFinishWhileTheFirstRunsStartsNothing() async {
        let viewModel = makeViewModel()
        resumer.onResume = { [unowned self] in
            XCTAssertTrue(viewModel.isFinishing)
            resumer.onResume = nil
            await viewModel.finish()
        }

        await viewModel.finish()

        XCTAssertEqual(resumer.resumed, [lock])
        XCTAssertEqual(results, [.completed])
    }
}
