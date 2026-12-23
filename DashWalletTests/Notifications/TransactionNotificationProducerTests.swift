//
//  Created by Roman Chornyi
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

import SQLite
import XCTest
import UserNotifications
@testable import SwiftDashSDK
@testable import dashpay

/// Drives the producer through its injected row source with synthetic
/// `ObservedTransaction` rows — no SwiftData involved — against the real
/// dispatcher and fake notification center. Relaunch coverage reopens a
/// temporary SQLite file. Other tests use an in-memory store.
final class TransactionNotificationProducerTests: XCTestCase {
    /// Fixed wall clock handed to the producer; rows are stamped relative
    /// to it.
    private static let referenceNow = Date(timeIntervalSince1970: 1_756_000_000)

    private var client: FakeUserNotificationCenterClient!
    private var store: InMemoryNotifiedEventStore!
    private var preferences: FakeNotificationPreferenceStore!
    private var dispatcher: NotificationDispatcher!
    private var appState: FakeAppStateProvider!
    private var rows: [ObservedTransaction] = []
    /// Every `firstSeen` floor the producer asked the row source for.
    private var rowFloors: [UInt64] = []
    /// Row offsets each fetch asked for — how a paged catch-up sweep is
    /// told apart from a single-fetch signal-driven scan.
    private var rowOffsets: [Int] = []
    /// What `DWGlobalOptions.notificationCatchUpDate` reads in production.
    private var catchUpBoundary: Date?
    private var watchBodies: [String] = []
    private var producer: TransactionNotificationProducer!

    override func setUp() {
        super.setUp()
        client = FakeUserNotificationCenterClient()
        store = InMemoryNotifiedEventStore()
        preferences = FakeNotificationPreferenceStore()
        appState = FakeAppStateProvider()
        rows = []
        rowFloors = []
        rowOffsets = []
        catchUpBoundary = nil
        watchBodies = []
        let permissions = NotificationPermissionCoordinator(client: client, preferences: preferences)
        dispatcher = NotificationDispatcher(client: client, store: store, permissions: permissions)
        producer = TransactionNotificationProducer(
            dispatcher: dispatcher,
            store: store,
            rowSource: { [weak self] floor, offset in
                self?.rowFloors.append(floor)
                self?.rowOffsets.append(offset)
                // Mirrors the production sources: newest-first, one fetch's
                // worth at a time, from the offset the caller paged to.
                let all = self?.rows ?? []
                return Array(all.dropFirst(offset).prefix(TransactionNotificationProducer.scanFetchLimit))
            },
            isCurrentWallet: { _, _ in true },
            appState: appState,
            watchBridge: recordWatchSubmission,
            catchUpBoundary: { [weak self] in self?.catchUpBoundary },
            now: { Self.referenceNow })
    }

    private var recordWatchSubmission: (String) -> Bool {
        { [weak self] body in
            self?.watchBodies.append(body)
            return true
        }
    }

    private static func epoch(_ secondsAgo: TimeInterval) -> UInt64 {
        UInt64(referenceNow.addingTimeInterval(-secondsAgo).timeIntervalSince1970)
    }

    /// A synthetic decoded row. `directionRaw` uses the FFI encoding the
    /// wrapper classifies from: 0=incoming, 1=outgoing, 2=internal.
    ///
    /// `age` is the row's device-clock `firstSeen`; `minedAge`, when given,
    /// makes the row mined (`blockHeight` 1) with that block timestamp —
    /// the two diverge exactly the way a restore burst makes them diverge.
    private func makeRow(txidByte: UInt8 = 0xab,
                         directionRaw: UInt32 = 0,
                         netAmount: Int64 = 150_000,
                         age: TimeInterval = 60,
                         hasTimestamp: Bool = true,
                         minedAge: TimeInterval? = nil,
                         blockHeight: UInt32? = nil) -> ObservedTransaction {
        let txid = Data(repeating: txidByte, count: 32)
        let timestamp = Self.referenceNow.addingTimeInterval(-age)
        let wrapped = Transaction(
            syntheticTxid: txid,
            directionRaw: directionRaw,
            netAmount: netAmount,
            fee: nil,
            contextRaw: 1,
            date: timestamp)
        return ObservedTransaction(
            txid: txid,
            txidHexDisplay: String(repeating: String(format: "%02x", txidByte), count: 32),
            outputs: [],
            timestamp: hasTimestamp ? timestamp : nil,
            blockHeight: blockHeight ?? (minedAge == nil ? 0 : 1),
            minedAt: minedAge.map { Self.referenceNow.addingTimeInterval(-$0) },
            ownOutputAddresses: [],
            context: 1,
            wrapped: wrapped)
    }

    private func expectedId(txidByte: UInt8) -> String {
        "tx." + String(repeating: String(format: "%02x", txidByte), count: 32)
    }

    // MARK: Posting and classification

    private func candidate(_ byte: UInt8, direction: UInt32?, context: UInt32 = 0,
                           wallet: Data = Data(repeating: 1, count: 32)) -> ObservedTransaction {
        let txid = Data(repeating: byte, count: 32)
        let row = PersistentTransaction(txid: txid, transactionData: Data())
        let output = PersistentTxo(transaction: row, vout: 0, amount: 100, address: "receive")
        output.walletId = wallet
        row.outputs = [output]
        if let direction {
            row.walletAccounting = [PersistentTransactionAccounting(
                walletId: wallet, txid: txid, netAmount: direction == 0 ? 100 : -100,
                direction: direction, fee: nil, transaction: row)]
        }
        return ObservedTransaction(txid: txid, txidHexDisplay: row.txidHex,
                                   outputs: [.init(address: "receive", amount: 100)],
                                   timestamp: Self.referenceNow, blockHeight: 0, minedAt: nil,
                                   ownOutputAddresses: ["receive"], context: context,
                                   wrapped: Transaction(persistentTransaction: row, walletId: wallet))
    }

    func testAttendedReceiptWaitsForFirstObservedPaymentAtTheAddress() {
        let pending = candidate(1, direction: nil)
        let later = candidate(2, direction: 0)
        var session = ReceivedAtAddressTransactionFilter.Session(filter: .init(address: "receive"))
        XCTAssertTrue(session.matches(newestFirst: [pending]).isEmpty)
        XCTAssertTrue(session.matches(newestFirst: [later, pending]).isEmpty)
        var outgoing = session
        let first = candidate(1, direction: 0)
        XCTAssertEqual(session.matches(newestFirst: [later, first]).first?.txid, first.txid)
        XCTAssertEqual(outgoing.matches(newestFirst: [later, candidate(1, direction: 1)]).first?.txid, later.txid)
    }

    func testAttendedReceiptConfirmationsBypassLaterPendingPayments() {
        var session = ReceivedAtAddressTransactionFilter.Session(filter: .init(address: "receive"))
        let first = candidate(1, direction: 0)
        let pending = candidate(2, direction: nil)
        let later = candidate(3, direction: 0)
        XCTAssertEqual(session.matches(newestFirst: [first]).map(\.txid), [first.txid])
        _ = session.matches(newestFirst: [pending, first])
        for context in [UInt32(1), 2, 3] {
            let confirmed = candidate(1, direction: 0, context: context)
            let updates = session.matches(newestFirst: [later, pending, confirmed])
            XCTAssertEqual(updates.map(\.txid), [first.txid])
            XCTAssertEqual(updates.first?.context, context)
        }
        let released = session.matches(newestFirst: [later, candidate(2, direction: 1)])
        XCTAssertEqual(released.map(\.txid), [later.txid])
    }

