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

@testable import dashpay
import SQLite
import SwiftDashSDK
import SwiftData
import XCTest

/// Every Platform- or identity-source send has exactly one History row: Sent with its recipient when it paid someone
/// else, Internal Transfer when it paid the wallet's own address or identity. The app writes the row before the SDK
/// call and settles it after (`CreditSendLedger.recording`); a sync-derived reading of the same send defers to it.
final class CreditSendHistoryTests: XCTestCase {
    private struct Unrelated: Error {}

    private let walletId = Data(repeating: 0x5A, count: 32)
    private let otherWalletId = Data(repeating: 0x5B, count: 32)
    private let scope = "testnet"
    private let sentAt = Date(timeIntervalSince1970: 1_800_000_000)
    private let coreAddress = "yP8A3cbdxRtLRduy5mXDsBnJtMzHWs6ZXr"
    private let otherCoreAddress = "yXdxAYfK8eJgQmHpUzMaKEBhqwKQWKSezS"
    private let platformAddress = "tdash1krma5z0gmqlwsr8c7n8ac8c3g2xk9ns0ue2k9yh"
    private let identity = "8kSGh4JiXHrswkG5ckapT6zkJ3qrH1V9X2ELYrQo4Jdy"

    private var owner: CreditSendLedger.Owner { .init(walletId: walletId, scope: scope) }

    /// Runs `spend` through the ledger for this test's wallet, or for no wallet.
    @MainActor
    private func record(
        _ send: CreditSend, into dao: CreditSendActivityDAO, hasWallet: Bool = true,
        classify: (Error) -> SendOutcome = SendOutcome.init(error:), spend: () async throws -> Void
    ) async throws {
        let owner = hasWallet ? self.owner : nil
        try await CreditSendLedger.recording(
            send, owner: { owner }, dao: dao, now: { self.sentAt }, classify: classify, spend)
    }

    private func makeDAO(path: String? = nil) throws -> CreditSendActivityDAO {
        let connection = try path.map { try Connection($0) } ?? Connection(.inMemory)
        try AddCreditSendActivityTable().migrateDatabase(connection)
        return CreditSendActivityDAO(connection: { connection }, postWrite: {})
    }

    private func send(
        _ source: CreditSendSource, _ kind: CreditSendDestinationKind, amountCredits: UInt64 = 1_000_000_000
    ) -> CreditSend {
        let destination: String
        switch kind {
        case .core: destination = coreAddress
        case .platform: destination = platformAddress
        case .identity: destination = identity
        }
        return CreditSend(source: source, destinationKind: kind, destination: destination, amountCredits: amountCredits)
    }

    private var everyRoute: [CreditSend] {
        [send(.platform, .core), send(.platform, .platform), send(.platform, .identity),
         send(.identity, .core), send(.identity, .platform), send(.identity, .identity)]
    }

    private func records(_ dao: CreditSendActivityDAO) -> [CreditSendRecord] {
        dao.records(walletId: walletId, scope: scope)
    }

    @discardableResult
    private func insert(
        _ send: CreditSend, _ operationId: String, into dao: CreditSendActivityDAO, walletId: Data? = nil,
        scope: String? = nil, status: CreditSendStatus = .sent, sentAt: Date? = nil
    ) -> Bool {
        dao.insert(send, operationId: operationId, walletId: walletId ?? self.walletId, scope: scope ?? self.scope,
                   status: status, sentAt: sentAt ?? self.sentAt)
    }

    // MARK: - The ledger

    @MainActor
    func testACompletedSendOfEveryRouteRecordsOneSentRow() async throws {
        for route in everyRoute {
            let dao = try makeDAO()
            try await record(route, into: dao) {}
            let records = records(dao)
            XCTAssertEqual(records.count, 1, "\(route)")
            XCTAssertEqual(records.first?.send, route)
            XCTAssertEqual(records.first?.status, .sent)
            XCTAssertEqual(records.first?.sentAt, sentAt)
        }
    }

