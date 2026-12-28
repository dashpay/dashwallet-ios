//
//  Created by Claude Code
//  Copyright © 2026 Dash Core Group. All rights reserved.
//
//  Licensed under the MIT License (the "License");
//  you may not use this file except in compliance with the License.
//  Unless required by applicable law or agreed to in writing, software
//  distributed under the License is distributed on an "AS IS" BASIS,
//  WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
//  See the License for the specific language governing permissions and
//  limitations under the License.
//

import DashUIKit
import SwiftDashSDK
import SwiftUI
import UIKit

private let logger = AppLogger(category: "tracked-masternode-detail-screen")

// MARK: - TrackedMasternodeDetailViewModel

/// Detail state for one TRACKED (wallet-independent) masternode: the SDK
/// record (refreshable from the list / Platform / its ProRegTx), which key
/// roles have keys in the app's keychain vault, the claimable balance, and
/// the actions those keys enable.
@MainActor
final class TrackedMasternodeDetailViewModel: ObservableObject {
    @Published private(set) var record: PlatformMasternode
    @Published private(set) var attachedRoles: Set<MasternodeKeyRole> = []
    @Published private(set) var refreshing = false
    @Published private(set) var refreshError: String?

    /// Claimable balance of the node's Platform identity (evonodes).
    @Published private(set) var claimableCredits: UInt64?
    @Published private(set) var balanceLoading = false
    @Published private(set) var balanceError: String?

    /// Withdraw state (sheet).
    @Published var withdrawAmountText = ""
    @Published var withdrawDestination = ""
    @Published private(set) var withdrawing = false
    @Published private(set) var withdrawError: String?

    let vault: TrackedMasternodeKeyVaulting

    init(record: PlatformMasternode, vault: TrackedMasternodeKeyVaulting = TrackedMasternodeKeyVault()) {
        self.record = record
        self.vault = vault
        reloadAttachedRoles()
    }

    func reloadAttachedRoles() {
        attachedRoles = vault.attachedRoles(for: record.proTxHash)
    }

    /// What the attached keys enable — the SDK's shared gating policy.
    var capabilities: MasternodeCapabilities {
        MasternodeCapabilities(holding: attachedRoles)
    }

    /// The role whose key signs a withdrawal, preferring the payout key
    /// (it can choose a destination). `nil` when neither key is attached.
    var withdrawalRole: MasternodeKeyRole? {
        if attachedRoles.contains(.ownerPayout) { return .ownerPayout }
        if attachedRoles.contains(.owner) { return .owner }
        return nil
    }

    func load() async {
        await refresh()
        if record.isEvonode {
            await fetchClaimableBalance()
        }
    }

    /// Re-fetch the record: current list entry + Platform identities +
    /// (once) the registration transaction.
    func refresh() async {
        guard let manager = SwiftDashSDKHost.shared.manager, !refreshing else { return }
        refreshing = true
        refreshError = nil
        defer { refreshing = false }
        do {
            record = try await manager.refreshTrackedMasternode(proTxHash: record.proTxHash)
        } catch {
            refreshError = (error as? PlatformWalletError)?.errorDescription
                ?? error.localizedDescription
        }
    }

    /// Same identity-balance fetch as the wallet masternode detail: the
    /// identity id IS the proTxHash in display (reversed) order.
    func fetchClaimableBalance() async {
        guard let sdk = SwiftDashSDKHost.shared.sdk else {
            balanceError = String(localized: "Platform SDK not ready",
                comment: "Masternodes › node details: error under Claimable balance when the app's Dash Platform connection has not started. SDK = software library.")
            return
        }
        let identityId = Data(record.proTxHash.reversed())
        balanceLoading = true
        balanceError = nil
        do {
            let balance = try await Task.detached(priority: .userInitiated) {
                try MasternodeClaimableBalance.fetch(sdk: sdk, identityId: identityId)
            }.value
            switch balance {
            case .credits(let credits):
                DWLogger.log("🧱 MASTERNODE :: claimable balance (tracked): credits")
                claimableCredits = credits
            case .noIdentity:
                DWLogger.log("🧱 MASTERNODE :: claimable balance (tracked): no Platform identity")
                claimableCredits = nil
                balanceError = String(localized: "This masternode has no Platform identity yet.",
                    comment: "Masternodes › node details: error under Claimable balance: the evonode has no Dash Platform identity (account) yet, so no balance there.")
            }
        } catch {
            logger.warning("🧱 MASTERNODE :: claimable balance (tracked): read failed with \(String(describing: type(of: error)), privacy: .public)")
            claimableCredits = nil
            balanceError = String(localized: "Couldn't fetch the balance (network error). Try Refresh.",
                comment: "Masternodes › node details: error under Claimable balance when the balance failed to load. Refresh = the button below, translate as there.")
        }
        balanceLoading = false
    }

