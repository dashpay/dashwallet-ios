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
import SwiftDashSDK
import XCTest

private final class QuietDetailModel: TxDetailModel {
    override func resolveSwapExplorerLink(completion: @escaping () -> Void) {}
    override func observeSwapOrderPlaceholder(onChange: @escaping () -> Void) {}
}

/// A Core → Shielded asset lock pays someone else's Shielded address, proven, or moves the wallet's own funds; a lock
/// whose recipient's owner cannot be told now reads as an own one (as before recipients were recorded). A payment reads
/// "Sent" only once the lock is complete (consumed, or a proven Max drain), and its amount is named as what was locked. The decision is made once, in
/// `ShieldedTxLookup.resolvingRecipients`; the home row and the details read it through `Transaction`.
final class ExternalShieldedSendHistoryTests: XCTestCase {
    private typealias Info = ShieldedTxLookup.ShieldedLockInfo

    private let txidWire = Data((0..<32).map { UInt8(0x60 + $0) })
    private let walletId = Data(repeating: 1, count: 32)
    private let recipient = Data(repeating: 7, count: 43)
    private let amount: UInt64 = 25_000_000

    private var txidHex: String { Transaction.displayHex(txidWire).lowercased() }
    private var recipientAddress: String? { Bech32m.shieldedDisplayAddress(raw43: recipient, mainnet: false) }

    private func lock(recipient: Data?, fundingType: Int = 5,
                      status: Int = AssetLockRecoveryService.consumedStatus) -> Info {
        Info(amountDuffs: amount, statusRaw: status, vout: 0,
             fundingTypeRaw: fundingType, walletId: walletId, drainOperation: nil, recipientRaw43: recipient)
    }

    @MainActor
    private func resolved(_ info: Info, isOwn: Bool?) -> Info {
        let map = ShieldedTxLookup.resolvingRecipients(of: [txidHex: info], mainnet: false) { _, _ in isOwn }
        XCTAssertEqual(map.count, 1)
        return map[txidHex] ?? info
    }

    /// Runs `body` on the lock's funding transaction with `info` in the shared lookup that History and the details
    /// read, and puts the lookup back afterwards. The net-change view reads an asset lock as a move.
    @MainActor
    private func withLock(_ info: Info, shape: Shape = .withChange, _ body: (Transaction) -> Void) {
        let lookup = ShieldedTxLookup.shared
        let saved = Dictionary(uniqueKeysWithValues: lookup.allEntries().map { ($0.txidHex, $0.info) })
        defer { lookup.store(saved) }
        lookup.store([txidHex: info])
        body(Transaction(syntheticTxid: txidWire, directionRaw: shape.directionRaw, netAmount: shape.netAmount(amount),
                         fee: 1_000, contextRaw: 3, date: Date(timeIntervalSince1970: 1_800_000_000)))
    }

    /// The two ways the SDK reports a lock's funding transaction.
    private enum Shape: CaseIterable {
        /// Internal (2): the lock left change to the wallet.
        case withChange
        /// Outgoing (1) with no change output: a Max or an exact lock.
        case noChange

        var directionRaw: UInt32 {
            switch self {
            case .withChange: return 2
            case .noChange: return 1
            }
        }

        func netAmount(_ amount: UInt64) -> Int64 {
            switch self {
            case .withChange: return -1_000
            case .noChange: return -Int64(amount) - 1_000
            }
        }
    }

    /// What every History reader makes of a transaction, for comparing two readings.
    private struct Reading: Equatable {
        let direction: TransactionDirection
        let signedAmount: Int64
        let watchAmount: Int64
        let categories: Set<TransactionFilterCategory>
        let isReported: Bool
        let taxCategory: TxMetadataTaxCategory
        let route: Transaction.InternalTransferRoute?
        let title: String
        let details: String?
        let symbols: [String]?
        let detailTitle: String
        let detailIcon: Data?
        let recipientAddress: String?
    }

