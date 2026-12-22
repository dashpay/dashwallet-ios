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

import Foundation
import SQLite

// MARK: - SwapOrderStatus

enum SwapOrderStatus: String, Equatable {
    case notStarted = "not_started"
    case pending = "pending"
    case swapping = "swapping"
    case completed = "completed"
    case refunded = "refunded"
    case failed = "failed"
    case unknown = "unknown"
    /// Terminal, neutral outcome for an order we could not confirm within the tracking window
    /// (24 h age-out). NOT a failure — funds may well have arrived; we simply stopped tracking.
    /// Only produced by the age-out path, never by the `/track` status mapping.
    case expired = "expired"

    var isTerminal: Bool {
        switch self {
        case .completed, .refunded, .failed, .expired: return true
        default: return false
        }
    }

    var isActive: Bool { !isTerminal }

    /// The provider's in-progress statuses.
    var isProviderProgress: Bool {
        switch self {
        case .pending, .swapping, .unknown: return true
        case .notStarted, .completed, .refunded, .failed, .expired: return false
        }
    }

    /// Maps a normalised track-status string + observed flag to a `SwapOrderStatus`.
    /// `isObserved = false` means the provider hasn't seen the inbound tx yet.
    static func from(trackStatus: String?, isObserved: Bool) -> SwapOrderStatus {
        guard isObserved else { return .notStarted }
        switch trackStatus {
        case "done":               return .completed
        case "refunded", "aborted": return .refunded
        case "failed":             return .failed
        case "swapping":           return .swapping
        case "pending":            return .pending
        case "not_started":        return .notStarted
        case "unknown":            return .unknown
        default:                   return .pending
        }
    }
}

// MARK: - SwapOrder

struct SwapOrder: RowDecodable, Equatable {
    /// Primary key.
    /// - Sell: DASH `txHashHexString` (Bitcoin-convention reversed hex, used for API tracking).
    /// - Buy:  deposit address (no local DASH tx at order creation time).
    var id: String
    var direction: String        // "sell" / "buy"
    var service: String          // "maya" / "swapkit"
    var provider: String?        // execution network / routing provider e.g. "Maya", "NEAR", "THORChain"
    var fromAsset: String        // "DASH" for Sell; sell asset for Buy
    var toAsset: String
    var toAddress: String        // destination crypto address (Sell) or user's Dash addr (Buy)
    var depositAddress: String?  // vault / deposit address — also used for NEAR track fallback
    var expectedToAmount: String?
    var actualToAmount: String?
    var status: SwapOrderStatus
    var outboundTxHash: String?  // outbound leg hash from /track (destination-chain tx for Sell;
                                 // incoming Dash tx for Buy once swap completes)
    var timestamp: Int64         // unix ms — order creation time
    var finalisedAt: Int64       // unix s; -1 = unknown / not yet finalised
    var lastChecked: Int64       // unix s — last time /track was polled
    var fromAmount: String?      // Buy: human-unit amount of `fromAsset` the user was asked to send
    var depositDeadline: Int64?  // Buy: unix s — the provider's own deadline for the deposit address
    var depositSeenAt: Int64?    // Buy: unix s — when the deposit was first known to exist: seen on
                                 // the source chain, proven by the provider's status, or paid out
    var providerDeniedAt: Int64? // Buy: unix s — the provider answered "no deposit" this long
                                 // after `depositSeenAt` that the order counts as stuck
    var depositMemo: String?     // Buy: memo the deposit must carry ("" = none, the address is
                                 // this order's alone; nil = unknown, saved before this field)
    var ownerWalletId: String?   // Buy: hex id of the wallet the order was made in (nil = unknown)
    var ownerNetwork: String?    // Buy: network that wallet was on (nil = unknown)
    var payoutNamedAt: Int64?    // Buy: unix s — when `outboundTxHash` was established as the
                                 // Dash payout: named by the provider, or found in the wallet
    var payoutCandidates: String? // Space-separated Buy candidate ids, grouped by accounting state.

    // MARK: - SQLite schema

