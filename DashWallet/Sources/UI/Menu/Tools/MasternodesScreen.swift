//
//  MasternodesScreen.swift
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

import Combine
import DashUIKit
import SwiftDashSDK
import SwiftUI
import UIKit

private let logger = AppLogger(category: "masternodes-screen")

// MARK: - MasternodesViewModel

/// Tools → Masternodes: the wallet's masternodes/evonodes from the Rust
/// aggregation (`PlatformWalletManager.masternodes(for:)`), the same source
/// the masternode-keys usage resolver reads. Live snapshot — nothing is
/// persisted on the app side.
@MainActor
final class MasternodesViewModel: ObservableObject {
    @Published private(set) var masternodes: [PlatformMasternode] = []
    /// Masternodes the user tracks independently of every wallet (SDK
    /// registry; `source == .tracked`). A node that is also one of the
    /// wallet's own is shown only in the wallet list.
    @Published private(set) var trackedMasternodes: [PlatformMasternode] = []
    /// The tracked masternodes could not be read, so `trackedMasternodes` is
    /// empty without meaning that nothing is tracked.
    @Published private(set) var trackedUnreadable = false
    @Published private(set) var loaded = false
    /// Current-epoch proposal tallies for the wallet's evonodes, mirrored
    /// from the shared `EvonodeEpochBlocksMonitor` (privacy-preserving range
    /// scan, one refresh policy for every screen). `nil` until fetched /
    /// when there are no active evonodes.
    @Published private(set) var epochBlocks: EvonodeEpochBlocks?

    private let epochBlocksMonitor: EvonodeEpochBlocksMonitor
    private var cancellables = Set<AnyCancellable>()

    init(epochBlocksMonitor: EvonodeEpochBlocksMonitor = .shared) {
        self.epochBlocksMonitor = epochBlocksMonitor
        epochBlocksMonitor.$blocks
            .receive(on: DispatchQueue.main)
            .sink { [weak self] blocks in self?.epochBlocks = blocks }
            .store(in: &cancellables)
        // The list and its ownership indexes change on the same events the
        // monitor reacts to (sync done, wallet / network switch) — reload
        // them while the screen stays visible.
        epochBlocksMonitor.$contextVersion
            .dropFirst()
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.load() }
            .store(in: &cancellables)
    }

    /// Registrations still on the network — active, PoSe-banned, or (before
    /// the list arrives) indeterminate. These stay expanded at the top: an
    /// inactive node is a problem the user probably wants to see, not
    /// history.
    var currentMasternodes: [PlatformMasternode] {
        masternodes.filter { MasternodeStatus(rawValue: $0.status) != .retired }
    }

    /// Registrations no longer in the masternode list — collateral spent,
    /// revoked, or expired. History: shown in a collapsed section at the
    /// bottom.
    var retiredMasternodes: [PlatformMasternode] {
        masternodes.filter { MasternodeStatus(rawValue: $0.status) == .retired }
    }

    /// In-wallet key index by base58 address for the two address-carrying
    /// families. Operator/platform ownership comes pre-resolved on the
    /// aggregation row; owner/voting is joined here against the derived
    /// address pool (same join as `MasternodeKeyUsage`).
    private var ownerIndexByAddress: [String: UInt32] = [:]
    private var votingIndexByAddress: [String: UInt32] = [:]

    func load() {
        defer { loaded = true }
        guard let manager = SwiftDashSDKHost.shared.manager,
              let walletId = SwiftDashSDKHost.shared.wallet?.walletId else {
            masternodes = []
            trackedMasternodes = []
            trackedUnreadable = false
            return
        }
        masternodes = manager.masternodes(for: walletId)
            .sorted { $0.orderIndex < $1.orderIndex }
        let walletHashes = Set(masternodes.map(\.proTxHash))
        do {
            trackedMasternodes = try manager.trackedMasternodes()
                .filter { !walletHashes.contains($0.proTxHash) }
            trackedUnreadable = false
        } catch {
            logger.error("🧱 MASTERNODE :: could not read the tracked masternodes: \(error)")
            trackedMasternodes = []
            trackedUnreadable = true
        }
        guard !masternodes.isEmpty else { return }

        ownerIndexByAddress = MasternodeKeyUsage.indexByAddress(
            family: .owner,
            targets: Set(masternodes.compactMap(\.ownerAddress)))
        votingIndexByAddress = MasternodeKeyUsage.indexByAddress(
            family: .voting,
            targets: Set(masternodes.compactMap(\.votingAddress)))
        // Routine trigger (screen appear) — the monitor throttles, and reacts
        // to sync-done / foreground / wallet / network changes on its own.
        epochBlocksMonitor.refresh()
    }

    /// Blocks proposed this epoch by `masternode`, once fetched (evonodes only).
    func epochBlocks(for masternode: PlatformMasternode) -> UInt64? {
        epochBlocks?.blocksByProTxHash[masternode.proTxHash]
    }

    /// Ownership subtitle for the owner key ("ProviderOwnerKeys #4" /
    /// "not in this wallet"), mirroring the SDK's `keyOwnershipLabel`.
    func ownerOwnership(for masternode: PlatformMasternode) -> String {
        ownershipLabel(index: masternode.ownerAddress.flatMap { ownerIndexByAddress[$0] },
                       accountType: 9)
    }

    /// In-wallet `ProviderOwnerKeys` index of the masternode's owner key
    /// (from the address join), or `nil`. Passed to the SDK withdrawal
    /// preflight as a VERIFIED hint so restored wallets whose in-memory
    /// pool has no watermark still resolve owner keys above the default
    /// scan window.
    func ownerKeyIndex(for masternode: PlatformMasternode) -> UInt32? {
        masternode.ownerAddress.flatMap { ownerIndexByAddress[$0] }
    }

    func votingOwnership(for masternode: PlatformMasternode) -> String {
        ownershipLabel(index: masternode.votingAddress.flatMap { votingIndexByAddress[$0] },
                       accountType: 8)
    }

    private func ownershipLabel(index: UInt32?, accountType: UInt8) -> String {
        PersistentMasternode.keyOwnershipLabel(
            inWallet: index != nil,
            accountType: accountType,
            index: index ?? 0)
    }
}

