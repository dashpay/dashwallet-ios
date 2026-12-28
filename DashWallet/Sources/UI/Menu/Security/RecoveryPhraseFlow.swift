//
//  RecoveryPhraseFlow.swift
//  DashWallet
//
//  Copyright © 2026 Dash Core Group. All rights reserved.
//
//  Licensed under the MIT License (the "License");
//  you may not use this file except in compliance with the License.
//  You may obtain a copy of the License at
//
//  http://www.apache.org/licenses/LICENSE-2.0
//
//  Unless required by applicable law or agreed to in writing, software
//  distributed under the License is distributed on an "AS IS" BASIS,
//  WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
//  See the License for the specific language governing permissions and
//  limitations under the License.
//

import Combine
import DashUIKit
import Foundation
import SwiftDashSDK
import SwiftUI
import UIKit

enum RecoveryPhraseWalletNetwork: Int, CaseIterable, Hashable {
    case mainnet
    case testnet
    case devnet
    case local

    init?(sdkNetwork: Network) {
        switch sdkNetwork {
        case .mainnet: self = .mainnet
        case .testnet: self = .testnet
        case .devnet: self = .devnet
        case .regtest: self = .local
        }
    }

    init?(environmentKind: WalletEnvironment.NetworkKind) {
        switch environmentKind {
        case .mainnet: self = .mainnet
        case .testnet: self = .testnet
        case .devnet: self = .devnet
        case .local: self = .local
        }
    }

    var environmentKind: WalletEnvironment.NetworkKind {
        switch self {
        case .mainnet: return .mainnet
        case .testnet: return .testnet
        case .devnet: return .devnet
        case .local: return .local
        }
    }

    var displayName: String { WalletEnvironment.displayName(of: environmentKind) }
}

struct RecoveryPhraseWalletDescriptor: Identifiable, Equatable {
    /// Mainnet-derived wallet id. It is stable when the same seed later gains
    /// or loses a mirrored testnet Keychain entry.
    let id: Data
    /// Exact Keychain key used for the final read. The reveal path never
    /// substitutes the active, first, or sole wallet id.
    let sourceWalletId: Data
    let displayName: String
    let networks: [RecoveryPhraseWalletNetwork]
    let isActive: Bool

    var shortIdentifier: String {
        id.prefix(4).map { String(format: "%02x", $0) }.joined()
    }

    var networkText: String {
        networks.map(\.displayName).joined(separator: ", ")
    }

    var detailsText: String {
        "\(networkText) • \(shortIdentifier)…"
    }

    var contextLabel: String {
        "\(displayName) • \(networkText)"
    }
}

enum RecoveryPhraseRoute: Equatable {
    case direct(RecoveryPhraseWalletDescriptor)
    case choose([RecoveryPhraseWalletDescriptor])
    case unavailable
}

struct RecoveryPhraseInventoryEntry: Equatable {
    let walletId: Data
    let canonicalWalletId: Data
    let normalizedMnemonic: String
    let network: RecoveryPhraseWalletNetwork
}

enum RecoveryPhraseInventoryError: Error {
    case noRecoveryPhrase
    case noReadableRecoveryPhrase
    case invalidMnemonic
    case unsupportedWalletNetwork
    case walletChanged
}

enum RecoveryPhraseInventory {
    struct ReadableEntries {
        let entries: [RecoveryPhraseInventoryEntry]
        let skippedWalletIds: [Data]
        /// Why each skipped entry was unreadable, in the same order.
        let skippedErrors: [Error]
    }

    struct MnemonicMaterial {
        let mnemonic: String
        let canonicalWalletId: Data
        let network: RecoveryPhraseWalletNetwork
    }

    private static let logger = AppLogger(category: "recovery-phrase-inventory")

