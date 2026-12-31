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
//  - The ledger lives as long as the wallet does on this device. Removing
//    the wallet deletes its rows and baseline, and so does importing its
//    phrase again; a restored wallet's history begins at the restore.
//  - Balances are compared only once the wallet's Platform sync has
//    finished a pass. Before that a restored wallet reads zero, and the
//    balance it already had would look like a payment.
//  - Increases caused by the wallet's own internal moves are
//    suppressed so they don't double-show next to their existing
//    history rows (shielded-unshield row / core top-up row). An
//    unshield is matched by destination address and amount; a Core →
//    Platform top-up by the credits the app recorded before it started
//    the payment (`OwnPlatformCredit`), each of which explains one
//    increase. Anything not attributable to an own operation records as
//    received.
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
        // A serialized Platform address: 21 bytes, 33 for a post-quantum one.
        (counterpartyLength == 21 || counterpartyLength == 33)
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

/// What one of the wallet's own payments is about to add to an own Platform
/// address. Recorded before the payment starts, so the pass that finds the
/// credits does not take them for a payment received.
struct OwnPlatformCredit: Equatable {
    /// The address as `DerivedPlatformAddress.address` writes it.
    let address: String
    /// The most the payment adds to it, in duffs.
    let maxDuffs: Int64

    /// The credits of a Core → Platform top-up: one own address receives the
    /// amount, another one what is left of the lock after the fee.
    /// `lockValueDuffs` nil, when the lock's value is not known, leaves the
    /// second one out.
    static func coreTopUp(
        recipient: String, remainder: String, recipientAmountDuffs: UInt64, lockValueDuffs: UInt64?
    ) -> [OwnPlatformCredit] {
        var credits = [OwnPlatformCredit(address: recipient, maxDuffs: Int64(clamping: recipientAmountDuffs))]
        if let lockValueDuffs, lockValueDuffs > recipientAmountDuffs {
            credits.append(OwnPlatformCredit(
                address: remainder, maxDuffs: Int64(clamping: lockValueDuffs - recipientAmountDuffs)))
        }
        return credits
    }

    /// A credit that no increase has been explained by yet.
    struct Recorded: Equatable {
        let id: Int64
        let maxDuffs: Int64
    }

