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

// MARK: - CoinbaseAmountModel

class CoinbaseAmountModel: SendAmountModel {
    override var currencyExchanger: CurrencyExchanger {
        Coinbase.shared.currencyExchanger
    }

    /// False for every Coinbase screen, so a shortfall there stays
    /// "Insufficient funds": they gate on Coinbase balances, or (the transfer
    /// to Coinbase) are hosted by `TransferAmountViewModel`, which copies the
    /// error only on user actions and balance changes — a "still confirming"
    /// note there would never clear.
    override var gatesOnWalletSendPool: Bool { false }
}