    func testAttendedReceiptKeepsItsPlaceOutsideTheNewestPage() {
        let wallet = Data(repeating: 1, count: 32)
        let other = Data(repeating: 2, count: 32)
        let pending = candidate(1, direction: nil)
        let later = candidate(2, direction: 0)
        var session = ReceivedAtAddressTransactionFilter.Session(filter: .init(address: "receive"))
        XCTAssertTrue(session.matches(newestFirst: [pending]).isEmpty)

        // The pending row drops out of the scan. Neither a read failure
        // nor a successful read of a different wallet proves its absence.
        let page = [later] + Array(repeating: makeRow(), count: 199)
        XCTAssertTrue(session.matches(newestFirst: page) { _ in nil }.isEmpty)
        XCTAssertTrue(session.matches(newestFirst: page) { _ in .init(walletId: other) }.isEmpty)
        XCTAssertTrue(session.matches(newestFirst: page) { _ in
            .init(walletId: wallet, undecodable: [pending.txid])
        }.isEmpty)
        XCTAssertTrue(session.matches(newestFirst: page) { ids in
            XCTAssertEqual(ids, [wallet: Set([pending.txid])])
            return .init(walletId: wallet, rows: [pending.txid: pending])
        }.isEmpty)

        var absent = session
        var outgoing = session
        let first = candidate(1, direction: 0)
        let matched = session.matches(newestFirst: page) { _ in
            .init(walletId: wallet, rows: [first.txid: first])
        }
        XCTAssertEqual(matched.map(\.txid), [first.txid, later.txid])
        let cleared = absent.matches(newestFirst: page) { _ in .init(walletId: wallet) }
        XCTAssertEqual(cleared.first?.txid, later.txid)
        let sent = candidate(1, direction: 1)
        let released = outgoing.matches(newestFirst: page) { _ in
            .init(walletId: wallet, rows: [sent.txid: sent])
        }
        XCTAssertEqual(released.first?.txid, later.txid)
    }

    func testAttendedReceiptIgnoresAnotherNetworkWithTheSameWallet() {
        let wallet = Data(repeating: 1, count: 32)
        var first = candidate(1, direction: nil)
        first.network = .mainnet
        var later = candidate(2, direction: 0)
        later.network = .mainnet
        var session = ReceivedAtAddressTransactionFilter.Session(filter: .init(address: "receive"))
        XCTAssertTrue(session.matches(newestFirst: [first]).isEmpty)
        let foreign = session.matches(newestFirst: [later]) { _ in
            .init(walletId: wallet, network: .testnet)
        }
        XCTAssertTrue(foreign.isEmpty)
        let same = session.matches(newestFirst: [later]) { _ in
            .init(walletId: wallet, network: .mainnet)
        }
        XCTAssertEqual(same.map(\.txid), [later.txid])
    }

    func testForegroundPendingReceiptStaysSilentAfterBackfillAndRelaunch() async {
        appState.isApplicationActive = true
        rows = [candidate(3, direction: nil)]
        await producer.scanAndNotify()
        XCTAssertNil(store.events[expectedId(txidByte: 3)])
        XCTAssertTrue(client.addedRequests.isEmpty)
        XCTAssertTrue(watchBodies.isEmpty)

        appState.isApplicationActive = false
        rows = [candidate(3, direction: 0)]
        let restarted = TransactionNotificationProducer(
            dispatcher: dispatcher, store: store, rowSource: { [weak self] _, _ in self?.rows ?? [] },
            isCurrentWallet: { _, _ in true },
            platformActivitySource: { _, _ in [] }, appState: appState,
            watchBridge: recordWatchSubmission,
            fiatFormatter: { _ in "" }, now: { Self.referenceNow })
        store.markerReadError = NSError(domain: "test.marker", code: 1)
        let failed = await restarted.scanAndNotify()
        XCTAssertFalse(failed)
        XCTAssertTrue(client.addedRequests.isEmpty)
        XCTAssertNil(store.events[expectedId(txidByte: 3)])
        store.markerReadError = nil
        let recovered = await restarted.scanAndNotify()
        XCTAssertTrue(recovered)
        XCTAssertTrue(client.addedRequests.isEmpty)
        XCTAssertEqual(store.events[expectedId(txidByte: 3)]?.seen, true)
        XCTAssertEqual(watchBodies.count, 1)
    }

    func testBackfillOutsideCurrentWindowDoesNotMirrorWatchedReceipt() async {
        let wallet = Data(repeating: 1, count: 32)
        let receipt = candidate(17, direction: 0, wallet: wallet)
        var recent = [candidate(17, direction: nil, wallet: wallet)]
        var clock = Self.referenceNow
        let subject = TransactionNotificationProducer(
            dispatcher: dispatcher, store: store, rowSource: { _, _ in recent },
            deferredRows: { _ in .init(walletId: wallet, rows: [receipt.txid: receipt]) },
            isCurrentWallet: { _, _ in true },
            platformActivitySource: { _, _ in [] }, appState: appState,
            watchBridge: recordWatchSubmission,
            fiatFormatter: { _ in "" }, catchUpBoundary: { nil }, now: { clock })

        appState.isApplicationActive = true
        let waiting = await subject.scanAndNotify()
        XCTAssertFalse(waiting)
        recent = []
        appState.isApplicationActive = false
        clock = clock.addingTimeInterval(TransactionNotificationProducer.freshnessWindow + 1)
        let covered = await subject.scanAndNotify()
        XCTAssertTrue(covered)
        XCTAssertEqual(store.events[expectedId(txidByte: 17)]?.seen, true)
        XCTAssertTrue(client.addedRequests.isEmpty)
        XCTAssertTrue(watchBodies.isEmpty)
    }

    func testFailedMarkerWriteStopsBeforeConsumingSharedReceipt() async {
        let wallet = Data(repeating: 2, count: 32)
        let receipt = candidate(12, direction: 0, wallet: wallet)
        let marker = "foreground-core.\(wallet.base64EncodedString()).\(receipt.txidHexDisplay)"
        let id = expectedId(txidByte: 12)
        rows = [receipt]
        appState.isApplicationActive = true
        store.failingConsumptionID = marker
        let failed = await producer.scanAndNotify()
        XCTAssertFalse(failed)
        XCTAssertNil(store.events[marker])
        XCTAssertNil(store.events[id])

        store.failingConsumptionID = id
        let partial = await producer.scanAndNotify()
        XCTAssertFalse(partial)
        XCTAssertEqual(store.events[marker]?.seen, true)
        XCTAssertNil(store.events[id])

        store.failingConsumptionID = nil
        appState.isApplicationActive = false
        let recovered = await producer.scanAndNotify()
        XCTAssertTrue(recovered)
        XCTAssertEqual(store.events[id]?.seen, true)
        XCTAssertTrue(client.addedRequests.isEmpty)
    }

