//
//  IdentitiesScreen.swift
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
//  "Identities" screen (main menu, under Wallets). Lists the Platform
//  identities known to this device for the current network — modeled on
//  the SwiftExampleApp's Identities tab (name + star for the pinned main
//  DPNS name, balance, truncated id, type/local badges), rendered in the
//  WalletsScreen card style. Tapping a row opens a compact detail sheet
//  with the copyable full id. Pull down to refresh balances/names from
//  Platform. All data access lives in `IdentitiesViewModel`.
//

import SwiftUI
import DashUIKit
import SwiftDashSDK
import UIKit

struct IdentitiesScreen: View {
    /// Weak: this page sits in `vc`'s own stack.
    private weak var vc: UINavigationController?

    @StateObject private var viewModel = IdentitiesViewModel()

    init(vc: UINavigationController?) {
        self.vc = vc
    }

    var body: some View {
        ZStack {
            Color.dash.primaryBackground.ignoresSafeArea()

            VStack(alignment: .leading, spacing: 0) {
                header

                if viewModel.rows.isEmpty {
                    emptyState
                } else {
                    ScrollView {
                        VStack(spacing: 0) {
                            ForEach(viewModel.rows) { row in
                                IdentityRowView(row: row)
                                    .contentShape(Rectangle())
                                    .onTapGesture { showDetail(row) }
                                if row.id != viewModel.rows.last?.id {
                                    Divider().padding(.leading, 16)
                                }
                            }
                        }
                        .background(Color.dash.secondaryBackground)
                        .cornerRadius(12)
                        .shadow(color: Color.dash.shadow, radius: 20, x: 0, y: 5)
                        .padding(.horizontal, 20)
                        .padding(.top, 4)
                    }
                    .refreshable {
                        await viewModel.refreshFromNetwork()
                    }
                }

                Spacer(minLength: 0)
            }
        }
        .navigationBarHidden(true)
        .onAppear { viewModel.reload() }
        .alert(
            String(localized: "Error", comment: "Title of an error alert. Noun."),
            isPresented: Binding(
                get: { viewModel.errorMessage != nil },
                set: { if !$0 { viewModel.errorMessage = nil } })
        ) {
            Button(String(localized: "OK", comment: "Button that closes an alert or message after the user has read it."), role: .cancel) {}
        } message: {
            Text(viewModel.errorMessage ?? "")
        }
        // Find-identities outcome ("Found N new identities" / none found).
        .alert(
            String(localized: "Find identities", comment: "Identities: title of the alert with the result of searching the network for this wallet's identities."),
            isPresented: Binding(
                get: { viewModel.infoMessage != nil },
                set: { if !$0 { viewModel.infoMessage = nil } })
        ) {
            Button(String(localized: "OK", comment: "Button that closes an alert or message after the user has read it."), role: .cancel) {}
        } message: {
            Text(viewModel.infoMessage ?? "")
        }
    }

    // MARK: - Navigation

    /// Push the identity's full detail page (WalletsScreen → accounts
    /// pattern). A page, not a sheet: the detail carries actions
    /// (set-main) and grows with future identity features.
    private func showDetail(_ row: IdentityRowModel) {
        let controller = UIHostingController(
            rootView: IdentityDetailScreen(row: row, vc: vc, viewModel: viewModel))
        vc?.pushViewController(controller, animated: true)
    }

    // MARK: - Subviews

