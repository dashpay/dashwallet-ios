//
//  WalletsScreen.swift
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
//  "Wallets" screen (main menu). Lists the on-device SwiftDashSDK wallets
//  for the current network, one marked active. Tapping a wallet opens its
//  per-account breakdown (`WalletAccountsScreen`); switch, rename, recovery
//  phrase preview, and per-wallet remove live in the row's menu. All logic lives in
//  `WalletsViewModel`; this view only renders.
//

import SwiftUI
import DashUIKit
import UIKit

struct WalletsScreen: View {
    /// Weak: this page sits in `vc`'s own stack.
    private weak var vc: UINavigationController?
    private let resetDelegate: ResetDelegate

    @StateObject private var viewModel = WalletsViewModel()
    @StateObject private var recoveryPhraseFlow = RecoveryPhraseFlowViewModel()

    /// The wallet a confirmation/rename/remove flow is currently targeting.
    @State private var pendingSwitch: WalletRow? = nil
    @State private var renameTarget: WalletRow? = nil
    @State private var renameText: String = ""
    @State private var removeTarget: WalletRow? = nil
    /// True while the "Add Wallet" sheet (create / import) is presented.
    @State private var showAddWallet = false

    init(vc: UINavigationController?, wipeDelegate: DWWipeDelegate? = nil) {
        self.vc = vc
        self.resetDelegate = ResetDelegate(onFinish: { [weak vc] in
            vc?.popViewController(animated: true)
        }, wipeDelegate: wipeDelegate)
    }

