//
//  EvonodeStatusViewModel.swift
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

// MARK: - Display model

/// One label/value line of the status report.
struct EvonodeStatusRow: Identifiable, Equatable {
    enum Style: Equatable {
        /// Short value, trailing-aligned.
        case value
        /// Long hex / URI — monospaced block, tap to copy.
        case copyable
    }

    let id: String
    let label: String
    let value: String
    let style: Style
}

/// One titled group of rows, in the node's own grouping (version, node,
/// chain, network, state sync, time).
struct EvonodeStatusSection: Identifiable, Equatable {
    let id: String
    let title: String
    let footer: String?
    let rows: [EvonodeStatusRow]
}

// MARK: - EvonodeStatusViewModel

/// Asks ONE evonode for its DAPI `getStatus` self-report and lays out every
/// field it returned for `EvonodeStatusScreen`.
///
/// Nothing is requested until `request()` runs — the screen is reached only
/// through an explicit "Request status" tap, and the request goes to that
/// node alone (`PlatformMasternode.platformDAPIAddress`), not through the
/// SDK's address list. The report is unproved by nature: it is the node
/// describing itself, so it is shown as diagnostics, never folded into
/// wallet state.
@MainActor
final class EvonodeStatusViewModel: ObservableObject {
    enum Phase: Equatable {
        case idle
        case loading
        case loaded
        /// `detail` is the underlying SDK / transport message, shown small
        /// under the headline — this is a diagnostics screen.
        case failed(title: String, detail: String?)
    }

    let masternode: PlatformMasternode
    /// `https://<host>:<platform HTTP port>` the request is sent to, or `nil`
    /// when the aggregation doesn't know the node's service address or
    /// platform port (then `request()` fails without touching the network).
    let address: String?

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var sections: [EvonodeStatusSection] = []
    @Published private(set) var receivedAt: Date?

    init(masternode: PlatformMasternode) {
        self.masternode = masternode
        address = masternode.platformDAPIAddress
    }

    var isLoading: Bool { phase == .loading }

    /// Send the request (or send it again). The FFI call is blocking — it
    /// runs off the main actor.
    func request() async {
        guard phase != .loading else { return }
        guard let address else {
            phase = .failed(
                title: String(localized: "This evonode's DAPI address isn't known, so it can't be asked for its status.",
                    comment: "Masternodes › Node status: error when the address of the evonode's Platform API (DAPI) is unknown. Keep DAPI as is."),
                detail: nil)
            return
        }
        guard let sdk = SwiftDashSDKHost.shared.sdk else {
            phase = .failed(title: String(localized: "Platform SDK not ready",
                comment: "Masternodes › Node status: error when the app's Dash Platform connection has not started yet. SDK = software library."), detail: nil)
            return
        }

        phase = .loading
        do {
            let status = try await Task.detached(priority: .userInitiated) {
                try sdk.getEvonodeStatus(address: address)
            }.value
            let now = Date()
            receivedAt = now
            sections = Self.sections(for: status, masternode: masternode, address: address, receivedAt: now)
            phase = .loaded
        } catch {
            phase = Self.failure(for: error)
        }
    }

    // MARK: Failure copy

    private static func failure(for error: Error) -> Phase {
        guard let sdkError = error as? SDKError else {
            return .failed(
                title: String(localized: "Couldn't get the evonode's status.",
                    comment: "Masternodes › Node status: error title when the evonode's status could not be fetched for an unknown reason."),
                detail: error.localizedDescription)
        }
        switch sdkError {
        case .timeout(let detail):
            return .failed(
                title: String(localized: "The evonode didn't answer in time.",
                    comment: "Masternodes › Node status: error title when the evonode (a Dash Platform server) did not answer before the timeout."),
                detail: detail)
        case .networkError(let detail):
            return .failed(
                title: String(localized: "Couldn't reach the evonode.",
                    comment: "Masternodes › Node status: error title when the app could not connect to the evonode (a Dash Platform server)."),
                detail: detail)
        case .serializationError(let detail):
            return .failed(
                title: String(localized: "The evonode's answer couldn't be read.",
                    comment: "Masternodes › Node status: error title when the evonode answered but its answer was in a form the app could not read."),
                detail: detail)
        case .invalidParameter(let detail), .invalidState(let detail), .protocolError(let detail),
             .cryptoError(let detail), .notFound(let detail), .notImplemented(let detail),
             .internalError(let detail), .unknown(let detail),
             .stateTransitionResultUnconfirmed(let detail), .identityCreateKeysRefused(let detail),
             .consensusRejection(_, let detail):
            return .failed(
                title: String(localized: "Couldn't get the evonode's status.",
                    comment: "Masternodes › Node status: error title when the evonode's status could not be fetched for an unknown reason."),
                detail: detail)
        }
    }

