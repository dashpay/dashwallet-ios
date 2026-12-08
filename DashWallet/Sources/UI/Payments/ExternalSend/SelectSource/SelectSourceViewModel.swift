//
//  Created by Roman Chornyi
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

import Combine
import Foundation
import SwiftDashSDK

/// The Current identity as Select source needs it: its ID and DPNS username (nil when it has none).
struct SelectSourceIdentity: Equatable {
    let id: String
    let username: String?
}

/// The one place Select source reads the Current identity of the active wallet. Faked in tests.
protocol CurrentIdentityReading {
    func currentIdentity() async -> SelectSourceIdentity?
}

/// The identity `DWCurrentUserIdentityInfo` resolves for the active wallet, once its network context is ready
/// (the same gate as `WalletCurrentIdentityProvider`).
struct WalletCurrentIdentityReader: CurrentIdentityReading {
    @MainActor
    func currentIdentity() async -> SelectSourceIdentity? {
        let info = DWCurrentUserIdentityInfo.shared
        guard info.isCurrentNetworkContextReady else { return nil }
        let snapshot = info.refreshedSnapshot()
        guard let id = snapshot.identityId?.toBase58String() else { return nil }
        return SelectSourceIdentity(id: id, username: snapshot.username)
    }
}

/// The raw Orchard address of the active wallet's bound Shielded account. Faked in tests.
protocol OwnShieldedAddressReading {
    /// nil when the wallet has no bound Shielded account.
    func ownShieldedAddress() async -> Data?
}

/// The running manager's `shieldedDefaultAddress`, as the Shielded receive address reads it: nil until the wallet's
/// Shielded sub-wallet is bound, and when the manager does not know the wallet.
struct WalletOwnShieldedAddressReader: OwnShieldedAddressReading {
    @MainActor
    func ownShieldedAddress() async -> Data? {
        guard let manager = SwiftDashSDKHost.shared.manager, let wallet = SwiftDashSDKHost.shared.wallet else {
            return nil
        }
        return try? manager.shieldedDefaultAddress(walletId: wallet.walletId, account: 0)
    }
}

/// SCR-05 Select source: the sources this destination is offered, by icon and name, no balances; a contact is
/// offered only Shielded and Identity Shielded. An offered source that cannot pay this destination is listed but
/// cannot be picked; a tap on it raises the pair policy's reason as a Toast. Identity is offered only with a Current
/// identity that has a username.
@MainActor
final class SelectSourceViewModel: ObservableObject {
    struct Row: Equatable, Identifiable {
        let source: SendSource
        let title: String
        let unavailableReason: UnavailableReason?
        let isSelected: Bool
        /// Identity Shielded's state when its balance is not read: «Syncing» or «Unknown»; Shielded's «Syncing» while
        /// held after a transfer. Never an amount.
        var statusText: String?

        var id: SendSource { source }
        var reasonText: String? { unavailableReason?.localizedMessage }
        var isSelectable: Bool { unavailableReason == nil }
    }

    @Published private(set) var rows: [Row] = []
    /// The rows are being read; the sheet shows its loading state.
    @Published private(set) var isLoading = false
    @Published private(set) var selected: SendSource
    /// The reason of the unavailable row tapped last, shown as a Toast; nil when no Toast is up.
    @Published private(set) var toastMessage: String?

    /// Called with the source the holder picked; only available rows report.
    var onPick: ((SendSource) -> Void)?

    private let destination: Destination
    private let currentIdentity: CurrentIdentityReading
    private let ownShieldedAddress: OwnShieldedAddressReading
    private let identityShieldedState: @MainActor () -> IdentityShieldedState
    private let isShieldedHeld: @MainActor () -> Bool

    init(destination: Destination, selected: SendSource,
         currentIdentity: CurrentIdentityReading = WalletCurrentIdentityReader(),
         ownShieldedAddress: OwnShieldedAddressReading = WalletOwnShieldedAddressReader(),
         identityShieldedState: @escaping @MainActor () -> IdentityShieldedState = {
             PlatformAddressSyncCoordinator.shared.identityShielded.state
         },
         isShieldedHeld: @escaping @MainActor () -> Bool = {
             PlatformAddressSyncCoordinator.shared.shieldedHolds.isHeld(0)
         }) {
        self.destination = destination
        self.selected = selected
        self.currentIdentity = currentIdentity
        self.ownShieldedAddress = ownShieldedAddress
        self.identityShieldedState = identityShieldedState
        self.isShieldedHeld = isShieldedHeld
    }

    func load() async {
        isLoading = true
        defer { isLoading = false }
        let identity = await currentIdentity.currentIdentity()
        let offersIdentity = identity?.username?.isEmpty == false
        let facts = SendPairFacts(ownIdentityID: identity?.id,
                                  ownShieldedRaw43: await ownShieldedAddress.ownShieldedAddress())
        var built: [Row] = []
        for source in Self.order(for: destination)
            where SendPairPolicy.offers(source, for: destination) && (source != .identity || offersIdentity) {
            var reason: UnavailableReason?
            if case .unavailable(let found) = SendPairPolicy.decide(source: source, destination: destination,
                                                                    facts: facts) {
                reason = found
            }
            built.append(Row(source: source, title: SendAmountViewModel.title(of: source), unavailableReason: reason,
                             isSelected: false, statusText: statusText(of: source)))
        }
        rows = built
        markSelection()
    }

    /// A contact lists the two sources that can pay it, Shielded first (SCR-05); every other destination keeps
    /// #1358's order.
    private static func order(for destination: Destination) -> [SendSource] {
        if case .dashPayContact = destination.type {
            return [.shielded, .identityShielded]
        }
        return SendSource.allCases
    }

    private func statusText(of source: SendSource) -> String? {
        switch source {
        // Held after a transfer: not spendable yet, as a held Identity Shielded.
        case .shielded:
            return isShieldedHeld()
                ? String(localized: "Syncing", comment: "External send: Shielded is held after a transfer") : nil
        case .identityShielded: break
        case .core, .platform, .identity: return nil
        }
        switch identityShieldedState() {
        case .available: return nil
        // Held after a transfer: not spendable yet, so Syncing as before it is read (rows show no amounts).
        case .syncing, .held:
            return String(localized: "Syncing", comment: "External send: Identity Shielded not read yet, or held")
        case .unknown, .noIdentity:
            return String(localized: "Unknown", comment: "External send: Identity Shielded could not be read")
        }
    }

    /// A tap anywhere on a row: an available row is picked; an unavailable one raises its reason and stays unpicked.
    func tap(_ source: SendSource) {
        guard let row = rows.first(where: { $0.source == source }) else { return }
        guard row.isSelectable else {
            toastMessage = row.reasonText
            return
        }
        toastMessage = nil
        selected = source
        markSelection()
        onPick?(source)
    }

    func dismissToast() {
        toastMessage = nil
    }

    #if DEBUG
    /// Lets a SwiftUI preview show rows and a Toast without driving the identity reader.
    func setPreviewRows(_ newRows: [Row], loading: Bool = false, toastMessage: String? = nil) {
        rows = newRows
        isLoading = loading
        self.toastMessage = toastMessage
        markSelection()
    }
    #endif

    private func markSelection() {
        rows = rows.map {
            Row(source: $0.source, title: $0.title, unavailableReason: $0.unavailableReason,
                isSelected: $0.isSelectable && $0.source == selected, statusText: $0.statusText)
        }
    }
}
