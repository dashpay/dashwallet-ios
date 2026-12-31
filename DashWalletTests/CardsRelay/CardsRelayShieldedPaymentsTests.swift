//
//  CardsRelayShieldedPaymentsTests.swift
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

import Combine
import CoreData
@testable import dashpay
import SQLite
import SwiftDashSDK
import SwiftData
import XCTest

/// Which row of the history is the payment of which saved order, and the states those rows prove.
@MainActor
final class CardsRelayShieldedPaymentsTests: XCTestCase {
    private typealias Item = ShieldedActivityItem

    private static let wallet = Data(repeating: 0xA1, count: 32)
    private static let otherWallet = Data(repeating: 0xB2, count: 32)
    private static let recipient = Data(repeating: 9, count: 43)
    private static let notes = CardsRelayShieldedPayment.fixtureNullifiers

    private final class World: @unchecked Sendable {
        var context = CardsRelayCallContext(walletId: CardsRelayShieldedPaymentsTests.wallet, network: .testnet)
        /// `nil`: the history cannot be read.
        var rows: [ShieldedActivityItem]? = []
        var rowReads = 0
        var whileRowsAreRead: () -> Void = {}
        var lines: [String] = []
        var orderReads = 0
    }

    private var db: Connection!
    private var world = World()
    private var store: CardsRelayOrderStore!
    private var payments: CardsRelayShieldedPayments!

    override func setUp() async throws {
        try await super.setUp()
        db = try CardsRelayTestDatabase.migrated()
        let world = World()
        self.world = world
        store = CardsRelayOrderStore(connection: db, log: { world.lines.append($0) }, purchaseRowsDeleted: { _ in })
        payments = CardsRelayShieldedPayments(
            context: { world.context }, store: store,
            rows: { _ in
                world.rowReads += 1
                world.whileRowsAreRead()
                return world.rows
            },
            log: { world.lines.append($0) })
    }

    private func address(_ recipient: Data = recipient, mainnet: Bool = false) throws -> String {
        try XCTUnwrap(Bech32m.shieldedDisplayAddress(raw43: recipient, mainnet: mainnet))
    }

    /// Started at 1000 ms unless told otherwise.
    private func save(_ id: String, _ payment: CardsRelayShieldedPayment? = nil, walletId: Data = wallet,
                      network: WalletEnvironment.NetworkKind = .testnet, address: String? = nil) async throws {
        try await store.save(.shieldedFixture(
            id: id, payment ?? .fixture(startedAtMs: 1000, state: .possiblyPaid, source: .start), walletId: walletId,
            network: network, address: address ?? self.address(mainnet: network == .mainnet)))
        world.lines = []
    }

    private func row(_ status: Item.Status = .confirmed, notes: Set<Data> = notes, at createdAtMs: UInt64 = 2000,
                     to recipient: Data = recipient, entry: UInt8 = 1) -> Item {
        Item(row: Self.activity(status: status.rawValue, notes: notes, at: createdAtMs, to: recipient, entry: entry))
    }

    private static func activity(status: Int = 1, notes: Set<Data> = notes, at createdAtMs: UInt64 = 2000,
                                 to recipient: Data = recipient, entry: UInt8 = 1, kind: Int = 3,
                                 walletId: Data = wallet) -> PersistentShieldedActivity {
        PersistentShieldedActivity(
            walletId: walletId, accountIndex: 0, entryId: Data(repeating: entry, count: 32), kindTag: kind,
            direction: 1, status: status, amount: 50_000_000_000, fee: 0, hasFee: false, blockHeight: 0,
            hasBlockHeight: false, createdAtMs: createdAtMs, identityId: Data(), counterparty: recipient, memo: Data(),
            noteCmxs: Data(), spentNullifiers: notes.reduce(Data(), +))
    }

    private func state(_ id: String) async throws -> CardsRelayPaymentState? {
        try await store.order(id: id)?.shielded?.state
    }

    // MARK: - Bringing states up to date

    func testEachRowStatusIsWrittenAsItsState() async throws {
        let cases: [(Item.Status, CardsRelayPaymentState)] = [
            (.pending, .possiblyPaid), (.confirmed, .paid), (.failed, .notSent), (.unknown, .possiblyPaid),
        ]
        for (index, (status, expected)) in cases.enumerated() {
            let id = "order-\(index)", notes: Set<Data> = [Data(repeating: UInt8(index), count: 32)]
            try await save(id, .fixture(startedAtMs: 1000, nullifiers: notes, state: .possiblyPaid, source: .start))
            world.rows = [row(status, notes: notes)]
            await payments.refresh()
            let state = try await state(id)
            XCTAssertEqual(state, expected, "\(status)")
        }
    }

