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
    private typealias ServiceError = SwiftDashSDKContactsService.ServiceError
    private struct Refused: Error {}

    /// What a contact action did, in order.
    private var steps: [String] = []

    /// A contact action as the contacts service runs it. `now` is the step the
    /// SDK names after the PIN, `agreed` the one the user was shown, and
    /// `refusedAt` the part that throws.
    private func runAction(
        agreed: ContactRequestStep?, now: ContactRequestStep, refusedAt: String? = nil
    ) async throws -> String {
        func part(_ name: String) throws {
            steps.append(name)
            if name == refusedAt { throw Refused() }
        }
        return try await SwiftDashSDKContactsService.runContactAction(
            agreed: agreed,
            authorize: { try part("authorize") },
            currentStep: {
                try part("step")
                return now
            },
            ensureOwnKeys: { try part("keys") },
            sendClassical: {
                try part("send")
                return "classical"
            },
            sendThroughKeyExchange: {
                try part("pay")
                return "private"
            })
    }

    private func refusal(
        agreed: ContactRequestStep?, now: ContactRequestStep, refusedAt: String? = nil
    ) async -> Error? {
        steps = []
        do {
            _ = try await runAction(agreed: agreed, now: now, refusedAt: refusedAt)
            return nil
        } catch {
            return error
        }
    }

    func testAClassicalRequestAsksThePinThenTheWayThenAddsTheKeysThenSends() async throws {
        for agreed: ContactRequestStep? in [.classical, nil] {
            steps = []
            let sent = try await runAction(agreed: agreed, now: .classical)
            XCTAssertEqual(sent, "classical")
            XCTAssertEqual(steps, ["authorize", "step", "keys", "send"])
        }
    }

    func testAPrivateRequestIsPaidOnlyAsAgreedAndAddsNoKeys() async throws {
        let sent = try await runAction(agreed: .keyExchange, now: .keyExchange)
        XCTAssertEqual(sent, "private")
        XCTAssertEqual(steps, ["authorize", "step", "pay"])
    }

    func testWithoutAnAgreementNothingIsPaid() async {
        for now: ContactRequestStep in [.keyExchange, .addKeyExchangeKeys] {
            guard case ServiceError.needsAgreement? = await refusal(agreed: nil, now: now) else {
                return XCTFail("\(now) went out without the user's agreement")
            }
            XCTAssertEqual(steps, ["authorize", "step"])
        }
    }

    func testAWayThatChangedSendsNothing() async {
        let changes: [(ContactRequestStep, ContactRequestStep)] = [
            (.classical, .keyExchange), (.keyExchange, .classical), (.classical, .enableDashPay),
            (.keyExchange, .addKeyExchangeKeys),
        ]
        for (agreed, now) in changes {
            guard case ServiceError.requestWayChanged? = await refusal(agreed: agreed, now: now) else {
                return XCTFail("Agreed to \(agreed), and \(now) went out")
            }
            XCTAssertEqual(steps, ["authorize", "step"])
        }
    }

    func testAnIdentityWithoutThePairGetsItWithAnActionThatShowedNoStep() async throws {
        let sent = try await runAction(agreed: nil, now: .enableDashPay)
        XCTAssertEqual(sent, "classical")
        XCTAssertEqual(steps, ["authorize", "step", "keys", "send"])
    }

    func testAPartThatThrowsStopsTheOnesAfterIt() async {
        let expected: [(String, [String])] = [
            ("authorize", ["authorize"]), ("step", ["authorize", "step"]), ("keys", ["authorize", "step", "keys"]),
        ]
        for (part, ran) in expected {
            let error = await refusal(agreed: .classical, now: .classical, refusedAt: part)
            XCTAssertTrue(error is Refused, part)
            XCTAssertEqual(steps, ran)
        }
    }

    /// The step as the contacts service asks for it before a request goes out.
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
            _ = try await step(read: read, route: route)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    func testBelowProtocol16NothingIsReadAndTheContactsKeysDecide() async throws {
        for (eligible, expected): (Bool?, ContactRequestStep) in [
            (true, .classical), (nil, .classical), (false, .notAvailable(.contactHasNoKeys)),
        ] {
            steps = []
            let step = try await SwiftDashSDKContactsService.contactRequestStep(
                readKeyExchangeRequests: {
                    self.steps.append("read")
                    throw PlatformWalletError.protocolVersionNotActive("15")
                },
                route: {
                    self.steps.append("route")
                    return .keyExchange
                },
                eligibleClassically: { eligible })
            XCTAssertEqual(step, expected)
            XCTAssertEqual(steps, ["read"], "The route is not asked for")
        }
    }

    func testTheStepIsTheOneTheRouteAsksFor() async throws {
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

        XCTAssertFalse(viewModel.listOffersDashPayEnable)

        viewModel.needsDashPayEnable = false
        XCTAssertFalse(viewModel.showsDashPayIntro)
    }

    /// Private requests reach an identity without the pair, so the intro must
    /// not cover them, and the list then leads to "Enable DashPay".
    func testAPrivateRequestOrContactTakesThePlaceOfTheIntro() {
        let lists: [(name: String, relationship: ContactRelationship, list: ReferenceWritableKeyPath<ContactsViewModel, [ContactItem]>)] = [
            ("a waiting request", .incoming, \.incomingRequests),
            ("a contact", .established, \.contacts),
            ("a request of one's own", .outgoing, \.outgoingRequests),
            ("one that is on its way", .outgoing, \.unsettledRequests),
        ]
        for (name, relationship, list) in lists {
            let viewModel = ContactsViewModel()
            viewModel.needsDashPayEnable = true
            XCTAssertTrue(viewModel.showsDashPayIntro, name)

            viewModel[keyPath: list] = [
                .fixture(relationship: relationship, createdAt: Date(), requestKind: .keyExchange),
            ]
            XCTAssertFalse(viewModel.showsDashPayIntro, name)
            XCTAssertTrue(viewModel.listOffersDashPayEnable, name)

            viewModel.needsDashPayEnable = false
            XCTAssertFalse(viewModel.showsDashPayIntro, name)
            XCTAssertFalse(viewModel.listOffersDashPayEnable, name)
        }
    }

    func testAContactPaymentIsWrittenInTheRegionsNumberFormat() {
        func text(_ duffs: UInt64, _ direction: DashPayPaymentDirection) -> String {
            SwiftDashSDKContactsService.ContactPayment(
                txid: "", amountDuffs: duffs, direction: direction, memo: nil, date: Date(), fiatString: nil
            ).signedDashText
        }
        let separator = Locale.current.decimalSeparator ?? "."
        XCTAssertEqual(text(3_450_000, .sent), "-0\(separator)0345 DASH")
        XCTAssertEqual(text(1, .received), "+0\(separator)00000001 DASH")
        XCTAssertEqual(text(200_000_000, .received), "+2 DASH")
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