    @MainActor
    static func load() throws -> [RecoveryPhraseWalletDescriptor] {
        let walletIds = try WalletStorage().listWalletIdsWithMnemonic()
        let result = try collectReadableEntries(walletIds: walletIds) { walletId in
            let mnemonic = try SwiftDashSDKHost.strictlyPersistedMnemonic(for: walletId)
            return try classify((walletId: walletId, mnemonic: mnemonic))
        }
        let entries = selectableEntries(result.entries)
        let displayNames = Dictionary(uniqueKeysWithValues: entries.map {
            ($0.walletId, WalletsViewModel.displayName(for: $0.walletId))
        })
        let activeWalletIds: [RecoveryPhraseWalletNetwork: Data] = Dictionary(
            uniqueKeysWithValues: RecoveryPhraseWalletNetwork.allCases.compactMap { network in
                WalletEnvironment.activeWalletId(for: network.environmentKind).map { (network, $0) }
            })

        return try makeDescriptors(
            entries: entries,
            currentNetwork: RecoveryPhraseWalletNetwork(environmentKind: WalletEnvironment.networkKind),
            activeWalletIds: activeWalletIds,
            displayNames: displayNames)
    }

    /// Best-effort collection for the non-destructive recovery-phrase list.
    /// Enumeration itself remains strict, while an unreadable or malformed
    /// neighboring entry cannot hide every otherwise valid recovery phrase.
    static func collectReadableEntries(
        walletIds: [Data],
        loadEntry: (Data) throws -> RecoveryPhraseInventoryEntry
    ) throws -> ReadableEntries {
        var entries: [RecoveryPhraseInventoryEntry] = []
        var skippedWalletIds: [Data] = []
        var skippedErrors: [Error] = []
        for walletId in walletIds {
            do {
                entries.append(try loadEntry(walletId))
            } catch {
                skippedWalletIds.append(walletId)
                skippedErrors.append(error)
            }
        }

        // Written before the guard: when none is readable, the generic error
        // the screen ends with carries none of these.
        if !skippedWalletIds.isEmpty {
            let labels = skippedWalletIds.map {
                $0.prefix(4).map { String(format: "%02x", $0) }.joined()
            }.joined(separator: ",")
            let reasons = skippedErrors.map(AppLogMessage.errorSummary).joined(separator: "; ")
            logger.error(
                """
                Skipping \(skippedWalletIds.count, privacy: .public) unreadable recovery-phrase \
                entry/entries ids=\(labels, privacy: .public) errors=\(reasons, privacy: .public)
                """)
        }

        guard walletIds.isEmpty || !entries.isEmpty else {
            throw RecoveryPhraseInventoryError.noReadableRecoveryPhrase
        }
        return ReadableEntries(
            entries: entries,
            skippedWalletIds: skippedWalletIds,
            skippedErrors: skippedErrors)
    }

    /// The entries this build can actually act on.
    ///
    /// Enumeration classifies every Keychain entry by derived wallet id,
    /// independent of what the build can select, so a devnet-scoped entry
    /// resolves to `.devnet` even where devnet does not exist (and a local one
    /// to `.local`). Left unfiltered,
    /// a shipping build would label a picker row `Mainnet, Devnet`, and a
    /// devnet-only phrase would get a revealable row of its own — material
    /// `networkKind`, `switchToNetwork(_:)` and `hasWallet` deliberately hide
    /// everywhere else. The precondition is the one the rest of the devnet work
    /// already treats as real: an internal build replaced in place by a
    /// shipping one.
    ///
    /// The availabilities are injected so the rule is testable in every build
    /// shape.
    static func selectableEntries(
        _ entries: [RecoveryPhraseInventoryEntry],
        devnetAvailable: Bool = WalletEnvironment.isDevnetAvailable,
        localAvailable: Bool = WalletEnvironment.isLocalAvailable
    ) -> [RecoveryPhraseInventoryEntry] {
        entries.filter {
            WalletEnvironment.isSelectable(
                $0.network.environmentKind,
                devnetAvailable: devnetAvailable,
                localAvailable: localAvailable)
        }
    }