    @MainActor
    func testTheRowIsWrittenBeforeTheSpendAndReadsPending() async throws {
        let dao = try makeDAO()
        var during: [CreditSendRecord] = []
        try await record(send(.platform, .platform), into: dao) { during = self.records(dao) }
        XCTAssertEqual(during.map(\.status), [.submitting])
        let item = SwiftDashSDKWalletSource.creditSendItems(records: during) { _ in false }.first
        XCTAssertEqual(item?.trailingStatusText, String(localized: "Pending", comment: ""))
    }

    /// A failed spend's row ends by the class `SendOutcome(error:)` gives its error.
    @MainActor
    func testAFailedSpendSettlesByItsOutcomeClass() async throws {
        let lock = HeldAssetLock(fundingTypeRaw: 5, txidWire: Data(repeating: 1, count: 32), vout: 0)
        let table: [(outcome: SendOutcome, statuses: [CreditSendStatus])] = [
            (.sent, [.sent]),
            (.inFlight, [.pending]),
            (.lockHeld(lock), [.pending]),
            (.notSent(.failed), []),
            (.notSent(.balanceChanged), []),
        ]
        for (outcome, statuses) in table {
            let dao = try makeDAO()
            do {
                try await record(send(.identity, .core), into: dao, classify: { _ in outcome }) { throw Unrelated() }
                XCTFail("rethrows")
            } catch is Unrelated {}
            XCTAssertEqual(records(dao).map(\.status), statuses, outcome.logName)
        }
    }

    @MainActor
    func testTheSDKsUnconfirmedErrorsArePendingAndARefusalRemovesTheRow() async throws {
        let unconfirmed: [Error] = [
            SDKError.stateTransitionResultUnconfirmed("test"),
            PlatformWalletError.transactionBroadcastUnconfirmed("test"),
            PlatformWalletError.shieldedSpendUnconfirmed("test"),
        ]
        for error in unconfirmed {
            let dao = try makeDAO()
            do {
                try await record(send(.identity, .identity), into: dao) { throw error }
                XCTFail("rethrows")
            } catch {}
            XCTAssertEqual(records(dao).map(\.status), [.pending], "\(error)")
        }
        let dao = try makeDAO()
        do {
            try await record(send(.platform, .platform), into: dao) {
                throw PlatformAddressSyncCoordinator.SendError.invalidDestination
            }
            XCTFail("rethrows")
        } catch {}
        XCTAssertTrue(records(dao).isEmpty)
    }

    @MainActor
    func testWithoutAWalletNothingIsRecordedAndTheSpendRuns() async throws {
        let dao = try makeDAO()
        var ran = false
        try await record(send(.platform, .platform), into: dao, hasWallet: false) { ran = true }
        XCTAssertTrue(ran)
        XCTAssertTrue(records(dao).isEmpty)
    }

    /// A wipe during the SDK call removes the row; the settle after it writes nothing back.
    @MainActor
    func testAWipeBetweenInsertAndSettleLeavesNoRow() async throws {
        for fails in [false, true] {
            let dao = try makeDAO()
            do {
                try await record(send(.platform, .core), into: dao, classify: { _ in .inFlight }) {
                    dao.delete(walletId: self.walletId, scope: self.scope)
                    if fails { throw Unrelated() }
                }
            } catch is Unrelated {}
            XCTAssertTrue(records(dao).isEmpty, "fails: \(fails)")
        }
    }

    func testAPendingRowStaysPendingAndAProvenRowStaysSent() throws {
        let dao = try makeDAO()
        insert(send(.platform, .platform), "pending", into: dao, status: .submitting)
        XCTAssertTrue(dao.settle(operationId: "pending", as: .pending))
        XCTAssertFalse(dao.settle(operationId: "pending", as: .pending))
        XCTAssertEqual(records(dao).map(\.status), [.pending])

        insert(send(.platform, .platform, amountCredits: 5), "claimed", into: dao, status: .submitting,
               sentAt: sentAt.addingTimeInterval(1))
        XCTAssertNotNil(dao.claimIncrease(walletId: walletId, scope: scope, address: platformAddress,
                                          increaseCredits: 5))
        XCTAssertFalse(dao.settle(operationId: "claimed", as: .pending), "a claimed row is proven")
        XCTAssertFalse(dao.settle(operationId: "claimed", as: .removed), "a claimed row is proven")
        XCTAssertEqual(records(dao).first { $0.operationId == "claimed" }?.status, .sent)
        XCTAssertFalse(dao.settle(operationId: "missing", as: .sent), "no row, nothing written")
    }

