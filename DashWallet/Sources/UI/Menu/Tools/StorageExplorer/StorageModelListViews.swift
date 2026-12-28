import SwiftUI
import DashUIKit
import SwiftData
import SwiftDashSDK

// MARK: - PersistentIdentity

struct IdentityStorageListView: View {
    @Query(sort: \PersistentIdentity.lastUpdated, order: .reverse)
    private var records: [PersistentIdentity]

    var body: some View {
        List(records) { record in
            StorageExplorerLink(destination: IdentityStorageDetailView(record: record)) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(record.dpnsName ?? record.alias ?? record.identityIdBase58)
                        .font(.body).lineLimit(1)
                    Text(record.formattedBalance)
                        .font(.caption).foregroundColor(Color.dash.secondaryText)
                }
            }
        }
        .storageExplorerPage("Identities (\(records.count))")
        .overlay {
            if records.isEmpty { ContentUnavailableView("No Records" as String, systemImage: "person.crop.circle") }
        }
    }
}

// MARK: - PersistentDocument

struct DocumentStorageListView: View {
    @Query(sort: \PersistentDocument.localUpdatedAt, order: .reverse)
    private var records: [PersistentDocument]

    var body: some View {
        List(records) { record in
            StorageExplorerLink(destination: DocumentStorageDetailView(record: record)) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(record.displayTitle).font(.body).lineLimit(1)
                    Text(record.documentType).font(.caption).foregroundColor(Color.dash.secondaryText)
                }
            }
        }
        .storageExplorerPage("Documents (\(records.count))")
        .overlay { if records.isEmpty { ContentUnavailableView("No Records" as String, systemImage: "doc.text") } }
    }
}

// MARK: - PersistentDataContract

struct DataContractStorageListView: View {
    @Query(sort: \PersistentDataContract.lastAccessedAt, order: .reverse)
    private var records: [PersistentDataContract]

    var body: some View {
        List(records) { record in
            StorageExplorerLink(destination: DataContractStorageDetailView(record: record)) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(record.name).font(.body).lineLimit(1)
                    Text(record.idBase58).font(.caption).foregroundColor(Color.dash.secondaryText).lineLimit(1).truncationMode(.middle)
                }
            }
        }
        .storageExplorerPage("Data Contracts (\(records.count))")
        .overlay { if records.isEmpty { ContentUnavailableView("No Records" as String, systemImage: "doc.plaintext") } }
    }
}

// MARK: - PersistentPublicKey

#if DASHPAY
/// Identity reloads for the Storage Explorer's pull-to-refresh — the
/// SDK call stays out of the `View` structs per the SwiftUI guardrails.
/// Shared by the Public Keys list (current-user reload) and the identity
/// detail (per-record reload).
@MainActor
final class StorageIdentityReloadModel: ObservableObject {
    /// Drives the toolbar refresh button's spinner/disabled state (the
    /// pull-to-refresh gesture has its own built-in indicator).
    @Published private(set) var isReloading = false

    func reloadCurrentUserIdentity() async {
        isReloading = true
        defer { isReloading = false }
        await DWIdentityReloader.reloadCurrentUserIdentity()
    }

    func reload(identityIndex: UInt32) async {
        isReloading = true
        defer { isReloading = false }
        await DWIdentityReloader.reload(identityIndex: identityIndex)
    }

    /// Reload every identity of the ACTIVE wallet — the Public Keys list
    /// spans identities, so refreshing only the current user's would leave
    /// the others' keys stale. Scoped by the wallet linkage (NOT `isLocal`,
    /// which persisted rows have been observed carrying as false for the
    /// wallet's own identity): `loadIdentity(atIndex:)` probes the active
    /// wallet's DIP-9 tree and cannot refresh other wallets' identities.
    func reloadAllLocalIdentities() async {
        isReloading = true
        defer { isReloading = false }
        guard let modelContainer = SwiftDashSDKHost.shared.modelContainer,
              let activeWalletId = SwiftDashSDKHost.shared.wallet?.walletId else { return }
        let rows = (try? modelContainer.mainContext.fetch(FetchDescriptor<PersistentIdentity>())) ?? []
        let indexes = Set(rows.filter { $0.wallet?.walletId == activeWalletId }.map(\.identityIndex))
        for index in indexes.sorted() {
            await DWIdentityReloader.reload(identityIndex: index)
        }
    }
}
#endif

struct PublicKeyStorageListView: View {
    @Query(sort: \PersistentPublicKey.createdAt, order: .reverse)
    private var records: [PersistentPublicKey]

