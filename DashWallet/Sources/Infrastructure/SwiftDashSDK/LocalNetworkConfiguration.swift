//
//  LocalNetworkConfiguration.swift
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

import Foundation
import SwiftDashSDK

/// Settings of the local network: a dashmate `local` group (Core regtest plus
/// Platform) that runs on the developer's own machine. A Simulator app reaches
/// it at `127.0.0.1`.
///
/// Only builds compiled with `DASH_LOCALNET` can run on it (see the
/// `DASH_LOCALNET_FLAGS` build setting, set in the Debug configuration alone),
/// so the service address and everything that reads it are compiled only there.
/// The chain label is compiled everywhere: a build without the mode can still
/// find and delete the data an earlier Debug build left behind.
///
/// Both keys are the app's own. `platformQuorumURL`, which the SDK reads when
/// it is given no URL, belongs to the devnet settings and is never used here.
enum LocalNetworkConfiguration {
    static let chainLabelKey = "localNetworkChainLabel"
    static let defaultChainLabel = "local"

    /// Names the local chain in every persistence scope
    /// (`Network.persistenceScope`).
    ///
    /// Regtest always has the same genesis block, so nothing on the chain
    /// tells a rebuilt network from the one before it. A new label starts with
    /// empty stores instead of opening the old chain's headers and wallet rows
    /// against the new one. Unset, blank or unusable text reads as the default.
    static var chainLabel: String {
        chainLabel(stored: UserDefaults.standard.string(forKey: chainLabelKey))
    }

    static func chainLabel(stored: String?) -> String {
        guard let trimmed = stored?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              DevnetConfiguration.chainNameProblem(trimmed) == nil else { return defaultChainLabel }
        return trimmed
    }

    /// Base URL of the network's quorum list service, or nil in a build
    /// without the local network. Unset or blank text reads as the default.
    static var quorumURL: String? {
        #if DASH_LOCALNET
        return quorumURL(stored: UserDefaults.standard.string(forKey: quorumURLKey))
        #else
        return nil
        #endif
    }

    #if DASH_LOCALNET
    static let quorumURLKey = "localNetworkQuorumURL"
    /// The port dashmate publishes the seed node's quorum list service on.
    static let defaultQuorumURL = "http://127.0.0.1:22444"

    static func quorumURL(stored: String?) -> String {
        guard let trimmed = stored?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else { return defaultQuorumURL }
        return trimmed
    }

    /// Read by `SDK.init` inside SwiftDashSDK for regtest; do not rename.
    static let dapiAddressesKey = "platformDAPIAddresses"

    /// The DAPI address list of `masternodes`, in the form the SDK reads, or
    /// nil when there are none.
    ///
    /// `SDK.discoverActiveMasternodes` writes every address as `https`. A
    /// local gateway answers plain `http` on the same port, while its `https`
    /// certificate is self-signed and the SDK refuses it.
    static func dapiAddressList(of masternodes: [(spvPeer: String, dapiUrl: String)]) -> String? {
        let secure = "https://"
        let urls = masternodes.map { masternode in
            masternode.dapiUrl.hasPrefix(secure)
                ? "http://" + masternode.dapiUrl.dropFirst(secure.count)
                : masternode.dapiUrl
        }
        return urls.isEmpty ? nil : urls.joined(separator: ",")
    }

    /// Point the next regtest SDK build at the masternodes the quorum list
    /// service reports now, as `SDK.init` does by itself on a devnet. Without
    /// an answer the addresses found last time stay, or the SDK's own default
    /// when there are none: a stopped network must not keep a wallet from
    /// being opened for deletion.
    ///
    /// Blocks for up to about 6 seconds, so never call it on the main thread.
    static func refreshDAPIAddresses(quorumURL: String) {
        guard let masternodes = SDK.discoverActiveMasternodes(quorumBase: quorumURL),
              let addresses = dapiAddressList(of: masternodes) else { return }
        UserDefaults.standard.set(addresses, forKey: dapiAddressesKey)
    }
    #endif
}
