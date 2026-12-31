//
//  CardsRelayShieldedOrdersTests.swift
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
import SQLite
import SwiftDashSDK
import XCTest

/// The three calls of the part that pays: save, start, report, and what each refuses.
final class CardsRelayShieldedOrdersTests: XCTestCase {
    private typealias Refusal = CardsRelayShieldedOrders.Refusal

    private let wallet = Data(repeating: 0xA1, count: 32)
    private let recipient = Data(repeating: 9, count: 43)
    private let notes = Array(CardsRelayShieldedPayment.fixtureNullifiers)
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private final class World: @unchecked Sendable {
        var lines: [String] = []
        /// `nil`: the history cannot be read.
        var rows: [ShieldedActivityItem]? = []
        var asked: [CardsRelaySessionKey] = []
    }

    private struct Setup {
        let db: Connection
        let store: CardsRelayOrderStore
        let orders: CardsRelayShieldedOrders
        let world: World
    }

    private func setup() throws -> Setup {
        let world = World(), now = now
        let db = try CardsRelayTestDatabase.migrated()
        let log: @Sendable (String) -> Void = { world.lines.append($0) }
        let store = CardsRelayOrderStore(connection: db, now: { now }, log: log, purchaseRowsDeleted: { _ in })
        // Another wallet is active: no call may depend on that.
        let payments = CardsRelayShieldedPayments(
            context: { CardsRelayCallContext(walletId: Data(repeating: 0xEE, count: 32), network: .mainnet) },
            store: store,
            rows: {
                world.asked.append($0)
                return world.rows
            },
            log: log)
        return Setup(db: db, store: store,
                     orders: CardsRelayShieldedOrders(store: store, payments: payments, now: { now }, log: log),
                     world: world)
    }

    private func address() throws -> String {
        try XCTUnwrap(Bech32m.shieldedDisplayAddress(raw43: recipient, mainnet: false))
    }

    private func save(_ setup: Setup, id: String = "shielded-1", orderId: String? = nil,
                      network: CardsRelayPaymentNetwork = .shielded, duffs: UInt64 = 50_000_000) async throws {
        let payable = CardsRelayPayableOrder(id: id, paymentNetwork: network, paymentAddress: try address(),
                                             amount: duffs, expiresAt: now)
        try await setup.orders.save(
            payable, of: .fixture(id: orderId ?? id, status: .unpaid),
            card: .init(merchantId: "merchant", amount: .denomination(.init(text: "25")), price: 25,
                        merchantName: "Mock Number", merchantUrl: "https://mock.example",
                        merchantIconUrl: "https://mock.example/icon.png"),
            refundAddress: CardsRelaySavedOrder.fixtureRefundAddress,
            session: CardsRelaySessionKey(walletId: wallet, network: .testnet))
    }

    private func row(_ status: ShieldedActivityItem.Status) -> ShieldedActivityItem {
        .paymentFixture(status, recipient: recipient, createdAtMs: UInt64(now.timeIntervalSince1970 * 1000) + 5)
    }

    private func refusal(_ block: () async throws -> Void) async -> Refusal? {
        do {
            try await block()
            return nil
        } catch { return error as? Refusal }
    }

    private func fails(_ block: () async throws -> Void) async -> Bool {
        do {
            try await block()
            return false
        } catch { return error is CardsRelayShieldedOrders.ResultNotSaved }
    }

    private func failWrites(_ setup: Setup, _ event: String) throws {
        try setup.db.execute("""
        CREATE TRIGGER fail BEFORE \(event) ON cardsrelay_orders BEGIN SELECT RAISE(ABORT, 'secret text'); END
        """)
    }

    // MARK: - Save

    func testTheOrderIsSavedWithEverythingItIsFollowedBy() async throws {
        let setup = try setup()
        try await save(setup)
        let saved = try await setup.store.order(id: "shielded-1")
        XCTAssertEqual(saved, CardsRelaySavedOrder(
            id: "shielded-1", walletId: wallet, network: .testnet, paymentAddress: try address(),
            refundAddress: CardsRelaySavedOrder.fixtureRefundAddress, percentDiscount: "5", savingsBasisPoints: 500,
            merchantName: "Mock Number", merchantUrl: "https://mock.example",
            merchantIconUrl: "https://mock.example/icon.png", price: 25, createdAt: now, txId: nil, paidAt: nil,
            shielded: CardsRelayShieldedPayment(duffs: 50_000_000)))
        XCTAssertEqual(setup.world.lines, ["shielded=saved order=shielded-1 paymentNetwork=shielded"])
    }

