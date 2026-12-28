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
        try await DWIdentityKeyUpgrader.ensureDashPayKeys(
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
                authorize: { self.steps.append("authorize") },
                ensureOwnKeys: {
                    do {
                        return try await self.ensureKeys(prepared: .failure(refused))
                    } catch {
                        throw SwiftDashSDKContactsService.ServiceError.sdk(error)
                    }
                },
                checkRequest: { self.steps.append("check") },
                send: { _ in self.steps.append("send") })
            XCTFail("The action ran past refused keys")
        } catch {
            XCTAssertEqual(error.localizedDescription, PlatformRefusal.userMessage(for: refused))
        }
        XCTAssertEqual(steps, ["authorize", "ask", "prepare"])
    }
}