    static func route(for descriptors: [RecoveryPhraseWalletDescriptor]) -> RecoveryPhraseRoute {
        switch descriptors.count {
        case 0: return .unavailable
        case 1: return .direct(descriptors[0])
        default: return .choose(descriptors)
        }
    }

    static func mnemonic(for walletId: Data) throws -> MnemonicMaterial {
        let mnemonic = try SwiftDashSDKHost.strictlyPersistedMnemonic(for: walletId)
        let entry = try classify((walletId: walletId, mnemonic: mnemonic))
        // The reveal is reachable by wallet id as well as through a descriptor
        // (`RecoveryPhraseFlowModel.loadWallet`), so the same rule has to hold
        // here — filtering the inventory alone would leave that entry point open.
        guard !selectableEntries([entry]).isEmpty else {
            throw RecoveryPhraseInventoryError.unsupportedWalletNetwork
        }
        return MnemonicMaterial(
            mnemonic: entry.normalizedMnemonic,
            canonicalWalletId: entry.canonicalWalletId,
            network: entry.network)
    }

    static func makeDescriptors(
        entries: [RecoveryPhraseInventoryEntry],
        currentNetwork: RecoveryPhraseWalletNetwork?,
        activeWalletIds: [RecoveryPhraseWalletNetwork: Data],
        displayNames: [Data: String]
    ) throws -> [RecoveryPhraseWalletDescriptor] {
        guard !entries.isEmpty else { return [] }

        let groups = Dictionary(grouping: entries, by: \.canonicalWalletId)
        let descriptors = try groups.map { canonicalWalletId, group -> RecoveryPhraseWalletDescriptor in
            guard let firstMnemonic = group.first?.normalizedMnemonic,
                  group.allSatisfy({ $0.normalizedMnemonic == firstMnemonic }) else {
                throw RecoveryPhraseInventoryError.walletChanged
            }

            let sortedEntries = group.sorted { lhs, rhs in
                if lhs.network != rhs.network {
                    return lhs.network.rawValue < rhs.network.rawValue
                }
                return lhs.walletId.lexicographicallyPrecedes(rhs.walletId)
            }
            let source = currentNetwork.flatMap { current in
                sortedEntries.first(where: { $0.network == current })
            } ?? sortedEntries[0]
            let displayName = displayNames[source.walletId]
                ?? sortedEntries.compactMap { displayNames[$0.walletId] }.first
                ?? WalletsViewModel.fallbackName(for: source.walletId)
            let networks = Array(Set(group.map(\.network))).sorted { $0.rawValue < $1.rawValue }
            let isActive = currentNetwork.map { current in
                guard let activeWalletId = activeWalletIds[current] else { return false }
                return group.contains {
                    $0.network == current && $0.walletId == activeWalletId
                }
            } ?? false

            return RecoveryPhraseWalletDescriptor(
                id: canonicalWalletId,
                sourceWalletId: source.walletId,
                displayName: displayName,
                networks: networks,
                isActive: isActive)
        }

        return descriptors.sorted { lhs, rhs in
            if lhs.isActive != rhs.isActive { return lhs.isActive }
            let nameOrder = lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName)
            if nameOrder != .orderedSame { return nameOrder == .orderedAscending }
            return lhs.id.lexicographicallyPrecedes(rhs.id)
        }
    }

    private static func classify(
        _ entry: (walletId: Data, mnemonic: String)
    ) throws -> RecoveryPhraseInventoryEntry {
        let mnemonic = Mnemonic.normalizePhrase(entry.mnemonic)
        guard Mnemonic.validate(mnemonic) else {
            throw RecoveryPhraseInventoryError.invalidMnemonic
        }
        let resolution = try SwiftDashSDKStoredWalletNetworkResolver.resolve(
            walletId: entry.walletId,
            mnemonic: mnemonic)
        guard let network = RecoveryPhraseWalletNetwork(sdkNetwork: resolution.network) else {
            throw RecoveryPhraseInventoryError.unsupportedWalletNetwork
        }
        return RecoveryPhraseInventoryEntry(
            walletId: entry.walletId,
            canonicalWalletId: resolution.canonicalMainnetWalletId,
            normalizedMnemonic: mnemonic,
            network: network)
    }
}

