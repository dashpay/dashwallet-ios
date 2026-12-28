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

import SwiftUI
import DashUIKit

/// Which endpoint a picker is choosing. Also the sheet item, so the two
/// pickers share one `.sheet(item:)` — stacked `.sheet(isPresented:)`
/// modifiers on a single view only honour the outermost one.
enum TransferEndpointSide: Int, Identifiable {
    case source
    case destination

    var id: Int { rawValue }

    var offeringSide: IdentityShieldedEndpointOffering.Side {
        switch self {
        case .source: return .source
        case .destination: return .destination
        }
    }

    var title: String {
        switch self {
        case .source:
            return String(localized: "Transfer from", comment: "Internal transfer source picker title")
        case .destination:
            return String(localized: "Transfer to", comment: "Internal transfer destination picker title")
        }
    }
}

/// The bottom-sheet endpoint picker behind either row of the standalone
/// transfer card.
///
/// It lives apart from `TransferEndpointCards` because it is a screen of its
/// own — chrome, a list and a selection — rather than part of the card that
/// happens to present it. What the card keeps is the presentation state; what
/// the sheet keeps is which endpoints each side accepts.
///
/// Which options appear is not symmetric, and that asymmetry is the reason
/// this type exists rather than one generic list: the identity is a valid
/// endpoint on both sides, but with the identity already on the FROM side the
/// TO side narrows to what a single state transition reaches.
struct TransferEndpointPicker: View {

    /// Which endpoints the sheet offers, and how a pick is applied.
    ///
    /// The two cases are not a style choice: the standalone screen picks a
    /// `TransferSource` / `TransferDestination` (identity included) through the
    /// standalone setters, while a pinned sheet picks a plain balance through
    /// the setter for its own side. One list, two vocabularies.
    enum Options {
        /// The standalone screen: every endpoint the side accepts.
        case standalone
        /// The pinned receive sheet (`receiveInto`): the balances that remain
        /// once the fixed endpoint is out. No identity — the pinned variant
        /// cannot reach one.
        case balances([ChainNetwork], selected: ChainNetwork, select: (ChainNetwork) -> Void)
    }

    @ObservedObject var viewModel: InternalTransferViewModel

    let side: TransferEndpointSide

    var options: Options = .standalone

    /// Called after a pick has been applied, for the host to dismiss. Every
    /// pick applies immediately — there is no confirm step in this sheet.
    var onPicked: () -> Void

    var body: some View {
        // The design system draws the grabber, the titled header and the
        // close button. `selfSizing` measures the rows instead of taking a
        // detent, so the two-row list is not padded out to the four-row
        // height the other side needs.
        DashUIKit.BottomSheet.selfSizing(
            title: side.title,
            showBackButton: .constant(false)
        ) {
            rows
                // No trailing `Spacer` and no `maxHeight`: `selfSizing`
                // measures intrinsic height, which a greedy child would blow
                // up to whatever the sheet was offered.
                .padding(.horizontal, 20)
                .padding(.top, 8)
                .padding(.bottom, 24)
        }
    }

    private var rows: some View {
        VStack(spacing: 8) {
            switch options {
            case .standalone:
                switch side {
                case .source:
                    ForEach(sourceOptions, id: \.self) { source in
                        sourceRow(source)
                    }
                case .destination:
                    ForEach(destinationOptions, id: \.self) { destination in
                        destinationRow(destination)
                    }
                }

            case let .balances(networks, selected, select):
                ForEach(networks, id: \.self) { network in
                    row(
                        display: display(network: network),
                        selected: network == selected,
                        action: { select(network) })
                }
            }
        }
        .modifier(MenuViewModifier())
    }

    // MARK: - Options

    /// The three balances plus Identity. Picking one that collides with the
    /// To side moves THAT side — the view model keeps the endpoints distinct
    /// and coherent, so nothing is filtered out here.
    private var sourceOptions: [TransferSource] {
        // With Identity Shielded as the destination the source can only be Shielded.
        if viewModel.identityShieldedSide == .destination { return [.balance(.shielded)] }
        return viewModel.availableNetworks.map(TransferSource.balance)
            + (viewModel.offersIdentityEndpoints ? [.identity] : [])
            + (viewModel.offersIdentityShielded(on: .source) ? [.identityShielded] : [])
    }

