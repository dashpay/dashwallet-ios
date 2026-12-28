//
//  CardsRelayOrderWatchGuardTests.swift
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

@testable import dashpay
import XCTest

/// What keeps the watch from asking, writing or showing: the session, the account, the wallet, the network and a wipe;
/// and what it leaves in the log.
final class CardsRelayOrderWatchGuardTests: CardsRelayOrderWatchTestCase {
    private func cancelled() async throws {
        orders.answers = [.success(.fixture(status: .rejected, reason: .cancelled))]
        _ = await makeWatch().checkOnce()
    }

    func testNoUsableSessionAsksForSignInAndKeepsTheState() async throws {
        try await cancelled()
        for failure in [CardsRelayError.noSession, .authInvalid] {
            orders.answers = [.failure(failure)]
            let watch = makeWatch()
            let next = await watch.checkOnce()
            XCTAssertEqual(next, .stop)
            XCTAssertEqual(watch.condition, .signInRequired)
        }
        let read = try await stored()
        XCTAssertEqual(read?.reason, "CANCELLED")
    }

    func testTheScreenAppearingAfterSignInChecksAgain() async throws {
        orders.answers = [.failure(.noSession), .success(.fixture(status: .fulfilled, cards: [.fixture()]))]
        let watch = makeWatch()
        watch.start()
        await watch.finished()
        watch.stop()
        watch.start()
        await watch.finished()
        XCTAssertEqual(orders.calls.count, 2)
        XCTAssertNil(watch.condition)
    }

    func testAnAccountWithoutTheOrderIsToldSoAndTheStateIsKept() async throws {
        try await cancelled()
        orders.answers = [.failure(.orderNotFound)]
        let watch = makeWatch()
        let next = await watch.checkOnce()
        XCTAssertEqual(next, .stop)
        XCTAssertEqual(watch.condition, .otherAccount)
        let read = try await stored()
        XCTAssertEqual(read?.reason, "CANCELLED")
    }

    func testNothingIsAskedUnderAnotherWalletOrNetworkAndChecksResume() async throws {
        let other = CardsRelayCallContext(walletId: Data(repeating: 0xB2, count: 32), network: .testnet)
        let mainnet = CardsRelayCallContext(walletId: wallet, network: .mainnet)
        let none = CardsRelayCallContext(walletId: nil, network: .testnet)
        let watch = makeWatch()
        for away in [other, mainnet, none] {
            context.value = away
            let next = await watch.checkOnce()
            XCTAssertEqual(next, .after(2))
        }
        XCTAssertEqual(orders.calls, [])
        context.value = .init(walletId: wallet, network: .testnet)
        _ = await watch.checkOnce()
        XCTAssertEqual(orders.calls.count, 1)
    }

    func testALateAnswerAfterASwitchIsDropped() async throws {
        let context = context!
        let away = CardsRelayCallContext(walletId: Data(repeating: 0xB2, count: 32), network: .testnet)
        orders.during = { context.value = away }
        for answer: Swift.Result<CardsRelayOrder, CardsRelayError> in [.success(.fixture()), .failure(.orderNotFound)] {
            context.value = .init(walletId: wallet, network: .testnet)
            orders.answers = [answer]
            let watch = makeWatch()
            let next = await watch.checkOnce()
            XCTAssertEqual(next, .after(2))
            XCTAssertNil(watch.condition)
        }
        let read = try await stored()
        XCTAssertNil(read)
    }

    func testAWipeWhileAnAnswerIsInFlightWritesNothingAndEndsTheWatch() async throws {
        try await saveOrder()
        let store = store!, wallet = wallet
        orders.during = { try? await store.deleteOrders(ofWallet: wallet) }
        let watch = makeWatch()
        let first = await watch.checkOnce()
        let second = await watch.checkOnce()
        XCTAssertEqual([first, second], [.stop, .stop])
        XCTAssertEqual(orders.calls.count, 1)
        let read = try await stored()
        XCTAssertNil(read)
    }

    func testAWalletBeingWipedIsNotAskedAbout() async throws {
        isWalletWiped = true
        let next = await makeWatch().checkOnce()
        XCTAssertEqual(next, .stop)
        XCTAssertEqual(orders.calls, [])
    }

    // MARK: - Log

    private func count(_ text: String) -> Int { lines.filter { $0.contains(text) }.count }

    func testEachChangeOfTheStateIsLoggedOnceWithTheOrderId() async throws {
        orders.answers = [.success(.fixture()), .success(.fixture()),
                          .success(.fixture(status: .rejected, reason: .refundPending)),
                          .success(.fixture(status: .fulfilled, cards: [.fixture()]))]
        let watch = makeWatch()
        watch.start()
        await watch.finished()
        XCTAssertEqual(count("order=order-1 state=paid"), 1)
        XCTAssertEqual(count("order=order-1 state=rejected reason=refundPending"), 1)
        XCTAssertEqual(count("order=order-1 state=fulfilled"), 1)
        XCTAssertEqual(count("cards=1"), 1)
    }

    func testARepeatedReasonIsLoggedWhenItChanges() async throws {
        let watch = makeWatch()
        context.value = .init(walletId: nil, network: .testnet)
        _ = await watch.checkOnce()
        _ = await watch.checkOnce()
        XCTAssertEqual(count("reason=walletNotActive"), 1)
        context.value = .init(walletId: wallet, network: .testnet)
        orders.answers = [.failure(.orderNotFound)]
        _ = await watch.checkOnce()
        _ = await watch.checkOnce()
        XCTAssertEqual(count("reason=notFoundByPayment"), 1)
    }

    func testTheClientsRepeatedLineIsWrittenOnce() {
        var written: [String] = []
        let filter = CardsRelayChangedLines { written.append($0) }
        ["a", "a", "b", "a", "a"].forEach(filter.write)
        XCTAssertEqual(written, ["a", "b", "a"])
    }

    func testNoLineHoldsACardSecretOrAnAddress() async throws {
        try await saveOrder()
        orders.answers = [
            .success(.fixture(status: .unrecognised("RAW-PROVIDER-TEXT"), reason: .unrecognised("RAW-REASON"))),
            .failure(.unrecognised(code: "RAW-CODE", httpStatus: 500, inputs: [])),
            .success(.fixture(status: .fulfilled, cards: [.fixture(redeemURL: "https://mock.example/secret")])),
        ]
        let watch = makeWatch()
        watch.start()
        await watch.finished()
        XCTAssertFalse(lines.isEmpty)
        for line in lines {
            for secret in ["1111-2222", "0000", "1111222233334444", "mock.example", "RAW-",
                           CardsRelaySavedOrder.fixtureRefundAddress, CardsRelaySavedOrder.fixturePaymentAddress] {
                XCTAssertFalse(line.contains(secret), line)
            }
        }
    }
}
