//
//  LocalNetworkSettingsScreen.swift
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

#if DASH_LOCALNET
import SwiftUI

// MARK: - LocalNetworkSettingsViewModel

/// Settings → Local Network Settings. Edits the two values of
/// `LocalNetworkConfiguration` and shows the nodes the quorum list service
/// reports. When the wallet is running on the local network, a changed value
/// restarts the runtime: the SDK, the stores and the SPV client read both only
/// when they are built.
@MainActor
final class LocalNetworkSettingsViewModel: ObservableObject {
    struct Node: Equatable, Identifiable {
        let spvPeer: String
        /// The address the SDK is given, not the one the service reports.
        let dapiAddress: String

        var id: String { spvPeer }
    }

    enum Nodes: Equatable {
        case loading
        case found([Node])
        case unreachable(quorumURL: String)
    }

    /// Runs `write` as one lifecycle operation, restarting a runtime on the
    /// local network around it when `isChange`, asked in that operation, says so.
    typealias Apply = @MainActor (
        _ isChange: @escaping @MainActor () -> Bool, _ write: @escaping @MainActor () -> Void
    ) async -> Void
    typealias Discover = (_ quorumURL: String) async -> [(spvPeer: String, dapiUrl: String)]?

    @Published var quorumURL: String
    @Published var chainLabel: String
    /// Why the typed value was refused, shown under its field.
    @Published private(set) var quorumURLError: String?
    @Published private(set) var chainLabelError: String?
    @Published private(set) var statusMessage: String?
    /// True while a save is queued behind, or running on, the runtime's
    /// lifecycle queue; Save is disabled meanwhile so two saves cannot
    /// interleave their writes with one restart.
    @Published private(set) var isApplying = false
    @Published private(set) var nodes: Nodes = .loading

    private let apply: Apply
    private let discover: Discover

    init(
        apply: @escaping Apply = { isChange, write in
            await SwiftDashSDKWalletRuntime.applyNetworkConfiguration(
                of: .local, restartIfRunning: isChange, write)
        },
        discover: @escaping Discover = { await SwiftDashSDKSPVCoordinator.discoverMasternodes(quorumURL: $0) }
    ) {
        self.apply = apply
        self.discover = discover
        quorumURL = Self.savedQuorumURL
        chainLabel = LocalNetworkConfiguration.chainLabel
    }

    /// An emptied field goes back to its default, as reading it does.
    func save() async {
        guard !isApplying else { return }
        let newQuorumURL = LocalNetworkConfiguration.quorumURL(stored: quorumURL)
        let typedLabel = chainLabel.trimmingCharacters(in: .whitespacesAndNewlines)

        quorumURLError = LocalNetworkConfiguration.isUsableQuorumURL(newQuorumURL)
            ? nil
            : String(
                localized: "Enter a web address, for example \(LocalNetworkConfiguration.defaultQuorumURL).",
                comment: "Local network settings")
        chainLabelError = Self.chainLabelError(typedLabel)
        guard quorumURLError == nil, chainLabelError == nil else {
            statusMessage = nil
            return
        }

        let newLabel = LocalNetworkConfiguration.chainLabel(stored: typedLabel)
        quorumURL = newQuorumURL
        chainLabel = newLabel
        let isChange = { @MainActor in
            newQuorumURL != Self.savedQuorumURL || newLabel != LocalNetworkConfiguration.chainLabel
        }

        if !WalletEnvironment.isLocal {
            statusMessage = String(
                localized: "Saved. The values apply when you switch to Local.",
                comment: "Local network settings")
        } else if isChange() {
            statusMessage = String(
                localized: "Saved. The wallet is reconnecting to the local network with the new settings.",
                comment: "Local network settings")
        } else {
            statusMessage = String(localized: "Saved.", comment: "Settings › Local Network Settings: status after saving when nothing that affects the connection changed.")
        }

        // Written on the lifecycle queue, never straight to UserDefaults: a
        // start already in flight finishes with the values it began with. No
        // store is deleted, so an earlier label finds its chain's data again.
        isApplying = true
        await apply(isChange) {
            LocalNetworkConfiguration.setQuorumURL(newQuorumURL)
            LocalNetworkConfiguration.setChainLabel(newLabel)
        }
        isApplying = false
        await loadNodes()
    }