    #if DASHPAY
    @StateObject private var reloadModel = StorageIdentityReloadModel()
    #endif

    var body: some View {
        List(records) { record in
            StorageExplorerLink(destination: PublicKeyStorageDetailView(record: record)) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: "Key \(record.keyId.formatted())").font(.body)
                    Text(verbatim: "\(record.purpose) / \(record.securityLevel)")
                        .font(.caption).foregroundColor(Color.dash.secondaryText)
                }
            }
        }
        .overlay { if records.isEmpty { ContentUnavailableView("No Records" as String, systemImage: "key") } }
        #if DASHPAY
        // Pull-to-refresh re-fetches every wallet-owned identity from
        // Platform so keys added on another device appear here — the
        // list spans identities, not just the current user's. The bar's
        // refresh circle is the same action with a visible affordance.
        .refreshable { await reloadModel.reloadAllLocalIdentities() }
        .storageExplorerPage("Public Keys (\(records.count))") {
            StorageExplorerRefreshButton(
                accessibilityLabel: "Refresh from Platform",
                isRefreshing: reloadModel.isReloading) {
                Task { await reloadModel.reloadAllLocalIdentities() }
            }
        }
        #else
        .storageExplorerPage("Public Keys (\(records.count))")
        #endif
    }
}

// MARK: - PersistentToken

struct TokenStorageListView: View {
    @Query(sort: \PersistentToken.name)
    private var records: [PersistentToken]

    var body: some View {
        List(records) { record in
            StorageExplorerLink(destination: TokenStorageDetailView(record: record)) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(record.name).font(.body).lineLimit(1)
                    Text(record.formattedBaseSupply).font(.caption).foregroundColor(Color.dash.secondaryText)
                }
            }
        }
        .storageExplorerPage("Tokens (\(records.count))")
        .overlay {
            if records.isEmpty { ContentUnavailableView("No Records" as String, systemImage: "circle.hexagongrid") }
        }
    }
}

// MARK: - PersistentTokenBalance

struct TokenBalanceStorageListView: View {
    @Query(sort: \PersistentTokenBalance.lastUpdated, order: .reverse)
    private var records: [PersistentTokenBalance]

    var body: some View {
        List(records) { record in
            StorageExplorerLink(destination: TokenBalanceStorageDetailView(record: record)) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(record.tokenName ?? record.tokenId).font(.body).lineLimit(1)
                    Text(record.displayBalance).font(.caption).foregroundColor(Color.dash.secondaryText)
                }
            }
        }
        .storageExplorerPage("Token Balances (\(records.count))")
        .overlay { if records.isEmpty { ContentUnavailableView("No Records" as String, systemImage: "banknote") } }
    }
}

// MARK: - PersistentTokenHistoryEvent

struct TokenHistoryStorageListView: View {
    @Query(sort: \PersistentTokenHistoryEvent.createdAt, order: .reverse)
    private var records: [PersistentTokenHistoryEvent]

    var body: some View {
        List(records) { record in
            StorageExplorerLink(destination: TokenHistoryStorageDetailView(record: record)) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(record.displayTitle).font(.body).lineLimit(1)
                    Text(record.eventTimestamp, style: .date).font(.caption).foregroundColor(Color.dash.secondaryText)
                }
            }
        }
        .storageExplorerPage("Token History (\(records.count))")
        .overlay {
            if records.isEmpty { ContentUnavailableView("No Records" as String, systemImage: "clock.arrow.circlepath") }
        }
    }
}

// MARK: - PersistentDocumentType

struct DocumentTypeStorageListView: View {
    @Query(sort: \PersistentDocumentType.name)
    private var records: [PersistentDocumentType]

    var body: some View {
        List(records) { record in
            StorageExplorerLink(destination: DocumentTypeStorageDetailView(record: record)) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(record.name).font(.body).lineLimit(1)
                    Text(record.contractIdBase58).font(.caption).foregroundColor(Color.dash.secondaryText).lineLimit(1).truncationMode(.middle)
                }
            }
        }
        .storageExplorerPage("Document Types (\(records.count))")
        .overlay {
            if records.isEmpty { ContentUnavailableView("No Records" as String, systemImage: "list.bullet.rectangle") }
        }
    }
}

// MARK: - PersistentIndex

struct IndexStorageListView: View {
    @Query(sort: \PersistentIndex.name)
    private var records: [PersistentIndex]

