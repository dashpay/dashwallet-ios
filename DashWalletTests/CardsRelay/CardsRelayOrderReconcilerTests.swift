//
//  CardsRelayOrderReconcilerTests.swift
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

/// What the wallet does about saved orders after a purchase was cut off, over a real database.
@MainActor
final class CardsRelayOrderReconcilerTests: XCTestCase {
    private typealias Reconciler = CardsRelayOrderReconciler

    private let wallet = Data(repeating: 0xA1, count: 32)
    private let otherWallet = Data(repeating: 0xB2, count: 32)
    private let txId = Data(repeating: 0x11, count: 32)
    private let day: TimeInterval = 24 * 60 * 60
    /// When every fixture order was saved.
    private let saved = Date(timeIntervalSince1970: 1_800_000_000)

    private struct Unreadable: Error {}

    private final class World {
        var context: CardsRelayCallContext
        var now: Date
        var known: Set<Data> = []
        /// `true` when another wallet than the asked one is bound, so nothing can be said.
        var cannotTell = false
        var wallets: Swift.Result<Set<Data>, Error>
        var walletReads = 0
        var lookups = 0
        var whileLookingUp: () async -> Void = {}
        var whileRecording: () async -> Void = {}
        var steps: [CardsRelayPurchaseLog.Step] = []
        var shieldedLines: [String] = []
        var records: [GiftCardPurchaseRecord] = []
        var repairs: [GiftCardPurchaseRecord] = []
        var icons: [String] = []
        /// Whether each access to the metadata ran on the main thread.
        var metadataOnMain: [Bool] = []
        let newTransactions = PassthroughSubject<Void, Never>()
        var newTransactionSubscriptions = 0

        init(wallet: Data, now: Date) {
            context = CardsRelayCallContext(walletId: wallet, network: .testnet)
            self.now = now
            wallets = .success([wallet])
        }
    }

    private var db: Connection!
    private var store: CardsRelayOrderStore!
    private var world: World!
    private var reconciler: Reconciler!
    private var wipes: CardsRelayWipeRecord!
    private var wipesFolder = URL.temporaryDirectory

