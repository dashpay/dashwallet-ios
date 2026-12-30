//
//  SwiftDashSDKSPVStatusScreen.swift
//  DashWallet
//
//  Tools-menu screen that observes SwiftDashSDKSPVCoordinator and displays
//  the parallel-observe SPV stack's live state. Lets us watch the new SPV
//  pipeline catch up to mainnet on a real device alongside DashSync's
//  still-authoritative SPV stack.
//
//  Reachable in every build configuration so it can be tested across
//  Debug / Testnet / TestFlight schemes. The intent is "developer
//  diagnostic during the migration window"; if Phase B keeps it as a
//  permanent diagnostic, no further changes needed. If we want to hide
//  it from production users post-migration, wrap it in a feature flag.
//
//  See SwiftDashSDKSPVCoordinator.swift for the underlying lifecycle and
//  the migration plan for why parallel-observe mode exists.
//

import Combine
import SwiftData
import SwiftUI
import DashUIKit
import UIKit
import SwiftDashSDK

struct SwiftDashSDKSPVStatusScreen: View {
    /// Weak: this page sits in `vc`'s own stack.
    private weak var vc: UINavigationController?

    @ObservedObject private var coordinator = SwiftDashSDKSPVCoordinator.shared

    // MARK: - Rescan Filters UI state
    //
    // This screen predates the SwiftUI-first ViewModel rule and is a
    // developer diagnostic (see the file header), so the rescan flow's
    // small amount of state lives here rather than in a new ViewModel.
    // The FFI call itself is isolated in the `@MainActor` extension at
    // the bottom of the file, keeping the view struct free of direct
    // SDK calls.

    /// Presents the height-choice confirmation dialog.
    @State private var showRescanChoices = false
    /// Presents the "From height…" numeric-entry alert.
    @State private var showHeightEntry = false
    /// Bound to the "From height…" text field. Validated to a `UInt32`
    /// before use; a non-numeric / empty value is rejected rather than
    /// defaulted to a height.
    @State private var heightEntryText = ""
    /// Result banner text after a rescan attempt. Success and failure
    /// are distinguished by `rescanResultIsError` for colouring.
    @State private var rescanResultMessage: String?
    @State private var rescanResultIsError = false

    /// Presents the birth-height edit alert (numeric entry, mirrors the
    /// "From height…" rescan alert).
    @State private var showBirthHeightEntry = false
    /// Bound to the birth-height text field; validated to a `UInt32`
    /// before use, never defaulted.
    @State private var birthHeightEntryText = ""
    /// Non-nil presents the clear-and-resync confirmation carrying the
    /// entered height. Nothing is written until the user confirms; on
    /// confirm the row is updated and the next-launch chain resync armed.
    /// Entered heights at or below the current one land here — "equal"
    /// included, because a store anchored above the (already-correct)
    /// birth height can only be repaired by the resync, and re-saving
    /// the current height is the only way to express that in this UI.
    @State private var pendingResyncConfirmHeight: UInt32?

    /// Presents the drop-unconfirmed confirmation dialog.
    @State private var showDropUnconfirmedConfirm = false
    /// True while the bulk drop + runtime reload + rescan runs; disables
    /// the button and shows its progress spinner.
    @State private var isDroppingUnconfirmed = false
    /// Result banner under the drop button; coloured via `dropResultIsError`.
    @State private var dropResultMessage: String?
    @State private var dropResultIsError = false

    // MARK: - Pending transfers UI state

