//
//  TransactionDirectionTests.swift
//  DashWalletTests
//

import Combine
import Foundation
import SwiftData
import UIKit
import XCTest
@testable import SwiftDashSDK
@testable import dashpay

final class TransactionDirectionTests: XCTestCase {
    func testSharedTransactionUsesOnlyTheSelectedWalletAccounting() {
        let sender = Data(repeating: 1, count: 32)
        let recipient = Data(repeating: 2, count: 32)
        let row = PersistentTransaction(txid: Data(repeating: 3, count: 32), transactionData: Data(),
                                        direction: 0, netAmount: 999)
        let change = PersistentTxo(transaction: row, vout: 0, amount: 5, address: "change")
        change.walletId = sender
        let payment = PersistentTxo(transaction: row, vout: 1, amount: 100, address: "recipient")
        payment.walletId = recipient
        row.outputs = [change, payment]
        let sent = PersistentTransactionAccounting(walletId: sender, txid: row.txid, netAmount: -110,
                                                   direction: 1, fee: 10, transaction: row)
        let received = PersistentTransactionAccounting(walletId: recipient, txid: row.txid, netAmount: 100,
                                                       direction: 0, fee: nil, transaction: row)
        row.walletAccounting = [received]
        let pending = Transaction(persistentTransaction: row, walletId: sender)
        XCTAssertNil(pending.sdkNetAmount)
        XCTAssertEqual(pending.direction, .notAccountFunds)
        let detail = TxDetailModel(transaction: pending)
        XCTAssertEqual(detail.dashAmountString(with: .systemFont(ofSize: 16)).string, TxDetailModel.missingValue)
        XCTAssertEqual(detail.title, String(localized: "Amount unavailable"))
        XCTAssertFalse(detail.applyAccounting(Transaction(persistentTransaction: row, walletId: recipient)))
        for order in [[sent, received], [received, sent]] {
            row.walletAccounting = order
            let a = Transaction(persistentTransaction: row, walletId: sender)
            let b = Transaction(persistentTransaction: row, walletId: recipient)
            XCTAssertEqual(a.direction, .sent)
            XCTAssertEqual(a.signedDashAmount, -100)
            XCTAssertEqual(a.feeUsed, 10)
            XCTAssertEqual(b.direction, .received)
            XCTAssertEqual(b.signedDashAmount, 100)
            XCTAssertEqual(b.feeUsed, 0)
        }
        XCTAssertNil(pending.sdkNetAmount)
        XCTAssertTrue(detail.applyAccounting(Transaction(persistentTransaction: row, walletId: sender)))
        XCTAssertEqual(detail.transaction.signedDashAmount, -100)
        XCTAssertNotEqual(detail.dashAmountString(with: .systemFont(ofSize: 16)).string, TxDetailModel.missingValue)
        XCTAssertEqual(detail.title, TransactionDirection.sent.title)
    }

    /// The sender's and the receiver's wallets are both on this device, so the
    /// store holds two payment rows under one txid.
    @MainActor
    func testContactPaymentBetweenTwoWalletsOnTheDeviceReadsFromEachSide() throws {
        for sentRowFirst in [true, false] {
            let store = try PaymentStore()
            defer { store.close() }
            let sender = store.addIdentity(1, walletByte: 11)
            let receiver = store.addIdentity(2, walletByte: 12)
            let row = store.addTransaction(3, accounting: [
                (walletByte: 11, netAmount: -4_000_226, direction: 1, fee: 226),
                (walletByte: 12, netAmount: 4_000_000, direction: 0, fee: nil)
            ])
            store.addProfile(owner: sender, contact: receiver.identityId, name: "Receiver")
            store.addProfile(owner: receiver, contact: sender.identityId, name: "Sender")
            let writes = [
                { try store.addPayment(owner: sender, contact: receiver.identityId, row, 4_000_000, .sent) },
                { try store.addPayment(owner: receiver, contact: sender.identityId, row, 4_000_000, .received) }
            ]
            for write in sentRowFirst ? writes : writes.reversed() { try write() }
            store.publish()

            let sent = Transaction(persistentTransaction: row, walletId: Data(repeating: 11, count: 32))
            XCTAssertEqual(sent.direction, .sent, "sent row first: \(sentRowFirst)")
            XCTAssertEqual(sent.signedDashAmount, -4_000_000)
            XCTAssertEqual(sent.dashPayPayment?.counterpartyIdentityId, receiver.identityId)
            XCTAssertEqual(sent.dashPayPayment?.titleName, "Receiver")
            XCTAssertEqual(TxDetailModel(transaction: sent).contactParty?.isOutgoing, true)

            let received = Transaction(persistentTransaction: row, walletId: Data(repeating: 12, count: 32))
            XCTAssertEqual(received.direction, .received, "sent row first: \(sentRowFirst)")
            XCTAssertEqual(received.signedDashAmount, 4_000_000)
            XCTAssertEqual(received.dashPayPayment?.counterpartyIdentityId, sender.identityId)
            XCTAssertEqual(received.dashPayPayment?.titleName, "Sender")
            XCTAssertEqual(TxDetailModel(transaction: received).contactParty?.isOutgoing, false)
        }
    }

