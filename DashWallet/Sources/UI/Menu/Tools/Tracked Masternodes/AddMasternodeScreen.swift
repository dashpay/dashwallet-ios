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

// MARK: - AddMasternodeScreen

/// Tools → Masternodes → Add masternode.
///
/// One field finds the node — IP, proTxHash, or any of its private keys —
/// then the user tracks it (with an optional label) and can attach keys,
/// with the key that found the node already filled into its field.
struct AddMasternodeScreen: View {
    /// Weak: this page sits in `vc`'s own stack.
    weak var vc: UINavigationController?
    @StateObject private var viewModel = AddMasternodeViewModel()
    @State private var showScanner = false
    /// Fires after the node is tracked and this screen closes, so the list
    /// refreshes immediately.
    let onTracked: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            DashUIKit.NavigationBar(
                leading: {
                    DashUIKit.NavigationBarElement.back.button {
                        vc?.popViewController(animated: true)
                    }
                },
                central: {
                    Text(String(localized: "Add masternode", comment: "Tools › Masternodes › Add masternode: screen title; the screen finds a masternode to track."))
                        .dashFont(.subheadMedium)
                        .foregroundColor(.dash.primaryText)
                })

            list
        }
        .background(Color(UIColor.systemGroupedBackground).ignoresSafeArea())
        .navigationBarHidden(true)
        .sheet(isPresented: $showScanner) {
            // The locator field takes private keys as well as IPs and
            // proTxHashes: the scan comes back raw, never routed elsewhere.
            QRScannerView(
                mode: .rawText,
                onResult: { result in
                    showScanner = false
                    if case .text(let value) = result {
                        viewModel.query = value
                        Task { await viewModel.search() }
                    }
                },
                onCancel: { showScanner = false })
        }
    }

    private var list: some View {
        List {
            if viewModel.trackedRecord == nil {
                findSection
                resultsSection
            } else {
                keysSection
            }
        }
    }

    // MARK: Find

    private var findSection: some View {
        Section {
            HStack(spacing: 8) {
                TextField(
                    String(localized: "IP address, proTxHash or private key",
                        comment: "Masternodes › Add masternode: search field placeholder. proTxHash = the masternode's registration ID, keep the term."),
                    text: $viewModel.query,
                    axis: .vertical)
                    .font(.system(.footnote, design: .monospaced))
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .onSubmit { Task { await viewModel.search() } }

                Button {
                    if let pasted = UIPasteboard.general.string {
                        viewModel.query = pasted.trimmingCharacters(in: .whitespacesAndNewlines)
                        Task { await viewModel.search() }
                    }
                } label: {
                    Image(systemName: "doc.on.clipboard")
                }
                .buttonStyle(.borderless)

                Button {
                    showScanner = true
                } label: {
                    Image(systemName: "qrcode.viewfinder")
                }
                .buttonStyle(.borderless)
            }

            Toggle(isOn: $viewModel.searchPlatform) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(String(localized: "Search Platform too",
                        comment: "Masternodes › Add masternode: title of a switch: also search Dash Platform for the key, not only the masternode list."))
                        .font(.subheadline)
                    Text(String(
                        localized: "Finds owner and payout keys, which aren't in the masternode list. Sends the key's public fingerprint to a Platform node.",
                        comment: "Masternodes › Add masternode: text under the Search Platform too switch. Fingerprint = a short hash of the public key."))
                        .font(.caption)
                        .foregroundColor(Color.dash.secondaryText)
                }
            }

            Button {
                Task { await viewModel.search() }
            } label: {
                if viewModel.searching {
                    HStack(spacing: 8) {
                        SwiftUI.ProgressView().scaleEffect(0.8)
                        Text(String(localized: "Searching…", comment: "Masternodes › Add masternode: label of the search button while the search runs, next to a spinner."))
                    }
                } else {
                    Label(String(localized: "Find",
                        comment: "Masternodes › Add masternode: button, a verb: search for a matching masternode. Keep it short."), systemImage: "magnifyingglass")
                }
            }
            .disabled(viewModel.searching
                || viewModel.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        } footer: {
            if let error = viewModel.searchError {
                Text(error).foregroundColor(.red)
            } else {
                Text(String(
                    localized: "Track any masternode or evonode on the network — it doesn't have to belong to this wallet.",
                    comment: "Masternodes › Add masternode: hint under the search field. Track = keep a masternode in the list to watch it."))
            }
        }
    }

    @ViewBuilder
    private var resultsSection: some View {
        if let matches = viewModel.matches {
            Section(String(localized: "Matches", comment: "Masternodes › Add masternode: section title above the search results, a noun: the masternodes that match the search.")) {
                if matches.isEmpty {
                    Text(String(localized: "No masternode on the list matches that.",
                        comment: "Masternodes › Add masternode: text when the search found no masternode in the network's masternode list."))
                        .font(.subheadline)
                        .foregroundColor(Color.dash.secondaryText)
                }
                ForEach(matches, id: \.proTxHash) { match in
                    matchRow(match)
                }
                if let note = viewModel.platformLookupNote {
                    Text(note)
                        .font(.caption)
                        .foregroundColor(Color.dash.secondaryText)
                }
            }
            if let error = viewModel.trackError {
                Section { Text(error).font(.caption).foregroundColor(.red) }
            }
        }
    }

    private func matchRow(_ match: MasternodeLocateMatch) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label(
                    match.isEvonode
                        ? String(localized: "Evonode",
                            comment: "Name of a node type, on a label or badge: an evonode is a masternode that also runs Dash Platform. A noun, usually kept as Evonode.")
                        : String(localized: "Masternode",
                            comment: "Name of a node type, shown as a label or badge: a masternode is a server that holds collateral and serves the Dash network. A noun."),
                    systemImage: "server.rack")
                    .font(.subheadline)
                    .fontWeight(.medium)
                Spacer()
                Text(match.isValid
                    ? String(localized: "Active", comment: "More › Tools › Masternodes: status of a masternode that is valid on the network, not banned. An adjective.")
                    : String(localized: "PoSe banned",
                        comment: "Masternodes › Add masternode: status of a search result: banned for failing service checks. Keep PoSe (Proof of Service)."))
                    .font(.caption)
                    .foregroundColor(match.isValid ? .green : .orange)
            }
            if let service = match.serviceAddress {
                Text(service)
                    .font(.system(.footnote, design: .monospaced))
            }
            Text(match.proTxHashHex)
                .font(.system(.caption2, design: .monospaced))
                .foregroundColor(Color.dash.secondaryText)
                .lineLimit(1)
                .truncationMode(.middle)
            if !match.matchedKeys.isEmpty {
                Text(matchedKeyCaption(match.matchedKeys))
                    .font(.caption)
                    .foregroundColor(Color.dash.blue)
            }

            if match.inWalletId != nil {
                Text(String(
                    localized: "Already one of this wallet's masternodes — it's in the list above.",
                    comment: "Masternodes › Add masternode: note under a search result that is one of the wallet's own masternodes, listed above."))
                    .font(.caption)
                    .foregroundColor(Color.dash.secondaryText)
            } else if match.alreadyTracked {
                Text(String(localized: "Already tracked.",
                    comment: "Masternodes › Add masternode: note under a search result that the user already tracks. Tracked = kept in the list to be watched."))
                    .font(.caption)
                    .foregroundColor(Color.dash.secondaryText)
            } else {
                Button {
                    Task { await viewModel.track(match) }
                } label: {
                    if viewModel.tracking {
                        SwiftUI.ProgressView().scaleEffect(0.8)
                    } else {
                        Text(String(localized: "Track this masternode",
                            comment: "Masternodes › Add masternode: button under a search result: add this masternode to the list of tracked masternodes."))
                            .fontWeight(.medium)
                    }
                }
                .disabled(viewModel.tracking)
                .buttonStyle(.borderless)
            }
        }
        .padding(.vertical, 2)
    }

    private func matchedKeyCaption(_ roles: [MasternodeKeyRole]) -> String {
        let names = roles.map { $0.displayName }.joined(separator: ", ")
        return String(localized: "Matches this node's \(names) key",
            comment: "Masternodes › Add masternode: note under a search result found by a key. %@ = the key type names, separated by commas (e.g. Owner, Payout).")
    }

    // MARK: Keys

    private var keysSection: some View {
        Group {
            Section {
                if let record = viewModel.trackedRecord {
                    HStack {
                        Label(record.typeName, systemImage: "checkmark.circle.fill")
                            .font(.subheadline)
                            .foregroundColor(.green)
                        Spacer()
                        Text(record.serviceAddress ?? "")
                            .font(.system(.caption, design: .monospaced))
                            .foregroundColor(Color.dash.secondaryText)
                    }
                }
                TextField(String(localized: "Label (optional)",
                    comment: "Masternodes › Add masternode: placeholder of the field for a name the user gives the tracked masternode."), text: $viewModel.label)
                    .onSubmit { viewModel.saveLabelIfChanged() }
            } footer: {
                Text(String(
                    localized: "Tracked. Add this node's keys below to enable actions like withdrawing and voting, or finish now and add them later.",
                    comment: "Masternodes › Add masternode: note after the masternode was added to the tracked list; the key fields follow below."))
            }

            TrackedKeyFieldsSection(viewModel: viewModel)

            Section {
                Button {
                    viewModel.saveLabelIfChanged()
                    if viewModel.saveKeys() {
                        onTracked()
                        vc?.popViewController(animated: true)
                    }
                } label: {
                    Text(String(localized: "Done", comment: "Tools › Masternodes › Add masternode: button that saves the entered keys and closes the screen."))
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
                } else if let error = viewModel.trackError {
                    Text(error).foregroundColor(.red)
                }
            }
        }
    }

}