    func setLabel(_ label: String) {
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let manager = SwiftDashSDKHost.shared.manager else { return }
        try? manager.setTrackedMasternodeLabel(
            proTxHash: record.proTxHash,
            label: trimmed.isEmpty ? nil : trimmed)
        // Re-read the record (local registry call) so the navigation title
        // reflects the new label immediately, matching the list behind.
        do {
            if let updated = try manager.trackedMasternodes()
                .first(where: { $0.proTxHash == record.proTxHash }) {
                record = updated
            }
        } catch {
            refreshError = (error as? PlatformWalletError)?.errorDescription
                ?? error.localizedDescription
        }
    }

    /// Untrack: registry row + every vault key. The keys belong to the app,
    /// so they go when the tracking goes.
    func stopTracking() -> Bool {
        guard let manager = SwiftDashSDKHost.shared.manager else { return false }
        do {
            _ = try manager.untrackMasternode(proTxHash: record.proTxHash)
            vault.removeAllKeys(for: record.proTxHash)
            return true
        } catch {
            refreshError = (error as? PlatformWalletError)?.errorDescription
                ?? error.localizedDescription
            return false
        }
    }

    func removeKey(_ role: MasternodeKeyRole) {
        vault.removeKey(for: record.proTxHash, role: role)
        reloadAttachedRoles()
    }

    // MARK: Withdraw

    /// 1 DASH = 1e8 duffs × `EvonodeWithdrawalViewModel.creditsPerDuff`
    /// credits = 1e11 credits — the Platform protocol constant, kept out
    /// of the Views per the repo guardrails.
    private static let creditsPerDash =
        Decimal(100_000_000) * Decimal(EvonodeWithdrawalViewModel.creditsPerDuff)

    static func creditsAsDash(_ credits: UInt64) -> String {
        let dash = NSDecimalNumber(decimal: Decimal(credits) / creditsPerDash)
        return String(format: "%.8f DASH", dash.doubleValue)
    }

    /// Formatted balance / withdrawable amounts for the Views.
    var claimableBalanceText: String? {
        claimableCredits.map(Self.creditsAsDash)
    }

    var maxWithdrawText: String {
        Self.creditsAsDash(maxWithdrawCredits)
    }

    /// Highest amount the destination can receive: the balance minus the fee
    /// reserve the identity keeps back for the transition fee and the Core fee.
    var maxWithdrawCredits: UInt64 {
        guard let credits = claimableCredits else { return 0 }
        return credits > EvonodeWithdrawalViewModel.feeReserveCredits
            ? credits - EvonodeWithdrawalViewModel.feeReserveCredits
            : 0
    }

    var withdrawAmountCredits: UInt64? {
        guard let dash = Decimal(string: withdrawAmountText.replacingOccurrences(of: ",", with: ".")),
              dash > 0 else { return nil }
        let credits = dash * Self.creditsPerDash
        // `NSDecimalNumber.uint64Value` is undefined past UInt64.max — an
        // absurd typed amount could WRAP to a small value that then passes
        // the max-withdrawal check. Reject out-of-range input instead.
        guard credits <= Decimal(UInt64.max) else { return nil }
        return NSDecimalNumber(decimal: credits).uint64Value
    }

    var canSubmitWithdrawal: Bool {
        guard let amount = withdrawAmountCredits else { return false }
        let destinationOK = withdrawalRole == .owner
            || withdrawDestination.isEmpty
            || withdrawDestination.isValidDashAddressForCurrentNetwork
        return amount >= EvonodeWithdrawalViewModel.minWithdrawalCredits
            && amount <= maxWithdrawCredits
            && destinationOK
    }