    /// A payment only the other wallet recorded says nothing about this one.
    @MainActor
    func testAnotherWalletsPaymentRowLeavesTheWalletsOwnAccounting() throws {
        let store = try PaymentStore()
        defer { store.close() }
        let sender = store.addIdentity(1, walletByte: 11)
        let row = store.addTransaction(3, accounting: [
            (walletByte: 12, netAmount: 4_000_000, direction: 0, fee: nil)
        ])
        try store.addPayment(owner: sender, contact: Data(repeating: 2, count: 32), row, 4_000_000, .sent)
        store.publish()

        let received = Transaction(persistentTransaction: row, walletId: Data(repeating: 12, count: 32))
        XCTAssertNil(received.dashPayPayment)
        XCTAssertEqual(received.direction, .received)
        XCTAssertEqual(received.signedDashAmount, 4_000_000)
    }

    /// The alias and the cached profile are the paying identity's own.
    @MainActor
    func testTwoWalletsPayingOneContactKeepTheirOwnNamesForIt() throws {
        for firstWalletWritesFirst in [true, false] {
            let store = try PaymentStore()
            defer { store.close() }
            let contact = Data(repeating: 9, count: 32)
            let owners = [store.addIdentity(1, walletByte: 11), store.addIdentity(2, walletByte: 12)]
            let rows = [
                store.addTransaction(3, accounting: [(walletByte: 11, netAmount: -1_226, direction: 1, fee: 226)]),
                store.addTransaction(4, accounting: [(walletByte: 12, netAmount: -2_226, direction: 1, fee: 226)])
            ]
            for index in firstWalletWritesFirst ? [0, 1] : [1, 0] {
                store.addAlias(owner: owners[index], contact: contact, alias: "alias \(index)")
                store.addProfile(owner: owners[index], contact: contact, name: "name \(index)")
                try store.addPayment(owner: owners[index], contact: contact, rows[index], 1_000, .sent)
            }
            store.publish()

            for index in [0, 1] {
                let tx = Transaction(persistentTransaction: rows[index],
                                     walletId: Data(repeating: UInt8(11 + index), count: 32))
                XCTAssertEqual(tx.dashPayPayment?.counterpartyAlias, "alias \(index)")
                XCTAssertEqual(tx.dashPayPayment?.counterpartyName, "name \(index)")
            }
        }
    }

    /// Both identities belong to one wallet: the amount never left it.
    @MainActor
    func testPaymentBetweenTwoIdentitiesOfOneWalletIsAMove() throws {
        for sentRowFirst in [true, false] {
            let store = try PaymentStore()
            defer { store.close() }
            let payer = store.addIdentity(1, walletByte: 11)
            let payee = store.addIdentity(2, walletByte: 11)
            let row = store.addTransaction(3, accounting: [(walletByte: 11, netAmount: -226, direction: 2, fee: 226)])
            let writes = [
                { try store.addPayment(owner: payer, contact: payee.identityId, row, 1_000, .sent) },
                { try store.addPayment(owner: payee, contact: payer.identityId, row, 1_000, .received) }
            ]
            // The two rows are stored independently, so either can be alone for a while.
            for write in sentRowFirst ? writes : writes.reversed() {
                try write()
                store.publish()

                let tx = Transaction(persistentTransaction: row, walletId: Data(repeating: 11, count: 32))
                XCTAssertNil(tx.dashPayPayment, "sent row first: \(sentRowFirst)")
                XCTAssertEqual(tx.direction, .moved)
            }
        }
    }