    func testAnOrderWithoutARowStaysPossiblyPaidUntilTheSendIsKnownToHaveFailed() async throws {
        try await save("silent")
        try await save("not-sent",
                       .fixture(startedAtMs: 1000, sendResult: .notSent, state: .possiblyPaid, source: .row))
        await payments.refresh()
        let silent = try await state("silent"), notSent = try await state("not-sent")
        XCTAssertEqual(silent, .possiblyPaid)
        XCTAssertEqual(notSent, .notSent)
    }

    func testOnlyStartedUnpaidOrdersOfTheActiveWalletNeedTheHistory() async throws {
        try await save("never-started", .fixture())
        try await save("paid", .fixture(startedAtMs: 1000, state: .paid, source: .send))
        try await save("other-wallet", walletId: Self.otherWallet)
        try await save("other-network", network: .mainnet)
        world.rows = [row()]
        await payments.refresh()
        XCTAssertEqual(world.rowReads, 0)
        for id in ["other-wallet", "other-network"] {
            let state = try await state(id)
            XCTAssertEqual(state, .possiblyPaid)
        }
    }

    func testAHistoryThatCannotBeReadDecidesNothing() async throws {
        try await save("started", .fixture(startedAtMs: 1000, sendResult: .notSent, state: .possiblyPaid, source: .row))
        try await save("failed", .fixture(startedAtMs: 1000, state: .notSent, source: .row))
        world.rows = nil
        await payments.refresh()
        let started = try await state("started"), failed = try await state("failed")
        XCTAssertEqual(started, .possiblyPaid)
        XCTAssertEqual(failed, .notSent)
        let order = try await store.order(id: "started")
        let found = await payments.row(of: try XCTUnwrap(order))
        XCTAssertEqual(found.state, .unknown)
        XCTAssertNil(found.item)
    }

    func testNothingIsWrittenOnceAnotherWalletIsActive() async throws {
        try await save("mine")
        world.rows = [row()]
        world.whileRowsAreRead = { [world] in world.context = .init(walletId: Self.otherWallet, network: .testnet) }
        await payments.refresh()
        let state = try await state("mine")
        XCTAssertEqual(state, .possiblyPaid)
        XCTAssertNil(payments.purchase(paidBy: row().match))
    }

    func testTheEarliestOfTwoRowsDecides() async throws {
        try await save("order")
        world.rows = [row(.confirmed, at: 3000, entry: 2), row(.failed, at: 2000)]
        await payments.refresh()
        let order = try await store.order(id: "order")
        XCTAssertEqual(order?.shielded?.state, .notSent)
        let found = await payments.row(of: try XCTUnwrap(order))
        XCTAssertEqual(found.state, .failed)
        XCTAssertEqual(found.item?.id, row(entry: 1).id)
    }

    /// The notes of a payment that failed are free again, and the next order may spend them.
    func testTwoOrdersWithTheSameNotesKeepTheirOwnRows() async throws {
        try await save("first")
        try await save("second", .fixture(startedAtMs: 2500, state: .possiblyPaid, source: .start))
        world.rows = [row(.failed, at: 2000), row(.confirmed, at: 3000, entry: 2)]
        await payments.refresh()
        let first = try await state("first"), second = try await state("second")
        XCTAssertEqual(first, .notSent)
        XCTAssertEqual(second, .paid)
    }

    func testAFailedWriteIsLoggedAndDoesNotStopTheNextOrder() async throws {
        let other: Set<Data> = [Data(repeating: 1, count: 32)]
        try await save("a")
        try await save("b", .fixture(startedAtMs: 1000, nullifiers: other, state: .possiblyPaid, source: .start))
        try db.execute("""
        CREATE TRIGGER fail BEFORE UPDATE ON cardsrelay_orders WHEN OLD.id = 'a' BEGIN SELECT RAISE(ABORT, 'full'); END
        """)
        world.rows = [row(), row(notes: other, entry: 2)]
        await payments.refresh()
        let first = try await state("a"), second = try await state("b")
        XCTAssertEqual(first, .possiblyPaid)
        XCTAssertEqual(second, .paid)
        XCTAssertTrue(world.lines.contains("shielded=storageFailed order=a paymentNetwork=shielded action=row"))
    }

    // MARK: - The order of a row

