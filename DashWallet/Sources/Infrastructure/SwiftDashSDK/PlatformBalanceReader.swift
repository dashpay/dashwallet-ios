import Foundation
import SwiftDashSDK
import SwiftData

/// Both launch restoration and live readback use the persisted address rows.
/// Fetch failures throw; a missing wallet or Platform account returns nil.
/// A missing persisted account is not proof that an imported seed has no
/// Platform funds: the wallet row can precede account discovery/persistence.
/// A present account with an empty address pool is a successful known zero.
/// The caller supplies the network-specific container from SwiftDashSDKHost.
/// Address rows are wallet-scoped within that separate database.
///
/// The amount counts the wallet's classical (P2PKH) rows and its own
/// post-quantum (P2PQKH) rows. A post-quantum row no proof has spoken for yet
/// has no balance and adds nothing.
@MainActor
enum PlatformBalanceReader {
    struct Snapshot {
        let addresses: [PersistentPlatformAddress]
        /// The wallet's own post-quantum addresses, with their proven
        /// balances, in the order they are derived.
        let postQuantumSlots: [OwnPlatformFunds.Slot]
        /// Both address types together.
        let credits: UInt64
        /// The part of `credits` on post-quantum addresses.
        let postQuantumCredits: UInt64
        var activeAddressCount: Int {
            addresses.filter { $0.balance > 0 }.count + postQuantum.filter { $0.balance > 0 }.count
        }
        var postQuantum: [OwnPlatformFunds.Row] {
            postQuantumSlots.map { OwnPlatformFunds.Row(accountIndex: $0.accountIndex, balance: $0.balance) }
        }
        var classical: [OwnPlatformFunds.Row] {
            addresses.map { OwnPlatformFunds.Row(accountIndex: $0.accountIndex, balance: $0.balance) }
        }
    }

    enum ReadError: Error {
        case amountOverflow
    }

    static func read(
        container: ModelContainer, walletId: Data, network: Network
    ) throws -> Snapshot? {
        let networkRaw = network.rawValue
        var walletQuery = FetchDescriptor<PersistentWallet>(
            predicate: #Predicate { $0.walletId == walletId })
        walletQuery.fetchLimit = 1
        // Changesets can create the row before network metadata is filled in.
        // The supplied container already selects the network; only reject a
        // known conflicting network, not missing metadata.
        guard let wallet = try container.mainContext.fetch(walletQuery).first,
              wallet.networkRaw == nil || wallet.networkRaw == networkRaw,
              wallet.accounts.contains(where: { $0.accountType == 14 }) else { return nil }

        let addresses = try container.mainContext.fetch(FetchDescriptor<PersistentPlatformAddress>(
            predicate: PersistentPlatformAddress.predicate(walletId: walletId),
            sortBy: [SortDescriptor(\.accountIndex), SortDescriptor(\.addressIndex)]))
        let postQuantum = try container.mainContext.fetch(FetchDescriptor<PersistentPlatformP2pqkhAddress>(
            predicate: #Predicate { $0.walletId == walletId && $0.networkRaw == networkRaw },
            sortBy: [
                SortDescriptor(\.accountIndex), SortDescriptor(\.keyClass),
                SortDescriptor(\.keyType), SortDescriptor(\.addressIndex),
            ]))
            .map {
                OwnPlatformFunds.Slot(
                    hash: $0.addressHash, accountIndex: $0.accountIndex, addressIndex: $0.addressIndex,
                    isUsed: $0.isUsed, balance: $0.balance ?? 0, isBalanceProven: $0.balance != nil)
            }
        let postQuantumCredits = try sum(postQuantum.map(\.balance))
        let credits = try sum(addresses.map(\.balance) + [postQuantumCredits])
        return Snapshot(
            addresses: addresses, postQuantumSlots: postQuantum,
            credits: credits, postQuantumCredits: postQuantumCredits)
    }

    /// The wallet's credits on both address types, by the balances saved.
    /// `networkRaw` nil counts the post-quantum rows of every network the
    /// container holds. An overflowing sum saturates; a failed fetch throws.
    nonisolated static func totalCredits(
        context: ModelContext, walletId: Data, networkRaw: UInt32?
    ) throws -> UInt64 {
        let classical = try context.fetch(FetchDescriptor<PersistentPlatformAddress>(
            predicate: PersistentPlatformAddress.predicate(walletId: walletId))).map(\.balance)
        let postQuantum = try context.fetch(FetchDescriptor<PersistentPlatformP2pqkhAddress>(
            predicate: #Predicate { $0.walletId == walletId }))
            .filter { networkRaw == nil || $0.networkRaw == networkRaw }
            .map { $0.balance ?? 0 }
        return (classical + postQuantum).reduce(UInt64(0)) { total, balance in
            let sum = total.addingReportingOverflow(balance)
            return sum.overflow ? .max : sum.partialValue
        }
    }

    /// The post-quantum addresses of one Platform payment account, in the
    /// order they are derived. `networkRaw` is the wallet row's; `nil`
    /// (metadata not filled in yet) matches every network the container
    /// holds. A failed fetch throws.
    static func postQuantumAddresses(
        context: ModelContext, walletId: Data, networkRaw: UInt32?, accountIndex: UInt32, keyClass: UInt32
    ) throws -> [PersistentPlatformP2pqkhAddress] {
        try context.fetch(FetchDescriptor<PersistentPlatformP2pqkhAddress>(
            predicate: #Predicate {
                $0.walletId == walletId && $0.accountIndex == accountIndex && $0.keyClass == keyClass
            },
            sortBy: [SortDescriptor(\.keyType), SortDescriptor(\.addressIndex)]))
            .filter { networkRaw == nil || $0.networkRaw == networkRaw }
    }

    /// The proven credits on those addresses. An overflowing sum saturates;
    /// a failed fetch throws.
    static func postQuantumCredits(
        context: ModelContext, walletId: Data, networkRaw: UInt32?, accountIndex: UInt32, keyClass: UInt32
    ) throws -> UInt64 {
        try postQuantumAddresses(
            context: context, walletId: walletId, networkRaw: networkRaw,
            accountIndex: accountIndex, keyClass: keyClass)
            .reduce(UInt64(0)) { total, row in
                let sum = total.addingReportingOverflow(row.balance ?? 0)
                return sum.overflow ? .max : sum.partialValue
            }
    }

    private static func sum(_ amounts: [UInt64]) throws -> UInt64 {
        try amounts.reduce(UInt64(0)) { total, amount in
            let sum = total.addingReportingOverflow(amount)
            guard !sum.overflow else { throw ReadError.amountOverflow }
            return sum.partialValue
        }
    }
}
