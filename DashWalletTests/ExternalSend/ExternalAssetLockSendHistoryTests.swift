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
            platformRecipients: { _, _ in [.init(storageBytes: storage, credits: 1_000)] },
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

    // MARK: - The remainder of a payment to someone else's Platform address

    /// The pair run's numbers: a 0.01 DASH payment in a 0.01062 lock, of which 0.00046 came back.
    private let boundDuffs: Int64 = 62_000
    private let remainderCredits: UInt64 = 46_000 * 1_000
    /// Two of the wallet's own P2PKH Platform addresses, encoded the way the wallet derives them.
    private let ownAddresses = [UInt8(0xA1), 0xA2].map { byte in
        Bech32m.bech32mPayload(fromStorageBytes: Data([0]) + Data(repeating: byte, count: 20))
            .flatMap { Bech32m.encode(hrp: Bech32m.platformHrp(mainnet: false), data: $0) } ?? ""
    }

    private struct RemainderWallet {
        let walletId = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
        let container: ModelContainer
        let defaults: UserDefaults
        var records: ExternalAssetLockRecords
        var balances: [String: UInt64] = [:]

        var received: [Int64] {
            PlatformAddressActivityDAO.shared
                .activities(walletId: walletId, networkRaw: Int64(Network.testnet.rawValue))
                .map(\.amountDuffs).sorted()
        }
    }

    @MainActor
    private func remainderWallet(addresses: [String]) throws -> RemainderWallet {
        let schema = DashModelContainer.schema
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "external-locks-\(UUID().uuidString)"))
        var wallet = RemainderWallet(
            container: try ModelContainer(
                for: schema,
                configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)]),
            defaults: defaults, records: ExternalAssetLockRecords(defaults: defaults))
        for address in addresses { wallet.balances[address] = 0 }
        observe(&wallet, [:]) // seeds the baseline
        return wallet
    }

    /// A lock built to pay someone else's Platform address, whose remainder goes to `address`: what
    /// `fundExternalFromCore`'s built-lock callback (or a resume) writes.
    private func expectRemainder(_ wallet: RemainderWallet, txidByte: UInt8, on address: String) {
        wallet.records.expectRemainder(
            walletId: wallet.walletId, networkRaw: Int64(Network.testnet.rawValue),
            txidWire: Data(repeating: txidByte, count: 32), vout: 0, address: address, boundDuffs: boundDuffs)
    }

    /// One BLAST pass that adds `increases` (credits) to the wallet's addresses.
    @MainActor
    private func observe(_ wallet: inout RemainderWallet, _ increases: [String: UInt64]) {
        for (address, credits) in increases { wallet.balances[address, default: 0] += credits }
        PlatformAddressActivityRecorder.observe(
            addresses: wallet.balances.map { address, balance in
                DerivedPlatformAddress(
                    address: address, accountIndex: 0, addressIndex: 0, isUsed: true, balance: balance)
            },
            walletId: wallet.walletId, network: .testnet, container: wallet.container, externalLocks: wallet.records)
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

    /// A pending unbound top-up counts as the checked identity's unfinished top-up only when it pays that identity or
    /// records none.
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
        XCTAssertTrue(try pending(nil), "records no identity: cannot be told")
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
                return [.init(storageBytes: storage, credits: 1_000)]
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

    // MARK: - The remainder expectation (PLAN-1519 matrix)

    /// The remainder lands: no Received row, and the expectation explains it once.
    @MainActor
    func testTheRemainderOfAPaymentToAnotherPlatformAddressIsNoReceipt() throws {
        var wallet = try remainderWallet(addresses: [ownAddresses[0]])
        expectRemainder(wallet, txidByte: 0x41, on: ownAddresses[0])
        observe(&wallet, [ownAddresses[0]: remainderCredits])
        XCTAssertEqual(wallet.received, [], "the lock's own remainder adds no Received row")
        observe(&wallet, [ownAddresses[0]: remainderCredits])
        XCTAssertEqual(wallet.received, [46_000], "one remainder hides one increase")
    }

    /// Another receipt is recorded in its own pass: on another address, above the bound, or with no expectation (the
    /// app was killed before the lock was built, so there is no lock either).
    @MainActor
    func testAnyOtherReceiptIsRecordedInItsPass() throws {
        var wallet = try remainderWallet(addresses: ownAddresses)
        observe(&wallet, [ownAddresses[0]: remainderCredits])
        XCTAssertEqual(wallet.received, [46_000], "no expectation: a receipt")
        expectRemainder(wallet, txidByte: 0x42, on: ownAddresses[0])
        observe(&wallet, [ownAddresses[1]: remainderCredits])
        XCTAssertEqual(wallet.received, [46_000, 46_000], "another address")
        observe(&wallet, [ownAddresses[0]: 100_000 * 1_000])
        XCTAssertEqual(wallet.received, [46_000, 46_000, 100_000], "more than the lock kept beyond the payment")
    }

    /// The expectation needs no read of the lock's recipients, however late they come, and no time window: a lock
    /// resumed hours later still hides its remainder.
    @MainActor
    func testTheRemainderIsHiddenWithoutAnyRecipientRead() throws {
        var wallet = try remainderWallet(addresses: [ownAddresses[0]])
        expectRemainder(wallet, txidByte: 0x43, on: ownAddresses[0])
        XCTAssertNil(ShieldedTxLookup().platformFundingInfo(forTxidHex: String(repeating: "43", count: 32)))
        observe(&wallet, [ownAddresses[0]: remainderCredits])
        XCTAssertEqual(wallet.received, [])
    }

    /// A claimed expectation stays claimed across a restart (a new record over the same store).
    @MainActor
    func testAClaimedRemainderStaysClaimedAfterARestart() throws {
        var wallet = try remainderWallet(addresses: [ownAddresses[0]])
        expectRemainder(wallet, txidByte: 0x44, on: ownAddresses[0])
        observe(&wallet, [ownAddresses[0]: remainderCredits])
        wallet.records = ExternalAssetLockRecords(defaults: wallet.defaults)
        expectRemainder(wallet, txidByte: 0x44, on: ownAddresses[0]) // a resume writes it again: no change
        observe(&wallet, [ownAddresses[0]: remainderCredits])
        XCTAssertEqual(wallet.received, [46_000])
    }

    /// A history that starts again (an empty baseline) marks the wallet's expectations claimed: no later increase is
    /// the remainder of a lock sent before it.
    @MainActor
    func testAHistoryThatStartsAgainClaimsTheWalletsRemainders() throws {
        let wallet = try remainderWallet(addresses: [ownAddresses[0]])
        let networkRaw = Int64(Network.testnet.rawValue)
        expectRemainder(wallet, txidByte: 0x45, on: ownAddresses[0])
        wallet.records.claimAllRemainders(walletId: wallet.walletId, networkRaw: networkRaw)
        XCTAssertFalse(wallet.records.claimRemainder(
            walletId: wallet.walletId, networkRaw: networkRaw, address: ownAddresses[0], deltaDuffs: 1))
        wallet.records.resetForWipe()
        XCTAssertFalse(wallet.records.contains(walletId: wallet.walletId, txidWire: Data(repeating: 0x45, count: 32), vout: 0))
    }

    /// The one residual: a receipt and the remainder on the same address in the same pass exceed the bound and are
    /// recorded together as received.
    @MainActor
    func testAReceiptAndTheRemainderInOnePassAreRecordedTogether() throws {
        var wallet = try remainderWallet(addresses: [ownAddresses[0]])
        expectRemainder(wallet, txidByte: 0x46, on: ownAddresses[0])
        observe(&wallet, [ownAddresses[0]: remainderCredits + 50_000 * 1_000])
        XCTAssertEqual(wallet.received, [96_000])
    }
}