    // MARK: - The store

    func testAnOperationIsRecordedOnce() throws {
        let dao = try makeDAO()
        XCTAssertTrue(insert(send(.platform, .core), "op", into: dao))
        XCTAssertFalse(insert(send(.platform, .core), "op", into: dao, status: .pending))
        XCTAssertEqual(records(dao).map(\.status), [.sent])
    }

    func testRecordsSurviveAReopenedStore() throws {
        let path = NSTemporaryDirectory() + "credit-send-\(UUID().uuidString).sqlite"
        defer { try? FileManager.default.removeItem(atPath: path) }
        insert(send(.identity, .platform), "op", into: try makeDAO(path: path), status: .pending)
        let records = records(try makeDAO(path: path))
        XCTAssertEqual(records.map(\.send), [send(.identity, .platform)])
        XCTAssertEqual(records.map(\.status), [.pending])
        XCTAssertEqual(records.first?.sentAt, sentAt)
        XCTAssertEqual(records.first?.send.amountCredits, 1_000_000_000, "stored in credits")
    }

    func testRecordsAreScopedByWalletAndScope() throws {
        let dao = try makeDAO()
        insert(send(.platform, .core), "a", into: dao)
        insert(send(.platform, .core), "b", into: dao, walletId: otherWalletId)
        insert(send(.platform, .core), "c", into: dao, scope: "mainnet")
        insert(send(.platform, .core), "d", into: dao, scope: "devnet-a")
        XCTAssertEqual(records(dao).map(\.operationId), ["a"])
        XCTAssertEqual(dao.records(walletId: walletId, scope: "devnet-a").map(\.operationId), ["d"])
        XCTAssertTrue(dao.records(walletId: walletId, scope: "devnet-b").isEmpty)
    }

    /// The wiper deletes one scope's rows; the wallet's rows on its other scopes stay.
    func testAWipeOfOneScopeKeepsTheOthers() throws {
        let dao = try makeDAO()
        insert(send(.platform, .core), "a", into: dao, scope: "devnet-a")
        insert(send(.platform, .core), "b", into: dao, scope: "devnet-b")
        insert(send(.identity, .core), "c", into: dao, walletId: otherWalletId, scope: "devnet-a")
        dao.delete(walletId: walletId, scope: "devnet-a")
        XCTAssertTrue(dao.records(walletId: walletId, scope: "devnet-a").isEmpty)
        XCTAssertEqual(dao.records(walletId: walletId, scope: "devnet-b").map(\.operationId), ["b"])
        XCTAssertEqual(dao.records(walletId: otherWalletId, scope: "devnet-a").map(\.operationId), ["c"])

        dao.deleteAll()
        XCTAssertTrue(dao.records(walletId: walletId, scope: "devnet-b").isEmpty)
        XCTAssertTrue(dao.records(walletId: otherWalletId, scope: "devnet-a").isEmpty)
    }

    // MARK: - Binding a Core payout

    private func payout(
        _ txidByte: UInt8, valueDuffs: UInt64 = 999_000, address: String? = nil, time: Date? = nil
    ) -> CorePayout {
        CorePayout(
            txid: Data(repeating: txidByte, count: 32),
            outputs: [CorePayoutOutput(address: address ?? coreAddress, valueDuffs: valueDuffs)],
            time: time ?? sentAt.addingTimeInterval(600))
    }

    private func source(of payout: CorePayout, in dao: CreditSendActivityDAO) -> CreditSendSource? {
        dao.withdrawalSource(boundTo: payout, walletId: walletId, scope: scope)
    }

    func testAPayoutBindsItsWithdrawalOnce() throws {
        let dao = try makeDAO()
        insert(send(.platform, .core), "a", into: dao)
        XCTAssertEqual(source(of: payout(1), in: dao), .platform)
        XCTAssertEqual(records(dao).first?.matchedTxid, Data(repeating: 1, count: 32))
        XCTAssertEqual(source(of: payout(1), in: dao), .platform, "the bound payout keeps its answer")
        XCTAssertNil(source(of: payout(2), in: dao), "a second payout finds the withdrawal bound")
    }