struct RecoveryPhrasePresentation {
    let mnemonic: String
    let contextLabel: String?
}

@MainActor
final class RecoveryPhraseFlowViewModel: ObservableObject {
    enum Destination {
        case picker([RecoveryPhraseWalletDescriptor])
        case phrase(RecoveryPhrasePresentation)
    }

    struct NavigationEvent: Identifiable {
        let id = UUID()
        let destination: Destination
    }

    struct AlertState: Identifiable {
        let id = UUID()
        let title: String
        let message: String
    }

    private enum RetryRequest {
        case global
        case wallet(walletId: Data, displayName: String)
        #if DEBUG
        case copy(walletId: Data)
        #endif
    }

    private static let logger = AppLogger(category: "recovery-phrase-flow")

    @Published private(set) var navigationEvent: NavigationEvent?
    @Published private(set) var alertState: AlertState?
    @Published private(set) var pickerAlertState: AlertState?
    @Published private(set) var isBusy = false

    private var retryRequest: RetryRequest?
    private var pickerRetryDescriptor: RecoveryPhraseWalletDescriptor?
    /// Bumped by `invalidatePendingAuthentication`; an authentication that
    /// started under an older value is discarded when it resolves, so the
    /// phrase is never read or shown for a request the host has withdrawn.
    private var authenticationGeneration: UInt64 = 0

    /// The PIN gate run before any keychain read. Hosts inside a `.normal`
    /// window keep the default; the wallet-open failure overlay injects a
    /// gate that hides its own window for the prompt's duration.
    typealias Authenticator = @MainActor () async -> AuthenticationGate.Outcome

    private let runAuthentication: Authenticator

    init(authenticate: @escaping Authenticator = { await AuthenticationGate.authenticate(biometric: false) }) {
        runAuthentication = authenticate
    }

    func beginGlobal() {
        authenticate(for: .global) { [weak self] in
            self?.loadGlobalRoute()
        }
    }

    func beginWallet(walletId: Data, displayName: String) {
        let request = RetryRequest.wallet(walletId: walletId, displayName: displayName)
        authenticate(for: request) { [weak self] in
            self?.loadWallet(walletId: walletId, displayName: displayName)
        }
    }

    #if DEBUG
    func copyWalletMnemonic(walletId: Data) {
        guard !isBusy else { return }
        isBusy = true
        defer { isBusy = false }

        do {
            let material = try RecoveryPhraseInventory.mnemonic(for: walletId)
            UIPasteboard.general.string = material.mnemonic
        } catch {
            showReadError(error, retry: .copy(walletId: walletId))
        }
    }
    #endif

    func select(_ descriptor: RecoveryPhraseWalletDescriptor) {
        guard !isBusy else { return }
        isBusy = true
        defer { isBusy = false }

        do {
            let material = try RecoveryPhraseInventory.mnemonic(for: descriptor.sourceWalletId)
            guard material.canonicalWalletId == descriptor.id else {
                throw RecoveryPhraseInventoryError.walletChanged
            }
            emit(.phrase(RecoveryPhrasePresentation(
                mnemonic: material.mnemonic,
                contextLabel: descriptor.contextLabel)))
        } catch {
            Self.logger.error("Selected recovery phrase read failed: \(error)")
            pickerRetryDescriptor = descriptor
            pickerAlertState = Self.readErrorAlert(for: error)
        }
    }

    func consumeNavigationEvent(id: UUID) {
        guard navigationEvent?.id == id else { return }
        navigationEvent = nil
    }

    func dismissAlert() {
        alertState = nil
        retryRequest = nil
    }

    func dismissPickerAlert() {
        pickerAlertState = nil
        pickerRetryDescriptor = nil
    }

