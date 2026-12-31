//
//  CardsRelayPaymentStateStoreTests.swift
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
import XCTest

/// The one place that writes what became of a shielded payment: a start that succeeds once, and a state whose every
/// change is written with its source, logged once and announced once.
final class CardsRelayPaymentStateStoreTests: XCTestCase {
    private typealias StoreError = CardsRelayOrderStore.StoreError
    private typealias State = CardsRelayPaymentState

    private let notes = CardsRelayShieldedPayment.fixtureNullifiers
    private let start = Date(timeIntervalSince1970: 1_800_000_000.123)
    private let id = "shielded-1"

    private final class World: @unchecked Sendable {
        var now = Date(timeIntervalSince1970: 1_800_000_000.123)
        var lines: [String] = []
        var posted = 0
    }

    private var db: Connection!
    private var world = World()
    private var store: CardsRelayOrderStore!
    private var token: NSObjectProtocol?

    override func setUp() async throws {
        try await super.setUp()
        db = try CardsRelayTestDatabase.migrated()
        let world = World()
        self.world = world
        store = CardsRelayOrderStore(connection: db, now: { world.now }, log: { world.lines.append($0) },
                                     purchaseRowsDeleted: { _ in })
        token = NotificationCenter.default.addObserver(forName: CardsRelayOrderStore.readsDidChange, object: nil,
                                                       queue: nil) { _ in world.posted += 1 }
    }

    override func tearDown() async throws {
        token.map(NotificationCenter.default.removeObserver)
        try await super.tearDown()
    }

    private func saved() async throws -> CardsRelaySavedOrder {
        let order = try await store.order(id: id)
        return try XCTUnwrap(order)
    }

    /// Saves the order and forgets what that wrote and posted.
    private func save(_ payment: CardsRelayShieldedPayment = .fixture(), paidAt: Date? = nil) async throws {
        try await store.save(.shieldedFixture(payment, paidAt: paidAt))
        world.posted = 0
        world.lines = []
    }

    private func startedOrder() async throws {
        try await save(.fixture(startedAtMs: 1_800_000_000_123, state: .possiblyPaid, source: .start))
    }

    private func error(of block: () async throws -> Void) async -> StoreError? {
        do {
            try await block()
            return nil
        } catch {
            return error as? StoreError
        }
    }

    private func changeLine(_ from: String, _ to: String, _ source: String) -> String {
        "shielded=state order=shielded-1 paymentNetwork=shielded from=\(from) to=\(to) source=\(source)"
    }

    // MARK: - The start

    func testTheStartIsWrittenWhole() async throws {
        try await save()
        try await store.start(order: id, nullifiers: Array(notes))
        let order = try await saved()
        XCTAssertEqual(order, .shieldedFixture(.fixture(startedAtMs: 1_800_000_000_123, state: .possiblyPaid,
                                                        source: .start)))
        XCTAssertEqual(world.lines, [changeLine("none", "possiblyPaid", "start")])
        XCTAssertEqual(world.posted, 1)
    }

    func testAPaymentIsStartedOnceWhateverBecameOfIt() async throws {
        let reports: [[State.Evidence]] = [[], [.send(.notSent, .none)], [.send(.unclear, .none)],
                                           [.send(.sent, .none)], [.row(.failed)]]
        for reported in reports {
            try await setUp()
            try await save()
            try await store.start(order: id, nullifiers: Array(notes))
            for evidence in reported { try await store.apply(evidence, order: id) }
            let before = try await saved()
            world.lines = []
            let refused = await error { try await self.store.start(order: self.id, nullifiers: Array(self.notes)) }
            XCTAssertEqual(refused, .paymentAlreadyStarted)
            let after = try await saved()
            XCTAssertEqual(after, before)
            XCTAssertEqual(world.lines, [])
        }
    }

    func testOfTwoStartsAtOnceOneSucceeds() async throws {
        try await save()
        let store = try XCTUnwrap(store), id = id, notes = Array(notes)
        let succeeded = await withTaskGroup(of: Bool.self) { group in
            for _ in 0..<2 {
                group.addTask {
                    do {
                        try await store.start(order: id, nullifiers: notes)
                        return true
                    } catch { return false }
                }
            }
            return await group.reduce(into: [Bool]()) { $0.append($1) }
        }
        XCTAssertEqual(succeeded.filter { $0 }.count, 1)
        XCTAssertEqual(world.lines.count, 1)
    }