    func testTwoWithdrawalsToOneAddressBindOnePayoutEach() throws {
        let dao = try makeDAO()
        insert(send(.platform, .core), "older", into: dao)
        insert(send(.identity, .core), "newer", into: dao, sentAt: sentAt.addingTimeInterval(60))
        XCTAssertEqual(source(of: payout(1), in: dao), .platform, "the oldest binds first")
        let items = SwiftDashSDKWalletSource.creditSendItems(records: records(dao)) { _ in true }
        XCTAssertEqual(items.map(\.send.source), [.identity], "the unbound withdrawal keeps its row")
        XCTAssertEqual(source(of: payout(2), in: dao), .identity)
        XCTAssertTrue(SwiftDashSDKWalletSource.creditSendItems(records: records(dao)) { _ in true }.isEmpty)
    }

    func testAnOlderForeignOrOtherWalletsReceiptIsNotBound() throws {
        let dao = try makeDAO()
        // 10 DASH, so the largest Core fee leaves a lower bound above zero.
        let amountDuffs: UInt64 = 1_000_000_000
        insert(send(.platform, .core, amountCredits: amountDuffs * 1_000), "a", into: dao)
        insert(send(.platform, .platform, amountCredits: amountDuffs * 1_000), "p", into: dao)
        let fits = amountDuffs - 1_000
        let tooOld = sentAt.addingTimeInterval(-CreditSendActivityDAO.payoutTimeSkew - 1)
        XCTAssertNil(source(of: payout(1, valueDuffs: fits, time: tooOld), in: dao), "paid before it was sent")
        XCTAssertNil(source(of: payout(2, valueDuffs: amountDuffs + 1), in: dao), "more than the withdrawal")
        XCTAssertNil(source(of: payout(3, valueDuffs: amountDuffs - CreditSendActivityDAO.maxPayoutCoreFeeDuffs - 1),
                            in: dao), "less than the withdrawal net of the largest Core fee")
        XCTAssertNil(source(of: payout(4, valueDuffs: fits, address: otherCoreAddress), in: dao), "another address")
        XCTAssertNil(dao.withdrawalSource(boundTo: payout(5, valueDuffs: fits), walletId: otherWalletId, scope: scope))
        XCTAssertNil(dao.withdrawalSource(boundTo: payout(6, valueDuffs: fits), walletId: walletId, scope: "mainnet"))
        XCTAssertTrue(records(dao).allSatisfy { $0.matchedTxid == nil })
        XCTAssertEqual(source(of: payout(7, valueDuffs: amountDuffs - CreditSendActivityDAO.maxPayoutCoreFeeDuffs),
                              in: dao), .platform, "the largest Core fee still fits")
    }

    func testARescanKeepsTheBinding() throws {
        let path = NSTemporaryDirectory() + "credit-send-\(UUID().uuidString).sqlite"
        defer { try? FileManager.default.removeItem(atPath: path) }
        let dao = try makeDAO(path: path)
        insert(send(.identity, .core), "a", into: dao)
        insert(send(.platform, .core), "b", into: dao, sentAt: sentAt.addingTimeInterval(60))
        XCTAssertEqual(source(of: payout(1), in: dao), .identity)
        let reopened = try makeDAO(path: path)
        XCTAssertEqual(source(of: payout(1, time: Date(timeIntervalSince1970: 1_900_000_000)), in: reopened), .identity,
                       "the same txid, seen again later, reads the binding")
        XCTAssertNil(records(reopened).first { $0.operationId == "b" }?.matchedTxid, "and binds nothing else")
    }

    func testAnAnswerIsRereadAfterAWrite() throws {
        let dao = try makeDAO()
        XCTAssertNil(source(of: payout(1), in: dao))
        insert(send(.platform, .core), "a", into: dao)
        XCTAssertEqual(source(of: payout(1), in: dao), .platform)
    }