// MARK: - PlatformMasternode display helpers

/// Display formatting for the aggregation snapshot, following the SDK's
/// `PersistentMasternode` conventions: txids render in block-explorer
/// (reversed) hex, key hashes in forward order. Internal: the evonode
/// withdrawal screens reuse `displayTitle`.
extension PlatformMasternode {
    var typeName: String {
        isEvonode
            ? String(localized: "Evonode", comment: "")
            : String(localized: "Masternode", comment: "")
    }

    /// "Evonode 2" / "Masternode 5" — evonodes and masternodes number
    /// independently (1-based `typeIndex`).
    var displayTitle: String {
        "\(typeName) \(typeIndex)"
    }

    var masternodeStatus: MasternodeStatus {
        MasternodeStatus(rawValue: status) ?? .unknown
    }

    var statusName: String {
        switch masternodeStatus {
        case .active: return String(localized: "Active", comment: "Masternode status")
        case .inactive: return String(localized: "PoSe banned", comment: "Masternode status")
        case .retired: return String(localized: "Retired", comment: "Masternode status")
        case .unknown: return String(localized: "Unknown", comment: "Masternode status")
        }
    }

    var statusColor: Color {
        switch masternodeStatus {
        case .active: return .green
        case .inactive: return .orange
        case .retired: return .red
        case .unknown: return .secondary
        }
    }

    var proTxHashHex: String {
        proTxHash.reversed().map { String(format: "%02x", $0) }.joined()
    }

    var ownerKeyHashHex: String? {
        ownerKeyHash.map { $0.map { String(format: "%02x", $0) }.joined() }
    }

    var votingKeyHashHex: String? {
        votingKeyHash.map { $0.map { String(format: "%02x", $0) }.joined() }
    }

    var operatorPublicKeyHex: String? {
        operatorPublicKey.map { $0.map { String(format: "%02x", $0) }.joined() }
    }

    var platformNodeIdHex: String? {
        platformNodeId.map { $0.map { String(format: "%02x", $0) }.joined() }
    }

    var collateralDisplay: String? {
        guard let txid = collateralTxid else { return nil }
        let hex = txid.reversed().map { String(format: "%02x", $0) }.joined()
        return "\(hex):\(collateralVout)"
    }
}

// MARK: - MasternodesScreen

struct MasternodesScreen: View {
    /// Weak: this page sits in `vc`'s own stack.
    weak var vc: UINavigationController?
    @StateObject private var viewModel = MasternodesViewModel()