    private var header: some View {
        VStack(alignment: .leading, spacing: 0) {
            DashUIKit.NavigationBar(leading: {
                DashUIKit.NavigationBarElement.back.button { vc?.popViewController(animated: true) }
            }, trailing: {
                HStack {
                    // Explicit Find-identities command: DIP-9 scan of the active
                    // wallet against Platform — discovers identities the store
                    // has never seen (reinstall / imported phrase / other device).
                    Button(action: { Task { await viewModel.discoverIdentities() } }) {
                        if viewModel.isDiscovering {
                            SwiftUI.ProgressView()
                                .frame(width: 36, height: 36)
                        } else {
                            Image(systemName: "person.crop.circle.badge.questionmark")
                                .font(.system(size: 16, weight: .medium))
                                .foregroundColor(Color.dash.primaryText)
                                .frame(width: 36, height: 36)
                                .overlay(Circle().stroke(Color.dash.gray300.opacity(0.3), lineWidth: 1))
                        }
                    }
                    .disabled(viewModel.isDiscovering || viewModel.isRefreshing)
                    .accessibilityLabel(String(localized: "Find identities",
                        comment: "Identities: VoiceOver label of the button that searches the network for this wallet's identities. A verb phrase."))
    
                    Button(action: { Task { await viewModel.refreshFromNetwork() } }) {
                        if viewModel.isRefreshing {
                            SwiftUI.ProgressView()
                                .frame(width: 36, height: 36)
                        } else {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 16, weight: .medium))
                                .foregroundColor(Color.dash.primaryText)
                                .frame(width: 36, height: 36)
                                .overlay(Circle().stroke(Color.dash.gray300.opacity(0.3), lineWidth: 1))
                        }
                    }
                    .disabled(viewModel.isRefreshing || viewModel.isDiscovering)
                    .accessibilityLabel(String(localized: "Refresh", comment: "Menu › Identities: VoiceOver label of the button that reloads the identities. A verb."))
                }
            })

            HStack {
                Text(String(localized: "Identities", comment: "Identities: screen title; the screen lists the Dash Platform identities of this device's wallets. A noun, plural."))
                    .font(.title)
                    .fontWeight(.bold)
                    .foregroundColor(.dash.primaryText)
                Spacer()
            }
            .padding(.horizontal, 20)
            .padding(.top, 30)
            .padding(.bottom, 10)
        }
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Spacer(minLength: 40)
            Image(systemName: "person.crop.circle.badge.plus")
                .font(.system(size: 40))
                .foregroundColor(.dash.secondaryText)

            Text(String(localized: "No Identities", comment: "Identities: title of the empty state when this device has no Dash Platform identity."))
                .font(.headline)
                .foregroundColor(.dash.primaryText)

            Text(String(
                localized: "Your Dash Platform identity appears here once you register a username.",
                comment: "Identities: text of the empty state under No Identities. A username is registered in the DashPay part of the app."))
                .font(.caption)
                .foregroundColor(.dash.secondaryText)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 40)

            // Restored/imported wallet: the identity may already exist on
            // Platform even though this device has never seen it.
            Button(action: { Task { await viewModel.discoverIdentities() } }) {
                HStack(spacing: 6) {
                    if viewModel.isDiscovering {
                        SwiftUI.ProgressView()
                    } else {
                        Image(systemName: "person.crop.circle.badge.questionmark")
                    }
                    Text(String(localized: "Find identities",
                        comment: "Identities: button on the empty screen that searches the network for this wallet's identities. A verb phrase."))
                }
                .font(.system(size: 15, weight: .semibold))
                .foregroundColor(.dash.blue)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(Color.dash.blue.opacity(0.1))
                .clipShape(Capsule())
            }
            .disabled(viewModel.isDiscovering)
            .padding(.top, 8)
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }
}

// MARK: - Row