    /// Ask the saved quorum list service for its nodes.
    func loadNodes() async {
        let url = Self.savedQuorumURL
        nodes = .loading
        let discovered = await discover(url)
        // A save can move the address while this one is still being asked.
        guard url == Self.savedQuorumURL else { return }
        if let discovered, !discovered.isEmpty {
            nodes = .found(discovered.map {
                Node(spvPeer: $0.spvPeer, dapiAddress: LocalNetworkConfiguration.dapiAddress($0.dapiUrl))
            })
        } else {
            nodes = .unreachable(quorumURL: url)
        }
    }

    private static var savedQuorumURL: String {
        LocalNetworkConfiguration.quorumURL(
            stored: UserDefaults.standard.string(forKey: LocalNetworkConfiguration.quorumURLKey))
    }

    private static func chainLabelError(_ label: String) -> String? {
        switch DevnetConfiguration.chainNameProblem(label) {
        case .whitespace:
            return String(localized: "The chain label cannot contain spaces.", comment: "Local network settings")
        case .slash:
            return String(localized: "The chain label cannot contain a slash.", comment: "Local network settings")
        case nil:
            return nil
        }
    }
}

// MARK: - LocalNetworkSettingsScreen

struct LocalNetworkSettingsScreen: View {
    let onBack: () -> Void
    @StateObject private var viewModel = LocalNetworkSettingsViewModel()

    var body: some View {
        NetworkSettingsPage(
            title: String(localized: "Local Network Settings", comment: "Local network settings"),
            onBack: onBack
        ) {
            NetworkSettingsField(
                title: String(localized: "Quorum list URL", comment: "Local network settings"),
                placeholder: LocalNetworkConfiguration.defaultQuorumURL,
                text: $viewModel.quorumURL,
                keyboard: .URL,
                helper: String(
                    localized: "Address of the local network's quorum list service. The wallet reads the Core and Platform nodes from it. Leave it empty for the default.",
                    comment: "Local network settings"),
                error: viewModel.quorumURLError)

            NetworkSettingsField(
                title: String(localized: "Chain label", comment: "Local network settings"),
                placeholder: LocalNetworkConfiguration.defaultChainLabel,
                text: $viewModel.chainLabel,
                helper: String(
                    localized: "Each label keeps its own wallet data. After the local network is reset, enter a new label: the old data does not match the new chain.",
                    comment: "Local network settings"),
                error: viewModel.chainLabelError)

            NetworkSettingsSaveSection(
                isApplying: viewModel.isApplying,
                status: viewModel.statusMessage
            ) {
                Task { await viewModel.save() }
            }

            nodes
        }
        .task { await viewModel.loadNodes() }
    }

    private var nodes: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(String(localized: "Nodes of the local network", comment: "Local network settings"))
                .dashFont(.subheadMedium)
                .foregroundColor(Color.dash.primaryText)

            switch viewModel.nodes {
            case .loading:
                SwiftUI.ProgressView()
            case let .found(nodes):
                ForEach(nodes) { node in
                    Text(verbatim: "\(node.spvPeer)\n\(node.dapiAddress)")
                        .font(.system(.footnote, design: .monospaced))
                        .foregroundColor(Color.dash.secondaryText)
                        .textSelection(.enabled)
                }
            case let .unreachable(quorumURL):
                Text(String(
                    localized: "No nodes answered at \(quorumURL). Start the local network or check the address.",
                    comment: "Local network settings"))
                    .dashFont(.caption1)
                    .foregroundColor(Color.dash.errorText)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
#endif
