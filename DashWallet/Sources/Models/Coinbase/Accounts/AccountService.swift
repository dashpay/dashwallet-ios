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

// MARK: - AccountService

class AccountService {
    private let accountRepository: AccountRepository
    private weak var authInterop: CBAuthInterop?
    @MainActor private var restoringGeneration: Int?

    init(authInterop: CBAuthInterop) {
        self.authInterop = authInterop
        accountRepository = AccountRepository(authInterop: authInterop)
    }

    public func refreshAccount(_ accountName: String) async throws {
        let account = try await account(by: accountName)
        try await refresh(account: account)
    }

    /// One fetch per session at a time, so an ended session's slow fetch does not
    /// block the next one.
    @MainActor
    func restoreDashAccountIfMissing() async {
        let generation = authInterop?.sessionGeneration
        guard dashAccount == nil, generation != restoringGeneration else { return }
        restoringGeneration = generation
        defer {
            if restoringGeneration == generation {
                restoringGeneration = nil
            }
        }

        do {
            let account = try await account(by: kDashAccount)
            // The fetch posted its change before the account was kept; screens read it now.
            NotificationCenter.default.post(name: .accountDidChangeNotification, object: account)
        } catch {
            DWLogger.log("Coinbase: could not fetch the Dash account: \(type(of: error))")
        }
    }

    public func refresh(account: CBAccount) async throws {
        let generation = await MainActor.run { authInterop?.sessionGeneration }
        try await account.refreshAccount()
        await MainActor.run {
            guard generation == authInterop?.sessionGeneration else {
                DWLogger.log("Coinbase: account answer dropped, its session ended")
                return
            }
            accountRepository.store(account: account)
        }
    }

    public func account(by name: String) async throws -> CBAccount {
        try await accountRepository.account(by: name)
    }

    /// Returns all crypto accounts regardless of balance.
    /// Used by Maya to find accounts for currencies with zero balance.
    public func allAccountsIncludingEmpty() async throws -> [CBAccount] {
        try await accountRepository.allIncludingEmpty()
    }

    public func retrieveAddress(for accountName: String) async throws -> String {
        let account = try await account(by: accountName)
        return try await account.retrieveAddress()
    }

    public func send(from accountName: String,
                     amount: UInt64,
                     verificationCode: String?,
                     idem: UUID?) async throws -> (transaction: CoinbaseTransaction, walletId: Data) {
        let account = try await account(by: accountName)

        return try await account.send(amount: amount, verificationCode: verificationCode, idem: idem)
    }

    public func placeBuyOrder(for accountName: String, amount: UInt64) async throws -> CoinbasePlaceBuyOrder {
        let account = try await account(by: accountName)
        return try await account.placeCoinbaseBuyOrder(amount: amount)
    }
    
    public func deposit(to accountName: String, from paymentMethodId: String, amount: UInt64) async throws {
        let account = try await account(by: accountName)
        let result = try await account.deposit(from: paymentMethodId, amount: amount)
        
        if result.status != "created" {
            throw Coinbase.Error.general(.depositFailed)
        }
    }

    func removeStoredAccount() {
        accountRepository.removeAll()
    }
}

extension AccountService {
    var dashAccount: CBAccount? {
        accountRepository.dashAccount
    }
}
