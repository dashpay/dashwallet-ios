//  
//  Created by Andrei Ashikhmin
//  Copyright © 2025 Dash Core Group. All rights reserved.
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
import Combine
import SwiftDashSDK

private let logger = AppLogger(category: "tools-menu-view-model")

enum ToolsMenuNavigationDestination {
    case extendedPublicKeys
    case masternodeKeys
    case csvExport
    case connections
    case zenLedger
    case storageExplorer
}

@MainActor
class ToolsMenuViewModel: ObservableObject {
    @Published var items: [MenuItemModel] = []
    @Published var navigationDestination: ToolsMenuNavigationDestination?
    @Published var showCSVExportActivity = false
    @Published var csvExportData: (fileName: String, file: URL)?
    @Published var safariLink: String?
    @Published var showCoinJoinSweepConfirmation = false
    /// Destination-choice sheet (Dash Wallet vs Shielded). Presented
    /// instead of the plain confirmation when the shielded route is
    /// available, so this row offers the same choice as the post-sync
    /// popup rather than silently sweeping to the transparent balance.
    @Published var showCoinJoinMoveFundsSheet = false
    @Published var coinJoinSweepErrorMessage: String?
    /// True while the diagnostic-log archive is being staged + zipped
    /// (file I/O off the main actor). Guards re-entry from row taps.
    @Published var isExportingLogs = false
    /// Non-nil presents the share sheet with the finished zip.
    @Published var exportedLogsURL: URL?
    /// Non-nil presents the log-export failure alert.
    @Published var logExportErrorMessage: String?

    private var cancellables = Set<AnyCancellable>()

    /// Minimum CoinJoin-account balance (duffs) worth surfacing a sweep for.
    /// Mirrors `SettingsMenuViewModel.minCoinJoinSweepDuffs`.
    private static let minCoinJoinSweepDuffs: UInt64 = 1000

    /// Live CoinJoin-account spendable balance (duffs) — the SDK source of truth.
    var coinJoinLeftoverDuffs: UInt64 {
        SwiftDashSDKWalletState.shared.coinJoinBalanceDuffs
    }

    /// Whether to show the conditional "Move CoinJoin Funds" row. Gated on a
    /// finished sync as well as a leftover — see
    /// `CoinJoinMoveDestinationPolicy.menuRowAvailable`.
    var hasCoinJoinLeftover: Bool {
        CoinJoinMoveDestinationPolicy.menuRowAvailable(
            hasLeftover: coinJoinLeftoverDuffs > Self.minCoinJoinSweepDuffs,
            isChainSynced: SyncingActivityMonitor.shared.state == .syncDone)
    }

    /// Formatted leftover amount for the confirmation dialog.
    var coinJoinLeftoverFormatted: String {
        CoinJoinMoveDestinationPolicy.dashText(coinJoinLeftoverDuffs)
    }

    /// The coins, fee and payout the move confirmation was opened with; its
    /// move spends exactly these coins.
    @Published private(set) var coinJoinMoveQuote: CoinJoinMoveDestinationPolicy.MoveQuote?

    /// What the move confirmation says about `coinJoinMoveQuote`.
    var coinJoinMoveText: String { CoinJoinMoveDestinationPolicy.transparentMoveText(coinJoinMoveQuote) }
    var canMoveCoinJoin: Bool { coinJoinMoveQuote?.canMove ?? false }

    init() {
        setupMenuItems()
        setupCoinJoinObserver()
        setupSyncStateObserver()
    }