    var body: some View {
        ZStack {
            Color.dash.primaryBackground.ignoresSafeArea()

            VStack(alignment: .leading, spacing: 0) {
                header

                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(viewModel.rows) { row in
                            WalletRowView(
                                row: row,
                                onSwitch: { pendingSwitch = row },
                                onRename: {
                                    renameText = row.displayName
                                    renameTarget = row
                                },
                                onViewRecoveryPhrase: {
                                    recoveryPhraseFlow.beginWallet(
                                        walletId: row.walletId,
                                        displayName: row.displayName)
                                },
                                onCopySeed: {
                                    #if DEBUG
                                    recoveryPhraseFlow.copyWalletMnemonic(walletId: row.walletId)
                                    #endif
                                },
                                onRemove: { beginRemove(row) })
                                .contentShape(Rectangle())
                                .onTapGesture { showAccounts(row) }
                                .contextMenu {
                                    if !row.isActive {
                                        Button {
                                            pendingSwitch = row
                                        } label: {
                                            Label(String(localized: "Switch to this wallet",
                                                comment: "Wallets › wallet menu: item that makes this the active wallet. A verb phrase."), systemImage: "arrow.left.arrow.right")
                                        }
                                    }
                                    Button {
                                        renameText = row.displayName
                                        renameTarget = row
                                    } label: {
                                        Label(String(localized: "Rename",
                                            comment: "Wallets › a wallet's menu: item that opens the Rename Wallet dialog. A verb."), systemImage: "pencil")
                                    }
                                    Button {
                                        recoveryPhraseFlow.beginWallet(
                                            walletId: row.walletId,
                                            displayName: row.displayName)
                                    } label: {
                                        Label(String(localized: "View Recovery Phrase",
                                            comment: "Wallets › a wallet's menu: item that shows this wallet's recovery phrase after the PIN. A verb phrase."), systemImage: "key")
                                    }
                                    #if DEBUG
                                    Button {
                                        recoveryPhraseFlow.copyWalletMnemonic(walletId: row.walletId)
                                    } label: {
                                        Label("Copy Seed (Debug)" as String, systemImage: "doc.on.doc")
                                    }
                                    #endif
                                    Button(role: .destructive) {
                                        beginRemove(row)
                                    } label: {
                                        Label(String(localized: "Remove",
                                            comment: "Security › Wallets: menu item, a verb, that removes a wallet from this device."), systemImage: "trash")
                                    }
                                }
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

                Spacer(minLength: 0)
            }

            // Switch/remove progress renders in the app-wide lifecycle
            // overlay window (WalletLifecycleOverlayPresenter), which
            // survives the tab rebuild that destroys this screen mid-flow —
            // a screen-local overlay could not.
        }
        .navigationBarHidden(true)
        .onAppear { viewModel.reload() }
        .onReceive(recoveryPhraseFlow.$navigationEvent.compactMap { $0 }) { event in
            handleRecoveryPhraseNavigation(event)
        }
        // Switch confirmation
        .alert(
            String(localized: "Switch Wallet",
                comment: "Switch wallet alert and sheet title, and a Home shortcut label, a verb phrase: open another wallet on this device. Keep it short: 24 characters max."),
            isPresented: Binding(
                get: { pendingSwitch != nil },
                set: { if !$0 { pendingSwitch = nil } })
        ) {
            Button(String(localized: "Cancel", comment: "Button, a verb: cancel the action and close the alert, sheet or screen."), role: .cancel) { pendingSwitch = nil }
            Button(String(localized: "Switch", comment: "Switch wallet confirmation alert: button, a verb: open the selected wallet instead of the current one.")) {
                if let target = pendingSwitch { viewModel.switchWallet(to: target.walletId) }
                pendingSwitch = nil
            }
        } message: {
            Text(String(localized: "Switch to \"\(pendingSwitch?.displayName ?? "")\"? The app will reload with this wallet active.",
                comment: "Security › Wallets: message of the question asked before switching wallets. %@ = the wallet's name."))
        }
        // Rename
        .alert(
            String(localized: "Rename Wallet", comment: "Wallets: title of the dialog that renames a wallet. A verb phrase."),
            isPresented: Binding(
                get: { renameTarget != nil },
                set: { if !$0 { renameTarget = nil } })
        ) {
            TextField(String(localized: "Wallet name",
                comment: "Wallets › Rename Wallet dialog: placeholder of the text field for the wallet's new name."), text: $renameText)
            Button(String(localized: "Cancel", comment: "Button, a verb: cancel the action and close the alert, sheet or screen."), role: .cancel) { renameTarget = nil }
            Button(String(localized: "Save",
                comment: "Wallets › Rename Wallet dialog: button, a verb: save the new wallet name.")) {
                if let target = renameTarget { viewModel.rename(walletId: target.walletId, to: renameText) }
                renameTarget = nil
            }
        } message: {
            Text(String(localized: "Leave the name empty to reset it to the default.",
                comment: "Wallets › Rename Wallet dialog: message; an empty name gives the wallet back its default name."))
        }
        // Add Wallet (create / import)
        .sheet(isPresented: $showAddWallet) {
            AddWalletSheet(
                viewModel: viewModel,
                onFinished: { showAddWallet = false },
                onSwitchToExisting: { walletId in
                    showAddWallet = false
                    viewModel.switchWallet(to: walletId)
                })
                .presentationDragIndicator(.hidden)
        }
        // Remove (recovery-phrase confirmation sheet)
        .sheet(item: $removeTarget) { target in
            RemoveWalletSheet(
                row: target,
                verify: { phrase in viewModel.recoveryPhraseMatches(phrase, walletId: target.walletId) },
                onConfirmed: {
                    removeTarget = nil
                    Task { await viewModel.removeWallet(walletId: target.walletId) }
                },
                onCancel: { removeTarget = nil })
                .presentationDragIndicator(.hidden)
        }
        // Errors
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
        .recoveryPhraseFlowAlert(recoveryPhraseFlow)
    }

    // MARK: - Subviews

    private var header: some View {
        VStack(alignment: .leading, spacing: 0) {
            DashUIKit.NavigationBar(
                leading: {
                    DashUIKit.NavigationBarElement.back.button { vc?.popViewController(animated: true) }
                },
                trailing: {
                    DashUIKit.NavigationBarElement.plus.button { showAddWallet = true }
                        .accessibilityLabel(String(localized: "Add Wallet",
                            comment: "Wallets: VoiceOver label of the plus button that adds another wallet to this device. A verb phrase."))
                })

            HStack {
                Text(String(localized: "Wallets", comment: "Wallets: screen title; the screen lists the wallets stored on this device."))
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

    // MARK: - Accounts

    /// Push the tapped wallet's per-account breakdown.
    private func showAccounts(_ row: WalletRow) {
        let controller = UIHostingController(
            rootView: WalletAccountsScreen(vc: vc, walletId: row.walletId, walletName: row.displayName))
        vc?.pushViewController(controller, animated: true)
    }

    // MARK: - Recovery phrase

    private func handleRecoveryPhraseNavigation(_ event: RecoveryPhraseFlowViewModel.NavigationEvent) {
        switch event.destination {
        case .picker(let options):
            let controller = RecoveryPhraseNavigation.pickerController(
                options: options,
                flowModel: recoveryPhraseFlow,
                onCancel: { [weak vc] in
                    vc?.popViewController(animated: true)
                })
            vc?.pushViewController(controller, animated: true)
        case .phrase(let presentation):
            guard let vc else { break }
            RecoveryPhraseNavigation.showPhrase(
                presentation,
                in: vc,
                delegate: resetDelegate)
        }

        DispatchQueue.main.async {
            recoveryPhraseFlow.consumeNavigationEvent(id: event.id)
        }
    }

    // MARK: - Remove routing

    /// A wallet whose recovery phrase provably covers every stored wallet
    /// (Keychain ground truth) routes to the full reset flow
    /// (`ResetWalletInfoHostingController`); a wallet with siblings on this
    /// network gets the per-wallet recovery-phrase remove sheet. A sole
    /// rendered wallet that can't route to reset — a distinct wallet is
    /// stored for the other network, or the Keychain couldn't be read — is
    /// refused up front with an explanation: the per-wallet sheet would
    /// verify the phrase and then refuse anyway, because removal must leave
    /// a wallet to switch to.
    private func beginRemove(_ row: WalletRow) {
        if viewModel.removalRoutesToFullReset(walletId: row.walletId) {
            let controller = ResetWalletInfoHostingController(wipeDelegate: resetDelegate)
            vc?.pushViewController(controller, animated: true)
        } else if viewModel.rows.contains(where: { $0.walletId != row.walletId }) {
            removeTarget = row
        } else {
            viewModel.errorMessage = String(
                localized: "This is the only wallet on this network, but other wallet data is stored on this device (or the wallet list could not be read), so it can't be removed here. Remove the other wallet first, or add another wallet on this network.",
                comment: "Wallets: error message when the user tries to remove the only wallet of the current network (testnet or mainnet).")
        }
    }
}

// MARK: - Row

private struct WalletRowView: View {
    let row: WalletRow
    let onSwitch: () -> Void
    let onRename: () -> Void
    let onViewRecoveryPhrase: () -> Void
    let onCopySeed: () -> Void
    let onRemove: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(row.displayName)
                    .font(.system(size: 16, weight: .medium))
                    .foregroundColor(.dash.primaryText)
                    .lineLimit(1)
                if let username = row.username {
                    Text(verbatim: "@\(username)")
                        .font(.system(size: 13))
                        .foregroundColor(.dash.blue)
                        .lineLimit(1)
                }
                if let balance = row.balanceText {
                    Text(balance)
                        .font(.system(size: 13))
                        .foregroundColor(.dash.secondaryText)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            if row.isActive {
                Image(systemName: "checkmark")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(.dash.blue)
            }
            // Visible entry point for switch/rename/recovery phrase/remove — the long-press
            // context menu duplicates these but is undiscoverable on its own.
            Menu {
                if !row.isActive {
                    Button {
                        onSwitch()
                    } label: {
                        Label(String(localized: "Switch to this wallet",
                            comment: "Wallets › wallet menu: item that makes this the active wallet. A verb phrase."), systemImage: "arrow.left.arrow.right")
                    }
                }
                Button {
                    onRename()
                } label: {
                    Label(String(localized: "Rename", comment: "Wallets › a wallet's menu: item that opens the Rename Wallet dialog. A verb."), systemImage: "pencil")
                }
                Button {
                    onViewRecoveryPhrase()
                } label: {
                    Label(String(localized: "View Recovery Phrase",
                        comment: "Wallets › a wallet's menu: item that shows this wallet's recovery phrase after the PIN. A verb phrase."), systemImage: "key")
                }
                #if DEBUG
                Button {
                    onCopySeed()
                } label: {
                    Label("Copy Seed (Debug)" as String, systemImage: "doc.on.doc")
                }
                #endif
                Button(role: .destructive) {
                    onRemove()
                } label: {
                    Label(String(localized: "Remove", comment: "Security › Wallets: menu item, a verb, that removes a wallet from this device."), systemImage: "trash")
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(.dash.secondaryText)
                    .frame(width: 32, height: 32)
                    .contentShape(Rectangle())
            }
            Image(systemName: "chevron.right")
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(.dash.secondaryText)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .frame(minHeight: 60)
    }
}

// MARK: - Remove sheet

/// Recovery-phrase remove confirmation. Warns exactly what removal destroys
/// (this device's copy of the wallet; funds recoverable only with the phrase)
/// and requires typing the wallet's own recovery phrase, verified by deriving
/// its walletId from the entered mnemonic (`WalletsViewModel.recoveryPhraseMatches`).
private struct RemoveWalletSheet: View {
    let row: WalletRow
    let verify: (String) -> Bool
    let onConfirmed: () -> Void
    let onCancel: () -> Void

    @State private var phrase: String = ""
    @State private var showMismatch = false
    @State private var scrollPosition = ScrollPosition()
    @FocusState private var isPhraseFocused: Bool

    var body: some View {
        DashUIKit.BottomSheet(
            title: String(localized: "Remove Wallet", comment: "Wallets › Remove Wallet: sheet title; the sheet removes one wallet from this device. A verb phrase."),
            showBackButton: .constant(false),
            onClose: onCancel
        ) {
            ZStack {
                Color.dash.primaryBackground.ignoresSafeArea()
                // The button is below the scrolling text, not over it: the
                // keyboard moves it up and the text above gets shorter.
                VStack(spacing: 0) {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 18) {
                            Text(String(localized: "Remove \"\(row.displayName)\"", comment: "Wallets › Remove Wallet: heading of the sheet. %@ = the wallet's name. A verb phrase: remove this wallet."))
                                .font(.title2).fontWeight(.bold)
                                .foregroundColor(.dash.primaryText)

                            Text(String(
                                localized: "This removes this wallet from this device on every network where it is stored, including its private keys and synced data. Other wallets are not affected. Your funds are NOT deleted — they remain on the Dash network and can only be recovered with this wallet's recovery phrase. If you have not backed up the phrase, you will lose access to these funds.",
                                comment: "Wallets › Remove Wallet: warning about what removing does. NOT is stressed: the funds stay on the network."))
                                .font(.subheadline)
                                .foregroundColor(.dash.secondaryText)

                            Text(String(
                                localized: "Type this wallet's recovery phrase to confirm.",
                                comment: "Wallets › Remove Wallet: instruction above the field where the user types this wallet's recovery phrase."))
                                .font(.system(size: 15, weight: .medium))
                                .foregroundColor(.dash.primaryText)

                            TextEditor(text: $phrase)
                                .frame(minHeight: 100)
                                .padding(8)
                                .background(Color.dash.secondaryBackground)
                                .cornerRadius(10)
                                .autocorrectionDisabled(true)
                                .textInputAutocapitalization(.never)
                                .focused($isPhraseFocused)

                            if showMismatch {
                                Text(String(
                                    localized: "That is not this wallet's recovery phrase.",
                                    comment: "Wallets › Remove Wallet: error under the field when the typed words are not this wallet's recovery phrase."))
                                    .font(.footnote)
                                    .foregroundColor(.dash.red)
                            }
                        }
                        .padding(20)
                    }
                    .scrollPosition($scrollPosition)
                    // The phrase field is last. While it is edited, the end
                    // comes into view when the keyboard opens or the phrase
                    // grows by a line.
                    .onScrollGeometryChange(for: CGFloat.self) {
                        $0.contentSize.height - $0.containerSize.height
                    } action: { old, new in
                        guard isPhraseFocused, new > old else { return }
                        withAnimation { scrollPosition.scrollTo(edge: .bottom) }
                    }
                    removeButton
                }
            }
        }
    }

    private var removeButton: some View {
        Button(action: confirm) {
            Text(String(localized: "Remove Wallet", comment: "Wallets › Remove Wallet: button that removes the wallet after its recovery phrase was typed. A verb phrase."))
                .font(.system(size: 16, weight: .semibold))
                .foregroundColor(Color.dash.whiteText)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 14)
                .background(canConfirm ? Color.dash.red : Color.dash.red.opacity(0.4))
                .cornerRadius(12)
        }
        .disabled(!canConfirm)
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .background(Color.dash.primaryBackground)
    }

    private var canConfirm: Bool {
        !phrase.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func confirm() {
        if verify(phrase) {
            onConfirmed()
        } else {
            showMismatch = true
        }
    }
}

// MARK: - Add Wallet sheet

/// "Add Wallet" flow: a chooser between creating a brand-new wallet (generate a
/// 12- or 24-word phrase, show it, require a written-down confirmation) and importing
/// one from an existing recovery phrase. Both paths add the wallet additively
/// via `WalletsViewModel.addWallet` and switch to it on success. All SDK work
/// (generate / validate / add / switch) lives in the ViewModel; this view only
/// drives the steps and renders (SwiftUI-first guardrail).
private struct AddWalletSheet: View {
    @ObservedObject var viewModel: WalletsViewModel
    let onFinished: () -> Void
    /// Called with an existing wallet's id when the imported phrase is already
    /// on this device and the user chooses to switch to it instead.
    let onSwitchToExisting: (Data) -> Void

    private enum Step: Equatable {
        case chooser
        case create
        case importPhrase
    }

    @State private var step: Step = .chooser

    /// A wallet is being added or switched to: closing, swiping away and
    /// stepping back are all held off until it settles.
    private var isBusy: Bool {
        viewModel.addInProgress || viewModel.switchInProgress
    }

    var body: some View {
        DashUIKit.BottomSheet(
            title: title,
            showBackButton: Binding(
                get: { step != .chooser && !isBusy },
                set: { _ in }),
            onBackButtonPressed: { step = .chooser },
            isDismissalEnabled: Binding(
                get: { !isBusy },
                set: { _ in }),
            isCloseButtonEnabled: !isBusy,
            onClose: onFinished
        ) {
            ZStack {
                Color.dash.primaryBackground.ignoresSafeArea()
                content
            }
        }
    }

    private var title: String {
        switch step {
        case .chooser: return String(localized: "Add Wallet",
            comment: "Wallets › Add Wallet: sheet title, where the user chooses to create a new wallet or import one. A verb phrase.")
        case .create: return String(localized: "New Wallet", comment: "Wallets › Add Wallet: sheet title while a new wallet with a new recovery phrase is created. A noun phrase.")
        case .importPhrase: return String(localized: "Import Wallet",
            comment: "Wallets › Add Wallet: sheet title while a wallet is restored from its recovery phrase. A verb phrase.")
        }
    }

    @ViewBuilder
    private var content: some View {
        switch step {
        case .chooser:
            chooser
        case .create:
            CreateWalletView(
                viewModel: viewModel,
                onFinished: onFinished)
        case .importPhrase:
            ImportWalletView(
                viewModel: viewModel,
                onFinished: onFinished,
                onSwitchToExisting: onSwitchToExisting)
        }
    }

    private var chooser: some View {
        VStack(spacing: 16) {
            Spacer(minLength: 20)
            Text(String(
                localized: "Add another wallet to this device. You can create a brand-new wallet or restore one from its recovery phrase.",
                comment: "Wallets › Add Wallet: description at the top of the sheet, above the two choices."))
                .font(.subheadline)
                .foregroundColor(.dash.secondaryText)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)

            Button(action: { step = .create }) {
                chooserRow(
                    title: String(localized: "Create New Wallet", comment: "Wallets › Add Wallet: title of the choice that creates a brand-new wallet. A verb phrase."),
                    subtitle: String(localized: "Generate a new recovery phrase", comment: "Wallets › Add Wallet: subtitle under Create New Wallet. A verb phrase."),
                    systemImage: "plus.circle")
            }
            Button(action: { step = .importPhrase }) {
                chooserRow(
                    title: String(localized: "Import from Phrase",
                        comment: "Wallets › Add Wallet: title of the choice that restores a wallet from its recovery phrase. A verb phrase."),
                    subtitle: String(localized: "Restore an existing wallet", comment: "Wallets › Add Wallet: subtitle under Import from Phrase. A verb phrase."),
                    systemImage: "square.and.arrow.down")
            }
            Spacer()
        }
        .padding(20)
    }

    private func chooserRow(title: String, subtitle: String, systemImage: String) -> some View {
        HStack(spacing: 14) {
            Image(systemName: systemImage)
                .font(.system(size: 22))
                .foregroundColor(.dash.blue)
                .frame(width: 32)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(.dash.primaryText)
                Text(subtitle)
                    .font(.system(size: 13))
                    .foregroundColor(.dash.secondaryText)
            }
            Spacer()
            Image(systemName: "chevron.right")
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(.dash.secondaryText)
        }
        .padding(16)
        .background(Color.dash.secondaryBackground)
        .cornerRadius(12)
    }
}

// MARK: - Create wallet step

/// Generates a 12- or 24-word phrase (user's pick; switching regenerates), shows
/// it in a grid, and requires an explicit "I've written it down" confirmation
/// before adding the wallet.
private struct CreateWalletView: View {
    @ObservedObject var viewModel: WalletsViewModel
    let onFinished: () -> Void