    /// Locks awaiting a recovery resume, re-read when the card appears, after
    /// a pass so the count reflects what actually remains, and whenever a
    /// running transfer's claim, the lock lookup or the probe store changes.
    @State private var pendingRecoveries: [AssetLockRecoveryService.PendingRecovery] = []
    /// One publisher for every instance, so a body update keeps the
    /// screen's subscription.
    private static let pendingRecoveriesChanges = AssetLockRecoveryService.pendingRecoveriesChanges()
    @State private var isRecoveringPending = false
    /// "3 of 23" progress while the pass runs.
    @State private var recoveryProgress: (done: Int, total: Int)?
    @State private var recoveryResultMessage: String?
    @State private var recoveryResultIsError = false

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
                Text(String(localized: "Core Sync Status",
                    comment: "Sync Info › Core Sync Status: screen title; the screen shows the sync of the Dash blockchain (Core). Core is the name of the main Dash chain."))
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
                    stateBadgeCard
                    progressCard
                    heightsCard
                    perPhaseCard
                    rescanFiltersCard
                    dropUnconfirmedCard
                    pendingTransfersCard
                        .onAppear { refreshPendingRecoveriesUnlessBusy() }
                        .onReceive(Self.pendingRecoveriesChanges) { _ in refreshPendingRecoveriesUnlessBusy() }
                    connectedPeersCard
                    if let lastError = coordinator.lastError {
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
        .confirmationDialog(
            String(localized: "Rescan Filters",
                comment: "Sync Info › Core Sync Status: title of the menu that chooses where the rescan of the block filters starts. A verb phrase."),
            isPresented: $showRescanChoices,
            titleVisibility: .visible
        ) {
            if let birthHeight = walletBirthHeight {
                Button(String(localized: "From wallet creation",
                    comment: "Sync Info › Core Sync Status › Rescan Filters menu: option that rescans from the block when the wallet was created.")) {
                    performRescan(fromHeight: birthHeight)
                }
            }
            Button(String(localized: "From height…",
                comment: "Sync Info › Core Sync Status › Rescan Filters menu: option that asks for a block height to rescan from. Height = a block number.")) {
                heightEntryText = ""
                showHeightEntry = true
            }
            Button(
                String(localized: "Full rescan (from 0) — slow",
                    comment: "Sync Info › Core Sync Status › Rescan Filters menu: option that rescans the whole blockchain from its first block, which takes long."),
                role: .destructive
            ) {
                performRescan(fromHeight: 0)
            }
            Button(String(localized: "Cancel", comment: "Button, a verb: cancel the action and close the alert, sheet or screen."), role: .cancel) {}
        } message: {
            Text(String(
                localized: "Re-checks the compact block filters from the chosen height for this wallet's transactions, re-downloading and re-matching them. Rescans are floored at the wallet's creation height and at the locally stored chain data — to recover history below that, lower the wallet birth height instead.",
                comment: "Sync Info › Core Sync Status › Rescan Filters menu: explanation. Floored = never starts below. Birth height = the block when the wallet was created."))
        }
        .alert(
            String(localized: "Rescan from height", comment: "Sync Info › Core Sync Status: title of the dialog where the user enters the block height to rescan from."),
            isPresented: $showHeightEntry
        ) {
            TextField(
                String(localized: "Block height",
                    comment: "Sync status › Rescan from height alert: placeholder of the field for a block number (the blockchain height to rescan from)."),
                text: $heightEntryText)
                .keyboardType(.numberPad)
            Button(String(localized: "Rescan", comment: "Sync Info › Core Sync Status › Rescan from height dialog: button that starts the rescan. A verb.")) {
                startRescanFromEnteredHeight()
            }
            Button(String(localized: "Cancel", comment: "Button, a verb: cancel the action and close the alert, sheet or screen."), role: .cancel) {}
        } message: {
            Text(String(
                localized: "Enter the core block height to re-check filters from.",
                comment: "Sync Info › Core Sync Status › Rescan from height dialog: message above the block height field. Core = the main Dash chain."))
        }
        .alert(
            String(localized: "Edit birth height",
                comment: "Sync Info › Core Sync Status: title of the dialog that changes the wallet birth height, the block when the wallet was created."),
            isPresented: $showBirthHeightEntry
        ) {
            TextField(
                String(localized: "Block height",
                    comment: "Sync status › Edit birth height alert: placeholder of the field for a block number (the height the wallet was created at)."),
                text: $birthHeightEntryText)
                .keyboardType(.numberPad)
            Button(String(localized: "Save", comment: "Sync Info › Core Sync Status › Edit birth height dialog: button, a verb: save the entered block height.")) {
                saveEnteredBirthHeight()
            }
            Button(String(localized: "Cancel", comment: "Button, a verb: cancel the action and close the alert, sheet or screen."), role: .cancel) {}
        } message: {
            Text(String(
                localized: "The wallet's creation height — the floor for filter scans and \"From wallet creation\" rescans. Set it at or below the wallet's first funding; imports default to 200000 on mainnet and 0 on testnet. Saving a height at or below the current one clears this network's chain data at the next launch and rescans from it.",
                comment: "Sync Info › Core Sync Status › Edit birth height dialog: explanation. Keep From wallet creation as the name of the menu option. Floor = lower limit."))
        }
        .confirmationDialog(
            String(localized: "Drop unconfirmed transactions?",
                comment: "Sync Info › Core Sync Status: title of the dialog that asks to confirm removing this wallet's unconfirmed transactions from the device."),
            isPresented: $showDropUnconfirmedConfirm,
            titleVisibility: .visible
        ) {
            Button(
                String(localized: "Drop & rescan",
                    comment: "Sync Info › Core Sync Status › Drop unconfirmed transactions dialog: button that removes them and rescans the block filters. Drop = remove."),
                role: .destructive
            ) {
                dropUnconfirmedAndRescan()
            }
            Button(String(localized: "Cancel", comment: "Button, a verb: cancel the action and close the alert, sheet or screen."), role: .cancel) {}
        } message: {
            Text(String(
                localized: "Deletes this wallet's unconfirmed transactions from this device only and frees the coins they tried to spend. The filter rescan restores any of them that is actually on the blockchain. Nothing is sent to the network.",
                comment: "Sync Info › Core Sync Status › Drop unconfirmed transactions dialog: message explaining what the action does."))
        }
        .alert(
            String(localized: "Clear chain data and resync?",
                comment: "Sync Info › Core Sync Status: title of the alert that asks to confirm deleting the downloaded blockchain data and syncing it again."),
            isPresented: Binding(
                get: { pendingResyncConfirmHeight != nil },
                set: { if !$0 { pendingResyncConfirmHeight = nil } }
            ),
            presenting: pendingResyncConfirmHeight
        ) { height in
            Button(
                String(localized: "Clear & resync",
                    comment: "Sync Info › Core Sync Status › Clear chain data alert: button that deletes the downloaded blockchain data and syncs it again."),
                role: .destructive
            ) {
                pendingResyncConfirmHeight = nil
                armBirthHeightResync(height: height)
            }
            Button(String(localized: "Cancel", comment: "Button, a verb: cancel the action and close the alert, sheet or screen."), role: .cancel) {
                pendingResyncConfirmHeight = nil
            }
        } message: { height in
            Text(String(
                format: String(
                    localized: "Confirming saves birth height %u and clears this network's chain data at the next app launch, re-downloading it and rescanning filters from that height. Fully close and relaunch the app to start; the in-app Restart button does not apply this reset.",
                    comment: "Sync Info › Core Sync Status › Clear chain data alert: message. %u = the new wallet birth height, a block number. Restart = a button name."),
                height))
        }
    }

    // MARK: - Cards

    private var stateBadgeCard: some View {
        HStack {
            Circle()
                .fill(badgeColor)
                .frame(width: 12, height: 12)
            Text(stateLabel)
                .font(.system(size: 16, weight: .semibold))
                .foregroundColor(.dash.primaryText)
            Spacer()
        }
        .padding(16)
        .background(Color.dash.secondaryBackground)
        .cornerRadius(12)
    }