    /// Authenticate, read the signing key from the vault, and submit the
    /// amount plus the Core fee (`WithdrawalCoreFee`), which Platform takes
    /// out of what it withdraws, so the destination receives the amount. The
    /// key text goes straight to the SDK for this one call.
    func submitWithdrawal() async -> Bool {
        guard let manager = SwiftDashSDKHost.shared.manager,
              let role = withdrawalRole,
              let amount = withdrawAmountCredits else {
            OwnerWithdrawalRefusal.logNotStarted("wallet or form not ready", screen: "tracked")
            return false
        }
        withdrawError = nil

        let outcome = await AuthenticationGate.authenticate(
            biometric: DWGlobalOptions.sharedInstance().biometricAuthEnabled)
        guard outcome == .ok else {
            OwnerWithdrawalRefusal.logNotStarted("authentication \(outcome)", screen: "tracked")
            return false
        }

        guard let keyText = vault.key(for: record.proTxHash, role: role) else {
            OwnerWithdrawalRefusal.logNotStarted("signing key missing", screen: "tracked")
            withdrawError = String(
                localized: "The signing key is missing from the keychain — re-add it and try again.",
                comment: "Masternodes › tracked node › Withdraw: error when the signing key is not in the device's keychain (secure key storage).")
            return false
        }

        withdrawing = true
        defer { withdrawing = false }
        do {
            let destination = withdrawDestination.trimmingCharacters(in: .whitespacesAndNewlines)
            let remaining = try await manager.trackedMasternodeWithdraw(
                proTxHash: record.proTxHash,
                amountCredits: WithdrawalCoreFee.grossCredits(forRecipientCredits: amount),
                role: role,
                key: keyText,
                destinationAddress: (role == .ownerPayout && !destination.isEmpty) ? destination : nil)
            DWLogger.log("MASTERNODE :: tracked withdrawal accepted, role \(role)")
            claimableCredits = remaining
            return true
        } catch let error as PlatformWalletError {
            OwnerWithdrawalRefusal.log(error, screen: "tracked", role: "\(role)")
            if case .masternodeWithdrawalUnconfirmed = error {
                // Ambiguous outcome: the nonce may be consumed. Drop the
                // stale figure and re-read before any retry is possible.
                claimableCredits = nil
                Task { await fetchClaimableBalance() }
                withdrawError = String(
                    localized: "The withdrawal was sent but its result couldn't be confirmed. The balance is being re-checked — don't retry until it settles.",
                    comment: "Masternodes › tracked node › Withdraw: error when the withdrawal was sent but its outcome is unknown; the balance reloads.")
            } else {
                withdrawError = OwnerWithdrawalRefusal.message(for: error) ?? PlatformRefusal.text(for: error)
            }
            return false
        } catch {
            OwnerWithdrawalRefusal.log(error, screen: "tracked", role: "\(role)")
            withdrawError = PlatformRefusal.text(for: error)
            return false
        }
    }
}

// MARK: - TrackedMasternodeDetailScreen

/// Detail for one tracked masternode: status and everything the SDK has
/// learned about it, the keys attached on this device (with add / remove),
/// and the actions those keys enable.
struct TrackedMasternodeDetailScreen: View {
    /// Weak: this page sits in `vc`'s own stack.
    weak var vc: UINavigationController?
    @StateObject private var viewModel: TrackedMasternodeDetailViewModel
    @State private var labelDraft: String
    @State private var showStopConfirm = false
    @State private var showWithdrawSheet = false
    @State private var showKeysSheet = false
    @State private var showUnbanSheet = false
    /// Set after a successful ProUpServTx broadcast: the DML entry stays
    /// PoSe-banned for a few more blocks, so the row must not invite a
    /// duplicate submission in that window.
    @State private var unbanSubmitted = false
    let onChanged: () -> Void

