//
//  WalletAccountDetailViewModel.swift
//  DashWallet
//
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
//  ViewModel for the account detail screen (Wallets → wallet → tap an
//  account). Projects one `PersistentAccount` — overview, live balance,
//  address-pool stats, per-pool address lists, and the extended public key
//  for provider key accounts — mirroring the SwiftExampleApp's
//  `AccountDetailView` data flow. All SDK and SwiftData work lives here —
//  the SwiftUI screen only renders `detail` (SwiftUI-first guardrail).
//

import Combine
import Foundation
import SwiftData
import SwiftDashSDK

/// One address of an account's pool, as rendered by the detail screen.
struct AccountAddressItem: Identifiable, Equatable {
    let id: String
    /// Base58check (core pools) or bech32m (Platform pools). Nil for a
    /// post-quantum address whose text the wallet has not given: the store
    /// holds its hash only.
    let address: String?
    let index: UInt32
    let isUsed: Bool
    /// Duffs for core addresses; credits for platform addresses. Nil while no
    /// proof has spoken for a post-quantum address: not known, not zero.
    let balance: UInt64?

    init(address: String, index: UInt32, isUsed: Bool, balance: UInt64) {
        id = address
        self.address = address
        self.index = index
        self.isUsed = isUsed
        self.balance = balance
    }

    init(postQuantum row: PersistentPlatformP2pqkhAddress, address: String?) {
        id = "post-quantum-\(row.keyType)-\(row.addressIndex)"
        self.address = address
        index = row.addressIndex
        isUsed = row.isUsed
        balance = row.balance
    }
}

/// One pool section ("External", "Internal", …) of the address list.
struct AccountAddressSection: Identifiable, Equatable {
    let name: String
    /// The card's title: the pool and how many addresses it has.
    let title: String
    let items: [AccountAddressItem]

    var id: String { name }
}

/// Texts of the wallet's post-quantum addresses, shared by the screens that
/// list them.
enum PostQuantumAddressTexts {
    static func sectionTitle(count: Int) -> String {
        String(localized: "Post-Quantum Addresses (\(count))", comment: "Wallets › account details, and Sync Info › Platform Sync Status: heading of the list of the wallet's Dash Platform addresses that are safe against quantum computers. %lld = how many addresses are listed.")
    }

    /// The bech32m text of every post-quantum address `wallet` holds, by
    /// hash. Off the main actor: the read waits for the wallet's lock.
    nonisolated static func byHash(of wallet: ManagedPlatformWallet) async throws -> [Data: String] {
        let records = try wallet.platformAddressWallet().p2pqkhAddresses()
        return Dictionary(records.map { ($0.address.hash, $0.address.bech32m) }, uniquingKeysWith: { first, _ in first })
    }
}

/// Everything the detail screen shows for one account — a pure value
/// projection of `PersistentAccount` + the manager's live `AccountBalance`.
struct WalletAccountDetail: Equatable {
    let typeName: String
    let accountIndex: UInt32
    let networkName: String

    let showsBalance: Bool
    let isPlatformPayment: Bool
    /// Provider operator (BLS, tag 10) / platform-node (EdDSA, tag 11)
    /// key-material accounts: no addresses or balance — show the xpub.
    let isProviderKeyAccount: Bool

    /// Live balances in duffs (funds accounts only).
    let confirmed: UInt64
    let unconfirmed: UInt64
    /// PlatformPayment only: total balance in credits.
    let platformCredits: UInt64

    /// Core pool stats (non-platform accounts).
    let externalPoolSize: Int
    let internalPoolSize: Int
    /// Highest used derivation index, or nil when the pool is unused.
    let externalHighestUsed: Int32?
    let internalHighestUsed: Int32?
    /// Distinct transactions this account participates in: the union of the
    /// TXO-derived set (each TXO's creating + spending tx) and the
    /// payload-only `involvedTransactions` join, de-duped by txid.
    let transactionCount: Int
    let txoCount: Int

    /// Platform pool stats (PlatformPayment accounts), over both address
    /// types.
    let platformAddressesTotal: Int
    let platformAddressesUsed: Int
    /// Highest used index of the classical pool, and of the post-quantum one.
    let platformHighestUsed: UInt32?
    let postQuantumHighestUsed: UInt32?
    let hasPostQuantumAddresses: Bool