    @State private var mnemonic: String? = nil
    @State private var confirmedWrittenDown = false
    @State private var phraseLength: RecoveryPhraseLength = .default

    private var words: [String] {
        mnemonic.map { $0.split(separator: " ").map(String.init) } ?? []
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                RecoveryPhraseLengthPicker(selection: $phraseLength)
                    .disabled(viewModel.addInProgress || viewModel.switchInProgress)

                Text(String(localized: "Write down these \(phraseLength.rawValue) words in order and keep them somewhere safe. They are the ONLY way to recover this wallet. Anyone with them can spend your funds.",
                    comment: "Wallets › Add Wallet › New Wallet: instruction above the new recovery phrase. %lld = the number of words (12 or 24). ONLY is stressed."))
                    .font(.subheadline)
                    .foregroundColor(.dash.secondaryText)

                phraseGrid

                Toggle(isOn: $confirmedWrittenDown) {
                    Text(String(localized: "I have written down my recovery phrase.",
                        comment: "Wallets › Add Wallet › New Wallet: text of the switch the user turns on to confirm the phrase was written down."))
                        .font(.system(size: 15))
                        .foregroundColor(.dash.primaryText)
                }
                .disabled(mnemonic == nil || viewModel.addInProgress || viewModel.switchInProgress)

                Button(action: create) {
                    HStack {
                        if viewModel.addInProgress || viewModel.switchInProgress {
                            SwiftUI.ProgressView().tint(Color.dash.whiteText)
                        }
                        Text(String(localized: "Create Wallet",
                            comment: "Wallets › Add Wallet › New Wallet: button that creates the wallet with the shown recovery phrase. A verb phrase."))
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundColor(Color.dash.whiteText)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
                    .background(canCreate ? Color.dash.blue : Color.dash.blue.opacity(0.4))
                    .cornerRadius(12)
                }
                .disabled(!canCreate)
            }
            .padding(20)
        }
        .onAppear {
            if mnemonic == nil { regenerate() }
        }
        .onChange(of: phraseLength) { _, _ in
            // Nothing is persisted until "Create Wallet", so a new length simply
            // means a new phrase — and the written-down confirmation is void.
            regenerate()
        }
    }