    /// Rebuild the list when the CoinJoin balance crosses the sweep threshold, so
    /// the "Move CoinJoin Funds" row appears while an unswept leftover exists and
    /// self-removes once the post-sweep refresh drops it below the threshold.
    private func setupCoinJoinObserver() {
        SwiftDashSDKWalletState.shared.$coinJoinBalanceDuffs
            .map { $0 > Self.minCoinJoinSweepDuffs }
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.setupMenuItems()
            }
            .store(in: &cancellables)
    }
    
    /// The "Move CoinJoin Funds" row is unavailable until the chain is synced,
    /// so the list has to rebuild when that changes — otherwise the row stays
    /// hidden for the rest of the session after a sync that finished while this
    /// screen existed.
    private func setupSyncStateObserver() {
        NotificationCenter.default.publisher(for: .syncStateChangedNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.setupMenuItems()
            }
            .store(in: &cancellables)
    }

    private func setupMenuItems() {
        items = [
            MenuItemModel(
                title: String(localized: "Extended public key (BIP44)",
                    comment: "Menu › Tools: row that shows the wallet's extended public key (xpub) for the BIP44 standard account. BIP44 is a standard's name, keep it."),
                icon: .custom("image.extend.public.key", maxHeight: 30),
                action: { [weak self] in
                    self?.navigationDestination = .extendedPublicKeys
                }
            ),
            MenuItemModel(
                title: String(localized: "Masternode Keychain",
                    comment: "Menu › Tools: row that opens the wallet's masternode keys (owner, voting, operator). Keychain = a set of keys, not the iOS app."),
                icon: .custom("image.masternode.keys", maxHeight: 30),
                action: { [weak self] in
                    self?.navigationDestination = .masternodeKeys
                }
            ),
            MenuItemModel(
                title: String(localized: "CSV Export", comment: "Menu › Tools: row that opens the export of the transaction history as a CSV (spreadsheet) file."),
                icon: .custom("image.csv.export", maxHeight: 30),
                action: { [weak self] in
                    self?.navigationDestination = .csvExport
                }
            ),
            MenuItemModel(
                title: String(localized: "Export Logs",
                    comment: "Tools: row that saves the app's diagnostic logs to a file to share. A verb phrase."),
                subtitle: String(localized: "Bundle recent diagnostic logs into a zip to AirDrop, mail, or save to Files",
                    comment: "Menu › Tools: subtitle of the Export Logs row. AirDrop and Files are Apple product names; mail = email."),
                icon: .system("square.and.arrow.up"),
                action: { [weak self] in
                    self?.exportDiagnosticLogs()
                }
            ),
            MenuItemModel(
                title: "Storage Explorer",
                icon: .system("cylinder.split.1x2"),
                action: { [weak self] in
                    self?.navigationDestination = .storageExplorer
                }
            ),
            MenuItemModel(
                title: String(localized: "Connections",
                    comment: "More › Tools: menu row and screen title of DashConnect, the list of apps the user signed in to with this wallet. A plural noun."),
                icon: .custom("menu-connections", maxHeight: 30),
                action: { [weak self] in
                    self?.navigationDestination = .connections
                }
            ),
            MenuItemModel(
                title: String(localized: "ZenLedger",
                    comment: "Menu › Tools: row that opens ZenLedger, a crypto tax service. ZenLedger is a product name, do not translate."),
                subtitle: String(localized: "Simplify your crypto taxes",
                    comment: "Tools: subtitle of the ZenLedger menu row and title of the ZenLedger info sheet. ZenLedger is a crypto tax service."),
                icon: .custom("zenledger", maxHeight: 30),
                action: { [weak self] in
                    self?.navigationDestination = .zenLedger
                }
            )
        ]

        // Conditional production row, directly below "Storage Explorer": appears
        // only while unswept CoinJoin (mixed) funds remain, and self-removes after
        // the sweep (the $coinJoinBalanceDuffs observer rebuilds the list).
        // Mirrors the Settings "Move CoinJoin Funds" row and the post-sync popup.
        if hasCoinJoinLeftover,
           let storageIdx = items.firstIndex(where: { $0.title == "Storage Explorer" }) {
            items.insert(
                MenuItemModel(
                    title: String(localized: "Move CoinJoin Funds",
                        comment: "Tools: row that moves the leftover CoinJoin mixed coins to the spendable balance. CoinJoin is no longer supported."),
                    subtitle: String(localized: "CoinJoin is no longer supported",
                        comment: "Subtitle of the Move CoinJoin Funds row (Settings and Tools). CoinJoin is the name of the old coin mixing feature."),
                    icon: .custom("image.coinjoin.menu", maxHeight: 22),
                    action: { [weak self] in
                        guard let self else { return }
                        self.presentCoinJoinMoveSurface()
                    }
                ),
                at: storageIdx + 1
            )
        }
    }

    /// Same branch as the post-sync popup
    /// (`HomeViewModel.maybeShowCoinJoinSweepDialog`): offer the destination
    /// choice whenever the shielded route is viable, and fall back to the
    /// transparent-only confirmation when it is not. A tap that races the sync
    /// state back to syncing opens neither — the row is about to disappear.
    private func presentCoinJoinMoveSurface() {
        let route = CoinJoinMoveDestinationPolicy.menuRoute(
            isChainSynced: SyncingActivityMonitor.shared.state == .syncDone,
            shieldedAvailable: CoinJoinMoveDestinationPolicy.shieldedDestinationAvailable(
                forBalanceDuffs: coinJoinLeftoverDuffs))
        switch route {
        case .destinationChoice:
            showCoinJoinMoveFundsSheet = true
        case .transparentConfirmation:
            coinJoinMoveQuote = CoinJoinMoveDestinationPolicy.transparentMoveQuote()
            showCoinJoinSweepConfirmation = true
        case nil:
            DWLogger.log("ToolsMenuViewModel: move-funds tap ignored — chain not synced")
            setupMenuItems()
        }
    }

    /// Sweep the leftover CoinJoin-account balance into the user's spendable
    /// balance via the shared `WalletSendService` flow (PIN → resolve own BIP44
    /// address → sweep → balance refresh). Mirrors the Settings row + popup; the
    /// "Move CoinJoin Funds" row self-removes once the balance drops below the
    /// threshold.
    func performCoinJoinSweep() async {
        DWLogger.log("ToolsMenuViewModel: sweep invoked from Tools menu")
        guard let quote = coinJoinMoveQuote, quote.canMove else { return }
        do {
            _ = try await WalletSendService.shared.sweepCoinJoin(quote: quote)
        } catch {
            WalletSendService.logCoinJoinSweepFailure(error, at: "ToolsMenuViewModel: sweep", to: logger)
            // Auth-cancel is an expected no-op (nil message); a real failure
            // surfaces an alert. The row stays visible so the user can retry.
            coinJoinSweepErrorMessage = WalletSendService.coinJoinSweepUserMessage(for: error)
        }
    }
    
    /// Zip the recent diagnostic logs (SwiftDashSDK sessions + app
    /// CocoaLumberjack files) and hand the archive to the share sheet.
    /// The staging + compression is file I/O, so it runs detached;
    /// only the resulting URL (or error) comes back to the main actor.
    /// Mirrors the export flow the SwiftDashSDK example app shipped in
    /// platform #4131.
    func exportDiagnosticLogs() {
        guard !isExportingLogs else { return }
        isExportingLogs = true

        Task { [weak self] in
            let result = await DiagnosticLogExporter.exportArchive()
            guard let self else { return }
            self.isExportingLogs = false
            switch result {
            case .success(let url):
                self.exportedLogsURL = url
            case .failure(let error):
                self.logExportErrorMessage = error.localizedDescription
            }
        }
    }

    func resetNavigation() {
        navigationDestination = nil
        showCSVExportActivity = false
        csvExportData = nil
        safariLink = nil
    }
    
    func exportCSV() async throws {
        let result = try await generateCSVReport()
        csvExportData = result
        showCSVExportActivity = true
    }
    
    private func generateCSVReport() async throws -> (fileName: String, file: URL) {
        try await withCheckedThrowingContinuation { continuation in
            TaxReportGenerator.generateCSVReport(
                completionHandler: { fileName, file in
                    continuation.resume(returning: (fileName, file))
                },
                errorHandler: { error in
                    continuation.resume(throwing: error)
                }
            )
        }
    }
}