    /// Address lists grouped by pool, in stable display order.
    let addressSections: [AccountAddressSection]

    /// Bincode-encoded extended public key hex (provider key accounts), or
    /// nil when the account has none persisted yet.
    let extendedPublicKeyHex: String?
}

@MainActor
final class WalletAccountDetailViewModel: ObservableObject {
    private static let logger = AppLogger(category: "wallet-account-detail")

    /// Nil until `reload()` finds the account; the screen shows an
    /// unavailable state then.
    @Published private(set) var detail: WalletAccountDetail? = nil

    private let walletId: Data
    private let account: WalletAccountRow
    /// The texts of the account's post-quantum addresses, by hash.
    private var postQuantumTexts: [Data: String] = [:]
    private var postQuantumTextsLoad: Task<Void, Never>?
    private var versionObservation: AnyCancellable?

    init(walletId: Data, account: WalletAccountRow) {
        self.walletId = walletId
        self.account = account
        versionObservation = WalletAccountsViewModel.verifiedVersionChanges { [weak self] in self?.reload() }
    }

    func reload() {
        refreshDetail()
        loadPostQuantumTextsIfDue()
    }

    /// Reads the texts the list lacks from the wallet, then shows them.
    private func loadPostQuantumTextsIfDue() {
        guard postQuantumTextsLoad == nil,
              detail?.addressSections.contains(where: { $0.items.contains { $0.address == nil } }) == true,
              let wallet = SwiftDashSDKHost.shared.manager?.wallet(for: walletId) else { return }
        postQuantumTextsLoad = Task { [weak self] in
            let texts = try? await PostQuantumAddressTexts.byHash(of: wallet)
            guard let self else { return }
            self.postQuantumTextsLoad = nil
            guard let texts else {
                Self.logger.warning("reload: post-quantum address texts could not be read")
                return
            }
            self.postQuantumTexts = texts
            self.refreshDetail()
        }
    }

    private func refreshDetail() {
        guard let context = SwiftDashSDKHost.shared.modelContainer?.mainContext else {
            Self.logger.error("reload: no model container")
            detail = nil
            return
        }

        // The displayed accounts exclude the DashPay friendship tags, so
        // (wallet, type, index, standardTag, registrationIndex, keyClass)
        // is unique per the persister's match logic.
        let targetId = walletId
        let type = account.accountType
        let index = account.accountIndex
        let standardTag = account.standardTag
        let registrationIndex = account.registrationIndex
        let keyClass = account.keyClass
        var descriptor = FetchDescriptor<PersistentAccount>(
            predicate: #Predicate {
                $0.wallet.walletId == targetId &&
                    $0.accountType == type &&
                    $0.accountIndex == index &&
                    $0.standardTag == standardTag &&
                    $0.registrationIndex == registrationIndex &&
                    $0.keyClass == keyClass
            })
        descriptor.fetchLimit = 1

        guard let persisted = (try? context.fetch(descriptor))?.first else {
            Self.logger.error("reload: account row not found")
            detail = nil
            return
        }

        let live = (SwiftDashSDKHost.shared.manager?.accountBalances(for: walletId) ?? [])
            .first { entry in
                UInt32(entry.typeTag) == type &&
                    entry.standardTag == standardTag &&
                    entry.index == index
            }

