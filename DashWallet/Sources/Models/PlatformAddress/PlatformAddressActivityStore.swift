//
//  PlatformAddressActivityStore.swift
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
//  App-owned ledger of observed incoming Platform-address payments.
//
//  Platform (DIP-17) address history has no SDK-persisted event stream:
//  the BLAST sync surfaces only absolute per-address balances (and its
//  per-pass sync event carries aggregate counters, no per-address
//  entries). So a third party paying one of the wallet's Platform
//  addresses changed the balance with NOTHING in the home history —
//  confusing. This store closes that gap observationally: after every
//  BLAST pass the recorder diffs per-address balances against a
//  persisted baseline and records increases as "received" activity.
//
//  Honest limits, by design:
//  - Rows are stamped with the OBSERVATION time (no block attribution
//    is available), so history begins at install time and a payment
//    that lands while the app is closed is recorded at next launch.
//  - Increases caused by the wallet's own internal moves are
//    suppressed so they don't double-show next to their existing
//    history rows (shielded-unshield row / core top-up row). The
//    unshield match is exact (destination address + net amount); the
//    asset-lock top-up match is by recipient address hash. Anything
//    not attributable to an own operation records as received.
//

import Foundation
import SQLite
import SQLiteMigrationManager
import SwiftData
import SwiftDashSDK

extension Notification.Name {
    /// Posted after the recorder inserts at least one received-activity
    /// row; the home history reloads on it.
    static let platformAddressActivityRecorded = Notification.Name("DWPlatformAddressActivityRecorded")
}

// MARK: - Units

/// Platform-address balances arrive from the SDK in credits (1e11/DASH),
/// while the app's transaction/history presentation uses duffs (1e8/DASH).
/// Convert once at the recorder boundary so every persisted baseline and
/// activity value has the unit promised by its API.
struct PlatformAddressActivityUnitPolicy {
    static let creditsPerDuff: UInt64 = 1_000

    static func duffs(fromCredits credits: UInt64) -> Int64 {
        Int64(clamping: credits / creditsPerDuff)
    }

    /// A first observation is a complete baseline, including zero-balance
    /// addresses. Omitting zeroes leaves an all-zero wallet looking perpetually
    /// uninitialized and causes its first payment to be swallowed as seeding.
    static func initialBaselineBalances(
        addresses: [DerivedPlatformAddress]
    ) -> [String: Int64] {
        Dictionary(
            addresses.map { ($0.address, duffs(fromCredits: $0.balance)) },
            uniquingKeysWith: { _, latest in latest })
    }

    /// True when an observed balance increase is explainable by an own
    /// unshield of `creditedAmountCredits`: the delta equals the credited
    /// principal, or is SMALLER — an own follow-on spend (e.g. the
    /// shielded identity top-up claims most of the landed credits before
    /// the next sync observes the address) shrinks the net delta below
    /// the principal, but the remainder is still the own operation's
    /// residue, not an external payment.
    static func unshieldCoversDelta(
        creditedAmountCredits: UInt64,
        observedDeltaDuffs: Int64
    ) -> Bool {
        observedDeltaDuffs > 0
            && observedDeltaDuffs <= duffs(fromCredits: creditedAmountCredits)
    }

    static func isOwnUnshieldCandidate(
        kindTag: Int,
        counterpartyLength: Int
    ) -> Bool {
        counterpartyLength == 21
            && kindTag == ShieldedActivityItem.Kind.unshield.rawValue
    }

    /// Same destination address AND the delta is covered by the credited
    /// principal (see `unshieldCoversDelta`). Known blind spot, accepted:
    /// an external payment landing on the SAME fresh address inside the
    /// own-operation window with a delta ≤ the principal would be
    /// suppressed too — the previous exact-match rule had the equivalent
    /// blind spot for payments that exactly equalled the principal.
    static func unshieldResidueMatches(
        destinationAddress: String,
        observedAddress: String,
        creditedAmountCredits: UInt64,
        observedDeltaDuffs: Int64
    ) -> Bool {
        destinationAddress == observedAddress
            && unshieldCoversDelta(
                creditedAmountCredits: creditedAmountCredits,
                observedDeltaDuffs: observedDeltaDuffs)
    }
}

// MARK: - Record

struct PlatformAddressActivityRecord: Identifiable {
    let id: Int64
    let walletId: Data
    let networkRaw: Int64
    let address: String
    /// Observed balance increase, in duffs.
    let amountDuffs: Int64
    let balanceAfterDuffs: Int64
    let observedAt: Date
}

// MARK: - Tables

