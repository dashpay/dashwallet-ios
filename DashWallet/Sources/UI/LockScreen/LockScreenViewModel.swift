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

import Combine
import LocalAuthentication
import UIKit

// MARK: - LockScreenAuthenticating

/// What the lock screen asks of `AuthenticationService`, so its tests can
/// stand in for the keychain.
@MainActor
protocol LockScreenAuthenticating: AnyObject {
    var pinRecord: AuthenticationService.PinRecord { get }
    func verifyPin(_ inputPin: String) -> AuthenticationService.PinVerification
    func authenticationPrecheck() -> AuthenticationService.Precheck
    var failCount: UInt64 { get }
    var lockoutErrorMessage: String { get }
    var biometryType: LABiometryType { get }
    var isBiometricAuthenticationAllowed: Bool { get }
    func authenticateUsingBiometricsOnly(_ completion: @escaping (Bool) -> Void)
}

extension AuthenticationService: LockScreenAuthenticating { }

// MARK: - LockScreenViewModel

/// What the lock screen shows and does: the PIN entered so far, what the
/// attempt counter allows, and unlocking by PIN or biometrics.
///
/// The PIN rules themselves stay in `AuthenticationService`; this asks it
/// once a second whether entry is allowed — a lockout ends on its own while
/// the screen is up — and hands it each full PIN.
@MainActor
final class LockScreenViewModel: ObservableObject {
    @Published private(set) var pin = ""
    @Published private(set) var title = ""
    /// How many attempts are left, while that is worth saying.
    @Published private(set) var attemptsText: String?
    /// Why no PIN can be entered; it takes the PIN boxes' place.
    @Published private(set) var errorText: String?
    @Published private(set) var isKeypadEnabled = true
    @Published private(set) var isScanEnabled = true
    @Published private(set) var showsBiometricButton = false
    /// Bumped on a wrong PIN, to shake the boxes.
    @Published private(set) var rejections = 0

    let pinLength = LockoutPolicy.pinLength

    /// Unlocked, and only fading out: no more digits are taken.
    @Published private(set) var isUnlocked = false
    /// The boxes keep what they showed while the screen fades out: full after
    /// a PIN, as typed after biometrics.
    var filledBoxes: Int { isUnlocked ? filledAtUnlock : pin.count }
    private var filledAtUnlock = 0
    private var loggedUnreadablePin = false

    /// Called once the wallet is unlocked, by PIN or biometrics.
    var onUnlock: (() -> Void)?

    private let service: LockScreenAuthenticating
    private var checkTimer: Timer?
    /// Set while a wrong PIN shakes, so no key lands on the boxes being cleared.
    private var isRejecting = false
    /// Clears the boxes once the shake ends; cancelled if the screen goes away.
    private var rejectionReset: DispatchWorkItem?
    /// Checking a full entry found the PIN record unreadable. No entry can be
    /// checked then, so the keypad stays off until the screen comes back;
    /// Forgot PIN, behind the recovery phrase, still sets a new one.
    private var verificationFoundPinUnreadable = false
    private var biometricsAttemptWasMade = false
    private let rejectionFeedback = UINotificationFeedbackGenerator()

    init(service: LockScreenAuthenticating = AuthenticationService.shared) {
        self.service = service
        refresh()
    }

    // MARK: State

    /// A wallet can be left without a PIN record (a partial keychain restore,
    /// an interrupted setup). No entry could ever match then, so the screen
    /// says so and offers Set PIN, behind the recovery phrase, instead.
    /// A record that exists but cannot be read is not missing: the screen
    /// says authentication is unavailable and keeps Forgot PIN.
    var hasPinSet: Bool { service.pinRecord != .missing }

    /// No PIN can be checked: the record cannot be read now, or could not be
    /// when the last full entry was checked.
    private func isPinUnreadable(_ record: AuthenticationService.PinRecord) -> Bool {
        verificationFoundPinUnreadable || record == .unreadable
    }

    var biometryType: LABiometryType {
        #if targetEnvironment(simulator)
        // The simulator has no biometrics; show the Touch ID button to work on it.
        return .touchID
        #else
        return service.biometryType
        #endif
    }

    /// After 6 wrong PINs, Forgot PIN also offers to wipe the wallets.
    var isAllowedToWipe: Bool { service.failCount >= 6 }

    private var isBiometricAuthenticationAllowed: Bool {
        DWGlobalOptions.sharedInstance().biometricAuthEnabled && service.isBiometricAuthenticationAllowed
    }

    /// Re-read every second while checking, so a lockout's countdown runs and
    /// the keypad comes back when it ends.
    func startCheckingAuthState() {
        guard checkTimer == nil else { return }
        refresh()
        checkTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
    }

    func stopCheckingAuthState() {
        checkTimer?.invalidate()
        checkTimer = nil
    }

