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
@testable import SwiftDashSDK
import SwiftData
import XCTest

/// Every asset lock that records whom it pays reads by whose the recipient is, as a Core → Shielded send already
/// does: a Core → Identity top-up (type 2) and a Core → Platform payment (type 4) to someone else read as "Sent" with
/// the recipient, an own recipient keeps the own-transfer reading, and one whose owner cannot be told now is named
/// neither.
final class ExternalAssetLockSendHistoryTests: XCTestCase {
    private typealias Info = ShieldedTxLookup.ShieldedLockInfo

    private let txidWire = Data((0..<32).map { UInt8(0x90 + $0) })
    private let walletId = Data(repeating: 1, count: 32)
    private let identityId = Data(repeating: 9, count: 32)
    private static let platformStorage = Data([0]) + Data(repeating: 0xEE, count: 20)
    private let amount: UInt64 = 1_050_500

    private var txidHex: String { Transaction.displayHex(txidWire).lowercased() }
    private var identityAddress: String { ScriptAddressCodec.base58Encode(identityId) }
    private var platformAddress: String {
        Bech32m.bech32mPayload(fromStorageBytes: Self.platformStorage)
            .flatMap { Bech32m.encode(hrp: Bech32m.platformHrp(mainnet: false), data: $0) } ?? ""
    }

    private func identityLock(_ identity: Data?, fundingType: Int = 2,
                              status: Int = AssetLockRecoveryService.consumedStatus) -> Info {
        Info(amountDuffs: amount, statusRaw: status, vout: 0,
             fundingTypeRaw: fundingType, walletId: walletId, drainOperation: nil, identityRecipient: identity)
    }

    private func platformLock(recorded: Bool, status: Int = AssetLockRecoveryService.consumedStatus) -> Info {
        Info(amountDuffs: amount, statusRaw: status, vout: 0,
             fundingTypeRaw: 4, walletId: walletId, drainOperation: nil, hasPlatformAddressRecipients: recorded)
    }

    /// `isOwn` answers for the identity and the Platform address alike; `platform` is what the lock's recorded
    /// Platform recipients read as (nil: unreadable now).
    @MainActor
    private func resolved(
        _ info: Info, isOwn: Bool?, platform: [Data]? = [ExternalAssetLockSendHistoryTests.platformStorage]
    ) -> Info {
        let recipients = platform
        let map = ShieldedTxLookup.resolvingIdentityAndPlatformRecipients(
            of: [txidHex: info], mainnet: false,
            isOwnIdentity: { _, _ in isOwn },
            platformRecipients: { _, _ in recipients },
            isOwnPlatformAddress: { _, _ in isOwn })
        return map[txidHex] ?? info
    }

    @MainActor
    private func withLock(_ info: Info, _ body: (Transaction) -> Void) {
        let lookup = ShieldedTxLookup.shared
        let saved = Dictionary(uniqueKeysWithValues: lookup.allEntries().map { ($0.txidHex, $0.info) })
        defer { lookup.store(saved) }
        lookup.store([txidHex: info])
        body(Transaction(syntheticTxid: txidWire, directionRaw: 2, netAmount: -1_000, fee: 1_000, contextRaw: 3,
                         date: Date(timeIntervalSince1970: 1_800_000_000)))
    }

    // MARK: - The choke point

    @MainActor
    func testAnIdentityRecipientIsOwnExternalOrUndecided() {
        XCTAssertEqual(resolved(identityLock(identityId), isOwn: true).recipient, .own)
        XCTAssertEqual(resolved(identityLock(identityId), isOwn: false).recipient,
                       .external(address: identityAddress))
        XCTAssertEqual(resolved(identityLock(identityId), isOwn: nil).recipient,
                       .undecided(address: identityAddress))
    }

    @MainActor
    func testAPlatformRecipientIsOwnExternalOrUndecided() {
        XCTAssertEqual(resolved(platformLock(recorded: true), isOwn: true).recipient, .own)
        XCTAssertEqual(resolved(platformLock(recorded: true), isOwn: false).recipient,
                       .external(address: platformAddress))
        XCTAssertEqual(resolved(platformLock(recorded: true), isOwn: nil).recipient,
                       .undecided(address: platformAddress))
    }

