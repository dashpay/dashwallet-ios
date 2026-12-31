//
//  DevnetConfiguration.swift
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

/// The user-editable devnet coordinates, over UserDefaults.
///
/// Both keys are READ DIRECTLY BY SwiftDashSDK and must keep their exact
/// names:
///   - `platformQuorumURL` — `SDK.init(network: .devnet, …)` reads it and
///     auto-discovers DAPI addresses from `{quorumURL}/masternodes`. Without
///     it, devnet SDK creation fails.
///   - `platformDevnetName` — the `dashd -devnet=<name>` chain name. The app
///     passes it into `PlatformSpvStartConfig.devnetName` so the SPV user
///     agent embeds `devnet.devnet-<name>` (Core devnet peers drop the
///     handshake without it).
///
/// Values are trimmed on read; empty-after-trim counts as unset. The quorum
/// URL and devnet name are seeded with the current team devnet
/// (`devnet-moutai`) through the registration domain, so a fresh install can
/// select Devnet without typing anything — a user-saved value (including an
/// explicitly emptied one, stored as `""`) always wins over the seed.
///
/// NOTE: the SDK's own built-in devnet quorum template
/// (`https://quorums.devnet.<name>.networks.dash.org`) does not match real
/// deployments (moutai lives at `quorums.moutai.networks.dash.org`), so the
/// app always passes an explicit quorum URL and never falls back to the
/// SDK template.
enum DevnetConfiguration {
    /// Read by `SDK.init` inside SwiftDashSDK — do not rename.
    static let quorumURLKey = "platformQuorumURL"
    /// Same key the SwiftDashSDK sample app uses — do not rename.
    static let devnetNameKey = "platformDevnetName"

    /// devnet-moutai, verified reachable 2026-09-01 (13 enabled masternodes,
    /// Core P2P on :20001, DAPI on :1443).
    static let defaultQuorumURL = "https://quorums.moutai.networks.dash.org"
    static let defaultDevnetName = "moutai"

    /// Puts the moutai defaults into the registration domain so both the
    /// app's readers AND the SDK's raw `string(forKey: "platformQuorumURL")`
    /// read see them until the user saves an override. Registration is
    /// per-process (not persisted), hence the lazy once-token touched by
    /// every accessor, plus an explicit call before any devnet SDK build
    /// (`SwiftDashSDKHost.makeRuntime`).
    static func ensureDefaultsRegistered() {
        _ = registrationToken
    }

    private static let registrationToken: Void = {
        UserDefaults.standard.register(defaults: [
            quorumURLKey: defaultQuorumURL,
            devnetNameKey: defaultDevnetName,
        ])
    }()

    /// The quorum-list-server base URL, or nil when unset/blank.
    static var quorumURL: String? {
        ensureDefaultsRegistered()
        return normalized(UserDefaults.standard.string(forKey: quorumURLKey))
    }

    /// The devnet chain name (`dashd -devnet=<name>`), or nil when unset,
    /// blank, or malformed.
    ///
    /// Malformed is filtered here as well as at the point of entry: a name
    /// that violates the native contract cannot start SPV, so letting it
    /// read as "configured" would only trade an inline error for a failed
    /// network switch. `DevnetSettingsScreen` refuses to save one, so this
    /// path is reached only by a value an earlier build stored.
    static var devnetName: String? {
        ensureDefaultsRegistered()
        guard let trimmed = normalized(UserDefaults.standard.string(forKey: devnetNameKey)),
              devnetNameValidationError(trimmed) == nil else { return nil }
        return trimmed
    }

    /// Why `name` cannot be used as a devnet chain name, or nil when it can.
    ///
    /// Mirrors `platform_wallet_manager_spv_start`, which rejects an empty
    /// name, any whitespace (leading, trailing or interior — a
    /// `devnet.devnet- foo ` user agent is silently dropped by Dash Core
    /// peers), and `/`. Rejecting rather than repairing keeps the rule the
    /// same on both sides of the FFI. An empty string is not an error here:
    /// clearing the field is how the user deliberately unconfigures devnet,
    /// and `isConfigured` reports that.
    static func devnetNameValidationError(_ name: String) -> String? {
        switch chainNameProblem(name) {
        case .whitespace:
            return String(
                localized: "The devnet name cannot contain spaces.",
                    comment: "Settings › Network › Devnet: error under the devnet name field when the typed name contains a space.")
        case .slash:
            return String(
                localized: "The devnet name cannot contain a slash.",
                    comment: "Settings › Network › Devnet: error under the devnet name field when the typed name contains a slash character.")
        case nil:
            return nil
        }
    }

    enum ChainNameProblem {
        case whitespace
        case slash
    }

    /// Why `name` cannot name a chain, or nil when it can. Shared by the
    /// devnet name and the local network's label: both end up in directory
    /// names (`Network.persistenceScope`).
    static func chainNameProblem(_ name: String) -> ChainNameProblem? {
        if name.rangeOfCharacter(from: .whitespacesAndNewlines) != nil { return .whitespace }
        if name.contains("/") { return .slash }
        return nil
    }

    /// Writers store the raw (trimmed) text — including the empty string, so
    /// clearing a field genuinely unsets it instead of resurfacing the
    /// registered default.
    static func setQuorumURL(_ value: String) {
        ensureDefaultsRegistered()
        UserDefaults.standard.set(value.trimmingCharacters(in: .whitespacesAndNewlines), forKey: quorumURLKey)
    }