    @MainActor
    private func reading(of tx: Transaction) -> Reading {
        let model = QuietDetailModel(transaction: tx)
        return Reading(
            direction: tx.direction, signedAmount: tx.signedDashAmount, watchAmount: tx.appleWatchSignedAmount,
            categories: HomeViewModel.categories(of: tx, giftCardTxIds: []),
            isReported: TaxReportGenerator.isReported(tx), taxCategory: Taxes.shared.taxCategory(for: tx),
            route: tx.internalTransferRoute, title: tx.stateTitle, details: HomeTransactionRoute.details(of: tx),
            symbols: HomeTransactionRoute.symbols(of: tx).map { [$0.source, $0.destination] },
            detailTitle: model.title, detailIcon: model.icon.pngData(), recipientAddress: tx.shieldedRecipientAddress)
    }

    // MARK: - The choke point

    @MainActor
    func testAnOwnRecipientStaysAnInternalTransfer() {
        XCTAssertEqual(resolved(lock(recipient: recipient), isOwn: true).recipient, .own)
    }

    @MainActor
    func testAnExternalRecipientIsASendWithItsAddress() {
        let info = resolved(lock(recipient: recipient), isOwn: false)
        XCTAssertEqual(info.recipient, recipientAddress.map { .external(address: $0) })
        XCTAssertEqual(recipientAddress?.hasPrefix("tdash1"), true)
    }

    @MainActor
    func testALockWithoutARecordedRecipientStaysAnInternalTransfer() {
        var asked = false
        let map = ShieldedTxLookup.resolvingRecipients(of: [txidHex: lock(recipient: nil)], mainnet: false) { _, _ in
            asked = true
            return false
        }
        XCTAssertEqual(map[txidHex], lock(recipient: nil))
        XCTAssertFalse(asked, "nothing to ask about")
    }

    @MainActor
    func testAnUndecidedOwnerIsKeptApartFromBothReadings() {
        XCTAssertEqual(resolved(lock(recipient: recipient), isOwn: nil).recipient,
                       recipientAddress.map { .undecided(address: $0) })
    }

    @MainActor
    func testOnlyAShieldedLockIsResolved() {
        XCTAssertNil(resolved(lock(recipient: recipient, fundingType: 4), isOwn: false).recipient)
    }

    /// The consumed overlay rebuilds the entry: it keeps the recipient.
    @MainActor
    func testAConsumedMarkKeepsTheRecipient() {
        let lookup = ShieldedTxLookup()
        lookup.store([txidHex: resolved(lock(recipient: recipient), isOwn: false)])
        lookup.markConsumed(txidWire: txidWire)
        XCTAssertEqual(lookup.info(forTxidHex: txidHex)?.recipient, recipientAddress.map { .external(address: $0) })
    }

    // MARK: - Transaction

    @MainActor
    func testTheTransactionOfAnExternalSendReadsAsSent() {
        withLock(resolved(lock(recipient: recipient), isOwn: false)) { tx in
            XCTAssertEqual(tx.shieldedRecipientAddress, recipientAddress)
            XCTAssertNil(tx.internalTransferRoute)
            XCTAssertEqual(tx.direction, .sent)
            XCTAssertEqual(tx.stateTitle, String(localized: "Sent", comment: ""))
            XCTAssertEqual(tx.signedDashAmount, -Int64(amount))
        }
    }

    @MainActor
    func testTheTransactionOfAnOwnTransferStaysAnInternalTransfer() {
        for info in [resolved(lock(recipient: recipient), isOwn: true), lock(recipient: nil)] {
            withLock(info) { tx in
                XCTAssertNil(tx.shieldedRecipientAddress)
                XCTAssertEqual(tx.internalTransferRoute, .coreToShielded)
                XCTAssertEqual(tx.direction, .moved)
                XCTAssertEqual(tx.stateTitle, String(localized: "Internal Transfer", comment: ""))
                XCTAssertEqual(tx.signedDashAmount, Int64(amount))
            }
        }
    }

    /// Core confirms the lock before Platform credits the recipient: until Platform consumed it, the payment is
    /// sending, whatever Core's state.
    @MainActor
    func testAnExternalSendWhoseLockIsNotConsumedReadsAsSending() {
        for status in [1, 2, 3, 5] {
            withLock(resolved(lock(recipient: recipient, status: status), isOwn: false)) { tx in
                XCTAssertEqual(tx.direction, .sent, "\(status)")
                XCTAssertEqual(tx.stateTitle, String(localized: "Sending", comment: ""), "\(status)")
            }
        }
    }

