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

import Combine
import Foundation
import SwiftDashSDK

/// Resumes a held asset lock on its existing outpoint.
@MainActor
protocol HeldAssetLockResuming {
    func resume(_ lock: HeldAssetLock) async throws -> AssetLockRecoveryService.Outcome
}

/// The resume the transaction details' Rebroadcast runs: `AssetLockRecoveryService.retry`, which authenticates before
/// it moves the lock and throws `DWIdentityAuthorizer.AuthError.cancelled` when the prompt is cancelled.
struct LiveHeldAssetLockResumer: HeldAssetLockResuming {
    typealias Retry = (_ fundingTypeRaw: Int, _ txidWire: Data, _ vout: UInt32) async throws
        -> AssetLockRecoveryService.Outcome

    private let retry: Retry

    init(retry: @escaping Retry = { fundingTypeRaw, txidWire, vout in
        try await AssetLockRecoveryService().retry(fundingTypeRaw: fundingTypeRaw, txidWire: txidWire, vout: vout)
    }) {
        self.retry = retry
    }

    func resume(_ lock: HeldAssetLock) async throws -> AssetLockRecoveryService.Outcome {
        try await retry(lock.fundingTypeRaw, lock.txidWire, lock.vout)
    }
}

/// The lock-held sheet after a `lockHeld` send: Finish resumes the lock, Close leaves it for the transaction details.
@MainActor
final class SendLockHeldViewModel: ObservableObject {
    enum State: Equatable {
        case ready
        case finishing
        /// The resume failed; the lock is still held and Finish can run again.
        case failed
    }

    /// What the flow shows once Finish is over.
    enum Result: Equatable {
        case completed
        /// An info Toast with this text.
        case info(String)
    }

    @Published private(set) var state: State = .ready
    var onFinished: ((Result) -> Void)?

    let lock: HeldAssetLock
    private let resumer: HeldAssetLockResuming

    /// `state` other than `.ready` is for previews.
    init(lock: HeldAssetLock, resumer: HeldAssetLockResuming, state: State = .ready) {
        self.lock = lock
        self.resumer = resumer
        self.state = state
    }

    var isFinishing: Bool { state == .finishing }

    /// The lock is an earlier payment to the recipient of a new send the wallet refused while it is pending
    /// (`HeldAssetLock.earlierPaymentDuffs`). Its sheet names that payment by the lock's own amount, keeps its Finish
    /// result on the sheet, and its Close goes back to Send, the new send not sent.
    var isEarlierPayment: Bool { lock.earlierPaymentDuffs != nil }

    /// How Finish ended for an earlier payment: what the sheet says in place of `message`, its Finish gone.
    @Published private(set) var earlierPaymentEnding: String?
    /// That ending is the earlier payment sent.
    @Published private(set) var isEarlierPaymentSent = false

    var title: String {
        guard isEarlierPayment else { return Self.titleText }
        return isEarlierPaymentSent
            ? String(localized: "Earlier payment sent", comment: "External send")
            : String(localized: "Earlier payment not finished", comment: "External send")
    }

    private static var titleText: String {
        String(localized: "Transfer not finished", comment: "External send")
    }

    /// A held lock whose sheet is gone (the host left while the send ran): a Toast that says where to finish it.
    static var leftFinish: ExternalSendFlow.Finish {
        .toast(title: titleText, message: String(
            localized: "Your Dash is held for this transfer. Finish it from the transaction details.",
            comment: "External send"))
    }

    var message: String {
        if let earlierPaymentEnding { return earlierPaymentEnding }
        if let duffs = lock.earlierPaymentDuffs {
            return String(
                localized: "An earlier payment of \(duffs.formattedDashAmount) to this recipient is not finished. Finish it before you send a new payment.",
                comment: "External send")
        }
        return String(
            localized: "Your Dash is held for this transfer. Finish it now, or later from the transaction details.",
            comment: "External send")
    }

    /// The coordinator's text when another attempt is using the lock: shown instead of the plain failure.
    private var inProgressText: String?