    func testNarrowScanDoesNotDiscardRetryAddedDuringPlatformScan() async {
        let wallet = Data(repeating: 1, count: 32)
        let receipt = candidate(13, direction: 0, wallet: wallet)
        let now = Self.referenceNow.addingTimeInterval(TransactionNotificationProducer.freshnessWindow + 0.5)
        let record = PlatformAddressActivityRecord(
            id: 42, walletId: wallet, networkRaw: 0, address: "tdash1platformtest",
            amountDuffs: 70_000, balanceAfterDuffs: 70_000, observedAt: now)
        var overlap = true
        producer = TransactionNotificationProducer(
            dispatcher: dispatcher, store: store,
            rowSource: { [weak self] _, _ in self?.rows ?? [] },
            deferredRows: { _ in .init(walletId: wallet, rows: [receipt.txid: receipt]) },
            isCurrentWallet: { _, _ in true },
            platformActivitySource: { _, _ in overlap ? [record] : [] },
            isCurrentPlatformActivity: { _ in true },
            appState: appState, watchBridge: { _ in true },
            fiatFormatter: { [weak self] _ in
                guard let self, overlap else { return "" }
                overlap = false
                // The outer scan already took its snapshot. A wider sweep
                // now remembers the row before accounting becomes available.
                self.rows = [self.candidate(13, direction: nil, wallet: wallet)]
                await self.producer.scanAndNotify(since: Self.referenceNow)
                self.rows = [receipt]
                return ""
            }, now: { now })
        let covered = await producer.scanAndNotify()
        XCTAssertFalse(covered)
        let id = expectedId(txidByte: 13)
        XCTAssertNil(store.events[id])
        rows = []
        let recovered = await producer.scanAndNotify()
        XCTAssertTrue(recovered)
        XCTAssertEqual(client.addedRequests.filter { $0.identifier == id }.count, 1)
    }

    func testOtherWalletRollbackPreservesForegroundReceiptOnBothScanPaths() async {
        let wallet = Data(repeating: 2, count: 32)
        let boundary = Self.referenceNow.addingTimeInterval(-3600)
        for byte in [UInt8(10), UInt8(11)] {
            let row = candidate(byte, direction: 0, wallet: wallet)
            let id = expectedId(txidByte: byte)
            let marker = "foreground-core.\(wallet.base64EncodedString()).\(row.txidHexDisplay)"
            // The first wallet claimed the shared txid before the switch.
            store.seed(id: id, topic: .transactions)
            appState.isApplicationActive = true
            let subject = TransactionNotificationProducer(
                dispatcher: dispatcher, store: store,
                rowSource: { floor, _ in
                    // Isolate normal processing from the wider consumeShownRows pass.
                    let wide = floor == Self.epoch(3600)
                    return wide == (byte == 11) ? [row] : []
                },
                isCurrentWallet: { id, _ in id == wallet },
                platformActivitySource: { _, _ in [] }, appState: appState,
                watchBridge: { _ in true }, fiatFormatter: { _ in "" },
                catchUpBoundary: { boundary }, now: { Self.referenceNow })
            await subject.scanAndNotify()
            XCTAssertEqual(store.events[marker]?.seen, true)
            XCTAssertEqual(store.events[id]?.seen, false)

            // Wallet A cancels after B finished observing the receipt.
            await store.unmark(id: id)
            appState.isApplicationActive = false
            await subject.scanAndNotify(since: byte == 11 ? boundary : nil)
            XCTAssertTrue(client.addedRequests.isEmpty)
            XCTAssertEqual(store.events[id]?.seen, true)
        }
    }

    func testForegroundMarkerArrivingDuringPermissionCheckSuppressesThePhone() async {
        let wallet = Data(repeating: 1, count: 32)
        let row = candidate(5, direction: 0, wallet: wallet)
        rows = [row]
        // The producer has already seen an absent marker when the dispatcher
        // asks for permission. Complete a foreground write before its claim.
        let marker = "foreground-core.\(wallet.base64EncodedString()).\(row.txidHexDisplay)"
        client.onAuthorizationStatus = { [weak self] in
            self?.store.seed(id: marker, topic: .transactions, seen: true)
        }
        let covered = await producer.scanAndNotify()
        XCTAssertTrue(covered)
        XCTAssertTrue(client.addedRequests.isEmpty)
        XCTAssertEqual(store.events[expectedId(txidByte: 5)]?.seen, true)
        XCTAssertEqual(watchBodies.count, 1)
    }

    func testForegroundMarkerDuringBadgeReadSettlesClaimWithoutPosting() async {
        let wallet = Data(repeating: 1, count: 32)
        let row = candidate(14, direction: 0, wallet: wallet)
        rows = [row]
        let marker = "foreground-core.\(wallet.base64EncodedString()).\(row.txidHexDisplay)"
        let id = expectedId(txidByte: 14)
        store.onUnseenCount = { [weak self] in
            self?.store.seed(id: marker, topic: .transactions, seen: true)
        }

        let covered = await producer.scanAndNotify()
        XCTAssertTrue(covered)
        XCTAssertTrue(client.addedRequests.isEmpty)
        XCTAssertEqual(store.events[id]?.seen, true)
        XCTAssertEqual(store.events[marker]?.seen, true)
    }

    func testReturnToForegroundDuringBadgeReadConsumesReceipt() async {
        rows = [candidate(15, direction: 0)]
        store.onUnseenCount = { [weak self] in self?.appState.isApplicationActive = true }
        let covered = await producer.scanAndNotify()
        XCTAssertTrue(covered)
        XCTAssertTrue(client.addedRequests.isEmpty)
        XCTAssertEqual(store.events[expectedId(txidByte: 15)]?.seen, true)
    }

    func testFailedMarkerReadAfterClaimRollsBackForRetry() async {
        rows = [candidate(16, direction: 0)]
        let id = expectedId(txidByte: 16)
        store.onUnseenCount = { [weak self] in
            self?.store.markerReadError = NSError(domain: "test.lateMarker", code: 1)
        }
        let covered = await producer.scanAndNotify()
        XCTAssertFalse(covered)
        XCTAssertTrue(client.addedRequests.isEmpty)
        XCTAssertNil(store.events[id])

        store.onUnseenCount = nil
        store.markerReadError = nil
        let recovered = await producer.scanAndNotify()
        XCTAssertTrue(recovered)
        XCTAssertEqual(client.addedRequests.map(\.identifier), [id])
    }

    func testFailedMarkerRecheckKeepsThePaymentRetryable() async {
        rows = [candidate(6, direction: 0)]
        client.onAuthorizationStatus = { [weak self] in
            self?.store.markerReadError = NSError(domain: "test.claim", code: 1)
        }
        let failed = await producer.scanAndNotify()
        XCTAssertFalse(failed)
        XCTAssertTrue(client.addedRequests.isEmpty)
        XCTAssertNil(store.events[expectedId(txidByte: 6)])

        client.onAuthorizationStatus = nil
        store.markerReadError = nil
        let covered = await producer.scanAndNotify()
        XCTAssertTrue(covered)
        XCTAssertEqual(client.addedRequests.map(\.identifier), [expectedId(txidByte: 6)])
    }