    // MARK: - A synced increase on an own Platform address

    func testAnIncreaseClaimsTheOldestSendItCoversAndReturnsTheRest() throws {
        let dao = try makeDAO()
        insert(send(.platform, .platform, amountCredits: 2_000_000), "big", into: dao, status: .pending)
        insert(send(.identity, .platform, amountCredits: 1_000_000), "small", into: dao, status: .submitting,
               sentAt: sentAt.addingTimeInterval(60))
        XCTAssertNil(dao.claimIncrease(walletId: walletId, scope: scope, address: platformAddress,
                                       increaseCredits: 999_999), "smaller than every unclaimed send")
        XCTAssertNil(dao.claimIncrease(walletId: walletId, scope: scope, address: "tdash1other",
                                       increaseCredits: 5_000_000))
        XCTAssertEqual(dao.claimIncrease(walletId: walletId, scope: scope, address: platformAddress,
                                         increaseCredits: 1_500_000), 500_000, "the only send it covers")
        XCTAssertEqual(records(dao).first { $0.operationId == "small" }?.status, .sent,
                       "a submitting send the increase proves reads sent")
        XCTAssertEqual(dao.claimIncrease(walletId: walletId, scope: scope, address: platformAddress,
                                         increaseCredits: 2_000_000), 0)
        XCTAssertEqual(records(dao).map(\.status), [.sent, .sent])
        XCTAssertNil(dao.claimIncrease(walletId: walletId, scope: scope, address: platformAddress,
                                       increaseCredits: 2_000_000), "a further increase is a payment")
    }

    @MainActor
    func testTheRecorderShowsOnlyWhatAnOwnSendDoesNotExplain() throws {
        // A wallet id of its own: the recorder writes the app's activity store.
        let wallet = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
        let container = try ShieldedWithdrawalHistoryFixture.makeContainer()
        let dao = try makeDAO()
        let networkRaw = Int64(Network.testnet.rawValue)
        func observe(_ balanceCredits: UInt64) {
            PlatformAddressActivityRecorder.observe(
                addresses: [DerivedPlatformAddress(address: platformAddress, accountIndex: 0, addressIndex: 0,
                                                   isUsed: true, balance: balanceCredits)],
                walletId: wallet, network: .testnet, container: container, creditSends: dao)
        }
        let activity = { PlatformAddressActivityDAO.shared.activities(walletId: wallet, networkRaw: networkRaw) }
        observe(0)
        insert(send(.identity, .platform, amountCredits: 1_000_000), "a", into: dao, walletId: wallet,
               scope: Network.testnet.persistenceScope, status: .submitting, sentAt: Date())
        observe(1_000_000)
        XCTAssertTrue(activity().isEmpty, "the send's own row covers it")

        insert(send(.platform, .platform, amountCredits: 1_000_000), "b", into: dao, walletId: wallet,
               scope: Network.testnet.persistenceScope, sentAt: Date())
        observe(2_500_000)
        XCTAssertEqual(activity().map(\.amountDuffs), [500], "the rest of the increase is received")

        observe(4_500_000)
        XCTAssertEqual(activity().map(\.amountDuffs).sorted(), [500, 2_000], "an unrelated increase is received")
    }

    func testOneIncreaseClaimsEverySendItHolds() throws {
        let dao = try makeDAO()
        insert(send(.platform, .platform, amountCredits: 1_000), "a", into: dao, status: .pending)
        insert(send(.identity, .platform, amountCredits: 5_000), "b", into: dao, status: .pending,
               sentAt: sentAt.addingTimeInterval(1))
        insert(send(.platform, .platform, amountCredits: 2_000), "c", into: dao, status: .submitting,
               sentAt: sentAt.addingTimeInterval(2))
        XCTAssertEqual(dao.claimIncrease(walletId: walletId, scope: scope, address: platformAddress,
                                         increaseCredits: 3_500, now: sentAt), 500,
                       "the oldest sends that fit together; one that no longer fits is skipped")
        XCTAssertEqual(records(dao).filter { $0.status == .sent }.map(\.operationId).sorted(), ["a", "c"])
        XCTAssertNil(dao.claimIncrease(walletId: walletId, scope: scope, address: platformAddress,
                                       increaseCredits: 4_999, now: sentAt),
                     "less than the send: part of it was spent before the pass, so it reads as received")
    }