    func retryPickerSelection() {
        let descriptor = pickerRetryDescriptor
        pickerAlertState = nil
        pickerRetryDescriptor = nil
        if let descriptor {
            select(descriptor)
        }
    }

    /// Withdraw a backup request still awaiting authentication. Hosts call
    /// this when the app resigns active: a PIN verified just before Control
    /// Center or another interruption would otherwise resume after the app
    /// returns and reveal the phrase without a fresh unlock. A later outcome
    /// from that prompt is dropped — no read, no modal, no retry alert.
    func invalidatePendingAuthentication() {
        guard isBusy else { return }
        authenticationGeneration &+= 1
        Self.logger.info("Pending recovery-phrase authentication withdrawn")
    }

    func retry() {
        let request = retryRequest
        alertState = nil
        retryRequest = nil
        switch request {
        case .global:
            beginGlobal()
        case .wallet(let walletId, let displayName):
            beginWallet(walletId: walletId, displayName: displayName)
        #if DEBUG
        case .copy(let walletId):
            copyWalletMnemonic(walletId: walletId)
        #endif
        case .none:
            break
        }
    }

    private func authenticate(for request: RetryRequest, action: @escaping () -> Void) {
        guard !isBusy else { return }
        isBusy = true
        let generation = authenticationGeneration
        Task { @MainActor in
            let outcome = await runAuthentication()
            isBusy = false
            // Resolved after the host withdrew the request: a stale outcome,
            // whatever it says. Checking app activity here would miss an
            // inactive→active transition that completes before the result.
            guard generation == authenticationGeneration else { return }
            switch outcome {
            case .ok:
                action()
            case .cancelled:
                break
            case .failed, .timedOut:
                retryRequest = request
                alertState = AlertState(
                    title: String(localized: "Authentication failed", comment: "Settings › Security › View recovery phrase: alert title when the PIN or biometric check failed."),
                    message: String(localized: "Please try again",
                        comment: "Error description under a failure title (sync failed, authentication failed), asking the user to try again."))
            }
        }
    }

    private func loadGlobalRoute() {
        guard !isBusy else { return }
        isBusy = true
        defer { isBusy = false }

        do {
            switch RecoveryPhraseInventory.route(for: try RecoveryPhraseInventory.load()) {
            case .direct(let descriptor):
                let material = try RecoveryPhraseInventory.mnemonic(for: descriptor.sourceWalletId)
                guard material.canonicalWalletId == descriptor.id else {
                    throw RecoveryPhraseInventoryError.walletChanged
                }
                emit(.phrase(RecoveryPhrasePresentation(
                    mnemonic: material.mnemonic,
                    contextLabel: nil)))
            case .choose(let descriptors):
                emit(.picker(descriptors))
            case .unavailable:
                throw RecoveryPhraseInventoryError.noRecoveryPhrase
            }
        } catch {
            showReadError(error, retry: .global)
        }
    }

    private func loadWallet(walletId: Data, displayName: String) {
        guard !isBusy else { return }
        isBusy = true
        defer { isBusy = false }

        do {
            let material = try RecoveryPhraseInventory.mnemonic(for: walletId)
            let context = "\(displayName) • \(material.network.displayName)"
            emit(.phrase(RecoveryPhrasePresentation(
                mnemonic: material.mnemonic,
                contextLabel: context)))
        } catch {
            showReadError(
                error,
                retry: .wallet(walletId: walletId, displayName: displayName))
        }
    }

    private func emit(_ destination: Destination) {
        navigationEvent = NavigationEvent(destination: destination)
    }

    private func showReadError(_ error: Error, retry: RetryRequest) {
        Self.logger.error("Recovery phrase read failed: \(error)")
        retryRequest = retry
        alertState = Self.readErrorAlert(for: error)
    }