    private var progressCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(String(localized: "Aggregate Progress", comment: "Sync Info › Core Sync Status: title of the card with the overall sync progress of all steps together."))
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(.dash.primaryText)
                Spacer()
                Text(percentageText)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(.dash.primaryText)
            }
            // Custom bar — local UIKit `ProgressView` shadows SwiftUI's,
            // so we draw our own to avoid the name collision.
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 4)
                        .fill(Color.dash.gray300.opacity(0.3))
                    RoundedRectangle(cornerRadius: 4)
                        .fill(Color.dash.blue)
                        .frame(width: max(0, geo.size.width * clampedProgress))
                }
            }
            .frame(height: 8)
        }
        .padding(16)
        .background(Color.dash.secondaryBackground)
        .cornerRadius(12)
    }

    private var heightsCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            row(title: String(localized: "Tip height",
                comment: "Sync Info › Core Sync Status: row title, the height of the newest synced block. Tip = the newest block."), value: "\(coordinator.tipHeight)")
            row(title: String(localized: "Best peer height",
                comment: "Sync Info › Core Sync Status: row title, the highest block height reported by peers. Peer = a network node."), value: "\(coordinator.bestPeerHeight)")
            // Birth height (the wallet's filter-scan floor) with an
            // edit affordance — the escape hatch for wallets stamped
            // with a wrong creation height (e.g. imports made before
            // the import-birth-height fix): set 0 and rescan to
            // recover pre-import history.
            HStack {
                Text(String(localized: "Wallet birth height",
                    comment: "Sync Info › Core Sync Status: row title, the block when the wallet was created, where scans start. Birth height is a technical term."))
                    .font(.system(size: 13))
                    .foregroundColor(.dash.primaryText)
                Spacer()
                Text(verbatim: walletBirthHeight.map { $0.formatted() } ?? "—")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(.dash.primaryText)
                    .monospacedDigit()
                Button(action: {
                    birthHeightEntryText = walletBirthHeight.map { "\($0)" } ?? ""
                    showBirthHeightEntry = true
                }) {
                    Image(systemName: "pencil")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(.dash.blue)
                }
                .disabled(walletBirthHeight == nil)
            }
        }
        .padding(16)
        .background(Color.dash.secondaryBackground)
        .cornerRadius(12)
    }

    private var connectedPeersCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(String(localized: "Connected Peers",
                    comment: "Sync Info › Core Sync Status: title of the card that lists the network nodes the wallet is connected to. Peers = other nodes."))
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(.dash.primaryText)
                Spacer()
                Text(verbatim: "\(coordinator.connectedPeers.count.formatted())")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(.dash.primaryText)
                    .monospacedDigit()
            }
            .padding(.bottom, 4)

            if coordinator.connectedPeers.isEmpty {
                Text(String(localized: "No peers connected",
                    comment: "Sync Info › Core Sync Status › Connected Peers: shown when the wallet is not connected to any network node."))
                    .font(.system(size: 13))
                    .foregroundColor(Color.dash.secondaryText)
            } else {
                ForEach(coordinator.connectedPeers) { peer in
                    HStack {
                        Text(peer.address)
                            .font(.system(size: 13))
                            .foregroundColor(.dash.primaryText)
                            .monospacedDigit()
                            .lineLimit(1)
                        Spacer()
                        peerBadge(peer.nodeType)
                    }
                }
            }
        }
        .padding(16)
        .background(Color.dash.secondaryBackground)
        .cornerRadius(12)
    }

    private func peerBadge(_ nodeType: PlatformSpvPeerNodeType) -> some View {
        Text(peerBadgeLabel(nodeType))
            .font(.system(size: 11, weight: .semibold))
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(peerBadgeColor(nodeType).opacity(0.15))
            .foregroundColor(peerBadgeColor(nodeType))
            .cornerRadius(6)
    }

    private func peerBadgeLabel(_ nodeType: PlatformSpvPeerNodeType) -> String {
        switch nodeType {
        case .evonode:    return String(localized: "Evonode",
            comment: "Name of a node type, on a label or badge: an evonode is a masternode that also runs Dash Platform. A noun, usually kept as Evonode.")
        case .masternode: return String(localized: "Masternode",
            comment: "Name of a node type, shown as a label or badge: a masternode is a server that holds collateral and serves the Dash network. A noun.")
        case .normal:     return String(localized: "Node",
            comment: "Home sync details and Sync Info › Core Sync Status: type of a network peer the wallet syncs from, an ordinary full node that is not a masternode. A noun.")
        case .unknown:    return String(localized: "Unclassified", comment: "Sync Info › Core Sync Status › Connected Peers: type of a peer whose kind is not known. An adjective.")
        }
    }

    private func peerBadgeColor(_ nodeType: PlatformSpvPeerNodeType) -> Color {
        switch nodeType {
        case .evonode:    return .purple
        case .masternode: return .blue
        case .normal:     return .gray
        case .unknown:    return .orange
        }
    }

    private var perPhaseCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(String(localized: "Per-Phase Progress", comment: "Sync Info › Core Sync Status: title of the card with the progress of each sync step separately."))
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(.dash.primaryText)
                .padding(.bottom, 4)

            phaseRow(
                title: String(localized: "Headers",
                    comment: "Sync status (Home sheet and Settings › Sync info): name of the first blockchain sync phase, downloading block headers. Noun, a technical term."),
                state: coordinator.syncProgress.headers?.state,
                percentage: coordinator.syncProgress.headers?.percentage,
                current: coordinator.syncProgress.headers?.currentHeight,
                target: coordinator.syncProgress.headers?.targetHeight
            )
            phaseRow(
                title: String(localized: "Filter Headers",
                    comment: "Sync Info › Core Sync Status › Per-Phase Progress: name of the sync step that downloads the headers of the compact block filters. A noun, plural."),
                state: coordinator.syncProgress.filterHeaders?.state,
                percentage: coordinator.syncProgress.filterHeaders?.percentage,
                current: coordinator.syncProgress.filterHeaders?.currentHeight,
                target: coordinator.syncProgress.filterHeaders?.targetHeight
            )
            phaseRow(
                title: String(localized: "Filters",
                    comment: "Home sync details and Sync Info › Core Sync Status: name of the sync step that downloads compact block filters. A noun, plural."),
                state: coordinator.syncProgress.filters?.state,
                percentage: coordinator.syncProgress.filters?.percentage,
                current: coordinator.syncProgress.filters?.currentHeight,
                target: coordinator.syncProgress.filters?.targetHeight
            )
            phaseRow(
                title: String(localized: "Masternodes",
                    comment: "Menu › Sync Info › Core Sync Status: row title for the sync phase that downloads the list of masternodes (Dash network servers)."),
                state: coordinator.syncProgress.masternodes?.state,
                percentage: nil,
                current: coordinator.syncProgress.masternodes?.currentHeight,
                target: coordinator.syncProgress.masternodes?.targetHeight
            )
        }
        .padding(16)
        .background(Color.dash.secondaryBackground)
        .cornerRadius(12)
    }

    private var rescanFiltersCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(String(localized: "Filters",
                comment: "Sync Info › Core Sync Status: title of the card that rescans the compact block filters. A noun, plural, not search filters."))
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(.dash.primaryText)

            Text(String(
                localized: "Rewind this wallet's filter scan to re-download and re-match compact block filters, rediscovering any missed transactions.",
                comment: "Sync Info › Core Sync Status › Filters card: description of the Rescan Filters button. Compact block filters is a technical term."))
                .font(.system(size: 12))
                .foregroundColor(Color.dash.secondaryText)
                .fixedSize(horizontal: false, vertical: true)

            Button(action: {
                rescanResultMessage = nil
                showRescanChoices = true
            }) {
                Text(String(localized: "Rescan Filters",
                    comment: "Sync Info › Core Sync Status: button that opens the choice of where to rescan the block filters from. A verb phrase."))
                    .font(.system(size: 14, weight: .semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .background(Color.dash.gray300.opacity(0.3))
                    .foregroundColor(rescanEnabled ? .dash.primaryText : .secondary)
                    .cornerRadius(8)
            }
            .disabled(!rescanEnabled)

            if !rescanEnabled {
                Text(String(
                    localized: "Available only while SPV is running with a wallet bound.",
                    comment: "Sync Info › Core Sync Status: note under a disabled button; it works only while the chain sync (SPV) is running for a wallet. Bound = linked."))
                    .font(.system(size: 12))
                    .foregroundColor(Color.dash.secondaryText)
            }

            if let message = rescanResultMessage {
                Text(message)
                    .font(.system(size: 12))
                    .foregroundColor(rescanResultIsError ? .red : .green)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(Color.dash.secondaryBackground)
        .cornerRadius(12)
    }

    /// Bulk "finish what the restore left open".
    ///
    /// A restore rebuilds every shielded funding lock from chain as
    /// `RecoveredFromChain` — completion unknown — so a wallet with a long
    /// shielded history comes back with dozens of transfers each offering its
    /// own retry. Tapping through them one at a time is not a flow, and it is
    /// the only way to learn which ones still hold recoverable value. This runs
    /// the same resume over all of them behind a single authentication.
    @ViewBuilder
    private var pendingTransfersCard: some View {
        if !pendingRecoveries.isEmpty || isRecoveringPending || recoveryResultMessage != nil {
            VStack(alignment: .leading, spacing: 8) {
                Text(String(localized: "Unfinished Transfers",
                    comment: "Sync Info › Core Sync Status › Unfinished Transfers: card title; transfers to Dash Platform whose result was lost by a wallet restore."))
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(.dash.primaryText)

                Text(String(
                    localized: "Restoring a wallet loses the local record of whether each balance transfer finished on Platform, so they come back marked unknown. This asks the network about every one of them at once, finishing the transfers that are still open and marking the rest as already spent. It never builds a new transaction, so it cannot spend anything twice.",
                    comment: "Sync Info › Core Sync Status › Unfinished Transfers: description of the card and of its Finish Transfers button. Platform = Dash Platform."))
                    .font(.system(size: 12))
                    .foregroundColor(Color.dash.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)

                row(
                    title: String(localized: "Awaiting completion",
                        comment: "Sync Info › Core Sync Status › Unfinished Transfers: row title, the number of transfers still waiting to be finished. Awaiting = waiting for."),
                    value: "\(pendingRecoveries.count)")

                Button(action: { runPendingRecovery() }) {
                    HStack(spacing: 8) {
                        if isRecoveringPending {
                            SwiftUI.ProgressView()
                                .controlSize(.small)
                        }
                        Text(recoveryButtonTitle)
                            .font(.system(size: 14, weight: .semibold))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .background(Color.dash.gray300.opacity(0.3))
                    .foregroundColor(pendingRecoveries.isEmpty || isRecoveringPending || isDroppingUnconfirmed ? .secondary : .dash.primaryText)
                    .cornerRadius(8)
                }
                // A recovery pass and a drop-all exclude each other (see
                // `ShieldedAssetLocksInFlight.beginRemoval`).
                .disabled(pendingRecoveries.isEmpty || isRecoveringPending || isDroppingUnconfirmed)

                if let recoveryResultMessage {
                    Text(recoveryResultMessage)
                        .font(.system(size: 12))
                        .foregroundColor(recoveryResultIsError ? .red : Color.dash.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(16)
            .background(Color.dash.secondaryBackground)
            .cornerRadius(12)
        } else {
            Color.clear.frame(height: 0)
        }
    }

    private var recoveryButtonTitle: String {
        if let recoveryProgress, isRecoveringPending {
            return String(format: String(localized: "Finishing %1$d of %2$d…",
                comment: "Sync Info › Core Sync Status › Unfinished Transfers: button label while finishing. %1$d = how many are done, %2$d = how many in all."),
                          recoveryProgress.done, recoveryProgress.total)
        }
        return isRecoveringPending
            ? String(localized: "Finishing…",
                comment: "Sync Info › Core Sync Status › Unfinished Transfers: button label while the transfers are being finished and their number is not known yet.")
            : String(localized: "Finish Transfers",
                comment: "Sync Info › Core Sync Status › Unfinished Transfers: button that finishes the open transfers to Dash Platform after the PIN. A verb phrase.")
    }

    private var dropUnconfirmedCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(String(localized: "Unconfirmed Transactions",
                comment: "Sync Info › Core Sync Status › Unconfirmed Transactions: card title; the card removes the wallet's transactions not yet confirmed."))
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(.dash.primaryText)

            Text(String(
                localized: "Drop this wallet's transactions still waiting for the network (never locked or mined) from this device, make the coins they tried to spend available again, and rescan recent filters. A dropped transaction that is actually on the blockchain comes back on its own during the rescan. Nothing is sent to the network.",
                comment: "Sync Info › Core Sync Status › Unconfirmed Transactions: card description. Drop = remove from this device. Locked or mined = confirmed."))
                .font(.system(size: 12))
                .foregroundColor(Color.dash.secondaryText)
                .fixedSize(horizontal: false, vertical: true)

            row(
                title: String(localized: "Unconfirmed now",
                    comment: "Sync Info › Core Sync Status › Unconfirmed Transactions: row title, the number of this wallet's unconfirmed transactions right now."),
                value: "\(UnconfirmedTransactionRemover.unconfirmedCount())")

            Button(action: {
                dropResultMessage = nil
                showDropUnconfirmedConfirm = true
            }) {
                HStack(spacing: 8) {
                    if isDroppingUnconfirmed {
                        SwiftUI.ProgressView()
                            .controlSize(.small)
                    }
                    Text(isDroppingUnconfirmed
                        ? String(localized: "Dropping…",
                            comment: "Sync Info › Core Sync Status › Unconfirmed Transactions: button label while the unconfirmed transactions are being removed. Drop = remove.")
                        : String(localized: "Drop Unconfirmed & Rescan",
                            comment: "Sync Info › Core Sync Status › Unconfirmed Transactions: button that removes them from this device and rescans filters. Drop = remove."))
                        .font(.system(size: 14, weight: .semibold))
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .background(Color.dash.gray300.opacity(0.3))
                .foregroundColor(rescanEnabled && !isDroppingUnconfirmed && !isRecoveringPending ? .red : .secondary)
                .cornerRadius(8)
            }
            .disabled(!rescanEnabled || isDroppingUnconfirmed || isRecoveringPending)

            if !rescanEnabled {
                Text(String(
                    localized: "Available only while SPV is running with a wallet bound.",
                    comment: "Sync Info › Core Sync Status: note under a disabled button; it works only while the chain sync (SPV) is running for a wallet. Bound = linked."))
                    .scaledSystemFont(size: 12, relativeTo: .caption)
                    .foregroundColor(Color.dash.secondaryText)
            }

            if let message = dropResultMessage {
                Text(message)
                    .scaledSystemFont(size: 12, relativeTo: .caption)
                    .foregroundColor(dropResultIsError ? .red : .green)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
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
                stopButton
                restartButton
            }
            VStack(spacing: 12) {
                stopButton
                restartButton
            }
        }
    }

    private var stopButton: some View {
        Button(action: {
            SwiftDashSDKWalletRuntime.stopCoreSPV()
        }) {
            Text(String(localized: "Stop", comment: "Sync Info › Core Sync Status: button that stops the sync of the Dash blockchain. A verb."))
                .scaledSystemFont(size: 14, weight: .semibold, relativeTo: .subheadline)
                .padding(.horizontal, 8)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .background(Color.dash.gray300.opacity(0.3))
                .foregroundColor(.dash.primaryText)
                .cornerRadius(8)
        }
        .disabled(coreLifecycleBusy)
    }

    private var restartButton: some View {
        Button(action: {
            SwiftDashSDKWalletRuntime.restartCoreSPV()
        }) {
            HStack(spacing: 8) {
                if coordinator.isRestarting {
                    SwiftUI.ProgressView()
                        .controlSize(.small)
                }
                Text(coordinator.isRestarting
                    ? String(localized: "Restarting…", comment: "SPV diagnostics: the Restart button while Core sync restarts")
                    : String(localized: "Restart", comment: "SPV diagnostics: button that restarts Core sync"))
                    .scaledSystemFont(size: 14, weight: .semibold, relativeTo: .subheadline)
            }
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
            .background(Color.dash.gray300.opacity(0.3))
            .foregroundColor(.dash.primaryText)
            .cornerRadius(8)
        }
        .disabled(coreLifecycleBusy)
    }

    private var coreLifecycleBusy: Bool {
        coordinator.isRestarting || coordinator.isApplyingChainResync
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

    private func phaseRow(title: String, state: SPVSyncState?, percentage: Double?, current: UInt32?, target: UInt32?) -> some View {
        HStack {
            Text(title)
                .font(.system(size: 13))
                .foregroundColor(.dash.primaryText)
            Spacer()
            Text(phaseDetail(state: state, percentage: percentage, current: current, target: target))
                .font(.system(size: 12, weight: .medium))
                .foregroundColor(Color.dash.secondaryText)
                .monospacedDigit()
        }
    }

    // MARK: - Formatting

    private var clampedProgress: Double {
        max(0.0, min(1.0, coordinator.progress))
    }

    private var percentageText: String {
        String(format: "%.1f%%", clampedProgress * 100.0)
    }

    private var stateLabel: String {
        switch coordinator.state {
        case .waitForEvents:
            return String(localized: "Waiting for events",
                comment: "Sync Info › Core Sync Status: sync state when the wallet is fully synced and waits for new blocks. A technical state name.")
        case .waitingForConnections:
            return String(localized: "Waiting for connections", comment: "Sync Info › Core Sync Status: sync state while the wallet waits to connect to network nodes.")
        case .syncing:
            return String(localized: "Syncing \(percentageText)", comment: "Sync Info › Core Sync Status: sync state while syncing. %@ = the percentage done (e.g. 45.2%).")
        case .synced:
            return String(localized: "Synced", comment: "Sync Info › Core Sync Status: sync state when the wallet has caught up with the network. An adjective.")
        case .error:
            return String(localized: "Error", comment: "Settings › Sync info: sync state when an error stopped syncing. Noun.")
        case .idle:
            return String(localized: "Idle", comment: "Menu › Sync Info › Core Sync Status: state label, an adjective: the chain sync is not running and has nothing to do.")
        case .unknown:
            return String(localized: "Unknown", comment: "Shown when a value is not known (a status, a date, a network name, an error type). Adjective.")
        }
    }

    private var badgeColor: Color {
        switch coordinator.state {
        case .synced:
            return .green
        case .syncing, .waitForEvents:
            return .blue
        case .waitingForConnections:
            return .orange
        case .error:
            return .red
        case .idle, .unknown:
            return .gray
        }
    }

    private func phaseDetail(state: SPVSyncState?, percentage: Double?, current: UInt32?, target: UInt32?) -> String {
        guard let state else { return "—" }
        var parts: [String] = []
        parts.append(stateAbbreviation(state))
        if let percentage {
            parts.append(String(format: "%.0f%%", percentage * 100.0))
        }
        if let current, let target, target > 0 {
            parts.append("\(current)/\(target)")
        } else if let current {
            parts.append("\(current)")
        }
        return parts.joined(separator: " · ")
    }

    private func stateAbbreviation(_ state: SPVSyncState) -> String {
        switch state {
        case .waitForEvents:    return "wait"
        case .waitingForConnections: return "conn"
        case .syncing:          return "sync"
        case .synced:           return "done"
        case .error:            return "err"
        case .idle:             return "idle"
        case .unknown:          return "?"
        }
    }
}

// MARK: - Rescan Filters actions

/// Everything that touches the SDK / SwiftData for the Rescan Filters
/// flow lives here, off the view's declarative body. `@MainActor`
/// because it reads `SwiftDashSDKHost.shared` (a `@MainActor` singleton)
/// and drives the FFI on the main actor as required by
/// `spvRescanFilters`.
@MainActor
extension SwiftDashSDKSPVStatusScreen {

    private static let logger = AppLogger(category: "swift-sdk-migration.spv-status")

    /// True when SPV is running AND a wallet is bound — the two
    /// conditions `spvRescanFilters` needs for an immediate rescan.
    var rescanEnabled: Bool {
        guard !coordinator.isRestarting, !coordinator.isApplyingChainResync else {
            return false
        }
        guard SwiftDashSDKHost.shared.wallet != nil,
              let manager = SwiftDashSDKHost.shared.manager else {
            return false
        }
        return (try? manager.isSpvRunning()) == true
    }

    /// The bound wallet's persisted birth height (block height at
    /// creation) from its `PersistentWallet` row, or `nil` when no
    /// wallet is bound / the row can't be read. This is the honest
    /// wallet-creation height — distinct from `syncedHeight`, which is
    /// the current high-water, not the birth height. When `nil` the
    /// "From wallet creation" choice is omitted rather than defaulted.
    var walletBirthHeight: UInt32? {
        guard let wallet = SwiftDashSDKHost.shared.wallet,
              let container = SwiftDashSDKHost.shared.modelContainer else {
            return nil
        }
        let walletId = wallet.walletId
        var descriptor = FetchDescriptor<PersistentWallet>(
            predicate: #Predicate { $0.walletId == walletId })
        descriptor.fetchLimit = 1
        guard let row = (try? container.mainContext.fetch(descriptor))?.first else {
            return nil
        }
        return row.birthHeight
    }

    /// Re-read the locks awaiting a recovery resume; the card re-renders
    /// only when the set of locks changed.
    func refreshPendingRecoveries() {
        let pending = AssetLockRecoveryService.pendingRecoveries()
        if Set(pending) != Set(pendingRecoveries) { pendingRecoveries = pending }
    }

    /// The card appeared, or something the list depends on changed while the
    /// screen is up (an attempt running when it opened has failed, say). Not
    /// while this screen's pass or drop runs, which refresh the list when
    /// they end, nor while any removal reloads the wallet, whose end
    /// publishes again.
    private func refreshPendingRecoveriesUnlessBusy() {
        guard !isRecoveringPending, !isDroppingUnconfirmed,
              !ShieldedAssetLocksInFlight.shared.isRemovalInProgress else { return }
        refreshPendingRecoveries()
    }

    func runPendingRecovery() {
        guard !isRecoveringPending else { return }
        let pending = pendingRecoveries
        guard !pending.isEmpty else { return }

        isRecoveringPending = true
        recoveryResultMessage = nil
        recoveryProgress = (0, pending.count)

        Task { @MainActor in
            let outcome = await AssetLockRecoveryService().recoverAll(pending) { done, total in
                recoveryProgress = (done, total)
            }
            isRecoveringPending = false
            recoveryProgress = nil
            refreshPendingRecoveries()

            if let authFailure = outcome.authFailureMessage {
                recoveryResultIsError = true
                recoveryResultMessage = String(localized: "Couldn't authenticate: \(authFailure)",
                    comment: "Sync Info › Core Sync Status › Unfinished Transfers: error when the PIN check before finishing failed. %@ = the reason, a system message.")
                return
            }

            if outcome.deferredForReload {
                recoveryResultIsError = false
                recoveryResultMessage = ShieldedAssetLocksInFlight.walletReloadingMessage
                return
            }

            if outcome.cancelled, outcome.attempted == 0, outcome.inProgress == 0 {
                recoveryResultIsError = false
                recoveryResultMessage = String(localized: "Cancelled.",
                    comment: "Sync Info › Core Sync Status › Unfinished Transfers: message when the user cancelled the PIN check, so nothing was finished.")
                return
            }

            recoveryResultIsError = outcome.failed > 0
            recoveryResultMessage = outcome.summary
        }
    }

    func startRescanFromEnteredHeight() {
        let trimmed = heightEntryText.trimmingCharacters(in: .whitespaces)
        guard let height = UInt32(trimmed) else {
            rescanResultIsError = true
            rescanResultMessage = String(
                localized: "Enter a valid block height.", comment: "Sync Info › Core Sync Status: error when the entered block height is not a whole number.")
            return
        }
        performRescan(fromHeight: height)
    }

    /// Rewind the running filter scan to `fromHeight` via the SDK FFI.
    /// The call only lowers a synced-height checkpoint (synchronous /
    /// cheap); the running filter sync re-downloads and re-matches on
    /// its next tick, so the Filters row on this screen drops and
    /// re-climbs — that visible movement is the confirmation. On a
    /// throw the error is surfaced; success is never claimed if the
    /// call failed.
    func performRescan(fromHeight: UInt32) {
        guard let wallet = SwiftDashSDKHost.shared.wallet,
              let manager = SwiftDashSDKHost.shared.manager else {
            rescanResultIsError = true
            rescanResultMessage = String(
                localized: "Available only while SPV is running with a wallet bound.",
                comment: "Sync Info › Core Sync Status: note under a disabled button; it works only while the chain sync (SPV) is running for a wallet. Bound = linked.")
            return
        }
        do {
            try manager.spvRescanFilters(walletId: wallet.walletId, fromHeight: fromHeight)
            rescanResultIsError = false
            rescanResultMessage = String(format: String(localized: "Rescan started from height %u — watch the Filters row.",
                comment: "Sync Info › Core Sync Status: message after a filter rescan started. %u = the block height it starts from. Filters = a row name."), fromHeight)
            Self.logger.info("🛰️ SPV-STATUS :: rescan filters armed from height \(fromHeight, privacy: .public)")
        } catch {
            rescanResultIsError = true
            rescanResultMessage = error.localizedDescription
            Self.logger.error("🛰️ SPV-STATUS :: rescan filters failed: \(error)")
        }
    }

    /// Run the bulk unconfirmed-transaction drop + rescan. The await
    /// spans the persistence surgery, the runtime reload, and the rescan
    /// arm, so the button's spinner honestly covers the whole operation.
    func dropUnconfirmedAndRescan() {
        guard !isDroppingUnconfirmed else { return }
        isDroppingUnconfirmed = true
        Task { @MainActor in
            do {
                let outcome = try await UnconfirmedTransactionRemover().dropAllUnconfirmedAndRescan()
                if outcome.dropped == 0 {
                    dropResultIsError = false
                    dropResultMessage = String(
                        localized: "No unconfirmed transactions to drop.",
                        comment: "Sync Info › Core Sync Status › Unconfirmed Transactions: message when there are no unconfirmed transactions to remove. Drop = remove.")
                } else {
                    switch outcome.outcome {
                    case .rescanArmed:
                        dropResultIsError = false
                        dropResultMessage = String(localized: "Dropped \(outcome.dropped) unconfirmed transaction(s) — rescanning filters, watch the Filters row.",
                            comment: "Sync Info › Core Sync Status › Unconfirmed Transactions: message after removing. %lld = the number removed. Filters = a row name.")
                    case .rescanUnavailable:
                        // The drop finished but the recovery rescan didn't
                        // arm — flag it instead of claiming the safety net ran.
                        dropResultIsError = true
                        dropResultMessage = String(localized: "Dropped \(outcome.dropped) unconfirmed transaction(s), but the filter rescan couldn't start — run Rescan Filters above.",
                            comment: "Sync Info › Core Sync Status › Unconfirmed Transactions: error after removing. %lld = the number removed. Rescan Filters = a button.")
                    case .runtimeStopped:
                        // Rescan Filters above is disabled while SPV is
                        // stopped, so restarting comes first — and it has to
                        // be followed by the rescan, which restarting does
                        // not replay. This path never explorer-checked, so
                        // that rescan is the only on-chain safety check the
                        // dropped transactions ever get.
                        dropResultIsError = true
                        dropResultMessage = String(localized: "Dropped \(outcome.dropped) unconfirmed transaction(s), but the wallet stopped and the filter rescan never ran. Restart the wallet (reopen the app, or Sync Now in Platform sync), then run Rescan Filters above.",
                            comment: "Sync Info › Core Sync Status › Unconfirmed Transactions: error after removing. %lld = the number removed. Sync Now, Rescan Filters: buttons.")
                    }
                }
                Self.logger.info("🛰️ SPV-STATUS :: bulk unconfirmed drop finished — \(outcome.dropped, privacy: .public) tx(s), outcome=\(String(describing: outcome.outcome), privacy: .public)")
            } catch UnconfirmedTransactionRemover.RemovalError.removalInProgress {
                // Another removal is reloading the wallet: nothing failed.
                dropResultIsError = false
                dropResultMessage = ShieldedAssetLocksInFlight.walletReloadingMessage
            } catch {
                dropResultIsError = true
                dropResultMessage = error.localizedDescription
                Self.logger.error("🛰️ SPV-STATUS :: bulk unconfirmed drop failed: \(error)")
            }
            isDroppingUnconfirmed = false
            // The drop deletes the locks of the dropped transactions; the
            // pending list read before it would offer to resume them.
            refreshPendingRecoveries()
        }
    }

    /// Validate the birth-height text field and route it. The row is the
    /// durable source the SDK's `loadWallets` restore feeds back to Rust at
    /// every launch; the LIVE session can never honor an edit (the Rust
    /// wallet's birth height has no update FFI, and dash-spv never
    /// re-anchors an existing header store, so heights below the store's
    /// first stored block stay unreachable until the store is rebuilt).
    ///
    /// - Raising the height persists immediately — it needs no chain
    ///   rebuild — and disarms any pending resync marker it supersedes.
    /// - A height at or below the current one means "make this floor
    ///   real", which requires the next-launch chain resync; nothing is
    ///   written until the user confirms via `armBirthHeightResync`.
    ///   Equal heights are included: a store anchored above an
    ///   already-correct birth height (e.g. created before the birth
    ///   height was fixed) is repaired the same way, and re-saving the
    ///   current height is how this UI expresses that.
    func saveEnteredBirthHeight() {
        let trimmed = birthHeightEntryText.trimmingCharacters(in: .whitespaces)
        guard let height = UInt32(trimmed) else {
            rescanResultIsError = true
            rescanResultMessage = String(
                localized: "Enter a valid block height.", comment: "Sync Info › Core Sync Status: error when the entered block height is not a whole number.")
            return
        }
        guard let (row, walletId, network) = boundWalletRow() else { return }
        if height <= row.birthHeight {
            pendingResyncConfirmHeight = height
            return
        }
        saveRaisedBirthHeight(height, row: row, walletId: walletId, network: network)
    }

    /// Fetch the bound wallet's `PersistentWallet` row plus the identifiers
    /// the birth-height flows need. Emits the error banner and returns nil
    /// when no wallet is bound, the row is missing, or it carries no
    /// network.
    private func boundWalletRow() -> (PersistentWallet, walletId: Data, network: Network)? {
        guard let wallet = SwiftDashSDKHost.shared.wallet,
              let container = SwiftDashSDKHost.shared.modelContainer else {
            rescanResultIsError = true
            rescanResultMessage = String(
                localized: "Available only while SPV is running with a wallet bound.",
                comment: "Sync Info › Core Sync Status: note under a disabled button; it works only while the chain sync (SPV) is running for a wallet. Bound = linked.")
            return nil
        }
        let walletId = wallet.walletId
        var descriptor = FetchDescriptor<PersistentWallet>(
            predicate: #Predicate { $0.walletId == walletId })
        descriptor.fetchLimit = 1
        guard let row = (try? container.mainContext.fetch(descriptor))?.first else {
            rescanResultIsError = true
            rescanResultMessage = String(
                localized: "No persisted wallet row found for the bound wallet.",
                comment: "Sync Info › Core Sync Status: error when the wallet's saved record could not be found, so the resync cannot be set up. Technical diagnostics text.")
            return nil
        }
        guard let network = row.network else {
            rescanResultIsError = true
            rescanResultMessage = String(
                localized: "The persisted wallet row has no network — cannot arm a resync.",
                comment: "Sync Info › Core Sync Status: error when the wallet's saved record has no network, so a resync cannot be scheduled. Arm = schedule.")
            return nil
        }
        return (row, walletId, network)
    }

    /// Persist a raised birth height (no chain rebuild needed) and disarm
    /// any pending resync marker the raise supersedes.
    private func saveRaisedBirthHeight(
        _ height: UInt32, row: PersistentWallet, walletId: Data, network: Network
    ) {
        guard let container = SwiftDashSDKHost.shared.modelContainer else { return }
        let previous = row.birthHeight
        row.birthHeight = height
        do {
            try container.mainContext.save()
        } catch {
            row.birthHeight = previous
            rescanResultIsError = true
            rescanResultMessage = error.localizedDescription
            Self.logger.error("🛰️ SPV-STATUS :: birth-height save failed: \(error)")
            return
        }
        Self.logger.info("🛰️ SPV-STATUS :: birth height \(previous, privacy: .public) → \(height, privacy: .public)")
        SPVChainResyncMarker.disarm(walletId: walletId, network: network)
        rescanResultIsError = false
        rescanResultMessage = String(
            localized: "Birth height saved — the raised scan floor applies from the next launch.",
            comment: "Sync Info › Core Sync Status: message after the wallet birth height was saved; the new start block for scans applies after a restart.")
    }

    /// Confirmed clear-and-resync: write the birth height, rewind the row's
    /// `syncedHeight` so the restored wallet's filter scan starts at the new
    /// floor, and arm `SPVChainResyncMarker` — the SPV coordinator applies
    /// it on the next launch by deleting the chain store before `startSpv`.
    func armBirthHeightResync(height: UInt32) {
        guard let (row, walletId, network) = boundWalletRow(),
              let container = SwiftDashSDKHost.shared.modelContainer else { return }
        let previousBirth = row.birthHeight
        let previousSynced = row.syncedHeight
        row.birthHeight = height
        if row.syncedHeight > height {
            row.syncedHeight = height
        }
        do {
            try container.mainContext.save()
        } catch {
            row.birthHeight = previousBirth
            row.syncedHeight = previousSynced
            rescanResultIsError = true
            rescanResultMessage = error.localizedDescription
            Self.logger.error("🛰️ SPV-STATUS :: birth-height resync save failed: \(error)")
            return
        }
        SPVChainResyncMarker.arm(walletId: walletId, fromHeight: height, network: network)
        Self.logger.info("🛰️ SPV-STATUS :: birth height \(previousBirth, privacy: .public) → \(height, privacy: .public), chain resync armed")
        rescanResultIsError = false
        rescanResultMessage = String(
            format: String(
                localized: "Resync armed from height %u. Fully close the app, then launch it again to start. The in-app Restart button does not apply this reset.",
                comment: "Sync Info › Core Sync Status: message after a resync was scheduled. %u = the block height it starts from. Restart is a button name."),
            height)
    }
}