    func testARowIsTheOrderItsNotesWereSavedFor() async throws {
        try await save("order", .fixture(startedAtMs: 1000, state: .notSent, source: .send))
        await payments.refresh()
        for status in [Item.Status.pending, .confirmed, .failed, .unknown] {
            XCTAssertEqual(payments.purchase(paidBy: row(status).match),
                           .init(orderId: "order", merchantName: "Mock Number",
                                 merchantIconUrl: "https://mock.example/icon.png"))
        }
        let others = [row(notes: [Data(repeating: 1, count: 32)]), row(at: 999), row(at: 0),
                      row(to: Data(repeating: 8, count: 43))]
        for other in others { XCTAssertNil(payments.purchase(paidBy: other.match)) }
    }

    func testAnOrderWithoutNotesOrWithAForeignAddressMatchesNoRow() async throws {
        try await save("reported", .fixture(startedAtMs: 1000, nullifiers: [], state: .paid, source: .send))
        try await save("mainnet-address", address: address(mainnet: true))
        try await save("no-address", address: "not an address")
        await payments.refresh()
        XCTAssertNil(payments.purchase(paidBy: row().match))
    }

    func testAnotherWalletOrNetworkMatchesNoRowUntilItsOwnIsBack() async throws {
        try await save("mine")
        await payments.refresh()
        let own = world.context
        for context in [CardsRelayCallContext(walletId: Self.otherWallet, network: .testnet),
                        .init(walletId: Self.wallet, network: .mainnet), .init(walletId: nil, network: .testnet)] {
            world.context = context
            XCTAssertNil(payments.purchase(paidBy: row().match), "before it is read again")
            await payments.refresh()
            XCTAssertNil(payments.purchase(paidBy: row().match))
        }
        world.context = own
        await payments.refresh()
        XCTAssertNotNil(payments.purchase(paidBy: row().match))
    }

    func testNothingOfTheOrdersIsKnownOnceNoWalletIsLeft() async throws {
        var told = 0
        let listening = payments.purchasesDidChange.sink { told += 1 }
        try await save("order")
        await payments.refresh()
        XCTAssertEqual(told, 1)
        await payments.refresh()
        XCTAssertEqual(told, 1, "nothing changed")
        let own = world.context
        world.context = .init(walletId: nil, network: .testnet)
        await payments.refresh()
        await payments.refresh()
        XCTAssertEqual(told, 2)
        world.context = own
        XCTAssertNil(payments.purchase(paidBy: row().match), "before it is read again")
        listening.cancel()
    }

    func testNothingOfAnotherWalletIsKnownWhenTheStoreCannotBeRead() async throws {
        try await save("order")
        await payments.refresh()
        var told = 0
        let listening = payments.purchasesDidChange.sink { told += 1 }
        defer { listening.cancel() }
        let own = world.context
        world.context = .init(walletId: Self.otherWallet, network: .testnet)
        try db.execute("ALTER TABLE cardsrelay_orders RENAME TO away")
        await payments.refresh()
        XCTAssertEqual(told, 1)
        world.context = own
        XCTAssertNil(payments.purchase(paidBy: row().match))
    }

    func testOfTwoRowsWithTheSameNotesTheEarlierPaidTheOrder() async throws {
        try await save("order")
        await payments.refresh()
        let later = row(.confirmed, at: 3000, entry: 2), first = row(.failed, at: 2000)
        for rows in [[later, first], [first, later]] {
            let paying = CardsRelayShieldedPayments.payingRows(among: rows, match: \.match) {
                self.payments.purchase(paidBy: $0)
            }
            XCTAssertEqual(paying.mapValues(\.row.entryId), ["order": first.entryId])
        }
    }

    func testAThousandRowsReadTheStoreOnce() async throws {
        try await save("paid", .fixture(startedAtMs: 1000, state: .paid, source: .send))
        let world = world
        db.trace { if $0.contains("cardsrelay_orders") { world.orderReads += 1 } }
        await payments.refresh()
        for index in 0..<1000 { _ = payments.purchase(paidBy: row(at: 2000 + UInt64(index)).match) }
        XCTAssertEqual(world.orderReads, 1)
    }

    func testAStoreThatCannotBeReadKeepsWhatWasKnownAndIsLoggedOnce() async throws {
        try await save("order")
        await payments.refresh()
        try db.execute("ALTER TABLE cardsrelay_orders RENAME TO away")
        await payments.refresh()
        await payments.refresh()
        XCTAssertNotNil(payments.purchase(paidBy: row().match))
        XCTAssertEqual(world.lines, ["shielded=storageFailed paymentNetwork=shielded action=row"])
    }

    // MARK: - Triggers