    func testOnlyASavedShieldedOrderIsStarted() async throws {
        try await store.save(.fixture(id: "core"))
        for id in ["nobody", "core"] {
            let refused = await error { try await self.store.start(order: id, nullifiers: Array(self.notes)) }
            XCTAssertEqual(refused, .orderNotInExpectedState, id)
        }
        let core = try await store.order(id: "core")
        XCTAssertEqual(core, .fixture(id: "core"))
    }

    func testAStartWithoutWholeNotesIsRefusedOnceTheOrderIsKnown() async throws {
        try await save()
        for notes in [[], [Data(repeating: 1, count: 31)], [Data(repeating: 1, count: 32), Data()]] {
            for (id, expected) in [(id, .notesUnknown), ("nobody", .orderNotInExpectedState)]
                as [(String, CardsRelayOrderStore.StoreError)] {
                let refused = await error { try await self.store.start(order: id, nullifiers: notes) }
                XCTAssertEqual(refused, expected)
            }
        }
        let order = try await saved()
        XCTAssertEqual(order, .shieldedFixture())
    }

    func testAStartThatCannotBeWrittenLeavesTheOrderAsItWas() async throws {
        try await save()
        try db.execute("""
        CREATE TRIGGER fail BEFORE UPDATE ON cardsrelay_orders BEGIN SELECT RAISE(ABORT, 'full'); END
        """)
        do {
            try await store.start(order: id, nullifiers: Array(notes))
            XCTFail("no error")
        } catch {
            XCTAssertNil(error as? StoreError, "told apart from the refusals")
        }
        let order = try await saved()
        XCTAssertEqual(order, .shieldedFixture())
        XCTAssertEqual(world.lines, [])
        XCTAssertEqual(world.posted, 0)
    }

    // MARK: - The state

    private struct Proof {
        let evidence: State.Evidence
        let state: State
        let source: State.Source
        var result: CardsRelaySendResult?
    }

    func testEachSourceWritesTheStateItProves() async throws {
        let proofs = [
            Proof(evidence: .row(.confirmed), state: .paid, source: .row),
            Proof(evidence: .row(.failed), state: .notSent, source: .row),
            Proof(evidence: .send(.sent, .none), state: .paid, source: .send, result: .sent),
            Proof(evidence: .send(.notSent, .none), state: .notSent, source: .send, result: .notSent),
            Proof(evidence: .send(.unclear, .failed), state: .notSent, source: .row, result: .unclear),
            Proof(evidence: .answer(.paid, nil), state: .paid, source: .cardsRelay),
            Proof(evidence: .answer(.rejected, .refunded), state: .paid, source: .cardsRelay),
        ]
        for proof in proofs {
            let (state, source) = (proof.state, proof.source)
            try await setUp()
            try await startedOrder()
            world.now = start.addingTimeInterval(7)
            let now = try await store.apply(proof.evidence, order: id)
            XCTAssertEqual(now, state)
            let order = try await saved()
            XCTAssertEqual(order, .shieldedFixture(
                .fixture(startedAtMs: 1_800_000_000_123, sendResult: proof.result, state: state, source: source),
                paidAt: state == .paid ? Date(timeIntervalSince1970: 1_800_000_007) : nil))
            XCTAssertEqual(world.lines, [changeLine("possiblyPaid", state.rawValue, source.rawValue)])
            XCTAssertEqual(world.posted, 1)
        }
    }

    func testEvidenceThatChangesNothingWritesLogsAndAnnouncesNothing() async throws {
        try await startedOrder()
        for evidence in [State.Evidence.row(.pending), .row(.unknown), .row(.none), .answer(.unpaid, nil),
                         .answer(.rejected, .quoteExpired)] {
            let state = try await store.apply(evidence, order: id)
            XCTAssertEqual(state, .possiblyPaid)
        }
        let order = try await saved()
        XCTAssertEqual(order.shielded?.stateSource, .start, "an unchanged state keeps its source")
        XCTAssertEqual(world.lines, [])
        XCTAssertEqual(world.posted, 0)
    }

    func testAResultThatLeavesTheStateIsKept() async throws {
        try await startedOrder()
        let state = try await store.apply(.send(.notSent, .pending), order: id)
        XCTAssertEqual(state, .possiblyPaid)
        let order = try await saved()
        XCTAssertEqual(order.shielded?.sendResult, .notSent)
        XCTAssertEqual(world.lines, [])
        // The row is gone later: the result kept decides.
        let later = try await store.apply(.row(.none), order: id)
        XCTAssertEqual(later, .notSent)
        XCTAssertEqual(world.lines, [changeLine("possiblyPaid", "notSent", "send")])
    }