    private func regenerate() {
        mnemonic = viewModel.generateMnemonic(length: phraseLength)
        confirmedWrittenDown = false
    }

    private var phraseGrid: some View {
        LazyVGrid(
            columns: [GridItem(.flexible()), GridItem(.flexible())],
            spacing: 10
        ) {
            ForEach(Array(words.enumerated()), id: \.offset) { index, word in
                HStack(spacing: 8) {
                    Text(verbatim: "\((index + 1).formatted())")
                        .font(.system(size: 13, design: .monospaced))
                        .foregroundColor(.dash.secondaryText)
                        .frame(width: 22, alignment: .trailing)
                    Text(word)
                        .font(.system(size: 15, weight: .medium))
                        .foregroundColor(.dash.primaryText)
                    Spacer(minLength: 0)
                }
                .padding(.vertical, 10)
                .padding(.horizontal, 12)
                .background(Color.dash.secondaryBackground)
                .cornerRadius(10)
            }
        }
    }

    private var canCreate: Bool {
        mnemonic != nil && confirmedWrittenDown && !viewModel.addInProgress && !viewModel.switchInProgress
    }

    private func create() {
        guard let mnemonic else { return }
        Task {
            let outcome = await viewModel.addWallet(mnemonic: mnemonic, isImported: false)
            if outcome == .switched { onFinished() }
            // A brand-new phrase can't already exist, and on error the sheet
            // stays open (the ViewModel surfaces the message).
        }
    }
}