    func testForegroundPendingSenderDoesNotSuppressAnotherWalletReceipt() async {
        appState.isApplicationActive = true
        rows = [candidate(4, direction: nil)]
        await producer.scanAndNotify()
        appState.isApplicationActive = false
        rows = [candidate(4, direction: 1)]
        await producer.scanAndNotify()
        XCTAssertNil(store.events[expectedId(txidByte: 4)])
        rows = [candidate(4, direction: 0, wallet: Data(repeating: 2, count: 32))]
        await producer.scanAndNotify()
        XCTAssertEqual(client.addedRequests.map(\.identifier), [expectedId(txidByte: 4)])
    }

    func testConfirmedAbsenceEndsDeferredLookupForThisWallet() async {
        let wallet = Data(repeating: 3, count: 32)
        let id = Data(repeating: 4, count: 32)
        let row = PersistentTransaction(txid: id, transactionData: Data())
        let pending = ObservedTransaction(txid: id, txidHexDisplay: row.txidHex, outputs: [],
                                          timestamp: Self.referenceNow, blockHeight: 0, minedAt: nil,
                                          ownOutputAddresses: [], context: 0,
                                          wrapped: Transaction(persistentTransaction: row, walletId: wallet))
        var recent = [pending]
        var reads = 0
        let subject = TransactionNotificationProducer(
            dispatcher: dispatcher, store: store, rowSource: { _, _ in recent },
            deferredRows: { _ in
                reads += 1
                return .init(walletId: wallet)
            },
            isCurrentWallet: { _, _ in true },
            platformActivitySource: { _, _ in [] }, appState: appState, now: { Self.referenceNow })
        let initial = await subject.scanAndNotify()
        XCTAssertFalse(initial)
        recent = []
        let covered = await subject.scanAndNotify()
        XCTAssertTrue(covered)
        await subject.scanAndNotify()
        XCTAssertEqual(reads, 1)
        XCTAssertTrue(client.addedRequests.isEmpty)
    }

    func testDeferredReceiptRechecksWalletAfterFormattingAndPermission() async {
        let wallet = Data(repeating: 1, count: 32)
        var pending = candidate(9, direction: nil, wallet: wallet)
        pending.network = .mainnet
        var receipt = candidate(9, direction: 0, wallet: wallet)
        receipt.network = .mainnet
        var recent = [pending]
        var active = wallet
        let other = Data(repeating: 2, count: 32)
        var switchWhileFormatting = true
        let subject = TransactionNotificationProducer(
            dispatcher: dispatcher, store: store, rowSource: { _, _ in recent },
            deferredRows: { _ in
                .init(walletId: wallet, network: .mainnet, rows: [receipt.txid: receipt])
            },
            isCurrentWallet: { $0 == active && $1 == .mainnet },
            platformActivitySource: { _, _ in [] }, appState: appState,
            watchBridge: recordWatchSubmission,
            fiatFormatter: { _ in
                if switchWhileFormatting { active = other }
                return ""
            }, now: { Self.referenceNow })

        let waiting = await subject.scanAndNotify()
        XCTAssertFalse(waiting)
        recent = []
        let formatted = await subject.scanAndNotify()
        XCTAssertFalse(formatted)
        XCTAssertTrue(watchBodies.isEmpty)
        XCTAssertTrue(client.addedRequests.isEmpty)

        active = wallet
        switchWhileFormatting = false
        client.onAuthorizationStatus = { active = other }
        let authorized = await subject.scanAndNotify()
        XCTAssertFalse(authorized)
        XCTAssertTrue(client.addedRequests.isEmpty)
        XCTAssertNil(store.events[expectedId(txidByte: 9)])

        active = wallet
        client.onAuthorizationStatus = nil
        let delivered = await subject.scanAndNotify()
        XCTAssertTrue(delivered)
        XCTAssertEqual(watchBodies.count, 1)
        XCTAssertEqual(client.addedRequests.map(\.identifier), [expectedId(txidByte: 9)])
    }

    func testAccountedReceiptRetriesAfterFailedClaimAndNetworkSwitch() async {
        var clock = Self.referenceNow
        let wallet = Data(repeating: 1, count: 32)
        var receipt = candidate(8, direction: 0, wallet: wallet)
        receipt.network = .mainnet
        var recent = [receipt]
        var lookup = TransactionObserver.DeferredLookup(walletId: wallet, network: .testnet)
        let subject = TransactionNotificationProducer(
            dispatcher: dispatcher, store: store, rowSource: { _, _ in recent },
            deferredRows: { ids in
                XCTAssertEqual(ids[wallet], Set([receipt.txid]))
                return lookup
            },
            isCurrentWallet: { _, _ in true },
            platformActivitySource: { _, _ in [] }, appState: appState,
            watchBridge: { _ in true }, fiatFormatter: { _ in "" }, now: { clock })

        client.onAuthorizationStatus = { [weak self] in
            self?.store.markerReadError = NSError(domain: "test.claim", code: 1)
        }
        let failed = await subject.scanAndNotify()
        XCTAssertFalse(failed)
        client.onAuthorizationStatus = nil
        store.markerReadError = nil

        // The same seed on Testnet has the same wallet id. Its empty
        // transaction table says nothing about the Mainnet receipt.
        recent = []
        clock = clock.addingTimeInterval(TransactionNotificationProducer.freshnessWindow + 1)
        let switched = await subject.scanAndNotify()
        XCTAssertFalse(switched)
        XCTAssertTrue(client.addedRequests.isEmpty)
        lookup = .init(walletId: wallet, network: .mainnet, rows: [receipt.txid: receipt])
        let delivered = await subject.scanAndNotify()
        XCTAssertTrue(delivered)
        XCTAssertEqual(client.addedRequests.map(\.identifier), [expectedId(txidByte: 8)])
    }