    func testWhatCannotBeSavedIsRefusedAndNothingWasSent() async throws {
        let setup = try setup()
        let core = await refusal { try await save(setup, network: .core) }
        let otherOrder = await refusal { try await save(setup, orderId: "order-2") }
        XCTAssertEqual([core, otherOrder], [.orderNotSaved, .orderNotSaved])
        let none = try await setup.store.order(id: "shielded-1")
        XCTAssertNil(none)

        let tooLarge = await refusal { try await save(setup, duffs: UInt64(Int64.max) + 1) }
        XCTAssertEqual(tooLarge, .orderNotSaved)
        let notKept = try await setup.store.order(id: "shielded-1")
        XCTAssertNil(notKept)

        try await save(setup)
        let again = await refusal { try await save(setup) }
        XCTAssertEqual(again, .orderNotSaved)
        try await setup.orders.start(order: "shielded-1", nullifiers: notes)
        let started = await refusal { try await save(setup) }
        XCTAssertEqual(started, .alreadyStarted)
        try setup.db.run("UPDATE cardsrelay_orders SET paymentState = 'other'")
        let unreadable = await refusal { try await save(setup) }
        XCTAssertEqual(unreadable, .orderNotRead)
        try failWrites(setup, "INSERT")
        let failed = await refusal { try await save(setup, id: "shielded-2") }
        XCTAssertEqual(failed, .orderNotSaved)
        XCTAssertEqual(setup.world.lines.last,
                       "shielded=storageFailed order=shielded-2 paymentNetwork=shielded action=save")
        XCTAssertTrue(Refusal.orderNotSaved.nothingWasSent)
    }

    // MARK: - Start

    func testTheStartIsRefusedInTheOrderOfTheContract() async throws {
        let setup = try setup()
        let short = [Data(repeating: 1, count: 31)]
        var refusals: [Refusal?] = []
        func start(_ nullifiers: [Data]) async {
            refusals.append(await refusal { try await setup.orders.start(order: "shielded-1", nullifiers: nullifiers) })
        }
        await start([])
        try await save(setup)
        await start([])
        await start(short)
        try failWrites(setup, "UPDATE")
        await start(notes)
        try setup.db.execute("DROP TRIGGER fail")
        try await setup.orders.start(order: "shielded-1", nullifiers: notes)
        try await setup.orders.report(.notSent, order: "shielded-1")
        await start(notes)
        await start([])
        XCTAssertEqual(refusals, [.orderNotSaved, .notesUnknown, .notesUnknown, .startNotWritten, .alreadyStarted,
                                  .alreadyStarted])
        let logged = setup.world.lines.filter { $0.contains("startRefused") }
            .map { $0.components(separatedBy: "=").last }
        XCTAssertEqual(logged, refusals.map { $0?.rawValue })
        XCTAssertTrue(setup.world.lines.contains(
            "shielded=storageFailed order=shielded-1 paymentNetwork=shielded action=start"))
    }

    /// Nobody knows whether its payment was started before.
    func testAnOrderThatCannotBeReadIsNotSaidToBeUnpaid() async throws {
        for damage in ["UPDATE cardsrelay_orders SET paymentState = 'other'",
                       "ALTER TABLE cardsrelay_orders RENAME TO away"] {
            for nullifiers in [notes, []] {
                let setup = try setup()
                try await save(setup)
                try await setup.orders.start(order: "shielded-1", nullifiers: notes)
                try setup.db.execute(damage)
                setup.world.lines = []
                let refusal = await refusal {
                    try await setup.orders.start(order: "shielded-1", nullifiers: nullifiers)
                }
                XCTAssertEqual(refusal, .orderNotRead)
                XCTAssertEqual(refusal?.nothingWasSent, false)
                XCTAssertEqual(setup.world.lines, [
                    "shielded=storageFailed order=shielded-1 paymentNetwork=shielded action=start",
                    "shielded=startRefused order=shielded-1 paymentNetwork=shielded reason=orderNotRead",
                ])
            }
        }
    }

    // MARK: - Report