    /// The UIKit wrapper every entry point (Governance menu, home card) uses.
    /// The list and every screen it opens are pushed on `navigation` as
    /// `UIHostingController`s, each drawing its own `DashUIKit.NavigationBar`.
    static func hostingController(popFrom navigation: UINavigationController) -> UIViewController {
        let hosting = UIHostingController(rootView: MasternodesScreen(vc: navigation))
        return hosting
    }

    /// Retired registrations are history — collapsed until asked for.
    @State private var isRetiredExpanded = false

    var body: some View {
        VStack(spacing: 0) {
            DashUIKit.NavigationBar(
                leading: {
                    DashUIKit.NavigationBarElement.back.button {
                        vc?.popViewController(animated: true)
                    }
                },
                central: {
                    Text(String(localized: "Masternodes", comment: "Masternodes"))
                        .dashFont(.subheadMedium)
                        .foregroundColor(.dash.primaryText)
                },
                trailing: {
                    DashUIKit.NavigationBarElement.plus.button {
                        vc?.pushViewController(
                            UIHostingController(rootView: AddMasternodeScreen(vc: vc, onTracked: { viewModel.load() })),
                            animated: true)
                    }
                    .accessibilityLabel(String(localized: "Add masternode", comment: "Add masternode"))
                })

            list
        }
        .background(Color(UIColor.systemGroupedBackground).ignoresSafeArea())
        .navigationBarHidden(true)
        .onAppear {
            viewModel.load()
        }
    }

    private var list: some View {
        List {
            if viewModel.loaded && viewModel.masternodes.isEmpty && viewModel.trackedMasternodes.isEmpty
                && !viewModel.trackedUnreadable {
                Section {
                    VStack(spacing: 12) {
                        Image(systemName: "server.rack")
                            .font(.system(size: 40))
                            .foregroundColor(Color.dash.tertiaryText)

                        Text(String(localized: "No masternodes yet", comment: "Masternodes"))
                            .font(.headline)

                        Text(String(localized: "Masternodes and evonodes registered with this wallet's keys will appear here after the wallet syncs.", comment: "Masternodes"))
                            .font(.caption)
                            .foregroundColor(Color.dash.secondaryText)
                            .multilineTextAlignment(.center)

                        Text(String(localized: "You can also track any masternode on the network — by IP, proTxHash, or one of its keys — with the + button.", comment: "Add masternode"))
                            .font(.caption)
                            .foregroundColor(Color.dash.secondaryText)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 20)
                }
            } else {
                if !viewModel.currentMasternodes.isEmpty {
                    Section {
                        ForEach(viewModel.currentMasternodes, id: \.proTxHash) { masternode in
                            row(for: masternode)
                        }
                    }
                }

                if viewModel.trackedUnreadable {
                    Section(String(localized: "Tracked", comment: "Tracked masternodes")) {
                        Text(String(localized: "Couldn't read your tracked masternodes.", comment: "Tracked masternodes"))
                            .font(.subheadline)
                            .foregroundColor(Color.dash.secondaryText)

                        Button(String(localized: "Try again", comment: "Tracked masternodes")) {
                            viewModel.load()
                        }
                        .font(.subheadline)
                    }
                } else if !viewModel.trackedMasternodes.isEmpty {
                    Section(String(localized: "Tracked", comment: "Tracked masternodes")) {
                        ForEach(viewModel.trackedMasternodes, id: \.proTxHash) { masternode in
                            trackedRow(for: masternode)
                        }
                    }
                }

                if !viewModel.retiredMasternodes.isEmpty {
                    Section {
                        DisclosureGroup(isExpanded: $isRetiredExpanded) {
                            ForEach(viewModel.retiredMasternodes, id: \.proTxHash) { masternode in
                                row(for: masternode)
                            }
                        } label: {
                            HStack {
                                Text(String(localized: "Retired", comment: "Masternodes"))
                                    .font(.subheadline)
                                    .fontWeight(.medium)

                                Spacer()

                                Text(verbatim: "\(viewModel.retiredMasternodes.count.formatted())")
                                    .font(.caption)
                                    .foregroundColor(Color.dash.secondaryText)
                            }
                        }
                    }
                }
            }
        }
    }