    func testDeferredReceiptRetriesOnlyForOriginalWalletAfterFreshnessWindow() async {
        let start = Self.referenceNow
        var clock = start
        let wallet = Data(repeating: 1, count: 32)
        let other = Data(repeating: 2, count: 32)
        let row = PersistentTransaction(txid: Data(repeating: 7, count: 32), transactionData: Data(),
                                        firstSeen: UInt64(start.timeIntervalSince1970))
        func observed(_ id: Data) -> ObservedTransaction {
            ObservedTransaction(txid: row.txid, txidHexDisplay: row.txidHex, outputs: [],
                                timestamp: start, blockHeight: 0, minedAt: nil,
                                ownOutputAddresses: [], context: 1,
                                wrapped: Transaction(persistentTransaction: row, walletId: id))
        }
        var current = observed(wallet)
        var retry: TransactionObserver.DeferredLookup? = nil
        var lookups = 0
        let subject = TransactionNotificationProducer(
            dispatcher: dispatcher, store: store,
            rowSource: { floor, _ in floor <= row.firstSeen ? [current] : [] },
            deferredRows: { byWallet in
                lookups += 1
                XCTAssertEqual(byWallet[wallet], Set([row.txid]))
                return retry
            },
            isCurrentWallet: { _, _ in true },
            platformActivitySource: { _, _ in [] }, appState: appState,
            watchBridge: { _ in true }, fiatFormatter: { _ in "" }, now: { clock })
        let covered = await subject.scanAndNotify(since: start)
        XCTAssertFalse(covered)
        XCTAssertTrue(client.addedRequests.isEmpty)
        clock = start.addingTimeInterval(TransactionNotificationProducer.freshnessWindow + 1)
        row.walletAccounting = [wallet, other].map {
            PersistentTransactionAccounting(walletId: $0, txid: row.txid, netAmount: 100,
                                            direction: 0, fee: nil, transaction: row)
        }
        // The SDK reads a wallet's accounting only where the wallet owns a
        // part of the transaction: each wallet receives one output.
        row.outputs = [wallet, other].enumerated().map { index, id in
            let output = PersistentTxo(transaction: row, vout: UInt32(index), amount: 100, address: "receive\(index)")
            output.walletId = id
            return output
        }
        let unavailable = await subject.scanAndNotify()
        XCTAssertFalse(unavailable)
        retry = .init(walletId: wallet, undecodable: [row.txid])
        let undecodable = await subject.scanAndNotify()
        XCTAssertFalse(undecodable)
        retry = .init(walletId: other, rows: [row.txid: observed(other)])
        let foreign = await subject.scanAndNotify(since: clock)
        XCTAssertTrue(foreign, "Only the original wallet still has work to do")
        XCTAssertTrue(client.addedRequests.isEmpty)
        current = observed(wallet)
        retry = .init(walletId: wallet, rows: [row.txid: current])

        // A failed suppression lookup must neither post nor drop a deferred
        // payment, even when the marker ultimately turns out to be absent.
        store.markerReadError = NSError(domain: "test.marker", code: 1)
        let markerFailed = await subject.scanAndNotify()
        XCTAssertFalse(markerFailed)
        XCTAssertTrue(client.addedRequests.isEmpty)
        XCTAssertNil(store.events[expectedId(txidByte: 7)])
        store.markerReadError = nil

        // A wide catch-up sees the resolved row directly. A failed
        // submission must not advance its boundary or forget the key.
        client.addError = NSError(domain: "test.add", code: 1)
        let failed = await subject.scanAndNotify(since: start)
        XCTAssertFalse(failed)
        XCTAssertEqual(store.unmarkedIds, [expectedId(txidByte: 7)])
        XCTAssertTrue(client.addedRequests.isEmpty)

        // Ordinary scans now have only the deferred lookup. Keep its
        // original cutoff through a permission gate, then deliver once.
        client.addError = nil
        client.authorizationStatusValue = .notDetermined
        let gated = await subject.scanAndNotify()
        XCTAssertFalse(gated)
        XCTAssertTrue(client.addedRequests.isEmpty)
        client.authorizationStatusValue = .authorized
        let delivered = await subject.scanAndNotify()
        XCTAssertTrue(delivered)
        let finished = lookups
        await subject.scanAndNotify()
        XCTAssertEqual(lookups, finished)
        XCTAssertEqual(client.addedRequests.map(\.identifier), [expectedId(txidByte: 7)])
    }

    func testReceivedRowPostsWithTransactionIdentityAndCopy() async {
        rows = [makeRow(txidByte: 0xab, netAmount: 150_000)]

        await producer.scanAndNotify()

        XCTAssertEqual(client.addedRequests.count, 1)
        let request = client.addedRequests[0]
        XCTAssertEqual(request.identifier, expectedId(txidByte: 0xab))
        XCTAssertEqual(request.content.threadIdentifier, NotificationTopic.transactions.rawValue)
        // "Received <amount> (<fiat>)" — the fiat half depends on live
        // rates, so assert the stable parts.
        XCTAssertTrue(request.content.body.contains(UInt64(150_000).formattedDashAmount))
        XCTAssertNotNil(request.content.sound)
        XCTAssertTrue(NotificationLifecycle.presentationOptions(forUserInfo: request.content.userInfo).isEmpty)
        XCTAssertEqual(DeepLinkRoute.decode(fromUserInfo: request.content.userInfo),
                       .transactionDetail(txid: Data(repeating: 0xab, count: 32)))
    }

    /// No amount gets a topic of its own: 20_008 duffs, an amount a staking
    /// service uses as a signal, is an ordinary received payment.
    func testSignalSizedAmountIsAnOrdinaryTransaction() async {
        rows = [makeRow(txidByte: 0xcd, netAmount: 20_008)]

        await producer.scanAndNotify()

        XCTAssertEqual(client.addedRequests.count, 1)
        let request = client.addedRequests[0]
        XCTAssertEqual(request.identifier, expectedId(txidByte: 0xcd))
        XCTAssertEqual(request.content.threadIdentifier, NotificationTopic.transactions.rawValue)
        XCTAssertEqual(DeepLinkRoute.decode(fromUserInfo: request.content.userInfo),
                       .transactionDetail(txid: Data(repeating: 0xcd, count: 32)))
    }

    func testMovedAndSentRowsNeverPost() async {
        rows = [
            makeRow(txidByte: 0x01, directionRaw: 2, netAmount: 0),
            makeRow(txidByte: 0x02, directionRaw: 1, netAmount: -50_000),
        ]

        await producer.scanAndNotify()

        XCTAssertTrue(client.addedRequests.isEmpty)
        XCTAssertTrue(watchBodies.isEmpty)
    }

    /// The payout of the app's own Shielded → Core withdrawal is received on
    /// L1 but is an internal transfer — no "Received" notification, no watch
    /// notice.
    func testShieldedWithdrawalPayoutDoesNotPost() async {
        producer = TransactionNotificationProducer(
            dispatcher: dispatcher,
            store: store,
            rowSource: { [weak self] _, _ in self?.rows ?? [] },
            isCurrentWallet: { _, _ in true },
            appState: appState,
            watchBridge: recordWatchSubmission,
            catchUpBoundary: { nil },
            isShieldedWithdrawalPayout: { _ in true },
            now: { Self.referenceNow })
        rows = [makeRow(txidByte: 0x09, netAmount: 150_000)]

        await producer.scanAndNotify()

        XCTAssertTrue(client.addedRequests.isEmpty)
        XCTAssertTrue(watchBodies.isEmpty)
    }

    func testZeroAmountReceivedRowDoesNotPost() async {
        rows = [makeRow(netAmount: 0)]

        await producer.scanAndNotify()

        XCTAssertTrue(client.addedRequests.isEmpty)
    }

    // MARK: Replay guard

    func testStaleOrUndatedRowsAreDropped() async {
        rows = [
            makeRow(txidByte: 0x03, age: 11 * 60),
            makeRow(txidByte: 0x04, hasTimestamp: false),
        ]

        await producer.scanAndNotify()

        XCTAssertTrue(client.addedRequests.isEmpty)
    }

    func testFreshRowWithinWindowPosts() async {
        rows = [makeRow(age: 9 * 60)]

        await producer.scanAndNotify()

        XCTAssertEqual(client.addedRequests.count, 1)
    }

