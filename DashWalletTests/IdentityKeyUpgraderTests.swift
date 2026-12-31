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

import SwiftDashSDK
import XCTest
@testable import dashpay

/// The keys a contact action adds to the user's own identity are the SDK's
/// choice: the app passes them on as given, and adds none where the SDK
/// names none or refuses.
@MainActor
final class IdentityKeyUpgraderTests: XCTestCase {
    private typealias Pubkey = ManagedPlatformWallet.IdentityPubkey

    /// What ran, in order.
    private var steps: [String] = []

    /// Rows with ids the app would not have chosen itself.
    private let keys = [
        Pubkey(
            keyId: 11, keyType: .ecdsaSecp256k1, purpose: .encryption, securityLevel: .medium,
            pubkeyBytes: Data(repeating: 2, count: 33)),
        Pubkey(
            keyId: 14, keyType: .ecdsaSecp256k1, purpose: .decryption, securityLevel: .medium,
            pubkeyBytes: Data(repeating: 3, count: 33)),
    ]

    private func ensureKeys(
        lacksKeys: Bool = true, prepared: Result<[Pubkey], Error>, added: @escaping ([Pubkey]) -> Void = { _ in }
    ) async throws -> Bool {
        try await DWIdentityKeyUpgrader.ensureKeys(
            lacksKeys: {
                self.steps.append("ask")
                return lacksKeys
            },
            prepareKeys: {
                self.steps.append("prepare")
                return try prepared.get()
            },
            addKeys: { keys in
                self.steps.append("add")
                added(keys)
            })
    }

    func testTheKeysOfTheSDKGoToTheUpdateUnchanged() async throws {
        var sent: [Pubkey] = []

        let added = try await ensureKeys(prepared: .success(keys), added: { sent = $0 })

        XCTAssertTrue(added)
        XCTAssertEqual(sent, keys)
        XCTAssertEqual(steps, ["ask", "prepare", "add"])
    }

    func testAnIdentityWithThePairPreparesAndSendsNothing() async throws {
        let added = try await ensureKeys(lacksKeys: false, prepared: .success(keys))

        XCTAssertFalse(added)
        XCTAssertEqual(steps, ["ask"])
    }

    func testNoKeysFromTheSDKSendNoUpdate() async throws {
        let added = try await ensureKeys(prepared: .success([]))

        XCTAssertFalse(added)
        XCTAssertEqual(steps, ["ask", "prepare"])
    }

    func testRefusedKeysEndTheActionAfterOnePinWithTheRefusalText() async {
        let refused = PlatformWalletError.identityKeysUpdateRefused(
            "raw", payment: PlatformPaymentClass(delivery: .notSent, isRetryable: false))
        do {
            try await SwiftDashSDKContactsService.runContactAction(
                agreed: .classical,
                authorize: { self.steps.append("authorize") },
                currentStep: { .classical },
                ensureOwnKeys: {
                    do {
                        _ = try await self.ensureKeys(prepared: .failure(refused))
                    } catch {
                        throw SwiftDashSDKContactsService.ServiceError.sdk(error)
                    }
                },
                sendClassical: { self.steps.append("send") },
                sendThroughKeyExchange: { self.steps.append("pay") })
            XCTFail("The action ran past refused keys")
        } catch {
            XCTAssertEqual(error.localizedDescription, PlatformRefusal.userMessage(for: refused))
        }
        XCTAssertEqual(steps, ["authorize", "ask", "prepare"])
    }

    /// The SDK numbers new keys after the ones the identity has, so an upgrade
    /// that asked before the one ahead of it ended would reuse its key ids.
    func testAnUpgradeWaitsForTheOneBeforeIt() async throws {
        let first = Task {
            try await DWIdentityKeyUpgrader.ensureKeys(
                lacksKeys: { self.steps.append("ask 1"); return true },
                prepareKeys: { self.keys },
                addKeys: { _ in
                    try await Task.sleep(for: .milliseconds(100))
                    self.steps.append("added 1")
                    throw PlatformWalletError.walletOperation("raw")
                })
        }
        while steps.isEmpty { await Task.yield() }
        let second = try await DWIdentityKeyUpgrader.ensureKeys(
            lacksKeys: { self.steps.append("ask 2"); return true },
            prepareKeys: { self.keys },
            addKeys: { _ in self.steps.append("added 2") })

        XCTAssertTrue(second, "One that failed does not stop the next")
        XCTAssertEqual(steps, ["ask 1", "added 1", "ask 2", "added 2"])
        let failed = await first.result
        XCTAssertThrowsError(try failed.get())
    }
}