    private func trackedRow(for masternode: PlatformMasternode) -> some View {
        Button {
            vc?.pushViewController(
                UIHostingController(rootView: TrackedMasternodeDetailScreen(
                    vc: vc,
                    record: masternode,
                    onChanged: { viewModel.load() })),
                animated: true)
        } label: {
            ListDisclosureRow {
                MasternodeListRow(
                    masternode: masternode,
                    epochBlocks: masternode.isEvonode ? viewModel.epochBlocks(for: masternode) : nil)
            }
            .foregroundColor(.primary)
        }
    }

    private func row(for masternode: PlatformMasternode) -> some View {
        Button {
            vc?.pushViewController(
                UIHostingController(rootView: MasternodeDetailScreen(
                    vc: vc,
                    masternode: masternode,
                    ownerOwnership: viewModel.ownerOwnership(for: masternode),
                    votingOwnership: viewModel.votingOwnership(for: masternode),
                    ownerKeyIndexHint: viewModel.ownerKeyIndex(for: masternode))),
                animated: true)
        } label: {
            ListDisclosureRow {
                MasternodeListRow(
                    masternode: masternode,
                    epochBlocks: masternode.isEvonode ? viewModel.epochBlocks(for: masternode) : nil)
            }
            .foregroundColor(.primary)
        }
    }
}

// MARK: - MasternodeListRow

private struct MasternodeListRow: View {
    let masternode: PlatformMasternode
    /// Blocks proposed this epoch (evonodes, once fetched).
    var epochBlocks: UInt64? = nil

    private static let countFormatter: NumberFormatter = {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        return formatter
    }()

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(masternode.label ?? masternode.displayTitle)
                    .font(.subheadline)
                    .fontWeight(.medium)

                if let service = masternode.serviceAddress {
                    Text(service)
                        .font(.caption)
                        .foregroundColor(Color.dash.secondaryText)
                }

                if let epochBlocks {
                    Text(epochBlocks == 1
                        ? String(localized: "1 block proposed this epoch", comment: "Evonode epoch blocks card")
                        : String(localized: "\(Self.countFormatter.string(from: NSNumber(value: epochBlocks)) ?? "\(epochBlocks)") blocks proposed this epoch", comment: "Evonode epoch blocks card"))
                        .font(.caption)
                        .foregroundColor(Color.dash.secondaryText)
                }
            }

            Spacer()

            Text(masternode.statusName)
                .font(.caption)
                .fontWeight(.medium)
                .foregroundColor(masternode.statusColor)
        }
        .padding(.vertical, 2)
    }
}

// MARK: - MasternodeDetailViewModel

/// SDK-backed state for one masternode's detail screen: the evonode's
/// claimable Platform balance and the withdrawal-key preflight. Owns every
/// SDK call so `MasternodeDetailScreen` only renders and forwards actions.
@MainActor
final class MasternodeDetailViewModel: ObservableObject {
    let masternode: PlatformMasternode
    /// Owner-key index from the list's address join, handed to the SDK
    /// preflight / claim as a verified hint (see `loadWithdrawalKeys`).
    let ownerKeyIndexHint: UInt32?

    /// Evonode claimable balance = the masternode identity's credit
    /// balance (identity id == display-order proTxHash). `nil` until
    /// fetched / when the identity isn't found / while an unconfirmed claim
    /// is being reconciled.
    @Published private(set) var claimableCredits: UInt64?
    @Published private(set) var balanceLoading = false
    @Published private(set) var balanceError: String?

    /// Which withdrawal signing keys this wallet holds for the evonode
    /// (SDK preflight, local + seedless). `nil` until resolved or when the
    /// preflight failed (`withdrawalKeysError`).
    @Published private(set) var withdrawalKeys: MasternodeWithdrawalKeys?
    @Published private(set) var withdrawalKeysError: String?

    init(masternode: PlatformMasternode, ownerKeyIndexHint: UInt32?) {
        self.masternode = masternode
        self.ownerKeyIndexHint = ownerKeyIndexHint
    }

    /// Evonodes only: resolve the withdrawal keys, then fetch the balance.
    func load() async {
        guard masternode.isEvonode else { return }
        loadWithdrawalKeys()
        await fetchClaimableBalance()
    }

    /// The claim was accepted; Platform proved `remaining` as the new balance.
    func applyWithdrawn(remainingCredits remaining: UInt64) {
        claimableCredits = remaining
    }