enum PlatformAddressActivitySchema {
    /// Latest known per-address balance — the diff baseline. One row per
    /// (wallet, network, address); silently updated for decreases and
    /// own-operation increases so only genuine receives reach `activity`.
    static let baseline = Table("platform_address_baseline")
    /// Observed incoming payments (append-only).
    static let activity = Table("platform_address_activity")

    static let colId = SQLite.Expression<Int64>("id")
    static let colWalletId = SQLite.Expression<Data>("wallet_id")
    static let colNetwork = SQLite.Expression<Int64>("network")
    static let colAddress = SQLite.Expression<String>("address")
    static let colBalance = SQLite.Expression<Int64>("balance")
    static let colAmount = SQLite.Expression<Int64>("amount")
    static let colBalanceAfter = SQLite.Expression<Int64>("balance_after")
    static let colObservedAt = SQLite.Expression<Double>("observed_at")
    static let colUpdatedAt = SQLite.Expression<Double>("updated_at")
}

struct AddPlatformAddressActivityTables: Migration {
    var version: Int64 = 20260717160000

    func migrateDatabase(_ db: Connection) throws {
        typealias S = PlatformAddressActivitySchema
        try db.run(S.baseline.create(ifNotExists: true) { t in
            t.column(S.colWalletId)
            t.column(S.colNetwork)
            t.column(S.colAddress)
            t.column(S.colBalance)
            t.column(S.colUpdatedAt)
            t.unique(S.colWalletId, S.colNetwork, S.colAddress)
        })
        try db.run(S.activity.create(ifNotExists: true) { t in
            t.column(S.colId, primaryKey: .autoincrement)
            t.column(S.colWalletId)
            t.column(S.colNetwork)
            t.column(S.colAddress)
            t.column(S.colAmount)
            t.column(S.colBalanceAfter)
            t.column(S.colObservedAt)
        })
        try db.run(S.activity.createIndex(S.colWalletId, S.colNetwork, ifNotExists: true))
    }
}

/// Correct the first recorder schema, which stored SDK credits in columns
/// documented and rendered as duffs.
///
/// Dividing existing observations is lossless for wallet-originated amounts
/// (all public transfer amounts are whole duffs). A fresh install runs this
/// immediately after creating empty activity tables.
///
/// Keep this version stable: prerelease builds briefly used the same migration
/// for an app-owned reconciliation table. Reusing the version prevents those
/// test installs from dividing their activity rows a second time; the now-dead
/// table is harmless and no longer read.
struct NormalizePlatformAddressActivityUnits: Migration {
    var version: Int64 = 20260727140000

    func migrateDatabase(_ db: Connection) throws {
        try db.run("UPDATE platform_address_baseline SET balance = balance / 1000")
        try db.run("""
            UPDATE platform_address_activity
            SET amount = amount / 1000,
                balance_after = balance_after / 1000
            """)
    }
}

// MARK: - DAO

final class PlatformAddressActivityDAO {
    static let shared = PlatformAddressActivityDAO()

    private var db: Connection { DatabaseConnection.shared.db }

    /// Baseline balances (duffs) per address for the wallet+network.
    /// Empty means "never observed" — the recorder then seeds silently.
    func baselineBalances(walletId: Data, networkRaw: Int64) -> [String: Int64] {
        typealias S = PlatformAddressActivitySchema
        var result: [String: Int64] = [:]
        let query = S.baseline
            .filter(S.colWalletId == walletId && S.colNetwork == networkRaw)
        if let rows = try? db.prepare(query) {
            for row in rows {
                result[row[S.colAddress]] = row[S.colBalance]
            }
        }
        return result
    }

    func upsertBaseline(walletId: Data, networkRaw: Int64, address: String, balanceDuffs: Int64) {
        typealias S = PlatformAddressActivitySchema
        _ = try? db.run(S.baseline.insert(
            or: .replace,
            S.colWalletId <- walletId,
            S.colNetwork <- networkRaw,
            S.colAddress <- address,
            S.colBalance <- balanceDuffs,
            S.colUpdatedAt <- Date().timeIntervalSince1970))
    }

    func insertActivity(
        walletId: Data,
        networkRaw: Int64,
        address: String,
        amountDuffs: Int64,
        balanceAfterDuffs: Int64
    ) {
        typealias S = PlatformAddressActivitySchema
        _ = try? db.run(S.activity.insert(
            S.colWalletId <- walletId,
            S.colNetwork <- networkRaw,
            S.colAddress <- address,
            S.colAmount <- amountDuffs,
            S.colBalanceAfter <- balanceAfterDuffs,
            S.colObservedAt <- Date().timeIntervalSince1970))
    }

