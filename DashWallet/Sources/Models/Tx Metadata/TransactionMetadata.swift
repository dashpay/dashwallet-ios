//
//  Created by Pavel Tikhonenko
//  Copyright © 2022 Dash Core Group. All rights reserved.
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
import SQLite


extension TxMetadataTaxCategory {
    var stringValue: String {
        switch self {
        case .unknown:
            return String(localized: "Transfer", comment: "Transaction details: type of a transaction whose kind is not known, a noun: a transfer of funds.")
        case .transferOut:
            return String(localized: "Transfer Out",
                comment: "Transaction details › Tax category: value for a transfer of money out of the wallet (not a purchase). Keep it short.")
        case .transferIn:
            return String(localized: "Transfer In", comment: "Transaction details › Tax category: value for a transfer of money into the wallet (not income). Keep it short.")
        case .expense:
            return String(localized: "Expense", comment: "")
        case .income:
            return String(localized: "Income", comment: "Transaction details › Tax category: value for money earned. Noun.")
        case .internalTransfer:
            return String(localized: "Internal Transfer", comment: "Transaction within the wallet, transfer of own funds")
        }
    }


    var nextTaxCategory: TxMetadataTaxCategory {
        switch self {
        case .unknown:
            return .unknown
        case .income:
            return .transferIn
        case .transferIn:
            return .income
        case .expense:
            return .transferOut
        case .transferOut:
            return .expense
        case .internalTransfer:
            // Direction-blind fallback; the detail sheet cycles internal
            // transfers with direction context instead
            // (TxDetailModel.nextTaxCategory(after:)).
            return .transferOut
        }
    }
}

// MARK: - TransactionMetadata

struct TransactionMetadata {
    var txHash: Data
    /// The wallet the row belongs to. nil for a row written before wallets were
    /// told apart: it serves every wallet that has no row of its own.
    var walletId: Data?
    var taxCategory: TxMetadataTaxCategory = .unknown
    
    var rate: Int?
    var rateCurrency: String?
    var rateMaximumFractionDigits: Int?
    
    var timestamp: Int64?
    var memo: String?
    var service: String?
    var customIconId: Data?
    
    init(txHash: Data, walletId: Data?, taxCategory: TxMetadataTaxCategory = .unknown) {
        self.txHash = txHash
        self.walletId = walletId
        self.taxCategory = taxCategory
    }

    /// Throws on a table without the wallet column: a store whose migration
    /// failed, which the app opens all the same.
    init(row: Row) throws {
        let storedWalletId = try row.get(TransactionMetadata.walletIdColumn)
        txHash = row[TransactionMetadata.txHashColumn]
        walletId = storedWalletId.isEmpty ? nil : storedWalletId
        taxCategory = TxMetadataTaxCategory(rawValue: row[TransactionMetadata.txCategoryColumn]) ?? .unknown
        rate = row[TransactionMetadata.txRateColumn]
        rateCurrency = row[TransactionMetadata.txRateCurrencyCodeColumn]
        rateMaximumFractionDigits = row[TransactionMetadata.txRateMaximumFractionDigitsColumn]
        timestamp = row[TransactionMetadata.timestamp]
        memo = row[TransactionMetadata.memo]
        service = row[TransactionMetadata.service]
        customIconId = row[TransactionMetadata.customIconId]
    }

    mutating func update(rate: Int, currency: String, maximumFractionDigits: Int) {
        self.rate = rate
        rateCurrency = currency
        rateMaximumFractionDigits = maximumFractionDigits
    }

    /// This row with the fields `newer` sets. One it leaves out (nil, or an
    /// `.unknown` category) keeps its value here.
    func merging(_ newer: TransactionMetadata) -> TransactionMetadata {
        var merged = self
        if newer.taxCategory != .unknown { merged.taxCategory = newer.taxCategory }
        merged.rate = newer.rate ?? rate
        merged.rateCurrency = newer.rateCurrency ?? rateCurrency
        merged.rateMaximumFractionDigits = newer.rateMaximumFractionDigits ?? rateMaximumFractionDigits
        merged.timestamp = newer.timestamp ?? timestamp
        merged.memo = newer.memo ?? memo
        merged.service = newer.service ?? service
        merged.customIconId = newer.customIconId ?? customIconId
        return merged
    }
}

extension TransactionMetadata {
    func taxCategoryString() -> String {
        taxCategory.stringValue
    }

    func fiatAmountString(from dashAmount: UInt64) -> String {
        let notAvailableString = String(localized: "Not available",
            comment: "Shown instead of an amount, usually its value in local currency, when it cannot be calculated (e.g. no exchange rate). Adjective phrase.");

        if let rate,
           let rateCurrency,
           let rateMaximumFractionDigits {
            let rate = Decimal(rate)/Decimal(pow(10, rateMaximumFractionDigits))
            let fiatAmount = try? CurrencyExchanger.shared.convertDash(amount: dashAmount.dashAmount,
                                                                       to: rateCurrency,
                                                                       rate: rate)

            if let fiatAmount {
                let nf = NumberFormatter.fiatFormatter(currencyCode: rateCurrency)
                return nf.string(from: fiatAmount as NSDecimalNumber) ?? notAvailableString
            }
        }

        return notAvailableString
    }
}

extension TransactionMetadata {
    static var table: Table { Table("tx_userinfo") }
    static var txCategoryColumn: SQLite.Expression<Int> { Expression<Int>("taxCategory") }
    static var txHashColumn: SQLite.Expression<Data> { Expression<Data>("txHash") }
    /// Empty for a row without a wallet (`walletId` nil).
    static var walletIdColumn: SQLite.Expression<Data> { Expression<Data>("walletId") }
    static var txRateColumn: SQLite.Expression<Int?> { .init("rate") }
    static var txRateCurrencyCodeColumn: SQLite.Expression<String?> { .init("rateCurrencyCode") }
    static var txRateMaximumFractionDigitsColumn: SQLite.Expression<Int?> { .init("rateMaximumFractionDigits") }
    static var timestamp: SQLite.Expression<Int64?> { Expression<Int64?>("timestamp") }
    static var memo: SQLite.Expression<String?> { .init("memo") }
    static var service: SQLite.Expression<String?> { .init("service") }
    static var customIconId: SQLite.Expression<Data?> { Expression<Data?>("customIconId") }
}

extension TransactionDirection {
    /// Fallback tax category when the user hasn't classified the transaction.
    var defaultTaxCategory: TxMetadataTaxCategory {
        switch self {
        case .moved:
            return .expense
        case .sent:
            return .transferOut
        case .received:
            return .transferIn
        case .notAccountFunds:
            return .unknown
        }
    }
}

extension Transaction {
    /// Fallback tax category when the user hasn't classified the
    /// transaction. A transfer between the wallet's own balances is
    /// `.internalTransfer` regardless of direction; everything else keeps
    /// the direction default.
    var defaultTaxCategory: TxMetadataTaxCategory {
        internalTransferRoute != nil ? .internalTransfer : direction.defaultTaxCategory
    }

    func defaultTaxCategoryString() -> String {
        defaultTaxCategory.stringValue
    }
}

func pow(_ base:Int, _ power:Int) -> Int {
    var answer = 1
    for _ in 0..<power { answer *= base }
    return answer
}