    /// The claim's outcome is ambiguous (broadcast accepted, result
    /// unconfirmed). Drop the stale balance SYNCHRONOUSLY — which hides
    /// Withdraw — before the re-read, so a second claim can't be started on
    /// a figure that may no longer exist; the re-read is the reconciliation.
    func reconcileAfterUnconfirmedOutcome() {
        claimableCredits = nil
        Task { await fetchClaimableBalance() }
    }

    /// Resolve which withdrawal keys this wallet holds — local and seedless
    /// (account-xpub derive-and-compare + address-pool lookup in Rust). The
    /// list's owner index is passed as a hint that Rust verifies by
    /// derivation, so an owner key above the default scan window (restored
    /// wallet, empty in-memory pool) still resolves.
    private func loadWithdrawalKeys() {
        guard let manager = SwiftDashSDKHost.shared.manager,
              let walletId = SwiftDashSDKHost.shared.wallet?.walletId else {
            withdrawalKeysError = String(localized: "Wallet is not ready. Try again in a moment.", comment: "Evonode withdrawal")
            return
        }
        do {
            withdrawalKeys = try manager.masternodeWithdrawalKeys(
                walletId: walletId,
                proTxHash: masternode.proTxHash,
                ownerKeyIndexHint: ownerKeyIndexHint)
            withdrawalKeysError = nil
        } catch {
            withdrawalKeys = nil
            withdrawalKeysError = String(
                localized: "Couldn't check which keys of this evonode are in the wallet.",
                comment: "Evonode withdrawal")
        }
    }

    /// Fetch the masternode identity's credit balance. The identity id IS
    /// the proTxHash in display (reversed) byte order; the stored bytes are
    /// raw wire order, so reverse before keying the fetch. The FFI call is
    /// blocking — run it off the main actor.
    func fetchClaimableBalance() async {
        guard let sdk = SwiftDashSDKHost.shared.sdk else {
            balanceError = String(localized: "Platform SDK not ready", comment: "Masternodes")
            return
        }
        let identityId = Data(masternode.proTxHash.reversed())
        balanceLoading = true
        balanceError = nil
        do {
            let balance = try await Task.detached(priority: .userInitiated) {
                try MasternodeClaimableBalance.fetch(sdk: sdk, identityId: identityId)
            }.value
            switch balance {
            case .credits(let credits):
                DWLogger.log("🧱 MASTERNODE :: claimable balance (wallet): credits")
                claimableCredits = credits
            case .noIdentity:
                DWLogger.log("🧱 MASTERNODE :: claimable balance (wallet): no Platform identity")
                claimableCredits = nil
                balanceError = String(localized: "This masternode has no Platform identity yet.", comment: "Masternodes")
            }
        } catch {
            logger.warning("🧱 MASTERNODE :: claimable balance (wallet): read failed with \(String(describing: type(of: error)), privacy: .public)")
            claimableCredits = nil
            balanceError = String(localized: "Couldn't fetch the balance (network error). Try Refresh.", comment: "Masternodes")
        }
        balanceLoading = false
    }
}

// MARK: - MasternodeDetailScreen

/// Detail for one aggregated masternode, mirroring the SwiftExampleApp's
/// `MasternodeDetailView`: overview, registration, keys, key ownership,
/// collateral, revocation, and (evonodes) the claimable Platform-credits
/// balance with a Withdraw entry point when this wallet holds a key that
/// can claim it (owner key → payout address only; payout/transfer key →
/// any destination). The claim itself lives in `EvonodeWithdrawalScreen`.
struct MasternodeDetailScreen: View {
    /// Weak: this page sits in `vc`'s own stack.
    weak var vc: UINavigationController?
    let masternode: PlatformMasternode
    let ownerOwnership: String
    let votingOwnership: String
    @StateObject private var viewModel: MasternodeDetailViewModel
    @State private var showUnbanSheet = false
    /// Set after a successful ProUpServTx broadcast: the DML entry stays
    /// PoSe-banned for a few more blocks, so the row must not invite a
    /// duplicate submission in that window.
    @State private var unbanSubmitted = false

    init(
        vc: UINavigationController?,
        masternode: PlatformMasternode,
        ownerOwnership: String,
        votingOwnership: String,
        ownerKeyIndexHint: UInt32? = nil
    ) {
        self.vc = vc
        self.masternode = masternode
        self.ownerOwnership = ownerOwnership
        self.votingOwnership = votingOwnership
        _viewModel = StateObject(wrappedValue: MasternodeDetailViewModel(
            masternode: masternode,
            ownerKeyIndexHint: ownerKeyIndexHint))
    }

