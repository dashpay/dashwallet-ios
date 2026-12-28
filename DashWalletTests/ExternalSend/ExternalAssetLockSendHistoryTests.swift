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
import Combine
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

    /// A post-quantum recipient is named by its own address too, not read as someone unnamed.
    @MainActor
    func testAPostQuantumPlatformRecipientIsNamedByItsAddress() {
        let recipients: [(Data, String)] = [
            (Data([0x02]) + PlatformAddressSample.hash32, PlatformAddressSample.p2pqkh(isMainnet: false)),
            (Data([0x03]) + PlatformAddressSample.hash32, PlatformAddressSample.p2pqsh(isMainnet: false))
        ]
        for (storage, address) in recipients {
            let info = resolved(platformLock(recorded: true), isOwn: false, platform: [storage])
            XCTAssertEqual(info.recipient, .external(address: address))
            withLock(info) { tx in
                XCTAssertEqual(tx.assetLockRecipientAddress, address)
                XCTAssertEqual(HomeTransactionRoute.details(of: tx), ShieldedActivityItem.shortAddress(address))
            }
        }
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

    /// A lock this app built to pay someone else whose recipients only could not be read now is still a send, to
    /// someone unnamed, on every reader: the title, the direction, the pill, the details' To row and the tax report.
    /// One that records no recipient never finishes: it reads as neither paid nor pending. Without the app's record
    /// it keeps no answer, as before.
    @MainActor
    func testALockThisAppBuiltToPaySomeoneElseIsASendEvenWhenItsRecipientCannotBeRead() {
        let cases: [(Info, [Data]?, neverFinishes: Bool)] = [
            (platformLock(recorded: true), nil, false), (platformLock(recorded: true), [], false),
            (platformLock(recorded: false), nil, true), (identityLock(nil), [Self.platformStorage], true),
        ]
        for (info, platform, neverFinishes) in cases {
            for built in [true, false] {
                let recipients = platform
                let map = ShieldedTxLookup.resolvingIdentityAndPlatformRecipients(
                    of: [txidHex: info], mainnet: false,
                    isOwnIdentity: { _, _ in nil },
                    platformRecipients: { _, _ in recipients },
                    isOwnPlatformAddress: { _, _ in nil },
                    builtToPaySomeoneElse: { _, _ in built })
                let resolvedInfo = map[txidHex] ?? info
                XCTAssertEqual(resolvedInfo.recipient, built ? .externalUnnamed(neverFinishes: neverFinishes) : nil,
                               "\(info.fundingTypeRaw) \(String(describing: platform)) \(built)")
                guard built else { continue }
                withLock(resolvedInfo) { tx in
                    XCTAssertEqual(tx.assetLockRecipientAddress, Transaction.unnamedRecipientText)
                    XCTAssertEqual(HomeTransactionRoute.details(of: tx), Transaction.unnamedRecipientText)
                    if neverFinishes {
                        assertNeitherPaidNorPending(tx)
                    } else {
                        XCTAssertTrue(tx.isExternalAssetLockSend)
                        XCTAssertEqual(tx.direction, .sent)
                        XCTAssertEqual(tx.stateTitle, String(localized: "Sent", comment: ""))
                        XCTAssertTrue(TaxReportGenerator.isReported(tx))
                    }
                }
            }
        }
    }

    /// A payment to someone else whose lock is RecoveredFromChain reads as the SDK defines it: neither paid nor
    /// pending, on every reader, its recipient still named.
    @MainActor
    func testARecoveredFromChainPaymentToSomeoneElseIsNeitherPaidNorPending() {
        let recovered = AssetLockRecoveryService.recoveredFromChainStatus
        for (info, address) in [(resolved(identityLock(identityId, status: recovered), isOwn: false), identityAddress),
                                (resolved(platformLock(recorded: true, status: recovered), isOwn: false),
                                 platformAddress)] {
            withLock(info) { tx in
                assertNeitherPaidNorPending(tx)
                XCTAssertEqual(tx.assetLockRecipientAddress, address)
                XCTAssertEqual(HomeTransactionRoute.details(of: tx), ShieldedActivityItem.shortAddress(address))
            }
        }
    }

    /// Platform reported the lock already spent and the SDK left its row pending (no ChainLock proof in time): with the
    /// report recorded durably, a payment to someone else reads unsettled on every reader, the same after a relaunch
    /// (a snapshot rebuilt from the row). An own lock with the same report keeps the base's reading.
    @MainActor
    func testAnAlreadySpentReportReadsUnsettledWhileTheRowStaysPending() throws {
        let probes = AssetLockProbeStore.shared
        let walletIdHex = walletId.map { String(format: "%02x", $0) }.joined()
        defer { probes.clearForWallet(walletIdHex: walletIdHex) }
        probes.record(txid: txidWire, vout: 0, walletIdHex: walletIdHex)
        for info in [resolved(identityLock(identityId, status: 2), isOwn: false),
                     resolved(platformLock(recorded: true, status: 2), isOwn: false)] {
            for _ in ["session", "relaunch"] {
                withLock(info) { tx in
                    assertNeitherPaidNorPending(tx)
                    let status = TxDetailModel(transaction: tx).shieldedInfo().first { $0.title == "Status" }?.plainDetail
                    XCTAssertEqual(status, "Already spent — not verified", "\(info.fundingTypeRaw)")
                }
            }
        }
        // An own lock with the same report reads as the base reads it: its own route, pending, its row's status.
        withLock(resolved(identityLock(identityId, status: 2), isOwn: true)) { tx in
            XCTAssertFalse(tx.isUnsettledExternalLock)
            XCTAssertEqual(tx.internalTransferRoute, .coreToIdentity)
            XCTAssertEqual(tx.stateTitle, String(localized: "Identity top-up", comment: ""))
            XCTAssertTrue(tx.isPendingOwnFunding)
            let status = TxDetailModel(transaction: tx).shieldedInfo().first { $0.title == "Status" }?.plainDetail
            XCTAssertEqual(status, TxDetailModel.lockStatusText(2))
        }
    }

    /// A report that the lock is already spent, with its row unchanged, is enough for Home: its reload trigger fires,
    /// and the row then reads "Completion unknown" where it read "Sending".
    @MainActor
    func testAnAlreadySpentReportAloneReloadsHomeAndChangesTheRow() {
        let probes = AssetLockProbeStore.shared
        let walletIdHex = walletId.map { String(format: "%02x", $0) }.joined()
        defer { probes.clearForWallet(walletIdHex: walletIdHex) }
        probes.clearForWallet(walletIdHex: walletIdHex)
        withLock(resolved(identityLock(identityId, status: 2), isOwn: false)) { tx in
            XCTAssertEqual(tx.stateTitle, String(localized: "Sending", comment: ""))
            var fired = 0
            let subscription = HomeViewModel.lockReadingChanges().sink { fired += 1 }
            defer { subscription.cancel() }
            probes.record(txid: txidWire, vout: 0, walletIdHex: walletIdHex)
            XCTAssertEqual(fired, 1, "Home reloads on the report alone")
            XCTAssertEqual(tx.stateTitle, "Completion unknown")
        }
        XCTAssertTrue(DWAppleWatchSnapshotProvider.lockReadingChangeNotificationNames
            .contains(AssetLockProbeStore.didChangeNotification.rawValue), "the Watch sends a new context too")
    }

    @MainActor
    private func assertNeitherPaidNorPending(_ tx: Transaction, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(tx.isUnsettledExternalLock, file: file, line: line)
        XCTAssertFalse(tx.isExternalAssetLockSend, file: file, line: line)
        // Never an own transfer: no own route (icons, internal-move glyph, unsigned amount), a Core debit in the
        // direction and the sign (the Watch reads the direction), and not the Internal Transfer tax default.
        XCTAssertNil(tx.internalTransferRoute, file: file, line: line)
        XCTAssertNil(HomeTransactionRoute.symbols(of: tx), file: file, line: line)
        XCTAssertEqual(tx.direction, .sent, file: file, line: line)
        XCTAssertEqual(tx.signedDashAmount, -Int64(amount), file: file, line: line)
        XCTAssertNotEqual(tx.defaultTaxCategory, .internalTransfer, file: file, line: line)
        XCTAssertEqual(tx.defaultTaxCategory, .transferOut, file: file, line: line)
        XCTAssertEqual(tx.stateTitle, "Completion unknown", file: file, line: line)
        XCTAssertFalse(TaxReportGenerator.isReported(tx), file: file, line: line)
        XCTAssertFalse(tx.isPendingOwnFunding, file: file, line: line)
        XCTAssertEqual(TxDetailModel(transaction: tx).title, "Completion unknown", file: file, line: line)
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
            platformRecipients: { _, _ in [storage] },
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

        // The Platform lock's recipients are read off the refresh, then published by their own refresh.
        let deadline = Date().addingTimeInterval(2)
        while lookup.platformFundingInfo(forTxidHex: platformTxid)?.recipient == nil, Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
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
                case .externalUnnamed: XCTFail("the recipient was read")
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
        func pending(_ recipient: Data?, checking checked: Data? = Data(repeating: 9, count: 32)) throws -> Bool {
            for row in try container.mainContext.fetch(FetchDescriptor<PersistentAssetLock>()) {
                container.mainContext.delete(row)
            }
            container.mainContext.insert(PersistentAssetLock(
                outPointHex: "\(String(repeating: "c3", count: 32)):0", walletId: walletId, transactionBytes: Data(),
                fundingTypeRaw: 2, identityIndexRaw: 0, amountDuffs: Int64(amount), statusRaw: 2,
                identityRecipient: recipient))
            try container.mainContext.save()
            return DWIdentityRegistrationCoordinator.hasUnfinishedIdentityTopUp(
                walletId: walletId, identityId: checked, modelContainer: container)
        }
        XCTAssertTrue(try pending(identityId), "pays the checked identity")
        // An unknown identity counts any lock that records a recipient, as the bound branch counts any index.
        XCTAssertTrue(try pending(identityId, checking: nil), "unknown identity, a recorded recipient")
        XCTAssertFalse(try pending(nil, checking: nil), "unknown identity, no recorded recipient")
        // Platform reported it already spent: unsettled, no longer an unfinished top-up (the row stays pending).
        let walletIdHex = walletId.map { String(format: "%02x", $0) }.joined()
        let reported = Data(Data(hex: String(repeating: "c3", count: 32))!.reversed())
        AssetLockProbeStore.shared.record(txid: reported, vout: 0, walletIdHex: walletIdHex)
        defer { AssetLockProbeStore.shared.clearForWallet(walletIdHex: walletIdHex) }
        XCTAssertFalse(try pending(identityId), "reported already spent")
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
        // The snapshot builds and the reads run concurrently off the main actor: every access goes through the lock.
        final class Counts: @unchecked Sendable {
            private let lock = NSLock()
            private var builtCount = 0
            private var readCount = 0
            var builds: Int { lock.withLock { builtCount } }
            var reads: Int { lock.withLock { readCount } }
            func built() { lock.withLock { builtCount += 1 } }
            func read() { lock.withLock { readCount += 1 } }
        }
        let counts = Counts()
        let storage = Self.platformStorage
        let lookup = ShieldedTxLookup(source: .init(
            activeContainer: { container },
            buildSnapshot: { container in
                counts.built()
                return await ShieldedTxLookup.RefreshSource.live.buildSnapshot(container)
            },
            isMainnet: { false },
            isOwnIdentity: { _, _ in false },
            platformRecipients: { _, _ in
                counts.read()
                return [storage]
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
        XCTAssertEqual(counts.builds, 2, "one refresh for the burst, one when its recipients were read")
        XCTAssertEqual(counts.reads, 3, "one read per lock")

        await lookup.refresh(reason: "again")
        XCTAssertEqual(counts.reads, 3, "a lock's recipients are not read again")
    }

    /// A burst of refreshes with one slow recipients read and one nil read still publishes at once: no refresh waits
    /// on a read. The slow read runs once and is kept, though newer refreshes started meanwhile; the nil answer is not
    /// read again until a lock is saved; another wallet's lock is never read.
    @MainActor
    func testABurstWithASlowAndANilReadStillPublishesAndReadsEachLockOnce() async throws {
        let schema = DashModelContainer.schema
        let container = try ModelContainer(
            for: schema,
            configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)])
        let slowTxid = String(repeating: "f1", count: 32)
        let nilTxid = String(repeating: "f2", count: 32)
        let foreignTxid = String(repeating: "f3", count: 32)
        for (txid, owner) in [(slowTxid, walletId), (nilTxid, walletId), (foreignTxid, Data(repeating: 7, count: 32))] {
            container.mainContext.insert(PersistentAssetLock(
                outPointHex: "\(txid):0", walletId: owner, transactionBytes: Data(), fundingTypeRaw: 4,
                identityIndexRaw: 0, amountDuffs: Int64(amount), statusRaw: 1, identityRecipient: nil,
                platformAddressRecipients: Data([1])))
        }
        try container.mainContext.save()
        // The reads run concurrently off the main actor: every access goes through the lock.
        final class Reads: @unchecked Sendable {
            private let lock = NSLock()
            private var counts: [String: Int] = [:]
            private var parked: CheckedContinuation<Void, Never>?
            var byTxid: [String: Int] { lock.withLock { counts } }
            var release: CheckedContinuation<Void, Never>? { lock.withLock { parked } }
            func count(_ txid: String) { lock.withLock { counts[txid, default: 0] += 1 } }
            func park(_ continuation: CheckedContinuation<Void, Never>) { lock.withLock { parked = continuation } }
        }
        let reads = Reads()
        let storage = Self.platformStorage
        let lookup = ShieldedTxLookup(source: .init(
            activeContainer: { container },
            buildSnapshot: ShieldedTxLookup.RefreshSource.live.buildSnapshot,
            isMainnet: { false },
            isOwnIdentity: { _, _ in false },
            platformRecipients: { txid, _ in
                reads.count(txid)
                if txid == slowTxid { await withCheckedContinuation { reads.park($0) } }
                return txid == nilTxid ? nil : [storage]
            },
            isOwnPlatformAddress: { _, _ in false },
            activeWalletId: { [walletId] in walletId }))

        for round in 0..<5 { await lookup.refresh(reason: "burst-\(round)") }
        XCTAssertNotNil(lookup.platformFundingInfo(forTxidHex: slowTxid), "published without waiting on the slow read")
        // The reads run off the refresh: wait until both have started (the slow one is parked on its continuation),
        // then check none ran twice.
        let started = Date().addingTimeInterval(2)
        while (reads.release == nil || reads.byTxid[nilTxid] == nil), Date() < started {
            try await Task.sleep(for: .milliseconds(20))
        }
        // A duplicate read would start right behind them: give it the time to.
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(reads.byTxid[slowTxid], 1, "the slow read runs once across the burst")
        XCTAssertEqual(reads.byTxid[nilTxid], 1, "a nil answer is not read again")
        XCTAssertNil(reads.byTxid[foreignTxid], "another wallet's lock is never read")

        reads.release?.resume()
        let deadline = Date().addingTimeInterval(2)
        while lookup.platformFundingInfo(forTxidHex: slowTxid)?.recipient == nil, Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(lookup.platformFundingInfo(forTxidHex: slowTxid)?.recipient, .external(address: platformAddress))
        await lookup.refresh(reason: "after")
        XCTAssertEqual(reads.byTxid[slowTxid], 1, "the slow read is kept, not repeated")
        XCTAssertEqual(reads.byTxid[nilTxid], 1)
        await lookup.refresh(reason: "asset-lock-saved")
        let reread = Date().addingTimeInterval(2)
        while reads.byTxid[nilTxid] != 2, Date() < reread { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(reads.byTxid[nilTxid], 2, "a lock save lets the nil answer be read again")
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
        // Balances count only after a finished sync pass.
        container.mainContext.insert(PersistentPlatformAddressesSyncState(
            walletId: wallet, network: .testnet, syncHeight: 1, syncTimestamp: 0, lastKnownRecentBlock: 0))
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
    /// send does. An "already spent" report is unverified: nothing marks it consumed, and the row reads what the SDK
    /// stores for it (RecoveredFromChain), the same in session as after a relaunch (a snapshot rebuilt from the row).
    @MainActor
    func testOnlyAVerifiedIdentityTopUpResumeReadsTheLockConsumed() async throws {
        let recovered = AssetLockRecoveryService.recoveredFromChainStatus
        for (outcome, consumed) in [(AssetLockRecoveryService.Outcome.completed, true), (.completionUnconfirmed, false),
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
        // "Already spent": the SDK's row reads RecoveredFromChain; the session's lookup and a relaunched one agree.
        for (info, row) in [(identityLock(identityId, status: 2), identityLock(identityId, status: recovered)),
                            (platformLock(recorded: true, status: 2), platformLock(recorded: true, status: recovered))] {
            let session = ShieldedTxLookup()
            session.store([txidHex: info])
            _ = try await AssetLockRecoveryService.claimingLock(
                txidWire: txidWire, vout: 0, registry: ShieldedAssetLocksInFlight(), lookup: session,
                consumed: AssetLockRecoveryService.consumesLock) { AssetLockRecoveryService.Outcome.completionUnconfirmed }
            session.store([txidHex: row])
            let relaunched = ShieldedTxLookup()
            relaunched.store([txidHex: row])
            XCTAssertEqual(session.allEntries().first?.info.statusRaw, recovered, "\(info.fundingTypeRaw)")
            XCTAssertEqual(session.allEntries().first?.info, relaunched.allEntries().first?.info, "\(info.fundingTypeRaw)")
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
