//
//  MasternodeVoterRegistry.swift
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

// MARK: - VoterNode

/// A masternode or evonode this wallet can vote with: registered on-chain,
/// still active, and with a voting key that this wallet derives.
///
/// Nothing here is user-entered. The set comes from the on-chain masternode
/// aggregation joined against the wallet's derived voting-key pool, so a node
/// appears if and only if the wallet actually holds the key Platform will
/// check the signature against.
/// Where a votable node's voting private key lives.
enum VotingKeySource: Hashable {
    /// Derived from the wallet's `ProviderVotingKeys` account at this index.
    case walletIndex(UInt32)
    /// Attached by the user to a TRACKED masternode; the key text is in the
    /// app's keychain vault.
    case trackedVault
}

struct VoterNode: Identifiable, Hashable {
    /// The masternode's pro_tx_hash in raw wire byte order — the orientation
    /// `SDK.castContestedResourceVote` expects. Reverse it only for display
    /// (block explorers show the reversed form).
    let proTxHash: Data
    let isEvonode: Bool
    /// 1-based index within this node's type, for "Evonode 2" / "Masternode 5".
    let typeIndex: UInt32
    /// `ip:port`, when the registration carried one.
    let serviceAddress: String?
    /// Where this node's voting private key comes from.
    let keySource: VotingKeySource

    var id: Data { proTxHash }

    /// Voting weight Platform applies to this node's vote. Evonodes count 4×,
    /// regular masternodes 1× — enforced by drive-abci from the masternode
    /// list, not by anything the client sends.
    var voteWeight: UInt32 { isEvonode ? 4 : 1 }

    var displayName: String {
        let type = isEvonode
            ? String(localized: "Evonode",
                comment: "Name of a node type, on a label or badge: an evonode is a masternode that also runs Dash Platform. A noun, usually kept as Evonode.")
            : String(localized: "Masternode",
                comment: "Name of a node type, shown as a label or badge: a masternode is a server that holds collateral and serves the Dash network. A noun.")
        return "\(type) \(typeIndex)"
    }

    /// Block-explorer (reversed) hex of the pro_tx_hash, truncated for display.
    var shortProTxHash: String {
        let hex = proTxHash.reversed().map { String(format: "%02x", $0) }.joined()
        return String(hex.prefix(8)) + "…" + String(hex.suffix(8))
    }
}

// MARK: - MasternodeVoterRegistry

/// Resolves which of the wallet's masternodes can cast contested-username
/// votes, and derives their voting private keys on demand.
///
/// Injected rather than shared: the voting screens own one instance, and tests
/// (once the unit-test target builds again) can substitute a stub through
/// `VotingViewModel`'s initializer.
@MainActor
final class MasternodeVoterRegistry {

    private static let logger = AppLogger(category: "swift-sdk-migration.voting")

    init() {}

    /// Outcome of a votable-node resolution.
    struct Resolution {
        let nodes: [VoterNode]
        /// The answer cannot be trusted as exhaustive: the tracked nodes could
        /// not be read, or the keychain could not say whether a tracked node's
        /// voting key is stored, so a node this wallet can vote with may be
        /// missing from `nodes`.
        let mayBeIncomplete: Bool
        /// The wallet has active masternodes but no provider voting-key
        /// account, so none of its own nodes can vote from it. A lasting
        /// state of the wallet: no sync or retry changes it, and the list
        /// is still complete.
        let ownNodesCannotVote: Bool

        init(nodes: [VoterNode], mayBeIncomplete: Bool, ownNodesCannotVote: Bool = false) {
            self.nodes = nodes
            self.mayBeIncomplete = mayBeIncomplete
            self.ownNodesCannotVote = ownNodesCannotVote
        }

        static let empty = Resolution(nodes: [], mayBeIncomplete: false)
    }

    /// The SDK is running and the wallet's sync is done, so an empty
    /// ``votableNodes()`` is this wallet's answer rather than a list that is
    /// not there yet. The wallet's own masternodes come from its provider
    /// transactions, which the filter scan finds after the masternode list
    /// has synced, so the gate is the whole sync (`.syncDone`), not the
    /// masternode phase.
    var isNodeListSynced: Bool {
        SwiftDashSDKHost.shared.manager != nil && SwiftDashSDKHost.shared.wallet != nil
            && SyncingActivityMonitor.shared.state == .syncDone
    }