    /// A row whose `firstSeen` is recent — first sighted unmined on the
    /// device clock — while its block is old. `firstSeen` must not be able
    /// to vouch for it.
    func testMinedRowWithOldBlockDoesNotPostDespiteFreshFirstSeen() async {
        rows = [makeRow(age: 0, minedAge: 30 * 24 * 60 * 60)]

        await producer.scanAndNotify()

        XCTAssertTrue(client.addedRequests.isEmpty)
        XCTAssertTrue(watchBodies.isEmpty)
    }

    /// A row that claims a block but carries no block timestamp proves
    /// nothing about when it arrived.
    func testMinedRowWithoutBlockTimestampDoesNotPost() async {
        rows = [makeRow(age: 0, blockHeight: 2_500_000)]

        await producer.scanAndNotify()

        XCTAssertTrue(client.addedRequests.isEmpty)
    }

    /// A payment mined into a block that was just found still notifies.
    func testFreshlyMinedRowPosts() async {
        rows = [makeRow(age: 0, minedAge: 30)]

        await producer.scanAndNotify()

        XCTAssertEqual(client.addedRequests.count, 1)
    }

    /// The regression this producer was rewritten for: a payment arriving
    /// while the SDK is mid-sync (which is what an incoming transaction
    /// makes it do) is unmined, so nothing about the sync state may stop
    /// it. No sync seam is injected at all — the default production
    /// `SyncingActivityMonitor` state in a unit-test process is
    /// `.unknown`, and this posts regardless.
    func testUnminedRowPostsRegardlessOfSyncState() async {
        rows = [makeRow(txidByte: 0x07, age: 5)]

        await producer.scanAndNotify()

        XCTAssertEqual(client.addedRequests.count, 1)
        XCTAssertEqual(client.addedRequests[0].identifier, expectedId(txidByte: 0x07))
    }

    // MARK: Catch-up window

    func testCatchUpRequiresASuccessfulCoreReadEvenWhenThereAreNoRows() async {
        var page: [ObservedTransaction]?
        let subject = TransactionNotificationProducer(
            dispatcher: dispatcher, store: store, rowSource: { _, _ in page },
            platformActivitySource: { _, _ in [] }, appState: appState, now: { Self.referenceNow })
        let unavailable = await subject.scanAndNotify(since: Self.referenceNow)
        XCTAssertFalse(unavailable)
        page = []
        let empty = await subject.scanAndNotify(since: Self.referenceNow)
        XCTAssertTrue(empty)
    }

    func testCatchUpRetriesOrdinaryReceiptAfterSubmissionFailure() async {
        let boundary = Self.referenceNow.addingTimeInterval(-3600)
        rows = [makeRow(txidByte: 0x31, age: 1800, minedAge: 1800)]
        client.addError = NSError(domain: "test.add", code: 1)
        let failed = await producer.scanAndNotify(since: boundary)
        XCTAssertFalse(failed)
        client.addError = nil
        let delivered = await producer.scanAndNotify(since: boundary)
        let duplicate = await producer.scanAndNotify(since: boundary)
        XCTAssertTrue(delivered)
        XCTAssertTrue(duplicate)
        XCTAssertEqual(client.addedRequests.map(\.identifier), [expectedId(txidByte: 0x31)])
    }

    func testCatchUpWithoutABoundaryKeepsTheFreshnessWindow() async {
        rows = [makeRow(txidByte: 0x10, age: 11 * 60, minedAge: 11 * 60),
                makeRow(txidByte: 0x11, age: 9 * 60, minedAge: 9 * 60)]

        await producer.scanAndNotify(since: nil)

        XCTAssertEqual(rowFloors.first, Self.epoch(TransactionNotificationProducer.freshnessWindow))
        XCTAssertEqual(client.addedRequests.map(\.identifier), [expectedId(txidByte: 0x11)])
    }

    func testCatchUpReachesBackToTheBoundary() async {
        rows = [makeRow(txidByte: 0x12, age: 30 * 60, minedAge: 30 * 60),
                makeRow(txidByte: 0x13, age: 90 * 60, minedAge: 90 * 60)]

        await producer.scanAndNotify(since: Self.referenceNow.addingTimeInterval(-60 * 60))

        XCTAssertEqual(rowFloors.first, Self.epoch(60 * 60))
        XCTAssertEqual(client.addedRequests.map(\.identifier), [expectedId(txidByte: 0x12)])
    }

    func testCatchUpIsFlooredAtOneDay() async {
        rows = [makeRow(txidByte: 0x14, age: 23 * 60 * 60, minedAge: 23 * 60 * 60),
                makeRow(txidByte: 0x15, age: 25 * 60 * 60, minedAge: 25 * 60 * 60)]

        await producer.scanAndNotify(since: Self.referenceNow.addingTimeInterval(-72 * 60 * 60))

        XCTAssertEqual(rowFloors.first, Self.epoch(TransactionNotificationProducer.maxCatchUpWindow))
        XCTAssertEqual(client.addedRequests.map(\.identifier), [expectedId(txidByte: 0x14)])
    }

    /// A boundary inside the freshness window never narrows it.
    func testCatchUpNeverNarrowsTheFreshnessWindow() async {
        rows = [makeRow(txidByte: 0x16, age: 5 * 60, minedAge: 5 * 60)]

        await producer.scanAndNotify(since: Self.referenceNow.addingTimeInterval(-60))

        XCTAssertEqual(rowFloors.first, Self.epoch(TransactionNotificationProducer.freshnessWindow))
        XCTAssertEqual(client.addedRequests.count, 1)
    }

    // MARK: Catch-up paging

    /// Both row sources return newest-first under a per-fetch cap, so a
    /// window wider than one fetch hides its OLDEST rows behind that cap. The
    /// sweep — the only caller that advances `notificationCatchUpDate` — pages
    /// until the window runs out, and reports that it reached the end.
    func testACatchUpSweepPagesUntilTheWindowIsExhausted() async {
        let page = TransactionNotificationProducer.scanFetchLimit
        rows = (0..<(page + 5)).map {
            makeRow(txidByte: UInt8($0), age: 30 * 60, minedAge: 30 * 60)
        }

        let covered = await producer.scanAndNotify(since: Self.referenceNow.addingTimeInterval(-60 * 60))

        XCTAssertTrue(covered)
        XCTAssertEqual(rowOffsets, [0, page])
        XCTAssertEqual(client.addedRequests.count, page + 5)
    }

    /// A signal-driven scan reads ONE fetch: it fires on every persistence
    /// signal, and the rows it leaves are not lost because it moves no
    /// boundary. It says the window is unexhausted so nothing advances over
    /// what it did not read.
    func testASignalDrivenScanReadsOneFetchAndReportsTheWindowUnexhausted() async {
        let page = TransactionNotificationProducer.scanFetchLimit
        rows = (0..<(page + 5)).map {
            makeRow(txidByte: UInt8($0), age: 5 * 60, minedAge: 5 * 60)
        }

        let covered = await producer.scanAndNotify()

        XCTAssertFalse(covered)
        XCTAssertEqual(rowOffsets, [0])
    }