    /// A complete lock, consumed (4) or a proven Max drain (DrainCompleted, 6), reads as a payment sent at every
    /// reader, whichever way the SDK reports the funding transaction.
    @MainActor
    func testACompleteExternalLockReadsSentEverywhere() {
        for status in [AssetLockStatus.consumed, .drainCompleted] {
            for shape in Shape.allCases {
                withLock(resolved(lock(recipient: recipient, status: status.rawValue), isOwn: false), shape: shape) { tx in
                    let label = "\(status) \(shape)"
                    XCTAssertEqual(tx.stateTitle, String(localized: "Sent", comment: ""), label)
                    XCTAssertEqual(tx.direction, .sent, label)
                    XCTAssertFalse(tx.isPendingShieldedTransfer, label)
                    XCTAssertTrue(HomeViewModel.categories(of: tx, giftCardTxIds: []).contains(.sent), label)
                    XCTAssertTrue(TaxReportGenerator.isReported(tx), label)
                    XCTAssertEqual(HomeTransactionRoute.details(of: tx),
                                   recipientAddress.map { String($0.prefix(6)) + "…" + String($0.suffix(6)) }, label)
                    let model = QuietDetailModel(transaction: tx)
                    XCTAssertEqual(model.title, String(localized: "Amount locked", comment: ""), label)
                    XCTAssertEqual(toRow(of: model), recipientAddress, label)
                }
            }
        }
    }

    /// Every other reader of a lock's completion uses the same predicate: the recovery pass skips a lock reported
    /// complete since it was listed, the details' status reads Completed, for a consumed and a drained lock alike.
    @MainActor
    func testEveryCompletionReaderTakesADrainedLockAsComplete() {
        for status in [AssetLockStatus.consumed, .drainCompleted] {
            let lookup = ShieldedTxLookup()
            lookup.store([txidHex: lock(recipient: nil, status: status.rawValue)])
            XCTAssertTrue(AssetLockRecoveryService.isReportedComplete(txidWire: txidWire, in: lookup), "\(status)")
            XCTAssertEqual(TxDetailModel.lockStatusText(status.rawValue),
                           String(localized: "Completed", comment: ""), "\(status)")
        }
        let lookup = ShieldedTxLookup()
        lookup.store([txidHex: lock(recipient: nil, status: AssetLockStatus.chainLocked.rawValue)])
        XCTAssertFalse(AssetLockRecoveryService.isReportedComplete(txidWire: txidWire, in: lookup))
    }

    /// A snapshot that shows the lock complete, consumed or drained, clears the consumed mark: a later snapshot is read
    /// as it is.
    @MainActor
    func testACompleteSnapshotPrunesTheConsumedMark() {
        for status in [AssetLockStatus.consumed, .drainCompleted] {
            let lookup = ShieldedTxLookup()
            lookup.store([txidHex: lock(recipient: nil, status: AssetLockStatus.chainLocked.rawValue)])
            lookup.markConsumed(txidWire: txidWire)
            lookup.store([txidHex: lock(recipient: nil, status: status.rawValue)])
            lookup.store([txidHex: lock(recipient: nil, status: AssetLockStatus.chainLocked.rawValue)])
            XCTAssertEqual(lookup.info(forTxidHex: txidHex)?.statusRaw, AssetLockStatus.chainLocked.rawValue, "\(status)")
        }
    }

    /// An undecided owner reads exactly as a lock without a recorded recipient (the reading before recipients were
    /// recorded) at every History reader, whichever way the SDK reports the funding transaction.
    @MainActor
    func testAnUndecidedOwnerReadsAsAnOwnLockEverywhere() {
        for shape in Shape.allCases {
            var base: Reading?
            withLock(lock(recipient: nil), shape: shape) { base = reading(of: $0) }
            withLock(resolved(lock(recipient: recipient), isOwn: nil), shape: shape) { tx in
                XCTAssertEqual(reading(of: tx), base, "\(shape)")
                XCTAssertEqual(tx.internalTransferRoute, .coreToShielded, "\(shape)")
                XCTAssertTrue(HomeViewModel.categories(of: tx, giftCardTxIds: []).contains(.shieldedSent), "\(shape)")
            }
            withLock(resolved(lock(recipient: recipient), isOwn: true), shape: shape) { tx in
                XCTAssertEqual(reading(of: tx), base, "\(shape): own")
            }
        }
    }