    static func setDevnetName(_ value: String) {
        ensureDefaultsRegistered()
        UserDefaults.standard.set(value.trimmingCharacters(in: .whitespacesAndNewlines), forKey: devnetNameKey)
    }

    /// Whether devnet can start: quorum URL AND devnet name are both present.
    static var isConfigured: Bool {
        quorumURL != nil && devnetName != nil
    }

    private static func normalized(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else { return nil }
        return trimmed
    }
}

// MARK: - Networks that are more than one chain

extension SwiftDashSDK.Network {
    /// The networks a developer sets up: each is one `Network` value that
    /// stands for many chains. They share a set of rules that mainnet and
    /// testnet do not have: SPV peers come from a quorum list service, stores
    /// are kept per chain (`persistenceScope`), one wallet id covers all the
    /// chains, and the wallet is created from the phrase in use on first entry.
    static let developmentNetworks: [SwiftDashSDK.Network] = [.devnet, .regtest]

    var isDevelopmentNetwork: Bool { Self.developmentNetworks.contains(self) }

    /// The configured chain of a development network: the devnet's name or the
    /// local network's label. Nil on mainnet and testnet, and on a devnet with
    /// no usable name.
    var configuredChainName: String? {
        switch self {
        case .mainnet, .testnet: return nil
        case .devnet: return DevnetConfiguration.devnetName
        case .regtest: return LocalNetworkConfiguration.chainLabel
        }
    }

    /// The configured quorum list service of a development network, or nil
    /// where the SDK uses the network's own.
    var configuredQuorumURL: String? {
        switch self {
        case .mainnet, .testnet: return nil
        case .devnet: return DevnetConfiguration.quorumURL
        case .regtest: return LocalNetworkConfiguration.quorumURL
        }
    }

    /// Directory (and process-cache) scope for this network's persisted
    /// chain state: the Platform SwiftData store, the shielded commitment
    /// tree, and the SPV data directory.
    ///
    /// Mainnet and testnet return `networkName` unchanged, so their existing
    /// paths are byte-identical. A development network appends the configured
    /// chain name, because it is not one chain: switching from devnet A to
    /// devnet B would otherwise open A's wallet, identity, SPV and shielded
    /// state against B's peers, where none of those records mean anything.
    /// Each chain therefore gets its own directory, and moving between them is
    /// just a different path rather than a reset.
    ///
    /// The name is safe to place in a path because `chainNameProblem` rejects
    /// whitespace and `/`. An unconfigured devnet falls back to the bare
    /// `networkName`; nothing can start on it, so the scope is never actually
    /// opened.
    var persistenceScope: String {
        guard let configuredChainName else { return networkName }
        return "\(networkName)-\(configuredChainName)"
    }

    /// The number the received-payments ledger (`PlatformAddressActivityDAO`)
    /// keeps this network's rows under, beside the wallet id.
    ///
    /// It is `rawValue`, except on a local chain with a label of its own: all
    /// local chains share one wallet id, so one number for them would list the
    /// old chain's payments after a reset and record its balances as newly
    /// received on the way back. Every devnet still shares devnet's number.
    var platformLedgerKey: Int64 {
        let label = LocalNetworkConfiguration.chainLabel
        guard self == .regtest, label != LocalNetworkConfiguration.defaultChainLabel else {
            return Int64(rawValue)
        }
        // FNV-1a, because `hashValue` differs between launches.
        let hash = label.utf8.reduce(UInt32(2_166_136_261)) { ($0 ^ UInt32($1)) &* 16_777_619 }
        return (Int64(hash) + 1) << 8 | Int64(rawValue)
    }

    /// Whether a Platform store directory belongs to this network.
    ///
    /// Both shapes count: `devnet-<name>`, and the bare `devnet`. Naming the
    /// store after the configured chain is newer than devnet support itself,
    /// so a device that ran devnet before it, or with no name configured,
    /// holds its wallet and identity rows under the unsuffixed scope.
    func ownsScopeDirectory(_ name: String) -> Bool {
        name == networkName || (isDevelopmentNetwork && name.hasPrefix("\(networkName)-"))
    }

    /// Every scope of this network the device holds state for.
    ///
    /// The configured name is only ever the CURRENT chain. A device that has
    /// been pointed at devnet A and then at devnet B holds two scoped stores,
    /// and a deletion that walks only the current one leaves the other behind,
    /// with its wallet and identity rows intact while the mnemonic they share
    /// is gone, so nothing can enumerate them afterwards.
    ///
    /// Read from the Platform store directory rather than from a remembered
    /// list: the directories ARE the inventory, so a scope written by an older
    /// build (or by a name since cleared) is still found. The configured
    /// devnet counts even with nothing written under it yet. A local chain
    /// counts only once it has a store: most devices never ran one, and a wipe
    /// must not open it there.
    func persistedScopes() -> [String] {
        var scopes: Set<String> = []
        if self == .devnet, configuredChainName != nil {
            scopes.insert(persistenceScope)
        }
        if let platform = (try? WalletLocalStoreRoots.inDocuments())?.platform {
            let contents = (try? FileManager.default.contentsOfDirectory(
                at: platform,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles])) ?? []
            for url in contents where ownsScopeDirectory(url.lastPathComponent) {
                scopes.insert(url.lastPathComponent)
            }
        }
        return scopes.sorted()
    }
}