    var body: some View {
        List(records) { record in
            StorageExplorerLink(destination: IndexStorageDetailView(record: record)) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(record.name).font(.body).lineLimit(1)
                    Text(record.documentTypeName).font(.caption).foregroundColor(Color.dash.secondaryText)
                }
            }
        }
        .storageExplorerPage("Indices (\(records.count))")
        .overlay { if records.isEmpty { ContentUnavailableView("No Records" as String, systemImage: "tablecells") } }
    }
}

// MARK: - PersistentProperty

struct PropertyStorageListView: View {
    @Query(sort: \PersistentProperty.name)
    private var records: [PersistentProperty]

    var body: some View {
        List(records) { record in
            StorageExplorerLink(destination: PropertyStorageDetailView(record: record)) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(record.name).font(.body).lineLimit(1)
                    Text(record.type).font(.caption).foregroundColor(Color.dash.secondaryText)
                }
            }
        }
        .storageExplorerPage("Properties (\(records.count))")
        .overlay {
            if records.isEmpty { ContentUnavailableView("No Records" as String, systemImage: "slider.horizontal.3") }
        }
    }
}

// MARK: - PersistentKeyword

struct KeywordStorageListView: View {
    @Query(sort: \PersistentKeyword.keyword)
    private var records: [PersistentKeyword]

    var body: some View {
        List(records) { record in
            StorageExplorerLink(destination: KeywordStorageDetailView(record: record)) {
                Text(record.keyword).font(.body)
            }
        }
        .storageExplorerPage("Keywords (\(records.count))")
        .overlay { if records.isEmpty { ContentUnavailableView("No Records" as String, systemImage: "tag") } }
    }
}

// MARK: - PersistentPlatformAddressesSyncState

struct SyncStateStorageListView: View {
    @Query(sort: \PersistentPlatformAddressesSyncState.lastUpdated, order: .reverse)
    private var records: [PersistentPlatformAddressesSyncState]

    var body: some View {
        List(records) { record in
            StorageExplorerLink(destination: SyncStateStorageDetailView(record: record)) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(record.network.networkName.capitalized)
                        .font(.body)
                    Text(verbatim: "Height \(record.syncHeight.formatted())")
                        .font(.caption)
                        .foregroundColor(Color.dash.secondaryText)
                    (Text(verbatim: "Updated ") + Text(record.lastUpdated, style: .relative))
                        .font(.caption)
                        .foregroundColor(Color.dash.secondaryText)
                }
            }
        }
        .storageExplorerPage("Sync State (\(records.count))")
        .overlay {
            if records.isEmpty { ContentUnavailableView("No Records" as String, systemImage: "arrow.triangle.2.circlepath") }
        }
    }
}

// MARK: - PersistentWallet

struct WalletStorageListView: View {
    @Query(sort: \PersistentWallet.lastUpdated, order: .reverse)
    private var records: [PersistentWallet]

    var body: some View {
        List(records) { record in
            StorageExplorerLink(destination: WalletStorageDetailView(record: record)) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(record.name ?? record.walletId.map { String(format: "%02x", $0) }.prefix(16).joined())
                        .font(.body).lineLimit(1)
                    Text(verbatim: "\(record.network) · height \(record.syncedHeight.formatted())")
                        .font(.caption).foregroundColor(Color.dash.secondaryText)
                }
            }
        }
        .storageExplorerPage("Wallets (\(records.count))")
        .overlay { if records.isEmpty { ContentUnavailableView("No Records" as String, systemImage: "wallet.pass") } }
    }
}

// MARK: - PersistentAccount

struct AccountStorageListView: View {
    /// Query the wallet side of the `@Relationship` so the list groups
    /// by wallet. Accounts come through `wallet.accounts`, which
    /// updates reactively under SwiftData.
    @Query(sort: \PersistentWallet.createdAt, order: .reverse)
    private var wallets: [PersistentWallet]

    /// Catch any accounts whose `wallet` inverse is nil (shouldn't
    /// happen in steady state — the write path always links them —
    /// but shown so the explorer doesn't silently hide them).
    @Query(sort: \PersistentAccount.createdAt, order: .reverse)
    private var allAccounts: [PersistentAccount]

    private var orphanAccounts: [PersistentAccount] {
        allAccounts.filter { $0.wallet == nil }
    }

    private var totalAccountCount: Int {
        wallets.reduce(0) { $0 + $1.accounts.count } + orphanAccounts.count
    }

