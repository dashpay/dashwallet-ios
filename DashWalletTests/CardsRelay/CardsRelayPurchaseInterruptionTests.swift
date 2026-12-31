//
//  CardsRelayPurchaseInterruptionTests.swift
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
@testable import dashpay
import SQLite
import XCTest

/// The purchase, the store, the recorder and the reconciler together over SQLite files: at most one payment per order
/// in every pair of outcomes, and a payment is linked to its order again wherever the app was closed.
@MainActor
final class CardsRelayPurchaseInterruptionTests: XCTestCase {
    private typealias World = CardsRelayPurchaseWorld

    /// Where the app is closed. Each names what is on disk by then.
    private enum Point: CaseIterable {
        case orderPlaced, saved, pinOpen, txIdWritten, markedPaid, rowWritten
    }

    private struct NoIcons: GiftCardIconUpdating {
        func updateIcon(txId: Data, walletId: Data?, iconUrl: String) {}
    }

    private let txId = Data(repeating: 1, count: 32)
    private let day: TimeInterval = 24 * 60 * 60
    private var folder = URL(fileURLWithPath: NSTemporaryDirectory())

    override func setUpWithError() throws {
        try super.setUpWithError()
        folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: folder)
        try super.tearDownWithError()
    }

    private func recorder(_ db: Connection) -> GiftCardPurchaseStore {
        GiftCardPurchaseStore(txMetadata: { TransactionMetadataDAOImpl(connection: { db }) }, icons: { NoIcons() },
                              giftCards: { GiftCardsDAOImpl(connection: { db }) })
    }

    /// Runs one purchase and copies its database file as it is at `point`: what a closed app leaves on the disk.
    private func diskLeft(at point: Point,
                          broadcast: World.Broadcast = .accepted) async throws -> (file: String, World) {
        let db = try CardsRelayTestDatabase.migrated(.uri(folder.appendingPathComponent("\(point).db").path))
        let world = try World(database: db)
        world.broadcast = broadcast
        let copy = folder.appendingPathComponent("\(point)-closed.db").path
        let close: () -> Void = {
            // SQLite refuses the copy while a statement of another thread runs, as the DAO's first read may.
            for attempt in 1 ... 100 {
                do {
                    try db.run("VACUUM INTO '\(copy)'")
                    return
                } catch {
                    if attempt == 100 { XCTFail("no copy at \(point): \(error)") }
                    Thread.sleep(forTimeInterval: 0.01)
                }
            }
        }
        let purchases = recorder(db)
        world.whenLogged = { step in
            switch (point, step) {
            case (.orderPlaced, .orderPlaced), (.saved, .saved), (.rowWritten, .paid), (.rowWritten, .outcomeUnknown):
                close()
            default: break
            }
        }
        if point == .pinOpen { world.whilePINIsOpen = close }
        if point == .txIdWritten { world.network.beforeHandOver = close }
        await world.buy(world.makePurchase(record: { purchase in
            if point == .markedPaid { close() }
            return await purchases.recordAndWait(purchase)
        }))
        XCTAssertTrue(FileManager.default.fileExists(atPath: copy), "\(point) was not reached")
        return (copy, world)
    }

    /// The app runs again on the copied file.
    private final class NextRun {
        let db: Connection
        let store: CardsRelayOrderStore
        var now: Date
        var known: Set<Data> = []
        var steps: [CardsRelayPurchaseLog.Step] = []

        init(file: String, now: Date) throws {
            db = try CardsRelayTestDatabase.migrated(.uri(file))
            store = CardsRelayOrderStore(connection: db, purchaseRowsDeleted: { _ in })
            self.now = now
        }
    }

    private func reconciler(_ run: NextRun) -> CardsRelayOrderReconciler {
        let purchases = recorder(run.db)
        return CardsRelayOrderReconciler(CardsRelayOrderReconciler.Dependencies(
            context: { CardsRelayCallContext(walletId: World.wallet, network: .testnet) },
            store: { run.store },
            record: { await purchases.recordAndWait($0) },
            knowsTransaction: { txId, _ in run.known.contains(txId) },
            repairMetadata: { await purchases.repairMetadata(of: $0) },
            walletsOnDevice: { [World.wallet] },
            newTransactions: { Empty().eraseToAnyPublisher() },
            now: { run.now },
            log: { run.steps.append($0) }))
    }

    private func purchaseRows(_ db: Connection) throws -> [Data] {
        try db.prepareRowIterator(GiftCard.table).map { $0[GiftCard.txId] }
    }

    // MARK: - Interruptions

    /// The Dash left: the wallet knows the transaction once it has synced.
    func testAPaymentIsLinkedToItsOrderWhereverTheAppWasClosedAfterIt() async throws {
        for broadcast in [World.Broadcast.accepted, .unknown] {
            for point in [Point.txIdWritten, .markedPaid, .rowWritten] {
                try? FileManager.default.removeItem(at: folder)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let (file, world) = try await diskLeft(at: point, broadcast: broadcast)
                XCTAssertEqual(world.broadcasts.count, 1)
                let run = try NextRun(file: file, now: world.time.addingTimeInterval(2 * day))
                run.known = [txId]
                for _ in 0 ..< 2 { // the second run changes nothing
                    let reconciler = reconciler(run)
                    await reconciler.run(.launch)
                    await reconciler.run(.syncDone)
                    XCTAssertEqual(try purchaseRows(run.db), [txId], "\(point)")
                    let order = try await run.store.order(id: "order-1")
                    XCTAssertEqual(order?.txId, txId, "\(point)")
                    XCTAssertNotNil(order?.paidAt, "\(point)")
                }
                XCTAssertLessThanOrEqual(run.steps.count, 1, "\(point): \(run.steps)")
                XCTAssertEqual(try run.db.pluck(GiftCard.table)?[GiftCard.merchantName], "Mock Number")
                XCTAssertEqual(try run.db.pluck(TransactionMetadata.table)?[TransactionMetadata.service], "cardsrelay")
            }
        }
    }

    /// No Dash left: the order is never shown as a purchase. It goes after a day, unless it holds a txid: then the
    /// app cannot tell it from a paid one.
    func testAnOrderThatWasNotPaidIsNeverAPurchaseAndIsRemovedLater() async throws {
        for point in [Point.orderPlaced, .saved, .pinOpen, .txIdWritten] {
            let (file, world) = try await diskLeft(at: point)
            let run = try NextRun(file: file, now: world.time.addingTimeInterval(day - 1))
            let reconciler = reconciler(run)
            let wasSaved = point != .orderPlaced
            await reconciler.run(.launch)
            await reconciler.run(.syncDone)
            var order = try await run.store.order(id: "order-1")
            XCTAssertEqual(order != nil, wasSaved, "\(point)")
            XCTAssertNil(order?.paidAt, "\(point)")

            run.now = world.time.addingTimeInterval(day + 1)
            await reconciler.run(.syncDone)
            order = try await run.store.order(id: "order-1")
            let isKept = point == .txIdWritten
            XCTAssertEqual(order != nil, isKept, "\(point)")
            XCTAssertEqual(try purchaseRows(run.db), [], "\(point)")
            XCTAssertEqual(run.steps, wasSaved && !isKept ? [.removed(order: "order-1")] : [], "\(point)")
        }
    }

    // MARK: - One payment per order

    private enum OrderOutcome: CaseIterable { case placed, refused, unknown, repeated }

    /// Every outcome of the order with every outcome of the payment, then Confirm again with CardsRelay answering the
    /// same order: no order is ever paid twice, and nothing private is in any line.
    func testNoPairOfOutcomesPaysAnOrderTwice() async throws {
        let payments: [(World.Broadcast, World.PIN)] = [
            (.accepted, .entered), (.rejected, .entered), (.unknown, .entered), (.throwsUnclassified, .entered),
            (.accepted, .cancelled),
        ]
        let marked = "yMarked secret text of CardsRelay"
        let unknown = CardsRelayError.orderMayExist(
            after: .unrecognised(code: marked, httpStatus: 422, inputs: [marked]))
        var lines: [String] = []
        for orderOutcome in OrderOutcome.allCases {
            for (broadcast, pin) in payments {
                let name = "\(orderOutcome) \(broadcast) \(pin)"
                let world = try World()
                world.broadcast = broadcast
                world.pin = pin
                let purchase = world.makePurchase()
                let order = try World.order()
                switch orderOutcome {
                case .placed: world.orders.answers = [.success(order)]
                case .refused:
                    world.orders.answers = [.failure(CardsRelayError.invalidInput(inputs: ["refundAddress"]))]
                case .unknown: world.orders.answers = [.failure(unknown)]
                case .repeated: world.orders.answers = [.failure(unknown), .success(order)]
                }
                await world.buy(purchase)
                if orderOutcome == .repeated { await world.buy(purchase) }
                let isPaid = orderOutcome == .placed || orderOutcome == .repeated
                XCTAssertEqual(world.broadcasts.count, isPaid && pin == .entered ? 1 : 0, name)

                // Whatever happened, the network now works and CardsRelay answers this very order to any request.
                world.broadcast = .accepted
                world.pin = .entered
                world.orders.answers = [.success(order)]
                for _ in 0 ..< 2 {
                    world.passOrderWait()
                    await world.buy(purchase)
                }
                XCTAssertLessThanOrEqual(world.broadcasts.count, 1, name)
                XCTAssertLessThanOrEqual(world.records.count, 1, name)
                XCTAssertEqual(world.orders.sent.first?.request.attemptKey, "key-1")
                lines += world.steps.map(CardsRelayPurchaseLog.line)
            }
        }
        XCTAssertGreaterThan(lines.count, 100)
        for secret in [World.refundAddress, World.paymentAddress, "key-", marked, "secret", "a1a1a1"] {
            XCTAssertNil(lines.first { $0.contains(secret) }, secret)
        }
    }
}
