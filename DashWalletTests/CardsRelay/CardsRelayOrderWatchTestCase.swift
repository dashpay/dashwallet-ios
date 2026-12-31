//
//  CardsRelayOrderWatchTestCase.swift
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

/// A watch over a real store, with CardsRelay, the wallet context and the clocks played by the test.
@MainActor
class CardsRelayOrderWatchTestCase: XCTestCase {
    final class Orders: CardsRelayOrderReading, @unchecked Sendable {
        enum Call: Equatable {
            case byId(String), byPayment(String)
        }

        var calls: [Call] = []
        /// Given in turn; the last one is repeated.
        var answers: [Swift.Result<CardsRelayOrder, CardsRelayError>] = [.success(.fixture())]
        /// Run while a read is in flight.
        var during: (@MainActor () async -> Void)?

        /// The wallet and network each read was asked to be sent under.
        var expected: [CardsRelaySessionKey] = []

        func order(id: String, expecting: CardsRelaySessionKey?) async throws -> CardsRelayOrder {
            expected += [expecting].compactMap { $0 }
            return try await answer(.byId(id))
        }

        func order(paidByTransaction txid: String,
                   expecting: CardsRelaySessionKey?) async throws -> CardsRelayOrder {
            expected += [expecting].compactMap { $0 }
            return try await answer(.byPayment(txid))
        }

        private func answer(_ call: Call) async throws -> CardsRelayOrder {
            calls.append(call)
            await during?()
            return try (answers.count > 1 ? answers.removeFirst() : answers[0]).get()
        }
    }

    final class Context: CardsRelayCallContextSource, @unchecked Sendable {
        var value = CardsRelayCallContext(walletId: Data(repeating: 0xA1, count: 32), network: .testnet)

        /// Run each time the context is read.
        var onRead: (() -> Void)?

        func current() -> CardsRelayCallContext {
            onRead?()
            return value
        }
    }

    final class Time: @unchecked Sendable {
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        var slept: [TimeInterval] = []
    }

    final class RefundWallet: CardsRelayRefundWallet, @unchecked Sendable {
        /// `nil`: the wallet cannot be read.
        var payments: CardsRelayWalletPayments?
        var asked = 0
        var during: (@MainActor () async -> Void)?

        func payments(since payment: Data) async -> CardsRelayWalletPayments? {
            asked += 1
            await during?()
            return payments
        }
    }

    let wallet = Data(repeating: 0xA1, count: 32)
    let payment = Data(repeating: 0x11, count: 32)
    var db: Connection!
    var store: CardsRelayOrderStore!
    var orders: Orders!
    var context: Context!
    var time: Time!
    var refundWallet: RefundWallet!
    var wait: CardsRelayCheckWait!
    var lines: [String] = []
    var isWalletWiped = false

    /// Deletes the kept answers when the store has written one and before anything else can be asked of it, as a wipe
    /// of the wallet can. The caller removes the returned observer.
    func deleteReadsOnceKept() -> NSObjectProtocol {
        let db = db!
        let name = CardsRelayOrderStore.readsDidChange
        return NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { _ in
            try? db.execute("DELETE FROM cardsrelay_order_reads")
        }
    }

    override func setUp() async throws {
        try await super.setUp()
        db = try CardsRelayTestDatabase.migrated()
        store = CardsRelayOrderStore(connection: db, purchaseRowsDeleted: { _ in })
        orders = Orders()
        refundWallet = RefundWallet()
        context = Context()
        let time = Time()
        self.time = time
        wait = CardsRelayCheckWait(clock: CardsRelayClock(now: { time.now }))
        lines = []
        isWalletWiped = false
    }

    func saveOrder(id: String = "order-1") async throws {
        try await store.save(.fixture(id: id, txId: payment, paidAt: time.now))
    }

    func makeWatch(paidAgo: TimeInterval = 0) -> CardsRelayOrderWatch {
        makeWatch(key: .transaction(payment), paidAt: time.now.addingTimeInterval(-paidAgo))
    }

    func makeWatch(key: GiftCardPurchaseKey, paidAt: Date?) -> CardsRelayOrderWatch {
        let time = time!
        return CardsRelayOrderWatch(
            purchase: .init(key: key, walletId: wallet, network: .testnet, paidAt: paidAt),
            orders: orders, store: store, refundWallet: refundWallet, wait: wait, callContext: context,
            isWalletWiped: { [weak self] in MainActor.assumeIsolated { self?.isWalletWiped ?? false } },
            now: { time.now },
            sleep: { seconds in
                time.slept.append(seconds)
                time.now += seconds
            },
            log: { [weak self] line in MainActor.assumeIsolated { self?.lines.append(line) } })
    }

    func stored() async throws -> CardsRelayOrderRead? { try await store.read(purchase: .transaction(payment)) }
}