    init(vc: UINavigationController?, record: PlatformMasternode, onChanged: @escaping () -> Void) {
        self.vc = vc
        _viewModel = StateObject(wrappedValue: TrackedMasternodeDetailViewModel(record: record))
        _labelDraft = State(initialValue: record.label ?? "")
        self.onChanged = onChanged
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
                    Text(viewModel.record.label ?? viewModel.record.displayTitle)
                        .dashFont(.subheadMedium)
                        .foregroundColor(.dash.primaryText)
                })

            list
        }
        .background(Color(UIColor.systemGroupedBackground).ignoresSafeArea())
        .navigationBarHidden(true)
        .task { await viewModel.load() }
        .sheet(isPresented: $showWithdrawSheet) {
            TrackedWithdrawalSheet(viewModel: viewModel)
                .presentationDragIndicator(.hidden)
        }
        .sheet(isPresented: $showKeysSheet, onDismiss: { viewModel.reloadAttachedRoles() }) {
            TrackedKeyManagementSheet(record: viewModel.record, vault: viewModel.vault)
                .presentationDragIndicator(.hidden)
        }
        .sheet(isPresented: $showUnbanSheet) {
            UnbanMasternodeSheet(
                record: viewModel.record,
                keySource: .tracked(vault: viewModel.vault),
                onSubmitted: {
                    unbanSubmitted = true
                    Task {
                        await viewModel.refresh()
                        onChanged()
                    }
                })
                .presentationDragIndicator(.hidden)
        }
        .confirmationDialog(
            String(localized: "Stop tracking this masternode?", comment: "Masternodes › node details: title of the confirmation that removes a tracked masternode from the list."),
            isPresented: $showStopConfirm,
            titleVisibility: .visible
        ) {
            Button(String(localized: "Stop tracking",
                comment: "Masternodes › node details: destructive button in the dialog: remove the node from the tracked list."), role: .destructive) {
                if viewModel.stopTracking() {
                    onChanged()
                    vc?.popAfterPresentationEnds()
                }
            }
        } message: {
            Text(String(
                localized: "Any keys you added for it are deleted from this device's keychain too.",
                comment: "Masternodes › node details: message of the confirmation that removes a tracked masternode. Keychain = the device's secure key storage."))
        }
    }

    private var list: some View {
        List {
            overviewSection
            registrationSection
            keysSection
            balanceSection
            manageSection
        }
    }

    private var overviewSection: some View {
        Section {
            HStack {
                Label(viewModel.record.typeName, systemImage: "server.rack")
                    .font(.headline)
                Spacer()
                Text(String(localized: "Tracked",
                    comment: "Masternodes › node details: badge, an adjective: the user added this masternode to watch it; it is not one of the wallet's own."))
                    .font(.caption)
                    .fontWeight(.medium)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.dash.blue.opacity(0.15))
                    .foregroundColor(Color.dash.blue)
                    .clipShape(Capsule())
                Text(viewModel.record.statusName)
                    .font(.subheadline)
                    .fontWeight(.medium)
                    .foregroundColor(viewModel.record.statusColor)
            }
            if let service = viewModel.record.serviceAddress {
                MasternodeDetailRow(label: String(localized: "Service",
                    comment: "Masternodes › node details: row title; the value is the IP address and port. Service = where the node serves."), value: service)
            }
            TextField(String(localized: "Label (optional)",
                comment: "Masternodes › node details: placeholder of the field for a name the user gives the tracked masternode."), text: $labelDraft)
                .onSubmit {
                    viewModel.setLabel(labelDraft)
                    onChanged()
                }
        } footer: {
            if let error = viewModel.refreshError {
                Text(error)
            }
        }
    }

    private var registrationSection: some View {
        Section(String(localized: "Registration",
            comment: "Masternodes › node details: section title, a noun: the masternode's registration on the Dash network (its ID, collateral and keys).")) {
            MasternodeCopyRow(label: "proTxHash", value: viewModel.record.proTxHashHex)
            if viewModel.record.hasRegistration {
                MasternodeDetailRow(
                    label: String(localized: "Registered at",
                        comment: "Masternodes › node details: row title; the value is the block number where the masternode was registered (e.g. Height 1,234,567)."),
                    value: String(format: String(localized: "Height %u",
                        comment: "Masternodes › node details: value of the Registered at row. %u = a block number."), viewModel.record.registrationHeight))
            }
            if let collateral = viewModel.record.collateralDisplay {
                MasternodeCopyRow(label: String(localized: "Outpoint",
                    comment: "Masternodes › node details: row title; the value is the output holding the 1000 Dash collateral (transaction ID:index)."), value: collateral)
            }
            if let owner = viewModel.record.ownerAddress {
                MasternodeCopyRow(label: String(localized: "Owner address",
                    comment: "Masternodes › node details: row title; the value is the address of the masternode's owner key."), value: owner)
            }
            if let voting = viewModel.record.votingAddress {
                MasternodeCopyRow(label: String(localized: "Voting address",
                    comment: "Masternodes › node details: row title; the value is the address of the masternode's voting key."), value: voting)
            }
            if let operatorKey = viewModel.record.operatorPublicKeyHex {
                MasternodeCopyRow(label: String(localized: "Operator public key (BLS)",
                    comment: "Masternodes › node details: row title; the value is the operator's public key. Keep BLS (a key type)."), value: operatorKey)
            }
            if let nodeId = viewModel.record.platformNodeIdHex {
                MasternodeCopyRow(label: String(localized: "Platform Node ID",
                    comment: "Masternodes › node details: row title; the value is the evonode's node identifier on Dash Platform. ID = identifier."), value: nodeId)
            }
            if let payout = viewModel.record.payoutAddress {
                MasternodeCopyRow(label: String(localized: "Payout address",
                    comment: "Masternodes › node details: row title; the value is the address that receives the masternode's rewards."), value: payout)
            }
        }
    }

    private var keysSection: some View {
        Section {
            ForEach(TrackedMasternodeKeyVault.managedRoles, id: \.rawValue) { role in
                HStack {
                    Text(role.displayName)
                        .font(.subheadline)
                    Spacer()
                    if viewModel.attachedRoles.contains(role) {
                        Label(String(localized: "On this device",
                            comment: "Masternodes › node details: badge by a key type: the user's key for it is saved on this device."), systemImage: "key.fill")
                            .font(.caption)
                            .foregroundColor(.green)
                        Button(role: .destructive) {
                            viewModel.removeKey(role)
                        } label: {
                            Image(systemName: "trash")
                                .font(.caption)
                        }
                        .buttonStyle(.borderless)
                    } else {
                        Text(String(localized: "Not added",
                            comment: "Masternodes › node details: badge next to a key type in Keys on this device, an adjective: no key for it is saved on this device."))
                            .font(.caption)
                            .foregroundColor(Color.dash.tertiaryText)
                    }
                }
            }
            Button {
                showKeysSheet = true
            } label: {
                Label(String(localized: "Add keys",
                    comment: "Masternodes › node details: button that opens the sheet to enter the masternode's private keys. A verb phrase."), systemImage: "plus")
            }
        } header: {
            Text(String(localized: "Keys on this device", comment: "Masternodes › node details: section title: the masternode's private keys the user saved on this device."))
        } footer: {
            Text(String(
                localized: "Keys are stored in this device's keychain and never leave it except to sign the action you request.",
                comment: "Masternodes › node details: note under Keys on this device. Keychain = the device's secure key storage."))
        }
    }

    @ViewBuilder
    private var balanceSection: some View {
        if viewModel.record.isEvonode {
            Section(String(localized: "Claimable balance",
                comment: "Masternodes › node details: section title: the evonode's balance on Dash Platform that can be withdrawn. Claimable = available to withdraw.")) {
                if viewModel.balanceLoading {
                    HStack(spacing: 8) {
                        SwiftUI.ProgressView().scaleEffect(0.8)
                        Text(String(localized: "Fetching…",
                            comment: "Masternodes › node details: status in the Claimable balance section while the balance loads, next to a spinner."))
                            .foregroundColor(Color.dash.secondaryText)
                    }
                } else if let balance = viewModel.claimableBalanceText {
                    MasternodeDetailRow(
                        label: String(localized: "Balance",
                            comment: "Masternodes › node details: row title in the Claimable balance section, a noun: the evonode's Dash Platform balance."),
                        value: balance)
                } else if let error = viewModel.balanceError {
                    Text(error)
                        .font(.caption)
                        .foregroundColor(Color.dash.secondaryText)
                }

                Button {
                    Task { await viewModel.fetchClaimableBalance() }
                } label: {
                    Label(String(localized: "Refresh", comment: "Masternodes › node details: button, a verb: load the claimable balance again."), systemImage: "arrow.clockwise")
                }
                .disabled(viewModel.balanceLoading)

                if let credits = viewModel.claimableCredits, credits > 0 {
                    if viewModel.withdrawalRole != nil {
                        Button {
                            showWithdrawSheet = true
                        } label: {
                            Label(String(localized: "Withdraw",
                                comment: "Masternodes › node details: button, a verb: withdraw the evonode's Dash Platform balance."), systemImage: "arrow.down.circle")
                                .foregroundColor(Color.dash.blue)
                        }
                    } else {
                        Text(String(
                            localized: "Add this node's owner key or payout address key to withdraw from here.",
                            comment: "Masternodes › node details: note when no key needed to withdraw is saved. Payout address key = the key of the reward address."))
                            .font(.caption)
                            .foregroundColor(Color.dash.secondaryText)
                    }
                }
            }
        }
    }

    private var manageSection: some View {
        Section {
            unbanRows

            requestStatusRow

            Button {
                Task {
                    await viewModel.refresh()
                    onChanged()
                }
            } label: {
                if viewModel.refreshing {
                    HStack(spacing: 8) {
                        SwiftUI.ProgressView().scaleEffect(0.8)
                        Text(String(localized: "Refreshing…",
                            comment: "Masternodes › node details: label of the refresh button while the masternode's details reload, next to a spinner."))
                    }
                } else {
                    Label(String(localized: "Refresh details",
                        comment: "Masternodes › node details: button that reloads the masternode's details from the network. A verb phrase."), systemImage: "arrow.clockwise")
                }
            }
            .disabled(viewModel.refreshing)

            Button(role: .destructive) {
                showStopConfirm = true
            } label: {
                Label(String(localized: "Stop tracking",
                    comment: "Masternodes › node details: destructive button: remove this masternode from the tracked list. A verb phrase."), systemImage: "eye.slash")
                    .foregroundColor(.red)
            }
        }
    }

    /// Unban entry point: shown while the node is PoSe-banned (or an unban
    /// funded from the shielded balance is still pending), enabled when the
    /// operator key — the one that signs a ProUpServTx — is on this device.
    @ViewBuilder
    private var unbanRows: some View {
        let pending = PendingMasternodeUnbanStore.shared.pending(
            forProTxHash: viewModel.record.proTxHash) != nil
        if unbanSubmitted {
            Text(String(
                localized: "Unban submitted — the masternode list updates within a few blocks.",
                comment: "Masternodes › node details: note after an unban was sent. Unban = make a banned masternode valid again."))
                .font(.caption)
                .foregroundColor(Color.dash.secondaryText)
        } else if viewModel.record.masternodeStatus == .inactive || pending {
            if viewModel.capabilities.canUpdateService {
                Button {
                    showUnbanSheet = true
                } label: {
                    Label(
                        pending
                            ? String(localized: "Complete unban",
                                comment: "Masternodes › node details: button that finishes an unban waiting for funds. Unban = make a banned masternode valid again.")
                            : String(localized: "Unban masternode",
                                comment: "Masternodes › node details: button, a verb phrase: open the unban sheet. Unban = make a banned masternode valid again."),
                        systemImage: "arrow.up.heart")
                        .foregroundColor(Color.dash.blue)
                }
            } else if viewModel.record.masternodeStatus == .inactive {
                Text(String(
                    localized: "Add this masternode's operator key to unban it from here.",
                    comment: "Masternodes › node details: note when the masternode is banned and its operator key is not saved. Unban = make it valid again."))
                    .font(.caption)
                    .foregroundColor(Color.dash.secondaryText)
            }
        }
    }

    /// Ask the node itself for its DAPI status — the same
    /// `EvonodeStatusScreen` the wallet-owned detail pushes, keyed off the
    /// record's DAPI address (evonodes with a routable service address).
    @ViewBuilder
    private var requestStatusRow: some View {
        if viewModel.record.platformDAPIAddress != nil {
            Button {
                vc?.pushViewController(
                    UIHostingController(rootView: EvonodeStatusScreen(vc: vc, masternode: viewModel.record)),
                    animated: true)
            } label: {
                ListDisclosureRow {
                    Label(String(localized: "Request status",
                        comment: "Masternodes › node details: button, a verb phrase: ask the evonode for its status."), systemImage: "antenna.radiowaves.left.and.right")
                        .foregroundColor(Color.dash.blue)
                }
            }
        }
    }
}

