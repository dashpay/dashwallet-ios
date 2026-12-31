//
//  PlatformSyncStatusScreen.swift
//  DashWallet
//
//  Tools-menu screen observing `PlatformAddressSyncCoordinator`. Mirrors
//  the SwiftExampleApp "Platform Sync Status" section (see
//  `CoreContentView.swift` lines 139-326 in the swift-sdk package).
//  Surfaces BLAST L2 sync state: last sync time, platform balance,
//  active addresses, chain tip / checkpoint / last recent block / block
//  time, cumulative query counts with per-category badges, and manual
//  controls (Sync Now, Clear, Stop).
//
//  Unrelated to the neutered "SwiftDashSDK SPV Status" cell — that one
//  still represents L1 core SPV (currently disabled by the SDK refactor).
//

import SwiftUI
import DashUIKit
import UIKit

struct PlatformSyncStatusPresentationPolicy {
    static func visibleError(
        availability: PlatformAccountAvailability,
        lastError: String?
    ) -> String? {
        availability == .unavailable ? nil : lastError
    }
}

struct PlatformSyncStatusScreen: View {
    /// Weak: this page sits in `vc`'s own stack.
    private weak var vc: UINavigationController?

    @ObservedObject private var coordinator = PlatformAddressSyncCoordinator.shared
    @ObservedObject private var protocolCompatibility = SwiftDashSDKHost.shared.protocolCompatibility