    @MainActor
    func testALockThatRecordedNoRecipientKeepsNoAnswer() {
        XCTAssertNil(resolved(identityLock(nil), isOwn: false).recipient)
        XCTAssertNil(resolved(identityLock(identityId, fundingType: 1), isOwn: false).recipient, "a bound top-up")
        XCTAssertNil(resolved(platformLock(recorded: false), isOwn: false).recipient)
        XCTAssertNil(resolved(platformLock(recorded: true), isOwn: false, platform: []).recipient)
        XCTAssertNil(resolved(platformLock(recorded: true), isOwn: false, platform: nil).recipient,
                     "recipients that cannot be read now")
    }

    // MARK: - Transaction: every reader takes the same fact

    @MainActor
    func testAPaymentToSomeoneElseReadsAsSent() {
        for (info, address) in [(resolved(identityLock(identityId), isOwn: false), identityAddress),
                                (resolved(platformLock(recorded: true), isOwn: false), platformAddress)] {
            withLock(info) { tx in
                XCTAssertEqual(tx.assetLockRecipientAddress, address)
                XCTAssertNil(tx.internalTransferRoute)
                XCTAssertEqual(tx.direction, .sent)
                XCTAssertEqual(tx.stateTitle, String(localized: "Sent", comment: ""))
                XCTAssertEqual(tx.signedDashAmount, -Int64(amount))
                XCTAssertEqual(tx.defaultTaxCategory, .transferOut)
                XCTAssertTrue(TaxReportGenerator.isReported(tx))
                XCTAssertEqual(HomeTransactionRoute.details(of: tx), ShieldedActivityItem.shortAddress(address))
            }
        }
    }

    /// Platform credits the recipient when it consumes the lock: until then the payment is sending.
    @MainActor
    func testAPaymentWhoseLockIsNotConsumedReadsAsSending() {
        for info in [identityLock(identityId, status: 2), platformLock(recorded: true, status: 2)] {
            withLock(resolved(info, isOwn: false)) { tx in
                XCTAssertEqual(tx.direction, .sent)
                XCTAssertEqual(tx.stateTitle, String(localized: "Sending", comment: ""))
            }
        }
    }

    /// An owner that cannot be told now reads as an own lock, as a Shielded recipient does: no send, no recipient.
    @MainActor
    func testAnUndecidedIdentityOrPlatformRecipientReadsAsAnOwnLock() {
        withLock(resolved(identityLock(identityId), isOwn: nil)) { tx in
            XCTAssertNil(tx.assetLockRecipientAddress)
            XCTAssertEqual(tx.internalTransferRoute, .coreToIdentity)
            XCTAssertNotEqual(tx.direction, .sent)
            XCTAssertEqual(tx.stateTitle, String(localized: "Identity top-up", comment: ""))
        }
        withLock(resolved(platformLock(recorded: true), isOwn: nil)) { tx in
            XCTAssertNil(tx.assetLockRecipientAddress)
            XCTAssertEqual(tx.internalTransferRoute, .coreToPlatform)
            XCTAssertNotEqual(tx.direction, .sent)
            XCTAssertFalse(TaxReportGenerator.isReported(tx))
        }
    }

    @MainActor
    func testOwnFundingsKeepTheirReading() {
        for info in [resolved(identityLock(identityId), isOwn: true),
                     resolved(identityLock(identityId, fundingType: 1), isOwn: false)] {
            withLock(info) { tx in
                XCTAssertNil(tx.assetLockRecipientAddress)
                XCTAssertEqual(tx.internalTransferRoute, .coreToIdentity)
                XCTAssertEqual(tx.stateTitle, String(localized: "Identity top-up", comment: ""))
            }
        }
        for info in [resolved(platformLock(recorded: true), isOwn: true), platformLock(recorded: false)] {
            withLock(info) { tx in
                XCTAssertNil(tx.assetLockRecipientAddress)
                XCTAssertEqual(tx.internalTransferRoute, .coreToPlatform)
                XCTAssertEqual(tx.defaultTaxCategory, .internalTransfer)
            }
        }
    }

    // MARK: - The lookup reads a lock from its own save