    var body: some View {
        List {
            ForEach(wallets) { wallet in
                Section(header: Text(walletHeader(for: wallet))) {
                    let sorted = sortedAccounts(wallet.accounts)
                    if sorted.isEmpty {
                        Text(verbatim: "No accounts").font(.caption).foregroundColor(Color.dash.secondaryText)
                    } else {
                        ForEach(sorted) { account in
                            StorageExplorerLink(destination: AccountStorageDetailView(record: account)) {
                                accountRow(account)
                            }
                        }
                    }
                }
            }
            if !orphanAccounts.isEmpty {
                Section(header: Text(verbatim: "Unlinked")) {
                    ForEach(orphanAccounts) { account in
                        StorageExplorerLink(destination: AccountStorageDetailView(record: account)) {
                            accountRow(account)
                        }
                    }
                }
            }
        }
        .storageExplorerPage("Accounts (\(totalAccountCount))")
        .overlay {
            if totalAccountCount == 0 {
                ContentUnavailableView("No Records" as String, systemImage: "person.2")
            }
        }
    }

    /// "{name}" when the wallet has one, else "Wallet {short-id}". The
    /// network is appended when available to distinguish the same
    /// mnemonic on different networks.
    private func walletHeader(for wallet: PersistentWallet) -> String {
        let id = wallet.walletId.prefix(4).map { String(format: "%02x", $0) }.joined()
        let label = wallet.name ?? "Wallet \(id)…"
        return "\(label) (\(wallet.network))"
    }

    /// Same ordering used in the load-path emit — stable across runs.
    private func sortedAccounts(_ accounts: [PersistentAccount]) -> [PersistentAccount] {
        accounts.sorted {
            ($0.accountType, $0.accountIndex, $0.registrationIndex, $0.keyClass)
                < ($1.accountType, $1.accountIndex, $1.registrationIndex, $1.keyClass)
        }
    }

    @ViewBuilder
    private func accountRow(_ record: PersistentAccount) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(record.accountTypeName).font(.body).lineLimit(1)
            Text(verbatim: "Index \(record.accountIndex.formatted())")
                .font(.caption).foregroundColor(Color.dash.secondaryText)
        }
    }
}

// MARK: - PersistentTransaction

struct TransactionStorageListView: View {
    @Query(sort: \PersistentTransaction.firstSeen, order: .reverse)
    private var records: [PersistentTransaction]

    var body: some View {
        List(records) { record in
            StorageExplorerLink(destination: TransactionStorageDetailView(record: record)) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(record.txidHex)
                        .font(.system(.caption, design: .monospaced))
                        .lineLimit(1).truncationMode(.middle)
                    HStack {
                        Text(record.contextName).font(.caption)
                        Spacer()
                        // A debug tool's label: not a text for the Catalog.
                        Text(verbatim: "Wallets: \(record.walletAccounting.count)").font(.caption)
                    }
                }
            }
        }
        .storageExplorerPage("Transactions (\(records.count))")
        .overlay {
            if records.isEmpty { ContentUnavailableView("No Records" as String, systemImage: "arrow.left.arrow.right.circle") }
        }
    }
}

// MARK: - PersistentCoreAddress

struct CoreAddressStorageListView: View {
    /// Every Core-chain address record. PlatformPayment (DIP-17)
    /// addresses now live in their own `PersistentPlatformAddress`
    /// store, so no filtering is needed here.
    @Query(sort: [SortDescriptor(\PersistentCoreAddress.addressIndex)])
    private var records: [PersistentCoreAddress]

    /// Composite key identifying one (wallet, account) bucket. All
    /// pools (External / Internal / Absent / Absent Hardened) for a
    /// given account collapse into a single section — the pool name
    /// rides on the address row instead of the header. `standardTag`
    /// is part of the key because a Standard account at index 0 can
    /// coexist in both BIP44 (tag 0) and BIP32 (tag 1) forms for the
    /// same wallet, and they should render as distinct sections.
    private struct GroupKey: Hashable, Comparable {
        let walletId: Data
        let walletLabel: String
        let accountType: UInt32
        let accountIndex: UInt32
        let standardTag: UInt8
        let accountLabel: String

        static func < (lhs: Self, rhs: Self) -> Bool {
            if lhs.walletId != rhs.walletId {
                return lhs.walletId.lexicographicallyPrecedes(rhs.walletId)
            }
            if lhs.accountType != rhs.accountType { return lhs.accountType < rhs.accountType }
            if lhs.accountIndex != rhs.accountIndex { return lhs.accountIndex < rhs.accountIndex }
            return lhs.standardTag < rhs.standardTag
        }
    }

