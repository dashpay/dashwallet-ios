import SQLite
import SwiftDashSDK
import XCTest
@testable import dashpay

/// The Home rows of what an app moves through `dashpay://sign`.
@MainActor
final class AppSignHistoryTests: XCTestCase {
    private let walletId = Data(repeating: 0x5A, count: 32)
    private let transactionId = Data(repeating: 9, count: 32)
    private let identity = Data(repeating: 0x0B, count: 32)
    private let sentAt = Date(timeIntervalSince1970: 1_800_000_000)
    private let platformAddress = "tdash1kq3zyg3zyg3zyg3zyg3zyg3zyg3zyg3zygepghrz"
    private var dao: CreditSendActivityDAO!

    override func setUp() async throws {
        let connection = try Connection(.inMemory)
        try AddCreditSendActivityTable().migrateDatabase(connection)
        try AddCoreFeeToCreditSendActivity().migrateDatabase(connection)
        dao = CreditSendActivityDAO(connection: { connection }, postWrite: {})
    }

    private var records: [CreditSendRecord] { dao.records(walletId: walletId, scope: "testnet") }

    private func record(_ moves: [AppSignMove], isOwn: Bool = false) {
        AppSignHistory.record(
            moves, transactionId: transactionId, walletId: walletId, scope: "testnet", isOwn: { _, _ in isOwn }, dao: dao, now: sentAt)
    }

    private func item(_ record: CreditSendRecord, _ recipient: CreditSendActivityItem.Recipient? = nil) -> CreditSendActivityItem {
        CreditSendActivityItem(record: record, recipient: recipient)
    }

    func testATransferIsSentWithTheNameTheWalletKnows() throws {
        record([AppSignMove(destination: .identity(identity), credits: 2_000)])
        let row = try XCTUnwrap(records.first)
        XCTAssertNotNil(item(row).trailingStatusText, "until its result is known")
        let sent = String(localized: "Sent", comment: "")
        XCTAssertEqual(item(row).title, sent)
        XCTAssertEqual(item(row).detailsText, ShieldedActivityItem.shortAddress(identity.toBase58String()))
        XCTAssertEqual(item(row, .init(name: "bob", isContact: false)).title, sent)
        XCTAssertEqual(item(row, .init(name: "bob", isContact: false)).detailsText, "bob")
        XCTAssertNotEqual(item(row, .init(name: "bob", isContact: true)).title, sent)
        XCTAssertTrue(item(row, .init(name: "bob", isContact: true)).title.contains("bob"))
        XCTAssertEqual(item(row).signedDashAmount, -2)
    }

    /// The user may have switched to another wallet by then.
    func testWhoseADestinationIsIsAskedForTheWalletThatSigned() {
        var asked: [Data] = []
        AppSignHistory.record(
            [AppSignMove(destination: .identity(identity), credits: 2_000)], transactionId: transactionId, walletId: walletId,
            scope: "testnet", isOwn: { asked.append($1); return true }, dao: dao, now: sentAt)
        XCTAssertEqual(asked, [walletId])
    }

    func testEachRecipientHasARowAndTheyEndTogether() {
        let moves = [
            AppSignMove(destination: .platformAddress(platformAddress), credits: 2_000),
            AppSignMove(destination: .coreAddress("yP8A3cbdxRtLRduy5mXDsBnJtMzHWs6ZXr"), credits: 3_000),
        ]
        record(moves)
        record(moves)
        XCTAssertEqual(records.count, 2, "sent again, it is the same transaction")
        AppSignHistory.settle(transactionId: transactionId, as: .sent, dao: dao)
        XCTAssertEqual(Set(records.map(\.status)), [.pending])
        AppSignHistory.settle(transactionId: transactionId, as: .confirmed, dao: dao)
        XCTAssertEqual(Set(records.map(\.status)), [.sent])
    }

    func testWhatWasNotSentLeavesNoRow() {
        record([AppSignMove(destination: .identity(identity), credits: 2_000)])
        AppSignHistory.settle(transactionId: transactionId, as: .signed, dao: dao)
        XCTAssertEqual(records.count, 0)
        record([AppSignMove(destination: .shielded, credits: 1), AppSignMove(destination: .registeredPayout, credits: 1)])
        XCTAssertEqual(records.count, 0, "no recipient to name")
    }

    /// An own transfer is one row: its arrival is not a payment from someone.
    func testAnOwnTransferHidesItsArrival() throws {
        record([AppSignMove(destination: .platformAddress(platformAddress), credits: 2_000)], isOwn: true)
        XCTAssertEqual(
            item(try XCTUnwrap(records.first)).title,
            String(localized: "Internal Transfer", comment: "Transaction within the wallet, transfer of own funds"))
        func payment(_ id: Int64, _ duffs: Int64, _ seconds: TimeInterval) -> PlatformAddressActivityItem {
            PlatformAddressActivityItem(record: PlatformAddressActivityRecord(
                id: id, walletId: walletId, networkRaw: 1, address: platformAddress.uppercased(), amountDuffs: duffs,
                balanceAfterDuffs: 9, observedAt: sentAt.addingTimeInterval(seconds)))
        }
        let payments = [payment(1, 2, -5), payment(2, 2, 5), payment(3, 2, 6), payment(4, 3, 7)]
        XCTAssertEqual(AppSignArrivals.withoutOwnSends(payments, records).map(\.recordId), [1, 3, 4])
        XCTAssertEqual(AppSignArrivals.withoutOwnSends(payments, []).count, 4)
    }