    /// A row claims an increase or binds a payout only within 24 hours of its send.
    func testARowMatchesOnlyWithinADayOfItsSend() throws {
        let dao = try makeDAO()
        insert(send(.platform, .platform, amountCredits: 1_000), "p", into: dao)
        insert(send(.platform, .core), "c", into: dao)
        let late = sentAt.addingTimeInterval(CreditSendActivityDAO.matchWindow + 1)
        XCTAssertNil(dao.claimIncrease(walletId: walletId, scope: scope, address: platformAddress,
                                       increaseCredits: 1_000, now: late))
        XCTAssertNil(source(of: payout(1, time: late), in: dao))
        let inTime = sentAt.addingTimeInterval(CreditSendActivityDAO.matchWindow - 1)
        XCTAssertEqual(dao.claimIncrease(walletId: walletId, scope: scope, address: platformAddress,
                                         increaseCredits: 1_000, now: inTime), 0)
        XCTAssertEqual(source(of: payout(2, time: inTime), in: dao), .platform)
    }

    /// A Platform address is stored, claimed and told own in one form, whatever case it was typed in.
    @MainActor
    func testAnUppercasePlatformAddressIsOneAddress() throws {
        let upper = platformAddress.uppercased()
        let typed = CreditSend(source: .identity, destinationKind: .platform, destination: upper, amountCredits: 1_000)
        XCTAssertEqual(typed.destination, platformAddress)
        XCTAssertEqual(CreditSend(source: .identity, destinationKind: .core, destination: coreAddress,
                                  amountCredits: 1).destination, coreAddress, "Base58 keeps its case")
        let dao = try makeDAO()
        insert(typed, "a", into: dao)
        XCTAssertEqual(records(dao).first?.send.destination, platformAddress)
        XCTAssertEqual(dao.claimIncrease(walletId: walletId, scope: scope, address: upper, increaseCredits: 1_000,
                                         now: sentAt), 0)

        let container = try DashModelContainer.inMemoryWithoutCloudKit()
        container.mainContext.insert(PersistentPlatformAddress(
            address: platformAddress, addressType: 0, addressHash: Data([1]), accountIndex: 0, addressIndex: 0,
            derivationPath: "test", balance: 0, walletId: walletId))
        try container.mainContext.save()
        XCTAssertTrue(SwiftDashSDKWalletSource.isActiveWalletPlatformAddress(
            upper, walletId: walletId, in: container.mainContext))
    }

    /// The top-up from Platform addresses settles its row by the reading the new Send's executor uses: a wallet
    /// removed before the broadcast sent nothing.
    @MainActor
    func testATopUpRemovedBeforeTheBroadcastLeavesNoRow() async throws {
        let table: [(error: Error, statuses: [CreditSendStatus])] = [
            (PlatformWalletError.notFound("removed"), []),
            (PlatformWalletError.notFound(
                "removed", payment: PlatformPaymentClass(delivery: .notSent, isRetryable: true)), []),
            (PlatformWalletError.notFound("removed", payment: .maybeSent), [.pending]),
            (SDKError.stateTransitionResultUnconfirmed("test"), [.pending]),
        ]
        for (error, statuses) in table {
            let dao = try makeDAO()
            do {
                try await record(send(.platform, .identity), into: dao,
                                 classify: IdentityTopUpFromAddresses.outcome(of:)) { throw error }
                XCTFail("rethrows")
            } catch {}
            XCTAssertEqual(records(dao).map(\.status), statuses, "\(error)")
        }
    }

