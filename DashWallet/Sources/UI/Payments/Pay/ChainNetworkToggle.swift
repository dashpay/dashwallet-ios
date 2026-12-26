//
//  ChainNetworkToggle.swift
//  DashWallet
//

import SwiftUI

enum ChainNetwork: String, CaseIterable, Identifiable {
    case core
    case platform
    /// The private shielded balance. Only offered where the wallet can
    /// actually produce a shielded payment address (the Receive landing);
    /// the Send screen can't pay to one, so its toggle never lists it.
    case shielded

    var id: String { rawValue }

    var title: String {
        switch self {
        case .core: return String(localized: "Core",
            comment: "Send and balance screens: option of the switch between the two Dash chains: Core = the main Dash payment chain (as opposed to Platform). Keep it short.")
        case .platform: return String(localized: "Platform", comment: "Send and Receive: option of the network switch for Dash Platform. Proper name. Keep it short.")
        case .shielded: return String(localized: "Shielded", comment: "Receive: option of the network switch for the private Shielded balance. Adjective. Keep it short.")
        }
    }

    /// User-facing name of the BALANCE this chain holds. In Advanced mode it
    /// is the chain's own name, the same word as `title` on the Send/Receive
    /// toggle, so one balance is not called two things. One source of truth so
    /// a row label and its insufficient-funds message can't name the same
    /// balance differently.
    var balanceName: String {
        switch self {
        case .core:
            // "Core" only makes sense next to "Platform" and "Shielded", and
            // only to someone who has been shown that there are several
            // balances. Advanced mode is where that happens; without it the
            // wallet presents one balance and calls it what the app is called.
            //
            // Read here rather than passed in, deliberately: every caller wants
            // the same answer, and a parameter is a thing a future call site
            // can forget — which would put the word back on a screen that must
            // not carry it.
            return DWGlobalOptions.sharedInstance().advancedModeEnabled
                ? String(localized: "Core",
                    comment: "Balance breakdown: name of the balance on the main Dash chain (Dash Core), shown next to the Platform and shielded balances. Keep it short.")
                : String(localized: "Dash Wallet",
                    comment: "Send › balance picker in simple mode: name of the main Dash balance (on the Core blockchain), as opposed to Platform.")
        case .platform: return String(localized: "Platform",
            comment: "Name of the Platform balance in balance lists and messages (e.g. Home balance breakdown). Platform = Dash Platform.")
        case .shielded: return String(localized: "Shielded", comment: "Name of the private Shielded balance in balance lists and messages (e.g. Home balance breakdown).")
        }
    }
}

struct ChainNetworkToggle: View {
    @Binding var selection: ChainNetwork
    /// Which networks this surface offers. Defaults to the sendable pair;
    /// the Receive landing passes all cases to add Shielded.
    var options: [ChainNetwork] = [.core, .platform]

    var body: some View {
        Picker("" as String, selection: $selection) {
            ForEach(options) { network in
                Text(network.title).tag(network)
            }
        }
        .pickerStyle(.segmented)
    }
}