// MARK: - Import wallet step

/// Multiline recovery-phrase entry with BIP39 validation. On import, if the
/// derived wallet is already on this device, offers switching to it instead of
/// reporting a fabricated success.
private struct ImportWalletView: View {
    @ObservedObject var viewModel: WalletsViewModel
    let onFinished: () -> Void
    let onSwitchToExisting: (Data) -> Void

    @State private var phrase: String = ""
    @State private var existingWalletId: Data? = nil

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text(String(
                    localized: "Enter the recovery phrase of the wallet you want to add.",
                    comment: "Wallets › Add Wallet › Import Wallet: instruction above the field for the recovery phrase."))
                    .font(.subheadline)
                    .foregroundColor(.dash.secondaryText)

                TextEditor(text: $phrase)
                    .frame(minHeight: 120)
                    .padding(8)
                    .background(Color.dash.secondaryBackground)
                    .cornerRadius(10)
                    .autocorrectionDisabled(true)
                    .textInputAutocapitalization(.never)
                    .disabled(viewModel.addInProgress || viewModel.switchInProgress)

                if let existingWalletId {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(String(
                            localized: "This wallet is already on this device.",
                            comment: "Wallets › Add Wallet › Import Wallet: note when the entered recovery phrase belongs to a wallet already on this device."))
                            .font(.footnote)
                            .foregroundColor(.dash.secondaryText)
                        Button(String(localized: "Switch to it",
                            comment: "Wallets › Add Wallet › Import Wallet: button under This wallet is already on this device; switches to that wallet. A verb phrase.")) {
                            onSwitchToExisting(existingWalletId)
                        }
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(.dash.blue)
                    }
                }

                Button(action: importWallet) {
                    HStack {
                        if viewModel.addInProgress || viewModel.switchInProgress {
                            SwiftUI.ProgressView().tint(Color.dash.whiteText)
                        }
                        Text(String(localized: "Import Wallet",
                            comment: "Wallets › Add Wallet › Import Wallet: button that restores the wallet from the entered recovery phrase. A verb phrase."))
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundColor(Color.dash.whiteText)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
                    .background(canImport ? Color.dash.blue : Color.dash.blue.opacity(0.4))
                    .cornerRadius(12)
                }
                .disabled(!canImport)
            }
            .padding(20)
        }
    }

    private var canImport: Bool {
        viewModel.isValidMnemonic(phrase) && !viewModel.addInProgress && !viewModel.switchInProgress
    }

    private func importWallet() {
        existingWalletId = nil
        Task {
            let outcome = await viewModel.addWallet(mnemonic: phrase, isImported: true)
            switch outcome {
            case .switched:
                onFinished()
            case .alreadyOnDevice(let walletId):
                existingWalletId = walletId
            case .none:
                break // error surfaced by the ViewModel; sheet stays open
            }
        }
    }
}

// MARK: - Reset flow delegate

extension WalletsScreen {
    /// Bridges the last-wallet full reset flow (`ResetWalletInfoHostingController`).
    /// A completed wipe invalidates the entire main UI: route to the app-level
    /// DWWipeDelegate chain (MainTabbar → root VC), which transitions to
    /// onboarding and drops the whole main stack. Popping back to this screen
    /// is only the fallback when no chain was provided.
    final class ResetDelegate: NSObject, DWSecureWalletDelegate, DWWipeDelegate {
        private let onFinish: () -> Void
        private weak var wipeDelegate: DWWipeDelegate?

        init(onFinish: @escaping () -> Void, wipeDelegate: DWWipeDelegate? = nil) {
            self.onFinish = onFinish
            self.wipeDelegate = wipeDelegate
        }

        func didWipeWallet() {
            if let wipeDelegate {
                wipeDelegate.didWipeWallet()
            } else {
                onFinish()
            }
        }

        func secureWalletRoutineDidVerify(_ controller: UIViewController) { }
        func secureWalletRoutineDidFinish(_ controller: VerifiedSuccessfullyViewController) { }
        func secureWalletRoutineDidCancel(_ controller: UIViewController) { onFinish() }
    }
}