    // MARK: Layout

    /// Every field of the report, grouped as the node groups them. Optional
    /// fields the node omitted read "Not reported" — never a zero that looks
    /// like data.
    static func sections(
        for status: EvonodeStatus,
        masternode: PlatformMasternode,
        address: String,
        receivedAt: Date
    ) -> [EvonodeStatusSection] {
        var sections: [EvonodeStatusSection] = []

        sections.append(EvonodeStatusSection(
            id: "request",
            title: String(localized: "Request", comment: "Masternodes › Node status: section title, a noun: the request sent to the evonode (address asked and time received)."),
            footer: String(localized: "The node's own report, unverified — what it says about itself, not what the network has agreed on.",
                comment: "Masternodes › Node status: note under the Request section: the values are what the evonode says about itself and have not been checked by the network."),
            rows: [
                EvonodeStatusRow(id: "address", label: String(localized: "Asked", comment: "Evonode status: the DAPI address the request went to"), value: address, style: .copyable),
                EvonodeStatusRow(id: "received", label: String(localized: "Received",
                    comment: "Tools › Evonode status: row title, when the node's answer was received. Received: an adjective."), value: dateTime(receivedAt), style: .value),
            ]))

        // Software versions
        let software = status.version.software
        sections.append(EvonodeStatusSection(
            id: "software",
            title: String(localized: "Software", comment: "Masternodes › Node status: section title, a noun: the software versions the evonode runs."),
            footer: nil,
            rows: [
                valueRow("dapi", String(localized: "DAPI",
                    comment: "Node status: row in Software: version of DAPI, the evonode's Platform API service. Keep DAPI as is."), software?.dapi),
                valueRow("drive", String(localized: "Drive",
                    comment: "Node status: row in Software: version of Drive, the Platform storage service. Keep Drive as is."), software?.drive),
                valueRow("tenderdash", String(localized: "Tenderdash",
                    comment: "Node status: row in Software: version of Tenderdash, the Platform consensus engine. Keep the name."), software?.tenderdash),
            ]))

        // Protocol versions
        let protocolVersions = status.version.protocol
        sections.append(EvonodeStatusSection(
            id: "protocol",
            title: String(localized: "Protocol versions", comment: "Masternodes › Node status: section title: the protocol version numbers the evonode reports."),
            footer: nil,
            rows: [
                valueRow("td-p2p", String(localized: "Tenderdash P2P",
                    comment: "Node status: row: protocol version of Tenderdash peer-to-peer links. Keep Tenderdash, P2P."), protocolVersions?.tenderdash.map { number($0.p2p) }),
                valueRow("td-block", String(localized: "Tenderdash block",
                    comment: "Node status: row: block protocol version of Tenderdash (consensus engine). Keep the name."), protocolVersions?.tenderdash.map { number($0.block) }),
                valueRow("drive-current", String(localized: "Drive current",
                    comment: "Node status: row: the protocol version Drive runs now. Keep Drive (Platform storage)."), protocolVersions?.drive.map { number($0.current) }),
                valueRow("drive-latest", String(localized: "Drive latest",
                    comment: "Node status: row: newest protocol version Drive supports. Keep Drive (Platform storage)."), protocolVersions?.drive.map { number($0.latest) }),
                valueRow("drive-next", String(localized: "Drive next epoch",
                    comment: "Node status: row: Drive's protocol version from the next epoch (Platform period)."), protocolVersions?.drive.map { number($0.nextEpoch) }),
            ]))

        // Node
        sections.append(EvonodeStatusSection(
            id: "node",
            title: String(localized: "Node", comment: "Tools › Masternodes › Evonode status: header of the section with the evonode's node ID and identity check. A noun."),
            footer: nil,
            rows: [
                hexRow("node-id", String(localized: "Node ID",
                    comment: "Masternodes › Node status: row title: the evonode's network identifier, shown as a hex string. ID = identifier."), status.node.id),
                hexRow("protx", "proTxHash", status.node.proTxHash),
                EvonodeStatusRow(
                    id: "identity",
                    label: String(localized: "Identity check",
                        comment: "Masternodes › Node status: row title; the value says whether the node's reported identity matches the evonode the user opened."),
                    value: identityCheck(reported: status.node.proTxHash, masternode: masternode),
                    style: .value),
            ]))

        // Chain
        let chain = status.chain
        sections.append(EvonodeStatusSection(
            id: "chain",
            title: String(localized: "Chain", comment: "Masternodes › Node status: section title, a noun: the state of the evonode's Platform blockchain."),
            footer: nil,
            rows: [
                EvonodeStatusRow(id: "catching-up", label: String(localized: "Catching up",
                    comment: "Node status: row, Yes or No: whether the evonode is still downloading blocks."), value: yesNo(chain.catchingUp), style: .value),
                EvonodeStatusRow(id: "latest-height", label: String(localized: "Latest block height",
                    comment: "Masternodes › Node status: row title: the number of the newest block the evonode has."), value: number(chain.latestBlockHeight), style: .value),
                EvonodeStatusRow(id: "earliest-height", label: String(localized: "Earliest block height",
                    comment: "Masternodes › Node status: row title: the number of the oldest block the evonode keeps."), value: number(chain.earliestBlockHeight), style: .value),
                EvonodeStatusRow(id: "max-peer-height", label: String(localized: "Max peer block height",
                    comment: "Node status: row: highest block number among the evonode's peers. Max = maximum."), value: number(chain.maxPeerBlockHeight), style: .value),
                valueRow("core-locked", String(localized: "Core chain-locked height",
                    comment: "Node status: row: newest Dash Core block locked by a ChainLock (final). Core = main chain."), chain.coreChainLockedHeight.map { number($0) }),
                hexRow("latest-block-hash", String(localized: "Latest block hash",
                    comment: "Masternodes › Node status: row title: the hash (identifier) of the newest block the evonode has."), chain.latestBlockHash),
                hexRow("latest-app-hash", String(localized: "Latest app hash",
                    comment: "Masternodes › Node status: row title: the app hash of the newest block, a fingerprint of the Platform state after that block."), chain.latestAppHash),
                hexRow("earliest-block-hash", String(localized: "Earliest block hash",
                    comment: "Masternodes › Node status: row title: the hash (identifier) of the oldest block the evonode keeps."), chain.earliestBlockHash),
                hexRow("earliest-app-hash", String(localized: "Earliest app hash",
                    comment: "Node status: row: app hash of the oldest block kept, a fingerprint of the Platform state after it."), chain.earliestAppHash),
            ]))

        // Network
        let network = status.network
        sections.append(EvonodeStatusSection(
            id: "network",
            title: String(localized: "Network",
                comment: "Masternodes › Node status: section title, a noun: the evonode's peer-to-peer network connection (chain ID, peers, listening)."),
            footer: nil,
            rows: [
                valueRow("chain-id", String(localized: "Chain ID",
                    comment: "Node status: row: identifier of the Platform chain the evonode is on. ID = identifier."), network.chainId.isEmpty ? nil : network.chainId),
                EvonodeStatusRow(id: "peers", label: String(localized: "Peers",
                    comment: "Masternodes › Node status: row title, a noun: how many other nodes the evonode is connected to."), value: number(network.peersCount), style: .value),
                EvonodeStatusRow(id: "listening", label: String(localized: "Listening",
                    comment: "Node status: row, Yes or No: whether the evonode accepts incoming connections."), value: yesNo(network.listening), style: .value),
            ]))

        // State sync
        let sync = status.stateSync
        sections.append(EvonodeStatusSection(
            id: "state-sync",
            title: String(localized: "State sync",
                comment: "Masternodes › Node status: section title: progress of state sync, which downloads a snapshot of the Platform state instead of every block."),
            footer: nil,
            rows: [
                EvonodeStatusRow(id: "synced-time", label: String(localized: "Total synced time",
                    comment: "Node status: row in State sync: how long the state sync has run in total."), value: nanoseconds(sync.totalSyncedTime), style: .value),
                EvonodeStatusRow(id: "remaining-time", label: String(localized: "Remaining time",
                    comment: "Node status: row in State sync: how long the state sync still needs to run."), value: nanoseconds(sync.remainingTime), style: .value),
                EvonodeStatusRow(id: "snapshots", label: String(localized: "Total snapshots",
                    comment: "Node status: row in State sync: how many state snapshots the evonode found."), value: number(sync.totalSnapshots), style: .value),
                EvonodeStatusRow(id: "chunk-avg", label: String(localized: "Chunk process avg time",
                    comment: "Node status: row in State sync: average time to process one snapshot chunk."), value: nanoseconds(sync.chunkProcessAvgTime), style: .value),
                EvonodeStatusRow(id: "snapshot-height", label: String(localized: "Snapshot height",
                    comment: "Node status: row in State sync: the block number the snapshot was taken at."), value: number(sync.snapshotHeight), style: .value),
                EvonodeStatusRow(id: "snapshot-chunks", label: String(localized: "Snapshot chunks",
                    comment: "Node status: row in State sync: how many chunks (pieces) the snapshot has."), value: number(sync.snapshotChunksCount), style: .value),
                EvonodeStatusRow(id: "backfilled", label: String(localized: "Backfilled blocks",
                    comment: "Node status: row in State sync: older blocks filled in after the snapshot."), value: number(sync.backfilledBlocks), style: .value),
                EvonodeStatusRow(id: "backfill-total", label: String(localized: "Backfill blocks total",
                    comment: "Node status: row in State sync: older blocks to fill in after the snapshot, total."), value: number(sync.backfillBlocksTotal), style: .value),
            ]))

        // Time — the SDK's `*Date` accessors resolve the per-field units
        // (and Drive's `0` = unknown) so these never show 1970.
        let time = status.time
        sections.append(EvonodeStatusSection(
            id: "time",
            title: String(localized: "Time", comment: "Tools › Evonode status: section title, a noun: the node's clock and latest block times."),
            footer: nil,
            rows: [
                valueRow("local", String(localized: "Node clock",
                    comment: "Masternodes › Node status: row title in the Time section: the current date and time on the evonode's own clock."), time.localDate.map(dateTime)),
                valueRow("block-time", String(localized: "Latest block",
                    comment: "Masternodes › Node status: row title in the Time section: the date and time of the newest block."), time.blockDate.map(dateTime)),
                valueRow("genesis", String(localized: "Genesis",
                    comment: "Masternodes › Node status: row in the Time section: date and time of the genesis (first) block of the chain."), time.genesisDate.map(dateTime)),
                valueRow("epoch", String(localized: "Epoch",
                    comment: "Masternodes › Node status: row in the Time section: number of the current epoch, a fixed period of Platform blocks."), time.epoch.map { number($0) }),
            ]))

        return sections
    }