    private static func readErrorAlert(for error: Error) -> AlertState {
        if case RecoveryPhraseInventoryError.noRecoveryPhrase = error {
            return AlertState(
                title: String(localized: "No Recovery Phrase Found", comment: "View Recovery Phrase: title of the alert shown when this device stores no recovery phrase to show."),
                message: String(
                    localized: "No recovery phrase is stored on this device.",
                    comment: "View Recovery Phrase: message of the No Recovery Phrase Found alert."))
        } else {
            return AlertState(
                title: String(localized: "Couldn’t Read Recovery Phrases",
                    comment: "View Recovery Phrase: title of the alert shown when the stored recovery phrases could not be read from the device."),
                message: String(
                    localized: "The recovery phrases stored on this device could not be read. Please try again.",
                    comment: "View Recovery Phrase: message of the alert shown when the stored recovery phrases could not be read from the device."))
        }
    }
}

@MainActor
final class RecoveryPhrasePickerViewModel: ObservableObject {
    let options: [RecoveryPhraseWalletDescriptor]

    private let onSelect: (RecoveryPhraseWalletDescriptor) -> Void
    private let onCancel: () -> Void

    init(
        options: [RecoveryPhraseWalletDescriptor],
        onSelect: @escaping (RecoveryPhraseWalletDescriptor) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.options = options
        self.onSelect = onSelect
        self.onCancel = onCancel
    }

    func select(_ descriptor: RecoveryPhraseWalletDescriptor) {
        onSelect(descriptor)
    }

    func cancel() {
        onCancel()
    }
}

struct RecoveryPhrasePickerScreen: View {
    @ObservedObject private var flowModel: RecoveryPhraseFlowViewModel
    @StateObject private var viewModel: RecoveryPhrasePickerViewModel

    init(
        options: [RecoveryPhraseWalletDescriptor],
        flowModel: RecoveryPhraseFlowViewModel,
        onCancel: @escaping () -> Void
    ) {
        self.flowModel = flowModel
        _viewModel = StateObject(wrappedValue: RecoveryPhrasePickerViewModel(
            options: options,
            onSelect: { [weak flowModel] descriptor in
                flowModel?.select(descriptor)
            },
            onCancel: { [weak flowModel] in
                flowModel?.dismissPickerAlert()
                onCancel()
            }))
    }

    var body: some View {
        ZStack {
            Color.dash.primaryBackground.ignoresSafeArea()

            VStack(alignment: .leading, spacing: 0) {
                DashUIKit.NavigationBar(leading: {
                    DashUIKit.NavigationBarElement.back.button { viewModel.cancel() }
                })

                Text(String(localized: "Choose Wallet",
                    comment: "View Recovery Phrase › Choose Wallet: screen title, shown when this device has several wallets. A verb: choose a wallet."))
                    .font(.title)
                    .fontWeight(.bold)
                    .foregroundColor(.dash.primaryText)
                    .padding(.horizontal, 20)
                    .padding(.top, 30)

                Text(String(
                    localized: "Select the wallet whose recovery phrase you want to view.",
                    comment: "View Recovery Phrase › Choose Wallet: description under the title, above the list of wallets."))
                    .font(.subheadline)
                    .foregroundColor(.dash.secondaryText)
                    .padding(.horizontal, 20)
                    .padding(.top, 8)
                    .padding(.bottom, 20)

                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(viewModel.options) { option in
                            Button {
                                viewModel.select(option)
                            } label: {
                                HStack(spacing: 12) {
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(option.displayName)
                                            .font(.system(size: 16, weight: .medium))
                                            .foregroundColor(.dash.primaryText)
                                            .lineLimit(1)
                                        Text(option.detailsText)
                                            .font(.system(size: 13))
                                            .foregroundColor(.dash.secondaryText)
                                            .lineLimit(1)
                                    }
                                    Spacer(minLength: 8)
                                    if option.isActive {
                                        Image(systemName: "checkmark")
                                            .font(.system(size: 16, weight: .semibold))
                                            .foregroundColor(.dash.blue)
                                    }
                                    Image(systemName: "chevron.right")
                                        .font(.system(size: 14, weight: .semibold))
                                        .foregroundColor(.dash.secondaryText)
                                }
                                .padding(.horizontal, 16)
                                .padding(.vertical, 14)
                                .frame(minHeight: 60)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)

                            if option.id != viewModel.options.last?.id {
                                Divider().padding(.leading, 16)
                            }
                        }
                    }
                    .background(Color.dash.secondaryBackground)
                    .cornerRadius(12)
                    .shadow(color: Color.dash.shadow, radius: 20, x: 0, y: 5)
                    .padding(.horizontal, 20)
                }