// MARK: - TrackedWithdrawalSheet

/// Compact withdrawal form for a tracked evonode: amount, destination (when
/// signing with the payout key), authenticate, submit. The wallet-scoped
/// flow keeps its richer screen; this one signs with a vault key via
/// `trackedMasternodeWithdraw`.
private struct TrackedWithdrawalSheet: View {
    @ObservedObject var viewModel: TrackedMasternodeDetailViewModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        DashUIKit.BottomSheet(
            title: String(localized: "Withdraw", comment: "Masternodes › tracked node › Withdraw: sheet title, a verb: withdraw the evonode's Dash Platform balance."),
            showBackButton: .constant(false),
            background: Color(UIColor.systemGroupedBackground)
        ) {
            List {
                Section {
                    MasternodeDetailRow(
                        label: String(localized: "Available", comment: "Masternode detail › Withdraw: row title, the amount that can be withdrawn now. Adjective."),
                        value: viewModel.maxWithdrawText)
                    TextField(
                        String(localized: "Amount (DASH)", comment: "Masternodes › tracked node › Withdraw: placeholder of the amount field; the amount is in Dash."),
                        text: $viewModel.withdrawAmountText)
                        .keyboardType(.decimalPad)
                    if viewModel.withdrawalRole == .ownerPayout {
                        TextField(
                            String(localized: "Destination address (optional)",
                                comment: "Masternodes › tracked node › Withdraw: placeholder of the receiving address field; empty = the payout address."),
                            text: $viewModel.withdrawDestination)
                            .font(.system(.footnote, design: .monospaced))
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                    }
                } footer: {
                    Text(viewModel.withdrawalRole == .owner
                        ? String(
                            localized: "Signing with the owner key — the withdrawal goes to the registered payout address.",
                            comment: "Masternodes › tracked node › Withdraw: note when signing with the owner key. Payout address = where the rewards are paid.")
                        : String(
                            localized: "Signing with the payout address key. Leave the destination empty to withdraw to the payout address.",
                            comment: "Masternodes › tracked node › Withdraw: note under the fields when the withdrawal is signed with the payout address key."))
                }

                Section {
                    Button {
                        Task {
                            if await viewModel.submitWithdrawal() {
                                dismiss()
                            }
                        }
                    } label: {
                        if viewModel.withdrawing {
                            HStack(spacing: 8) {
                                SwiftUI.ProgressView().scaleEffect(0.8)
                                Text(String(localized: "Withdrawing…",
                                    comment: "Masternodes › tracked node › Withdraw: label of the Withdraw button while the withdrawal is sent, next to a spinner."))
                            }
                            .frame(maxWidth: .infinity)
                        } else {
                            Text(String(localized: "Withdraw", comment: "Masternodes › tracked node › Withdraw: button, a verb: send the withdrawal."))
                                .fontWeight(.semibold)
                                .frame(maxWidth: .infinity)
                        }
                    }
                    .disabled(!viewModel.canSubmitWithdrawal || viewModel.withdrawing)
                } footer: {
                    if let error = viewModel.withdrawError {
                        Text(error).foregroundColor(.red)
                    }
                }
            }
        }
    }
}