    func testACorrectedRowIsFollowedUntilTheOrderIsPaid() async throws {
        try await startedOrder()
        for row in [State.Row.failed, .confirmed, .failed] { try await store.apply(.row(row), order: id) }
        let order = try await saved()
        XCTAssertEqual(order.shielded?.state, .paid)
        XCTAssertEqual(world.lines,
                       [changeLine("possiblyPaid", "notSent", "row"), changeLine("notSent", "paid", "row")])
    }

    func testPaidKeepsItsFirstProofAndTime() async throws {
        try await startedOrder()
        try await store.apply(.send(.sent, .none), order: id)
        let first = try await saved()
        world.now = start.addingTimeInterval(600)
        for evidence in [State.Evidence.row(.confirmed), .row(.failed), .answer(.fulfilled, nil)] {
            let state = try await store.apply(evidence, order: id)
            XCTAssertEqual(state, .paid)
        }
        let order = try await saved()
        XCTAssertEqual(order, first)
        XCTAssertEqual(world.lines.count, 1)
        XCTAssertEqual(world.posted, 1)
    }

    // MARK: - A report without a start

    func testAResultWithoutAStartIsKeptAndCountsAsStarted() async throws {
        for (result, state) in [(CardsRelaySendResult.sent, State.paid), (.unclear, .possiblyPaid)] {
            try await setUp()
            try await save()
            let now = try await store.apply(.send(result, .none), order: id)
            XCTAssertEqual(now, state)
            let order = try await saved()
            XCTAssertEqual(order.shielded, .fixture(startedAtMs: 1_800_000_000_123, nullifiers: [], sendResult: result,
                                                    state: state, source: .send))
            XCTAssertEqual(world.lines, [
                "shielded=startMissing order=shielded-1 paymentNetwork=shielded result=\(result.rawValue)",
                changeLine("none", state.rawValue, "send"),
            ])
            let isRemoved = try await store.removeUnpaid(order: id)
            XCTAssertFalse(isRemoved)
        }
    }

    func testNotSentWithoutAStartChangesNothing() async throws {
        try await save()
        let state = try await store.apply(.send(.notSent, .none), order: id)
        XCTAssertNil(state)
        let order = try await saved()
        XCTAssertEqual(order, .shieldedFixture())
        XCTAssertEqual(world.lines,
                       ["shielded=startMissing order=shielded-1 paymentNetwork=shielded result=notSent"])
        XCTAssertEqual(world.posted, 0)
    }

    func testARowSaysNothingOfAnOrderNeverStarted() async throws {
        try await save()
        for row in [State.Row.none, .unknown, .pending] {
            let state = try await store.apply(.row(row), order: id)
            XCTAssertNil(state)
        }
        let order = try await saved()
        XCTAssertEqual(order, .shieldedFixture())
    }

    /// Not expected, since such an order is not asked about; it must then be neither removed nor started.
    func testCardsRelaysWordAboutAnOrderNeverStartedIsKept() async throws {
        try await save()
        let state = try await store.apply(.answer(.paid, nil), order: id)
        XCTAssertEqual(state, .paid)
        let isRemoved = try await store.removeUnpaid(order: id)
        XCTAssertFalse(isRemoved)
        let refused = await error { try await self.store.start(order: self.id, nullifiers: Array(self.notes)) }
        XCTAssertEqual(refused, .paymentAlreadyStarted)
    }

    // MARK: - Refused and failed writes

    func testAWriteForAnOrderThatIsGoneIsRefused() async throws {
        try await startedOrder()
        try await store.deleteOrders(ofWallet: Data(repeating: 0xA1, count: 32))
        try await store.save(.fixture(id: "core"))
        world.lines = []
        for id in [id, "core"] {
            let refused = await error { try await self.store.apply(.send(.sent, .none), order: id) }
            XCTAssertEqual(refused, .orderNotInExpectedState)
        }
        let order = try await store.order(id: id)
        XCTAssertNil(order)
        XCTAssertEqual(world.lines, [])
    }

    func testAFailedWriteLeavesTheOrderAsItWas() async throws {
        try await startedOrder()
        let before = try await saved()
        try db.execute("""
        CREATE TRIGGER fail BEFORE UPDATE OF paymentState ON cardsrelay_orders BEGIN SELECT RAISE(ABORT, 'full'); END
        """)
        do {
            try await store.apply(.send(.sent, .none), order: id)
            XCTFail("no error")
        } catch {}
        let after = try await saved()
        XCTAssertEqual(after, before, "the result is not kept without its state")
        XCTAssertEqual(world.lines, [])
        XCTAssertEqual(world.posted, 0)
    }
}