    init(vc: UINavigationController?) {
        self.vc = vc
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Back button
            DashUIKit.NavigationBar(leading: {
                DashUIKit.NavigationBarElement.back.button { vc?.popViewController(animated: true) }
            })

            // Header
            HStack {
                Text(String(localized: "Platform Sync Status",
                    comment: "Sync Info › Platform Sync Status: screen title; the screen shows how the sync of Dash Platform addresses is going."))
                    .font(.title)
                    .fontWeight(.bold)
                    .foregroundColor(.dash.primaryText)
                Spacer()
            }
            .padding(.top, 30)
            .padding(.bottom, 20)
            .padding(.horizontal, 20)

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    stateCard
                    balanceCard
                    heightsCard
                    if coordinator.syncCountSinceLaunch > 0 {
                        queriesCard
                    }
                    addressesCard(
                        title: String(localized: "Platform Addresses (\(coordinator.derivedAddresses.count))", comment: "Menu › Sync Info › Platform Sync Status: heading of the list of the wallet's Dash Platform addresses. %lld = how many addresses are listed."),
                        addresses: coordinator.derivedAddresses)
                    if !postQuantumAddresses.isEmpty {
                        addressesCard(
                            title: PostQuantumAddressTexts.sectionTitle(count: postQuantumAddresses.count),
                            addresses: postQuantumAddresses)
                    }
                    if let lastError = PlatformSyncStatusPresentationPolicy.visibleError(
                        availability: coordinator.platformAccountAvailability,
                        lastError: coordinator.lastError
                    ) {
                        errorCard(message: lastError)
                    }
                    controlsCard
                    Spacer(minLength: 12)
                }
            }
            .padding(.horizontal, 20)
        }
        .background(Color.dash.primaryBackground)
        .navigationBarHidden(true)
    }

    private var postQuantumAddresses: [DerivedPlatformAddress] {
        PlatformRecipientPolicy.listedPostQuantumAddresses(
            coordinator.derivedPostQuantumAddresses,
            verifiedVersion: protocolCompatibility.snapshot?.verifiedVersion)
    }

    // MARK: - Cards

    private var stateCard: some View {
        HStack(spacing: 8) {
            if coordinator.isSyncing {
                SwiftUI.ProgressView().scaleEffect(0.7)
                Text(String(localized: "Syncing…", comment: "Sync Info › a sync status screen: status label next to a spinner while a sync is running."))
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(.dash.primaryText)
            } else if let lastSync = coordinator.lastSyncTime {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundColor(.green)
                LastSyncLabel(date: lastSync)
            } else {
                Image(systemName: "circle.dashed")
                    .foregroundColor(Color.dash.secondaryText)
                Text(stateDescription)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(Color.dash.secondaryText)
            }
            Spacer()
            if let network = coordinator.runningNetwork {
                Text(network.networkName)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(Color.dash.secondaryText)
            }
        }
        .padding(16)
        .background(Color.dash.secondaryBackground)
        .cornerRadius(12)
    }

    private var stateDescription: String {
        if coordinator.platformAccountAvailability == .unavailable {
            return String(localized: "No Platform wallet on this account",
                comment: "Sync Info › Platform Sync Status: status when this wallet has no Platform account to sync. Platform = Dash Platform.")
        }
        return coordinator.isRunning
            ? String(localized: "Not synced yet",
                comment: "Sync Info › a sync status screen: status shown when no sync has finished yet since the screen started tracking.")
            : String(localized: "Idle", comment: "Menu › Sync Info › Platform Sync Status: state label, an adjective: the Platform sync is not running.")
    }

    private var balanceCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            row(
                title: String(localized: "Platform Balance", comment: "Sync Info › Platform Sync Status: row title, the balance held on Dash Platform addresses. A noun."),
                value: coordinator.platformBalanceState.credits.map(PlatformCreditsFormatter.dashString) ?? "—")
            row(
                title: String(localized: "Active Addresses",
                    comment: "Sync Info › Platform Sync Status: row title, the number of Platform addresses that hold funds or have been used."),
                value: "\(coordinator.activeAddressCount)")
            if coordinator.postQuantumPlatformBalance > 0 {
                row(
                    title: String(localized: "On Post-Quantum Addresses", comment: "Sync diagnostics - part of the Platform balance on the wallet's own post-quantum addresses"),
                    value: PlatformCreditsFormatter.dashString(coordinator.postQuantumPlatformBalance))
            }
        }
        .padding(16)
        .background(Color.dash.secondaryBackground)
        .cornerRadius(12)
    }

    private func addressesCard(title: String, addresses: [DerivedPlatformAddress]) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(title)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(.dash.primaryText)
                Spacer()
            }
            if addresses.isEmpty {
                Text(String(localized: "No addresses derived yet", comment: "Sync Info › Platform Sync Status: shown under the Platform Addresses header when the wallet has not generated any Platform address yet."))
                    .font(.system(size: 12))
                    .foregroundColor(Color.dash.secondaryText)
            } else {
                ForEach(addresses) { addr in
                    addressRow(addr)
                    if addr.id != addresses.last?.id {
                        Divider()
                    }
                }
            }
        }
        .padding(16)
        .background(Color.dash.secondaryBackground)
        .cornerRadius(12)
    }

    private func addressRow(_ addr: DerivedPlatformAddress) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(addr.address)
                    .font(.system(.caption, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundColor(.dash.primaryText)
                HStack(spacing: 6) {
                    Text(verbatim: "#\(addr.accountIndex.formatted())/\(addr.addressIndex.formatted())")
                    if addr.isUsed {
                        // Bullet stays outside the translatable unit, matching the
                        // sibling "• \(balance)" row — translators drop stray glyphs.
                        Text("• " + String(
                            localized: "used",
                            comment: "Sync diagnostics - marks a derived address that has already been used"))
                    }
                    if !addr.isBalanceProven {
                        Text(verbatim: "• —")
                    } else if addr.balance > 0 {
                        Text(verbatim: "• \(PlatformCreditsFormatter.dashString(addr.balance))")
                    }
                }
                .font(.caption2)
                .foregroundColor(Color.dash.secondaryText)
            }
            Spacer()
            Button(action: { UIPasteboard.general.string = addr.address }) {
                Image(systemName: "doc.on.doc")
                    .font(.caption)
                    .foregroundColor(Color.dash.secondaryText)
                    .padding(6)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(String(localized: "Copy address", comment: "Accessibility: copies the address shown next to the button"))
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }

    private var heightsCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            if coordinator.chainTipHeight > 0 {
                row(title: String(localized: "Chain Tip Height",
                    comment: "Sync Info › Platform Sync Status: row title, the height of the newest block the network has. Chain tip = the newest block."),
                    value: formattedHeight(coordinator.chainTipHeight))
            }
            if coordinator.checkpointHeight > 0 {
                row(title: String(localized: "Sync Checkpoint",
                    comment: "Sync Info › Platform Sync Status: row title, the block height up to which the sync is complete and saved. A noun."),
                    value: formattedHeight(coordinator.checkpointHeight))
            }
            if coordinator.lastKnownRecentBlock > 0 {
                row(title: String(localized: "Last Recent Block",
                    comment: "Sync Info › Platform Sync Status: row title, the height of the most recent block the sync has seen. Recent block is a technical term."),
                    value: formattedHeight(coordinator.lastKnownRecentBlock))
            } else {
                row(title: String(localized: "Last Recent Block",
                    comment: "Sync Info › Platform Sync Status: row title, the height of the most recent block the sync has seen. Recent block is a technical term."),
                    value: String(localized: "None found", comment: "Sync Info › Platform Sync Status: value of the Last Recent Block row when no such block has been found yet."))
            }
            if let blockTime = coordinator.lastSyncBlockTime {
                HStack {
                    Text(String(localized: "Block Time", comment: "Sync Info › Platform Sync Status: row title, the date and time of the block the last sync reached. A noun."))
                        .font(.system(size: 13))
                        .foregroundColor(.dash.primaryText)
                    Spacer()
                    Text(blockTime, style: .date)
                        .font(.system(size: 12))
                        .foregroundColor(Color.dash.secondaryText)
                    Text(blockTime, style: .time)
                        .font(.system(size: 12))
                        .foregroundColor(Color.dash.secondaryText)
                }
            }
        }
        .padding(16)
        .background(Color.dash.secondaryBackground)
        .cornerRadius(12)
    }

    private var queriesCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(String(localized: "Queries Since Launch",
                    comment: "Sync Info › a sync status screen: title of the card that counts the network queries since the app started."))
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(.dash.primaryText)
                Spacer()
                Text(String(localized: "\(coordinator.syncCountSinceLaunch) syncs",
                    comment: "Sync Info › a sync status screen › Queries Since Launch: the number of syncs since the app started. %lld = the number of syncs."))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(Color.dash.secondaryText)
            }
            HStack(spacing: 8) {
                queryBadge(label: String(localized: "Trunk",
                    comment: "Sync Info › Platform Sync Status › Queries Since Launch: counter of trunk queries, a technical kind of sync query. Usually kept as a term."),
                           count: coordinator.totalTrunkQueries, detail: nil, color: .blue)
                queryBadge(label: String(localized: "Branch",
                    comment: "Sync Info › Platform Sync Status › Queries Since Launch: counter of branch queries, a technical kind of sync query. A noun, not a bank branch."),
                           count: coordinator.totalBranchQueries, detail: nil, color: .indigo)
                queryBadge(label: String(localized: "Compacted",
                    comment: "Sync Info › Platform Sync Status › Queries Since Launch: counter of compacted queries, a technical kind of sync query. An adjective."),
                           count: coordinator.totalCompactedQueries,
                           detail: coordinator.totalCompactedEntries, color: .orange)
                queryBadge(label: String(localized: "Recent",
                    comment: "Sync Info › Platform Sync Status › Queries Since Launch: counter of recent queries, a technical kind of sync query. An adjective."),
                           count: coordinator.totalRecentQueries,
                           detail: coordinator.totalRecentEntries, color: .green)
            }
        }
        .padding(16)
        .background(Color.dash.secondaryBackground)
        .cornerRadius(12)
    }

    private func errorCard(message: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(String(localized: "Last Error", comment: "Sync Info › a sync status screen: title of the card with the last error message of the sync. A noun phrase."))
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(.red)
            Text(message)
                .font(.system(size: 13))
                .foregroundColor(.red)
                .multilineTextAlignment(.leading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(Color.red.opacity(0.1))
        .cornerRadius(12)
    }

    /// The three buttons share one row while each title fits whole; a longer
    /// translation moves Sync Now onto its own row, then all three into a
    /// column, so no title breaks inside a word.
    private var controlsCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            ViewThatFits(in: .horizontal) {
                EvenOptionRow(spacing: 12) {
                    syncNowButton
                    clearButton
                    stopButton
                }
                VStack(spacing: 12) {
                    syncNowButton
                    EvenOptionRow(spacing: 12) {
                        clearButton
                        stopButton
                    }
                }
                VStack(spacing: 12) {
                    syncNowButton
                    clearButton
                    stopButton
                }
            }
            if !coordinator.canClearLocalState && !coordinator.isSyncing && !coordinator.isClearing {
                Text(String(
                    localized: "Start Platform sync before clearing its local state",
                    comment: "Sync diagnostics - why the Clear button is disabled"))
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
    }

    private var syncNowButton: some View {
        Button(action: {
            Task { await coordinator.syncNow() }
        }) {
            HStack(spacing: 4) {
                Image(systemName: "arrow.clockwise")
                Text(String(localized: "Sync Now", comment: "Sync Info › a sync status screen: button that starts a sync at once. A verb phrase: sync now."))
            }
            .font(.system(size: 14, weight: .semibold))
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
            .background(coordinator.isSyncing || coordinator.isClearing ? Color.dash.gray300.opacity(0.3) : Color.dash.blue.opacity(0.15))
            .foregroundColor(coordinator.isSyncing || coordinator.isClearing ? .secondary : .blue)
            .cornerRadius(8)
        }
        .disabled(coordinator.isSyncing || coordinator.isClearing)
    }

    private var clearButton: some View {
        Button(action: {
            // Full local wipe (Rust watermark + persisted balances +
            // display), so the next Sync Now does the complete
            // trunk/branch rescan — not just a display reset.
            Task { await coordinator.clearLocalState() }
        }) {
            Text(String(
                localized: "Clear",
                comment: "Sync diagnostics - button that wipes the local Platform sync state"))
                .font(.system(size: 14, weight: .semibold))
                .padding(.horizontal, 8)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .background(Color.dash.gray300.opacity(0.3))
                .foregroundColor(coordinator.canClearLocalState ? .dash.primaryText : .secondary)
                .cornerRadius(8)
        }
        .disabled(!coordinator.canClearLocalState)
    }

    private var stopButton: some View {
        Button(action: {
            PlatformAddressSyncCoordinator.stop()
        }) {
            Text(String(localized: "Stop", comment: "Sync Info › Platform Sync Status: button that stops the sync of Dash Platform addresses. A verb."))
                .font(.system(size: 14, weight: .semibold))
                .padding(.horizontal, 8)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .background(coordinator.isRunning ? Color.red.opacity(0.15) : Color.dash.gray300.opacity(0.3))
                .foregroundColor(coordinator.isRunning ? .red : .secondary)
                .cornerRadius(8)
        }
        .disabled(!coordinator.isRunning)
    }

    // MARK: - Row builders

    private func row(title: String, value: String) -> some View {
        HStack {
            Text(title)
                .font(.system(size: 13))
                .foregroundColor(.dash.primaryText)
            Spacer()
            Text(value)
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(.dash.primaryText)
                .monospacedDigit()
        }
    }

    private func queryBadge(label: String, count: UInt32, detail: UInt32?, color: Color) -> some View {
        VStack(spacing: 2) {
            Text(verbatim: "\(count.formatted())")
                .font(.system(size: 16, weight: .bold))
                .foregroundColor(color)
                .monospacedDigit()
            Text(label)
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(Color.dash.secondaryText)
            if let detail {
                Text(verbatim: "\(detail.formatted())")
                    .font(.system(size: 10))
                    .foregroundColor(.secondary.opacity(0.7))
                    .monospacedDigit()
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
        .background(color.opacity(0.1))
        .cornerRadius(8)
    }

    // MARK: - Formatting

    private func formattedHeight(_ h: UInt64) -> String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        return formatter.string(from: NSNumber(value: h)) ?? "\(h)"
    }

}