    var body: some View {
        VStack(spacing: 0) {
            DashUIKit.NavigationBar(
                leading: {
                    DashUIKit.NavigationBarElement.back.button {
                        vc?.popViewController(animated: true)
                    }
                },
                central: {
                    Text(masternode.displayTitle)
                        .dashFont(.subheadMedium)
                        .foregroundColor(.dash.primaryText)
                })

            list
        }
        .background(Color(UIColor.systemGroupedBackground).ignoresSafeArea())
        .navigationBarHidden(true)
        .task {
            await viewModel.load()
        }
        .sheet(isPresented: $showUnbanSheet) {
            UnbanMasternodeSheet(
                record: masternode,
                keySource: .wallet(operatorKeyIndex: masternode.operatorKeyIndex),
                onSubmitted: { unbanSubmitted = true })
                .presentationDragIndicator(.hidden)
        }
    }

    private var list: some View {
        List {
            Section {
                HStack {
                    Label(masternode.typeName, systemImage: "server.rack")
                        .font(.headline)
                    Spacer()
                    Text(masternode.statusName)
                        .font(.subheadline)
                        .fontWeight(.medium)
                        .foregroundColor(masternode.statusColor)
                }
                if let service = masternode.serviceAddress {
                    MasternodeDetailRow(label: String(localized: "Service", comment: "Masternodes"), value: service)
                }
                if masternode.isEvonode {
                    requestStatusRow
                }
                unbanRows
            }

            Section(String(localized: "Registration", comment: "Masternodes")) {
                MasternodeCopyRow(label: "proTxHash", value: masternode.proTxHashHex)
                MasternodeDetailRow(
                    label: String(localized: "Registered at", comment: "Masternodes"),
                    value: masternode.hasRegistration
                        ? String(format: String(localized: "Height %u", comment: "Masternodes"),
                                 masternode.registrationHeight)
                        : String(localized: "Not in wallet history", comment: "Masternodes"))
                MasternodeDetailRow(
                    label: String(localized: "Provider transactions", comment: "Masternodes"),
                    value: "\(masternode.txCount)")
            }

            Section(String(localized: "Keys", comment: "Masternodes")) {
                if let owner = masternode.ownerAddress {
                    MasternodeCopyRow(label: String(localized: "Owner address", comment: "Masternodes"), value: owner)
                }
                if let ownerHash = masternode.ownerKeyHashHex {
                    MasternodeCopyRow(label: String(localized: "Owner key hash", comment: "Masternodes"), value: ownerHash)
                }
                if let voting = masternode.votingAddress {
                    MasternodeCopyRow(label: String(localized: "Voting address", comment: "Masternodes"), value: voting)
                }
                if let votingHash = masternode.votingKeyHashHex {
                    MasternodeCopyRow(label: String(localized: "Voting key hash", comment: "Masternodes"), value: votingHash)
                }
                if let operatorKey = masternode.operatorPublicKeyHex {
                    MasternodeCopyRow(label: String(localized: "Operator public key (BLS)", comment: "Masternodes"), value: operatorKey)
                }
                if let nodeId = masternode.platformNodeIdHex {
                    MasternodeCopyRow(label: String(localized: "Platform Node ID", comment: ""), value: nodeId)
                }
                if let payout = masternode.payoutAddress {
                    MasternodeCopyRow(label: String(localized: "Payout address", comment: "Masternodes"), value: payout)
                }
            }

            Section(String(localized: "Key ownership", comment: "Masternodes")) {
                MasternodeDetailRow(label: String(localized: "Owner", comment: "Masternodes"), value: ownerOwnership)
                MasternodeDetailRow(label: String(localized: "Voting", comment: "Masternodes"), value: votingOwnership)
                if masternode.operatorPublicKey != nil {
                    MasternodeDetailRow(
                        label: String(localized: "Operator", comment: "Masternodes"),
                        value: PersistentMasternode.keyOwnershipLabel(
                            inWallet: masternode.operatorInWallet,
                            accountType: masternode.operatorAccountType,
                            index: masternode.operatorKeyIndex))
                }
                if masternode.platformNodeId != nil {
                    // When Rust couldn't check platform ownership (pool not
                    // rehydrated yet), say so instead of claiming "not in
                    // this wallet".
                    MasternodeDetailRow(
                        label: String(localized: "Platform node", comment: "Masternodes"),
                        value: masternode.platformOwnershipChecked
                            ? PersistentMasternode.keyOwnershipLabel(
                                inWallet: masternode.platformInWallet,
                                accountType: masternode.platformAccountType,
                                index: masternode.platformKeyIndex)
                            : String(localized: "Not checked yet", comment: "Masternodes"))
                }
            }

            if let collateral = masternode.collateralDisplay {
                Section(String(localized: "Collateral", comment: "Masternodes")) {
                    MasternodeCopyRow(label: String(localized: "Outpoint", comment: "Masternodes"), value: collateral)
                }
            }

            if masternode.revoked {
                Section(String(localized: "Revocation", comment: "Masternodes")) {
                    MasternodeDetailRow(
                        label: String(localized: "Reason", comment: "Masternodes"),
                        value: "\(masternode.revocationReason)")
                }
            }

            // Platform credits accrue on the masternode's Platform identity
            // (evonodes only). Withdraw is offered when the wallet holds the
            // owner key or the payout (transfer) key — see
            // `EvonodeWithdrawalScreen` for the key rules.
            if masternode.isEvonode {
                Section(String(localized: "Claimable balance", comment: "Masternodes")) {
                    if viewModel.balanceLoading {
                        HStack(spacing: 8) {
                            // Explicitly SwiftUI's — the app declares its own
                            // `ProgressView` UIKit class that shadows it here.
                            SwiftUI.ProgressView().scaleEffect(0.8)
                            Text(String(localized: "Fetching…", comment: "Masternodes"))
                                .foregroundColor(Color.dash.secondaryText)
                        }
                    } else if let credits = viewModel.claimableCredits {
                        MasternodeDetailRow(
                            label: String(localized: "Balance", comment: "Masternodes"),
                            value: Self.creditsAsDash(credits))
                    } else if let error = viewModel.balanceError {
                        Text(error)
                            .font(.caption)
                            .foregroundColor(Color.dash.secondaryText)
                    }

                    Button {
                        Task { await viewModel.fetchClaimableBalance() }
                    } label: {
                        Label(String(localized: "Refresh", comment: ""), systemImage: "arrow.clockwise")
                    }
                    .disabled(viewModel.balanceLoading)

                    withdrawRows
                }
            }
        }
    }