    static let table = Table("swap_orders")
    static let colId = Expression<String>("id")
    static let colDirection = Expression<String>("direction")
    static let colService = Expression<String>("service")
    static let colProvider = Expression<String?>("provider")
    static let colFromAsset = Expression<String>("fromAsset")
    static let colToAsset = Expression<String>("toAsset")
    static let colToAddress = Expression<String>("toAddress")
    static let colDepositAddress = Expression<String?>("depositAddress")
    static let colExpectedToAmount = Expression<String?>("expectedToAmount")
    static let colActualToAmount = Expression<String?>("actualToAmount")
    static let colStatus = Expression<String>("status")
    static let colOutboundTxHash = Expression<String?>("outboundTxHash")
    static let colTimestamp = Expression<Int64>("timestamp")
    static let colFinalisedAt = Expression<Int64>("finalisedAt")
    static let colLastChecked = Expression<Int64>("lastChecked")
    static let colFromAmount = Expression<String?>("fromAmount")
    static let colDepositDeadline = Expression<Int64?>("depositDeadline")
    static let colDepositSeenAt = Expression<Int64?>("depositSeenAt")
    static let colProviderDeniedAt = Expression<Int64?>("providerDeniedAt")
    static let colDepositMemo = Expression<String?>("depositMemo")
    static let colOwnerWalletId = Expression<String?>("ownerWalletId")
    static let colOwnerNetwork = Expression<String?>("ownerNetwork")
    static let colPayoutNamedAt = Expression<Int64?>("payoutNamedAt")
    static let colPayoutCandidates = Expression<String?>("payoutCandidates")

    // MARK: - RowDecodable

    init(row: Row) {
        id = row[SwapOrder.colId]
        direction = row[SwapOrder.colDirection]
        service = row[SwapOrder.colService]
        provider = row[SwapOrder.colProvider]
        fromAsset = row[SwapOrder.colFromAsset]
        toAsset = row[SwapOrder.colToAsset]
        toAddress = row[SwapOrder.colToAddress]
        depositAddress = row[SwapOrder.colDepositAddress]
        expectedToAmount = row[SwapOrder.colExpectedToAmount]
        actualToAmount = row[SwapOrder.colActualToAmount]
        status = SwapOrderStatus(rawValue: row[SwapOrder.colStatus]) ?? .unknown
        outboundTxHash = row[SwapOrder.colOutboundTxHash]
        timestamp = row[SwapOrder.colTimestamp]
        finalisedAt = row[SwapOrder.colFinalisedAt]
        lastChecked = row[SwapOrder.colLastChecked]
        // `try?`, not the trapping subscript: these columns come from a later migration, and
        // a launch whose migration failed must not crash reading the orders it has. (Writes
        // still name these columns, so in that state they fail and are logged by the DAO.)
        fromAmount = (try? row.get(SwapOrder.colFromAmount)) ?? nil
        depositDeadline = (try? row.get(SwapOrder.colDepositDeadline)) ?? nil
        depositSeenAt = (try? row.get(SwapOrder.colDepositSeenAt)) ?? nil
        providerDeniedAt = (try? row.get(SwapOrder.colProviderDeniedAt)) ?? nil
        depositMemo = (try? row.get(SwapOrder.colDepositMemo)) ?? nil
        ownerWalletId = (try? row.get(SwapOrder.colOwnerWalletId)) ?? nil
        ownerNetwork = (try? row.get(SwapOrder.colOwnerNetwork)) ?? nil
        payoutNamedAt = (try? row.get(SwapOrder.colPayoutNamedAt)) ?? nil
        payoutCandidates = (try? row.get(SwapOrder.colPayoutCandidates)) ?? nil
    }

    // MARK: - Memberwise init

    init(
        id: String,
        direction: String,
        service: String,
        provider: String? = nil,
        fromAsset: String,
        toAsset: String,
        toAddress: String,
        depositAddress: String? = nil,
        expectedToAmount: String? = nil,
        actualToAmount: String? = nil,
        status: SwapOrderStatus = .notStarted,
        outboundTxHash: String? = nil,
        timestamp: Int64 = Int64(Date().timeIntervalSince1970 * 1000),
        finalisedAt: Int64 = -1,
        lastChecked: Int64 = Int64(Date().timeIntervalSince1970),
        fromAmount: String? = nil,
        depositDeadline: Int64? = nil,
        depositSeenAt: Int64? = nil,
        providerDeniedAt: Int64? = nil,
        depositMemo: String? = nil,
        ownerWalletId: String? = nil,
        ownerNetwork: String? = nil,
        payoutNamedAt: Int64? = nil,
        payoutCandidates: String? = nil
    ) {
        self.id = id
        self.direction = direction
        self.service = service
        self.provider = provider
        self.fromAsset = fromAsset
        self.toAsset = toAsset
        self.toAddress = toAddress
        self.depositAddress = depositAddress
        self.expectedToAmount = expectedToAmount
        self.actualToAmount = actualToAmount
        self.status = status
        self.outboundTxHash = outboundTxHash
        self.timestamp = timestamp
        self.finalisedAt = finalisedAt
        self.lastChecked = lastChecked
        self.fromAmount = fromAmount
        self.depositDeadline = depositDeadline
        self.depositSeenAt = depositSeenAt
        self.providerDeniedAt = providerDeniedAt
        self.depositMemo = depositMemo
        self.ownerWalletId = ownerWalletId
        self.ownerNetwork = ownerNetwork
        self.payoutNamedAt = payoutNamedAt
        self.payoutCandidates = payoutCandidates
    }
}

