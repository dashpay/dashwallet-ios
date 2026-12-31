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

class AccountRepository {
    private weak var authInterop: CBAuthInterop!
    private var accountManager: CBAccountManager { CBAccountManager.shared }

    private var cachedAccounts: [String: CBAccount] = [:]

    var dashAccount: CBAccount? {
        cachedAccounts[kDashAccount]
    }
    
    var usdAccount: CBAccount? {
        cachedAccounts[Coinbase.dashUSDPair]
    }

    init(authInterop: CBAuthInterop) {
        self.authInterop = authInterop

        if let dashUser = accountManager.storedAccount(with: authInterop) {
            cachedAccounts[kDashAccount] = dashUser
        }
    }

    func account(by name: String) async throws -> CBAccount {
        let (cached, generation) = await MainActor.run { (cachedAccounts[name], authInterop.sessionGeneration) }
        guard let cached else {
            let account = CBAccount(accountName: name, authInterop: authInterop)
            try await account.refreshAccount()
            // Checked and kept on the actor that signs out, so no sign-out fits between.
            return try await MainActor.run {
                guard generation == authInterop.sessionGeneration else {
                    DWLogger.log("Coinbase: account answer dropped, its session ended")
                    throw Coinbase.Error.userSessionRevoked
                }
                // Everyone shares one object per account: a later refresh must reach every reader.
                if let kept = cachedAccounts[name] {
                    return kept
                }
                if kDashAccount == name {
                    accountManager.store(account: account)
                }
                cachedAccounts[name] = account
                return account
            }
        }

        return cached
    }

    func store(account: CBAccount) {
        accountManager.store(account: account)
    }

    func removeAll() {
        cachedAccounts = [:]
        accountManager.removeAccount()
    }

    /// Fetch all crypto accounts regardless of balance.
    /// Used by Maya to find accounts for currencies with zero balance.
    func allIncludingEmpty() async throws -> [CBAccount] {
        var items: [CBAccount] = []
        items.reserveCapacity(300)

        var endpoint: CoinbaseEndpoint? = .accounts
        while endpoint != nil {
            let response: BasePaginationResponse<CoinbaseUserAccountData> = try await CoinbaseAPI.shared.request(endpoint!)
            items += response.data
                .filter { $0.currency.type == .crypto }
                .map { .init(info: $0, authInterop: authInterop) }

            if let nextUri = response.pagination.nextURI, !nextUri.isEmpty {
                endpoint = .path(nextUri)
            } else {
                endpoint = nil
            }
        }

        return items
    }
}
