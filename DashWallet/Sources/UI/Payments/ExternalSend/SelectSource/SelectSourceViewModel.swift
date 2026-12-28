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

/// The Current identity as Select source needs it: its ID and DPNS username (nil when it has none).
struct SelectSourceIdentity: Equatable {
    let id: String
    let username: String?
    /// The wallet the identity was read for.
    var walletId: Data? = nil
}

/// One read of the Current identity: known (nil is none) or not known yet.
enum CurrentIdentityRead: Equatable {
    case unknown
    case known(SelectSourceIdentity?)
}

/// The one place Select source reads the Current identity of the active wallet. Faked in tests.
protocol CurrentIdentityReading {
    func currentIdentity() async -> SelectSourceIdentity?
    /// The same read, telling an identity not known yet from none (`KnownCurrentIdentity`).
    func currentIdentityRead() async -> CurrentIdentityRead
}

extension CurrentIdentityReading {
    /// A reader that never reads an identity not known yet.
    func currentIdentityRead() async -> CurrentIdentityRead { .known(await currentIdentity()) }
}

/// The identity `DWCurrentUserIdentityInfo` resolves for the active wallet, as far as it is known
/// (`knownCurrentIdentity`: unknown only while the network context is not ready, or while the snapshot is still
/// loading and names no identity).
struct WalletCurrentIdentityReader: CurrentIdentityReading {
    @MainActor
    func currentIdentity() async -> SelectSourceIdentity? {
        guard case .known(let identity) = await currentIdentityRead() else { return nil }
        return identity
    }

    @MainActor
    func currentIdentityRead() async -> CurrentIdentityRead {
        let info = DWCurrentUserIdentityInfo.shared
        switch info.knownCurrentIdentity() {
        case .unknown:
            return .unknown
        case .none:
            return .known(nil)
        case .identity(let identityId):
            // The Current identity is the active wallet's, read in the same main-actor step.
            return .known(SelectSourceIdentity(
                id: identityId.toBase58String(), username: info.snapshotForReading.username,
                walletId: SwiftDashSDKHost.shared.wallet?.walletId))
        }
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
    /// Advances with every tap that raises a reason, the same reason again included: the sheet times each one in full.
    @Published private(set) var toastID = 0

    /// Called with the source the holder picked and the Current identity read its row was judged by; only available
    /// rows report. Send judges the pick by that same read (`SendAmountViewModel.pickSource`).
    var onPick: ((SendSource, SendPairFacts) -> Void)?

    private let destination: Destination
    private let currentIdentity: CurrentIdentityReading
    /// The Current identity as the last `load` read it: the rows were judged by it.
    private var facts = SendPairFacts(identity: nil)
    private let identityShieldedState: @MainActor () -> IdentityShieldedState
    private let isShieldedHeld: @MainActor () -> Bool

    init(destination: Destination, selected: SendSource,
         currentIdentity: CurrentIdentityReading = WalletCurrentIdentityReader(),
         identityShieldedState: @escaping @MainActor () -> IdentityShieldedState = {
             PlatformAddressSyncCoordinator.shared.identityShielded.state
         },
         isShieldedHeld: @escaping @MainActor () -> Bool = {
             PlatformAddressSyncCoordinator.shared.shieldedHolds.isHeld(0)
         }) {
        self.destination = destination
        self.selected = selected
        self.currentIdentity = currentIdentity
        self.identityShieldedState = identityShieldedState
        self.isShieldedHeld = isShieldedHeld
    }

    func load() async {
        isLoading = true
        defer { isLoading = false }
        let facts = SendPairFacts(read: await currentIdentity.currentIdentityRead())
        self.facts = facts
        var built: [Row] = []
        for source in Self.order(for: destination) where SendPairPolicy.offers(source, for: destination) {
            var reason: UnavailableReason?
            if case .unavailable(let found) = SendPairPolicy.decide(source: source, destination: destination,
                                                                    facts: facts) {
                // Identity is not listed without a Current identity that can pay (one with a username).
                if found == .noCurrentIdentity { continue }
                reason = found
            }
            built.append(Row(source: source, title: source.title, unavailableReason: reason,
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
        case .unresolved, .syncing, .held:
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
            toastID += 1
            return
        }
        toastMessage = nil
        selected = source
        markSelection()
        onPick?(source, facts)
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