    /// The wallet's votable nodes, ordered by registration.
    ///
    /// A masternode is votable when all of the following hold:
    ///  - it is not revoked and its DML status is `.active` — Platform rejects
    ///    a vote from a node that is not in the current masternode list;
    ///  - it published a voting address;
    ///  - that address matches a key this wallet derives, so we can sign.
    ///
    /// Returns empty (not an error) when the wallet has no masternodes, when
    /// the SDK is not running, or when the sync has not found them yet — the
    /// caller checks ``isNodeListSynced`` to tell these apart.
    func votableNodes() -> Resolution {
        guard let manager = SwiftDashSDKHost.shared.manager,
              let walletId = SwiftDashSDKHost.shared.wallet?.walletId else {
            return .empty
        }

        let eligible = manager.masternodes(for: walletId)
            .filter { !$0.revoked && MasternodeStatus(rawValue: $0.status) == .active }
        // Tracked (wallet-independent) nodes vote too — resolve them
        // BEFORE any early return, or a wallet with no masternodes of its
        // own (the common case for tracking) could never vote.
        let (trackedNodes, trackedUnreadable) = trackedVotableNodes(
            excluding: Set(eligible.map(\.proTxHash)))
        guard !eligible.isEmpty else {
            return Resolution(nodes: trackedNodes, mayBeIncomplete: trackedUnreadable)
        }

        let resolution = MasternodeKeyUsage.resolveAddressIndexes(
            family: .voting,
            targets: Set(eligible.compactMap(\.votingAddress)))
        let indexByAddress = resolution.map

        let nodes = eligible
            .compactMap { masternode -> (PlatformMasternode, UInt32)? in
                guard let address = masternode.votingAddress else {
                    Self.logger.info(
                        "🗳️ VOTING :: skipping a node with no published voting address")
                    return nil
                }
                guard let index = indexByAddress[address] else {
                    Self.logger.info(
                        "🗳️ VOTING :: a registered voting address is not in this wallet's pool — not votable: \(address, privacy: .private)")
                    return nil
                }
                Self.logger.info(
                    "🗳️ VOTING :: matched a registered voting address at pool index \(index, privacy: .public): \(address, privacy: .private)")
                return (masternode, index)
            }
            .sorted { $0.0.orderIndex < $1.0.orderIndex }
            .map { masternode, index in
                VoterNode(
                    proTxHash: masternode.proTxHash,
                    isEvonode: masternode.isEvonode,
                    typeIndex: masternode.typeIndex,
                    serviceAddress: masternode.serviceAddress,
                    keySource: .walletIndex(index))
            }

        // Without a provider voting account no registration can match. An
        // unmatched node alone says nothing: its voting key may belong to
        // someone else.
        let ownNodesCannotVote = !resolution.hasProviderPool
        Self.logger.info(
            "🗳️ VOTING :: votable nodes=\(nodes.count, privacy: .public) of \(eligible.count, privacy: .public) active registrations providerPool=\(resolution.hasProviderPool, privacy: .public)")
        // Exclusion is by the wallet's ELIGIBLE set (not just the votable
        // subset): a wallet-registered node stays out of the tracked list
        // even when its derived key didn't resolve.
        return Resolution(
            nodes: nodes + trackedNodes, mayBeIncomplete: trackedUnreadable, ownNodesCannotVote: ownNodesCannotVote)
    }

    /// Tracked (wallet-independent) masternodes whose voting key the user
    /// attached on this device — votable with that key. A node already
    /// votable through the wallet is skipped (the derived key wins).
    /// See the static form for `unreadable`.
    private func trackedVotableNodes(excluding walletHashes: Set<Data>) -> (nodes: [VoterNode], unreadable: Bool) {
        guard let manager = SwiftDashSDKHost.shared.manager else { return ([], false) }
        let vault = TrackedMasternodeKeyVault()
        return Self.trackedVotableNodes(
            excluding: walletHashes,
            tracked: manager.trackedMasternodes,
            presence: { vault.keyPresence(for: $0, role: .voting) })
    }