    /// A window that fits in one fetch is exhausted by it — no second read.
    func testAWindowInsideOneFetchIsReportedCovered() async {
        rows = [makeRow(txidByte: 0x21, age: 30 * 60, minedAge: 30 * 60)]

        let covered = await producer.scanAndNotify(since: Self.referenceNow.addingTimeInterval(-60 * 60))

        XCTAssertTrue(covered)
        XCTAssertEqual(rowOffsets, [0])
    }

    /// A payment mined while the app slept and synced after it opened is
    /// older than the freshness window, so no foreground scan posts it — the
    /// user sees it on Home. A later background sweep reaching back to the
    /// boundary must not announce it then.
    func testPaymentShownInForegroundIsNotAnnouncedByALaterCatchUp() async {
        let boundary = Self.referenceNow.addingTimeInterval(-48 * 60 * 60)
        catchUpBoundary = boundary
        rows = [makeRow(txidByte: 0x17, age: 3 * 60 * 60, minedAge: 3 * 60 * 60)]

        appState.isApplicationActive = true
        await producer.scanAndNotify()

        XCTAssertTrue(client.addedRequests.isEmpty)
        XCTAssertEqual(store.events[expectedId(txidByte: 0x17)]?.seen, true)

        appState.isApplicationActive = false
        await producer.scanAndNotify(since: boundary)

        XCTAssertTrue(client.addedRequests.isEmpty)
    }

    /// The control for the test above: a payment the app never showed is
    /// still announced by the catch-up sweep.
    func testCatchUpStillAnnouncesAPaymentTheAppNeverShowed() async {
        let boundary = Self.referenceNow.addingTimeInterval(-48 * 60 * 60)
        catchUpBoundary = boundary
        rows = [makeRow(txidByte: 0x18, age: 3 * 60 * 60, minedAge: 3 * 60 * 60)]

        await producer.scanAndNotify(since: boundary)

        XCTAssertEqual(client.addedRequests.map(\.identifier), [expectedId(txidByte: 0x18)])
    }

    // MARK: App-state policy

    func testForegroundDropsPlainPaymentAndConsumesIt() async {
        appState.isApplicationActive = true
        rows = [makeRow()]

        await producer.scanAndNotify()

        XCTAssertTrue(client.addedRequests.isEmpty)
        // The phone stays quiet, the watch still shows the payment.
        XCTAssertEqual(watchBodies.count, 1)

        // The id was consumed: a rescan after backgrounding must not
        // resurrect a payment the user watched arrive in the feed — on the
        // phone or on the watch.
        appState.isApplicationActive = false
        await producer.scanAndNotify()

        XCTAssertTrue(client.addedRequests.isEmpty)
        XCTAssertEqual(watchBodies.count, 1)
    }

    func testForegroundDropsSignalSizedAmountLikeAnyPayment() async {
        appState.isApplicationActive = true
        rows = [makeRow(netAmount: 20_008)]

        await producer.scanAndNotify()

        XCTAssertTrue(client.addedRequests.isEmpty)
    }

    // MARK: Watch bridge

    func testWatchBridgeMirrorsPostedRowWithItsBody() async {
        rows = [makeRow(txidByte: 0x05)]

        await producer.scanAndNotify()

        XCTAssertEqual(watchBodies, [client.addedRequests[0].content.body])
    }

    /// The watch shows every received payment, as the retired balance
    /// notifier did — not only the ones the phone was allowed to notify.
    func testWatchBridgeMirrorsFreshReceivedRowWhenNotificationsAreOff() async {
        preferences.userWantsNotifications = false
        rows = [makeRow(txidByte: 0x06, netAmount: 150_000)]

        await producer.scanAndNotify()

        XCTAssertTrue(client.addedRequests.isEmpty)
        XCTAssertEqual(watchBodies.count, 1)
        XCTAssertTrue(watchBodies[0].contains(UInt64(150_000).formattedDashAmount))
    }