    /// Group addresses by (wallet, account). Addresses within a group
    /// are sorted by (pool tag, derivation index) so external pool
    /// entries come first, followed by internal, followed by any
    /// absent-pool entries — each in index order.
    private var groups: [(GroupKey, [PersistentCoreAddress])] {
        let grouped = Dictionary(grouping: records) { record -> GroupKey in
            let account = record.account
            let wallet = account?.wallet
            return GroupKey(
                walletId: wallet?.walletId ?? Data(),
                walletLabel: walletLabel(for: wallet),
                accountType: account?.accountType ?? 0,
                accountIndex: account?.accountIndex ?? 0,
                standardTag: account?.standardTag ?? 0,
                accountLabel: account?.accountTypeName ?? "Unknown"
            )
        }
        return grouped
            .map { entry in
                let sorted = entry.value.sorted { lhs, rhs in
                    if lhs.poolTypeTag != rhs.poolTypeTag {
                        return lhs.poolTypeTag < rhs.poolTypeTag
                    }
                    return lhs.addressIndex < rhs.addressIndex
                }
                return (entry.key, sorted)
            }
            .sorted { $0.0 < $1.0 }
    }

    var body: some View {
        List {
            ForEach(Array(groups.enumerated()), id: \.offset) { _, pair in
                let (key, addresses) = pair
                Section(header: Text(sectionTitle(for: key))) {
                    ForEach(addresses) { record in
                        StorageExplorerLink(destination: CoreAddressDetailView(record: record)) {
                            addressRow(record)
                        }
                    }
                }
            }
        }
        .storageExplorerPage("Core Addresses (\(records.count))")
        .overlay {
            if records.isEmpty {
                ContentUnavailableView(
                    "No Records" as String,
                    systemImage: "square.and.pencil"
                )
            }
        }
    }

    /// Header format: `"WalletName · AccountName #N"`. `#N` is dropped
    /// for non-indexed account types (identity registration, provider
    /// keys, etc.) so the title doesn't dangle a stray `#0`.
    private func sectionTitle(for key: GroupKey) -> String {
        let accountPart = hasMeaningfulIndex(for: key.accountType)
            ? "\(key.accountLabel) #\(key.accountIndex)"
            : key.accountLabel
        return "\(key.walletLabel) · \(accountPart)"
    }

    /// Account types whose `accountIndex` carries real meaning (BIP44
    /// account 0/1/2, CoinJoin index, DashPay per-contact index,
    /// PlatformPayment account). Singleton account types (identity
    /// registration, provider keys, etc.) always have index 0 and
    /// showing `#0` in the header just adds noise.
    private func hasMeaningfulIndex(for typeTag: UInt32) -> Bool {
        switch typeTag {
        case 0, 1, 3, 12, 13, 14: return true
        default: return false
        }
    }

    private func walletLabel(for wallet: PersistentWallet?) -> String {
        guard let wallet = wallet else { return "Unknown Wallet" }
        if let name = wallet.name, !name.isEmpty { return name }
        let prefix = wallet.walletId.prefix(4).map { String(format: "%02x", $0) }.joined()
        return "Wallet \(prefix)…"
    }

    private func addressRow(_ record: PersistentCoreAddress) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(record.address)
                .font(.system(.caption, design: .monospaced))
                .lineLimit(1).truncationMode(.middle)
            HStack(spacing: 8) {
                Text(record.poolTypeName)
                Text(verbatim: "• #\(record.addressIndex.formatted())")
                if record.isUsed { Text(verbatim: "• used") }
                if record.balance > 0 { Text(verbatim: "• \(record.balance.formatted())") }
            }
            .font(.caption2)
            .foregroundColor(Color.dash.secondaryText)
        }
    }
}

// MARK: - PersistentPlatformAddress

/// List view for DIP-17 PlatformPayment addresses. Queries the
/// dedicated `PersistentPlatformAddress` store (populated by the
/// address-emit path for type-14 accounts, refreshed by BLAST
/// sync).
struct PlatformAddressStorageListView: View {
    @Query(sort: [SortDescriptor(\PersistentPlatformAddress.addressIndex)])
    private var records: [PersistentPlatformAddress]

    private struct GroupKey: Hashable, Comparable {
        let walletId: Data
        let walletLabel: String
        let accountIndex: UInt32
        let accountLabel: String
        let keyClass: UInt32

        static func < (lhs: Self, rhs: Self) -> Bool {
            if lhs.walletId != rhs.walletId {
                return lhs.walletId.lexicographicallyPrecedes(rhs.walletId)
            }
            if lhs.accountIndex != rhs.accountIndex { return lhs.accountIndex < rhs.accountIndex }
            return lhs.keyClass < rhs.keyClass
        }
    }

