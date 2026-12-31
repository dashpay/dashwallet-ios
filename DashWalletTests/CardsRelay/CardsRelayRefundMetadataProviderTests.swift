//
//  CardsRelayRefundMetadataProviderTests.swift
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
import XCTest

/// AC-13, AC-14: the history title of the labelled refund payment.
final class CardsRelayRefundMetadataProviderTests: XCTestCase {
    private let payment = Data(repeating: 0x11, count: 32)
    private let refundTx = Data(repeating: 7, count: 32)

    private final class Source: @unchecked Sendable {
        /// `nil`: the store cannot be read.
        var labels: [CardsRelayRefundTitle]? = []
        var incoming: [Data: Bool] = [:]
        var merchants: [GiftCardPurchaseKey: String] = [:]
    }

    private var source: Source!
    private var center: NotificationCenter!
    private var updated: [Data] = []
    private var cancellable: AnyCancellable?

    override func setUp() {
        super.setUp()
        source = Source()
        source.merchants = [.transaction(payment): "Mock Fail"]
        center = NotificationCenter()
        updated = []
    }

    private func makeProvider() async -> CardsRelayRefundMetadataProvider {
        let source = source!
        let provider = CardsRelayRefundMetadataProvider(
            labels: { source.labels }, merchantName: { source.merchants[$0] },
            isIncoming: { source.incoming[$0] }, center: center)
        cancellable = provider.metadataUpdated.sink { [weak self] in self?.updated.append($0) }
        await provider.reload()
        return provider
    }

    private func label(_ tx: Data) { source.labels = [.init(refundTxId: tx, purchase: .transaction(payment))] }

    func testAnIncomingLabelledPaymentIsTitledAsTheMerchantsRefund() async {
        label(refundTx)
        source.incoming = [refundTx: true]
        let provider = await makeProvider()
        XCTAssertEqual(provider.availableMetadata[refundTx]?.title, "Gift card refund · Mock Fail")
        XCTAssertNotNil(provider.availableMetadata[refundTx]?.secondaryIcon)
        XCTAssertEqual(Array(provider.availableMetadata.keys), [refundTx])
    }

    func testARefundOfAShieldedOrderIsTitledWithTheMerchantOfThatOrder() async {
        source.labels = [.init(refundTxId: refundTx, purchase: .shieldedOrder("shielded-1"))]
        source.merchants[.shieldedOrder("shielded-1")] = "Mock Number"
        source.incoming = [refundTx: true]
        let provider = await makeProvider()
        XCTAssertEqual(provider.availableMetadata[refundTx]?.title, "Gift card refund · Mock Number")
    }

    func testTheMerchantOfAShieldedOrderIsReadFromTheSavedOrder() async throws {
        let store = CardsRelayOrderStore(connection: try CardsRelayTestDatabase.migrated(),
                                         purchaseRowsDeleted: { _ in })
        try await store.save(.shieldedFixture())
        let merchant = await CardsRelayRefundMetadataProvider.merchantName(of: .shieldedOrder("shielded-1"), in: store)
        let gone = await CardsRelayRefundMetadataProvider.merchantName(of: .shieldedOrder("shielded-2"), in: store)
        XCTAssertEqual(merchant, "Mock Number")
        XCTAssertNil(gone)
    }

    func testAPaymentThatIsNotIncomingIsNeverTitled() async {
        label(refundTx)
        source.incoming = [refundTx: false]
        let provider = await makeProvider()
        XCTAssertTrue(provider.availableMetadata.isEmpty)
    }

    func testAPaymentThatArrivesLaterIsTitledWhenTheWalletStoresIt() async throws {
        label(refundTx)
        let provider = await makeProvider()
        XCTAssertTrue(provider.availableMetadata.isEmpty)

        source.incoming = [refundTx: true]
        center.post(name: .NSManagedObjectContextDidSave, object: nil)
        try await waitFor { provider.availableMetadata[self.refundTx] != nil }
    }

    func testAChangeOfTheStoredReadsMovesTheTitleAndTellsBothRows() async throws {
        let other = Data(repeating: 8, count: 32)
        label(refundTx)
        source.incoming = [refundTx: true, other: true]
        let provider = await makeProvider()
        updated = []

        label(other)
        center.post(name: CardsRelayOrderStore.readsDidChange, object: nil)
        try await waitFor { provider.availableMetadata[other] != nil && self.updated.count == 2 }
        XCTAssertNil(provider.availableMetadata[refundTx])
        XCTAssertEqual(Set(updated), [refundTx, other])
    }