    /// The three balances plus Identity — which the payments landing card
    /// could reach but the screen itself could not, before this picker.
    ///
    /// With the identity as the source it narrows to Transparent and Platform:
    /// the two targets one state transition reaches. Shielded is absent
    /// because nothing moves credits from an identity into the Orchard pool,
    /// and Identity because it cannot fund itself.
    ///
    /// A wallet with no registered identity still lists Identity — the amount
    /// validation is where that gap is named, the same way the landing card
    /// offers it.
    private var destinationOptions: [TransferDestination] {
        // With Identity Shielded as the source the destination can only be Shielded.
        if viewModel.identityShieldedSide == .source { return [.balance(.shielded)] }
        if viewModel.isIdentitySource {
            return IdentityWithdrawalTarget.allCases.map { .balance($0.network) }
        }
        return viewModel.availableNetworks.map(TransferDestination.balance)
            + (viewModel.offersIdentityEndpoints ? [.identity] : [])
            + (viewModel.offersIdentityShielded(on: .destination) ? [.identityShielded] : [])
    }

    // MARK: - Rows

    private func sourceRow(_ source: TransferSource) -> some View {
        row(
            display: display(source),
            helpText: source.isIdentityShielded ? viewModel.identityShieldedHelpText : nil,
            selected: viewModel.transferSource == source,
            action: { viewModel.selectStandaloneSource(source) })
    }

    private func destinationRow(_ destination: TransferDestination) -> some View {
        row(
            display: display(destination),
            helpText: destination.isIdentityShielded ? viewModel.identityShieldedHelpText : nil,
            selected: viewModel.destination == destination,
            action: { viewModel.selectStandaloneDestination(destination) })
    }

    /// The design system's `MenuItem`, with the blue tick as its trailing
    /// accessory.
    ///
    /// Name and mark only. No From / To caption — the sheet's own title
    /// already says which side is being chosen, and repeating it four times
    /// reads as noise. No radio circle either: the tick is the selection. And
    /// no balance, which the cards behind the sheet are already showing.
    private func row(
        display: TransferEndpointDisplay,
        helpText: String? = nil,
        selected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button {
            action()
            onPicked()
        } label: {
            DashUIKit.MenuItem(
                leadingIcon: display.icon,
                title: display.title,
                helpText: helpText,
                accessory: .selection(isSelected: selected)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func display(network: ChainNetwork) -> TransferEndpointDisplay {
        .network(network, in: viewModel)
    }

    private func display(_ source: TransferSource) -> TransferEndpointDisplay {
        switch source {
        case .balance(let network): return .network(network, in: viewModel)
        case .identity: return .identity(in: viewModel)
        case .identityShielded: return .identityShielded(in: viewModel)
        }
    }

    private func display(_ destination: TransferDestination) -> TransferEndpointDisplay {
        switch destination {
        case .balance(let network): return .network(network, in: viewModel)
        case .identity: return .identity(in: viewModel)
        case .identityShielded: return .identityShielded(in: viewModel)
        }
    }
}

// MARK: - Endpoint → balance

private extension TransferSource {
    var isIdentityShielded: Bool {
        switch self {
        case .identityShielded: return true
        case .balance, .identity: return false
        }
    }
}

private extension TransferDestination {
    var isIdentityShielded: Bool {
        switch self {
        case .identityShielded: return true
        case .balance, .identity: return false
        }
    }
}

#if DEBUG

@MainActor
private func endpointPickerSample(
    _ side: TransferEndpointSide,
    viewModel: InternalTransferViewModel,
    options: TransferEndpointPicker.Options = .standalone
) -> some View {
    TransferEndpointPicker(viewModel: viewModel, side: side, options: options, onPicked: {})
}

/// A store in a fixed state, for the Identity Shielded previews. No SDK: the
/// two settled outcomes come from a stub that answers at once.
@MainActor
func previewIdentityShieldedStore(_ state: IdentityShieldedState) -> IdentityShieldedAccountStore {
    @MainActor
    final class StubSDK: IdentityShieldedSDKCalling {
        let amount: UInt64?

        struct Failure: Error {}

        init(amount: UInt64?) { self.amount = amount }
        func prepare(scope: IdentityShieldedScope) async throws {
            if amount == nil { throw Failure() }
        }
        func readBalance(scope: IdentityShieldedScope) async throws -> IdentityShieldedBalanceReading {
            .scannedThisSession(amount ?? 0)
        }
        func isTransientReadError(_ error: Error) -> Bool { false }
        func mayBeLastingFailure(_ error: Error) -> Bool { false }
    }
    final class Token {}

    let token = Token()
    let amount: UInt64?

    switch state {
    case .unresolved, .noIdentity, .syncing, .unknown, .held: amount = nil
    case .available(let value): amount = value
    }

    let store = IdentityShieldedAccountStore(sdk: StubSDK(amount: amount))

    switch state {
    case .unresolved:
        break
    case .noIdentity:
        store.setScope(nil)
    case .syncing, .unknown, .available, .held:
        store.setScope(IdentityShieldedScope(
            walletId: Data(repeating: 7, count: 32), network: "testnet",
            identityId: Data(repeating: 1, count: 32), identityIndex: 0,
            managerInstance: ObjectIdentifier(token)))
    }
    switch state {
    // A preview of a held account stays syncing: a hold is published by the sync owner, not here.
    case .unresolved, .noIdentity, .syncing, .held:
        break
    case .unknown, .available:
        Task { await store.syncPassFinished() }
    }
    return store
}

@MainActor
func identityShieldedPreviewModel(
    _ state: IdentityShieldedState,
    advanced: Bool = false,
    selected: IdentityShieldedEndpointOffering.Side? = nil,
    publishState: ProfileShieldedAddressPublishState? = nil
) -> InternalTransferViewModel {
    let model = InternalTransferViewModel.makeForPreview(
        advancedMode: advanced, identityShieldedStore: previewIdentityShieldedStore(state), publishState: publishState)
    if let selected {
        switch selected {
        case .source: model.selectStandaloneSource(.identityShielded)
        case .destination: model.selectStandaloneDestination(.identityShielded)
        }
    }
    return model
}

/// Simple mode, a destination picker: Identity Shielded is offered with no help line.
@available(iOS 17, *)
#Preview("To · Identity Shielded") {
    endpointPickerSample(.destination, viewModel: identityShieldedPreviewModel(.available(5_000_000)))
}

/// Simple mode, the profile last read as naming the identity's address: Identity Shielded is a source even with
/// an empty balance.
@available(iOS 17, *)
#Preview("Simple mode, published, zero balance") {
    endpointPickerSample(.source, viewModel: identityShieldedPreviewModel(.available(0), publishState: .published))
}

/// Simple mode, source not read yet: the row carries «Syncing».
@available(iOS 17, *)
#Preview("From · Identity Shielded syncing") {
    endpointPickerSample(.source, viewModel: identityShieldedPreviewModel(.syncing))
}