    var failureMessage: String? {
        guard state == .failed else { return nil }
        if let inProgressText { return inProgressText }
        return String(
            localized: "The transfer could not be finished. Try again, or finish it later from the transaction details.",
            comment: "External send")
    }

    /// How a Finish ended.
    enum Ending: Equatable {
        /// The resume returned: sent, or what it established.
        case result(Result)
        case authCancelled
        /// Another attempt is consuming the lock now; a later Finish may pass.
        case inProgress
        /// Any other failure; the lock is still held and a later Finish may pass.
        case failed
        /// A refusal no later Finish can change (`isFinal`).
        case refused
    }

    /// The Finish's ending once the holder left the sheet (its Close, a swipe, the host dismissed): reported once, as
    /// the flow and its host may be gone. The flow captures what it needs by value.
    var onLateResult: ((ExternalSendFlow.Finish) -> Void)?
    /// The holder left the sheet: a Finish ending later goes to `onLateResult`.
    private(set) var isLeft = false

    /// The holder left the sheet. Returns whether a Finish runs, whose ending is then reported late.
    func leave() -> Bool {
        isLeft = true
        return isFinishing
    }

    func finish() async {
        guard state != .finishing, !isLeft else { return }
        state = .finishing
        inProgressText = nil
        let ending: Ending
        do {
            let outcome = try await resumer.resume(lock)
            log("\(outcome)")
            ending = .result(Self.result(for: outcome))
        } catch DWIdentityAuthorizer.AuthError.cancelled {
            log("cancelled")
            ending = .authCancelled
        } catch AssetLockRecoveryService.RecoveryError.inProgress(let message) {
            log("inProgress")
            inProgressText = message
            ending = .inProgress
        } catch let error where Self.isFinal(error) {
            log("refused(\(Self.errorType(error)))")
            ending = .refused
        } catch {
            log("failed(\(Self.errorType(error)))")
            ending = .failed
        }
        end(ending)
    }

    private func end(_ ending: Ending) {
        switch ending {
        case .result, .authCancelled, .refused: state = .ready
        case .inProgress, .failed: state = .failed
        }
        if isLeft { return reportLate(ending) }
        if let duffs = lock.earlierPaymentDuffs, let text = Self.earlierPaymentText(ending, duffs: duffs) {
            isEarlierPaymentSent = ending == .result(.completed)
            earlierPaymentEnding = text
            return
        }
        switch ending {
        case .result(let result): onFinished?(result)
        case .refused: onFinished?(.info(Self.refusedText))
        case .authCancelled, .inProgress, .failed: break
        }
    }

    /// What an earlier payment's sheet says once Finish ended with a result or a refusal; nil while Finish can run again.
    private static func earlierPaymentText(_ ending: Ending, duffs: UInt64) -> String? {
        let notSent = String(
            localized: "Your new payment was not sent.", comment: "External send: after an earlier payment's Finish")
        switch ending {
        case .result(.completed):
            return String(
                localized: "\(duffs.formattedDashAmount) was sent to this recipient. Your new payment was not sent: you can send it now.",
                comment: "External send: an earlier payment to the same recipient finished")
        case .result(.info(let message)):
            return SendOutcomeText.joined(title: message, message: notSent)
        case .refused:
            return SendOutcomeText.joined(title: refusedText, message: notSent)
        case .authCancelled, .inProgress, .failed:
            return nil
        }
    }

    /// What the holder is told of a Finish that ended after they left: its result, or where to finish the lock.
    private func reportLate(_ ending: Ending) {
        let late: ExternalSendFlow.Finish
        switch ending {
        case .result(.completed): late = .success(.sentToast, txidWire: nil, callbackURL: nil)
        case .result(.info(let message)): late = .toast(title: "", message: message)
        case .refused: late = .toast(title: "", message: Self.refusedText)
        case .authCancelled, .inProgress, .failed: late = Self.leftFinish
        }
        onLateResult?(late)
        onLateResult = nil
    }