    func testNoTitleRemainsAfterAWipe() async {
        label(refundTx)
        source.incoming = [refundTx: true]
        let provider = await makeProvider()
        source.labels = []
        await provider.reload()
        XCTAssertTrue(provider.availableMetadata.isEmpty)
    }

    func testLabelsThatCannotBeReadKeepTheTitlesAndAreReadAgain() async throws {
        label(refundTx)
        source.incoming = [refundTx: true]
        let provider = await makeProvider()
        source.labels = nil
        await provider.reload()
        XCTAssertNotNil(provider.availableMetadata[refundTx])

        source.labels = []
        center.post(name: .NSManagedObjectContextDidSave, object: nil)
        try await waitFor { provider.availableMetadata.isEmpty }
    }

    func testATitleStaysWhileItsPaymentOrMerchantCannotBeRead() async {
        label(refundTx)
        source.incoming = [refundTx: true]
        let provider = await makeProvider()
        source.incoming = [:]
        await provider.reload()
        XCTAssertNotNil(provider.availableMetadata[refundTx])
        source.incoming = [refundTx: true]
        source.merchants = [:]
        await provider.reload()
        XCTAssertNotNil(provider.availableMetadata[refundTx])
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0

        func next() -> Int { lock.withLock { value += 1; return value } }

        var count: Int { lock.withLock { value } }
    }

    func testAWalletSaveDuringALoadIsNotMissed() async throws {
        let loads = Counter()
        let provider = CardsRelayRefundMetadataProvider(
            labels: {
                _ = loads.next()
                try? await Task.sleep(for: .milliseconds(300))
                return []
            },
            merchantName: { _ in nil }, isIncoming: { _ in nil }, center: center)
        withExtendedLifetime(provider) {}
        try await waitFor { loads.count == 1 }

        center.post(name: .NSManagedObjectContextDidSave, object: nil)

        try await waitFor { loads.count == 2 }
    }

    func testAPurchaseWithNoMerchantNameIsNotTitled() async {
        label(refundTx)
        source.incoming = [refundTx: true]
        source.merchants = [:]
        let provider = await makeProvider()
        XCTAssertTrue(provider.availableMetadata.isEmpty)
    }

    func testOnlyTheActiveWalletsAndNetworksLabelsAreTitled() {
        let wallet = Data(repeating: 0xA1, count: 32)
        func read(_ byte: UInt8, wallet: Data, network: WalletEnvironment.NetworkKind,
                  reason: String = "REFUNDED") -> CardsRelayOrderRead {
            CardsRelayOrderRead(
                txId: Data(repeating: byte, count: 32), orderId: "order", walletId: wallet, network: network,
                status: "rejected", reason: reason, stateReadAt: Date(), cards: [], cardsReceivedAt: nil,
                refundTxId: nil, refundAmount: nil, refundSentAt: nil,
                refundLabel: .init(txId: Data(repeating: byte + 100, count: 32), basis: .fit))
        }
        let titles = CardsRelayRefundMetadataProvider.titles(
            of: [read(1, wallet: wallet, network: .testnet), read(2, wallet: wallet, network: .mainnet),
                 read(3, wallet: Data(repeating: 0xB2, count: 32), network: .testnet),
                 read(4, wallet: wallet, network: .testnet, reason: "CANCELLED")],
            in: CardsRelayCallContext(walletId: wallet, network: .testnet))
        XCTAssertEqual(titles.map(\.purchase), [.transaction(Data(repeating: 1, count: 32))])
    }

    func testASwitchOfNetworkReadsTheLabelsAgain() async throws {
        source.incoming = [refundTx: true]
        let provider = await makeProvider()
        label(refundTx)
        center.post(name: NSNotification.Name.DWCurrentNetworkDidChange, object: nil)
        try await waitFor { provider.availableMetadata[self.refundTx] != nil }
    }

    private func waitFor(_ condition: @escaping () -> Bool) async throws {
        for _ in 0..<200 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("condition not met")
    }
}