    func testEachTriggerReadsAgain() async throws {
        let triggers = PassthroughSubject<Void, Never>()
        payments.start(on: triggers.eraseToAnyPublisher())
        await payments.broughtUpToDate()
        try await save("order")
        XCTAssertNil(payments.purchase(paidBy: row().match))
        triggers.send()
        await waitFor { self.payments.purchase(paidBy: self.row().match) != nil }
    }

    /// At a launch the wallet is opened after the app is up, and only then its history can be read.
    func testCardsRelayIsAskedOnlyAfterTheHistoryWasRead() async throws {
        let triggers = PassthroughSubject<Void, Never>()
        let startedAtMs = UInt64(Date().timeIntervalSince1970 * 1000) - 60_000
        try await save("in-history", .fixture(startedAtMs: startedAtMs, state: .possiblyPaid, source: .start))
        try await save("unknown", .fixture(startedAtMs: startedAtMs, nullifiers: [Data(repeating: 7, count: 32)],
                                           state: .possiblyPaid, source: .start))
        world.rows = nil
        let orders = CardsRelayOrderWatchTestCase.Orders(), context = CardsRelayOrderWatchTestCase.Context()
        orders.answers = [.failure(.connectionFailed)]
        let check = CardsRelayLaunchCheck(context: context, store: store, orders: orders, wait: CardsRelayCheckWait(),
                                          isWalletWiped: { _ in false }, log: { _ in })
        DWCardsRelayLaunch.follow(payments, on: triggers.eraseToAnyPublisher(), thenAsk: check)
        await waitFor { self.world.rowReads > 0 }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(orders.calls, [])

        world.rows = [row(at: startedAtMs + 5)]
        triggers.send()
        await waitFor { !orders.calls.isEmpty }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(orders.calls, [.byId("unknown")], "the history decided the other one")
        let state = try await state("in-history")
        XCTAssertEqual(state, .paid)
    }

    func testAnswersWalletAndNetworkChangesAndShieldedRowsAreTriggers() async {
        let center = NotificationCenter()
        var count = 0
        let bag = CardsRelayShieldedPayments.changes(center: center, pace: .milliseconds(200)).sink { count += 1 }
        defer { bag.cancel() }
        for name in [CardsRelayOrderStore.readsDidChange, SwiftDashSDKWalletState.activeWalletDidChangeNotification,
                     NSNotification.Name.DWCurrentNetworkDidChange, SwiftDashSDKHost.runtimeDidStartNotification] {
            let before = count
            center.post(name: name, object: nil)
            await waitFor { count == before + 1 }
        }
        let before = count
        for _ in 0..<20 {
            center.post(name: .NSManagedObjectContextDidSave, object: nil,
                        userInfo: [NSInsertedObjectsKey: Set([Self.managedObject("PersistentShieldedActivity")])])
        }
        await waitFor { count > before }
        try? await Task.sleep(for: .milliseconds(500))
        XCTAssertLessThanOrEqual(count - before, 2, "a burst of saves is one or two triggers")
        let after = count
        center.post(name: .NSManagedObjectContextDidSave, object: nil,
                    userInfo: [NSInsertedObjectsKey: Set([Self.managedObject("PersistentCoreAddress")])])
        try? await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(count, after, "a save of something else is none")
    }

    private static func managedObject(_ name: String) -> NSManagedObject {
        let entity = NSEntityDescription()
        entity.name = name
        return NSManagedObject(entity: entity, insertInto: nil)
    }

    // MARK: - The live history

    func testOnlySentPaymentsOfTheWalletAreRead() throws {
        let container = try DashModelContainer.inMemoryWithoutCloudKit()
        let rows = [Self.activity(entry: 1), Self.activity(entry: 2, kind: 2),
                    Self.activity(entry: 3, walletId: Self.otherWallet)]
        rows.forEach(container.mainContext.insert)
        try container.mainContext.save()
        let read = SwiftDashSDKWalletSource.sentShieldedPayments(container: container, walletId: Self.wallet)
        XCTAssertEqual(read?.map(\.entryId), [Data(repeating: 1, count: 32)])
        XCTAssertEqual(read?.first?.match.nullifiers, Self.notes)
        XCTAssertEqual(read?.first?.amountDuffs, 50_000_000)
        XCTAssertEqual(read?.first?.isExternalDestination, true)
        XCTAssertNotNil(read?.first?.destinationAddress)
    }

    private func waitFor(_ condition: () -> Bool, line: UInt = #line) async {
        for _ in 0..<250 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("condition not met", line: line)
    }
}
