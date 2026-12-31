//
//  LockScreenViewModelTests.swift
//  DashWalletTests
//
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
import LocalAuthentication
import XCTest

/// Answers the lock screen from a script instead of the keychain.
@MainActor
private final class ScriptedAuthentication: LockScreenAuthenticating {
    var pinRecord: AuthenticationService.PinRecord = .set
    var verification: AuthenticationService.PinVerification = .wrongPinTryAgain
    var precheck = AuthenticationService.Precheck(shouldContinueAuthentication: true,
                                                  shouldLockout: false, attemptsMessage: nil)
    private(set) var verifiedPins: [String] = []

    var failCount: UInt64 = 0
    var lockoutErrorMessage: String { "Try again later" }
    var biometryType: LABiometryType { .none }
    var isBiometricAuthenticationAllowed: Bool { false }

    func verifyPin(_ inputPin: String) -> AuthenticationService.PinVerification {
        verifiedPins.append(inputPin)
        return verification
    }

    func authenticationPrecheck() -> AuthenticationService.Precheck { precheck }

    func authenticateUsingBiometricsOnly(_ completion: @escaping (Bool) -> Void) {
        XCTFail("No biometrics without them allowed")
    }
}

@MainActor
final class LockScreenViewModelTests: XCTestCase {
    private var auth: ScriptedAuthentication!
    private var model: LockScreenViewModel!

    override func setUp() async throws {
        auth = ScriptedAuthentication()
        model = LockScreenViewModel(service: auth)
    }

    override func tearDown() async throws {
        model.stopCheckingAuthState()
        model = nil
        auth = nil
    }

    private func type(_ digits: [Int]) {
        digits.forEach(model.enter(digit:))
    }

    /// Re-reads the service the way the once-a-second check does.
    private func recheck() {
        model.stopCheckingAuthState()
        model.startCheckingAuthState()
    }

    func testVerifiesOncePerFullEntry() {
        auth.verification = .authenticated
        var unlocks = 0
        model.onUnlock = { unlocks += 1 }

        type([1, 2, 3])
        XCTAssertTrue(auth.verifiedPins.isEmpty)

        type([4])
        XCTAssertEqual(auth.verifiedPins, ["1234"])
        XCTAssertEqual(unlocks, 1)
    }

    func testInputIsIgnoredWhileAWrongPinShakes() {
        type([1, 2, 3, 4])
        XCTAssertEqual(model.rejections, 1)
        XCTAssertEqual(model.pin, "1234", "the boxes stay filled while they shake")

        type([5, 6, 7, 8])
        model.deleteBackward()
        XCTAssertEqual(model.pin, "1234")
        XCTAssertEqual(auth.verifiedPins, ["1234"])
    }

    func testLockoutDisablesEntryAndExpiryRestoresIt() {
        auth.precheck = .init(shouldContinueAuthentication: false, shouldLockout: true, attemptsMessage: nil)
        recheck()
        XCTAssertFalse(model.isKeypadEnabled)
        XCTAssertFalse(model.isScanEnabled)
        XCTAssertEqual(model.title, String(localized: "Wallet disabled", comment: ""))
        XCTAssertEqual(model.errorText, "Try again later")

        type([1, 2, 3, 4])
        XCTAssertTrue(auth.verifiedPins.isEmpty)

        auth.precheck = .init(shouldContinueAuthentication: true, shouldLockout: false, attemptsMessage: "1 attempt(s) remaining")
        recheck()
        XCTAssertTrue(model.isKeypadEnabled)
        XCTAssertTrue(model.isScanEnabled)
        XCTAssertNil(model.errorText)
        XCTAssertEqual(model.attemptsText, "1 attempt(s) remaining")
    }

    func testNoPinRecordDisablesEntryAndOffersSetPin() {
        auth.pinRecord = .missing
        recheck()
        XCTAssertFalse(model.hasPinSet)
        XCTAssertFalse(model.isKeypadEnabled)
        XCTAssertFalse(model.isScanEnabled)
        XCTAssertNotNil(model.errorText)

        type([1, 2, 3, 4])
        XCTAssertTrue(auth.verifiedPins.isEmpty)
    }

    /// The once-a-second check, left running, brings the keypad back when a
    /// lockout ends.
    func testRunningCheckRestoresEntryWhenTheLockoutEnds() {
        auth.precheck = .init(shouldContinueAuthentication: false, shouldLockout: true, attemptsMessage: nil)
        recheck()
        XCTAssertFalse(model.isKeypadEnabled)

        auth.precheck = .init(shouldContinueAuthentication: true, shouldLockout: false, attemptsMessage: nil)
        XCTAssertFalse(model.isKeypadEnabled, "nothing re-reads before the timer fires")

        let tick = expectation(description: "the check has fired at least once")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { tick.fulfill() }
        wait(for: [tick], timeout: 3)
        XCTAssertTrue(model.isKeypadEnabled)
        XCTAssertTrue(model.isScanEnabled)
        XCTAssertNil(model.errorText)
    }