    func testUnsubmittedWatchCopiesRetryAfterRelaunchWithoutRepeatingPhone() async throws {
        let files = FileManager.default
        let directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: directory) }
        let path = directory.appendingPathComponent("events.sqlite").path
        try AddNotifiedEventsTable().migrateDatabase(SQLite.Connection(path))

        let row = candidate(20, direction: 0)
        let record = PlatformAddressActivityRecord(
            id: 45, walletId: Data(repeating: 1, count: 32), networkRaw: 0,
            address: "tdash1platformtest", amountDuffs: 70_000, balanceAfterDuffs: 70_000,
            observedAt: Self.referenceNow)
        var attempts = 0
        func scanAfterRelaunch(accept: Bool) async throws {
            let store = try NotifiedEventStore(connection: SQLite.Connection(path))
            let permissions = NotificationPermissionCoordinator(client: client, preferences: preferences)
            let dispatcher = NotificationDispatcher(client: client, store: store, permissions: permissions)
            let subject = TransactionNotificationProducer(
                dispatcher: dispatcher, store: store, rowSource: { _, _ in [row] },
                isCurrentWallet: { _, _ in true },
                platformActivitySource: { _, _ in [record] }, isCurrentPlatformActivity: { _ in true },
                appState: appState, watchBridge: { _ in
                    attempts += 1
                    return accept
                }, fiatFormatter: { _ in "" }, now: { Self.referenceNow })
            let covered = await subject.scanAndNotify()
            XCTAssertTrue(covered)
        }

        func checkPersistedState(watchSubmitted: Bool) async throws {
            let reopened = try NotifiedEventStore(connection: SQLite.Connection(path))
            for id in ["platform-activity.45", expectedId(txidByte: 20)] {
                let phone = try await reopened.contains(id: id)
                let watch = try await reopened.contains(id: "watch." + id)
                XCTAssertTrue(phone, id)
                XCTAssertEqual(watch, watchSubmitted, id)
            }
            let unseen = await reopened.unseenCount()
            XCTAssertEqual(unseen, 2)
        }

        try await scanAfterRelaunch(accept: false)
        XCTAssertEqual(attempts, 2)
        XCTAssertEqual(client.addedRequests.count, 2)
        try await checkPersistedState(watchSubmitted: false)

        try await scanAfterRelaunch(accept: true)
        XCTAssertEqual(attempts, 4)
        try await checkPersistedState(watchSubmitted: true)

        try await scanAfterRelaunch(accept: true)
        XCTAssertEqual(attempts, 4)
        XCTAssertEqual(client.addedRequests.count, 2)
        try await checkPersistedState(watchSubmitted: true)
    }

    func testWatchMirrorsCoreAndPlatformOnceAcrossRelaunchBeforePermissionGrant() async {
        let row = candidate(18, direction: 0)
        let record = PlatformAddressActivityRecord(
            id: 44, walletId: Data(repeating: 1, count: 32), networkRaw: 0,
            address: "tdash1platformtest", amountDuffs: 70_000, balanceAfterDuffs: 70_000,
            observedAt: Self.referenceNow)
        func relaunched() -> TransactionNotificationProducer {
            TransactionNotificationProducer(
                dispatcher: dispatcher, store: store, rowSource: { _, _ in [row] },
                isCurrentWallet: { _, _ in true },
                platformActivitySource: { _, _ in [record] }, isCurrentPlatformActivity: { _ in true },
                appState: appState, watchBridge: recordWatchSubmission,
                fiatFormatter: { _ in "" }, now: { Self.referenceNow })
        }
        client.authorizationStatusValue = .notDetermined
        for _ in 0..<2 {
            let covered = await relaunched().scanAndNotify(since: Self.referenceNow)
            XCTAssertFalse(covered)
            XCTAssertTrue(client.addedRequests.isEmpty)
            XCTAssertEqual(watchBodies.count, 2)
        }
        let unseen = await store.unseenCount()
        XCTAssertEqual(unseen, 0)

        client.authorizationStatusValue = .authorized
        let delivered = await relaunched().scanAndNotify()
        XCTAssertTrue(delivered)
        XCTAssertEqual(client.addedRequests.map(\.identifier), ["platform-activity.44", expectedId(txidByte: 18)])
        XCTAssertEqual(watchBodies.count, 2)
    }

    func testPermissionAndMarkerReadFailureDoNotExtendAccountedReceiptPastOrdinaryWindow() async {
        let row = candidate(19, direction: 0)
        var clock = Self.referenceNow
        var recent = [row]
        let subject = TransactionNotificationProducer(
            dispatcher: dispatcher, store: store, rowSource: { _, _ in recent },
            deferredRows: { _ in
                XCTFail("A permission or marker check must not create a deferred lookup")
                return nil
            },
            isCurrentWallet: { _, _ in true }, platformActivitySource: { _, _ in [] },
            appState: appState, watchBridge: { _ in true }, fiatFormatter: { _ in "" }, now: { clock })
        client.authorizationStatusValue = .notDetermined
        let waiting = await subject.scanAndNotify()
        XCTAssertFalse(waiting)
        store.markerReadError = NSError(domain: "test.read", code: 1)
        let unreadable = await subject.scanAndNotify()
        XCTAssertFalse(unreadable)
        store.markerReadError = nil
        recent = []
        clock = clock.addingTimeInterval(TransactionNotificationProducer.freshnessWindow + 1)
        client.authorizationStatusValue = .authorized
        let covered = await subject.scanAndNotify()
        XCTAssertTrue(covered)
        XCTAssertTrue(client.addedRequests.isEmpty)
    }

    func testWatchBridgeMirrorsOnceAcrossRescansAndALaterGrant() async {
        preferences.userWantsNotifications = false
        rows = [makeRow(txidByte: 0x08)]

        await producer.scanAndNotify()
        await producer.scanAndNotify()

        // Notifications turned on: the next scan posts the row to the phone,
        // but the watch already has it.
        preferences.userWantsNotifications = true
        await producer.scanAndNotify()

        XCTAssertEqual(client.addedRequests.count, 1)
        XCTAssertEqual(watchBodies.count, 1)
    }

    func testPlatformRetryKeepsCatchUpBoundaryUntilDelivery() async {
        let boundary = Self.referenceNow.addingTimeInterval(-3600)
        let record = PlatformAddressActivityRecord(
            id: 43, walletId: Data(repeating: 1, count: 32), networkRaw: 0,
            address: "tdash1platformtest", amountDuffs: 70_000, balanceAfterDuffs: 70_000,
            observedAt: Self.referenceNow.addingTimeInterval(-1800))
        let subject = TransactionNotificationProducer(
            dispatcher: dispatcher, store: store, rowSource: { _, _ in [] },
            platformActivitySource: { cutoff, _ in record.observedAt >= cutoff ? [record] : [] },
            isCurrentPlatformActivity: { _ in true },
            appState: appState, watchBridge: { _ in true }, fiatFormatter: { _ in "" },
            now: { Self.referenceNow })

        client.authorizationStatusValue = .notDetermined
        let waiting = await subject.scanAndNotify(since: boundary)
        XCTAssertFalse(waiting)
        client.authorizationStatusValue = .authorized
        client.addError = NSError(domain: "test.platformAdd", code: 1)
        let failed = await subject.scanAndNotify(since: boundary)
        XCTAssertFalse(failed)
        XCTAssertTrue(client.addedRequests.isEmpty)
        XCTAssertEqual(store.unmarkedIds, ["platform-activity.43"])

        client.addError = nil
        let recovered = await subject.scanAndNotify(since: boundary)
        client.authorizationStatusValue = .notDetermined
        let duplicate = await subject.scanAndNotify(since: boundary)
        XCTAssertTrue(recovered)
        XCTAssertTrue(duplicate)
        XCTAssertEqual(client.addedRequests.map(\.identifier), ["platform-activity.43"])
    }

    func testWatchBridgeMirrorsPlatformActivityWhenNotificationsAreOff() async {
        preferences.userWantsNotifications = false
        let record = PlatformAddressActivityRecord(
            id: 42,
            walletId: Data(repeating: 0x01, count: 32),
            networkRaw: 0,
            address: "tdash1platformtest",
            amountDuffs: 70_000,
            balanceAfterDuffs: 70_000,
            observedAt: Self.referenceNow.addingTimeInterval(-30))
        producer = TransactionNotificationProducer(
            dispatcher: dispatcher,
            store: store,
            rowSource: { _, _ in [] },
            platformActivitySource: { _, _ in [record] },
            isCurrentPlatformActivity: { _ in true },
            appState: appState,
            watchBridge: recordWatchSubmission,
            catchUpBoundary: { nil },
            now: { Self.referenceNow })

        let disabled = await producer.scanAndNotify()
        XCTAssertFalse(disabled)
        appState.isApplicationActive = true
        store.failingConsumptionID = "platform-activity.42"
        let failed = await producer.scanAndNotify()
        XCTAssertFalse(failed)
        store.failingConsumptionID = nil
        let consumed = await producer.scanAndNotify()
        XCTAssertTrue(consumed)
        XCTAssertEqual(store.events["platform-activity.42"]?.seen, true)
        XCTAssertTrue(client.addedRequests.isEmpty)
        XCTAssertEqual(watchBodies.count, 1)
    }

    // MARK: Dedup across signals

    /// The same txid first surfaces unmined, then again once mined: one
    /// notification, one watch notice.
    func testUnconfirmedThenMinedRowPostsAndMirrorsOnce() async {
        rows = [makeRow(txidByte: 0x19, age: 60)]
        await producer.scanAndNotify()

        rows = [makeRow(txidByte: 0x19, age: 30, minedAge: 30)]
        await producer.scanAndNotify()

        XCTAssertEqual(client.addedRequests.map(\.identifier), [expectedId(txidByte: 0x19)])
        XCTAssertEqual(watchBodies.count, 1)
    }

    func testRowSeenByTwoSignalsPostsOnce() async {
        rows = [makeRow()]

        // Two scans stand in for the same row surfacing through two signals
        // (SwiftData save + projection change); the dispatcher's store is
        // the only dedup.
        await producer.scanAndNotify()
        await producer.scanAndNotify()

        XCTAssertEqual(client.addedRequests.count, 1)
        XCTAssertEqual(watchBodies.count, 1)
    }
}
