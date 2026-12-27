//
//  ShieldedSyncInfoScreen.swift
//  DashWallet
//
//  Sync Info screen for the SDK's shielded (Orchard) sync loop. Mirrors the
//  SwiftExampleApp "Shielded Sync Status" section (`CoreContentView.swift`):
//  sync state (incl. "Not bound"), total shielded balance, notes-synced
//  watermark, live elapsed + dual Downloaded/Checked progress while a pass
//  runs, last/longest pass durations, since-launch Scanned/New/Spent
//  counters, and a manual Sync Now trigger. Counter state lives in the
//  app-lifetime `ShieldedSyncMonitor`; the balance mirror comes from
//  `PlatformAddressSyncCoordinator.shieldedBalance` (credits, 1e11/DASH).
//
//  Unlike the example app, "Clear" resets only the displayed counters —
//  it never wipes persisted notes or the sync watermark (that destructive
//  variant stays example-app-only).
//

import SwiftUI
import DashUIKit
import UIKit

struct ShieldedSyncInfoScreen: View {
    @State private var syncRequestError: String?
    /// Weak: this page sits in `vc`'s own stack.
    private weak var vc: UINavigationController?

    @ObservedObject private var monitor = ShieldedSyncMonitor.shared
    @ObservedObject private var coordinator = PlatformAddressSyncCoordinator.shared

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
                Text(String(localized: "Shielded Sync Info",
                    comment: "Sync Info › Shielded Sync Info: screen title; the screen shows how the sync of the private shielded balance is going."))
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
                    if monitor.isSyncing {
                        liveProgressCard
                    } else if monitor.lastSyncDuration != nil {
                        durationsCard
                    }
                    if monitor.syncCountSinceLaunch > 0 {
                        countersCard
                    }
                    if let lastError = coordinator.shieldedRecoveryError ?? coordinator.shieldedInitializationError ?? monitor.lastError {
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
        .alert(Text(String(localized: "Sync Now",
            comment: "Sync Info › Shielded Sync Info: title of the error alert when a sync started with Sync Now could not start. A verb phrase.")), isPresented: Binding(
            get: { syncRequestError != nil },
            set: { if !$0 { syncRequestError = nil } }
        )) {
            Button(String(localized: "OK", comment: "Button that closes an alert or message after the user has read it."), role: .cancel) { syncRequestError = nil }
        } message: {
            Text(syncRequestError ?? "")
        }
    }

    // MARK: - Cards

