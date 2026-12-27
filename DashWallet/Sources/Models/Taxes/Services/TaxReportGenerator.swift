//
//  Created by tkhp
//  Copyright © 2023 Dash Core Group. All rights reserved.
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

import Foundation

// MARK: - TaxReportGeneratorObjcWrapper

@objc(TaxReportGenerator)
class TaxReportGeneratorObjcWrapper: NSObject {
    @objc
    static func generateCSVReport(completionHandler: @escaping (_ fileName: String, _ file: URL) -> Void,
                                  errorHandler: @escaping (_ error: Error) -> Void) {
        TaxReportGenerator.generateCSVReport(completionHandler: completionHandler, errorHandler: errorHandler)
    }
}

// MARK: - TaxReportGenerator

enum TaxReportGenerator {
    private enum ReportColumns: String, CustomStringConvertible, CaseIterable {
        var description: String {
            rawValue
        }

        case dateAndTime = "Date and time"
        case txType = "Transaction Type"
        case sentQuantity = "Sent Quantity"
        case sentCurrency = "Sent Currency"
        case sendingSource = "Sending Source"
        case receivedQuantity = "Received Quantity"
        case receivedCurrency = "Received Currency"
        case receivingDestination = "Receiving Destination"
        case fee = "Fee"
        case feeCurrency = "Fee Currency"
        case exchangeTxId = "Exchange Transaction ID"
        case blockchainTxHash = "Blockchain Transaction Hash"
    }

    static func generateCSVReport(completionHandler: @escaping (_ fileName: String, _ file: URL) -> Void,
                                  errorHandler: @escaping (_ error: Error) -> Void) {
        guard SyncingActivityMonitor.shared.state == .syncDone else {
            let error = NSError(domain: "DashWallet",
                                code: 500,
                                userInfo: [NSLocalizedDescriptionKey: String(localized: "Please wait until the wallet is fully synced before exporting your transaction history",
                                                                                        comment: "Tax report export: error when the wallet has not finished syncing.")])
            errorHandler(error)
            return
        }

        DispatchQueue.global(qos: .default).async {
            let transactions = transactions
            let userInfosArray = TransactionMetadataDAOImpl().all()
            let userInfos = userInfosArray.reduce(into: [Data: TransactionMetadata]()) { partialResult, dto in
                partialResult[dto.txHash] = dto
            }

            let csv = CSVBuilder<ReportColumns, Transaction>()
                .set(columns: ReportColumns.allCases)
                .build(from: transactions) { column, tx in
                    let userInfo = userInfos[tx.txHashData]
                    return value(for: column, transaction: tx, andUserInfo: userInfo)
                }

            guard let documentsDir = NSSearchPathForDirectoriesInDomains(.documentDirectory, .userDomainMask, true).first else {
                errorHandler(NSError(domain: "DashWallet",
                                     code: 500,
                                     userInfo: [NSLocalizedDescriptionKey: String(
                                         localized: "Unable to locate document directory",
                                         comment: "Tools › tax report export: error when the app cannot find its folder for the exported file.")]))
                return
            }

            let fileName = generateFileName()
            let filePath = URL(fileURLWithPath: documentsDir).appendingPathComponent(fileName)

            do {
                try csv.write(to: filePath, atomically: true, encoding: .utf8)
                DispatchQueue.main.async {
                    completionHandler(fileName, filePath)
                }
            } catch {
                errorHandler(error)
            }
        }
    }

    /// Chronological history rows for the CSV, from the SDK's persisted
    /// transactions. Mixing operations are excluded explicitly: DashSync
    /// classified CoinJoin self-sends as `.moved`, while SDK rows surface
    /// them as `.sent` with the `sdkCoinJoinMixing` flag set.
    private static var transactions: [Transaction] {
        SwiftDashSDKWalletSource.fetchAll()
            .filter(isReported)
            .sorted(by: { $0.date < $1.date })
    }

    /// Whether the CSV lists `transaction`: a payment to someone else's Shielded or Platform address or identity
    /// through an asset lock, proven, whatever account funded its lock (a lock that drew on CoinJoin funds and
    /// returned no change to Standard carries the mixing flag); otherwise a transaction whose direction is not
    /// `.moved` and that carries no mixing flag.
    /// A row still awaiting the wallet's accounting has no direction or amount yet, so it is left out, as Home and the
    /// details read it (`isAwaitingAccounting`).
    static func isReported(_ transaction: Transaction) -> Bool {
        if transaction.isAwaitingAccounting { return false }
        // A payment to someone else whose lock is neither paid nor pending is no payment yet.
        if transaction.isUnsettledExternalLock { return false }
        if transaction.isExternalAssetLockSend { return true }
        return transaction.direction != .moved && !transaction.sdkCoinJoinMixing
    }

    private static func generateFileName() -> String {
        let dateFormatter = DateFormatter()
        dateFormatter.locale = Locale(identifier: "en_US_POSIX")
        dateFormatter.dateFormat = "yyyy-MM-dd"
        dateFormatter.calendar = Calendar(identifier: .gregorian)

        let now = Date()
        let iso8601String = dateFormatter.string(from: now)
        let fileName = "report-\(iso8601String).csv"

        return fileName
    }

    private static func value(for column: ReportColumns, transaction: Transaction, andUserInfo userInfo: TransactionMetadata?) -> String {
        let transactionDirection = transaction.direction
        let isOutcoming = transactionDirection == .sent

        let kCurrency = "DASH"
        let kSource = "DASH"

        switch column {
        case .dateAndTime:
            return DWDateFormatter.sharedInstance.iso8601String(from: transaction.date)
        case .txType:
            // Same rule as Taxes.taxCategory(for:): a stored .unknown means
            // the row was never classified, so it must not shadow the
            // transaction-derived default.
            if let stored = userInfo?.taxCategory, stored != .unknown {
                return stored.stringValue
            }
            return transaction.defaultTaxCategoryString()
        case .sentQuantity:
            let fee = transactionDirection == .sent ? transaction.feeUsed : 0
            guard transaction.dashAmount != UInt64.max else { return "" }
            let dashAmount = transaction.dashAmount + fee
            let formattedNumber = NumberFormatter.csvDashFormatter.string(from: dashAmount.dashAmount as NSDecimalNumber) ?? ""
            return isOutcoming ? formattedNumber : ""
        case .sentCurrency:
            return isOutcoming ? kCurrency : ""
        case .sendingSource:
            return isOutcoming ? kSource : ""
        case .receivedQuantity:
            let fee = transactionDirection == .sent ? transaction.feeUsed : 0
            guard transaction.dashAmount != UInt64.max else { return "" }
            let dashAmount = transaction.dashAmount + fee
            let formattedNumber = NumberFormatter.csvDashFormatter.string(from: dashAmount.dashAmount as NSDecimalNumber) ?? ""
            return isOutcoming ? "" : formattedNumber
        case .receivedCurrency:
            return isOutcoming ? "" : kCurrency
        case .receivingDestination:
            return isOutcoming ? "" : kSource
        case .fee:
            return ""
        case .feeCurrency:
            return ""
        case .exchangeTxId:
            return ""
        case .blockchainTxHash:
            return transaction.txHashHexString
        }
    }
}

