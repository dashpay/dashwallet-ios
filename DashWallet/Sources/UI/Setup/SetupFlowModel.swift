//
//  Created by Dash Core Group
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

import Foundation

/// What follows Create a New Wallet or Recover Wallet in setup: Set PIN, then
/// Face ID or Touch ID, then backing up the recovery phrase, each only when
/// still needed. `SetupViewController` shows the steps; this decides them.
@MainActor
final class SetupFlowModel {
    enum Step: Equatable {
        case setPin
        case biometrics
        case backup
    }

    /// The checks and settings setup depends on.
    struct Environment {
        var needsPin: @MainActor () -> Bool
        var offersBiometrics: @MainActor () -> Bool
        var needsBackup: @MainActor () -> Bool
        var setWalletNeedsBackup: @MainActor (Bool) -> Void

        static var live: Environment {
            Environment(
                needsPin: { SetPinViewModel.shouldSetPin },
                offersBiometrics: { BiometricAuthViewModel.shouldOffer },
                needsBackup: { DWPreviewSeedPhraseModel.shouldVerifyPassphrase },
                setWalletNeedsBackup: { DWGlobalOptions.sharedInstance().walletNeedsBackup = $0 }
            )
        }
    }

    /// Restores the wallet from the entered phrase, throwing if it could not
    /// be stored.
    typealias Recovery = @MainActor () async throws -> Void

    private let environment: Environment

    /// Restores the wallet from the entered phrase. It waits for the PIN, so
    /// the wallet is only created once a PIN protects it, and it is kept after
    /// a failed restore so the user can try again.
    private var pendingRecovery: Recovery?

    init(environment: Environment = .live) {
        self.environment = environment
    }

    /// Create a New Wallet: the first step.
    func createWallet() -> Step? {
        pendingRecovery = nil
        environment.setWalletNeedsBackup(true)
        return nextStep()
    }

    /// Recover Wallet: the phrase is entered next, outside this flow.
    func startRecovering() {
        pendingRecovery = nil
    }

    /// Whether entering the phrase restores the wallet right away: only with a
    /// PIN already set, since otherwise Set PIN comes first.
    var restoresWhenPhraseIsEntered: Bool { !environment.needsPin() }

    /// The phrase was entered. With a PIN already set (setup was left after
    /// Set PIN), there is no Set PIN step to wait for: the wallet is restored
    /// now. Throws if the restore fails; `retryRecovery()` tries again.
    func didEnterRecoveryPhrase(recover: @escaping Recovery) async throws -> Step? {
        pendingRecovery = recover
        if environment.needsPin() {
            return .setPin
        }
        return try await restorePendingRecovery()
    }

    /// The PIN was set: a wallet being recovered is restored now. Throws if
    /// the restore fails; `retryRecovery()` tries again.
    func didSetPin() async throws -> Step? {
        try await restorePendingRecovery()
    }

    /// Tries a failed restore again.
    func retryRecovery() async throws -> Step? {
        try await restorePendingRecovery()
    }

    func didCancelPin() {
        pendingRecovery = nil
    }

    /// The user gave up on a failed restore.
    func cancelRecovery() {
        pendingRecovery = nil
    }

    /// Setup moves on only once the wallet is restored. The phrase was just
    /// entered, so there is nothing to back up.
    private func restorePendingRecovery() async throws -> Step? {
        if let recover = pendingRecovery {
            // Kept until it succeeds: a call made meanwhile restores again
            // rather than moving on without a wallet.
            try await recover()
            if pendingRecovery != nil {
                pendingRecovery = nil
                environment.setWalletNeedsBackup(false)
            }
        }
        return nextStep()
    }

    /// The step after the current one, or nil when setup is complete.
    func nextStep() -> Step? {
        if environment.needsPin() {
            return .setPin
        }
        if environment.offersBiometrics() {
            return .biometrics
        }
        if environment.needsBackup() {
            return .backup
        }
        return nil
    }
}
