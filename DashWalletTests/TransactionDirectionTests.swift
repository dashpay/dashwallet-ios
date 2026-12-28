//
//  TransactionDirectionTests.swift
//  DashWalletTests
//

import Combine
import Foundation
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