// MARK: - BuySwapPhase

/// What a Buy order looks like to the user. Derived from the stored fields, never stored
/// itself. The provider cannot tell "nothing was sent" from "sent, but not noticed", so the
/// second signal is the source chain itself — the deposit address holding the coin.
enum BuySwapPhase: Equatable {
    /// Order exists; no deposit on the source chain, none reported by the provider.
    case awaitingPayment
    /// The deposit is on the source chain; the provider has not picked it up yet, within the
    /// normal wait.
    case waitingForProvider
    /// The provider has seen the deposit and is working on it.
    case processing
    /// The deposit is on the source chain and the provider, asked more than
    /// `stuckAfterSeconds` later, answered that it does not see it.
    case stuck
    case completed
    case refunded
    case failed
    case expired
}

/// What the wallet's transactions say about a Buy order's Dash payout.
enum BuySwapWalletPayout {
    /// A transaction is assigned to the order.
    case inWallet
    /// Transactions that may be the completed order's are there — one for each completed
    /// order that shares them; which is whose, is not settled.
    case unsettled
    /// The bound wallet does not show the order's payout.
    case notFound
    /// No reading of the order's wallet at hand: it is not the one bound, or has not been
    /// looked at yet.
    case unknown
}

extension SwapOrder {
    /// How long a completed order keeps its own row while it is not known whether the Dash
    /// payout is in the wallet (`BuySwapWalletPayout.unknown`).
    static let completedRowSeconds: Int64 = 60 * 60

    /// How long after an order with a deposit on record expired a transaction may arrive and
    /// still be its payout; the order is completed when one is found.
    static let latePayoutSeconds: Int64 = 7 * 24 * 60 * 60

    /// How long past its window an order with funds in flight keeps being tracked. The same
    /// span as `latePayoutSeconds`: the provider may still refund or complete it days later.
    static let fundedGraceSeconds: Int64 = latePayoutSeconds


    /// How long a deposit may sit on the source chain unseen by the provider before the order
    /// is called stuck. Per source chain: the deposit address shows a balance as soon as the
    /// transfer is broadcast or mined, while the provider waits for confirmations — minutes
    /// on most chains, up to an hour and more on the slow proof-of-work ones.
    static func stuckAfterSeconds(forAsset asset: String) -> Int64 {
        switch chain(ofAsset: asset) {
        case "BTC", "BCH": return 90 * 60
        case "LTC", "DOGE", "ZEC": return 45 * 60
        default: return 10 * 60
        }
    }

    var stuckAfterSeconds: Int64 { SwapOrder.stuckAfterSeconds(forAsset: fromAsset) }

    /// The chain part of a SwapKit asset identifier, upper-cased: "ARB" of "ARB.USDT-0x…".
    static func chain(ofAsset asset: String) -> String? {
        asset.split(separator: ".").first.map { $0.uppercased() }
    }

    /// The source chain of the order's `fromAsset`.
    var fromChain: String? { SwapOrder.chain(ofAsset: fromAsset) }

    var isBuy: Bool { direction == "buy" }

    /// True for a Buy order saved before this version started recording the amount to send,
    /// the deposit and the owner with every order.
    var isLegacyRecord: Bool { isBuy && fromAmount == nil }

    /// `outboundTxHash` as a Dash transaction id — trimmed, lower-cased, 64 hex digits — or
    /// nil when it is empty or has another shape (an EVM hash with its `0x`, say).
    var dashShapedOutHash: String? { SwapOrder.dashTxId(from: outboundTxHash) }

    /// `hash` as a Dash transaction id — trimmed, lower-cased — when it is 64 hex digits.
    static func dashTxId(from hash: String?) -> String? {
        guard let hash = hash?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              hash.count == 64, hash.allSatisfy(\.isHexDigit) else { return nil }
        return hash
    }

