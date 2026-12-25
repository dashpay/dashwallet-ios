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

// MARK: - Tx

/// Historical-rate stamping for transaction metadata.
@objc
final class Tx: NSObject {
    private let txUserInfos = TransactionMetadataDAOImpl.shared

    func updateRateIfNeeded(for transaction: Transaction) {
        updateRateIfNeeded(
            txHashData: transaction.txHashData, walletId: transaction.metadataWalletId, date: transaction.date)
    }

    /// Stamps a rate on a transaction by its wire-order txid: the one another
    /// wallet on the device recorded for it, else the current one. Called for a
    /// send at broadcast too, before Home lists it.
    func updateRateIfNeeded(txHashData: Data, walletId: Data?, date: Date) {
        guard let activationDate = DWGlobalOptions.sharedInstance().dateHistoricalRatesActivated,
              date > activationDate else {
            return
        }

        guard txUserInfos.get(by: txHashData, walletId: walletId)?.rate == nil,
              !txUserInfos.copyRecordedRate(of: txHashData, to: walletId) else { return }

        guard let decimalRate = try? CurrencyExchanger.shared.rate(for: App.fiatCurrency) else {
            return
        }

        let maximumFractionDigits = decimalRate.fractionDigits
        let rate = (decimalRate*pow(10, maximumFractionDigits) as NSDecimalNumber).intValue

        // Stamp the rate only — the tax category stays .unknown
        // (unclassified) so readers keep deriving the live default.
        // Persisting the default here would freeze it before
        // internal-transfer detection settles (restore-scan asset-lock
        // reconstruction lags first observation).
        var stamp = TransactionMetadata(txHash: txHashData, walletId: walletId)
        stamp.update(rate: rate, currency: App.fiatCurrency, maximumFractionDigits: maximumFractionDigits)
        txUserInfos.update(dto: stamp)
    }

    @objc
    static let shared = Tx()
}