// MARK: - TrackedKeyFieldsSection

/// The four key fields (owner / voting / operator / payout) with live
/// verification badges. Shared by the add flow and the detail screen's key
/// management.
struct TrackedKeyFieldsSection: View {
    @ObservedObject var viewModel: AddMasternodeViewModel

    var body: some View {
        Section(String(localized: "Keys",
            comment: "Masternodes › Add masternode: section title above the fields where the user enters the masternode's private keys. Noun, plural.")) {
            if viewModel.refreshing {
                HStack(spacing: 8) {
                    SwiftUI.ProgressView().scaleEffect(0.8)
                    Text(String(localized: "Loading registration details…",
                        comment: "Masternodes › Add masternode: status in the Keys section while the masternode's registration details load, next to a spinner."))
                        .font(.caption)
                        .foregroundColor(Color.dash.secondaryText)
                }
            } else if let note = viewModel.refreshNote {
                Text(note)
                    .font(.caption)
                    .foregroundColor(Color.dash.secondaryText)
            }
            ForEach(AddMasternodeViewModel.formRoles, id: \.rawValue) { role in
                keyField(role)
            }
        }
    }

    private func keyField(_ role: MasternodeKeyRole) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(role.displayName)
                    .font(.caption)
                    .foregroundColor(Color.dash.secondaryText)
                Spacer()
                stateBadge(viewModel.keyStates[role] ?? .empty)
            }
            // A plain field, deliberately not `SecureField`: iOS treats
            // secure fields as password entries and pushes the strong-
            // password / AutoFill sheet over them, which is nonsense for a
            // masternode key (and blocks pasting). Keys are entered by
            // paste and verified inline, so visible monospaced text is the
            // useful presentation.
            TextField(role.inputPlaceholder, text: binding(for: role), axis: .vertical)
                .font(.system(.footnote, design: .monospaced))
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .keyboardType(.asciiCapable)
                .onSubmit { viewModel.revalidateKeys() }
        }
        .padding(.vertical, 2)
    }

    private func binding(for role: MasternodeKeyRole) -> Binding<String> {
        Binding(
            get: { viewModel.keyInputs[role] ?? "" },
            set: { newValue in
                viewModel.keyInputs[role] = newValue
                viewModel.revalidateKeys()
            })
    }

    @ViewBuilder
    private func stateBadge(_ state: AddMasternodeViewModel.KeyFieldState) -> some View {
        switch state {
        case .empty:
            EmptyView()
        case .matches:
            Label(String(localized: "Matches",
                comment: "Masternodes › masternode keys: badge by a key field, a verb: the key belongs to this masternode."), systemImage: "checkmark.circle.fill")
                .font(.caption)
                .foregroundColor(.green)
        case .doesNotMatch:
            Label(String(localized: "Doesn't match",
                comment: "Masternodes › masternode keys: badge by a key field: the key does not belong to this masternode."), systemImage: "xmark.circle.fill")
                .font(.caption)
                .foregroundColor(.red)
        case .unverifiable:
            Label(String(localized: "Can't verify yet",
                comment: "Masternodes › masternode keys: badge by a key field: it can be checked once registration loads."), systemImage: "questionmark.circle")
                .font(.caption)
                .foregroundColor(.orange)
        case .invalid(let message):
            Label(message, systemImage: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundColor(.red)
        }
    }
}