    /// The pair run's order: the SDK saves the lock row with its recipient before it broadcasts, the funding
    /// transaction's History row appears at the broadcast, and the next shielded sync, until now the only refresh
    /// that read the new lock, comes up to a minute later. The lock's own save must make the lookup read it.
    @MainActor
    func testEachExternalLockReadsAsASendFromItsOwnSave() async throws {
        let schema = DashModelContainer.schema
        let container = try ModelContainer(
            for: schema,
            configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)])
        let storage = Self.platformStorage
        let lookup = ShieldedTxLookup(source: .init(
            activeContainer: { container },
            buildSnapshot: ShieldedTxLookup.RefreshSource.live.buildSnapshot,
            isMainnet: { false },
            isOwnIdentity: { _, _ in false },
            platformRecipients: { _, _ in [.init(storage: storage, credits: 1_000_000_000)] },
            isOwnPlatformAddress: { _, _ in false }))
        lookup.refreshOnAssetLockSaves()
        defer { lookup.stopRefreshingOnAssetLockSaves() }
        await lookup.refresh(reason: "test-start")

        let platformTxid = String(repeating: "a1", count: 32)
        let identityTxid = String(repeating: "b2", count: 32)
        for (txid, row) in [
            (platformTxid, PersistentAssetLock(
                outPointHex: "\(platformTxid):0", walletId: walletId, transactionBytes: Data(), fundingTypeRaw: 4,
                identityIndexRaw: 0, amountDuffs: Int64(amount), statusRaw: 1, identityRecipient: nil,
                platformAddressRecipients: Data([1]))),
            (identityTxid, PersistentAssetLock(
                outPointHex: "\(identityTxid):0", walletId: walletId, transactionBytes: Data(), fundingTypeRaw: 2,
                identityIndexRaw: 0, amountDuffs: Int64(amount), statusRaw: 1, identityRecipient: identityId)),
        ] {
            XCTAssertNil(lookup.allEntries().first { $0.txidHex == txid }, "not tracked before its save")
            let published = expectation(forNotification: .shieldedTxLookupDidChange, object: lookup)
            container.mainContext.insert(row)
            try container.mainContext.save()
            await fulfillment(of: [published], timeout: 2)
        }

        XCTAssertEqual(lookup.platformFundingInfo(forTxidHex: platformTxid)?.recipient,
                       .external(address: platformAddress))
        XCTAssertEqual(lookup.identityFundingInfo(forTxidHex: identityTxid)?.recipient,
                       .external(address: identityAddress))
    }

    // MARK: - Pass 1 rules

    /// A recipient the wallet's store has no row for is undecided (read as an own lock), unless this app built the
    /// lock to pay someone else: then it is someone else's.
    @MainActor
    func testAnUndecidedRecipientIsSomeoneElsesOnlyWhenThisAppBuiltTheLockToPaySomeoneElse() {
        for info in [identityLock(identityId), platformLock(recorded: true)] {
            for built in [false, true] {
                let map = ShieldedTxLookup.resolvingIdentityAndPlatformRecipients(
                    of: [txidHex: info], mainnet: false,
                    isOwnIdentity: { _, _ in nil },
                    platformRecipients: { _, _ in [Self.platformStorage] },
                    isOwnPlatformAddress: { _, _ in nil },
                    builtToPaySomeoneElse: { _, _ in built })
                guard case let recipient? = map[txidHex]?.recipient else { return XCTFail("a recipient") }
                switch recipient {
                case .external: XCTAssertTrue(built, "\(info.fundingTypeRaw)")
                case .undecided: XCTAssertFalse(built, "\(info.fundingTypeRaw)")
                case .own: XCTFail("a missing row is never own")
                }
            }
        }
    }

    /// The details read every asset lock paying someone else as the lock it is ("Amount locked"), as the tax report
    /// reads it as a payment; an own lock keeps its own heading.
    @MainActor
    func testTheDetailsCallEveryLockToSomeoneElseAmountLocked() {
        let locked = String(localized: "Amount locked", comment: "")
        for info in [resolved(identityLock(identityId), isOwn: false), resolved(platformLock(recorded: true), isOwn: false)] {
            withLock(info) { tx in
                XCTAssertEqual(TxDetailModel(transaction: tx).title, locked)
                XCTAssertTrue(TaxReportGenerator.isReported(tx))
            }
        }
        withLock(resolved(platformLock(recorded: true), isOwn: true)) { tx in
            XCTAssertNotEqual(TxDetailModel(transaction: tx).title, locked)
        }
    }

    /// A row still awaiting the wallet's accounting has no direction or amount yet: the tax report leaves it out, as
    /// Home and the details read it.
    @MainActor
    func testARowAwaitingAccountingIsNotReported() throws {
        let schema = DashModelContainer.schema
        let container = try ModelContainer(
            for: schema,
            configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)])
        let row = PersistentTransaction(txid: Data(repeating: 0x61, count: 32), transactionData: Data(), firstSeen: 1)
        container.mainContext.insert(row)
        let awaiting = Transaction(persistentTransaction: row, walletId: walletId)
        XCTAssertTrue(awaiting.isAwaitingAccounting)
        XCTAssertFalse(TaxReportGenerator.isReported(awaiting))
    }

    /// A pending lock paying someone else shows its recipient on the home row, not "Pending".
    @MainActor
    func testAPendingLockToSomeoneElseShowsItsRecipient() {
        for (info, address) in [(resolved(identityLock(identityId, status: 2), isOwn: false), identityAddress),
                                (resolved(platformLock(recorded: true, status: 2), isOwn: false), platformAddress)] {
            withLock(info) { tx in
                XCTAssertFalse(tx.isPendingOwnFunding)
                XCTAssertEqual(HomeTransactionRoute.details(of: tx), ShieldedActivityItem.shortAddress(address))
            }
        }
        withLock(resolved(platformLock(recorded: true, status: 2), isOwn: true)) { tx in
            XCTAssertTrue(tx.isPendingOwnFunding)
        }
    }

    /// A pending unbound top-up counts as the checked identity's unfinished top-up only when its resume pays that
    /// identity: it records it. One that records none is refused by the resume and blocks no username funding.
    @MainActor
    func testAnUnfinishedTopUpIsOnlyOneThatPaysTheCheckedIdentity() throws {
        let schema = DashModelContainer.schema
        let container = try ModelContainer(
            for: schema,
            configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)])
        func pending(_ recipient: Data?) throws -> Bool {
            for row in try container.mainContext.fetch(FetchDescriptor<PersistentAssetLock>()) {
                container.mainContext.delete(row)
            }
            container.mainContext.insert(PersistentAssetLock(
                outPointHex: "\(String(repeating: "c3", count: 32)):0", walletId: walletId, transactionBytes: Data(),
                fundingTypeRaw: 2, identityIndexRaw: 0, amountDuffs: Int64(amount), statusRaw: 2,
                identityRecipient: recipient))
            try container.mainContext.save()
            return DWIdentityRegistrationCoordinator.hasUnfinishedIdentityTopUp(
                walletId: walletId, identityId: identityId, modelContainer: container)
        }
        XCTAssertTrue(try pending(identityId), "pays the checked identity")
        XCTAssertFalse(try pending(nil), "records no identity: the resume refuses it, so it blocks nothing")
        XCTAssertFalse(try pending(Data(repeating: 4, count: 32)), "pays someone else's identity")
    }

    /// A burst of lock saves publishes one snapshot, and each lock's recorded recipients are read once however many
    /// refreshes run.
    @MainActor
    func testABurstOfLockSavesRefreshesOnceAndReadsEachLockOnce() async throws {
        let schema = DashModelContainer.schema
        let container = try ModelContainer(
            for: schema,
            configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)])
        final class Counts: @unchecked Sendable {
            var builds = 0
            var reads = 0
        }
        let counts = Counts()
        let storage = Self.platformStorage
        let lookup = ShieldedTxLookup(source: .init(
            activeContainer: { container },
            buildSnapshot: { container in
                counts.builds += 1
                return await ShieldedTxLookup.RefreshSource.live.buildSnapshot(container)
            },
            isMainnet: { false },
            isOwnIdentity: { _, _ in false },
            platformRecipients: { _, _ in
                counts.reads += 1
                return [.init(storage: storage, credits: 1_000_000_000)]
            },
            isOwnPlatformAddress: { _, _ in false }))
        lookup.refreshOnAssetLockSaves(coalescingDelay: .milliseconds(200))
        defer { lookup.stopRefreshingOnAssetLockSaves() }

        let published = expectation(forNotification: .shieldedTxLookupDidChange, object: lookup)
        for byte in ["d1", "d2", "d3"] {
            container.mainContext.insert(PersistentAssetLock(
                outPointHex: "\(String(repeating: byte, count: 32)):0", walletId: walletId, transactionBytes: Data(),
                fundingTypeRaw: 4, identityIndexRaw: 0, amountDuffs: Int64(amount), statusRaw: 1,
                identityRecipient: nil, platformAddressRecipients: Data([1])))
            try container.mainContext.save()
        }
        await fulfillment(of: [published], timeout: 2)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(counts.builds, 1, "one refresh for the burst")
        XCTAssertEqual(counts.reads, 3, "one read per lock")

        await lookup.refresh(reason: "again")
        XCTAssertEqual(counts.reads, 3, "a lock's recipients are not read again")
    }

    /// What cannot be read cannot say a lock is the wallet's own: no wallet, no store, or a row read that throws counts
    /// as a lock to someone else, which the fund resume and the bound top-up resume both refuse to pay to the wallet.
    @MainActor
    func testAnUnreadableLockIsNeverTheWalletsOwn() throws {
        struct ReadFailed: Error {}
        let records = ExternalAssetLockRecords(
            defaults: try XCTUnwrap(UserDefaults(suiteName: "external-locks-\(UUID().uuidString)")))
        func external(walletId: Data? = Data(repeating: 1, count: 32),
                      row: (() throws -> PersistentAssetLock?)?) -> Bool {
            AssetLockRecoveryService.isExternalLock(walletId: walletId, txidWire: txidWire, vout: 0, records: records, row: row)
        }
        XCTAssertTrue(external(row: { throw ReadFailed() }), "a row read that throws")
        XCTAssertTrue(external(row: nil), "no store")
        XCTAssertTrue(external(walletId: nil, row: { nil }), "no wallet")
        XCTAssertFalse(external(row: { nil }), "a store without the row: nothing says it was external")
        let own = PersistentAssetLock(
            outPointHex: "00:0", walletId: walletId, transactionBytes: Data(), fundingTypeRaw: 4, identityIndexRaw: 0,
            amountDuffs: 1, statusRaw: 2)
        XCTAssertFalse(external(row: { own }))
        let paid = PersistentAssetLock(
            outPointHex: "00:0", walletId: walletId, transactionBytes: Data(), fundingTypeRaw: 4, identityIndexRaw: 0,
            amountDuffs: 1, statusRaw: 2, identityRecipient: nil, platformAddressRecipients: Data([1]))
        XCTAssertTrue(external(row: { paid }))
    }

    /// The remainder a Core payment to someone else's Platform address returns is a plain Received row on the
    /// wallet's own address (dashpay/platform#7894): nothing hides it.
    @MainActor
    func testTheRemainderOfAPaymentToAnotherPlatformAddressIsReceived() throws {
        let schema = DashModelContainer.schema
        let container = try ModelContainer(
            for: schema,
            configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)])
        let wallet = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
        let address = Bech32m.bech32mPayload(fromStorageBytes: Data([0]) + Data(repeating: 0xA1, count: 20))
            .flatMap { Bech32m.encode(hrp: Bech32m.platformHrp(mainnet: false), data: $0) } ?? ""
        container.mainContext.insert(PersistentAssetLock(
            outPointHex: "\(String(repeating: "f1", count: 32)):0", walletId: wallet, transactionBytes: Data(),
            fundingTypeRaw: 4, identityIndexRaw: 0, amountDuffs: 1_062_000, statusRaw: 4, identityRecipient: nil,
            platformAddressRecipients: Data([1])))
        try container.mainContext.save()
        for credits: UInt64 in [0, 46_000 * 1_000] {
            PlatformAddressActivityRecorder.observe(
                addresses: [DerivedPlatformAddress(address: address, accountIndex: 0, addressIndex: 0, isUsed: true,
                                                   balance: credits)],
                walletId: wallet, network: .testnet, container: container)
        }
        XCTAssertEqual(
            PlatformAddressActivityDAO.shared.activities(walletId: wallet, networkRaw: Int64(Network.testnet.rawValue))
                .map(\.amountDuffs), [46_000])
    }

    // MARK: - Pass 7

    /// A successful identity top-up resume reads the lock consumed before its claim goes, as every other resume and
    /// send does; one that did not finish leaves it pending.
    @MainActor
    func testASuccessfulIdentityTopUpResumeReadsTheLockConsumed() async throws {
        for (outcome, consumed) in [(AssetLockRecoveryService.Outcome.completed, true), (.completionUnconfirmed, true),
                                    (.submittedAwaitingSync, false)] {
            let lookup = ShieldedTxLookup()
            lookup.store([txidHex: identityLock(identityId, status: 2)])
            let registry = ShieldedAssetLocksInFlight()
            _ = try await AssetLockRecoveryService.claimingLock(
                txidWire: txidWire, vout: 0, registry: registry, lookup: lookup,
                consumed: AssetLockRecoveryService.consumesLock) { outcome }
            XCTAssertEqual(lookup.identityFundingInfo(forTxidHex: txidHex)?.statusRaw, consumed ? 4 : 2, "\(outcome)")
            XCTAssertFalse(registry.contains(.init(txidWire: txidWire, vout: 0), drainOperation: nil))
        }
    }

    /// An identity the store has no row for is undecided, as `ShieldedTxLookup` reads it: a Shielded top-up of it
    /// reads as the wallet's own (Internal Transfer), never as a payment to someone else.
    @MainActor
    func testAnIdentityWithoutARowIsUndecided() throws {
        let schema = DashModelContainer.schema
        let container = try ModelContainer(
            for: schema,
            configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)])
        XCTAssertNil(SwiftDashSDKWalletSource.isIdentity(identityAddress, ofWallet: walletId, in: container.mainContext))
        XCTAssertEqual(SwiftDashSDKWalletSource.isIdentity("not-an-id", ofWallet: walletId, in: container.mainContext),
                       false)
    }

    /// While a Core payment to someone else is pending in its lock, a new payment to the same recipient is not built:
    /// an unbound top-up blocks its identity and no other, a Platform-address funding its paid address; each answer
    /// carries what the lock pays (the lock's value, the recorded paid amount); once the lock is finished (consumed)
    /// or reported already spent, the block is gone.
    @MainActor
    func testAPendingExternalLockBlocksOnlyItsOwnRecipientUntilConsumed() {
        let lookup = ShieldedTxLookup()
        let platformTxid = String(repeating: "a7", count: 32)
        var platform = platformLock(recorded: true, status: 1)
        platform.paidPlatformAddress = Self.platformStorage
        platform.paidPlatformDuffs = 700_000
        lookup.store([txidHex: identityLock(identityId, status: 2), platformTxid: platform])
        let other = Data(repeating: 4, count: 32)
        XCTAssertEqual(lookup.pendingExternalLock(walletId: walletId, identityId: identityId, platformStorage: nil),
                       .pending(HeldAssetLock(fundingTypeRaw: 2, txidWire: txidWire, vout: 0,
                                              earlierPaymentDuffs: amount)))
        XCTAssertEqual(lookup.pendingExternalLock(walletId: walletId, identityId: other, platformStorage: nil), .none)
        XCTAssertEqual(lookup.pendingExternalLock(walletId: other, identityId: identityId, platformStorage: nil), .none,
                       "another wallet's lock")
        guard case .pending(let paid) = lookup.pendingExternalLock(
            walletId: walletId, identityId: nil, platformStorage: Self.platformStorage) else {
            return XCTFail("the Platform lock")
        }
        XCTAssertEqual(paid.fundingTypeRaw, 4)
        XCTAssertEqual(paid.earlierPaymentDuffs, 700_000, "the recorded paid amount, not the lock's value")
        XCTAssertEqual(lookup.pendingExternalLock(
            walletId: walletId, identityId: nil, platformStorage: Data([0]) + Data(repeating: 0xEF, count: 20)), .none)
        XCTAssertEqual(lookup.pendingExternalLock(
            walletId: walletId, identityId: nil, platformStorage: Self.platformStorage,
            isReportedSpent: { _, _ in true }), .none, "reported already spent: Platform will not consume it again")
        lookup.markConsumed(txidWire: txidWire)
        XCTAssertEqual(lookup.pendingExternalLock(walletId: walletId, identityId: identityId, platformStorage: nil),
                       .none, "Finish consumed it")
        // The executor reads the route's recipient the same way; other routes are not affected.
        XCTAssertEqual(ExternalSendExecutor.pendingLock(
            route: .coreToIdentity, destination: Destination(type: .identityID, text: identityAddress)) {
            lookup.pendingExternalLock(walletId: walletId, identityId: $0, platformStorage: $1)
        }, .none, "consumed")
        XCTAssertEqual(ExternalSendExecutor.pendingLock(
            route: .coreToPlatform, destination: Destination(type: .platformAddress, text: platformAddress)) {
            lookup.pendingExternalLock(walletId: walletId, identityId: $0, platformStorage: $1)
        }, .pending(paid))
        XCTAssertEqual(ExternalSendExecutor.pendingLock(
            route: .shieldedToPlatform, destination: Destination(type: .platformAddress, text: platformAddress)) {
            lookup.pendingExternalLock(walletId: walletId, identityId: $0, platformStorage: $1)
        }, .none)
    }

    /// Unreadable is never "none": no snapshot yet (launch, a wallet start or switch), a Platform funding whose recorded
    /// recipients are not read yet, and a lock this app built that no snapshot read after its send has shown yet.
    @MainActor
    func testWhatCannotBeReadIsUnknownNeverNone() {
        let lookup = ShieldedTxLookup()
        XCTAssertEqual(lookup.pendingExternalLock(walletId: walletId, identityId: identityId, platformStorage: nil),
                       .unknown, "no snapshot yet")
        lookup.store([:])
        XCTAssertEqual(lookup.pendingExternalLock(walletId: walletId, identityId: identityId, platformStorage: nil),
                       .none)
        lookup.resetCachedAnswers()
        XCTAssertEqual(lookup.pendingExternalLock(walletId: walletId, identityId: identityId, platformStorage: nil),
                       .unknown, "a wallet start or switch")

        var unread = platformLock(recorded: true, status: 1)
        unread.platformRecipientsUnread = true
        lookup.store([txidHex: unread])
        XCTAssertEqual(lookup.pendingExternalLock(
            walletId: walletId, identityId: nil, platformStorage: Self.platformStorage), .unknown)
        XCTAssertEqual(lookup.pendingExternalLock(walletId: walletId, identityId: identityId, platformStorage: nil),
                       .none, "a Platform funding never pays an identity")

        // A type-2 lock that records no identity is never resumed (the SDK refuses it), so it blocks no one.
        lookup.store([txidHex: identityLock(nil, status: 1)])
        XCTAssertEqual(lookup.pendingExternalLock(walletId: walletId, identityId: identityId, platformStorage: nil),
                       .none)

        // Built moments ago: unknown while its send runs and until a snapshot read after it ended is published.
        let builtTxid = Data(repeating: 0x5A, count: 32)
        lookup.noteExternalLockBuilt(walletId: walletId, txidWire: builtTxid)
        XCTAssertEqual(lookup.pendingExternalLock(walletId: walletId, identityId: identityId, platformStorage: nil),
                       .unknown, "its send runs")
        XCTAssertEqual(lookup.pendingExternalLock(walletId: Data(repeating: 4, count: 32), identityId: identityId,
                                                  platformStorage: nil), .none, "another wallet's lock")
        lookup.noteExternalLockSettled(txidWire: builtTxid)
        lookup.store([:], startedGeneration: 0)
        XCTAssertEqual(lookup.pendingExternalLock(walletId: walletId, identityId: identityId, platformStorage: nil),
                       .unknown, "a snapshot read before its send ended")
        lookup.store([:])
        XCTAssertEqual(lookup.pendingExternalLock(walletId: walletId, identityId: identityId, platformStorage: nil),
                       .none, "a snapshot read after it shows no such lock")
    }

    /// A Platform funding's recorded paid amount comes from the recipients it recorded; recipients that cannot be read
    /// leave whom it pays unknown, and a wallet with no record for the lock reads as recording none.
    @MainActor
    func testARefreshReadsThePaidAmountAndMarksUnreadRecipients() async throws {
        for (answer, expectUnread) in [([RecordedRecipient](), false), (nil, true)] as [([RecordedRecipient]?, Bool)] {
            let container = try ModelContainer(
                for: DashModelContainer.schema,
                configurations: [ModelConfiguration(schema: DashModelContainer.schema, isStoredInMemoryOnly: true,
                                                    cloudKitDatabase: .none)])
            container.mainContext.insert(PersistentAssetLock(
                outPointHex: "\(txidHex):0", walletId: walletId, transactionBytes: Data(), fundingTypeRaw: 4,
                identityIndexRaw: 0, amountDuffs: Int64(amount), statusRaw: 1, identityRecipient: nil,
                platformAddressRecipients: Data([1])))
            try container.mainContext.save()
            let lookup = ShieldedTxLookup(source: .init(
                activeContainer: { container },
                buildSnapshot: ShieldedTxLookup.RefreshSource.live.buildSnapshot,
                isMainnet: { false },
                platformRecipients: { _, _ in answer }))
            await lookup.refresh(reason: "test")
            XCTAssertEqual(lookup.platformFundingInfo(forTxidHex: txidHex)?.platformRecipientsUnread, expectUnread)
        }
        let container = try ModelContainer(
            for: DashModelContainer.schema,
            configurations: [ModelConfiguration(schema: DashModelContainer.schema, isStoredInMemoryOnly: true,
                                                cloudKitDatabase: .none)])
        container.mainContext.insert(PersistentAssetLock(
            outPointHex: "\(txidHex):0", walletId: walletId, transactionBytes: Data(), fundingTypeRaw: 4,
            identityIndexRaw: 0, amountDuffs: Int64(amount), statusRaw: 1, identityRecipient: nil,
            platformAddressRecipients: Data([1])))
        try container.mainContext.save()
        let storage = Self.platformStorage
        let lookup = ShieldedTxLookup(source: .init(
            activeContainer: { container },
            buildSnapshot: ShieldedTxLookup.RefreshSource.live.buildSnapshot,
            isMainnet: { false },
            platformRecipients: { _, _ in [.init(storage: storage, credits: 700_000_000)] }))
        await lookup.refresh(reason: "test")
        let info = lookup.platformFundingInfo(forTxidHex: txidHex)
        XCTAssertEqual(info?.paidPlatformAddress, storage)
        XCTAssertEqual(info?.paidPlatformDuffs, 700_000)
        XCTAssertEqual(info?.platformRecipientsUnread, false)
    }

    private typealias RecordedRecipient = ShieldedTxLookup.RecordedPlatformRecipient

    /// A refresh still reading when its answers are reset (a wallet switch, a store change) publishes nothing: what it
    /// read belongs to the old wallet or store.
    @MainActor
    func testARefreshRunningAcrossAResetPublishesNothing() async throws {
        let schema = DashModelContainer.schema
        let container = try ModelContainer(
            for: schema,
            configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)])
        container.mainContext.insert(PersistentAssetLock(
            outPointHex: "\(String(repeating: "e1", count: 32)):0", walletId: walletId, transactionBytes: Data(),
            fundingTypeRaw: 2, identityIndexRaw: 0, amountDuffs: Int64(amount), statusRaw: 1, identityRecipient: identityId))
        try container.mainContext.save()
        final class Gate: @unchecked Sendable { var open: CheckedContinuation<Void, Never>? }
        let gate = Gate()
        let lookup = ShieldedTxLookup(source: .init(
            activeContainer: { container },
            buildSnapshot: { container in
                await withCheckedContinuation { gate.open = $0 }
                return await ShieldedTxLookup.RefreshSource.live.buildSnapshot(container)
            }))
        let refresh = Task { await lookup.refresh(reason: "old wallet") }
        while gate.open == nil { await Task.yield() }
        lookup.resetCachedAnswers()
        gate.open?.resume()
        await refresh.value
        XCTAssertTrue(lookup.allEntries().isEmpty, "the stale refresh published nothing")
    }
}