    func testUnreadablePinRecordSaysUnavailableNotPinNotSet() {
        auth.pinRecord = .unreadable
        recheck()

        XCTAssertTrue(model.hasPinSet, "Forgot PIN stays, behind the recovery phrase")
        XCTAssertFalse(model.isKeypadEnabled)
        XCTAssertFalse(model.isScanEnabled)
        XCTAssertFalse(model.showsBiometricButton)
        XCTAssertEqual(model.title, String(localized: "Enter PIN", comment: ""), "not a disabled wallet")
        XCTAssertNotNil(model.errorText)

        type([1, 2, 3, 4])
        XCTAssertTrue(auth.verifiedPins.isEmpty)

        auth.pinRecord = .set
        recheck()
        XCTAssertTrue(model.isKeypadEnabled)
    }

    func testWipeIsOfferedFromSixFailures() {
        auth.failCount = 5
        XCTAssertFalse(model.isAllowedToWipe)
        auth.failCount = 6
        XCTAssertTrue(model.isAllowedToWipe)
    }

    func testUnreadablePinRecordIsNotAWrongPin() {
        auth.verification = .storeError
        type([1, 2, 3, 4])

        XCTAssertEqual(model.rejections, 0, "no shake: no attempt was counted")
        XCTAssertEqual(model.pin, "")
        XCTAssertFalse(model.isKeypadEnabled)
        XCTAssertEqual(model.title, String(localized: "Enter PIN", comment: ""))
        XCTAssertNotNil(model.errorText)

        type([1, 2, 3, 4])
        XCTAssertEqual(auth.verifiedPins.count, 1)

        // Coming back to the screen reads the record again.
        model.discardEntry()
        recheck()
        XCTAssertTrue(model.isKeypadEnabled)
    }

    func testGoingToTheBackgroundKeepsTheDigits() {
        type([1, 2])
        model.forgetUnreadablePin()
        recheck()
        type([3])
        XCTAssertEqual(model.pin, "123")
    }

    func testAnUnreadablePinRecordIsReadAgainAfterTheBackground() {
        auth.verification = .storeError
        type([1, 2, 3, 4])
        model.forgetUnreadablePin()
        recheck()
        XCTAssertTrue(model.isKeypadEnabled)
    }

    func testLeavingTheScreenDiscardsTheEntry() {
        type([1, 2])
        model.discardEntry()
        XCTAssertEqual(model.pin, "")

        // A shake cut short does not swallow the next entry.
        type([1, 2, 3, 4])
        model.discardEntry()
        type([5])
        XCTAssertEqual(model.pin, "5")

        let shakeEnd = expectation(description: "the cancelled reset never clears new input")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { shakeEnd.fulfill() }
        wait(for: [shakeEnd], timeout: 2)
        XCTAssertEqual(model.pin, "5")
    }

    /// The requirement is optional, so a method under another name compiles
    /// and is never called.
    func testTheLockScreenAnswersTheVerifiedPhrase() {
        let selector = #selector(
            RecoverWalletViewControllerDelegate.recoverViewControllerDidVerifyPhraseForPinReset(_:))
        XCTAssertTrue(LockScreenViewController.instancesRespond(to: selector))
    }

    func testAnUnlockWithoutAPinLeavesTheBoxesEmpty() {
        model.unlock()
        XCTAssertEqual(model.filledBoxes, 0)
        type([1])
        XCTAssertEqual(model.pin, "")
    }

    func testALateSecondUnlockChangesNothing() {
        var unlocks = 0
        model.onUnlock = { unlocks += 1 }
        auth.verification = .authenticated
        type([1, 2, 3, 4])
        model.unlock()
        XCTAssertEqual(model.filledBoxes, model.pinLength)
        XCTAssertEqual(unlocks, 1)
    }

    func testNoDigitsAreKeptAfterTheUnlock() {
        auth.verification = .authenticated
        type([1, 2, 3, 4])
        XCTAssertEqual(auth.verifiedPins, ["1234"])
        XCTAssertEqual(model.pin, "")
        XCTAssertEqual(model.filledBoxes, model.pinLength)

        // Digits still arriving while the screen fades out are not a new entry.
        type([1, 2, 3, 4])
        XCTAssertEqual(auth.verifiedPins, ["1234"])
    }
}
