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

/// The order every contact action runs in, and when the Contacts tab is the
/// "Enable DashPay" intro.
@MainActor
final class ContactActionOrderTests: XCTestCase {
    private struct Refused: Error {}

    /// What a contact action did, in order.
    private var steps: [String] = []

    /// A contact action as the contacts service runs it. `keysAdded` stands
    /// for an identity update that added the pair; `refusedAt` names the step
    /// that throws.
    private func runAction(keysAdded: Bool = false, refusedAt: String? = nil) async throws -> String {
        func step(_ name: String) throws {
            steps.append(name)
            if name == refusedAt { throw Refused() }
        }
        return try await SwiftDashSDKContactsService.runContactAction(
            authorize: { try step("authorize") },
            ensureOwnKeys: {
                try step("keys")
                return keysAdded
            },
            checkRequest: { try step("check") },
            send: { added in
                try step("send")
                return added ? "sent after adding keys" : "sent"
            })
    }

    func testAnActionAsksThePinThenAddsTheKeysThenSends() async throws {
        let plain = try await runAction()
        XCTAssertEqual(plain, "sent")
        XCTAssertEqual(steps, ["authorize", "keys", "check", "send"])

        let upgraded = try await runAction(keysAdded: true)
        XCTAssertEqual(upgraded, "sent after adding keys", "The request learns whether keys were added")
    }

    func testARefusedPinAddsNoKeyAndSendsNothing() async {
        do {
            _ = try await runAction(refusedAt: "authorize")
            XCTFail("The action ran past a refused PIN")
        } catch {
            XCTAssertTrue(error is Refused)
        }
        XCTAssertEqual(steps, ["authorize"])
    }

    func testKeysThatCouldNotBeAddedSendNothing() async {
        do {
            _ = try await runAction(refusedAt: "keys")
            XCTFail("The action sent without the identity's own keys")
        } catch {
            XCTAssertTrue(error is Refused)
        }
        XCTAssertEqual(steps, ["authorize", "keys"])
    }

    func testARequestThatMayNotGoOutIsNotSent() async {
        do {
            _ = try await runAction(refusedAt: "check")
            XCTFail("The action sent past a refused check")
        } catch {
            XCTAssertTrue(error is Refused)
        }
        XCTAssertEqual(steps, ["authorize", "keys", "check"])
    }

    /// The check as the contacts service runs it before a request goes out.
    private func check(read: Error? = nil, route: Result<ContactRequestRoute, Error>) async throws {
        try SwiftDashSDKContactsService.requireClassical(try await step(read: read, route: route))
    }

    private func step(read: Error? = nil, route: Result<ContactRequestRoute, Error>) async throws -> ContactRequestStep {
        try await SwiftDashSDKContactsService.contactRequestStep(
            readKeyExchangeRequests: {
                self.steps.append("read")
                if let read { throw read }
            },
            route: {
                self.steps.append("route")
                return try route.get()
            })
    }

    private func refusal(read: Error? = nil, route: Result<ContactRequestRoute, Error>) async -> String? {
        do {
            try await check(read: read, route: route)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    func testBelowProtocol16NothingIsReadAndTheRequestGoesOut() async throws {
        try await check(read: PlatformWalletError.protocolVersionNotActive("15"), route: .failure(Refused()))
        XCTAssertEqual(steps, ["read"], "The route is not asked for")
    }

    func testAClassicalRequestGoesOutOnceTheOthersAreRead() async throws {
        for route: ContactRequestRoute in [.classical, .classicalKeysMissing] {
            steps = []
            try await check(route: .success(route))
            XCTAssertEqual(steps, ["read", "route"])
        }
    }

    func testTheCheckNamesTheStepTheRouteAsksFor() async throws {
        let expected: [(ContactRequestRoute, ContactRequestStep)] = [
            (.classical, .classical), (.classicalKeysMissing, .enableDashPay),
            (.keyExchange, .keyExchange), (.keyExchangeKeysMissing, .addKeyExchangeKeys),
        ]
        for (route, step) in expected {
            let named = try await self.step(route: .success(route))
            XCTAssertEqual(named, step, "\(route)")
        }
        let below = try await step(
            read: PlatformWalletError.protocolVersionNotActive("15"), route: .success(.keyExchange))
        XCTAssertEqual(below, .classical)
    }

    func testRequestsThatCouldNotBeReadStopTheRequestInWords() async {
        let unread = await refusal(read: PlatformWalletError.walletOperation("raw SDK text"), route: .success(.classical))
        XCTAssertEqual(steps, ["read"])
        XCTAssertNotNil(unread)
        XCTAssertFalse(unread?.contains("raw SDK text") ?? true)

        // The SDK says with the route that a read left some of this contact's requests open.
        let open = await refusal(route: .failure(PlatformWalletError.privateContactStoreNotRead("raw SDK text")))
        XCTAssertEqual(open, unread)
    }

    func testAContactReachedThroughAKeyExchangeNeedsANewerApp() async {
        let expected = SwiftDashSDKContactsService.ServiceError.needsNewerApp.localizedDescription
        for route: ContactRequestRoute in [.keyExchange, .keyExchangeKeysMissing] {
            let text = await refusal(route: .success(route))
            XCTAssertEqual(text, expected)
        }
    }

    func testTheContactRefusalsOfTheSDKHaveSentences() {
        let refusals: [PlatformWalletError] = [
            .privateContactStoreNotRead("raw SDK text"), .keyExchangeRequestsUsedUp("raw SDK text"),
            .contactInfoNotFullyReadable("raw SDK text"), .privateContactRequestNeedsPrivateReply("raw SDK text"),
        ]
        let texts = refusals.map { SwiftDashSDKContactsService.ServiceError.sdk($0).localizedDescription }
        XCTAssertFalse(texts.contains { $0.contains("raw SDK text") }, "\(texts)")
        XCTAssertEqual(Set(texts).count, refusals.count)
    }

    func testTheContactsTabIsTheEnableIntroWhileThePairIsMissing() {
        let viewModel = ContactsViewModel()
        viewModel.needsDashPayEnable = true
        XCTAssertTrue(viewModel.showsDashPayIntro)

        viewModel.needsDashPayEnable = false
        XCTAssertFalse(viewModel.showsDashPayIntro)
    }

    /// Send to a username adds the pair from a sheet over the tab, which gets
    /// no `onAppear` when the sheet closes.
    func testKeysAddedOnAnotherScreenEndTheIntro() {
        let own = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
        let viewModel = ContactsViewModel(ownIdentityId: { own })
        viewModel.needsDashPayEnable = true

        SwiftDashSDKContactsService.shared.confirmDashPayKeysOnPlatform(identityId: Data(own.reversed()))
        XCTAssertTrue(viewModel.showsDashPayIntro, "Another identity's keys say nothing about this one")

        SwiftDashSDKContactsService.shared.confirmDashPayKeysOnPlatform(identityId: own)
        XCTAssertFalse(viewModel.showsDashPayIntro)
    }

    func testTheFeeOfEnablingDashPayIsALimitAboveWhatIsCharged() {
        // In credits, for both keys: at protocol version 16, and on testnet.
        for charged: UInt64 in [83_503_320, 58_876_780] {
            XCTAssertGreaterThan(SwiftDashSDKContactsService.enableDashPayFeeLimitCredits, charged)
        }
        let limit = UInt64(200_000).formattedDashAmountWithoutCurrencySymbol
        XCTAssertTrue(
            ContactsViewModel().enableDashPayFeeText.hasPrefix(TransferCost.marked("\(limit) DASH", .limit)),
            ContactsViewModel().enableDashPayFeeText)
    }
}