    // MARK: - Withdrawals

    private static let ownAddress = "yP8A3cbdxRtLRduy5mXDsBnJtMzHWs6ZXr"

    /// 0.0005 DASH, withdrawn at 144 duffs a byte.
    private func withdraw() throws -> CreditSendRecord {
        record([AppSignMove(destination: .coreAddress(Self.ownAddress), credits: 50_000_000, coreFeeDuffs: 27_360)], isOwn: true)
        return try XCTUnwrap(records.first)
    }

    private func receipt(
        _ id: UInt8, _ duffs: Int64, after seconds: TimeInterval = 60, kind: UInt8 = TransactionTypeKind.assetUnlock.rawValue
    ) -> Transaction {
        Transaction(
            syntheticTxid: Data(repeating: id, count: 32), directionRaw: 0, netAmount: duffs, fee: nil, contextRaw: 3,
            date: sentAt.addingTimeInterval(seconds), outputAddresses: [Self.ownAddress], typeKind: kind)
    }

    func testAPayoutIsTheWithdrawnAmountLessTheCoreFeeAtMost() throws {
        let send = try withdraw()
        for (duffs, isPayout) in [(22_639, false), (22_640, true), (50_000, true), (50_001, false), (0, false)] as [(Int64, Bool)] {
            XCTAssertEqual(AppSignArrivals.isPayout(addresses: [Self.ownAddress], duffs: duffs, of: send), isPayout, "\(duffs)")
        }
        XCTAssertFalse(AppSignArrivals.isPayout(addresses: ["yXd"], duffs: 22_640, of: send))
    }

    /// A payment to the same address that comes first is someone's, whatever
    /// its amount: it does not end the pending row, and it is announced.
    func testAnotherPaymentIsNotTakenForThePayout() throws {
        let sends = [try withdraw()]
        defer { _ = AppSignArrivals.withoutPaidOut([], coreTransactions: []) }
        let payout = receipt(2, 22_640, after: 600)
        let others = [
            receipt(1, 10_000), receipt(4, 30_000, kind: TransactionTypeKind.standard.rawValue), receipt(5, 30_000, kind: 0xFF),
        ]
        for other in others {
            XCTAssertEqual(AppSignArrivals.withoutPaidOut(sends, coreTransactions: [other]).count, 1, "still on its way")
            XCTAssertFalse(other.isIdentityWithdrawalReceipt)
            XCTAssertFalse(AppSignArrivals.paysOut(other, anyOf: sends))
            XCTAssertEqual(HomeViewModel.categories(of: other, giftCardTxIds: []), [.received])
        }

        XCTAssertTrue(AppSignArrivals.paysOut(payout, anyOf: sends), "a notification does not wait for Home")
        XCTAssertEqual(AppSignArrivals.withoutPaidOut(sends, coreTransactions: others + [payout]).count, 0)
        XCTAssertFalse(others.contains(where: \.isIdentityWithdrawalReceipt))
        XCTAssertTrue(payout.isIdentityWithdrawalReceipt)
        XCTAssertFalse(HomeViewModel.categories(of: payout, giftCardTxIds: []).contains(.received))
        XCTAssertFalse(AppSignArrivals.paysOut(receipt(3, 22_640, after: 900), anyOf: sends), "one payout for each withdrawal")
    }

    func testTheLedgerKeepsItsRowsWhenItGetsTheCoreFee() throws {
        let connection = try Connection(.inMemory)
        try AddCreditSendActivityTable().migrateDatabase(connection)
        dao = CreditSendActivityDAO(connection: { connection }, postWrite: {})
        record([AppSignMove(destination: .identity(identity), credits: 2_000)])
        let before = records
        XCTAssertEqual(before.count, 1)

        try AddCoreFeeToCreditSendActivity().migrateDatabase(connection)
        XCTAssertEqual(records, before)
        XCTAssertNil(records.first?.coreFeeDuffs)
        AppSignHistory.record(
            [AppSignMove(destination: .coreAddress(Self.ownAddress), credits: 50_000_000, coreFeeDuffs: 27_360)],
            transactionId: Data(repeating: 8, count: 32), walletId: walletId, scope: "testnet", isOwn: { _, _ in true }, dao: dao,
            now: sentAt.addingTimeInterval(1))
        XCTAssertEqual(records.map(\.coreFeeDuffs), [27_360, nil])
        XCTAssertEqual(records.last, before.first)
    }

    func testACoreTopUpIsRememberedForItsWallet() throws {
        let suite = "AppSignCoreTopUps"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        AppSignCoreTopUps(defaults: defaults).insert(transactionId, walletIdHex: "aa")
        let reopened = AppSignCoreTopUps(defaults: defaults)
        XCTAssertTrue(reopened.contains(transactionId, walletIdHex: "aa"))
        XCTAssertFalse(reopened.contains(transactionId, walletIdHex: "bb"))
        reopened.clearForWallet(walletIdHex: "aa")
        XCTAssertFalse(AppSignCoreTopUps(defaults: defaults).contains(transactionId, walletIdHex: "aa"))
    }

    func testAWipeRemovesTheRows() throws {
        record([AppSignMove(destination: .identity(identity), credits: 2_000)])
        XCTAssertTrue(SwiftDashSDKWalletWiper.eraseCreditSendHistory(dao))
        XCTAssertEqual(records.count, 0)
    }
}