/// The last read failed: the row carries «Unknown».
@available(iOS 17, *)
#Preview("From · Identity Shielded unknown") {
    endpointPickerSample(.source, viewModel: identityShieldedPreviewModel(.unknown, advanced: true))
}

/// Identity Shielded is the destination: the From side narrows to Shielded.
@available(iOS 17, *)
#Preview("From · to Identity Shielded") {
    endpointPickerSample(
        .source,
        viewModel: identityShieldedPreviewModel(.syncing, selected: .destination))
}

/// No active identity: the row is not offered.
@available(iOS 17, *)
#Preview("To · no identity") {
    endpointPickerSample(.destination, viewModel: identityShieldedPreviewModel(.noIdentity, advanced: true))
}

/// Four rows: the three balances plus Identity, with the current source
/// selected.
@available(iOS 17, *)
#Preview("From") {
    endpointPickerSample(.source, viewModel: .makeForPreview())
}

@available(iOS 17, *)
#Preview("To") {
    endpointPickerSample(.destination, viewModel: .makeForPreview())
}

/// The narrowed To side: with the identity as the source only Transparent
/// and Platform remain, and the sheet sizes down to those two rows.
@available(iOS 17, *)
#Preview("To · from Identity") {
    endpointPickerSample(
        .destination,
        viewModel: .makeForPreview(target: .core, identitySource: true))
}

/// Every balance at zero still renders an amount, not an empty trailing slot.
@available(iOS 17, *)
#Preview("Empty balances") {
    endpointPickerSample(
        .source,
        viewModel: .makeForPreview(
            identityCredits: 0,
            coreDuffs: 0,
            platformCredits: 0,
            shieldedCredits: 0))
}

/// The pinned receive sheet's From list: two balances, no identity row, and
/// the pinned To balance left out entirely.
@available(iOS 17, *)
#Preview("From · pinned receive sheet") {
    endpointPickerSample(
        .source,
        viewModel: .makeForPreview(source: .core, target: .shielded, receiveInto: .shielded),
        options: .balances([.core, .platform], selected: .core, select: { _ in }))
}

@available(iOS 17, *)
#Preview("Dark") {
    endpointPickerSample(.source, viewModel: .makeForPreview())
        .preferredColorScheme(.dark)
}

#endif