                Spacer(minLength: 0)
            }
        }
        .navigationBarHidden(true)
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in
            viewModel.cancel()
        }
        .alert(
            flowModel.pickerAlertState?.title ?? "",
            isPresented: Binding(
                get: { flowModel.pickerAlertState != nil },
                set: { if !$0 { flowModel.dismissPickerAlert() } })
        ) {
            Button(String(localized: "Cancel", comment: "Button, a verb: cancel the action and close the alert, sheet or screen."), role: .cancel) {
                flowModel.dismissPickerAlert()
            }
            Button(String(localized: "Retry", comment: "Button, a verb: try the failed action again.")) {
                flowModel.retryPickerSelection()
            }
        } message: {
            Text(flowModel.pickerAlertState?.message ?? "")
        }
    }
}

@MainActor
enum RecoveryPhraseNavigation {
    static func pickerController(
        options: [RecoveryPhraseWalletDescriptor],
        flowModel: RecoveryPhraseFlowViewModel,
        onCancel: @escaping () -> Void
    ) -> UIViewController {
        let controller = UIHostingController(rootView: RecoveryPhrasePickerScreen(
            options: options,
            flowModel: flowModel,
            onCancel: onCancel))
        controller.hidesBottomBarWhenPushed = true
        return controller
    }

    /// The phrase screen for `presentation`, ready to push or to serve as a
    /// modal root. Done on it calls `delegate.secureWalletRoutineDidCancel`;
    /// the controller never dismisses or pops itself.
    static func phraseController(
        _ presentation: RecoveryPhrasePresentation,
        delegate: DWSecureWalletDelegate?
    ) -> UIViewController {
        let model = DWPreviewSeedPhraseModel(existingSeedPhrase: presentation.mnemonic)
        let controller = DWPreviewSeedPhraseViewController(model: model)
        controller.delegate = delegate
        controller.navigationItem.prompt = presentation.contextLabel
        controller.hidesBottomBarWhenPushed = true
        return controller
    }

    static func showPhrase(
        _ presentation: RecoveryPhrasePresentation,
        in navigationController: UINavigationController,
        delegate: DWSecureWalletDelegate?
    ) {
        let controller = phraseController(presentation, delegate: delegate)

        var controllers = navigationController.viewControllers
        if controllers.last is UIHostingController<RecoveryPhrasePickerScreen> {
            controllers[controllers.count - 1] = controller
            navigationController.setViewControllers(controllers, animated: true)
        } else {
            navigationController.pushViewController(controller, animated: true)
        }
    }
}

/// Hosts the picker / phrase screens in a modal `BaseNavigationController`
/// for a caller without a navigation stack of its own (the wallet-open
/// failure overlay: one hosting controller in its own window). Done on the
/// phrase screen and Back on the picker dismiss the modal; the host calls
/// `dismiss(animated:)` on app resign and when the failure phase ends.
@MainActor
final class RecoveryPhraseModalPresenter: NSObject, DWSecureWalletDelegate {
    private weak var navigationController: UINavigationController?

    /// `true` when the modal goes up, `false` on the next `dismiss(animated:)`
    /// after that (Done, Back, resign, the host's own dismiss) — also when
    /// the modal already went away by another route. The host uses it to
    /// hold automatic wallet preparation while the phrase is on screen.
    var onPresentationChanged: ((Bool) -> Void)?
    private var reportedPresented = false

