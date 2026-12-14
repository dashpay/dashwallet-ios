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

/// A Platform- or identity-source send that leaves the spending wallet has one History row: Sent with its recipient,
/// or Internal Transfer for the wallet's own identity. The app writes the row before the SDK call and settles it after
/// (`CreditSendLedger.recording`). A send to the spending wallet's own Platform or Core address writes no row: its
/// arrival is the row (dashpay/dashwallet-ios#1688).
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
            send, owner: { owner }, isWalletPresent: { true }, dao: dao, now: { self.sentAt }, classify: classify,
            spend)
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
                   status: status, sentAt: sentAt ?? self.sentAt, isWalletPresent: { true })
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
        let item = during.first.map(CreditSendActivityItem.init(record:))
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
                    try dao.delete(walletId: self.walletId, scope: self.scope)
                    if fails { throw Unrelated() }
                }
            } catch is Unrelated {}
            XCTAssertTrue(records(dao).isEmpty, "fails: \(fails)")
        }
    }

    func testSettlingEndsTheRowAndAMissingRowWritesNothing() throws {
        let dao = try makeDAO()
        insert(send(.platform, .platform), "pending", into: dao, status: .submitting)
        XCTAssertTrue(dao.settle(operationId: "pending", as: .pending))
        XCTAssertEqual(records(dao).map(\.status), [.pending])
        insert(send(.platform, .core), "removed", into: dao, status: .submitting)
        XCTAssertTrue(dao.settle(operationId: "removed", as: .removed))
        XCTAssertEqual(records(dao).map(\.operationId), ["pending"])
        XCTAssertFalse(dao.settle(operationId: "missing", as: .sent), "no row, nothing written")
        XCTAssertTrue(records(dao).allSatisfy { $0.operationId != "missing" })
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
        try dao.delete(walletId: walletId, scope: "devnet-a")
        XCTAssertTrue(dao.records(walletId: walletId, scope: "devnet-a").isEmpty)
        XCTAssertEqual(dao.records(walletId: walletId, scope: "devnet-b").map(\.operationId), ["b"])
        XCTAssertEqual(dao.records(walletId: otherWalletId, scope: "devnet-a").map(\.operationId), ["c"])

        try dao.deleteAll()
        XCTAssertTrue(dao.records(walletId: walletId, scope: "devnet-b").isEmpty)
        XCTAssertTrue(dao.records(walletId: otherWalletId, scope: "devnet-a").isEmpty)
    }

    // MARK: - Address form

    /// A Platform address is stored and told own in one form, whatever case it was typed in.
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

        let container = try DashModelContainer.inMemoryWithoutCloudKit()
        container.mainContext.insert(PersistentPlatformAddress(
            address: platformAddress, addressType: 0, addressHash: Data([1]), accountIndex: 0, addressIndex: 0,
            derivationPath: "test", balance: 0, walletId: walletId))
        try container.mainContext.save()
        XCTAssertEqual(SwiftDashSDKWalletSource.isPlatformAddress(
            upper, ofWallet: walletId, in: container.mainContext), true)
    }

    // MARK: - Recording sites

    private let ownPlatformAddress = "tdash1qqownplatformaddressfixture0000000000000"
    private let ownCoreAddress = "yOwnCoreAddressFixture000000000000"

    /// A store holding the spending wallet's own Platform and Core address, and the ledger context over it.
    @MainActor
    private func siteContext(dao: CreditSendActivityDAO) throws -> (CreditSendLedger.Context, ModelContainer) {
        let container = try ShieldedWithdrawalHistoryFixture.makeContainer()
        // Another wallet on the device, which owns none of the addresses below.
        container.mainContext.insert(PersistentWallet(walletId: otherWalletId))
        let wallet = PersistentWallet(walletId: walletId)
        let account = PersistentAccount(wallet: wallet, accountType: 0, accountIndex: 0, accountTypeName: "BIP44")
        let core = PersistentCoreAddress(address: ownCoreAddress, poolTypeTag: 0, addressIndex: 0, derivationPath: "t")
        core.account = account
        wallet.accounts = [account]
        account.coreAddresses = [core]
        container.mainContext.insert(wallet)
        container.mainContext.insert(account)
        container.mainContext.insert(core)
        container.mainContext.insert(PersistentPlatformAddress(
            address: ownPlatformAddress, addressType: 0, addressHash: Data([1]), accountIndex: 0, addressIndex: 0,
            derivationPath: "t", balance: 0, walletId: walletId))
        try container.mainContext.save()
        let context = CreditSendLedger.Context(
            network: .testnet, modelContainer: container, dao: dao, now: { self.sentAt })
        return (context, container)
    }

    /// One recording site: runs it for `walletId` with `spend` and the destination `destination`.
    private struct Site {
        let name: String
        let source: CreditSendSource
        let kind: CreditSendDestinationKind
        let ownDestination: String?
        let run: @MainActor (
            _ walletId: Data, _ destination: String, _ owner: CreditSendDestinationOwner,
            _ context: CreditSendLedger.Context, _ spend: () async throws -> Void
        ) async throws -> Void

        /// Runs the site with a destination the caller does not know the owner of.
        @MainActor
        func callAsFunction(
            _ walletId: Data, _ destination: String, _ context: CreditSendLedger.Context,
            _ spend: () async throws -> Void
        ) async throws {
            try await run(walletId, destination, .unknownToSite, context, spend)
        }
    }

    @MainActor
    private var sites: [Site] {
        [
            Site(name: "Platform transfer", source: .platform, kind: .platform, ownDestination: ownPlatformAddress) {
                try await PlatformAddressSyncCoordinator.recordingTransfer(
                    destination: $1, amountCredits: 1_000, spendingWalletId: $0, destinationOwner: $2, ledger: $3, $4)
            },
            Site(name: "Platform withdrawal", source: .platform, kind: .core, ownDestination: ownCoreAddress) {
                try await PlatformAddressSyncCoordinator.recordingWithdrawal(
                    coreAddress: $1, amountCredits: 1_000, spendingWalletId: $0, destinationOwner: $2, ledger: $3, $4)
            },
            Site(name: "identity withdrawal", source: .identity, kind: .core, ownDestination: ownCoreAddress) {
                try await IdentityCreditSpend.withdraw(
                    spendingWalletId: $0, amountCredits: 1_000, toCoreAddress: $1, destinationOwner: $2, ledger: $3,
                    $4)
            },
            Site(name: "identity → Platform", source: .identity, kind: .platform, ownDestination: ownPlatformAddress) {
                try await IdentityCreditSpend.transfer(
                    spendingWalletId: $0, amountCredits: 1_000, toPlatformAddress: $1, destinationOwner: $2,
                    ledger: $3, $4)
            },
            Site(name: "identity → identity", source: .identity, kind: .identity, ownDestination: nil) {
                try await IdentityCreditSpend.transfer(
                    spendingWalletId: $0, amountCredits: 1_000, toIdentityId: ScriptAddressCodec.base58Decode($1)!,
                    destinationOwner: $2, ledger: $3, $4)
            },
            Site(name: "identity top-up", source: .platform, kind: .identity, ownDestination: nil) {
                walletId, id, owner, ctx, spend in
                _ = try await IdentityTopUpFromAddresses.recordedTopUp(
                    spendingWalletId: walletId, identityId: ScriptAddressCodec.base58Decode(id)!, amountCredits: 1_000,
                    destinationOwner: owner, ledger: ctx) { try await spend(); return 0 }
            },
        ]
    }

    private func foreignDestination(_ kind: CreditSendDestinationKind) -> String {
        switch kind {
        case .core: return coreAddress
        case .platform: return platformAddress
        case .identity: return identity
        }
    }

    /// Each site records a send that leaves the wallet, for the wallet that spends, as the send it made.
    @MainActor
    func testEverySiteRecordsAForeignSendForTheSpendingWallet() async throws {
        for site in sites {
            let dao = try makeDAO()
            let (context, _) = try siteContext(dao: dao)
            var ran = false
            try await site(walletId, foreignDestination(site.kind), context) { ran = true }
            XCTAssertTrue(ran, site.name)
            let rows = dao.records(walletId: walletId, scope: Network.testnet.persistenceScope)
            XCTAssertEqual(rows.map(\.send), [CreditSend(
                source: site.source, destinationKind: site.kind, destination: foreignDestination(site.kind),
                amountCredits: 1_000)], site.name)
            XCTAssertEqual(rows.map(\.status), [.sent], site.name)
            XCTAssertTrue(dao.records(walletId: otherWalletId, scope: Network.testnet.persistenceScope).isEmpty)
        }
    }

    /// A send to the spending wallet's own Platform or Core address writes no row; its arrival is the row (#1688).
    /// The same address owned by another wallet is someone else's.
    @MainActor
    func testEverySiteWritesNoRowForAnOwnAddress() async throws {
        for site in sites {
            guard let own = site.ownDestination else { continue }
            for typed in [own, own.uppercased()] where site.kind == .platform || typed == own {
                let dao = try makeDAO()
                let (context, _) = try siteContext(dao: dao)
                var ran = false
                try await site(walletId, typed, context) { ran = true }
                XCTAssertTrue(ran, site.name)
                XCTAssertTrue(dao.records(walletId: walletId, scope: Network.testnet.persistenceScope).isEmpty,
                              "\(site.name) \(typed)")
            }
            let dao = try makeDAO()
            let (context, _) = try siteContext(dao: dao)
            try await site(otherWalletId, own, context) {}
            XCTAssertEqual(dao.records(walletId: otherWalletId, scope: Network.testnet.persistenceScope).count, 1,
                           "\(site.name): another wallet's address")
        }
    }

    /// A store that cannot be read is unknown, not absent: the send is recorded (as someone else's, its owner unknown
    /// too).
    @MainActor
    func testAnUnknownStoreReadStillRecords() async throws {
        XCTAssertNil(CreditSendLedger.isWallet(walletId, in: nil))
        for site in sites {
            let dao = try makeDAO()
            let context = CreditSendLedger.Context(network: .testnet, modelContainer: nil, dao: dao, now: { self.sentAt })
            try await site(walletId, foreignDestination(site.kind), context) {}
            XCTAssertEqual(dao.records(walletId: walletId, scope: Network.testnet.persistenceScope)
                .map(\.isOwnDestination), [false], site.name)
        }
    }

    // MARK: - Removal

    @MainActor
    private func removeWallet(_ id: Data, from container: ModelContainer) throws {
        for wallet in try container.mainContext.fetch(FetchDescriptor<PersistentWallet>()) where wallet.walletId == id {
            container.mainContext.delete(wallet)
        }
        try container.mainContext.save()
    }

    /// A send that captured its wallet before the removal writes nothing after it, at every site: not while the
    /// removal runs, not once the wallet is gone; a removal during the send's call deletes its row and the settle
    /// writes nothing back.
    @MainActor
    func testASendAcrossRemovalLeavesNoRowAtEverySite() async throws {
        let scope = Network.testnet.persistenceScope
        for site in sites {
            // Removal under way when the send starts.
            var dao = try makeDAO()
            var (context, container) = try siteContext(dao: dao)
            dao.beginRemoval(walletId: walletId, scope: scope)
            try await site(walletId, foreignDestination(site.kind), context) {}
            XCTAssertTrue(dao.records(walletId: walletId, scope: scope).isEmpty, "\(site.name): during removal")
            try removeWallet(walletId, from: container)
            try dao.delete(walletId: walletId, scope: scope)
            dao.endRemoval(walletId: walletId, scope: scope)
            try await site(walletId, foreignDestination(site.kind), context) {}
            XCTAssertTrue(dao.records(walletId: walletId, scope: scope).isEmpty, "\(site.name): after removal")

            // Removal during the send's call.
            dao = try makeDAO()
            (context, container) = try siteContext(dao: dao)
            let removingDAO = dao
            let removingContainer = container
            try await site(walletId, foreignDestination(site.kind), context) {
                try SwiftDashSDKWalletWiper.deleteWalletFromSDK(
                    self.walletId, deleteWallet: { try self.removeWallet($0, from: removingContainer) },
                    clearAppState: { _ in }, scope: scope, creditSends: removingDAO)
            }
            XCTAssertTrue(dao.records(walletId: walletId, scope: scope).isEmpty, "\(site.name): removed meanwhile")
        }
    }

    /// A removal that does not happen (its deletion failed) lifts the fence, and a wallet switch, which removes
    /// nothing, never fences: the wallet's sends are written.
    @MainActor
    func testAWalletThatStaysKeepsWriting() async throws {
        let scope = Network.testnet.persistenceScope
        for site in sites {
            let dao = try makeDAO()
            let (context, _) = try siteContext(dao: dao)
            dao.beginRemoval(walletId: walletId, scope: scope)
            dao.cancelRemoval(walletId: walletId, scope: scope)
            try await site(walletId, foreignDestination(site.kind), context) {}
            // The other wallet spends while this one is active elsewhere: nothing was removed.
            try await site(otherWalletId, foreignDestination(site.kind), context) {}
            XCTAssertEqual(dao.records(walletId: walletId, scope: scope).count, 1, site.name)
            XCTAssertEqual(dao.records(walletId: otherWalletId, scope: scope).count, 1, site.name)
        }
    }

    /// The full wipe fences every wallet: once their rows and the wallets are gone, no wallet's send is written.
    @MainActor
    func testAFullWipeFencesEveryWallet() async throws {
        let scope = Network.testnet.persistenceScope
        let dao = try makeDAO()
        let (context, container) = try siteContext(dao: dao)
        for id in [walletId, otherWalletId] { dao.beginRemoval(walletId: id, scope: scope) }
        try dao.deleteAll()
        for id in [walletId, otherWalletId] {
            try removeWallet(id, from: container)
            dao.endRemoval(walletId: id, scope: scope)
        }
        for site in sites {
            for id in [walletId, otherWalletId] {
                try await site(id, foreignDestination(site.kind), context) {}
                XCTAssertTrue(dao.records(walletId: id, scope: scope).isEmpty, site.name)
            }
        }
    }

    /// Makes every delete from the ledger fail, as a failing disk would; `allow` undoes it.
    private func failDeletes(_ connection: Connection) throws {
        try connection.run("""
            CREATE TRIGGER fail_delete BEFORE DELETE ON credit_send_activity BEGIN SELECT RAISE(ABORT, 'test'); END
            """)
    }

    private func allowDeletes(_ connection: Connection) throws {
        try connection.run("DROP TRIGGER fail_delete")
    }

    /// A removal that fails keeps every row; one that succeeds leaves none; a row delete that fails after the wallet
    /// was deleted does not fail the removal, and the rows, their wallet proven absent, are swept on the next read.
    @MainActor
    func testTheWiperErasesTheRowsOnlyWithTheWallet() throws {
        let connection = try Connection(.inMemory)
        try AddCreditSendActivityTable().migrateDatabase(connection)
        let dao = CreditSendActivityDAO(connection: { connection }, postWrite: {})
        let wallet = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
        func remove(deleteWallet: @escaping @MainActor (Data) throws -> Void) throws {
            try SwiftDashSDKWalletWiper.deleteWalletFromSDK(
                wallet, deleteWallet: deleteWallet, clearAppState: { _ in }, scope: scope, creditSends: dao)
        }

        insert(send(.platform, .core), "a", into: dao, walletId: wallet)
        XCTAssertThrowsError(try remove { _ in throw Unrelated() })
        XCTAssertEqual(dao.records(walletId: wallet, scope: scope).map(\.operationId), ["a"], "a failed removal keeps them")
        XCTAssertTrue(insert(send(.platform, .core), "b", into: dao, walletId: wallet), "and lifts the fence")

        try failDeletes(connection)
        XCTAssertNoThrow(try remove { _ in }, "the wallet is deleted; the failed row delete is logged")
        XCTAssertEqual(dao.records(walletId: wallet, scope: scope).count, 2)
        try allowDeletes(connection)
        XCTAssertEqual(try dao.sweepOrphans(scope: scope) { $0 == wallet ? nil : true }, 0, "unknown keeps them")
        XCTAssertEqual(try dao.sweepOrphans(scope: scope) { $0 == wallet ? false : true }, 1)
        XCTAssertTrue(dao.records(walletId: wallet, scope: scope).isEmpty, "the orphans are swept")

        insert(send(.platform, .core), "c", into: dao, walletId: wallet)
        try remove { _ in }
        XCTAssertTrue(dao.records(walletId: wallet, scope: scope).isEmpty, "a removal leaves no row")
    }

    /// The full wipe's erase fails the wipe and keeps every row when the delete fails, and leaves none when it works.
    func testTheWipesEraseFailsAndKeepsTheRowsWhenTheDeleteFails() throws {
        let connection = try Connection(.inMemory)
        try AddCreditSendActivityTable().migrateDatabase(connection)
        let dao = CreditSendActivityDAO(connection: { connection }, postWrite: {})
        insert(send(.platform, .core), "a", into: dao)
        insert(send(.identity, .core), "b", into: dao, walletId: otherWalletId)
        try failDeletes(connection)
        XCTAssertFalse(SwiftDashSDKWalletWiper.eraseCreditSendHistory(dao))
        XCTAssertEqual(records(dao).count + dao.records(walletId: otherWalletId, scope: scope).count, 2)
        try allowDeletes(connection)
        XCTAssertTrue(SwiftDashSDKWalletWiper.eraseCreditSendHistory(dao))
        XCTAssertTrue(records(dao).isEmpty)
        XCTAssertTrue(dao.records(walletId: otherWalletId, scope: scope).isEmpty)
    }

    /// History's read sweeps the rows of a wallet the store proves gone, and keeps a present one's.
    @MainActor
    func testTheSweepUsesTheStoresAnswer() async throws {
        let dao = try makeDAO()
        let (_, container) = try siteContext(dao: dao)
        let gone = Data(repeating: 0x7E, count: 32)
        insert(send(.platform, .core), "kept", into: dao, scope: Network.testnet.persistenceScope)
        insert(send(.platform, .core), "orphan", into: dao, walletId: gone, scope: Network.testnet.persistenceScope)
        try dao.sweepOrphans(scope: Network.testnet.persistenceScope) { CreditSendLedger.isWallet($0, in: container) }
        XCTAssertEqual(dao.records(walletId: walletId, scope: Network.testnet.persistenceScope).count, 1)
        XCTAssertTrue(dao.records(walletId: gone, scope: Network.testnet.persistenceScope).isEmpty)
    }

    /// Each site settles a failure by its classifier: the top-up from Platform addresses reads a wallet removed before
    /// the broadcast as not sent (`IdentityTopUpFromAddresses.outcome(of:)`); the others follow `SendOutcome(error:)`.
    @MainActor
    func testEverySiteSettlesAFailureByItsClassifier() async throws {
        let removedBeforeSend = PlatformWalletError.notFound("removed")
        XCTAssertNotEqual(CreditSendLedger.settlement(for: SendOutcome(error: removedBeforeSend)), .removed,
                          "the two classifiers differ on this error")
        for site in sites {
            for (error, statuses) in [
                (PlatformAddressSyncCoordinator.SendError.invalidDestination as Error, [CreditSendStatus]()),
                (SDKError.stateTransitionResultUnconfirmed("test"), [.pending]),
                (removedBeforeSend, site.name == "identity top-up" ? [] : [.pending]),
            ] {
                let dao = try makeDAO()
                let (context, _) = try siteContext(dao: dao)
                do {
                    try await site(walletId, foreignDestination(site.kind), context) { throw error }
                    XCTFail("rethrows")
                } catch {}
                XCTAssertEqual(dao.records(walletId: walletId, scope: Network.testnet.persistenceScope).map(\.status),
                               statuses, "\(site.name) \(error)")
            }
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
            isWalletPresent: { true }, dao: dao, now: { self.sentAt }) { spending = self.otherWalletId }
        XCTAssertEqual(dao.records(walletId: walletId, scope: Network.testnet.persistenceScope).map(\.status), [.sent])
        XCTAssertTrue(dao.records(walletId: otherWalletId, scope: Network.testnet.persistenceScope).isEmpty)
        XCTAssertNil(CreditSendLedger.owner(spendingWalletId: walletId, network: nil), "no network runs")
    }

    /// A site that built the destination from the spending wallet's own addresses says so, and the ledger takes
    /// that answer over a store that may not hold the address yet: no row for an own address; an own identity is
    /// recorded as an Internal Transfer.
    @MainActor
    func testACallersOwnDestinationReachesTheChokePoint() async throws {
        for site in sites {
            let dao = try makeDAO()
            let (context, _) = try siteContext(dao: dao)
            // Not in the store: only the caller knows it is own.
            try await site.run(walletId, foreignDestination(site.kind), .spendingWallet(walletId), context) {}
            let rows = dao.records(walletId: walletId, scope: Network.testnet.persistenceScope)
            switch site.kind {
            case .platform, .core: XCTAssertTrue(rows.isEmpty, site.name)
            case .identity: XCTAssertEqual(rows.map(\.isOwnDestination), [true], site.name)
            }
        }
    }

    /// A hint read for another wallet than the one that spends is not taken: the ledger reads the spending wallet's
    /// store instead.
    @MainActor
    func testAHintForAnotherWalletFallsBackToTheStore() async throws {
        for site in sites {
            let dao = try makeDAO()
            let (context, _) = try siteContext(dao: dao)
            try await site.run(walletId, foreignDestination(site.kind), .spendingWallet(otherWalletId), context) {}
            XCTAssertEqual(dao.records(walletId: walletId, scope: Network.testnet.persistenceScope)
                .map(\.isOwnDestination), [false], "\(site.name): not in the store, so someone else's")
            guard let own = site.ownDestination else { continue }
            let ownDAO = try makeDAO()
            let (ownContext, _) = try siteContext(dao: ownDAO)
            try await site.run(walletId, own, .spendingWallet(otherWalletId), ownContext) {}
            XCTAssertTrue(ownDAO.records(walletId: walletId, scope: Network.testnet.persistenceScope).isEmpty,
                          "\(site.name): the store says own")
        }
    }

    /// A site whose screen named the destination someone else's is followed, even when the store says own: the row
    /// agrees with what the user confirmed.
    @MainActor
    func testASitesForeignReadingIsFollowed() async throws {
        for site in sites where site.kind == .identity {
            let dao = try makeDAO()
            let (context, container) = try siteContext(dao: dao)
            let identityId = try XCTUnwrap(ScriptAddressCodec.base58Decode(identity))
            let wallet = try XCTUnwrap(container.mainContext.fetch(FetchDescriptor<PersistentWallet>()).first { $0.walletId == walletId })
            let ownIdentity = PersistentIdentity(identityId: identityId, network: .testnet)
            ownIdentity.wallet = wallet
            container.mainContext.insert(ownIdentity)
            try container.mainContext.save()
            try await site.run(walletId, identity, .someoneElse, context) {}
            XCTAssertEqual(dao.records(walletId: walletId, scope: Network.testnet.persistenceScope)
                .map(\.isOwnDestination), [false], site.name)
        }
    }

    /// The ledger decides once whose an identity is, from the spending wallet's store, and stores it: History reads
    /// that answer (`CreditSendActivityItem(record:)`) and decides nothing again.
    @MainActor
    func testTheLedgerStoresWhoseTheIdentityIs() async throws {
        for site in sites where site.kind == .identity {
            let dao = try makeDAO()
            let (context, container) = try siteContext(dao: dao)
            let identityId = try XCTUnwrap(ScriptAddressCodec.base58Decode(identity))
            let wallet = try XCTUnwrap(container.mainContext.fetch(FetchDescriptor<PersistentWallet>()).first { $0.walletId == walletId })
            let ownIdentity = PersistentIdentity(identityId: identityId, network: .testnet)
            ownIdentity.wallet = wallet
            container.mainContext.insert(ownIdentity)
            try container.mainContext.save()
            try await site(walletId, identity, context) {}
            try await site(otherWalletId, identity, context) {}
            let own = dao.records(walletId: walletId, scope: Network.testnet.persistenceScope)
            let other = dao.records(walletId: otherWalletId, scope: Network.testnet.persistenceScope)
            XCTAssertEqual(own.map(\.isOwnDestination), [true], site.name)
            XCTAssertEqual(other.map(\.isOwnDestination), [false], "\(site.name): another wallet's identity")
            XCTAssertEqual(own.map { CreditSendActivityItem(record: $0).title },
                           [String(localized: "Internal Transfer", comment: "")])
        }
    }

    // MARK: - History rows

    private func record(_ send: CreditSend, own: Bool = false, status: CreditSendStatus = .sent) -> CreditSendRecord {
        CreditSendRecord(id: 7, operationId: "op", walletId: walletId, scope: scope, send: send,
                         isOwnDestination: own, status: status, sentAt: sentAt)
    }

    func testASendToSomeoneElseReadsSentAndNamesTheRecipient() {
        for route in everyRoute {
            let item = CreditSendActivityItem(record: record(route))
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
            let item: CreditSendActivityItem? = CreditSendActivityItem(record: record(route, own: true))
            XCTAssertEqual(item?.title, String(localized: "Internal Transfer", comment: ""))
            XCTAssertNil(item?.detailsText)
            XCTAssertEqual(item?.signedDashAmount, 1_000_000, "own funds moved: no sign")
            XCTAssertNotEqual(item?.secondarySymbol, "arrow.up")
        }
    }

    func testPendingAndSubmittingSendsSayPending() {
        for status in [CreditSendStatus.pending, .submitting] {
            let item: CreditSendActivityItem? = CreditSendActivityItem(record: record(send(.identity, .identity), status: status))
            XCTAssertEqual(item?.trailingStatusText, String(localized: "Pending", comment: ""))
        }
    }

    func testTheSourceIsNamed() {
        let platform = CreditSendActivityItem(record: record(send(.platform, .core)))
        let identity = CreditSendActivityItem(record: record(send(.identity, .core)))
        XCTAssertEqual(platform.sourceSymbol, "creditcard.fill")
        XCTAssertEqual(identity.sourceSymbol, "person.crop.circle.fill")
        XCTAssertNotEqual(platform.sourceName, identity.sourceName)
    }

    // MARK: - Own-destination hints

    /// Every site that tells the ledger a destination is a wallet's own passes the id of the wallet its address or
    /// identity was read for, read in the same step: the receive address with its wallet (Internal Transfer's and the
    /// identity withdrawal's Transparent target), the Platform snapshot with the wallet it was read for (the identity
    /// withdrawal's Platform target), the wallet the Top Up sheet proved manages the identity (Platform and Shielded
    /// routes) and Send's read of the Current identity (the new Send). No other site passes one.
    func testEveryOwnDestinationHintCarriesTheWalletItWasReadFor() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("DashWallet/Sources")
        func code(_ file: String) throws -> String {
            try String(contentsOf: root.appendingPathComponent(file), encoding: .utf8)
        }
        let expected: [(file: String, hints: [String], reads: [String])] = [
            ("UI/Payments/InternalTransfer/Shielded/ShieldedTransferCoordinator.swift",
             [".spendingWallet(own.walletId)"],
             ["let own = SwiftDashSDKReceiveAddressReader.receiveDestination()", "coreAddress = own.address"]),
            ("UI/Payments/InternalTransfer/IdentityWithdrawViewModel.swift",
             [".spendingWallet(own.walletId)", ".spendingWallet(addressesWalletId)"],
             ["let own = SwiftDashSDKReceiveAddressReader.receiveDestination()", "toCoreAddress: own.address",
              "guard let destination = coordinator.derivedAddresses.nextReceiveAddress?.address,\n"
                + "            let addressesWalletId = coordinator.derivedAddressesWalletId,"]),
            ("UI/DashPay/Profile/SDKIdentityProfileSheet.swift",
             [".spendingWallet(wallet.walletId)", ".spendingWallet(wallet.walletId)"],
             ["try IdentityCreditsTopUp.requireActiveWallet(wallet, manages: identityId)",
              "try Self.requireActiveWallet(wallet, manages: identityId)"]),
            ("UI/Payments/ExternalSend/Send/SendAmountViewModel.swift",
             [".spendingWallet($0)"],
             ["ownIdentityWalletId: pairFacts.ownIdentityWalletId"]),
        ]
        var found: [String: Int] = [:]
        let files = try XCTUnwrap(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil))
        for case let file as URL in files where file.pathExtension == "swift" {
            let text = try String(contentsOf: file, encoding: .utf8)
            let count = text.components(separatedBy: ".spendingWallet(").count - 1
            if count > 0 { found[file.lastPathComponent] = count }
        }
        found["CreditSendActivityStore.swift"] = nil // the choke point that reads the hint
        XCTAssertEqual(found, Dictionary(uniqueKeysWithValues: expected.map {
            (URL(fileURLWithPath: $0.file).lastPathComponent, $0.hints.count) }))
        for (file, hints, reads) in expected {
            let text = try code(file)
            for hint in hints { XCTAssertTrue(text.contains(hint), "\(file): \(hint)") }
            for read in reads { XCTAssertTrue(text.contains(read), "\(file): \(read)") }
        }
        // The Platform snapshot's wallet is stored with the snapshot, not read from the bound wallet.
        let coordinator = try code("Infrastructure/SwiftDashSDK/PlatformAddressSyncCoordinator.swift")
        XCTAssertTrue(coordinator.contains("derivedAddressesWalletId = session.scope.walletId"))
        XCTAssertFalse(coordinator.contains("var derivedAddressesWalletId: Data? { wallet?.walletId }"))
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
        // Inside a site, the SDK call is the `spend` of a recording call, which names the spending wallet just above.
        for file in ["Infrastructure/SwiftDashSDK/PlatformAddressSyncCoordinator.swift",
                     "UI/Payments/InternalTransfer/IdentityWithdrawViewModel.swift",
                     "UI/DashPay/Profile/SDKIdentityProfileSheet.swift"] {
            let code = try String(contentsOf: root.appendingPathComponent(file), encoding: .utf8)
            for (pattern, _) in calls {
                let regex = try NSRegularExpression(pattern: pattern)
                for match in regex.matches(in: code, range: NSRange(code.startIndex..., in: code)) {
                    let start = match.range.location
                    let window = NSRange(location: max(0, start - 400), length: min(start, 400))
                    let before = (code as NSString).substring(with: window)
                    XCTAssertTrue(before.contains("spendingWalletId:"), "\(file): \(pattern) outside a recording")
                }
            }
        }
    }
}