    /// Stable append-only position for an attended receive-session snapshot.
    /// Row IDs are used instead of wall-clock observation timestamps.
    ///
    /// 0 when the wallet has no activity yet; nil when the read failed. The
    /// two must stay apart: a cursor of 0 admits every row as new, which is
    /// right for an empty table and wrong for one that could not be read.
    func latestActivityId(walletId: Data, networkRaw: Int64) -> Int64? {
        typealias S = PlatformAddressActivitySchema
        let query = S.activity
            .select(S.colId)
            .filter(S.colWalletId == walletId && S.colNetwork == networkRaw)
            .order(S.colId.desc)
            .limit(1)
        do {
            return try db.pluck(query)?[S.colId] ?? 0
        } catch {
            return nil
        }
    }

    /// New activity for one frozen receive address, oldest first so a burst is
    /// presented deterministically.
    func activities(
        walletId: Data,
        networkRaw: Int64,
        address: String,
        afterId: Int64
    ) -> [PlatformAddressActivityRecord] {
        typealias S = PlatformAddressActivitySchema
        let query = S.activity
            .filter(
                S.colWalletId == walletId &&
                    S.colNetwork == networkRaw &&
                    S.colAddress == address &&
                    S.colId > afterId)
            .order(S.colId.asc)
        return records(for: query)
    }

    /// Received-activity rows for the wallet+network observed at or after
    /// `since`, newest first, at most `limit` of them — the window and the cap
    /// applied in the query, for a caller that scans on every signal.
    func activities(
        walletId: Data,
        networkRaw: Int64,
        since: Date,
        limit: Int,
        offset: Int = 0
    ) -> [PlatformAddressActivityRecord] {
        typealias S = PlatformAddressActivitySchema
        let query = S.activity
            .filter(
                S.colWalletId == walletId &&
                    S.colNetwork == networkRaw &&
                    S.colObservedAt >= since.timeIntervalSince1970)
            .order(S.colObservedAt.desc)
            .limit(limit, offset: offset)
        return records(for: query)
    }

    /// All received-activity rows for the wallet+network, newest first.
    func activities(walletId: Data, networkRaw: Int64) -> [PlatformAddressActivityRecord] {
        typealias S = PlatformAddressActivitySchema
        let query = S.activity
            .filter(S.colWalletId == walletId && S.colNetwork == networkRaw)
            .order(S.colObservedAt.desc)
        return records(for: query)
    }

    private func records(for query: Table) -> [PlatformAddressActivityRecord] {
        typealias S = PlatformAddressActivitySchema
        guard let rows = try? db.prepare(query) else { return [] }
        return rows.map { row in
            PlatformAddressActivityRecord(
                id: row[S.colId],
                walletId: row[S.colWalletId],
                networkRaw: row[S.colNetwork],
                address: row[S.colAddress],
                amountDuffs: row[S.colAmount],
                balanceAfterDuffs: row[S.colBalanceAfter],
                observedAt: Date(timeIntervalSince1970: row[S.colObservedAt]))
        }
    }
}

// MARK: - Recorder

/// Diffs each BLAST pass's per-address balances against the persisted
/// baseline and records unattributed increases as received activity.
/// Main-actor: called from `PlatformAddressSyncCoordinator` after its
/// snapshot refresh; reads SwiftData through the host's main context.
@MainActor
enum PlatformAddressActivityRecorder {

    /// Suppression window for matching an increase to an own operation.
    /// Wide on purpose: an own unshield's credit may only be OBSERVED
    /// many minutes after the operation (next full rescan).
    private static let ownOperationWindow: TimeInterval = 6 * 60 * 60

    /// The recipients a Platform-address funding lock recorded (`credits == nil` for the wallet's own remainder
    /// address), by its display-order txid; nil when they have not been read.
    typealias RecordedLockRecipients = @MainActor (_ txidHex: String) -> [ShieldedTxLookup.RecordedPlatformRecipient]?

    /// The recipients `ShieldedTxLookup` read off the main actor with its snapshot: the recorder, which runs on the
    /// main actor, makes no SDK read itself.
    static func liveRecordedLockRecipients(txidHex: String) -> [ShieldedTxLookup.RecordedPlatformRecipient]? {
        ShieldedTxLookup.shared.recordedPlatformRecipients(forTxidHex: txidHex)
    }

    /// Locks whose remainder already explained an increase, by wallet, network and outpoint: one remainder hides one
    /// increase, so a later payment to the same address still reads as received. Cleared at a wallet start or switch
    /// and after a removal of history (`resetClaimedRemainders`), and for a wallet and network whose history starts
    /// again (an empty baseline).
    ///
    /// Known limits: the claims live in memory only, so after a restart within `ownOperationWindow` an unrelated
    /// increase on that remainder address no bigger than the lock's reserve can be hidden as the remainder. Two
    /// remainders that land on one address in the same sync pass exceed each lock's reserve and are recorded as
    /// Received.
    private static var claimedRemainders: Set<String> = []