private struct IdentityRowView: View {
    let row: IdentityRowModel

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 4) {
                    Text(row.title)
                        .font(.system(size: 16, weight: .medium))
                        .foregroundColor(row.hasName ? .dash.blue : .dash.primaryText)
                        .lineLimit(1)
                    if row.isMainName {
                        Image(systemName: "star.fill")
                            .font(.caption)
                            .foregroundColor(.yellow)
                    }
                    if row.isMainIdentity {
                        IdentityBadge(
                            text: String(localized: "Main", comment: "Identities — the wallet's main identity"),
                            icon: "checkmark.seal.fill",
                            color: .dash.blue)
                    }
                }
                if let subtitle = row.subtitle {
                    Text(subtitle)
                        .font(.system(size: 13))
                        .foregroundColor(.dash.secondaryText)
                        .lineLimit(1)
                }
                Text(row.idBase58)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundColor(.dash.secondaryText)
                    .lineLimit(1)
                    .truncationMode(.middle)

                badges
            }
            Spacer(minLength: 8)
            TransferSourceRow.dashBalanceTrailing(row.balanceText)
            Image(systemName: "chevron.right")
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(.dash.secondaryText)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .frame(minHeight: 60)
    }

    @ViewBuilder
    private var badges: some View {
        HStack(spacing: 6) {
            if row.type == .masternode {
                IdentityBadge(
                    text: String(localized: "Masternode",
                        comment: "Name of a node type, shown as a label or badge: a masternode is a server that holds collateral and serves the Dash network. A noun."),
                    icon: "server.rack",
                    color: .purple)
            } else if row.type == .evonode {
                IdentityBadge(
                    text: String(localized: "Evonode",
                        comment: "Name of a node type, on a label or badge: an evonode is a masternode that also runs Dash Platform. A noun, usually kept as Evonode."),
                    icon: "server.rack",
                    color: .indigo)
            }
            // `isLocal` = mine-or-tracked: wallet-derived identities
            // are always local, manual adds too. Badge only the rare
            // incidental rows (observed identities nobody tracks).
            if !row.isLocal {
                IdentityBadge(
                    text: String(localized: "Observed",
                        comment: "Identities: badge on an identity that is only watched, not owned by any wallet on this device. An adjective: watched."),
                    icon: "eye",
                    color: .gray)
            }
            if row.pendingContestedName != nil {
                IdentityBadge(
                    text: String(localized: "Voting", comment: "Identities: status badge, a noun: masternode owners are voting on who gets this requested username."),
                    icon: "clock",
                    color: .orange)
            }
        }
    }
}

/// Compact colored capsule badge — same affordance as the example app's
/// identity row badges.
private struct IdentityBadge: View {
    let text: String
    let icon: String
    let color: Color

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: icon)
            Text(text)
        }
        .font(.caption2)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(color.opacity(0.15))
        .foregroundColor(color)
        .cornerRadius(4)
    }
}

// MARK: - Detail page

/// Full identity detail page (pushed, not a sheet): copyable id,
/// balance, type, network status, owning wallet, key count, every owned
/// DPNS name — and the main-identity control. The main identity is the
/// one every DashPay surface keys on (username, avatar, contacts).
struct IdentityDetailScreen: View {
    let row: IdentityRowModel
    /// Weak: this page sits in `vc`'s own stack.
    private weak var vc: UINavigationController?
    @ObservedObject private var viewModel: IdentitiesViewModel

    @State private var copied = false
    /// Local main-state so the page reflects the change immediately;
    /// seeded from the row, flipped on a successful set-main.
    @State private var isMain: Bool
    @State private var confirmSetMain = false

    init(row: IdentityRowModel, vc: UINavigationController?, viewModel: IdentitiesViewModel) {
        self.row = row
        self.vc = vc
        self.viewModel = viewModel
        _isMain = State(initialValue: row.isMainIdentity)
    }

    /// Only identities of the active wallet can become main — the pick
    /// re-keys the live DashPay surfaces, which follow the active wallet.
    private var canBecomeMain: Bool {
        !isMain && row.walletId != nil
            && row.walletId == SwiftDashSDKHost.shared.wallet?.walletId
    }

    /// Live projection of this identity from the shared view model —
    /// `row` is the push-time capture, so name-pick changes (which
    /// reload the view model) re-render through this instead.
    private var currentRow: IdentityRowModel {
        viewModel.rows.first(where: { $0.identityId == row.identityId }) ?? row
    }