    private func refresh() {
        let record = service.pinRecord
        let pinUnreadable = isPinUnreadable(record)
        showsBiometricButton = record != .missing && !pinUnreadable && isBiometricAuthenticationAllowed
        if pinUnreadable, !loggedUnreadablePin {
            DWLogger.log("LockScreen: the PIN record cannot be read, PIN entry is off")
        }
        loggedUnreadablePin = pinUnreadable

        // No PIN record wins over a stale lockout too: there is nothing to
        // guess, and setting a PIN resets the counters.
        guard record != .missing else {
            isKeypadEnabled = false
            isScanEnabled = false
            title = String(localized: "PIN Not Set",
                           comment: "Lock screen: title above the keypad when the app has no PIN yet.")
            attemptsText = nil
            errorText = String(localized: "Verify your recovery phrase to set a new PIN.",
                               comment: "Lock screen: error text when the PIN can no longer be used and the user must enter the recovery phrase.")
            return
        }

        let precheck = service.authenticationPrecheck()
        let canEnterPin = precheck.shouldContinueAuthentication && !pinUnreadable
        isKeypadEnabled = canEnterPin
        isScanEnabled = canEnterPin

        if canEnterPin {
            title = String(localized: "Enter PIN",
                           comment: "PIN prompt and lock screen: title above the PIN keypad, a verb phrase: type the app PIN.")
            attemptsText = precheck.attemptsMessage
            errorText = nil
        } else {
            // "Wallet disabled" is for a lockout only: a PIN that cannot be
            // read is not a disabled wallet.
            let isLockedOut = precheck.shouldLockout && !pinUnreadable
            title = isLockedOut
                ? String(localized: "Wallet disabled",
                         comment: "Lock screen: title above the keypad after too many wrong PINs; the wallet can only be recovered with the recovery phrase.")
                : String(localized: "Enter PIN",
                         comment: "PIN prompt and lock screen: title above the PIN keypad, a verb phrase: type the app PIN.")
            attemptsText = nil
            errorText = isLockedOut
                ? service.lockoutErrorMessage
                : String(localized: "Authentication is unvailable",
                         comment: "Lock screen: error under the PIN field when the stored PIN could not be read from the device.")
        }

        if !isKeypadEnabled, !isRejecting {
            pin = ""
        }
    }

    // MARK: PIN entry

    func enter(digit: Int) {
        guard isKeypadEnabled, !isRejecting, !isUnlocked, pin.count < pinLength else { return }
        pin.append(String(digit))
        if pin.count == pinLength {
            verify()
        } else if pin.count == pinLength - 1 {
            // Warm the haptics up so a rejection buzzes with the shake.
            rejectionFeedback.prepare()
        }
    }

    func deleteBackward() {
        guard isKeypadEnabled, !isRejecting, !pin.isEmpty else { return }
        pin.removeLast()
    }

    private func verify() {
        stopCheckingAuthState()

        switch service.verifyPin(pin) {
        case .authenticated:
            unlock()
            return
        case .storeError:
            // Not a wrong PIN: no attempt was counted, so no shake. Say that
            // the PIN cannot be checked instead of inviting another try.
            pin = ""
            verificationFoundPinUnreadable = true
            startCheckingAuthState()
            return
        case .wrongPinTryAgain, .wrongPinLockout:
            break
        }

        // Shake with all the boxes filled, then clear them, as before.
        isRejecting = true
        rejections += 1
        rejectionFeedback.notificationOccurred(.error)
        startCheckingAuthState()
        let reset = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pin = ""
            self.isRejecting = false
            self.rejectionReset = nil
        }
        rejectionReset = reset
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: reset)
    }

    /// Every way out of the lock ends here.
    func unlock() {
        guard !isUnlocked else { return }
        filledAtUnlock = pin.count
        isUnlocked = true
        // The hidden keyboard field may outlive the screen: keep no digits.
        pin = ""
        onUnlock?()
    }

    /// The app went to the background: read the PIN record afresh when it
    /// comes back. The digits typed so far stay.
    func forgetUnreadablePin() {
        verificationFoundPinUnreadable = false
    }

    /// The screen went away (Forgot PIN): it comes back with empty boxes, and
    /// reads the PIN record afresh.
    func discardEntry() {
        rejectionReset?.cancel()
        rejectionReset = nil
        isRejecting = false
        forgetUnreadablePin()
        isUnlocked = false
        pin = ""
    }

    // MARK: Biometrics

    /// Asks for Face ID or Touch ID once per time the screen comes up — on
    /// launch and on coming back to the app — unless the user is on a quick
    /// action over it.
    func tryOnceToUnlockUsingBiometrics(isCovered: Bool) {
        guard !biometricsAttemptWasMade else { return }
        biometricsAttemptWasMade = true
        guard !isCovered else { return }
        authenticateUsingBiometrics()
    }

    /// The app went to the background: ask again when it comes back.
    func resetBiometricsAttempt() {
        biometricsAttemptWasMade = false
    }

    func authenticateUsingBiometrics() {
        // Not without a PIN record: biometrics would let the user into a
        // wallet where every later PIN check fails. Set PIN repairs it first.
        let record = service.pinRecord
        guard record == .set, !isPinUnreadable(record), isBiometricAuthenticationAllowed else { return }

        service.authenticateUsingBiometricsOnly { [weak self] authenticated in
            guard let self else { return }
            if authenticated {
                self.unlock()
            } else {
                self.refresh()
            }
        }
    }
}