    /// Unban entry point: shown while the node is PoSe-banned (or an unban
    /// funded from the shielded balance is still pending), enabled when this
    /// wallet holds the operator key that signs the ProUpServTx.
    @ViewBuilder
    private var unbanRows: some View {
        let pending = PendingMasternodeUnbanStore.shared.pending(forProTxHash: masternode.proTxHash) != nil
        if unbanSubmitted {
            Text(String(
                localized: "Unban submitted — the masternode list updates within a few blocks.",
                comment: "Masternode unban"))
                .font(.caption)
                .foregroundColor(Color.dash.secondaryText)
        } else if masternode.masternodeStatus == .inactive || pending {
            if masternode.operatorInWallet {
                Button {
                    showUnbanSheet = true
                } label: {
                    Label(
                        pending
                            ? String(localized: "Complete unban", comment: "Masternode unban")
                            : String(localized: "Unban masternode", comment: "Masternode unban"),
                        systemImage: "arrow.up.heart")
                        .foregroundColor(Color.dash.blue)
                }
            } else if masternode.masternodeStatus == .inactive {
                Text(String(
                    localized: "This wallet doesn't hold this masternode's operator key, so it can't be unbanned from here.",
                    comment: "Masternode unban"))
                    .font(.caption)
                    .foregroundColor(Color.dash.secondaryText)
            }
        }
    }