    var body: some View {
        ZStack {
            Color.dash.primaryBackground.ignoresSafeArea()

            VStack(alignment: .leading, spacing: 0) {
                pageHeader

                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        idCard
                        infoCard
                        if row.pendingContestedName != nil {
                            pendingNameCard
                        }
                        if !currentRow.dpnsNames.isEmpty || isMain {
                            namesCard
                        }
                        mainIdentityCard
                    }
                    .padding(20)
                }
            }
        }
        .navigationBarHidden(true)
        // Re-read on every appearance, not just the first: the username
        // marketplace is pushed onto the same stack, and a name registered or
        // bought there changes `currentRow`. Doing it here rather than in the
        // marketplace's back action also covers the UIKit bar button and the
        // swipe-back gesture.
        .onAppear { viewModel.reload() }
        .alert(
            String(localized: "Set as Main Identity", comment: "Identities › identity details: title of the alert that asks to confirm making this identity the main one."),
            isPresented: $confirmSetMain
        ) {
            Button(String(localized: "Cancel", comment: "Button, a verb: cancel the action and close the alert, sheet or screen."), role: .cancel) {}
            Button(String(localized: "Set as Main",
                comment: "Identities › Set as Main Identity alert: button that confirms making this identity the main one. Keep it short.")) {
                viewModel.setMainIdentity(row)
                if viewModel.errorMessage == nil {
                    isMain = true
                }
            }
        } message: {
            Text(String(
                localized: "Your username, profile, and contacts will follow this identity.",
                comment: "Identities › Set as Main Identity alert: message; after the change, the app uses this identity's username, profile and contacts."))
        }
        .alert(
            String(localized: "Error", comment: "Title of an error alert. Noun."),
            isPresented: Binding(
                get: { viewModel.errorMessage != nil },
                set: { if !$0 { viewModel.errorMessage = nil } })
        ) {
            Button(String(localized: "OK", comment: "Button that closes an alert or message after the user has read it."), role: .cancel) {}
        } message: {
            Text(viewModel.errorMessage ?? "")
        }
    }

    private var pageHeader: some View {
        VStack(alignment: .leading, spacing: 0) {
            DashUIKit.NavigationBar(leading: {
                DashUIKit.NavigationBarElement.back.button { vc?.popViewController(animated: true) }
            })

            HStack(spacing: 6) {
                Text(currentRow.title)
                    .font(.title)
                    .fontWeight(.bold)
                    .foregroundColor(.dash.primaryText)
                    .lineLimit(1)
                if isMain {
                    Image(systemName: "checkmark.seal.fill")
                        .font(.system(size: 20))
                        .foregroundColor(.dash.blue)
                }
                Spacer()
            }
            .padding(.horizontal, 20)
            .padding(.top, 20)
            .padding(.bottom, 6)
        }
    }

    /// Main-identity control: a checked state when this IS the main,
    /// a Set button when it can become it, and an explanatory line when
    /// it can't (other wallet's identity).
    private var mainIdentityCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            if isMain {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.seal.fill")
                        .foregroundColor(.dash.blue)
                    Text(String(localized: "This is your main identity",
                        comment: "Identities › identity details: note shown when this identity is the main one, the one the username and profile use."))
                        .font(.system(size: 15, weight: .medium))
                        .foregroundColor(.dash.primaryText)
                }
                Text(
                    row.pendingContestedName == nil
                        ? String(
                            localized: "Your username, profile, and contacts follow this identity.",
                            comment: "Identities › identity details: text under This is your main identity; the app uses its username, profile and contacts.")
                        : String(
                            localized: "This identity is being used for your pending username request.",
                            comment: "Identities › identity details: text under This is your main identity while a requested username is still being voted on.")
                )
                    .font(.system(size: 13))
                    .foregroundColor(.dash.secondaryText)
            } else if canBecomeMain {
                Button(action: { confirmSetMain = true }) {
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark.seal")
                        Text(String(localized: "Set as Main Identity",
                            comment: "Identities › identity details: button that makes this identity the main one, the one the username and profile use."))
                    }
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(Color.dash.whiteText)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
                    .background(Color.dash.blue)
                    .cornerRadius(12)
                }
            } else {
                Text(String(
                    localized: "The main identity can only be chosen from the active wallet",
                    comment: "Identities › identity details: note or error shown for an identity of another wallet; only the active wallet's identity can become the main one."))
                    .font(.system(size: 13))
                    .foregroundColor(.dash.secondaryText)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(Color.dash.secondaryBackground)
        .cornerRadius(12)
    }

    private var idCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(String(localized: "Identity ID",
                comment: "Settings › Security › Wallets › Identities: label above the identity ID, a long code. Identity = the user's account on Dash Platform."))
                .font(.caption)
                .foregroundColor(.dash.secondaryText)
            Text(row.idBase58)
                .font(.system(.footnote, design: .monospaced))
                .foregroundColor(.dash.primaryText)
                .textSelection(.enabled)

            Button(action: copyId) {
                HStack(spacing: 6) {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    Text(copied
                        ? String(localized: "Copied",
                            comment: "Shown after something is copied to the clipboard. A past participle: it has been copied.")
                        : String(localized: "Copy", comment: "Menu › Identities › identity details: button, a verb: copy the identity ID. Keep it short."))
                }
                .font(.system(size: 14, weight: .medium))
                .foregroundColor(.dash.blue)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(Color.dash.secondaryBackground)
        .cornerRadius(12)
    }

    private var infoCard: some View {
        VStack(spacing: 0) {
            detailRow(
                label: String(localized: "Balance", comment: "Menu › Identities › identity details: row title, a noun: the identity's Dash Platform balance."),
                value: row.balanceDetailText)
            divider
            detailRow(
                label: String(localized: "Type", comment: "Identities › identity details: row title; the value is the kind of identity (User, Masternode or Evonode). A noun."),
                value: typeName)
            // A Status row only for the rare incidental case — every
            // wallet identity is local, so an always-on "Local" row
            // would be noise; the Wallet row below already names the
            // owner when there is one.
            if !row.isLocal {
                divider
                detailRow(
                    label: String(localized: "Status", comment: "Settings › Security › Wallets › Identities: row title, a noun: the identity's state (e.g. Observed)."),
                    value: String(localized: "Observed",
                        comment: "Identities › identity details: value of the Status row for an identity that is only watched, not owned by this device. An adjective."))
            }
            if let walletName = row.walletName {
                divider
                detailRow(
                    label: String(localized: "Wallet",
                        comment: "Menu › Identities › identity details: row title, a noun: the wallet the identity belongs to; the value is the wallet's name."),
                    value: walletName)
            }
            divider
            detailRow(
                label: String(localized: "Identity index",
                    comment: "Identities › identity details: row title; the value is the identity's number in the wallet (e.g. #0). A noun."),
                value: "#\(row.identityIndex)")
            divider
            Button(action: showPublicKeys) {
                HStack {
                    Text(String(localized: "Public keys", comment: "Identities › identity details: row that opens the list of the identity's public keys. A noun, plural."))
                        .font(.system(size: 14))
                        .foregroundColor(.dash.secondaryText)
                    Spacer()
                    Text(verbatim: "\(currentRow.publicKeys.count.formatted())")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(.dash.primaryText)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(.dash.secondaryText)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(currentRow.publicKeys.isEmpty)
        }
        .background(Color.dash.secondaryBackground)
        .cornerRadius(12)
    }

    /// Push the identity's public-keys page (same push pattern as the
    /// list → detail navigation).
    private func showPublicKeys() {
        let controller = UIHostingController(
            rootView: IdentityPublicKeysScreen(row: row, vc: vc, viewModel: viewModel))
        vc?.pushViewController(controller, animated: true)
    }

    /// Owned DPNS names as a radio-style picker: the checked row is the
    /// name the identity displays everywhere (`mainDpnsName` pick, with
    /// the same fallback the row title uses); tapping another row
    /// persists it via `IdentitiesViewModel.setMainName`.
    private var namesCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(String(localized: "Usernames",
                comment: "More › Identities › identity details: title of the card listing the identity's usernames; the checked one is the name shown to others."))
                .font(.caption)
                .foregroundColor(.dash.secondaryText)
            ForEach(currentRow.dpnsNames, id: \.self) { name in
                let isDisplayed = currentRow.displayedDpnsName.map {
                    DWContestedNameStatusService.labelsMatch(name, $0)
                } ?? false
                Button(action: { viewModel.setMainName(name, for: currentRow) }) {
                    HStack {
                        Text(name)
                            .font(.system(size: 15, weight: .medium))
                            .foregroundColor(.dash.primaryText)
                        Spacer()
                        Image(systemName: isDisplayed ? "checkmark.circle.fill" : "circle")
                            .font(.system(size: 18))
                            .foregroundColor(isDisplayed ? .dash.blue : Color.dash.gray300.opacity(0.6))
                    }
                    .padding(.vertical, 4)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isDisplayed ? [.isSelected] : [])
            }
            if currentRow.dpnsNames.count > 1 {
                Text(String(
                    localized: "Select the username to display for this identity.",
                    comment: "Identities › identity details: hint under the list of this identity's usernames, when it has more than one."))
                    .font(.caption)
                    .foregroundColor(.dash.secondaryText)
            }
            if isMain {
                Divider()
                Button(action: showUsernameMarketplace) {
                    HStack(spacing: 10) {
                        Image(systemName: "plus.circle.fill")
                            .font(.system(size: 18))
                            .foregroundColor(.dash.blue)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(currentRow.dpnsNames.isEmpty
                                ? String(localized: "Get a username", comment: "Username marketplace: identity entry point")
                                : String(localized: "Get another username", comment: "Username marketplace: identity entry point"))
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundColor(.dash.blue)
                            Text(String(
                                localized: "Buy a listed name or register an available one",
                                comment: "Username marketplace: identity entry point subtitle"))
                                .font(.caption)
                                .foregroundColor(.dash.secondaryText)
                        }
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(.dash.secondaryText)
                    }
                    .padding(.vertical, 4)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(Color.dash.secondaryBackground)
        .cornerRadius(12)
    }

    private func showUsernameMarketplace() {
        let controller = UIHostingController(
            rootView: UsernameMarketplaceScreen(vc: vc))
        vc?.pushViewController(controller, animated: true)
    }

    private var pendingNameCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(String(localized: "Username request",
                comment: "Identities › identity details: caption of the card about a requested username that is still waiting for approval. A noun."))
                .font(.caption)
                .foregroundColor(.dash.secondaryText)
            HStack {
                Text(row.pendingContestedName ?? "")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundColor(.dash.primaryText)
                Spacer()
                IdentityBadge(
                    text: String(localized: "Voting", comment: "Identities: status badge, a noun: masternode owners are voting on who gets this requested username."),
                    icon: "clock",
                    color: .orange)
            }
            // A "Voting" badge with no end time leaves the user with nothing
            // to act on. The deadline is known from submission onward — an
            // estimate first, Platform's own `endTime` once it indexes the
            // contest — so show it here too.
            if let endTime = row.pendingVotingEndTime {
                Text(String(localized: "Voting ends around \(DWDateFormatter.sharedInstance.dateAndTime(from: endTime))",
                    comment: "Identities › identity details › Username request card: when the vote on the requested username ends. %@ = an estimated date and time."))
                    .font(.caption)
                    .foregroundColor(.dash.secondaryText)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(Color.dash.secondaryBackground)
        .cornerRadius(12)
    }

    private var typeName: String {
        switch row.type {
        case .user: return String(localized: "User", comment: "Identities: kind of identity of an ordinary user, as opposed to Masternode or Evonode. A noun.")
        case .masternode: return String(localized: "Masternode",
            comment: "Name of a node type, shown as a label or badge: a masternode is a server that holds collateral and serves the Dash network. A noun.")
        case .evonode: return String(localized: "Evonode",
            comment: "Name of a node type, on a label or badge: an evonode is a masternode that also runs Dash Platform. A noun, usually kept as Evonode.")
        }
    }

    private func detailRow(label: String, value: String) -> some View {
        HStack {
            Text(label)
                .font(.system(size: 14))
                .foregroundColor(.dash.secondaryText)
            Spacer()
            Text(value)
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(.dash.primaryText)
                .multilineTextAlignment(.trailing)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    private var divider: some View {
        Rectangle()
            .fill(Color.dash.gray300.opacity(0.3))
            .frame(height: 1)
            .padding(.horizontal, 14)
    }

    private func copyId() {
        UIPasteboard.general.string = row.idBase58
        copied = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            copied = false
        }
    }
}

// MARK: - IdentityPublicKeysScreen

/// The identity's DPP public keys (pushed from the detail's "Public keys"
/// row): one card per key with its id, purpose, security level, key type,
/// state badges, and the copyable key material. Read-only — key management
/// happens on Platform, not here.
struct IdentityPublicKeysScreen: View {
    let row: IdentityRowModel
    /// Weak: this page sits in `vc`'s own stack.
    weak var vc: UINavigationController?
    @ObservedObject var viewModel: IdentitiesViewModel

    /// Key id whose Copy button just fired (transient checkmark).
    @State private var copiedKeyId: Int32?
    /// Drives the refresh button's spinner/disabled state.
    @State private var isReloadingKeys = false

    /// Live projection of this identity from the shared view model —
    /// `row` is the push-time capture; a keys refresh reloads the view
    /// model and re-renders through this (same pattern as the detail).
    private var currentRow: IdentityRowModel {
        viewModel.rows.first(where: { $0.identityId == row.identityId }) ?? row
    }

    /// Refreshing probes the active wallet's DIP-9 tree, so only its own
    /// identities can be reloaded; the affordance hides otherwise. Gated
    /// on the wallet linkage, NOT `isLocal` — persisted rows have been
    /// observed carrying `isLocal == false` for the wallet's own identity.
    private var canRefresh: Bool {
        row.walletId != nil && row.walletId == SwiftDashSDKHost.shared.wallet?.walletId
    }

    private func refreshKeys() async {
        guard !isReloadingKeys else { return }
        isReloadingKeys = true
        defer { isReloadingKeys = false }
        await viewModel.refreshIdentityKeys(for: currentRow)
    }

    var body: some View {
        ZStack {
            Color.dash.primaryBackground.ignoresSafeArea()

            VStack(alignment: .leading, spacing: 0) {
                header

                ScrollView {
                    VStack(spacing: 12) {
                        ForEach(currentRow.publicKeys) { key in
                            keyCard(key)
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 4)
                    .padding(.bottom, 24)
                }
                .refreshable { await refreshKeys() }
            }
        }
        .navigationBarHidden(true)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 0) {
            DashUIKit.NavigationBar(leading: {
                DashUIKit.NavigationBarElement.back.button { vc?.popViewController(animated: true) }
            }, trailing: {
                if canRefresh {
                    Button {
                        Task { await refreshKeys() }
                    } label: {
                        Group {
                            if isReloadingKeys {
                                SwiftUI.ProgressView()
                            } else {
                                Image(systemName: "arrow.clockwise")
                                    .font(.system(size: 16, weight: .medium))
                                    .foregroundColor(Color.dash.primaryText)
                            }
                        }
                        .frame(width: 36, height: 36)
                        .overlay(Circle().stroke(Color.dash.gray300.opacity(0.3), lineWidth: 1))
                    }
                    .disabled(isReloadingKeys)
                    .accessibilityLabel(Text(String(localized: "Refresh keys from Platform", comment: "Identities: re-fetch this identity's public keys")))
                }
            })

            Text(String(localized: "Public keys", comment: "Identities › Public keys: screen title; the screen lists the identity's public keys. A noun, plural."))
                .font(.title)
                .fontWeight(.bold)
                .foregroundColor(.dash.primaryText)
                .padding(.horizontal, 20)
                .padding(.top, 20)

            Text(row.title)
                .font(.system(size: 14))
                .foregroundColor(.dash.secondaryText)
                .padding(.horizontal, 20)
                .padding(.top, 2)
                .padding(.bottom, 12)
        }
    }

    private func keyCard(_ key: IdentityKeyRowModel) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text(String(format: String(localized: "Key #%d",
                    comment: "Identities › Public keys: title of one key's card. %d = the key's number within the identity (e.g. 0, 1, 2)."), key.keyId))
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(.dash.primaryText)
                Spacer()
                if key.isDisabled {
                    IdentityBadge(
                        text: String(localized: "Disabled", comment: "Identities: this identity key was disabled on Platform"),
                        icon: "nosign",
                        color: .red)
                } else if key.readOnly {
                    IdentityBadge(
                        text: String(localized: "Read-only", comment: "Identities: key visible to the wallet but not usable for signing"),
                        icon: "eye",
                        color: .orange)
                }
            }

            VStack(spacing: 0) {
                attributeRow(
                    label: String(localized: "Purpose", comment: "Identities: what a public key is used for"),
                    value: key.purposeText)
                attributeRow(
                    label: String(localized: "Security level", comment: "Identities: DPP security level of a public key"),
                    value: key.securityLevelText)
                attributeRow(
                    label: String(localized: "Type", comment: "Identities › Public keys: row title; the value is the key's cryptographic type (e.g. ECDSA). A noun."),
                    value: key.keyTypeText)
            }

            Text(String(localized: "Key data", comment: "Identities: the public key bytes"))
                .font(.caption)
                .foregroundColor(.dash.secondaryText)
            Text(key.publicKeyHex)
                .font(.system(.footnote, design: .monospaced))
                .foregroundColor(.dash.primaryText)
                .textSelection(.enabled)

            Button {
                copy(key)
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: copiedKeyId == key.keyId ? "checkmark" : "doc.on.doc")
                    Text(copiedKeyId == key.keyId
                        ? String(localized: "Copied",
                            comment: "Shown after something is copied to the clipboard. A past participle: it has been copied.")
                        : String(localized: "Copy",
                            comment: "Menu › Identities › identity details: button under a public key of the identity, a verb: copy the key. Keep it short."))
                }
                .font(.system(size: 14, weight: .medium))
                .foregroundColor(.dash.blue)
            }

            if !key.contractBoundIds.isEmpty {
                Text(key.contractBoundDocumentType == nil
                    ? String(localized: "Bound to contract", comment: "Identities: this key only signs for one data contract")
                    : String(localized: "Bound to contract, document type “\(key.contractBoundDocumentType ?? "")”",
                        comment: "More › Identities › identity keys: this key signs only one document type of one data contract. %@ = the document type's name (e.g. profile)."))
                    .font(.caption)
                    .foregroundColor(.dash.secondaryText)
                ForEach(key.contractBoundIds, id: \.self) { contractId in
                    Text(contractId)
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundColor(.dash.secondaryText)
                        .textSelection(.enabled)
                }
            }

            if let path = key.derivationPath {
                Text(String(localized: "Derivation path", comment: "Identities: BIP-32 style derivation path of this key"))
                    .font(.caption)
                    .foregroundColor(.dash.secondaryText)
                Text(path)
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundColor(.dash.secondaryText)
                    .textSelection(.enabled)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(Color.dash.secondaryBackground)
        .cornerRadius(12)
    }

    private func attributeRow(label: String, value: String) -> some View {
        HStack {
            Text(label)
                .font(.system(size: 14))
                .foregroundColor(.dash.secondaryText)
            Spacer()
            Text(value)
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(.dash.primaryText)
                .multilineTextAlignment(.trailing)
        }
        .padding(.vertical, 6)
    }

    private func copy(_ key: IdentityKeyRowModel) {
        UIPasteboard.general.string = key.publicKeyHex
        copiedKeyId = key.keyId
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            if copiedKeyId == key.keyId { copiedKeyId = nil }
        }
    }
}