    /// The row belongs to the wallet read before the spend, even when another wallet is active by the time the
    /// spend returns.
    @MainActor
    func testAWalletSwitchDuringTheSpendDoesNotMoveTheRow() async throws {
        let dao = try makeDAO()
        var spending = walletId
        try await CreditSendLedger.recording(
            send(.identity, .identity), owner: { CreditSendLedger.owner(spendingWalletId: spending, network: .testnet) },
            dao: dao, now: { self.sentAt }) { spending = self.otherWalletId }
        XCTAssertEqual(dao.records(walletId: walletId, scope: Network.testnet.persistenceScope).map(\.status), [.sent])
        XCTAssertTrue(dao.records(walletId: otherWalletId, scope: Network.testnet.persistenceScope).isEmpty)
        XCTAssertNil(CreditSendLedger.owner(spendingWalletId: walletId, network: nil), "no network runs")
    }

    // MARK: - History rows

    @MainActor
    private func receipt(amountDuffs: UInt64, in container: ModelContainer) throws -> Transaction {
        let tx = PersistentTransaction(txid: Data((0..<32).map { _ in UInt8.random(in: 0...255) }),
                                       transactionData: Data(), context: 2,
                                       blockHeight: 100, direction: 0, netAmount: Int64(amountDuffs),
                                       firstSeen: UInt64(sentAt.timeIntervalSince1970) + 60)
        let output = PersistentTxo(transaction: tx, vout: 0, amount: amountDuffs, address: coreAddress,
                                   scriptPubKey: Data([0x76]), height: 100)
        tx.outputs = [output]
        container.mainContext.insert(tx)
        container.mainContext.insert(output)
        try container.mainContext.save()
        return Transaction(persistentTransaction: tx)
    }

    private func record(_ send: CreditSend, status: CreditSendStatus = .sent, matchedTxid: Data? = nil)
        -> CreditSendRecord {
        CreditSendRecord(id: 7, operationId: "op", walletId: walletId, scope: scope, send: send,
                         status: status, sentAt: sentAt, matchedTxid: matchedTxid)
    }

    func testASendToSomeoneElseReadsSentAndNamesTheRecipient() {
        for route in everyRoute {
            let items = SwiftDashSDKWalletSource.creditSendItems(records: [record(route)]) { _ in false }
            XCTAssertEqual(items.count, 1)
            let item = items[0]
            XCTAssertEqual(item.title, String(localized: "Sent", comment: ""))
            XCTAssertEqual(item.detailsText, ShieldedActivityItem.shortAddress(route.destination))
            XCTAssertEqual(item.destinationName, route.destination)
            XCTAssertEqual(item.signedDashAmount, -1_000_000, "credits shown as duffs")
            XCTAssertEqual(item.secondarySymbol, "arrow.up")
            XCTAssertNil(item.trailingStatusText)
        }
    }

    func testASendToTheWalletsOwnAccountReadsInternalTransfer() {
        for route in everyRoute {
            let item = SwiftDashSDKWalletSource.creditSendItems(records: [record(route)]) { _ in true }.first
            XCTAssertEqual(item?.title, String(localized: "Internal Transfer", comment: ""))
            XCTAssertNil(item?.detailsText)
            XCTAssertEqual(item?.signedDashAmount, 1_000_000, "own funds moved: no sign")
            XCTAssertNotEqual(item?.secondarySymbol, "arrow.up")
        }
    }

    func testPendingAndSubmittingSendsSayPending() {
        for status in [CreditSendStatus.pending, .submitting] {
            let item = SwiftDashSDKWalletSource.creditSendItems(
                records: [record(send(.identity, .identity), status: status)]) { _ in false }.first
            XCTAssertEqual(item?.trailingStatusText, String(localized: "Pending", comment: ""))
        }
    }

    func testTheSourceIsNamed() {
        let platform = CreditSendActivityItem(record: record(send(.platform, .core)), isOwnDestination: false)
        let identity = CreditSendActivityItem(record: record(send(.identity, .core)), isOwnDestination: false)
        XCTAssertEqual(platform.sourceSymbol, "creditcard.fill")
        XCTAssertEqual(identity.sourceSymbol, "person.crop.circle.fill")
        XCTAssertNotEqual(platform.sourceName, identity.sourceName)
    }