    /// "Matches this evonode" when the node reports the proTxHash of the
    /// masternode being viewed — in either byte order, since the app stores
    /// wire order and explorers show it reversed — "differs" when it names
    /// another masternode (the IP now serves a different node), and "Not
    /// reported" for a full node / missing field.
    private static func identityCheck(reported: String?, masternode: PlatformMasternode) -> String {
        guard let reported, !reported.isEmpty else { return notReported }
        let lowered = reported.lowercased()
        let wireHex = masternode.proTxHash.map { String(format: "%02x", $0) }.joined()
        if lowered == masternode.proTxHashHex || lowered == wireHex {
            return String(localized: "Matches this evonode",
                comment: "Masternodes › Node status: value of the Identity check row: the identity the node reports is the evonode the user opened.")
        }
        return String(localized: "Differs from this evonode",
            comment: "Masternodes › Node status: value of the Identity check row: the identity the node reports is not the evonode the user opened.")
    }

    // MARK: Formatting

    static let notReported = String(localized: "Not reported", comment: "Evonode status: the node omitted this field")

    private static func valueRow(_ id: String, _ label: String, _ value: String?) -> EvonodeStatusRow {
        EvonodeStatusRow(id: id, label: label, value: value ?? notReported, style: .value)
    }

    /// Hex hashes/ids are copyable blocks; an empty / absent one is a plain
    /// "Not reported" line.
    private static func hexRow(_ id: String, _ label: String, _ hex: String?) -> EvonodeStatusRow {
        guard let hex, !hex.isEmpty else {
            return EvonodeStatusRow(id: id, label: label, value: notReported, style: .value)
        }
        return EvonodeStatusRow(id: id, label: label, value: hex, style: .copyable)
    }