    private struct Report {
        let result: CardsRelaySendResult
        /// `nil`: the history has no such payment.
        var row: ShieldedActivityItem.Status?
        let state: CardsRelayPaymentState
    }

    func testEachResultIsDecidedWithTheRowOfThePayment() async throws {
        let reports: [Report] = [
            Report(result: .sent, state: .paid), Report(result: .sent, row: .failed, state: .paid),
            Report(result: .notSent, state: .notSent), Report(result: .notSent, row: .pending, state: .possiblyPaid),
            Report(result: .notSent, row: .unknown, state: .possiblyPaid),
            Report(result: .notSent, row: .confirmed, state: .paid), Report(result: .unclear, state: .possiblyPaid),
            Report(result: .unclear, row: .failed, state: .notSent),
        ]
        for report in reports {
            let setup = try setup()
            try await save(setup)
            try await setup.orders.start(order: "shielded-1", nullifiers: notes)
            setup.world.rows = report.row.map { [row($0)] } ?? []
            let state = try await setup.orders.report(report.result, order: "shielded-1")
            XCTAssertEqual(state, report.state, "\(report)")
            XCTAssertEqual(setup.world.asked, [CardsRelaySessionKey(walletId: wallet, network: .testnet)])
        }
    }

    func testAHistoryThatCannotBeReadLeavesAPaymentNotSentUnclear() async throws {
        let setup = try setup()
        try await save(setup)
        try await setup.orders.start(order: "shielded-1", nullifiers: notes)
        setup.world.rows = nil
        let state = try await setup.orders.report(.notSent, order: "shielded-1")
        XCTAssertEqual(state, .possiblyPaid)
        let saved = try await setup.store.order(id: "shielded-1")
        XCTAssertEqual(saved?.shielded?.sendResult, .notSent)
    }

    func testAReportWithoutAStart() async throws {
        let setup = try setup()
        try await save(setup)
        let notSent = try await setup.orders.report(.notSent, order: "shielded-1")
        XCTAssertNil(notSent)
        let sent = try await setup.orders.report(.sent, order: "shielded-1")
        XCTAssertEqual(sent, .paid)
    }

    func testAResultThatCannotBeSavedIsNoFailedPayment() async throws {
        let setup = try setup()
        try await save(setup)
        try await setup.orders.start(order: "shielded-1", nullifiers: notes)
        try failWrites(setup, "UPDATE")
        let isNotSaved = await fails { try await setup.orders.report(.sent, order: "shielded-1") }
        XCTAssertTrue(isNotSaved)
        let saved = try await setup.store.order(id: "shielded-1")
        XCTAssertEqual(saved?.shielded?.state, .possiblyPaid)
        XCTAssertEqual(setup.world.lines.last,
                       "shielded=storageFailed order=shielded-1 paymentNetwork=shielded action=report")
    }

    func testAReportForAWipedOrderBringsNothingBack() async throws {
        let setup = try setup()
        try await save(setup)
        try await setup.orders.start(order: "shielded-1", nullifiers: notes)
        try await setup.store.deleteOrders(ofWallet: wallet)
        let isNotSaved = await fails { try await setup.orders.report(.sent, order: "shielded-1") }
        XCTAssertTrue(isNotSaved)
        let saved = try await setup.store.order(id: "shielded-1")
        XCTAssertNil(saved)
    }

    // MARK: - Privacy

    func testNoLineOfAPurchaseHoldsAnythingPrivate() async throws {
        let setup = try setup()
        try await save(setup)
        _ = await refusal { try await setup.orders.start(order: "shielded-1", nullifiers: []) }
        try await setup.orders.start(order: "shielded-1", nullifiers: notes)
        try failWrites(setup, "UPDATE")
        _ = await fails { try await setup.orders.report(.sent, order: "shielded-1") }
        try setup.db.execute("DROP TRIGGER fail")
        try await setup.orders.report(.sent, order: "shielded-1")
        XCTAssertGreaterThanOrEqual(setup.world.lines.count, 5)
        let secrets = [try address(), CardsRelaySavedOrder.fixtureRefundAddress, "50000000", "secret text"]
            + notes.map { $0.hexEncodedString() }
        for line in setup.world.lines {
            for secret in secrets { XCTAssertFalse(line.contains(secret), line) }
        }
    }
}