// MARK: - Role display names

extension MasternodeKeyRole {
    /// Short human name for a key role.
    var displayName: String {
        switch self {
        case .owner: return String(localized: "Owner",
            comment: "Masternodes › masternode keys: key type name, also in “Matches this node's … key”. Owner = the key of the masternode's owner.")
        case .voting: return String(localized: "Voting", comment: "Masternodes: name of a masternode key type, an adjective: the voting key (the key that signs votes).")
        case .operator: return String(localized: "Operator",
            comment: "Masternodes › masternode keys: key type name, also in “Matches this node's … key”. Operator = the key of who runs the server.")
        case .platformNode: return String(localized: "Platform node",
            comment: "Masternodes › masternode keys: key type name, also in “Matches this node's … key”. The evonode's Dash Platform node key.")
        case .ownerPayout: return String(localized: "Payout",
            comment: "Masternodes › masternode keys: key type name, also in “Matches this node's … key”. Payout = the key of the reward address.")
        case .operatorPayout: return String(localized: "Operator payout",
            comment: "Masternodes › masternode keys: key type name, also in “Matches this node's … key”. Key of the operator's reward address.")
        }
    }

    /// Placeholder describing the accepted key format.
    var inputPlaceholder: String {
        switch self {
        case .operator:
            return String(localized: "BLS private key (hex)",
                comment: "Masternodes › masternode keys: placeholder of the operator key field. BLS is a key type, hex = hexadecimal; keep both terms.")
        case .platformNode:
            return String(localized: "Node key (base64 or hex)",
                comment: "Masternodes › masternode keys: placeholder of the Platform node key field. base64 and hex are encoding names, keep them.")
        default:
            return String(localized: "Private key (WIF or hex)",
                comment: "Masternodes › masternode keys: placeholder of a key field. WIF (Wallet Import Format) and hex are format names, keep them.")
        }
    }
}