        // A balance that cannot be read in full is not shown in part.
        do {
            detail = try Self.project(
                persisted, live: live, postQuantumTexts: postQuantumTexts,
                verifiedVersion: WalletAccountsViewModel.verifiedVersion, context: context)
        } catch {
            Self.logger.error("reload: platform credits fetch failed")
            detail = nil
        }
    }

    static func project(
        _ account: PersistentAccount,
        live: PlatformWalletManager.AccountBalance?,
        postQuantumTexts: [Data: String],
        verifiedVersion: UInt32?,
        context: ModelContext
    ) throws -> WalletAccountDetail {
        let platformCredits = try WalletAccountsViewModel.platformCredits(of: account, context: context)
        let postQuantum = try WalletAccountsViewModel.postQuantumAddresses(
            of: account, verifiedVersion: verifiedVersion, context: context)
        let showsBalance = account.accountType == 0 || account.accountType == 1 || account.accountType == 14
        let isPlatformPayment = account.accountType == 14

        // Distinct transactions: TXO walk (creating + spending tx per TXO)
        // unioned with the payload-only involvement join, de-duped by txid —
        // same derivation as the SwiftExampleApp's AccountDetailView.
        var txids = Set<Data>()
        var txoCount = 0
        for address in account.coreAddresses {
            for txo in address.txos {
                txoCount += 1
                if let tx = txo.transaction { txids.insert(tx.txid) }
                if let spending = txo.spendingTransaction { txids.insert(spending.txid) }
            }
        }
        for tx in account.involvedTransactions { txids.insert(tx.txid) }

        // Address lists grouped by pool tag, in stable display order (pool
        // names via `PersistentCoreAddress.poolTypeName` — the shared
        // taxonomy; tags 2/3 are the on-demand "Additional" pools).
        let grouped = Dictionary(grouping: account.coreAddresses) { $0.poolTypeTag }
        let sections: [AccountAddressSection]
        if isPlatformPayment {
            let items = account.platformAddresses
                .sorted { $0.addressIndex < $1.addressIndex }
                .map { AccountAddressItem(address: $0.address, index: $0.addressIndex, isUsed: $0.isUsed, balance: $0.balance) }
            sections = [
                AccountAddressSection(
                    name: "Platform",
                    title: String(localized: "Platform Addresses (\(items.count))", comment: "Wallets › account details: heading of the list of the account's Dash Platform addresses. %lld = how many addresses are listed."),
                    items: items),
                AccountAddressSection(
                    name: "Post-Quantum",
                    title: PostQuantumAddressTexts.sectionTitle(count: postQuantum.count),
                    items: postQuantum.map { AccountAddressItem(postQuantum: $0, address: postQuantumTexts[$0.addressHash]) }),
            ].filter { !$0.items.isEmpty }
        } else {
            sections = [UInt8(0), 1, 2, 3].compactMap { tag in
                guard let bucket = grouped[tag], !bucket.isEmpty else { return nil }
                let items = bucket
                    .sorted { $0.addressIndex < $1.addressIndex }
                    .map { AccountAddressItem(address: $0.address, index: $0.addressIndex, isUsed: $0.isUsed, balance: $0.balance) }
                return AccountAddressSection(
                    name: bucket[0].poolTypeName,
                    title: String(format: String(localized: "%@ Addresses (%d)", comment: "Menu › Wallets › account details: card title. %@ = an address group (e.g. External), %d = how many addresses."), bucket[0].poolTypeName, items.count),
                    items: items)
            }
        }

        let platformUsed = account.platformAddresses.filter { $0.isUsed }
        return WalletAccountDetail(
            typeName: account.accountTypeName,
            accountIndex: account.accountIndex,
            networkName: account.wallet.network.map { WalletEnvironment.displayName(of: $0) }
                ?? String(localized: "Unknown", comment: "Shown when a value is not known (a status, a date, a network name, an error type). Adjective."),
            showsBalance: showsBalance,
            isPlatformPayment: isPlatformPayment,
            isProviderKeyAccount: account.accountType == 10 || account.accountType == 11,
            confirmed: live?.confirmed ?? account.balanceConfirmed,
            unconfirmed: live?.unconfirmed ?? account.balanceUnconfirmed,
            platformCredits: platformCredits,
            externalPoolSize: account.coreAddresses.filter { $0.poolTypeTag == 0 }.count,
            internalPoolSize: account.coreAddresses.filter { $0.poolTypeTag == 1 }.count,
            externalHighestUsed: account.externalHighestUsed >= 0 ? account.externalHighestUsed : nil,
            internalHighestUsed: account.internalHighestUsed >= 0 ? account.internalHighestUsed : nil,
            transactionCount: txids.count,
            txoCount: txoCount,
            platformAddressesTotal: account.platformAddresses.count + postQuantum.count,
            platformAddressesUsed: platformUsed.count + postQuantum.filter { $0.isUsed }.count,
            platformHighestUsed: platformUsed.map { $0.addressIndex }.max(),
            postQuantumHighestUsed: postQuantum.filter { $0.isUsed }.map { $0.addressIndex }.max(),
            hasPostQuantumAddresses: !postQuantum.isEmpty,
            addressSections: sections,
            extendedPublicKeyHex: account.accountExtendedPubKeyBytes.map {
                $0.map { String(format: "%02x", $0) }.joined()
            })
    }
}