    func testABoundWithdrawalGivesWayToItsCorePayout() {
        for source in [CreditSendSource.platform, .identity] {
            let bound = SwiftDashSDKWalletSource.creditSendItems(
                records: [record(send(source, .core), matchedTxid: Data(repeating: 1, count: 32))]) { _ in true }
            XCTAssertTrue(bound.isEmpty, "the payout is the send's one row")
            let unbound = SwiftDashSDKWalletSource.creditSendItems(
                records: [record(send(source, .core), status: .pending)]) { _ in true }
            XCTAssertEqual(unbound.count, 1, "until a payout is bound the record is the row")
        }
    }

    /// The payout of a recorded withdrawal reads as an Internal Transfer from its source, not as a Received; a
    /// receipt that binds no withdrawal stays Received.
    @MainActor
    func testThePayoutReadsAsAnInternalTransfer() throws {
        let network = WalletEnvironment.networkKind
        let scope = try XCTUnwrap(WalletEnvironment.network).persistenceScope
        let previous = WalletEnvironment.activeWalletId(for: network)
        let wallet = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
        WalletEnvironment.setActiveWalletId(wallet, for: network)
        defer {
            CreditSendActivityDAO.shared.delete(walletId: wallet, scope: scope)
            WalletEnvironment.setActiveWalletId(previous, for: network)
        }
        let container = try ShieldedWithdrawalHistoryFixture.makeContainer()
        let payout = try receipt(amountDuffs: 999_000, in: container)
        XCTAssertNil(payout.internalTransferRoute)
        XCTAssertEqual(payout.stateTitle, String(localized: "Received", comment: ""))

        CreditSendActivityDAO.shared.insert(
            send(.identity, .core), operationId: UUID().uuidString, walletId: wallet, scope: scope, status: .sent,
            sentAt: sentAt)
        let foreign = try receipt(amountDuffs: 2_000_000, in: container)
        XCTAssertNil(foreign.creditWithdrawalSource, "more than the withdrawal paid")
        XCTAssertEqual(foreign.stateTitle, String(localized: "Received", comment: ""))
        XCTAssertEqual(payout.creditWithdrawalSource, .identity)
        XCTAssertEqual(payout.internalTransferRoute, .identityToCore)
        XCTAssertEqual(payout.stateTitle, String(localized: "Internal Transfer", comment: ""))
        XCTAssertEqual(HomeTransactionRoute.symbols(of: payout)?.source, "person.crop.circle.fill")
    }

    // MARK: - Coverage

    /// The SDK calls that spend Platform-address or identity credits are made only inside the recording wrappers, so
    /// every one of them writes a History row. `DWIdentityRegistrationCoordinator`'s top-ups from Platform addresses
    /// are not recorded, by decision.
    func testTheCreditSpendsAreCalledOnlyFromTheRecordingWrappers() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("DashWallet/Sources")
        let calls: [(pattern: String, allowed: [String: Int])] = [
            (#"addressWallet\.transfer\("#, ["PlatformAddressSyncCoordinator.swift": 1]),
            (#"addressWallet\.withdraw\("#, ["PlatformAddressSyncCoordinator.swift": 1]),
            (#"\.topUpIdentityFromAddresses\("#,
             ["SDKIdentityProfileSheet.swift": 1, "DWIdentityRegistrationCoordinator.swift": 1]),
            (#"\.withdrawCredits\("#, ["IdentityWithdrawViewModel.swift": 1]),
            (#"\.transferCreditsToAddresses\("#, ["IdentityWithdrawViewModel.swift": 1]),
            (#"\.transferCredits\("#, ["IdentityWithdrawViewModel.swift": 1]),
        ]
        var found: [String: [String: Int]] = [:]
        let files = try XCTUnwrap(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil))
        for case let file as URL in files where file.pathExtension == "swift" {
            let code = try String(contentsOf: file, encoding: .utf8)
                .components(separatedBy: "\n")
                .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
                .joined(separator: "\n")
            for (pattern, _) in calls {
                let count = try NSRegularExpression(pattern: pattern)
                    .numberOfMatches(in: code, range: NSRange(code.startIndex..., in: code))
                if count > 0 { found[pattern, default: [:]][file.lastPathComponent] = count }
            }
        }
        for (pattern, allowed) in calls {
            XCTAssertEqual(found[pattern] ?? [:], allowed, pattern)
        }
    }
}