    private static var refusedText: String {
        String(
            localized: "This transfer can't be finished here. Check it in the original transaction's details.",
            comment: "External send")
    }

    static func result(for outcome: AssetLockRecoveryService.Outcome) -> Result {
        switch outcome {
        case .completed:
            return .completed
        case .addedToOwnShielded:
            // Finished to the wallet's own Shielded address because the lock had no recorded recipient, so the
            // transfer it was built for is not reported as completed.
            return .info(String(
                localized: "Funds added to your Shielded balance",
                comment: "A transfer whose recipient was not on record was finished to the wallet's own Shielded balance"))
        case .completionUnconfirmed:
            // The lock was reported consumed without proof that the transfer finished: the holder checks the
            // original transaction, where its recovery can be checked again, rather than sending again.
            return .info(String(
                localized: "Couldn't confirm the transfer finished. Check it in the original transaction's details.",
                comment: "A Finish retry found the lock reported consumed without proof that the transfer finished"))
        case .submittedAwaitingSync:
            return .info(String(
                localized: "Submitted — waiting for the network to confirm",
                comment: "Asset-lock retry submitted but its result could not be read back"))
        }
    }

    /// A refusal no later Finish can change: the lock's recorded recipient refuses the resume (the app's or the SDK's
    /// check, wrapped or not), a drain whose recipient is unknown, a lock the store has no row for now (the sheet sends the holder to the
    /// transaction details, which can try again once a restore wrote it) or the wallet does
    /// not track, or a route the recovery has no resume for. Anything that can change (the wallet reloading, another
    /// attempt on the lock, a failed read, a failed submission) keeps Try again.
    static func isFinal(_ error: Error) -> Bool {
        guard let recoveryError = error as? AssetLockRecoveryService.RecoveryError else { return false }
        switch recoveryError {
        case .unsupportedRoute:
            return true
        case .notReady, .noIdentity, .inProgress, .failed(_, nil):
            return false
        case .failed(_, let underlying?):
            switch AssetLockInputLimit.innermost(underlying) {
            case let coordinatorError as ShieldedTransferCoordinator.CoordinatorError:
                return isFinal(coordinatorError)
            // The SDK's own refusals no later call changes (dashpay/platform `PlatformWalletError`). An allow-list:
            // its other cases (a wide union of every wallet failure) and any other error type keep Try again, which
            // never ends the sheet wrongly; a new final refusal is added here by name.
            case PlatformWalletError.assetLockRecipientMismatch, PlatformWalletError.assetLockNotTracked:
                return true
            default:
                return false
            }
        }
    }

    private static func isFinal(_ error: ShieldedTransferCoordinator.CoordinatorError) -> Bool {
        switch error {
        case .resumeRecipientMismatch, .drainRecipientUnknown, .assetLockRowMissing:
            return true
        case .noWallet, .noNetwork, .noModelContainer, .noManager, .noShieldedAddress, .noReceiveAddress,
             .noPlatformAddress, .authCancelled, .authFailed, .shieldedBalanceUnavailable, .shieldedPoolFeeUnavailable,
             .addressFundingFeeUnavailable, .platformShieldCapacityChanged, .shieldedSweepWaiting, .shieldedSweepChanged,
             .shieldedAmountExceedsBundle, .withdrawalAboveMaximum, .withdrawalBelowMinimum, .coinJoinDrainRequiresSync,
             .assetLockInFlight, .walletReloading, .drainRecipientUnavailable, .drainBalanceChanged,
             .drainPreviewUnreadable, .platformShieldPreflightFailed, .assetLockFeeRose, .transferFailed:
            return false
        }
    }

    /// The error's type only: a recovery failure's text can carry Platform's raw message.
    private static func errorType(_ error: Error) -> String {
        if case AssetLockRecoveryService.RecoveryError.failed(_, let underlying?) = error {
            return String(describing: type(of: underlying))
        }
        return String(describing: type(of: error))
    }

    private func log(_ outcome: String) {
        DWLogger.log("External send: finish held lock type=\(lock.fundingTypeRaw) outcome=\(outcome)")
    }
}