    private var groups: [(GroupKey, [PersistentPlatformAddress])] {
        let grouped = Dictionary(grouping: records) { record -> GroupKey in
            let account = record.account
            let wallet = account?.wallet
            return GroupKey(
                walletId: wallet?.walletId ?? record.walletId,
                walletLabel: walletLabel(for: wallet, fallbackId: record.walletId),
                accountIndex: account?.accountIndex ?? record.accountIndex,
                accountLabel: account?.accountTypeName ?? "Platform Payment",
                keyClass: account?.keyClass ?? 0
            )
        }
        return grouped
            .map { ($0.key, $0.value.sorted { $0.addressIndex < $1.addressIndex }) }
            .sorted { $0.0 < $1.0 }
    }

    var body: some View {
        List {
            ForEach(Array(groups.enumerated()), id: \.offset) { _, pair in
                let (key, addresses) = pair
                Section(header: Text(sectionTitle(for: key))) {
                    ForEach(addresses) { record in
                        StorageExplorerLink(destination: PlatformAddressDetailView(record: record)) {
                            addressRow(record)
                        }
                    }
                }
            }
        }
        .storageExplorerPage("Platform Addresses (\(records.count))")
        .overlay {
            if records.isEmpty {
                ContentUnavailableView(
                    "No Records" as String,
                    systemImage: "creditcard"
                )
            }
        }
    }

    /// Header format: `"WalletName · Platform Payment #N · key class K"`.
    /// `keyClass` is elided when zero (the common default) to reduce
    /// visual noise.
    private func sectionTitle(for key: GroupKey) -> String {
        var title = "\(key.walletLabel) · \(key.accountLabel) #\(key.accountIndex)"
        if key.keyClass != 0 {
            title += " · key class \(key.keyClass)"
        }
        return title
    }

    private func walletLabel(for wallet: PersistentWallet?, fallbackId: Data) -> String {
        if let wallet = wallet {
            if let name = wallet.name, !name.isEmpty { return name }
            let prefix = wallet.walletId.prefix(4).map { String(format: "%02x", $0) }.joined()
            return "Wallet \(prefix)…"
        }
        let prefix = fallbackId.prefix(4).map { String(format: "%02x", $0) }.joined()
        return prefix.isEmpty ? "Unknown Wallet" : "Wallet \(prefix)…"
    }

    private func addressRow(_ record: PersistentPlatformAddress) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(record.address)
                .font(.system(.caption, design: .monospaced))
                .lineLimit(1).truncationMode(.middle)
            HStack(spacing: 8) {
                Text(verbatim: "#\(record.addressIndex.formatted())")
                if record.isUsed { Text(verbatim: "• used") }
                if record.balance > 0 { Text(verbatim: "• \(record.balance.formatted())") }
            }
            .font(.caption2)
            .foregroundColor(Color.dash.secondaryText)
        }
    }
}

// MARK: - PersistentTxo

struct UtxoStorageListView: View {
    @Query(sort: \PersistentTxo.createdAt, order: .reverse)
    private var records: [PersistentTxo]

    var body: some View {
        List(records) { record in
            StorageExplorerLink(destination: UtxoStorageDetailView(record: record)) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(record.outpointHex)
                        .font(.system(.caption, design: .monospaced))
                        .lineLimit(1).truncationMode(.middle)
                    HStack {
                        Text(record.formattedAmount).font(.caption)
                        Spacer()
                        if record.isSpent {
                            Text("Spent",
                                comment: "Menu › Tools › Storage Explorer › UTXOs: badge on a coin, an adjective: it has been spent.").font(.caption2).foregroundColor(.red)
                        } else {
                            Text(verbatim: "Unspent").font(.caption2).foregroundColor(.green)
                        }
                    }
                }
            }
        }
        .storageExplorerPage("UTXOs (\(records.count))")
        .overlay {
            if records.isEmpty { ContentUnavailableView("No Records" as String, systemImage: "bitcoinsign.circle") }
        }
    }
}

// MARK: - PersistentWalletManagerMetadata

struct WalletManagerMetadataStorageListView: View {
    @Query(sort: \PersistentWalletManagerMetadata.lastUpdated, order: .reverse)
    private var records: [PersistentWalletManagerMetadata]