    /// The screen's header is worked out from the transaction as it is at each
    /// rebuild: once the accounting lands, a rebuild shows the amount and the
    /// direction, with nothing kept from the transaction opened without them.
    @MainActor
    func testTheHeaderFollowsTheTransactionOnceItsAccountingLands() {
        let sender = Data(repeating: 1, count: 32)
        let row = PersistentTransaction(txid: Data(repeating: 3, count: 32), transactionData: Data(),
                                        direction: 0, netAmount: 999)
        // The sender's own output: the SDK shows a transaction only to a wallet that takes part in it.
        let change = PersistentTxo(transaction: row, vout: 0, amount: 5, address: "change")
        change.walletId = sender
        let payment = PersistentTxo(transaction: row, vout: 1, amount: 100, address: "recipient")
        row.outputs = [change, payment]
        let pending = Transaction(persistentTransaction: row, walletId: sender)
        XCTAssertTrue(pending.isAwaitingAccounting)
        let detail = TxDetailModel(transaction: pending)
        let viewModel = TxDetailViewModel(model: detail, recoveryInputs: Empty().eraseToAnyPublisher())

        viewModel.rebuild()
        XCTAssertEqual(viewModel.header?.dashAmount, TxDetailModel.missingValue)
        XCTAssertEqual(viewModel.header?.title, String(localized: "Amount unavailable"))

        row.walletAccounting = [PersistentTransactionAccounting(walletId: sender, txid: row.txid, netAmount: -110,
                                                                direction: 1, fee: 10, transaction: row)]
        XCTAssertTrue(detail.applyAccounting(Transaction(persistentTransaction: row, walletId: sender)))
        viewModel.rebuild()

        XCTAssertNotEqual(viewModel.header?.dashAmount, TxDetailModel.missingValue)
        XCTAssertEqual(viewModel.header?.title, TransactionDirection.sent.title)
    }

