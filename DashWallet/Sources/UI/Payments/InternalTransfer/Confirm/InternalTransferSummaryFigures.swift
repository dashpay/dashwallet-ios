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
            ? String(localized: "Platform fee",
                comment: "Payments › Internal transfer › Confirm sheet: label of the fee row for a move to Platform. Fee = the charge Dash Platform takes.")
            : String(localized: "Network fee", comment: "Payments › Internal transfer › Confirm sheet: label of the fee row. Fee = the charge for sending a transaction.")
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
            return String(localized: "Platform balance",
                comment: "Payments › Internal transfer › Confirm sheet: name of the Platform balance as the From or To value. Platform = Dash Platform.")
        case .shielded:
            return String(localized: "Shielded balance", comment: "Payments › Internal transfer › Confirm sheet: name of the private Shielded balance as the From or To value.")
        }
    }
}
