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

    var title: String { Self.titleText }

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
        String(
            localized: "Your Dash is held for this transfer. Finish it now, or later from the transaction details.",
            comment: "External send")
    }

    var failureMessage: String? {
        guard state == .failed else { return nil }
        return String(
            localized: "The transfer could not be finished. Try again, or finish it later from the transaction details.",
            comment: "External send")
    }

    /// A Finish failed with nothing to report on the sheet (`failureMessage` shows it while the sheet is up).
    var onFailed: (() -> Void)?

    func finish() async {
        guard state != .finishing else { return }
        state = .finishing
        do {
            let outcome = try await resumer.resume(lock)
            log("\(outcome)")
            state = .ready
            onFinished?(Self.result(for: outcome))
        } catch DWIdentityAuthorizer.AuthError.cancelled {
            log("cancelled")
            state = .ready
        } catch AssetLockRecoveryService.RecoveryError.inProgress(let message) {
            log("inProgress")
            state = .ready
            onFinished?(.info(message))
        } catch let error where Self.isFinal(error) {
            // The lock's recorded recipient does not allow this resume: Try again could never succeed here.
            log("refused(\(Self.errorType(error)))")
            state = .ready
            onFinished?(.info(String(
                localized: "This transfer can't be finished here. Check it in the original transaction's details.",
                comment: "External send")))
        } catch {
            log("failed(\(Self.errorType(error)))")
            state = .failed
            onFailed?()
        }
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
    /// check, wrapped or not), or a drain whose recipient is unknown. A recipient that is only unavailable for now
    /// (`drainRecipientUnavailable`: the wallet is reloading) stays on Try again.
    private static func isFinal(_ error: Error) -> Bool {
        guard case AssetLockRecoveryService.RecoveryError.failed(_, let underlying?) = error else { return false }
        if ShieldedTransferCoordinator.isRecipientMismatch(underlying) { return true }
        if case ShieldedTransferCoordinator.CoordinatorError.drainRecipientUnknown = AssetLockInputLimit.innermost(underlying) {
            return true
        }
        return false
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