    var body: some View {
        List(records) { record in
            StorageExplorerLink(destination: WalletManagerMetadataStorageDetailView(record: record)) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(record.network.networkName).font(.body)
                    Text(verbatim: "Height \(record.combinedSyncHeight.formatted()) · "
                        + "\(record.walletCount.formatted()) wallets")
                        .font(.caption).foregroundColor(Color.dash.secondaryText)
                }
            }
        }
        .storageExplorerPage("Manager Metadata (\(records.count))")
        .overlay { if records.isEmpty { ContentUnavailableView("No Records" as String, systemImage: "gearshape.2") } }
    }
}

// MARK: - DashPay family (ported from SwiftExampleApp's storage explorer;
// network filtering dropped — dashwallet's ModelContainer is per-network)

/// "<first 4 hex>…<last 4 hex>" of a 32-byte id, keeping rows concise —
/// the same truncation the example app's list views use.
private func shortIdHex(_ data: Data) -> String {
    guard data.count >= 8 else {
        return data.map { String(format: "%02x", $0) }.joined()
    }
    let head = data.prefix(4).map { String(format: "%02x", $0) }.joined()
    let tail = data.suffix(4).map { String(format: "%02x", $0) }.joined()
    return "\(head)…\(tail)"
}

// MARK: - PersistentDPNSName

struct DPNSNameStorageListView: View {
    @Query(sort: \PersistentDPNSName.acquiredAt, order: .reverse)
    private var records: [PersistentDPNSName]

    var body: some View {
        List(records) { record in
            StorageExplorerLink(destination: DPNSNameStorageDetailView(record: record)) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: "\(record.label).\(record.parentDomainName)")
                        .font(.body).lineLimit(1)
                    Text(record.identity.identityIdBase58)
                        .font(.caption).foregroundColor(Color.dash.secondaryText)
                        .lineLimit(1).truncationMode(.middle)
                }
            }
        }
        .storageExplorerPage("DPNS Names (\(records.count))")
        .overlay { if records.isEmpty { ContentUnavailableView("No Records" as String, systemImage: "at") } }
    }
}

// MARK: - PersistentDashpayProfile

/// One row per (network, identity) — the wallet's own cached DashPay
/// profiles. Newest profile update first.
struct DashpayProfileStorageListView: View {
    @Query(sort: \PersistentDashpayProfile.lastUpdated, order: .reverse)
    private var records: [PersistentDashpayProfile]

    var body: some View {
        List(records) { record in
            StorageExplorerLink(destination: DashpayProfileStorageDetailView(record: record)) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(record.displayName ?? "(no display name)")
                        .font(.body).lineLimit(1)
                    Text(record.identity.identityIdBase58)
                        .font(.caption).foregroundColor(Color.dash.secondaryText)
                        .lineLimit(1).truncationMode(.middle)
                }
            }
        }
        .storageExplorerPage("DashPay Profiles (\(records.count))")
        .overlay {
            if records.isEmpty { ContentUnavailableView("No Records" as String, systemImage: "person.text.rectangle") }
        }
    }
}

// MARK: - PersistentDashpayContactProfile

/// Cached counterparty profiles, one row per (owner, contact).
struct DashpayContactProfileStorageListView: View {
    @Query(sort: \PersistentDashpayContactProfile.lastUpdated, order: .reverse)
    private var records: [PersistentDashpayContactProfile]

    var body: some View {
        List(records) { record in
            StorageExplorerLink(destination: DashpayContactProfileStorageDetailView(record: record)) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(record.displayName ?? "(no display name)")
                        .font(.body).lineLimit(1)
                    Text(shortIdHex(record.contactIdentityId))
                        .font(.system(.caption, design: .monospaced))
                        .foregroundColor(Color.dash.secondaryText)
                }
            }
        }
        .storageExplorerPage("Contact Profiles (\(records.count))")
        .overlay {
            if records.isEmpty { ContentUnavailableView("No Records" as String, systemImage: "person.crop.circle") }
        }
    }
}

// MARK: - PersistentDashpayContactRequest

/// Grouped by direction (Outgoing / Incoming) — the encrypted payload
/// differs per direction, so the two directions are inherently distinct
/// rows even for the same (owner, contact) pair. Newest first per section.
struct DashpayContactRequestStorageListView: View {
    @Query private var records: [PersistentDashpayContactRequest]

    private var outgoing: [PersistentDashpayContactRequest] {
        records.filter { $0.isOutgoing }
            .sorted { $0.createdAtMillis > $1.createdAtMillis }
    }

    private var incoming: [PersistentDashpayContactRequest] {
        records.filter { !$0.isOutgoing }
            .sorted { $0.createdAtMillis > $1.createdAtMillis }
    }

