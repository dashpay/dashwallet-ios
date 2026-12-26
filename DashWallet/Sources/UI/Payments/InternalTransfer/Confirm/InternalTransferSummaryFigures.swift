//
//  InternalTransferSummaryFigures.swift
//  DashWallet
//

import Foundation

/// The names the confirm sheet's summary card shows, derived from the route.
/// Its figures are `TransferCost`'s, frozen at Continue.
@MainActor
enum InternalTransferSummaryFigures {

    /// The fee row's label. Core → Platform pays a Platform-side funding fee
    /// out of its lock rather than an L1 network fee, and says so.
    static func feeRowLabel(route: InternalTransferRoute?) -> String {
        route == .coreToPlatform
            ? String(localized: "Platform fee", comment: "")
            : String(localized: "Network fee", comment: "")
    }

    /// The summary label for the identity endpoint, on whichever side it
    /// sits — matches the payments landing's row title.
    static var identityEndpointName: String {
        InternalTransferViewModel.identityBalanceName
    }

    // MARK: - Endpoints

    static func endpoints(
        of route: InternalTransferRoute
    ) -> (from: ChainNetwork, to: ChainNetwork) {
        switch route {
        case .coreToShielded: return (.core, .shielded)
        case .platformToShielded: return (.platform, .shielded)
        case .shieldedToCore: return (.shielded, .core)
        case .shieldedToPlatform: return (.shielded, .platform)
        case .coreToPlatform: return (.core, .platform)
        case .platformToCore: return (.platform, .core)
        }
    }

    /// Full balance names for the summary rows — longer than
    /// `ChainNetwork.balanceName`, which labels a card rather than a sentence.
    static func balanceName(_ network: ChainNetwork) -> String {
        switch network {
        case .core:
            return String(localized: "Core balance", comment: "The transparent (Core) balance of the Dash Wallet")
        case .platform:
            return String(localized: "Platform balance", comment: "The Dash Platform credits balance")
        case .shielded:
            return String(localized: "Shielded balance", comment: "")
        }
    }
}