    /// A proven external recipient reads as a send whichever way the SDK reports the funding transaction.
    @MainActor
    func testAnExternalRecipientIsASendInEveryShape() {
        for shape in Shape.allCases {
            withLock(resolved(lock(recipient: recipient), isOwn: false), shape: shape) { tx in
                XCTAssertEqual(tx.direction, .sent, "\(shape)")
                XCTAssertLessThan(tx.signedDashAmount, 0, "\(shape)")
                XCTAssertNil(tx.internalTransferRoute, "\(shape)")
                XCTAssertEqual(tx.stateTitle, String(localized: "Sent", comment: ""), "\(shape)")
                XCTAssertTrue(HomeViewModel.categories(of: tx, giftCardTxIds: []).contains(.sent), "\(shape)")
                XCTAssertTrue(TaxReportGenerator.isReported(tx), "\(shape)")
                XCTAssertEqual(tx.shieldedRecipientAddress, recipientAddress, "\(shape)")
            }
        }
    }

    /// A payment to someone else's Shielded address whose lock carries the CoinJoin mixing flag is in the tax CSV and
    /// reads as a send, not as mixing, at every History reader; an own or undecided lock with the flag stays out of
    /// the CSV.
    @MainActor
    func testACoinJoinFundedExternalSendIsInTheTaxReport() {
        for shape in Shape.allCases {
            withLock(resolved(lock(recipient: recipient), isOwn: false), shape: shape) { tx in
                tx.sdkCoinJoinMixing = true
                XCTAssertTrue(TaxReportGenerator.isReported(tx), "\(shape)")
                XCTAssertFalse(tx.isCoinJoinMixing, "\(shape)")
                XCTAssertEqual(tx.direction, .sent, "\(shape)")
                XCTAssertNil(tx.internalTransferRoute, "\(shape)")
                XCTAssertTrue(HomeViewModel.categories(of: tx, giftCardTxIds: []).contains(.sent), "\(shape)")
                XCTAssertEqual(tx.shieldedRecipientAddress, recipientAddress, "\(shape)")
            }
            for isOwn in [true, nil] as [Bool?] {
                withLock(resolved(lock(recipient: recipient), isOwn: isOwn), shape: shape) { tx in
                    tx.sdkCoinJoinMixing = true
                    XCTAssertFalse(TaxReportGenerator.isReported(tx), "\(shape) own=\(String(describing: isOwn))")
                }
            }
        }
    }

    // MARK: - Home row

    @MainActor
    func testTheHomeRowOfAnExternalSendShowsTheShortRecipient() {
        withLock(resolved(lock(recipient: recipient), isOwn: false)) { tx in
            let address = recipientAddress ?? ""
            XCTAssertEqual(HomeTransactionRoute.details(of: tx),
                           String(address.prefix(6)) + "…" + String(address.suffix(6)))
            XCTAssertNil(HomeTransactionRoute.symbols(of: tx), "the sent icon, not the route pair")
        }
    }

    @MainActor
    func testTheHomeRowOfAnOwnTransferShowsTheRoute() {
        withLock(resolved(lock(recipient: recipient), isOwn: true)) { tx in
            XCTAssertEqual(HomeTransactionRoute.details(of: tx),
                           String(localized: "Transparent → Shielded", comment: ""))
            XCTAssertNotNil(HomeTransactionRoute.symbols(of: tx))
        }
    }

    // MARK: - Details

    private func toRow(of model: TxDetailModel) -> String? {
        model.shieldedInfo().first { $0.title == String(localized: "To", comment: "") }?.plainDetail
    }

    @MainActor
    func testTheDetailsOfAnExternalSendNameTheRecipient() {
        withLock(resolved(lock(recipient: recipient), isOwn: false)) { tx in
            let model = QuietDetailModel(transaction: tx)
            XCTAssertEqual(model.title, String(localized: "Amount locked", comment: ""),
                           "the lock carries the pool fee, so it is not what the recipient received")
            XCTAssertEqual(toRow(of: model), recipientAddress)
        }
    }

    @MainActor
    func testTheDetailsOfAnOwnTransferNameTheShieldedBalance() {
        withLock(lock(recipient: nil)) { tx in
            let model = QuietDetailModel(transaction: tx)
            XCTAssertEqual(model.title, String(localized: "Internal Transfer", comment: ""))
            XCTAssertEqual(toRow(of: model), String(localized: "Shielded balance", comment: ""))
        }
    }
}