// MARK: - TrackedKeyManagementSheet

/// Add / replace keys for an already-tracked node — the same verified key
/// fields as the add flow, seeded from the tracked record.
private struct TrackedKeyManagementSheet: View {
    @StateObject private var viewModel: AddMasternodeViewModel
    @Environment(\.dismiss) private var dismiss

    init(record: PlatformMasternode, vault: TrackedMasternodeKeyVaulting) {
        let model = AddMasternodeViewModel(vault: vault)
        model.adoptTrackedRecord(record)
        _viewModel = StateObject(wrappedValue: model)
    }

    var body: some View {
        DashUIKit.BottomSheet(
            title: String(localized: "Add keys", comment: "Masternodes › tracked node › Add keys: sheet title; the user enters the masternode's private keys. A verb phrase."),
            showBackButton: .constant(false),
            background: Color(UIColor.systemGroupedBackground)
        ) {
            List {
                TrackedKeyFieldsSection(viewModel: viewModel)
                Section {
                    Button {
                        if viewModel.saveKeys() {
                            dismiss()
                        }
                    } label: {
                        Text(String(localized: "Save keys", comment: "Masternodes › tracked node › Add keys: button, a verb phrase: save the entered keys on this device."))
                            .fontWeight(.semibold)
                            .frame(maxWidth: .infinity)
                    }
                    .disabled(!viewModel.canSaveKeys)
                } footer: {
                    if !viewModel.canSaveKeys {
                        Text(String(
                            localized: "A key doesn't match this masternode — fix or clear it to continue.",
                            comment: "Masternodes › masternode keys: error under the key fields when an entered key does not belong to this masternode."))
                            .foregroundColor(.red)
                    }
                }
            }
        }
    }
}