    /// Entry point to the node's DAPI `getStatus` self-report
    /// (`EvonodeStatusScreen`). Nothing is requested until the user taps —
    /// the pushed screen sends the request. Disabled, with the reason, when
    /// the aggregation doesn't know the node's DAPI address.
    @ViewBuilder
    private var requestStatusRow: some View {
        if masternode.platformDAPIAddress != nil {
            Button {
                vc?.pushViewController(
                    UIHostingController(rootView: EvonodeStatusScreen(vc: vc, masternode: masternode)),
                    animated: true)
            } label: {
                ListDisclosureRow {
                    Label(String(localized: "Request status", comment: "Evonode status"), systemImage: "antenna.radiowaves.left.and.right")
                        .foregroundColor(Color.dash.blue)
                }
            }
        } else {
            Label(String(localized: "Request status", comment: "Evonode status"), systemImage: "antenna.radiowaves.left.and.right")
                .foregroundColor(Color.dash.tertiaryText)
            Text(String(localized: "This evonode's DAPI address isn't known, so it can't be asked for its status.", comment: "Evonode status"))
                .font(.caption)
                .foregroundColor(Color.dash.secondaryText)
        }
    }

    /// Withdraw entry point + the one-line reason it is / isn't available.
    /// Shown only once the balance is known and positive.
    @ViewBuilder
    private var withdrawRows: some View {
        if let credits = viewModel.claimableCredits, credits > 0 {
            if let keys = viewModel.withdrawalKeys, keys.canWithdraw {
                Button {
                    vc?.pushViewController(
                        UIHostingController(rootView: EvonodeWithdrawalScreen(
                            vc: vc,
                            masternode: masternode,
                            keys: keys,
                            claimableCredits: credits,
                            ownerKeyIndexHint: viewModel.ownerKeyIndexHint,
                            onWithdrawn: { remaining in
                                viewModel.applyWithdrawn(remainingCredits: remaining)
                            },
                            onOutcomeUnconfirmed: {
                                viewModel.reconcileAfterUnconfirmedOutcome()
                            })),
                        animated: true)
                } label: {
                    ListDisclosureRow {
                        Label(String(localized: "Withdraw", comment: "Evonode withdrawal"), systemImage: "arrow.down.circle")
                            .foregroundColor(Color.dash.blue)
                    }
                }

                Text(keys.canChooseDestination
                    ? String(
                        localized: "This wallet holds the payout address key, so you can withdraw to any address.",
                        comment: "Evonode withdrawal")
                    : String(
                        localized: "This wallet holds the owner key, so withdrawals go to the registered payout address.",
                        comment: "Evonode withdrawal"))
                    .font(.caption)
                    .foregroundColor(Color.dash.secondaryText)
            } else if viewModel.withdrawalKeys != nil {
                Text(String(
                    localized: "This wallet holds neither the owner key nor the payout address key of this evonode, so its balance can't be withdrawn from here.",
                    comment: "Evonode withdrawal"))
                    .font(.caption)
                    .foregroundColor(Color.dash.secondaryText)
            } else if let error = viewModel.withdrawalKeysError {
                Text(error)
                    .font(.caption)
                    .foregroundColor(Color.dash.secondaryText)
            }
        }
    }

    /// 1 DASH = 100,000,000,000 credits.
    private static func creditsAsDash(_ credits: UInt64) -> String {
        String(format: "%.8f DASH", Double(credits) / 100_000_000_000.0)
    }
}

// MARK: - Rows

/// Label + trailing value row. Internal: `EvonodeStatusScreen` and the
/// tracked-masternode screens reuse it.
struct MasternodeDetailRow: View {
    let label: String
    let value: String

    var body: some View {
        HStack {
            Text(label)
                .font(.subheadline)
                .foregroundColor(Color.dash.secondaryText)
            Spacer()
            Text(value)
                .font(.subheadline)
                .fontWeight(.medium)
                .multilineTextAlignment(.trailing)
        }
    }
}

/// Caption + monospaced, tap-to-copy value block for hashes / addresses.
/// Internal: `EvonodeStatusScreen` and the tracked-masternode screens
/// reuse it.
struct MasternodeCopyRow: View {
    let label: String
    let value: String
    @State private var copied = false

    var body: some View {
        Button {
            UIPasteboard.general.string = value
            withAnimation { copied = true }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                withAnimation { copied = false }
            }
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(label)
                        .font(.caption)
                        .foregroundColor(Color.dash.secondaryText)
                    Spacer()
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                        .font(.caption)
                        .foregroundColor(copied ? .green : .dash.blue)
                }
                Text(value)
                    .font(.system(.footnote, design: .monospaced))
                    .foregroundColor(Color.dash.primaryText)
                    .lineLimit(nil)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .buttonStyle(.plain)
    }
}