    /// `unreadable` when the tracked nodes could not be read, or the keychain
    /// could not say whether some node's voting key is there: those nodes are
    /// left out, and the resolution must not read as complete.
    static func trackedVotableNodes(
        excluding walletHashes: Set<Data>,
        tracked: () throws -> [PlatformMasternode],
        presence: (Data) -> TrackedMasternodeKeyPresence
    ) -> (nodes: [VoterNode], unreadable: Bool) {
        let all: [PlatformMasternode]
        do {
            all = try tracked()
        } catch {
            logger.error("🗳️ VOTING :: could not read the tracked masternodes: \(error)")
            return ([], true)
        }
        let candidates = all.filter { node in
            !walletHashes.contains(node.proTxHash)
                && !node.revoked
                && MasternodeStatus(rawValue: node.status) == .active
        }
        let keys = votingKeys(of: candidates.map(\.proTxHash), presence: presence)
        let nodes = candidates
            .filter { keys.present.contains($0.proTxHash) }
            .map { node in
                VoterNode(
                    proTxHash: node.proTxHash,
                    isEvonode: node.isEvonode,
                    typeIndex: node.typeIndex,
                    serviceAddress: node.serviceAddress,
                    keySource: .trackedVault)
            }
        return (nodes, keys.unreadable)
    }

    /// Which of `nodes` have a voting key stored, and whether the keychain
    /// could not tell for some of them. A failed read is not proof the key is
    /// gone, so it never counts as absent.
    static func votingKeys(
        of nodes: [Data], presence: (Data) -> TrackedMasternodeKeyPresence
    ) -> (present: Set<Data>, unreadable: Bool) {
        var present: Set<Data> = []
        var unreadable = false
        for node in nodes {
            switch presence(node) {
            case .present: present.insert(node)
            case .absent: break
            case .unknown: unreadable = true
            }
        }
        return (present, unreadable)
    }

    /// The 32-byte voting private key for `node`.
    ///
    /// - Important: The caller must have passed `AuthenticationGate` first —
    ///   this returns spendable-equivalent key material and performs no prompt
    ///   of its own. The bytes are handed straight to the FFI, which zeroizes
    ///   its copy; keep the returned value's lifetime as short as possible.
    /// - Returns: `nil` when the provider-voting account cannot be derived
    ///   (wallet locked or not loaded) or the WIF fails to parse. Never
    ///   substitutes a placeholder.
    func votingPrivateKey(for node: VoterNode) -> Data? {
        let index: UInt32
        switch node.keySource {
        case .trackedVault:
            return trackedVotingPrivateKey(for: node)
        case .walletIndex(let walletIndex):
            index = walletIndex
        }
        guard let deriver = MasternodeProviderKeyDeriver(key: .voting) else {
            Self.logger.error("🗳️ VOTING :: no provider-voting deriver available")
            return nil
        }

        // The index came from joining the node's registered address against
        // the live pool; the key is resolved Rust-side from the running wallet
        // (platform#4338), which cross-checks it against the account xpub
        // before returning. So a key that does not match this node's registered
        // voting address cannot reach the signer — Platform would only be able
        // to report that as "no voter identity exists", which is
        // indistinguishable from a node that was never registered.
        Self.logger.info(
            "🗳️ VOTING :: signing with the key at pool index \(index, privacy: .public) for \(deriver.address(at: index) ?? "unknown address", privacy: .private)")

        guard let hex = deriver.privateKeyHex(at: index),
              let key = Data(hex: hex) else {
            Self.logger.error(
                "🗳️ VOTING :: failed to derive voting key at index \(index, privacy: .public)")
            return nil
        }
        guard key.count == 32 else {
            Self.logger.error(
                "🗳️ VOTING :: derived voting key has \(key.count, privacy: .public) bytes, expected 32")
            return nil
        }
        return key
    }

    /// The 32-byte voting key of a tracked node, from the keychain vault
    /// (WIF or hex, exactly as the user attached it). Same
    /// authenticate-first contract as the derived path.
    private func trackedVotingPrivateKey(for node: VoterNode) -> Data? {
        let vault = TrackedMasternodeKeyVault()
        guard let text = vault.key(for: node.proTxHash, role: .voting) else {
            Self.logger.error("🗳️ VOTING :: tracked node has no voting key in the vault")
            return nil
        }
        let key = WIFParser.parseWIF(text) ?? Data(hex: text)
        guard let key, key.count == 32 else {
            Self.logger.error("🗳️ VOTING :: the vaulted voting key is not a 32-byte WIF/hex key")
            return nil
        }
        Self.logger.info("🗳️ VOTING :: signing with a tracked node's vaulted voting key")
        return key
    }
}

// MARK: - Aggregate weight

extension Array where Element == VoterNode {
    /// Combined Platform voting weight of these nodes.
    var totalVoteWeight: UInt32 {
        reduce(UInt32(0)) { $0 &+ $1.voteWeight }
    }
}