    static func resetClaimedRemainders() {
        claimedRemainders = []
    }

    /// Whether an increase on an own address is an own operation of an own Platform-address funding lock.
    enum LockMatch: Equatable {
        case own
        case notOwn
        /// A recent lock that recorded its recipients could be its source, and they have not been read yet: the
        /// increase is neither recorded nor taken into the baseline, so the next pass decides it.
        case undecided
    }

    static func observe(
        addresses: [DerivedPlatformAddress],
        walletId: Data,
        network: Network,
        container: ModelContainer,
        recordedLockRecipients: RecordedLockRecipients = { liveRecordedLockRecipients(txidHex: $0) }
    ) {
        guard !addresses.isEmpty else { return }
        let networkRaw = Int64(network.rawValue)
        let dao = PlatformAddressActivityDAO.shared
        let baseline = dao.baselineBalances(walletId: walletId, networkRaw: networkRaw)
        let claimScope = "\(walletId.map { String(format: "%02x", $0) }.joined()):\(networkRaw):"

        // First observation of this wallet+network: seed the baseline
        // silently. Recording the whole standing balance as "received
        // today" would be fabricated history.
        guard !baseline.isEmpty else {
            claimedRemainders = claimedRemainders.filter { !$0.hasPrefix(claimScope) }
            for (address, balanceDuffs) in PlatformAddressActivityUnitPolicy
                .initialBaselineBalances(addresses: addresses) {
                dao.upsertBaseline(
                    walletId: walletId, networkRaw: networkRaw,
                    address: address,
                    balanceDuffs: balanceDuffs)
            }
            return
        }

        var increases: [(address: String, delta: Int64, after: Int64)] = []
        var netChange: Int64 = 0
        for entry in addresses {
            let after = PlatformAddressActivityUnitPolicy.duffs(fromCredits: entry.balance)
            let before = baseline[entry.address] ?? 0
            let delta = after - before
            if delta == 0 { continue }
            netChange += delta
            if delta > 0 {
                increases.append((entry.address, delta, after))
            } else {
                // Decrease: own spend (transfer/shield/withdrawal) — those
                // flows have their own history representations. Baseline
                // moves silently.
                dao.upsertBaseline(
                    walletId: walletId, networkRaw: networkRaw,
                    address: entry.address, balanceDuffs: after)
            }
        }
        guard !increases.isEmpty else { return }

        // A pass whose deltas cancel out is an intra-wallet shuffle
        // (own transfer between own addresses + change) — nothing was
        // received.
        let shuffleOnly = netChange == 0

        var recorded = false
        for increase in increases {
            var internallyExplained = shuffleOnly
                || matchesOwnUnshield(
                    address: increase.address, deltaDuffs: increase.delta,
                    walletId: walletId, network: network, container: container)
            if !internallyExplained {
                switch matchesOwnAssetLockTopUp(
                    address: increase.address, deltaDuffs: increase.delta, walletId: walletId,
                    container: container, claimScope: claimScope, recordedLockRecipients: recordedLockRecipients) {
                case .own:
                    internallyExplained = true
                case .notOwn:
                    break
                case .undecided:
                    DWLogger.log("PLATFORM-ACTIVITY: +\(increase.delta) duffs waits for a lock's recorded recipients")
                    continue
                }
            }
            if !internallyExplained {
                dao.insertActivity(
                    walletId: walletId, networkRaw: networkRaw,
                    address: increase.address, amountDuffs: increase.delta,
                    balanceAfterDuffs: increase.after)
                recorded = true
            }
            dao.upsertBaseline(
                walletId: walletId, networkRaw: networkRaw,
                address: increase.address, balanceDuffs: increase.after)
        }
        if recorded {
            NotificationCenter.default.post(name: .platformAddressActivityRecorded, object: nil)
        }
    }