    /// The credits that explain an increase of `deltaDuffs`: the smallest one
    /// that covers it. Several payments can be found in one pass; it is then
    /// the largest ones and the smallest that covers the rest. `nil` when all
    /// of them together do not cover it.
    static func covering(_ deltaDuffs: Int64, among credits: [Recorded]) -> [Recorded]? {
        var left = credits.sorted { ($0.maxDuffs, $0.id) < ($1.maxDuffs, $1.id) }
        var used: [Recorded] = []
        var rest = deltaDuffs
        while let largest = left.last {
            if let fitting = left.first(where: { $0.maxDuffs >= rest }) { return used + [fitting] }
            used.append(largest)
            left.removeLast()
            rest -= largest.maxDuffs
        }
        return nil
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
    /// Credits the wallet's own payments are about to bring
    /// (`OwnPlatformCredit`), kept until they explain an increase, and at most for
    /// `PlatformAddressActivityRecorder.ownOperationWindow`.
    static let ownCredit = Table("platform_own_credit")

    static let colId = SQLite.Expression<Int64>("id")
    static let colWalletId = SQLite.Expression<Data>("wallet_id")
    static let colNetwork = SQLite.Expression<Int64>("network")
    static let colAddress = SQLite.Expression<String>("address")
    static let colBalance = SQLite.Expression<Int64>("balance")
    static let colAmount = SQLite.Expression<Int64>("amount")
    static let colBalanceAfter = SQLite.Expression<Int64>("balance_after")
    static let colObservedAt = SQLite.Expression<Double>("observed_at")
    static let colUpdatedAt = SQLite.Expression<Double>("updated_at")
    static let colMaxAmount = SQLite.Expression<Int64>("max_amount")
    static let colCreatedAt = SQLite.Expression<Double>("created_at")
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

/// Adds the table of the credits the wallet's own payments are about to
/// bring. The baseline and the received rows are not touched.
struct AddOwnPlatformCreditTable: Migration {
    var version: Int64 = 20261225140000

    func migrateDatabase(_ db: Connection) throws {
        typealias S = PlatformAddressActivitySchema
        try db.run(S.ownCredit.create(ifNotExists: true) { t in
            t.column(S.colId, primaryKey: .autoincrement)
            t.column(S.colWalletId)
            t.column(S.colNetwork)
            t.column(S.colAddress)
            t.column(S.colMaxAmount)
            t.column(S.colCreatedAt)
        })
        try db.run(S.ownCredit.createIndex(S.colWalletId, S.colNetwork, S.colAddress, ifNotExists: true))
    }
}

// MARK: - DAO

final class PlatformAddressActivityDAO {
    static let shared = PlatformAddressActivityDAO()

    private static let logger = AppLogger(category: "platform-address-activity")

    /// Not an address: the baseline row under it says the wallet was
    /// generated on this device, so every address of it started at zero.
    static let startsEmptyMarkerAddress = ""

    private let connection: Connection?
    private var db: Connection { connection ?? DatabaseConnection.shared.db }

    /// `connection` is for tests; the app's own database otherwise.
    init(connection: Connection? = nil) {
        self.connection = connection
    }

    /// Records that the wallet holds nothing yet, so its first comparison
    /// is against zero and the first payment is recorded as received.
    func markStartsEmpty(walletId: Data, networkRaw: Int64) {
        upsertBaseline(
            walletId: walletId, networkRaw: networkRaw,
            address: Self.startsEmptyMarkerAddress, balanceDuffs: 0)
    }

    /// Starts the ledger of a wallet just added to this device. Whatever
    /// is stored under its id is from an earlier stay — a version that kept
    /// the rows of a removed wallet, or a removal whose delete failed — and
    /// goes. A generated wallet is then marked as starting empty; an
    /// imported one may hold funds, so its baseline is whatever the first
    /// finished sync pass finds. A second net under the removal's own
    /// delete: a failure here is logged by `deleteAll` and the wallet,
    /// already created, keeps what was stored.
    func startLedger(walletId: Data, networkRaw: Int64, isImported: Bool) {
        deleteAll(walletId: walletId)
        if !isImported {
            markStartsEmpty(walletId: walletId, networkRaw: networkRaw)
        }
    }

    /// Deletes the wallet's received rows, baseline and expected own credits. Wallet ids are
    /// network-scoped, so this is one wallet on one network; every devnet
    /// shares an id, and the callers leave a wallet that still has rows on
    /// another devnet alone.
    @discardableResult
    func deleteAll(walletId: Data) -> Bool {
        typealias S = PlatformAddressActivitySchema
        do {
            try db.transaction {
                try db.run(S.activity.filter(S.colWalletId == walletId).delete())
                try db.run(S.baseline.filter(S.colWalletId == walletId).delete())
                try db.run(S.ownCredit.filter(S.colWalletId == walletId).delete())
            }
            return true
        } catch {
            Self.logger.error("deleting a wallet's Platform activity failed: \(AppLogMessage.errorSummary(error))")
            return false
        }
    }

    /// Deletes every wallet's received rows, baselines and expected own credits.
    @discardableResult
    func deleteAll() -> Bool {
        typealias S = PlatformAddressActivitySchema
        do {
            try db.transaction {
                try db.run(S.activity.delete())
                try db.run(S.baseline.delete())
                try db.run(S.ownCredit.delete())
            }
            return true
        } catch {
            Self.logger.error("deleting all Platform activity failed: \(AppLogMessage.errorSummary(error))")
            return false
        }
    }

    /// Baseline balances (duffs) per address for the wallet+network.
    /// Empty means "never observed" — the recorder then seeds silently.
    /// A wallet generated on this device also has a row under
    /// `startsEmptyMarkerAddress`.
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

    /// Whether the balance was stored.
    @discardableResult
    func upsertBaseline(walletId: Data, networkRaw: Int64, address: String, balanceDuffs: Int64) -> Bool {
        typealias S = PlatformAddressActivitySchema
        do {
            try db.run(S.baseline.insert(
                or: .replace,
                S.colWalletId <- walletId,
                S.colNetwork <- networkRaw,
                S.colAddress <- address,
                S.colBalance <- balanceDuffs,
                S.colUpdatedAt <- Date().timeIntervalSince1970))
            return true
        } catch {
            Self.logger.error("storing a Platform balance failed: \(AppLogMessage.errorSummary(error))")
            return false
        }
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

    // MARK: Own credits

    /// Runs `payment`, an own payment into the wallet's own Platform
    /// addresses, with its credits recorded first: a sync pass can find them
    /// while the call still runs, or after a relaunch. They are dropped only
    /// when the payment failed and proved it sent nothing; any other failure
    /// may still bring them.
    func expecting<Result>(
        _ credits: [OwnPlatformCredit], walletId: Data, networkRaw: Int64,
        _ payment: () async throws -> Result
    ) async throws -> Result {
        let ids = recordOwnCredits(credits, walletId: walletId, networkRaw: networkRaw)
        do {
            return try await payment()
        } catch {
            if SpendFailureProof.sentNothing(error, afterSpendCall: true) {
                dropOwnCredits(ids)
            }
            throw error
        }
    }

    /// Records the credits and drops the ones too old to match. A failure is
    /// logged and does not stop the payment: its credits then show as received.
    @discardableResult
    func recordOwnCredits(
        _ credits: [OwnPlatformCredit], walletId: Data, networkRaw: Int64, at date: Date = Date()
    ) -> [Int64] {
        typealias S = PlatformAddressActivitySchema
        do {
            let cutoff = date.addingTimeInterval(-PlatformAddressActivityRecorder.ownOperationWindow)
            try db.run(S.ownCredit.filter(S.colCreatedAt < cutoff.timeIntervalSince1970).delete())
            return try credits.map {
                try db.run(S.ownCredit.insert(
                    S.colWalletId <- walletId,
                    S.colNetwork <- networkRaw,
                    S.colAddress <- $0.address,
                    S.colMaxAmount <- $0.maxDuffs,
                    S.colCreatedAt <- date.timeIntervalSince1970))
            }
        } catch {
            Self.logger.error("recording own Platform credits failed: \(AppLogMessage.errorSummary(error))")
            return []
        }
    }

    /// Deletes credits that will not come, or that explained the increase they brought.
    func dropOwnCredits(_ ids: [Int64]) {
        typealias S = PlatformAddressActivitySchema
        do {
            try db.run(S.ownCredit.filter(ids.contains(S.colId)).delete())
        } catch {
            Self.logger.error("dropping own Platform credits failed: \(AppLogMessage.errorSummary(error))")
        }
    }

    /// The credits of the wallet's own payments started since `date` that
    /// `address` still waits for.
    func ownCredits(
        walletId: Data, networkRaw: Int64, address: String, since date: Date
    ) -> [OwnPlatformCredit.Recorded] {
        typealias S = PlatformAddressActivitySchema
        let query = S.ownCredit
            .filter(
                S.colWalletId == walletId &&
                    S.colNetwork == networkRaw &&
                    S.colAddress == address &&
                    S.colCreatedAt >= date.timeIntervalSince1970)
        do {
            return try db.prepare(query).map { .init(id: $0[S.colId], maxDuffs: $0[S.colMaxAmount]) }
        } catch {
            Self.logger.error("reading own Platform credits failed: \(AppLogMessage.errorSummary(error))")
            return []
        }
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

    private static let logger = AppLogger(category: "platform-address-activity")

    /// Whether the wallet's Platform address sync has finished a pass since
    /// the wallet was added. The SDK saves the checkpoint together with the
    /// balances of the pass and deletes it with the wallet, so balances
    /// read through the same context are the pass's own. Before the first
    /// pass a restored wallet's addresses read zero.
    static func hasCompletedSyncPass(walletId: Data, container: ModelContainer) -> Bool {
        let descriptor = FetchDescriptor<PersistentPlatformAddressesSyncState>(
            predicate: #Predicate { $0.walletId == walletId })
        do {
            return try container.mainContext.fetch(descriptor).contains { $0.syncHeight > 0 }
        } catch {
            logger.warning("sync-pass checkpoint read failed: \(AppLogMessage.errorSummary(error))")
            return false
        }
    }

    /// Suppression window for matching an increase to an own operation.
    /// Wide on purpose: an own unshield's credit may only be OBSERVED
    /// many minutes after the operation (next full rescan).
    nonisolated static let ownOperationWindow: TimeInterval = 6 * 60 * 60

    static func observe(
        addresses: [DerivedPlatformAddress],
        walletId: Data,
        network: Network,
        container: ModelContainer,
        dao: PlatformAddressActivityDAO = .shared
    ) {
        observe(
            addresses: addresses, walletId: walletId,
            networkRaw: network.platformLedgerKey,
            afterCompletedSyncPass: hasCompletedSyncPass(walletId: walletId, container: container),
            dao: dao,
            isOwnOperation: { address, deltaDuffs in
                matchesOwnUnshield(
                    address: address, deltaDuffs: deltaDuffs,
                    walletId: walletId, network: network, container: container)
            })
    }

    /// The comparison itself, with the SwiftData reads passed in. An increase
    /// is the wallet's own when `isOwnOperation` says so or the credits its
    /// own payments recorded for the address (`OwnPlatformCredit`) cover it:
    /// all of it, so that a larger payment from someone else is not hidden.
    /// Credits that explained an increase are used up, so the next payment
    /// from someone else to the same address is not hidden either.
    /// `afterCompletedSyncPass` false leaves the ledger untouched: nothing
    /// is seeded, lowered or recorded from balances no pass has confirmed.
    static func observe(
        addresses: [DerivedPlatformAddress],
        walletId: Data,
        networkRaw: Int64,
        afterCompletedSyncPass: Bool,
        dao: PlatformAddressActivityDAO,
        now: Date = Date(),
        isOwnOperation: (_ address: String, _ deltaDuffs: Int64) -> Bool
    ) {
        guard afterCompletedSyncPass, !addresses.isEmpty else { return }
        let baseline = dao.baselineBalances(walletId: walletId, networkRaw: networkRaw)

        // First observation of this wallet+network: seed the baseline
        // silently. Recording the whole standing balance as "received
        // today" would be fabricated history.
        guard !baseline.isEmpty else {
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
            var received = false
            // Asked last: what something else explains leaves the credits for
            // the payment that is still to bring them.
            var usedCredits: [OwnPlatformCredit.Recorded]?
            if !shuffleOnly, !isOwnOperation(increase.address, increase.delta) {
                usedCredits = OwnPlatformCredit.covering(increase.delta, among: dao.ownCredits(
                    walletId: walletId, networkRaw: networkRaw, address: increase.address,
                    since: now.addingTimeInterval(-ownOperationWindow)))
                received = usedCredits == nil
            }
            if received {
                dao.insertActivity(
                    walletId: walletId, networkRaw: networkRaw,
                    address: increase.address, amountDuffs: increase.delta,
                    balanceAfterDuffs: increase.after)
                recorded = true
            }
            let isStored = dao.upsertBaseline(
                walletId: walletId, networkRaw: networkRaw,
                address: increase.address, balanceDuffs: increase.after)
            // Only then: without the new baseline the next pass finds the same
            // increase again.
            if isStored, let usedCredits { dao.dropOwnCredits(usedCredits.map(\.id)) }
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
            guard let destination = DashAddressClassifier.platformAddressText(
                storageBytes: row.counterparty, isMainnet: network == .mainnet)
            else { continue }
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
}