    private var stateCard: some View {
        HStack(spacing: 8) {
            if !coordinator.isShieldedRunning {
                Image(systemName: "exclamationmark.circle")
                    .foregroundColor(.orange)
                Text(String(localized: "Shielded sync is not running", comment: "Sync Info › Shielded Sync Info: status shown when the shielded sync service has not started."))
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(Color.dash.secondaryText)
            } else if monitor.isSyncing {
                SwiftUI.ProgressView().scaleEffect(0.7)
                Text(String(localized: "Syncing…", comment: "Sync Info › a sync status screen: status label next to a spinner while a sync is running."))
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(.dash.primaryText)
            } else if monitor.isBound == false {
                Image(systemName: "shield.slash")
                    .foregroundColor(.orange)
                Text(String(localized: "Not bound", comment: "Sync Info › Shielded Sync Info: status when the shielded sync is not linked to a wallet yet. Bound = linked."))
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(Color.dash.secondaryText)
            } else if let lastSync = monitor.lastSyncTime {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundColor(.green)
                LastSyncLabel(date: lastSync)
            } else {
                Image(systemName: "circle.dashed")
                    .foregroundColor(Color.dash.secondaryText)
                Text(String(localized: "Not synced yet",
                    comment: "Sync Info › a sync status screen: status shown when no sync has finished yet since the screen started tracking."))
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

    /// The Shielded balance row's value from `holds`, the one hold read.
    static func balanceText(credits: UInt64?, holds: ShieldedHoldState) -> String {
        balanceText(
            credits: credits, isHeld: holds.isHeld(0), expected: holds.expectedCredits(of: 0, read: credits))
    }

    /// The Shielded balance row's value. While a transfer holds it: the expected balance marked «Syncing», as Home
    /// shows it, or «Syncing» alone when that is not known (AC-17).
    static func balanceText(credits: UInt64?, isHeld: Bool, expected: UInt64? = nil) -> String {
        if isHeld {
            guard let expected else {
                return String(localized: "Syncing", comment: "A shielded balance held after a transfer")
            }
            let amount = PlatformCreditsFormatter.dashString(expected)
            return String(localized: "\(amount) · Syncing",
                          comment: "Menu › Sync Info › Shielded Sync Info: value of the Shielded balance row while a transfer holds it. %@ = the expected balance, a Dash amount followed by DASH. Syncing = not read again yet.")
        }
        return credits.map(PlatformCreditsFormatter.dashString) ?? "—"
    }

    private var balanceCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            row(
                title: String(localized: "Total Shielded Balance", comment: "Sync Info › Shielded Sync Info: row title, the whole private shielded balance. A noun."),
                value: Self.balanceText(
                    credits: coordinator.shieldedBalanceState.credits, holds: coordinator.shieldedHolds))
            row(
                title: String(localized: "Notes Synced",
                    comment: "Sync Info › Shielded Sync Info: row title, the number of notes synced. Note = a piece of the shielded balance, not a written note."),
                value: formattedCount(monitor.notesSynced))
        }
        .padding(16)
        .background(Color.dash.secondaryBackground)
        .cornerRadius(12)
    }

    private var liveProgressCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(String(localized: "Current Pass",
                    comment: "Sync Info › Shielded Sync Info: title of the card with the progress of the sync that is running now. Pass = one sync run."))
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(.dash.primaryText)
                Spacer()
                if let elapsed = monitor.currentSyncElapsed {
                    Text(String.localizedStringWithFormat(String(localized: "%.1f s",
                        comment: "Sync Info › Shielded Sync Info › Current Pass: time the running sync has taken. %.1f = seconds with one decimal. s = seconds."), elapsed))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(Color.dash.secondaryText)
                        .monospacedDigit()
                }
            }
            if monitor.currentSyncScanned != nil || monitor.currentTreeCommitted != nil {
                dualProgressRow(
                    label: String(localized: "Downloaded",
                        comment: "Sync Info › Shielded Sync Info › Current Pass: label of the progress bar of downloaded shielded notes. A past participle."),
                    value: monitor.currentSyncScanned,
                    total: monitor.currentTreeTotal)
                dualProgressRow(
                    label: String(localized: "Checked",
                        comment: "Sync Info › Shielded Sync Info › Current Pass: label of the progress bar of notes checked for this wallet. A past participle."),
                    value: monitor.currentTreeCommitted,
                    total: monitor.currentTreeTotal)
            }
            if let height = monitor.currentSyncBlockHeight, height > 0 {
                row(title: String(localized: "Block Height",
                    comment: "Menu › Sync Info › Shielded Sync Info: row title; the value is the block number the shielded (private) balance sync has reached."),
                    value: formattedCount(height))
            }
        }
        .padding(16)
        .background(Color.dash.secondaryBackground)
        .cornerRadius(12)
    }

    private var durationsCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let last = monitor.lastSyncDuration {
                row(title: String(localized: "Last Sync Duration", comment: "Sync Info › Shielded Sync Info: row title, how long the last finished sync took."),
                    value: String.localizedStringWithFormat(String(localized: "%.2f s",
                        comment: "Sync Info › Shielded Sync Info: a duration. %.2f = a number of seconds with two decimals. s = seconds, abbreviated."), last))
                // Only worth a row when it meaningfully exceeds the last pass.
                if let longest = monitor.longestSyncDuration, longest > last + 0.05 {
                    row(title: String(localized: "Longest Pass", comment: "Sync Info › Shielded Sync Info: row title, how long the slowest sync run took. Pass = one sync run."),
                        value: String.localizedStringWithFormat(String(localized: "%.2f s",
                            comment: "Sync Info › Shielded Sync Info: a duration. %.2f = a number of seconds with two decimals. s = seconds, abbreviated."), longest))
                }
            }
        }
        .padding(16)
        .background(Color.dash.secondaryBackground)
        .cornerRadius(12)
    }

    private var countersCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(String(localized: "Queries Since Launch",
                    comment: "Sync Info › a sync status screen: title of the card that counts the network queries since the app started."))
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(.dash.primaryText)
                Spacer()
                Text(String(localized: "\(monitor.syncCountSinceLaunch) syncs",
                    comment: "Sync Info › a sync status screen › Queries Since Launch: the number of syncs since the app started. %lld = the number of syncs."))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(Color.dash.secondaryText)
            }
            HStack(spacing: 8) {
                counterBadge(label: String(localized: "Scanned",
                    comment: "Sync Info › Shielded Sync Info › Queries Since Launch: counter of notes scanned. Note = a piece of the shielded balance. A participle."),
                             count: monitor.totalScanned, color: .blue)
                counterBadge(label: String(localized: "New",
                    comment: "More › Sync info › Shielded sync: label of a counter, the number of new private notes found. Adjective. Keep it short: a small badge."),
                             count: monitor.totalNewNotes, color: .purple)
                counterBadge(label: String(localized: "Spent",
                    comment: "Menu › Sync Info › Shielded Sync Info: label of a counter, an adjective: how many of the wallet's shielded notes were found spent. Keep it short."),
                             count: monitor.totalNewlySpent, color: .orange)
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

    /// The two buttons share one row while each title fits whole; a longer
    /// translation or a larger text size stacks them, so no title breaks
    /// inside a word.
    private var controlsCard: some View {
        ViewThatFits(in: .horizontal) {
            EvenOptionRow(spacing: 12) {
                syncNowButton
                clearButton
            }
            VStack(spacing: 12) {
                syncNowButton
                clearButton
            }
        }
    }

    private var syncNowButton: some View {
        Button(action: {
            syncRequestError = monitor.syncNow()
        }) {
            HStack(spacing: 4) {
                Image(systemName: "arrow.clockwise")
                Text(String(localized: "Sync Now", comment: "Sync Info › a sync status screen: button that starts a sync at once. A verb phrase: sync now."))
            }
            .font(.system(size: 14, weight: .semibold))
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
            .background(syncNowDisabled ? Color.dash.gray300.opacity(0.3) : Color.purple.opacity(0.15))
            .foregroundColor(syncNowDisabled ? .secondary : .purple)
            .cornerRadius(8)
        }
        .disabled(syncNowDisabled)
    }

    private var clearButton: some View {
        Button(action: {
            monitor.clearDisplayCounters()
        }) {
            Text(String(
                localized: "Clear",
                comment: "Sync diagnostics - button that resets the displayed counters only"))
                .font(.system(size: 14, weight: .semibold))
                .padding(.horizontal, 8)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .background(Color.dash.gray300.opacity(0.3))
                .foregroundColor(.dash.primaryText)
                .cornerRadius(8)
        }
    }

    private var syncNowDisabled: Bool {
        monitor.isSyncing || !coordinator.canRecoverShielded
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

    /// One bar of the Downloaded/Checked pair. Determinate only when the
    /// on-chain total is known (`total > 0`); otherwise a spinner with the
    /// running count — mirrors `ShieldedDualProgressRows` in the example app.
    private func dualProgressRow(label: String, value: UInt64?, total: UInt64?) -> some View {
        HStack(spacing: 8) {
            Text(label)
                .font(.system(size: 13))
                .foregroundColor(.dash.primaryText)
                .frame(width: 90, alignment: .leading)
            if let value, let total, total > 0 {
                SwiftUI.ProgressView(value: Double(min(value, total)), total: Double(total))
                    .tint(.purple)
                Text(verbatim: "\(formattedCount(min(value, total))) / \(formattedCount(total))")
                    .font(.system(size: 11))
                    .foregroundColor(Color.dash.secondaryText)
                    .monospacedDigit()
            } else if let value {
                SwiftUI.ProgressView().scaleEffect(0.6)
                Text(String.localizedStringWithFormat(String(localized: "%@ notes",
                    comment: "Sync Info › Shielded Sync Info › Current Pass: count of notes processed so far. %@ = the number. Note = a piece of the shielded balance."),
                            formattedCount(value), value))
                    .font(.system(size: 11))
                    .foregroundColor(Color.dash.secondaryText)
                    .monospacedDigit()
                Spacer()
            } else {
                SwiftUI.ProgressView().scaleEffect(0.6)
                Spacer()
            }
        }
    }

    private func counterBadge(label: String, count: UInt64, color: Color) -> some View {
        VStack(spacing: 2) {
            Text(formattedCount(count))
                .font(.system(size: 16, weight: .bold))
                .foregroundColor(color)
                .monospacedDigit()
            Text(label)
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(Color.dash.secondaryText)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
        .background(color.opacity(0.1))
        .cornerRadius(8)
    }

    // MARK: - Formatting

    private func formattedCount(_ value: UInt64) -> String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        return formatter.string(from: NSNumber(value: value)) ?? "\(value)"
    }
}