    private static let numberFormatter: NumberFormatter = {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        return formatter
    }()

    private static func number<N: BinaryInteger>(_ value: N) -> String {
        numberFormatter.string(from: NSNumber(value: Int64(clamping: value))) ?? "\(value)"
    }

    private static func yesNo(_ value: Bool) -> String {
        value
            ? String(localized: "Yes", comment: "Tools › Evonode status: value of a yes/no row, an answer: the condition is true.")
            : String(localized: "No", comment: "Tools › Evonode status: value of a yes/no row, an answer: the condition is false.")
    }

    private static let dateTimeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .medium
        return formatter
    }()

    private static func dateTime(_ date: Date) -> String {
        dateTimeFormatter.string(from: date)
    }

    private static let durationFormatter: DateComponentsFormatter = {
        let formatter = DateComponentsFormatter()
        formatter.allowedUnits = [.day, .hour, .minute, .second]
        formatter.unitsStyle = .abbreviated
        formatter.maximumUnitCount = 3
        return formatter
    }()

    /// Tenderdash state-sync timings are Go `time.Duration`s — integer
    /// nanoseconds on the wire.
    private static func nanoseconds(_ value: UInt64) -> String {
        guard value > 0 else { return number(0) }
        let seconds = TimeInterval(value) / 1_000_000_000
        if seconds < 1 {
            return String(format: String(localized: "%.3f s",
                comment: "Masternodes › Node status: a duration shorter than a second. %.3f = the number of seconds with three decimals; s = seconds, abbreviated."), seconds)
        }
        return durationFormatter.string(from: seconds) ?? String(format: String(localized: "%.0f s",
            comment: "Masternodes › Node status: a duration in whole seconds. %.0f = the number of seconds; s = seconds, abbreviated."), seconds)
    }
}