    private func reportPresentation(_ presented: Bool) {
        guard presented != reportedPresented else { return }
        reportedPresented = presented
        onPresentationChanged?(presented)
    }

    /// Presents `destination` from `anchor`. A `.phrase` arriving while the
    /// picker modal is up replaces the picker in place (the picker's select).
    func show(
        _ destination: RecoveryPhraseFlowViewModel.Destination,
        from anchor: UIViewController,
        flowModel: RecoveryPhraseFlowViewModel
    ) {
        if let navigationController, navigationController.presentingViewController != nil {
            if case .phrase(let presentation) = destination {
                RecoveryPhraseNavigation.showPhrase(presentation, in: navigationController, delegate: self)
            }
            return
        }
        let root: UIViewController
        switch destination {
        case .picker(let options):
            root = RecoveryPhraseNavigation.pickerController(
                options: options,
                flowModel: flowModel,
                onCancel: { [weak self] in self?.dismiss(animated: true) })
        case .phrase(let presentation):
            root = RecoveryPhraseNavigation.phraseController(presentation, delegate: self)
        }
        let navigation = BaseNavigationController(rootViewController: root)
        // Full screen: no interactive sheet dismissal that would bypass this
        // presenter, and the presenting view leaves the hierarchy.
        navigation.modalPresentationStyle = .fullScreen
        // The overlay root is `accessibilityViewIsModal`; VoiceOver must treat
        // the presented screen, not the card beneath, as the modal.
        navigation.view.accessibilityViewIsModal = true
        navigationController = navigation
        anchor.present(navigation, animated: true)
        reportPresentation(true)
    }

    func dismiss(animated: Bool) {
        // Reported even when the modal is already gone (released, or taken
        // down by another route): a host hold must never outlive it.
        defer { reportPresentation(false) }
        guard let navigationController,
              let presenter = navigationController.presentingViewController else {
            self.navigationController = nil
            return
        }
        self.navigationController = nil
        // Addressed to the presenter: `dismiss` on the navigation controller
        // itself would only drop whatever it presented (the screenshot alert).
        presenter.dismiss(animated: animated)
    }

    // The Objective-C protocol's requirements are nonisolated; UIKit calls
    // them on the main thread, and the hop keeps the conformance honest.
    nonisolated func secureWalletRoutineDidCancel(_ controller: UIViewController) {
        Task { @MainActor in self.dismiss(animated: true) }
    }

    nonisolated func secureWalletRoutineDidVerify(_ controller: UIViewController) { }

    nonisolated func secureWalletRoutineDidFinish(_ controller: VerifiedSuccessfullyViewController) {
        Task { @MainActor in self.dismiss(animated: true) }
    }
}

/// The flow's read / authentication failure alert (Cancel, Retry) — one
/// definition for every host of `RecoveryPhraseFlowViewModel`.
struct RecoveryPhraseFlowAlert: ViewModifier {
    @ObservedObject var flowModel: RecoveryPhraseFlowViewModel

    func body(content: Content) -> some View {
        content.alert(
            flowModel.alertState?.title ?? "",
            isPresented: Binding(
                get: { flowModel.alertState != nil },
                set: { if !$0 { flowModel.dismissAlert() } })
        ) {
            Button(String(localized: "Cancel", comment: "Button, a verb: cancel the action and close the alert, sheet or screen."), role: .cancel) {
                flowModel.dismissAlert()
            }
            Button(String(localized: "Retry", comment: "Button, a verb: try the failed action again.")) {
                flowModel.retry()
            }
        } message: {
            Text(flowModel.alertState?.message ?? "")
        }
    }
}

extension View {
    func recoveryPhraseFlowAlert(_ flowModel: RecoveryPhraseFlowViewModel) -> some View {
        modifier(RecoveryPhraseFlowAlert(flowModel: flowModel))
    }
}