    /// Whether a Buy order says which Dash transaction paid it out: the provider named it,
    /// or the tracker found it in the wallet. An order saved before this version may carry
    /// a hash from the deposit's chain there instead, so its hash names nothing for sure —
    /// until this version establishes it (`payoutNamedAt`).
    var namesItsPayout: Bool {
        isBuy && dashShapedOutHash != nil && (!isLegacyRecord || payoutNamedAt != nil)
    }

    /// Keep the original eight resolved matches and a separately bounded
    /// reserve for arrivals first observed without wallet accounting.
    static let maximumPayoutCandidates = 8
    static let maximumPendingPayoutCandidates = 8

    // Two spaces separate the resolved and pending groups. Older builds
    // split on spaces and ignore empty fields, so every id remains usable.
    // A legacy rewrite flattens the groups. The next wallet observation
    // can identify which of those hashes still await accounting.
    private static let candidateBoundary = "  "

    private var candidateGroups: (resolved: [String], pending: [String]) {
        let groups = (payoutCandidates ?? "").components(separatedBy: Self.candidateBoundary)
        var resolved: [String] = []
        var pending: [String] = []
        for (index, group) in groups.enumerated() {
            for token in group.split(separator: " ") {
                // Also read provisional ids saved by earlier PV16 builds.
                if token.hasPrefix("?") {
                    pending.append(String(token.dropFirst()))
                } else if index == 0 {
                    resolved.append(String(token))
                } else {
                    pending.append(String(token))
                }
            }
        }
        return (resolved, pending)
    }

    var pendingPayoutIds: Set<String> {
        Set(candidateGroups.pending)
    }

    /// Arrival survives mining or a restore. The matcher still checks direction
    /// and amount once the selected wallet's accounting is available.
    var inTimePayoutIds: Set<String> {
        let groups = candidateGroups
        return Set(groups.resolved + groups.pending)
    }

    /// Keep older matches first within each class. Promote a backfilled id
    /// without duplicating it, even when the list is already full.
    func payoutCandidates(adding txIds: [String], pending: [String] = []) -> String? {
        guard !txIds.isEmpty || !pending.isEmpty else { return nil }
        let groups = candidateGroups
        let resolved = Set(txIds)
        let provisional = Set(pending).subtracting(resolved)
        let recovered = groups.pending.isEmpty ? groups.resolved.filter { provisional.contains($0) } : []
        var kept = groups.resolved.filter { !recovered.contains($0) }
        // Promote existing arrivals before admitting newly seen matches.
        // A restored row may sort last because its timestamp changed.
        for id in groups.pending.filter({ resolved.contains($0) }) + txIds {
            guard kept.count < Self.maximumPayoutCandidates else { break }
            if !kept.contains(id) { kept.append(id) }
        }
        var waiting: [String] = []
        // A full resolved group cannot erase an original arrival. If a
        // backfilled id cannot move up, it stays eligible from the reserve.
        // The matcher always checks direction and amount against the live row.
        for id in groups.pending + recovered + pending {
            guard waiting.count < Self.maximumPendingPayoutCandidates else { break }
            if !kept.contains(id) && !waiting.contains(id) { waiting.append(id) }
        }
        var encoded = kept.joined(separator: " ")
        if !waiting.isEmpty {
            encoded += Self.candidateBoundary + waiting.joined(separator: " ")
        }
        return encoded == payoutCandidates ? nil : encoded
    }

    /// How long past its deadline an unpaid order is still given before it is let go: a
    /// transfer sent in the last minutes has to show up first, and on a slow chain that
    /// takes a while — twice the chain's stuck wait, an hour at least.
    var settleSeconds: Int64 { max(60 * 60, 2 * stuckAfterSeconds) }