    /// A payment between two wallets on the device is one transaction with a
    /// rate of its own in each (ADR-0105).
    @MainActor
    func testTheHeaderShowsTheFiatValueOfTheWalletTheTransactionWasOpenedFrom() async throws {
        let wallets = [Data(repeating: 0xE1, count: 32), Data(repeating: 0xE2, count: 32)]
        let row = PersistentTransaction(txid: Data((0 ..< 32).map { _ in UInt8.random(in: 0 ... 255) }), transactionData: Data())
        row.outputs = wallets.enumerated().map { vout, wallet in
            let output = PersistentTxo(transaction: row, vout: UInt32(vout), amount: 1, address: "own \(vout)")
            output.walletId = wallet
            return output
        }
        row.walletAccounting = wallets.map {
            PersistentTransactionAccounting(walletId: $0, txid: row.txid, netAmount: -100_000_010,
                                            direction: 1, fee: 10, transaction: row)
        }
        let dao = TransactionMetadataDAOImpl.shared
        for (wallet, rate) in zip(wallets, [20, 50]) {
            let transaction = Transaction(persistentTransaction: row, walletId: wallet)
            var metadata = TransactionMetadata(txHash: transaction.txHashData, walletId: wallet)
            metadata.update(rate: rate, currency: "USD", maximumFractionDigits: 0)
            dao.create(dto: metadata)
        }
        addTeardownBlock {
            for wallet in wallets { dao.delete(dto: TransactionMetadata(txHash: row.txid, walletId: wallet)) }
        }

        for (wallet, value) in zip(wallets, [20, 50] as [NSNumber]) {
            let detail = TxDetailModel(transaction: Transaction(persistentTransaction: row, walletId: wallet))
            let viewModel = TxDetailViewModel(model: detail, recoveryInputs: Empty().eraseToAnyPublisher())
            viewModel.start()
            for _ in 0 ..< 200 where viewModel.header?.fiatAmount == " " {
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            XCTAssertEqual(viewModel.header?.fiatAmount,
                           NumberFormatter.fiatFormatter(currencyCode: "USD").string(from: value))
        }
    }

    func testSharedMixingRoundUsesEachWalletsRoles() {
        let mixer = PersistentWallet(walletId: Data(repeating: 1, count: 32))
        let receiver = PersistentWallet(walletId: Data(repeating: 2, count: 32))
        let row = PersistentTransaction(txid: Data(repeating: 4, count: 32), transactionData: Data())
        row.transactionTypeKind = TransactionTypeKind.coinJoin.rawValue
        let mixed = PersistentTxo(transaction: row, vout: 0, amount: 1, address: "mix")
        mixed.account = PersistentAccount(wallet: mixer, accountType: 1, accountIndex: 0, accountTypeName: "CoinJoin")
        let standard = PersistentTxo(transaction: row, vout: 1, amount: 1, address: "receive")
        standard.account = PersistentAccount(wallet: receiver, accountType: PersistentAccount.standardAccountType,
                                             accountIndex: 0, accountTypeName: "Standard")
        mixed.walletId = mixer.walletId
        standard.walletId = receiver.walletId
        row.outputs = [mixed, standard]
        XCTAssertTrue(SwiftDashSDKWalletSource.isCoinJoinMixingTx(row, walletId: mixer.walletId))
        XCTAssertFalse(SwiftDashSDKWalletSource.isCoinJoinMixingTx(row, walletId: receiver.walletId))
        let tx = Transaction(persistentTransaction: row, walletId: receiver.walletId)
        XCTAssertEqual(tx.ownedOutputAddresses, ["receive"])
    }

    func testFFIDirectionMapping() {
        XCTAssertEqual(makeTransaction(directionRaw: 0, netAmount: 100).direction, .received)
        XCTAssertEqual(makeTransaction(directionRaw: 1, netAmount: -110, fee: 10).direction, .sent)
        XCTAssertEqual(makeTransaction(directionRaw: 2, netAmount: 0).direction, .moved)
        XCTAssertEqual(makeTransaction(directionRaw: 3, netAmount: -10, fee: 10).direction, .sent)
    }

    func testUnknownFFIDirectionFallsBackToNetAmountSign() {
        XCTAssertEqual(makeTransaction(directionRaw: .max, netAmount: 1).direction, .received)
        XCTAssertEqual(makeTransaction(directionRaw: .max, netAmount: 0).direction, .received)
        XCTAssertEqual(makeTransaction(directionRaw: .max, netAmount: -1).direction, .sent)
    }

    func testOutgoingFeeOnlySelfSendIsMoved() {
        let transaction = makeTransaction(directionRaw: 1, netAmount: -10, fee: 10)

        XCTAssertEqual(transaction.direction, .moved)
        XCTAssertEqual(transaction.dashAmount, 0)
        XCTAssertEqual(transaction.signedDashAmount, 0)
    }

    func testSentAndReceivedAmountsKeepTheirSigns() {
        let received = makeTransaction(directionRaw: 0, netAmount: 125)
        let sent = makeTransaction(directionRaw: 1, netAmount: -125, fee: 25)

        XCTAssertEqual(received.dashAmount, 125)
        XCTAssertEqual(received.signedDashAmount, 125)
        XCTAssertEqual(sent.dashAmount, 100)
        XCTAssertEqual(sent.signedDashAmount, -100)
    }

    func testPresentationAndDefaultTaxCategories() {
        assertPresentation(
            .sent,
            titleKey: "Amount Sent",
            symbol: "-",
            iconName: "tx.item.sent.icon",
            taxCategory: .transferOut)
        assertPresentation(
            .received,
            titleKey: "Amount received",
            symbol: "+",
            iconName: "tx.item.received.icon",
            taxCategory: .transferIn)
        assertPresentation(
            .moved,
            titleKey: "Moved to Address",
            symbol: "",
            iconName: "tx.item.internal.icon",
            taxCategory: .expense)
        assertPresentation(
            .notAccountFunds,
            titleKey: "Registered Masternode",
            symbol: "",
            iconName: "tx.item.received.icon",
            taxCategory: .unknown)
    }

    func testInternalTransferDefaultTaxCategory() {
        // A plain self-send (`.moved` ⇒ coreToCore route) defaults to the
        // dedicated Internal Transfer category instead of the direction's
        // Expense fallback.
        let selfSend = makeTransaction(directionRaw: 2, netAmount: 0)
        XCTAssertEqual(selfSend.internalTransferRoute, .coreToCore)
        XCTAssertEqual(selfSend.defaultTaxCategory, .internalTransfer)

        // External sends/receives carry no internal route and keep the
        // direction defaults.
        let sent = makeTransaction(directionRaw: 1, netAmount: -110, fee: 10)
        XCTAssertNil(sent.internalTransferRoute)
        XCTAssertEqual(sent.defaultTaxCategory, .transferOut)
        XCTAssertEqual(makeTransaction(directionRaw: 0, netAmount: 100).defaultTaxCategory, .transferIn)
    }

    /// An in-memory SDK store the contact-payment lookup reads from.
    @MainActor
    private final class PaymentStore {
        private let container: ModelContainer
        private var context: ModelContext { container.mainContext }
        private var wallets: [UInt8: PersistentWallet] = [:]

        init() throws {
            container = try DashModelContainer.inMemoryWithoutCloudKit()
        }

        func addIdentity(_ byte: UInt8, walletByte: UInt8) -> PersistentIdentity {
            let wallet = wallets[walletByte] ?? {
                let wallet = PersistentWallet(walletId: Data(repeating: walletByte, count: 32), network: .testnet)
                context.insert(wallet)
                wallets[walletByte] = wallet
                return wallet
            }()
            let identity = PersistentIdentity(identityId: Data(repeating: byte, count: 32), network: .testnet)
            context.insert(identity)
            identity.wallet = wallet
            return identity
        }

        func addTransaction(
            _ byte: UInt8,
            accounting: [(walletByte: UInt8, netAmount: Int64, direction: UInt32, fee: UInt64?)]
        ) -> PersistentTransaction {
            let row = PersistentTransaction(txid: Data(repeating: byte, count: 32), transactionData: Data())
            context.insert(row)
            // A wallet reads its accounting only for a transaction it owns part of.
            row.outputs = accounting.enumerated().map { vout, entry in
                let output = PersistentTxo(transaction: row, vout: UInt32(vout), amount: 1, address: "own \(vout)")
                output.walletId = Data(repeating: entry.walletByte, count: 32)
                return output
            }
            row.walletAccounting = accounting.map {
                PersistentTransactionAccounting(
                    walletId: Data(repeating: $0.walletByte, count: 32), txid: row.txid,
                    netAmount: $0.netAmount, direction: $0.direction, fee: $0.fee, transaction: row)
            }
            return row
        }

        func addProfile(owner: PersistentIdentity, contact: Data, name: String) {
            context.insert(PersistentDashpayContactProfile(
                owner: owner, contactIdentityId: contact, checkedAtMs: 0, displayName: name))
        }

        func addAlias(owner: PersistentIdentity, contact: Data, alias: String) {
            let request = PersistentDashpayContactRequest(
                owner: owner, contactIdentityId: contact, isOutgoing: true, senderKeyIndex: 0,
                recipientKeyIndex: 0, accountReference: 0, encryptedPublicKey: Data(),
                coreHeightCreatedAt: 0, createdAtMillis: 0)
            request.contactAlias = alias
            context.insert(request)
        }

        func addPayment(
            owner: PersistentIdentity,
            contact: Data,
            _ transaction: PersistentTransaction,
            _ amountDuffs: UInt64,
            _ direction: DashPayPaymentDirection
        ) throws {
            context.insert(PersistentDashpayPayment(
                owner: owner, counterpartyIdentityId: contact, amountDuffs: amountDuffs, direction: direction,
                status: .confirmed, txid: Transaction.displayHex(transaction.txid)))
            try context.save()
        }

        func publish() {
            DashPayPaymentTxLookup.shared.refresh(from: container)
        }

        /// Hands the lookup back to the host app's own store.
        func close() {
            DashPayPaymentTxLookup.shared.refresh()
        }
    }

    private func makeTransaction(
        directionRaw: UInt32,
        netAmount: Int64,
        fee: UInt64? = nil
    ) -> Transaction {
        Transaction(
            syntheticTxid: Data(repeating: UInt8(truncatingIfNeeded: directionRaw), count: 32),
            directionRaw: directionRaw,
            netAmount: netAmount,
            fee: fee,
            contextRaw: 0,
            date: Date(timeIntervalSince1970: 1))
    }

    private func assertPresentation(
        _ direction: TransactionDirection,
        titleKey: String,
        symbol: String,
        iconName: String,
        taxCategory: TxMetadataTaxCategory,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertEqual(
            direction.title,
            String(localized: String.LocalizationValue(titleKey)),
            file: file,
            line: line)
        XCTAssertEqual(direction.directionSymbol, symbol, file: file, line: line)
        XCTAssertEqual(direction.iconName, iconName, file: file, line: line)
        XCTAssertEqual(direction.defaultTaxCategory, taxCategory, file: file, line: line)
    }
}