    /// Match against an own internal unshield: same destination address,
    /// with the observed delta covered by the credited principal (equal, or
    /// smaller when an own follow-on spend — e.g. a shielded identity
    /// top-up — consumed part of it before this sync). The unshield builder
    /// reserves the fee in addition to `amount`; the Platform address
    /// receives `amount` exactly, while the shielded pool is debited by
    /// amount + fee.
    private static func matchesOwnUnshield(
        address: String,
        deltaDuffs: Int64,
        walletId: Data,
        network: Network,
        container: ModelContainer
    ) -> Bool {
        let cutoffMs = UInt64(max(0, Date().timeIntervalSince1970 - ownOperationWindow) * 1000)
        let unshieldKind = ShieldedActivityItem.Kind.unshield.rawValue
        let descriptor = FetchDescriptor<PersistentShieldedActivity>(
            predicate: #Predicate {
                $0.walletId == walletId && $0.kindTag == unshieldKind && $0.createdAtMs >= cutoffMs
            })
        guard let rows = try? container.mainContext.fetch(descriptor) else { return false }
        for row in rows {
            guard PlatformAddressActivityUnitPolicy.isOwnUnshieldCandidate(
                kindTag: row.kindTag,
                counterpartyLength: row.counterparty.count)
            else { continue }
            let destination = AddressTransformer.formatAddress(
                row.counterparty,
                asBech32m: true,
                isTestnet: network != .mainnet)
            if PlatformAddressActivityUnitPolicy.unshieldResidueMatches(
                destinationAddress: destination,
                observedAddress: address,
                creditedAmountCredits: row.amount,
                observedDeltaDuffs: deltaDuffs)
            {
                return true
            }
        }
        return false
    }

    /// Match against an own Platform-address funding lock (type 4). An own Transparent → Platform top-up stores
    /// the recipient's 20-byte platform address hash, so the address match is exact; the credited amount is the lock
    /// value minus a small conversion fee, so the delta only has to fit under the lock value. A payment to someone
    /// else's Platform address returns the unspent fee reserve to one of the wallet's own addresses, the recorded
    /// recipient without an amount (`ownRemainderMatches`): that increase is the send's own, not a receipt.
    private static func matchesOwnAssetLockTopUp(
        address: String,
        deltaDuffs: Int64,
        walletId: Data,
        container: ModelContainer,
        claimScope: String,
        recordedLockRecipients: RecordedLockRecipients
    ) -> LockMatch {
        guard let storageBytes = AddressTransformer.parseAddress(address),
              storageBytes.count == 21 else { return .notOwn }
        let addressHash = storageBytes.dropFirst()
        let cutoff = Date().addingTimeInterval(-ownOperationWindow)
        let topUpType = 4 // AssetLockAddressTopUp
        let descriptor = FetchDescriptor<PersistentAssetLock>(
            predicate: #Predicate {
                $0.walletId == walletId && $0.fundingTypeRaw == topUpType && $0.updatedAt >= cutoff
            })
        guard let rows = try? container.mainContext.fetch(descriptor) else { return .notOwn }
        if rows.contains(where: { lock in
            lock.recipientPlatformAddressHash == Data(addressHash)
                && deltaDuffs <= lock.amountDuffs
        }) {
            return .own
        }
        var unread = false
        for lock in rows where lock.platformAddressRecipients != nil
            && !claimedRemainders.contains(claimScope + lock.outPointHex) {
            guard let colon = lock.outPointHex.firstIndex(of: ":") else { continue }
            guard let recipients = recordedLockRecipients(String(lock.outPointHex[..<colon]).lowercased()) else {
                DWLogger.log("PLATFORM-ACTIVITY: recorded recipients of lock \(lock.outPointHex.prefix(8)) not read yet")
                unread = true
                continue
            }
            if ownRemainderMatches(
                addressStorageBytes: storageBytes, deltaDuffs: deltaDuffs,
                lockDuffs: lock.amountDuffs, recipients: recipients) {
                claimedRemainders.insert(claimScope + lock.outPointHex)
                DWLogger.log("PLATFORM-ACTIVITY: +\(deltaDuffs) duffs is the remainder of own lock "
                    + "\(lock.outPointHex.prefix(8)), no Received row")
                return .own
            }
        }
        return unread ? .undecided : .notOwn
    }

    /// Whether an increase on an own address is the remainder of a lock that paid someone else's Platform address:
    /// the address is the recorded recipient without an amount, and the increase fits in what the lock kept beyond
    /// the explicit amounts (the reserve the remainder comes out of).
    static func ownRemainderMatches(
        addressStorageBytes: Data,
        deltaDuffs: Int64,
        lockDuffs: Int64,
        recipients: [ShieldedTxLookup.RecordedPlatformRecipient]
    ) -> Bool {
        guard recipients.contains(where: {
            $0.credits == nil && $0.storageBytes == addressStorageBytes
        }) else { return false }
        let explicitDuffs = recipients.compactMap(\.credits)
            .reduce(Int64(0)) { $0 + PlatformAddressActivityUnitPolicy.duffs(fromCredits: $1) }
        return deltaDuffs <= lockDuffs - explicitDuffs
    }
}