    /// Whether the deposit can be recognised by the deposit address's balance: only when the
    /// order is known to carry no memo. With a memo the address is shared between orders and
    /// its balance says nothing about this one; an order saved before the memo was recorded
    /// is unknown, and unknown is not watched.
    var canWatchDepositAddress: Bool {
        guard isBuy, let depositMemo else { return false }
        return depositMemo.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Whether the order's deposit is known to exist. The tracker stamps `depositSeenAt`
    /// when the coin is on the deposit address, when the provider's own status proves it has
    /// the deposit, or when the payout is in the wallet. A status alone does not count:
    /// some provider answers are only mapped onto "refunded" or "pending".
    var hasDepositOnRecord: Bool { depositSeenAt != nil }

    var buyPhase: BuySwapPhase {
        switch status {
        case .completed: return .completed
        case .refunded: return .refunded
        case .failed: return .failed
        case .expired: return .expired
        case .pending, .swapping, .unknown: return .processing
        case .notStarted:
            guard depositSeenAt != nil else { return .awaitingPayment }
            // Stuck is the provider's answer, stamped by the tracker — not elapsed time: with
            // the app in the background or offline nobody asked, and an order that completed
            // meanwhile must not read as stuck until the next poll.
            return providerDeniedAt != nil ? .stuck : .waitingForProvider
        }
    }

    /// The active wallet's id, as orders record it.
    static var currentOwnerWalletId: String? { WalletEnvironment.activeWalletIdHex as String? }

    /// The active network, as orders record it.
    static var currentOwnerNetwork: String? { String(WalletEnvironment.networkKind.rawValue) }

    /// Whether the order belongs to the given wallet on the given network. An order saved
    /// before the owner was recorded is unknown and belongs to nobody.
    func isOwned(byWalletId walletId: String?, network: String?) -> Bool {
        guard let ownerWalletId, let ownerNetwork, let walletId, let network else { return false }
        return ownerWalletId == walletId && ownerNetwork == network
    }

    /// Whether the order is known to belong to another wallet or network than the given one.
    /// That wallet's transactions say nothing about such an order. Each half of the owner is
    /// compared when it is recorded; an order saved before the owner was recorded is not
    /// known to be anybody else's.
    func isForeign(toWalletId walletId: String?, network: String?) -> Bool {
        if let ownerNetwork, ownerNetwork != network { return true }
        if let ownerWalletId, ownerWalletId != walletId { return true }
        return false
    }

    /// Whether a Dash payout for this order can still turn up: not once the provider has
    /// ended it without one. An expired order still can when its deposit is on record —
    /// expiry is us no longer asking, and a deposit handed to the provider later is paid out
    /// all the same; the tracker completes the order when it is. Which transactions it may
    /// still take is bounded by their arrival (`SwapBuyTransactionMatcher.latestPayoutDate`),
    /// not by when anybody looks. An expired order nobody paid must not claim an unrelated
    /// later receive of a similar amount, but a payout that was there as it was let go and
    /// had not been read yet is still its own: it is bounded to that moment by when the
    /// transaction reached the wallet (`SwapBuyTransactionMatcher.arrival`), however much
    /// later the wallet is looked at.
    var mayStillBePaidOut: Bool {
        // An order saved before deposits were recorded has no such record to judge by. It
        // keeps what it had: any of them could be matched to its payout, whatever its status
        // — otherwise payouts already labelled "Converted" would lose the label on upgrade.
        guard !isLegacyRecord else { return true }
        switch status {
        case .refunded, .failed: return false
        case .expired: return finalisedAt > 0
        case .notStarted, .pending, .swapping, .unknown, .completed: return true
        }
    }

    /// Whether the order is a history row of its own: only an order whose deposit is on
    /// record — an unpaid one is shown nowhere, whatever status it ends in — and only
    /// while its Dash payout is not in the wallet. Once that transaction is there it is the
    /// row, labelled by `SwapOrderMetadataProvider`.
    ///
    /// A completed order keeps its row until the wallet shows the payout, however long
    /// that takes: the provider reporting it is not the wallet having it. It gives the row
    /// up when the payout is assigned to it, and also when the completed orders it shares
    /// transactions with have one each without it being settled which is whose — the
    /// provider says the order was paid, and the Dash is in the list. While there is no
    /// reading of the wallet at all (`.unknown`) the row is shown for
    /// `completedRowSeconds` after completion only, so that every finished swap does not
    /// reappear for a moment each time the list is built before the wallet is bound. A
    /// bound wallet whose store could not be read is not that case: it reads as holding
    /// no payout, and the row stays.
    func isBuyHistoryRow(walletPayout: BuySwapWalletPayout, now: Date = Date()) -> Bool {
        guard isBuy, hasDepositOnRecord, walletPayout != .inWallet else { return false }
        switch buyPhase {
        case .waitingForProvider, .processing, .stuck, .refunded, .failed, .expired: return true
        case .completed:
            switch walletPayout {
            case .inWallet, .unsettled: return false
            case .notFound: return true
            case .unknown:
                return finalisedAt > 0
                    && Int64(now.timeIntervalSince1970) - finalisedAt <= SwapOrder.completedRowSeconds
            }
        case .awaitingPayment: return false
        }
    }
}