    var body: some View {
        List {
            if !outgoing.isEmpty {
                Section("Outgoing (\(outgoing.count.formatted()))" as String) {
                    ForEach(outgoing) { record in
                        contactRequestLink(record)
                    }
                }
            }
            if !incoming.isEmpty {
                Section("Incoming (\(incoming.count.formatted()))" as String) {
                    ForEach(incoming) { record in
                        contactRequestLink(record)
                    }
                }
            }
        }
        .storageExplorerPage("Contact Requests (\(records.count))")
        .overlay {
            if records.isEmpty {
                ContentUnavailableView("No Records" as String, systemImage: "person.crop.circle.badge.plus")
            }
        }
    }

    @ViewBuilder
    private func contactRequestLink(_ record: PersistentDashpayContactRequest) -> some View {
        StorageExplorerLink(destination: DashpayContactRequestStorageDetailView(record: record)) {
            VStack(alignment: .leading, spacing: 4) {
                Text(shortIdHex(record.contactIdentityId))
                    .font(.system(.body, design: .monospaced))
                    .lineLimit(1).truncationMode(.middle)
                Text(verbatim: "from \(shortIdHex(record.ownerIdentityId))")
                    .font(.caption).foregroundColor(Color.dash.secondaryText)
                    .lineLimit(1).truncationMode(.middle)
            }
        }
    }
}

// MARK: - PersistentDashpayPayment

struct DashpayPaymentStorageListView: View {
    @Query(sort: \PersistentDashpayPayment.createdAt, order: .reverse)
    private var records: [PersistentDashpayPayment]

    var body: some View {
        List(records) { record in
            StorageExplorerLink(destination: DashpayPaymentStorageDetailView(record: record)) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(record.direction == .sent ? "Sent" : "Received")
                            .font(.body)
                        Spacer()
                        Text(String(format: "%.8f DASH", Double(record.amountDuffs) / 100_000_000))
                            .font(.system(.caption, design: .monospaced))
                    }
                    Text(record.txid)
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundColor(Color.dash.secondaryText)
                        .lineLimit(1).truncationMode(.middle)
                }
            }
        }
        .storageExplorerPage("DashPay Payments (\(records.count))")
        .overlay {
            if records.isEmpty { ContentUnavailableView("No Records" as String, systemImage: "arrow.left.arrow.right.circle") }
        }
    }
}

// MARK: - PersistentInvitation

struct InvitationStorageListView: View {
    @Query(sort: [SortDescriptor(\PersistentInvitation.createdAtSecs, order: .reverse)])
    private var records: [PersistentInvitation]

    var body: some View {
        List(records) { record in
            StorageExplorerLink(destination: InvitationStorageDetailView(record: record)) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(record.outPointHex)
                        .font(.system(.caption, design: .monospaced))
                        .lineLimit(1).truncationMode(.middle)
                    HStack(spacing: 8) {
                        Text(invitationStatusLabel(record.statusRaw))
                            .font(.caption2).foregroundColor(Color.dash.secondaryText)
                        Spacer()
                        Text(String(format: "%.8f DASH", Double(record.amountDuffs) / 100_000_000))
                            .font(.system(.caption2, design: .monospaced))
                            .foregroundColor(Color.dash.secondaryText)
                    }
                }
            }
        }
        .storageExplorerPage("Sent Invitations (\(records.count))")
        .overlay {
            if records.isEmpty { ContentUnavailableView("No Invitations" as String, systemImage: "paperplane") }
        }
    }
}

// MARK: - PersistentDashpayIgnoredSender

struct DashpayIgnoredSenderStorageListView: View {
    @Query(sort: \PersistentDashpayIgnoredSender.ignoredAt, order: .reverse)
    private var records: [PersistentDashpayIgnoredSender]

    var body: some View {
        List(records) { record in
            StorageExplorerLink(destination: DashpayIgnoredSenderStorageDetailView(record: record)) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(verbatim: "ignored sender")
                            .font(.body)
                        Spacer()
                        Text(record.ignoredAt, style: .date)
                            .font(.caption).foregroundColor(Color.dash.secondaryText)
                    }
                    Text(shortIdHex(record.ignoredSenderId))
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundColor(Color.dash.secondaryText)
                }
            }
        }
        .storageExplorerPage("Ignored Senders (\(records.count))")
        .overlay {
            if records.isEmpty { ContentUnavailableView("No Records" as String, systemImage: "person.crop.circle.badge.xmark") }
        }
    }
}