    override func setUp() async throws {
        try await super.setUp()
        db = try CardsRelayTestDatabase.migrated()
        wipesFolder = .temporaryDirectory.appending(path: "cardsrelay-wipes-\(UUID().uuidString)")
        wipes = CardsRelayWipeRecord(folder: wipesFolder)
        world = World(wallet: wallet, now: saved.addingTimeInterval(60))
        let world: World = self.world
        store = CardsRelayOrderStore(connection: db, now: { world.now }, purchaseRowsDeleted: { _ in })
        reconciler = makeReconciler(store)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: wipesFolder)
        try await super.tearDown()
    }

    private func makeReconciler(_ store: CardsRelayOrderStore) -> Reconciler {
        let world: World = self.world
        let db: Connection = self.db
        let purchases = GiftCardPurchaseStore(txMetadata: {
                                                  TransactionMetadataDAOImpl(connection: {
                                                      world.metadataOnMain.append(Thread.isMainThread)
                                                      return db
                                                  })
                                              },
                                              icons: { Icons(world: world) },
                                              giftCards: { GiftCardsDAOImpl(connection: { db }) })
        return Reconciler(Reconciler.Dependencies(
            context: { world.context },
            store: { store },
            record: {
                world.records.append($0)
                await world.whileRecording()
                return await purchases.recordAndWait($0)
            },
            knowsTransaction: { txId, _ in
                world.lookups += 1
                await world.whileLookingUp()
                return world.cannotTell ? nil : world.known.contains(txId)
            },
            repairMetadata: {
                world.repairs.append($0)
                await purchases.repairMetadata(of: $0)
            },
            wipes: wipes,
            walletsOnDevice: {
                world.walletReads += 1
                return try world.wallets.get()
            },
            newTransactions: {
                world.newTransactions
                    .handleEvents(receiveSubscription: { _ in world.newTransactionSubscriptions += 1 },
                                  receiveCancel: { world.newTransactionSubscriptions -= 1 })
                    .eraseToAnyPublisher()
            },
            now: { world.now },
            log: { world.steps.append($0) },
            logShielded: { world.shieldedLines.append(CardsRelayLog.shieldedLine($0)) }))
    }

    private struct Icons: GiftCardIconUpdating {
        let world: World

        func updateIcon(txId: Data, iconUrl: String) { world.icons.append(iconUrl) }
    }

    private func order(_ id: String = "order-1") async throws -> CardsRelaySavedOrder? { try await store.order(id: id) }

    private func purchaseRows() throws -> Int { try db.scalar(GiftCard.table.count) }

    // MARK: - Linking

    func testAKnownTransactionBecomesThePurchaseOnce() async throws {
        try await store.save(.fixture(txId: txId))
        world.known = [txId]
        await reconciler.run(.launch)

        let linked = try await order()
        XCTAssertEqual(linked?.paidAt, world.now)
        XCTAssertEqual(world.records, [GiftCardPurchaseRecord(
            txidWire: txId, provider: .cardsRelay, merchantName: "Mock Number", merchantUrl: "https://mock.example",
            merchantIconUrl: "https://mock.example/icon.png", price: 25, note: nil)])
        XCTAssertEqual(try purchaseRows(), 1)
        XCTAssertEqual(world.steps, [.linked(order: "order-1", txId: txId)])

        await reconciler.run(.launch)
        XCTAssertEqual(world.records.count, 1, "a second run writes nothing")
        XCTAssertEqual(world.steps.count, 1)
    }

    func testAnUnknownTransactionIsKeptAndLookedForAgain() async throws {
        try await store.save(.fixture(txId: txId))
        await reconciler.run(.launch)
        let kept = try await order()
        XCTAssertEqual(kept, .fixture(txId: txId))
        XCTAssertEqual(try purchaseRows(), 0)

        world.known = [txId]
        await reconciler.run(.syncDone)
        XCTAssertEqual(try purchaseRows(), 1)
    }

    /// Paid with an unknown outcome, or cut off after «marked paid»: the row is written whether or not the wallet
    /// knows the transaction.
    func testAPaidOrderWithNoRowGetsIt() async throws {
        try await store.save(.fixture(txId: txId, paidAt: saved))
        await reconciler.run(.launch)
        XCTAssertEqual(try purchaseRows(), 1)
        let paid = try await order()
        XCTAssertEqual(paid?.paidAt, saved)
    }

    /// The mark failed after the broadcast, the row was written: only a paid purchase has one.
    func testARowWithNoMarkIsRepairedWithoutRewritingIt() async throws {
        try await store.save(.fixture(txId: txId))
        try db.run(GiftCard.table.insert(GiftCard.txId <- txId, GiftCard.merchantName <- "Mock Number",
                                         GiftCard.price <- "25", GiftCard.number <- "a stored card"))
        await reconciler.run(.launch)
        let paid = try await order()
        XCTAssertNotNil(paid?.paidAt)
        XCTAssertEqual(world.records, [])
        XCTAssertEqual(try db.pluck(GiftCard.table)?[GiftCard.number], "a stored card")
    }

    func testAnotherWalletsOrNetworksOrdersAreNotTouched() async throws {
        let orders: [CardsRelaySavedOrder] = [.fixture(id: "wallet", walletId: otherWallet, txId: txId),
                                              .fixture(id: "network", network: .mainnet, txId: txId)]
        for order in orders { try await store.save(order) }
        world.wallets = .success([wallet, otherWallet])
        world.known = [txId]
        await reconciler.run(.syncDone)
        world.now = saved.addingTimeInterval(3 * day)
        await reconciler.run(.syncDone)
        for order in orders {
            let read = try await self.order(order.id)
            XCTAssertEqual(read, order)
        }
        XCTAssertEqual(world.lookups, 0)
    }

    // MARK: - What a purchase can lack

    func testALinkIsLoggedOnlyWhenItsRowIsThere() async throws {
        try await store.save(.fixture(txId: txId, paidAt: saved))
        try db.run("CREATE TRIGGER fail BEFORE INSERT ON gift_cards BEGIN SELECT RAISE(ABORT, 'disk'); END")
        await reconciler.run(.launch)
        XCTAssertEqual(world.steps, [.storageFailed(order: "order-1", .record, .background)])
        try db.run("DROP TRIGGER fail")
        await reconciler.run(.syncDone)
        XCTAssertEqual(world.steps.last, .linked(order: "order-1", txId: txId))
        XCTAssertEqual(try purchaseRows(), 1)
    }

    private func saveCard() throws {
        try db.run(GiftCard.table.insert(GiftCard.txId <- txId, GiftCard.merchantName <- "Mock Number",
                                         GiftCard.price <- "25", GiftCard.number <- "a stored card"))
    }

    func testLostMetadataAndIconAreWrittenAgainAndTheCardStays() async throws {
        try await store.save(.fixture(txId: txId, paidAt: saved))
        try saveCard()
        for trigger in [Reconciler.Trigger.launch, .syncDone] { await reconciler.run(trigger) }
        let metadata = try XCTUnwrap(try db.pluck(TransactionMetadata.table))
        XCTAssertEqual(metadata[TransactionMetadata.service], "cardsrelay")
        XCTAssertEqual(metadata[TransactionMetadata.txCategoryColumn], TxMetadataTaxCategory.expense.rawValue)
        XCTAssertEqual(world.icons, ["https://mock.example/icon.png"], "asked for once per run")
        XCTAssertEqual(world.records, [])
        XCTAssertEqual(try db.pluck(GiftCard.table)?[GiftCard.number], "a stored card")
        XCTAssertEqual(world.steps, [], "nothing was linked")
    }

    func testARepairFillsAnUnknownCategory() async throws {
        try await store.save(.fixture(txId: txId, paidAt: saved))
        try saveCard()
        var metadata = TransactionMetadata(txHash: txId, taxCategory: .unknown)
        metadata.service = "cardsrelay"
        metadata.customIconId = Data([0x01])
        TransactionMetadataDAOImpl(connection: { [db] in db! }).create(dto: metadata)
        await reconciler.run(.launch)
        XCTAssertEqual(try db.pluck(TransactionMetadata.table)?[TransactionMetadata.txCategoryColumn],
                       TxMetadataTaxCategory.expense.rawValue)
    }

    func testARepairKeepsTheCategoryTheWalletUserChose() async throws {
        try await store.save(.fixture(txId: txId, paidAt: saved))
        try saveCard()
        TransactionMetadataDAOImpl(connection: { [db] in db! })
            .create(dto: TransactionMetadata(txHash: txId, taxCategory: .transferOut))
        await reconciler.run(.launch)
        let metadata = try XCTUnwrap(try db.pluck(TransactionMetadata.table))
        XCTAssertEqual(metadata[TransactionMetadata.service], "cardsrelay")
        XCTAssertEqual(metadata[TransactionMetadata.txCategoryColumn], TxMetadataTaxCategory.transferOut.rawValue)
    }

    /// The payment was in the history before the wallet could link it.
    func testALateLinkKeepsTheCategoryTheWalletUserChose() async throws {
        try await store.save(.fixture(txId: txId))
        world.known = [txId]
        TransactionMetadataDAOImpl(connection: { [db] in db! })
            .create(dto: TransactionMetadata(txHash: txId, taxCategory: .transferOut))
        await reconciler.run(.launch)
        XCTAssertEqual(try purchaseRows(), 1)
        let metadata = try XCTUnwrap(try db.pluck(TransactionMetadata.table))
        XCTAssertEqual(metadata[TransactionMetadata.service], "cardsrelay")
        XCTAssertEqual(metadata[TransactionMetadata.txCategoryColumn], TxMetadataTaxCategory.transferOut.rawValue)
    }

    func testTheMetadataIsNeverWrittenOnTheMainThread() async throws {
        try await store.save(.fixture(txId: txId, paidAt: saved))
        await reconciler.run(.launch) // writes the row with its metadata
        XCTAssertEqual(Set(world.metadataOnMain), [false])
        world.metadataOnMain = []
        try db.run(TransactionMetadata.table.delete())
        reconciler = makeReconciler(store)
        await reconciler.run(.launch) // repairs the metadata
        XCTAssertEqual(world.repairs.count, 1)
        XCTAssertEqual(Set(world.metadataOnMain), [false])
    }

    func testAPurchaseThatLacksNothingIsLeftAlone() async throws {
        try await store.save(.fixture(txId: txId, paidAt: saved))
        try saveCard()
        var metadata = TransactionMetadata(txHash: txId, taxCategory: .expense)
        metadata.service = "cardsrelay"
        metadata.customIconId = Data([1])
        TransactionMetadataDAOImpl(connection: { [db] in db! }).create(dto: metadata)
        await reconciler.run(.launch)
        XCTAssertEqual(world.repairs, [])
    }

    /// AC-14: the card CardsRelay sends later is stored in the purchase row; the order keeps its own data.
    func testACardStoredLaterLeavesTheOrderAsItWas() async throws {
        try await store.save(.fixture(txId: txId, paidAt: saved))
        await reconciler.run(.launch)
        try await GiftCardsDAOImpl(connection: { [db] in db! }).updateCardDetails(
            txId: txId, number: "4111", pin: "12", barcodeValue: "", barcodeFormat: "")
        XCTAssertEqual(try db.pluck(GiftCard.table)?[GiftCard.number], "4111")
        await reconciler.run(.syncDone)
        let order = try await order()
        XCTAssertEqual(order, .fixture(txId: txId, paidAt: saved))
        XCTAssertEqual(try db.pluck(GiftCard.table)?[GiftCard.number], "4111")
    }

    // MARK: - Removing

    func testAnOrderNoPaymentWasHandedOverForIsRemovedOnceItIsADayOld() async throws {
        try await store.save(.fixture())
        world.now = saved.addingTimeInterval(day - 1)
        await reconciler.run(.syncDone)
        var order = try await order()
        XCTAssertNotNil(order, "younger than a day")

        world.now = saved.addingTimeInterval(day)
        await reconciler.run(.launch)
        order = try await self.order()
        XCTAssertNil(order)
        XCTAssertEqual(world.steps, [.removed(order: "order-1")])
    }

    // MARK: - Shielded orders

    private let hour: TimeInterval = 60 * 60

    func testAShieldedOrderNeverStartedIsRemovedOnceItIsADayOld() async throws {
        try await store.save(.shieldedFixture())
        world.now = saved.addingTimeInterval(23 * hour)
        await reconciler.run(.syncDone)
        var order = try await order("shielded-1")
        XCTAssertNotNil(order)

        world.now = saved.addingTimeInterval(25 * hour)
        await reconciler.run(.launch)
        order = try await self.order("shielded-1")
        XCTAssertNil(order)
        XCTAssertEqual(world.shieldedLines, ["shielded=removed order=shielded-1 paymentNetwork=shielded"])
        XCTAssertEqual(world.steps, [], "no line of a Core order")
    }

    func testAStartedShieldedOrderIsNeverRemovedOrLinked() async throws {
        var orders: [CardsRelaySavedOrder] = []
        for state in [CardsRelayPaymentState.possiblyPaid, .notSent, .paid] {
            for result in [nil, CardsRelaySendResult.sent, .notSent, .unclear] {
                orders.append(.shieldedFixture(
                    id: "\(state)-\(result?.rawValue ?? "none")",
                    .fixture(startedAtMs: 1, sendResult: result, state: state, source: .send),
                    paidAt: state == .paid ? saved : nil))
            }
        }
        for order in orders { try await store.save(order) }
        for age in [23 * hour, 25 * hour, 365 * day] {
            world.now = saved.addingTimeInterval(age)
            await reconciler.run(.syncDone)
        }
        for order in orders {
            let kept = try await self.order(order.id)
            XCTAssertEqual(kept, order)
        }
        XCTAssertEqual(world.shieldedLines, [])
        XCTAssertEqual(world.lookups, 0)
        XCTAssertEqual(world.records, [])
        XCTAssertEqual(world.newTransactionSubscriptions, 0, "none of them waits for a transaction")
    }

    func testAnotherWalletsOrNetworksShieldedOrdersAreLeftForTheirOwnPass() async throws {
        try await store.save(.shieldedFixture(id: "wallet", walletId: otherWallet))
        try await store.save(.shieldedFixture(id: "network", network: .mainnet))
        world.wallets = .success([wallet, otherWallet])
        world.now = saved.addingTimeInterval(25 * hour)
        await reconciler.run(.syncDone)
        for id in ["wallet", "network"] {
            let kept = try await order(id)
            XCTAssertNotNil(kept, id)
        }
        world.context = CardsRelayCallContext(walletId: otherWallet, network: .testnet)
        await reconciler.run(.walletOrNetworkChanged)
        let gone = try await order("wallet")
        XCTAssertNil(gone)
    }

    func testAShieldedOrderThatCannotBeRemovedIsLoggedAndTriedAgain() async throws {
        try await store.save(.shieldedFixture())
        world.now = saved.addingTimeInterval(25 * hour)
        try db.run("CREATE TRIGGER fail BEFORE DELETE ON cardsrelay_orders BEGIN SELECT RAISE(ABORT, 'disk'); END")
        await reconciler.run(.launch)
        XCTAssertEqual(world.shieldedLines,
                       ["shielded=storageFailed order=shielded-1 paymentNetwork=shielded action=remove"])
        try db.run("DROP TRIGGER fail")
        await reconciler.run(.syncDone)
        let gone = try await order("shielded-1")
        XCTAssertNil(gone)
    }

    /// The payment is running while its wallet is wiped; its result and CardsRelay's answer come later.
    func testAWipeDuringAShieldedPaymentLeavesNothingAndNothingComesBack() async throws {
        let purchase = GiftCardPurchaseKey.shieldedOrder("shielded-1")
        for (id, owner) in [("shielded-1", wallet), ("other", otherWallet)] {
            try await store.save(.shieldedFixture(
                id: id, .fixture(startedAtMs: 1, state: .possiblyPaid, source: .start), walletId: owner))
            try await store.record(.fixture(id: id, status: .fulfilled, cards: [.fixture()]),
                                   purchase: .shieldedOrder(id), walletId: owner, network: .testnet)
        }
        world.wallets = .success([wallet, otherWallet])
        reconciler.recordWipe(ofWallets: [wallet])
        world.wallets = .success([otherWallet])
        await reconciler.deleteOrders(ofWallets: [wallet])

        do {
            try await store.apply(.send(.sent, .none), order: "shielded-1")
            XCTFail("a late result was kept")
        } catch {}
        do {
            try await store.record(.fixture(id: "shielded-1", status: .fulfilled, cards: [.fixture()]),
                                   purchase: purchase, walletId: wallet, network: .testnet)
            XCTFail("a late answer was kept")
        } catch {}
        let order = try await order("shielded-1"), read = try await store.read(purchase: purchase)
        XCTAssertNil(order)
        XCTAssertNil(read)
        let others = try await store.read(purchase: .shieldedOrder("other"))
        XCTAssertEqual(others?.cards.count, 1)
        let wallets = try await store.walletsWithOrders()
        XCTAssertEqual(wallets, [otherWallet])
    }

    /// Its txid was written after the pass had read the order.
    func testAnOrderThatGotItsTxidMeanwhileIsNotRemoved() async throws {
        try await store.save(.fixture(txId: txId))
        let removed = try await store.removeUnpaid(order: "order-1")
        XCTAssertFalse(removed)
        let kept = try await order()
        XCTAssertNotNil(kept)
    }

    func testAnOldOrderWithAKnownTransactionIsLinkedAndNotRemoved() async throws {
        try await store.save(.fixture(txId: txId))
        world.known = [txId]
        world.now = saved.addingTimeInterval(2 * day)
        await reconciler.run(.syncDone)
        let linked = try await order()
        XCTAssertNotNil(linked?.paidAt)
    }

    /// The wallet was switched while the transaction was looked up.
    func testALookupThatCannotTellRemovesNothing() async throws {
        try await store.save(.fixture(txId: txId))
        world.cannotTell = true
        world.now = saved.addingTimeInterval(2 * day)
        await reconciler.run(.syncDone)
        let kept = try await order()
        XCTAssertNotNil(kept)
    }

    /// «Fully synced» does not prove that the wallet has stored its transactions: an order that holds a txid may be
    /// paid, so it waits for its transaction however old it is.
    func testAnOrderWithATxidIsNeverRemovedForItsAge() async throws {
        try await store.save(.fixture(txId: txId))
        world.now = saved.addingTimeInterval(100 * day)
        for trigger in [Reconciler.Trigger.launch, .syncDone, .syncDone] {
            await reconciler.run(trigger)
            let kept = try await order()
            XCTAssertEqual(kept, .fixture(txId: txId))
        }
        XCTAssertEqual(world.newTransactionSubscriptions, 1, "it still waits")

        world.known = [txId] // the row arrived after the sync was done
        await reconciler.run(.newTransactions)
        XCTAssertEqual(try purchaseRows(), 1)
    }

    func testAPaidOrderIsNeverRemoved() async throws {
        try await store.save(.fixture(txId: txId, paidAt: saved))
        world.now = saved.addingTimeInterval(100 * day)
        await reconciler.run(.syncDone)
        let kept = try await order()
        XCTAssertNotNil(kept)
    }

    // MARK: - Errors

    func testAStoreThatFailsIsLoggedAndTriedAgain() async throws {
        let broken = makeReconciler(CardsRelayOrderStore(connection: try Connection(.inMemory),
                                                         purchaseRowsDeleted: { _ in }))
        await broken.run(.launch)
        XCTAssertEqual(world.steps, [.storageFailed(order: nil, .read, .background)])
        XCTAssertEqual(CardsRelayPurchaseLog.line(for: world.steps[0]), "purchase=storageFailed action=read")

        try await store.save(.fixture(txId: txId))
        world.known = [txId]
        try db.run("""
        CREATE TRIGGER fail BEFORE UPDATE ON cardsrelay_orders BEGIN SELECT RAISE(ABORT, 'disk'); END
        """)
        await reconciler.run(.launch)
        XCTAssertEqual(world.steps.last, .storageFailed(order: "order-1", .markPaid, .background))
        XCTAssertEqual(try purchaseRows(), 0, "an order that is not marked paid is not shown as a purchase")
        try db.run("DROP TRIGGER fail")
        await reconciler.run(.launch)
        XCTAssertEqual(try purchaseRows(), 1)
    }

    // MARK: - Triggers

    private func settle(_ condition: () throws -> Bool,
                        file: StaticString = #filePath, line: UInt = #line) async throws {
        for _ in 0 ..< 200 where try !condition() { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(try condition(), file: file, line: line)
    }

    func testEveryTriggerStartsAPass() async throws {
        let triggers = PassthroughSubject<Reconciler.Trigger, Never>()
        try await store.save(.fixture(txId: txId))
        reconciler.start(on: triggers.eraseToAnyPublisher())
        try await settle { world.lookups == 1 } // the launch itself
        for (count, trigger) in [(2, Reconciler.Trigger.walletOrNetworkChanged), (3, .syncDone)] {
            triggers.send(trigger)
            try await settle { world.lookups == count }
        }
        world.known = [txId]
        world.newTransactions.send()
        try await settle { try purchaseRows() == 1 }
    }

    /// The app's own notifications become triggers; the sync's only once the active wallet has synced, and the test
    /// host has none.
    func testTheAppsNotificationsBecomeTriggers() async {
        var received: [Reconciler.Trigger] = []
        let triggers = DashSpendRepositoryFactory.cardsRelayOrderTriggers.sink { received.append($0) }
        defer { triggers.cancel() }
        let center = NotificationCenter.default
        center.post(name: .syncStateChangedNotification, object: nil)
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(received, [])
        center.post(name: SwiftDashSDKWalletState.activeWalletDidChangeNotification, object: nil)
        center.post(name: NSNotification.Name.DWCurrentNetworkDidChange, object: nil)
        XCTAssertEqual(received, [.walletOrNetworkChanged, .walletOrNetworkChanged])
        XCTAssertNil(SwiftDashSDKWalletSource.hasTransaction(txid: txId, walletId: wallet), "no wallet can tell")
    }

    func testNewTransactionsAreFollowedOnlyWhileAnOrderWaitsForItsOwn() async throws {
        await reconciler.run(.launch)
        XCTAssertEqual(world.newTransactionSubscriptions, 0, "no order")
        try await store.save(.fixture(id: "no-payment"))
        await reconciler.run(.launch)
        XCTAssertEqual(world.newTransactionSubscriptions, 0, "no payment was about to be sent")
        try await store.save(.fixture(txId: txId))
        await reconciler.run(.launch)
        XCTAssertEqual(world.newTransactionSubscriptions, 1)
        await reconciler.run(.launch)
        XCTAssertEqual(world.newTransactionSubscriptions, 1)
        world.known = [txId]
        await reconciler.run(.launch)
        XCTAssertEqual(world.newTransactionSubscriptions, 0)
    }

    func testPassesDoNotOverlapAndOneMoreFollows() async throws {
        try await store.save(.fixture(txId: txId))
        var running = 0
        var most = 0
        world.whileLookingUp = {
            running += 1
            most = max(most, running)
            try? await Task.sleep(nanoseconds: 20_000_000)
            running -= 1
        }
        let reconciler: Reconciler = self.reconciler
        async let first: Void = reconciler.run(.launch)
        try await settle { running == 1 }
        async let second: Void = reconciler.run(.syncDone)
        async let third: Void = reconciler.run(.newTransactions)
        _ = await (first, second, third)
        XCTAssertEqual(most, 1)
        XCTAssertEqual(world.lookups, 2)
    }

    func testWithNoActiveWalletThereIsNoPassAndTheWalletChangeStartsOne() async throws {
        try await store.save(.fixture(txId: txId))
        world.context = CardsRelayCallContext(walletId: nil, network: .testnet)
        await reconciler.run(.launch)
        XCTAssertEqual(world.lookups, 0)
        world.context = CardsRelayCallContext(walletId: wallet, network: .testnet)
        await reconciler.run(.walletOrNetworkChanged)
        XCTAssertEqual(world.lookups, 1)
    }

    func testALaunchWithNoSavedOrderReadsNothingElse() async {
        await reconciler.run(.launch)
        XCTAssertEqual(world.lookups, 0)
        XCTAssertEqual(world.walletReads, 0)
        XCTAssertEqual(world.steps, [])
    }

    // MARK: - Orders of a deleted wallet

    func testTheOrdersOfADeletedWalletGoAndTheOthersStay() async throws {
        try await store.save(.fixture(id: "gone", walletId: otherWallet, txId: txId, paidAt: saved))
        try await store.save(.fixture(id: "stays"))
        await reconciler.deleteOrders(ofWallets: [otherWallet])
        let left = try await store.walletsWithOrders()
        XCTAssertEqual(left, [wallet])
        XCTAssertEqual(world.steps, [])
    }

    /// The app was wiped while the orders of another wallet, restored from a backup without its phrase, were there. The
    /// wiper names that wallet too, because the SDK's own store came back with it.
    func testAFullWipeKeepsTheOrdersAndCardsOfAWalletNobodyWiped() async throws {
        try await store.save(.fixture(id: "missing", txId: txId, paidAt: saved))
        await reconciler.run(.launch) // writes its purchase row
        try await store.save(.fixture(id: "wiped", walletId: otherWallet))
        world.wallets = .success([otherWallet])
        reconciler.recordWipe(ofWallets: [wallet, otherWallet])
        XCTAssertEqual(wipes.walletIds, [otherWallet])
        world.wallets = .success([])
        await reconciler.finishWipes()
        let left = try await store.walletsWithOrders()
        XCTAssertEqual(left, [wallet])
        XCTAssertEqual(try purchaseRows(), 1)
    }

    /// The first attempt deleted one phrase of two: the second one keeps the first wallet in the record.
    func testARepeatedWipeKeepsTheWalletsTheFirstAttemptDeleted() async throws {
        try await store.save(.fixture(id: "one"))
        try await store.save(.fixture(id: "two", walletId: otherWallet))
        world.wallets = .success([wallet, otherWallet])
        reconciler.recordWipe(ofWallets: [wallet, otherWallet])
        world.wallets = .success([otherWallet])
        reconciler.recordWipe(ofWallets: [wallet, otherWallet])
        XCTAssertEqual(CardsRelayWipeRecord(folder: wipesFolder).walletIds, [wallet, otherWallet])
        world.wallets = .success([])
        await reconciler.finishWipes()
        let left = try await store.walletsWithOrders()
        XCTAssertEqual(left, [])
    }

    func testNothingIsRecordedWhenTheListOfWalletsCannotBeRead() {
        world.wallets = .failure(Unreadable())
        reconciler.recordWipe(ofWallets: [wallet])
        XCTAssertEqual(wipes.walletIds, [])
        XCTAssertEqual(world.steps.last, .storageFailed(order: nil, .readWallets, .background))
    }

    /// The storage was full at the first attempt.
    func testARecordThatCouldNotBeWrittenIsWrittenWhenTheWipeIsRepeated() throws {
        try Data().write(to: wipesFolder) // a file where the folder must be
        reconciler.recordWipe(ofWallets: [wallet])
        XCTAssertEqual(wipes.walletIds, [wallet], "this run still finishes the wipe")
        try FileManager.default.removeItem(at: wipesFolder)
        reconciler.recordWipe(ofWallets: [wallet])
        XCTAssertEqual(CardsRelayWipeRecord(folder: wipesFolder).walletIds, [wallet])
    }

    /// The folder could not be listed for a while: nothing that it names is lost.
    func testARecordThatCannotBeReadNowIsReadLater() throws {
        CardsRelayWipeRecord(folder: wipesFolder).add([wallet])
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: wipesFolder.path)
        let record = CardsRelayWipeRecord(folder: wipesFolder)
        record.add([otherWallet])
        XCTAssertEqual(record.walletIds, [otherWallet], "this run still finishes the wipe")
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: wipesFolder.path)
        XCTAssertEqual(record.walletIds, [wallet, otherWallet])
        record.remove([otherWallet])
        XCTAssertEqual(record.walletIds, [wallet])
        XCTAssertEqual(CardsRelayWipeRecord(folder: wipesFolder).walletIds, [wallet])
    }

    /// The wallet is wiped while a pass is looking up its payment: the pass goes on with what it read before.
    func testAPassLeavesNothingOfAWalletWipedMeanwhile() async throws {
        try await store.save(.fixture(createdAt: saved, txId: txId))
        world.known = [txId]
        world.whileLookingUp = { [reconciler, wallet] in await reconciler!.deleteOrders(ofWallets: [wallet]) }
        await reconciler.run(.syncDone)
        XCTAssertEqual(try purchaseRows(), 0)
        XCTAssertEqual(try db.scalar(TransactionMetadata.table.count), 0)
    }

    /// The same, for an order already marked paid: the wipe comes while its missing row is written.
    func testAPassLeavesNothingOfAPaidOrderWipedMeanwhile() async throws {
        try await store.save(.fixture(createdAt: saved, txId: txId, paidAt: saved))
        world.whileRecording = { [reconciler, wallet] in await reconciler!.deleteOrders(ofWallets: [wallet]) }
        await reconciler.run(.syncDone)
        XCTAssertEqual(world.records.count, 1)
        XCTAssertEqual(try purchaseRows(), 0)
        XCTAssertEqual(try db.scalar(TransactionMetadata.table.count), 0)
    }

    /// A wipe that failed leaves its wallet in the record until the next launch: its payments are linked all the same.
    func testAPaymentIsLinkedAfterAWipeThatFailed() async throws {
        try await store.save(.fixture(createdAt: saved, txId: txId))
        world.known = [txId]
        reconciler.recordWipe(ofWallets: [wallet])
        await reconciler.run(.syncDone)
        XCTAssertEqual(try purchaseRows(), 1)
    }

    /// A backup that held the record would delete the orders on the next phone, where the wallet is only missing.
    func testTheRecordOfAWipeIsKeptOverARestartAndNeverBackedUp() throws {
        world.wallets = .success([wallet, otherWallet])
        reconciler.recordWipe(ofWallets: [wallet, otherWallet])
        XCTAssertEqual(CardsRelayWipeRecord(folder: wipesFolder).walletIds, [wallet, otherWallet])
        let values = try wipesFolder.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertTrue(try XCTUnwrap(values.isExcludedFromBackup))
    }

    func testAFullWipeDeletesEveryRecordedOrderAndNoRowOfAnotherProvider() async throws {
        try await store.save(.fixture(id: "one", txId: txId, paidAt: saved))
        try await store.save(.fixture(id: "two", walletId: otherWallet))
        await reconciler.run(.launch) // writes the purchase row of «one»
        try db.run(GiftCard.table.insert(GiftCard.txId <- Data([9]), GiftCard.merchantName <- "CTX",
                                         GiftCard.price <- "25"))
        world.wallets = .success([wallet, otherWallet])
        reconciler.recordWipe(ofWallets: [wallet, otherWallet])
        world.wallets = .success([])
        await reconciler.finishWipes()
        let left = try await store.walletsWithOrders()
        XCTAssertEqual(left, [])
        XCTAssertEqual(try purchaseRows(), 1, "the CTX purchase stays, as before")
    }

    func testAFailedDeletionIsLoggedAndRepeatedAlsoAfterARestart() async throws {
        for trigger in [Reconciler.Trigger.launch, .walletOrNetworkChanged] {
            try await store.save(.fixture(walletId: otherWallet))
            try db.run("""
            CREATE TRIGGER fail BEFORE DELETE ON cardsrelay_orders BEGIN SELECT RAISE(ABORT, 'disk'); END
            """)
            await reconciler.deleteOrders(ofWallets: [otherWallet])
            XCTAssertEqual(world.steps.last, .storageFailed(order: nil, .deleteWallet, .background))
            try db.run("DROP TRIGGER fail")
            reconciler = makeReconciler(store)
            await reconciler.run(trigger)
            let left = try await store.walletsWithOrders()
            XCTAssertEqual(left, [])
            XCTAssertEqual(wipes.walletIds, [])
        }
    }

    func testAFailedDeletionOfAShieldedOrderIsRepeatedAfterTheAppWasClosed() async throws {
        let file = URL.temporaryDirectory.appending(path: "cardsrelay-wiped-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: file) }
        func open() throws {
            db = try CardsRelayTestDatabase.migrated(.uri(file.path))
            store = CardsRelayOrderStore(connection: db, purchaseRowsDeleted: { _ in })
            reconciler = makeReconciler(store)
        }
        try open()
        try await store.save(.shieldedFixture(.fixture(startedAtMs: 1, state: .possiblyPaid, source: .start),
                                              walletId: otherWallet))
        try await store.record(.fixture(id: "shielded-1", status: .fulfilled, cards: [.fixture()]),
                               purchase: .shieldedOrder("shielded-1"), walletId: otherWallet, network: .testnet)
        world.wallets = .success([wallet, otherWallet])
        reconciler.recordWipe(ofWallets: [otherWallet])
        world.wallets = .success([wallet])
        // Of this connection only, so it is gone when the app is opened again.
        try db.run("""
        CREATE TEMP TRIGGER fail BEFORE DELETE ON cardsrelay_orders BEGIN SELECT RAISE(ABORT, 'disk'); END
        """)
        await reconciler.deleteOrders(ofWallets: [otherWallet])
        var left = try await store.walletsWithOrders()
        XCTAssertEqual(left, [otherWallet])

        try open()
        await reconciler.run(.launch)
        left = try await store.walletsWithOrders()
        XCTAssertEqual(left, [])
        XCTAssertEqual(wipes.walletIds, [])
    }

    /// The app was closed after the wallet was deleted and before its orders were.
    func testAWipeThatWasCutOffIsFinishedAtTheNextLaunch() async throws {
        try await store.save(.fixture(walletId: otherWallet, txId: txId, paidAt: saved))
        world.wallets = .success([wallet, otherWallet])
        reconciler.recordWipe(ofWallets: [otherWallet])
        await reconciler.run(.walletOrNetworkChanged)
        var left = try await store.walletsWithOrders()
        XCTAssertEqual(left, [otherWallet], "the wallet is still being wiped")
        XCTAssertEqual(wipes.walletIds, [otherWallet])

        world.wallets = .success([wallet])
        reconciler = makeReconciler(store)
        await reconciler.run(.launch)
        left = try await store.walletsWithOrders()
        XCTAssertEqual(left, [])
    }

    /// The wipe failed, or the wallet was restored since: its record must not delete orders later.
    func testARecordedWalletThatIsThereAtLaunchIsForgotten() async throws {
        try await store.save(.fixture(txId: txId, paidAt: saved))
        reconciler.recordWipe(ofWallets: [wallet])
        await reconciler.run(.launch)
        XCTAssertEqual(wipes.walletIds, [])
        world.wallets = .success([])
        await reconciler.run(.walletOrNetworkChanged)
        let kept = try await order()
        XCTAssertNotNil(kept)
    }

    func testAnUnreadableListOfWalletsDeletesNothingIsLoggedAndIsReadAgain() async throws {
        try await store.save(.fixture(walletId: otherWallet))
        world.wallets = .success([wallet, otherWallet])
        reconciler.recordWipe(ofWallets: [otherWallet])
        world.wallets = .failure(Unreadable())
        await reconciler.run(.launch)
        var left = try await store.walletsWithOrders()
        XCTAssertEqual(left, [otherWallet])
        XCTAssertEqual(world.steps.last, .storageFailed(order: nil, .readWallets, .background))
        world.wallets = .success([wallet])
        await reconciler.run(.syncDone)
        left = try await store.walletsWithOrders()
        XCTAssertEqual(left, [])
    }

    /// A phone restored from a backup: the database is there, the recovery phrases are not, and nobody wiped anything.
    func testAWalletMissingWithNoRecordedWipeKeepsItsOrdersAndTheirCards() async throws {
        try await store.save(.fixture(txId: txId, paidAt: saved))
        await reconciler.run(.launch)
        world.context = CardsRelayCallContext(walletId: nil, network: .testnet)
        world.wallets = .success([])
        reconciler = makeReconciler(store)
        for trigger in [Reconciler.Trigger.launch, .walletOrNetworkChanged] { await reconciler.run(trigger) }
        let kept = try await order()
        XCTAssertNotNil(kept)
        XCTAssertEqual(try purchaseRows(), 1)
    }

    func testAWalletOnTheDeviceKeepsItsOrders() async throws {
        try await store.save(.fixture(walletId: otherWallet, txId: txId, paidAt: saved))
        world.wallets = .success([wallet, otherWallet])
        await reconciler.run(.launch)
        let left = try await store.walletsWithOrders()
        XCTAssertEqual(left, [otherWallet])
    }
}
