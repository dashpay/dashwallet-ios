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

@testable import dashpay
import XCTest

@MainActor
final class SetupFlowModelTests: XCTestCase {
    private struct RestoreFailed: Error { }

    private var hasPin = false
    private var offersBiometrics = false
    private var walletNeedsBackup: Bool?
    private var recoveries = 0
    private var failingRecoveries = 0

    private func makeFlow() -> SetupFlowModel {
        SetupFlowModel(environment: .init(
            needsPin: { [unowned self] in !self.hasPin },
            offersBiometrics: { [unowned self] in self.offersBiometrics },
            needsBackup: { [unowned self] in self.walletNeedsBackup ?? false },
            setWalletNeedsBackup: { [unowned self] in self.walletNeedsBackup = $0 }
        ))
    }

    /// Counts restores; the first `failingRecoveries` of them throw.
    private func recover() async throws {
        recoveries += 1
        if recoveries <= failingRecoveries {
            throw RestoreFailed()
        }
    }

    // MARK: Create

    func testCreateAsksForPinThenBiometricsThenBackup() async throws {
        offersBiometrics = true
        let flow = makeFlow()

        XCTAssertEqual(flow.createWallet(), .setPin)
        XCTAssertEqual(walletNeedsBackup, true)

        hasPin = true
        let afterPin = try await flow.didSetPin()
        XCTAssertEqual(afterPin, .biometrics)

        offersBiometrics = false
        XCTAssertEqual(flow.nextStep(), .backup)
    }

    // MARK: Recover

    func testThePhraseRestoresAtOnceOnlyWithAPinSet() {
        let flow = makeFlow()

        hasPin = false
        XCTAssertFalse(flow.restoresWhenPhraseIsEntered)

        hasPin = true
        XCTAssertTrue(flow.restoresWhenPhraseIsEntered)
    }

    func testRecoverWaitsForThePinBeforeRestoring() async throws {
        walletNeedsBackup = true
        let flow = makeFlow()
        flow.startRecovering()

        let afterPhrase = try await flow.didEnterRecoveryPhrase(recover: recover)
        XCTAssertEqual(afterPhrase, .setPin)
        XCTAssertEqual(recoveries, 0, "The wallet is restored only once a PIN protects it")

        hasPin = true
        let afterPin = try await flow.didSetPin()
        XCTAssertNil(afterPin)
        XCTAssertEqual(recoveries, 1)
        XCTAssertEqual(walletNeedsBackup, false)
    }

    func testRecoverWithAPinAlreadySetRestoresAtOnce() async throws {
        // Setup was left after Set PIN: there is no PIN step to wait for.
        hasPin = true
        walletNeedsBackup = true
        let flow = makeFlow()
        flow.startRecovering()

        let afterPhrase = try await flow.didEnterRecoveryPhrase(recover: recover)
        XCTAssertNil(afterPhrase)
        XCTAssertEqual(recoveries, 1)
        XCTAssertEqual(walletNeedsBackup, false)
    }

    func testAFailedRestoreAfterSettingThePinDoesNotFinishSetup() async throws {
        failingRecoveries = 1
        walletNeedsBackup = true
        let flow = makeFlow()
        flow.startRecovering()
        _ = try await flow.didEnterRecoveryPhrase(recover: recover)
        hasPin = true

        do {
            _ = try await flow.didSetPin()
            XCTFail("A failed restore must not move setup on")
        } catch is RestoreFailed { }
        XCTAssertEqual(walletNeedsBackup, true, "Nothing was restored, so the backup flag stays")

        let afterRetry = try await flow.retryRecovery()
        XCTAssertNil(afterRetry)
        XCTAssertEqual(recoveries, 2)
        XCTAssertEqual(walletNeedsBackup, false)
    }

    func testAFailedRestoreWithAPinAlreadySetDoesNotFinishSetup() async throws {
        hasPin = true
        failingRecoveries = 2
        let flow = makeFlow()
        flow.startRecovering()

        do {
            _ = try await flow.didEnterRecoveryPhrase(recover: recover)
            XCTFail("A failed restore must not move setup on")
        } catch is RestoreFailed { }
        do {
            _ = try await flow.retryRecovery()
            XCTFail("A failed retry must not move setup on")
        } catch is RestoreFailed { }

        let afterRetry = try await flow.retryRecovery()
        XCTAssertNil(afterRetry)
        XCTAssertEqual(recoveries, 3)
    }

    func testCancellingAFailedRestoreDropsIt() async throws {
        hasPin = true
        failingRecoveries = 1
        let flow = makeFlow()
        flow.startRecovering()
        _ = try? await flow.didEnterRecoveryPhrase(recover: recover)

        flow.cancelRecovery()
        _ = try await flow.retryRecovery()

        XCTAssertEqual(recoveries, 1)
    }

    func testCancellingThePinDropsThePendingRecovery() async throws {
        let flow = makeFlow()
        flow.startRecovering()
        _ = try await flow.didEnterRecoveryPhrase(recover: recover)

        flow.didCancelPin()
        hasPin = true
        _ = try await flow.didSetPin()

        XCTAssertEqual(recoveries, 0)
    }

    func testCreatingAfterRecoveringDropsThePendingRecovery() async throws {
        let flow = makeFlow()
        flow.startRecovering()
        _ = try await flow.didEnterRecoveryPhrase(recover: recover)

        XCTAssertEqual(flow.createWallet(), .setPin)
        XCTAssertEqual(walletNeedsBackup, true)
        hasPin = true
        _ = try await flow.didSetPin()

        XCTAssertEqual(recoveries, 0)
        XCTAssertEqual(walletNeedsBackup, true)
    }

    func testTheRecoveryRunsOnlyOnce() async throws {
        let flow = makeFlow()
        _ = try await flow.didEnterRecoveryPhrase(recover: recover)
        hasPin = true

        _ = try await flow.didSetPin()
        _ = try await flow.didSetPin()

        XCTAssertEqual(recoveries, 1)
    }
}
