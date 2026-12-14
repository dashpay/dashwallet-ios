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
//  App-owned ledger of outgoing Platform-address and identity credit sends.
//
//  A send that spends Platform-address credits or identity credits leaves no
//  SDK history row: Platform-address history has no event stream, and the
//  identity spends record nothing the app reads. `PlatformAddressActivityStore`
//  observes only balance increases. So the app records each such send where it
//  makes it (`CreditSendLedger.recording`), and Home History shows the record.
//
//  Recorded sites: the Platform transfer and withdrawal
//  (`PlatformAddressSyncCoordinator.transfer` / `withdrawToCore`: the new Send,
//  the old Send and the Internal Transfer), the identity credit spends
//  (`IdentityCreditSpend`) and the identity top-up from Platform addresses
//  (`IdentityTopUpFromAddresses`: `IdentityCreditsTopUp.fromPlatform` and the
//  second leg of `fromShielded`). Not recorded, by decision: the registration
//  and name-purchase top-ups and the registration from Platform addresses
//  (`DWIdentityRegistrationCoordinator`), and Platform → Shielded, which the
//  SDK's shielded activity shows.
//
//  One row per SDK call, keyed by an operation id made for that call. The row
//  is written as `submitting` before the call and settled by its outcome after
//  it. Two sync-derived readings of the same send defer to the row:
//  - a balance increase the BLAST recorder observes on the wallet's own
//    Platform address claims the oldest unclaimed rows to that address whose
//    amounts it covers (`claimIncrease`); only the rest of the increase is
//    recorded as "Received";
//  - the Core payout of a withdrawal to the wallet's own Core address is bound
//    to the row once (`withdrawalSource(boundTo:)`, `matched_txid`); the bound
//    payout is the send's History row and reads as an Internal Transfer
//    (`Transaction.creditWithdrawalSource`), and the row itself is hidden.
//  A row claims or binds only within `matchWindow` (24 hours) of its send;
//  a later receipt reads as Received. An increase smaller than a row's amount
//  claims nothing: when the wallet spent part of a send's credits before the
//  sync pass observed them, the send keeps its row and the increase reads as
//  Received.
//
//  Rows are keyed by the wallet that spent (not the wallet active when the row
//  is read) and its network's persistence scope. Destinations are stored in
//  one form (`CreditSend.canonicalDestination`): a bech32m Platform address
//  in lowercase; Base58 Core addresses and identity ids are case-sensitive and
//  kept as given.
//
//  The ledger is local: a restored wallet has none, so its own earlier payouts
//  and Platform increases read as Received.
//

import Foundation
import SQLite
import SQLiteMigrationManager
import SwiftDashSDK

extension Notification.Name {
    /// Posted on the main actor after the ledger wrote: a row inserted, settled or bound to a Core payout. The home
    /// history reloads on it.
    static let creditSendActivityRecorded = Notification.Name("DWCreditSendActivityRecorded")
}

// MARK: - Record

/// The balance a credit send spent.
enum CreditSendSource: Int64 {
    case platform = 0
    case identity = 1
}

/// The kind of destination a credit send paid.
enum CreditSendDestinationKind: Int64 {
    case core = 0
    case platform = 1
    case identity = 2
}

enum CreditSendStatus: Int64 {
    /// The SDK call returned: the transition executed.
    case sent = 0
    /// Submitted, its result not confirmed (`SendOutcome.inFlight` / `.lockHeld`). It stays so until a sync-derived
    /// reading proves the send arrived.
    case pending = 1
    /// Written before the SDK call, which has not returned yet.
    case submitting = 2
}

/// What a send is, handed to the ledger before it runs.
struct CreditSend: Equatable {
    let source: CreditSendSource
    let destinationKind: CreditSendDestinationKind
    /// The destination in its canonical display form (`canonicalDestination`): a Base58Check Core address, a
    /// lowercase bech32m Platform address or a Base58 identity id.
    let destination: String
    let amountCredits: UInt64

    init(
        source: CreditSendSource, destinationKind: CreditSendDestinationKind, destination: String, amountCredits: UInt64
    ) {
        self.source = source
        self.destinationKind = destinationKind
        self.destination = Self.canonicalDestination(destination, kind: destinationKind)
        self.amountCredits = amountCredits
    }

    /// The one form a destination is stored and matched in. Bech32m is case-insensitive and written in either all
    /// lowercase or all uppercase, so a Platform address is lowercased; Base58 is case-sensitive, so a Core address
    /// and an identity id are kept as given.
    static func canonicalDestination(_ destination: String, kind: CreditSendDestinationKind) -> String {
        switch kind {
        case .platform: return destination.lowercased()
        case .core, .identity: return destination
        }
    }

    /// The amount in whole duffs, truncated.
    var amountDuffs: UInt64 { amountCredits / PlatformAddressActivityUnitPolicy.creditsPerDuff }
}

struct CreditSendRecord: Equatable {
    let id: Int64
    let operationId: String
    let walletId: Data
    /// `Network.persistenceScope` of the network the send ran on: one per devnet.
    let scope: String
    let send: CreditSend
    let status: CreditSendStatus
    let sentAt: Date
    /// The Core payout this withdrawal is bound to (`withdrawalSource(boundTo:)`); nil while none is.
    let matchedTxid: Data?
}

/// How a send's row ends once its SDK call is over.
enum CreditSendSettlement: Equatable {
    /// The call returned.
    case sent
    /// The call failed after the send may have been submitted.
    case pending
    /// The call failed before anything was submitted: the row is removed.
    case removed
}

/// One wallet-owned output of a Core transaction.
struct CorePayoutOutput: Equatable {
    let address: String
    let valueDuffs: UInt64
}

/// A Core transaction the wallet received, as the withdrawal binding reads it.
struct CorePayout: Equatable {
    /// The txid in wire order.
    let txid: Data
    let outputs: [CorePayoutOutput]
    let time: Date
}

// MARK: - Table

enum CreditSendActivitySchema {
    static let table = Table("credit_send_activity")

    static let colId = SQLite.Expression<Int64>("id")
    static let colOperationId = SQLite.Expression<String>("operation_id")
    static let colWalletId = SQLite.Expression<Data>("wallet_id")
    static let colScope = SQLite.Expression<String>("scope")
    static let colSource = SQLite.Expression<Int64>("source")
    static let colDestinationKind = SQLite.Expression<Int64>("destination_kind")
    static let colDestination = SQLite.Expression<String>("destination")
    static let colAmountCredits = SQLite.Expression<Int64>("amount_credits")
    static let colStatus = SQLite.Expression<Int64>("status")
    /// 1 once a sync-derived balance increase on the destination was attributed to this send.
    static let colClaimed = SQLite.Expression<Int64>("claimed")
    static let colSentAt = SQLite.Expression<Double>("sent_at")
    /// The wire txid of the Core payout bound to this withdrawal; unique, so one payout binds one row.
    static let colMatchedTxid = SQLite.Expression<Data?>("matched_txid")
}

struct AddCreditSendActivityTable: Migration {
    var version: Int64 = 20261125120000

    func migrateDatabase(_ db: Connection) throws {
        typealias S = CreditSendActivitySchema
        try db.run(S.table.create(ifNotExists: true) { t in
            t.column(S.colId, primaryKey: .autoincrement)
            t.column(S.colOperationId, unique: true)
            t.column(S.colWalletId)
            t.column(S.colScope)
            t.column(S.colSource)
            t.column(S.colDestinationKind)
            t.column(S.colDestination)
            t.column(S.colAmountCredits)
            t.column(S.colStatus)
            t.column(S.colClaimed, defaultValue: 0)
            t.column(S.colSentAt)
            t.column(S.colMatchedTxid, unique: true)
        })
        try db.run(S.table.createIndex(S.colWalletId, S.colScope, ifNotExists: true))
    }
}

// MARK: - DAO

/// Reads and writes the ledger on the app's SQLite store (the connection `PlatformAddressActivityDAO` uses). Shared
/// like that DAO: the History projection, the BLAST recorder, `Transaction` and the wipe all read one store.
final class CreditSendActivityDAO {
    static let shared = CreditSendActivityDAO()

    /// How much later than its payout a withdrawal's row may say it was sent: the row is written before the SDK
    /// call, so this covers only a clock that moved between the two.
    static let payoutTimeSkew: TimeInterval = 10 * 60
    /// How long after its send a row may still claim a Platform increase or bind a Core payout (owner decision).
    static let matchWindow: TimeInterval = 24 * 60 * 60
    /// The largest Core fee Platform takes out of a withdrawal's output, in duffs: from protocol version 14 the
    /// asset unlock output is the amount minus the fee, the fee being at most `ASSET_UNLOCK_TX_SIZE` (190 bytes) ×
    /// `max_core_fee_per_byte` (6 765). Before version 14 the output is the whole amount.
    static let maxPayoutCoreFeeDuffs: UInt64 = 190 * 6_765

    private struct BindingKey: Hashable {
        let walletId: Data
        let scope: String
        let txid: Data
        /// The payout's time: a mempool payout's time moves when it is mined, and the window reads it.
        let time: Date
    }

    private let connection: () -> Connection
    private let postWrite: () -> Void
    private let lock = NSLock()
    /// `withdrawalSource(boundTo:)` answers, nil included: `Transaction` asks once per row render, off the main thread.
    /// Every write clears it.
    private var bindings: [BindingKey: CreditSendSource?] = [:]

    init(
        connection: @escaping () -> Connection = { DatabaseConnection.shared.db },
        postWrite: @escaping () -> Void = CreditSendActivityDAO.postRecorded
    ) {
        self.connection = connection
        self.postWrite = postWrite
    }

    private var db: Connection { connection() }

    /// Posts `.creditSendActivityRecorded` on the main queue.
    static func postRecorded() {
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .creditSendActivityRecorded, object: nil)
        }
    }

    /// Writes one send. False when the operation id is already recorded or the write failed.
    @discardableResult
    func insert(
        _ send: CreditSend, operationId: String, walletId: Data, scope: String, status: CreditSendStatus, sentAt: Date
    ) -> Bool {
        typealias S = CreditSendActivitySchema
        let inserted: Bool
        do {
            let rowId = try db.run(S.table.insert(
                or: .ignore,
                S.colOperationId <- operationId,
                S.colWalletId <- walletId,
                S.colScope <- scope,
                S.colSource <- send.source.rawValue,
                S.colDestinationKind <- send.destinationKind.rawValue,
                S.colDestination <- send.destination,
                S.colAmountCredits <- Int64(clamping: send.amountCredits),
                S.colStatus <- status.rawValue,
                S.colClaimed <- 0,
                S.colSentAt <- sentAt.timeIntervalSince1970))
            inserted = rowId > 0 && db.changes > 0
        } catch {
            inserted = false
        }
        didWrite(inserted)
        return inserted
    }

    /// Ends the row of `operationId` by its call's outcome: `sent` marks it sent; `pending` marks a still submitting
    /// row pending (a row a sync-derived reading already proved stays sent); `removed` deletes it unless such a
    /// reading already proved it. False when nothing changed, a wiped row included.
    @discardableResult
    func settle(operationId: String, as settlement: CreditSendSettlement) -> Bool {
        typealias S = CreditSendActivitySchema
        let row = S.table.filter(S.colOperationId == operationId)
        let changes: Int
        switch settlement {
        case .sent:
            changes = (try? db.run(row.update(S.colStatus <- CreditSendStatus.sent.rawValue))) ?? 0
        case .pending:
            changes = (try? db.run(row
                .filter(S.colStatus == CreditSendStatus.submitting.rawValue)
                .update(S.colStatus <- CreditSendStatus.pending.rawValue))) ?? 0
        case .removed:
            changes = (try? db.run(row.filter(S.colClaimed == 0 && S.colMatchedTxid == nil).delete())) ?? 0
        }
        didWrite(changes > 0)
        return changes > 0
    }

    /// The wallet's sends on `scope`, newest first.
    func records(walletId: Data, scope: String) -> [CreditSendRecord] {
        typealias S = CreditSendActivitySchema
        let query = S.table
            .filter(S.colWalletId == walletId && S.colScope == scope)
            .order(S.colSentAt.desc, S.colId.desc)
        return records(for: query)
    }

    /// Attributes a balance increase the BLAST recorder observed at `now` on the wallet's own Platform `address` to
    /// the oldest unclaimed sends there, of any status, sent within `matchWindow` before `now`, whose amounts together
    /// fit in the increase: oldest first, a send that no longer fits is skipped. Those sends now read as sent. Returns
    /// the credits of the increase they do not explain (0 or more) when any was claimed, nil when none was: an
    /// increase smaller than every such send is a payment received.
    func claimIncrease(
        walletId: Data, scope: String, address: String, increaseCredits: UInt64, now: Date = Date()
    ) -> UInt64? {
        typealias S = CreditSendActivitySchema
        let address = CreditSend.canonicalDestination(address, kind: .platform)
        let candidates = S.table
            .select(S.colId, S.colAmountCredits)
            .filter(S.colWalletId == walletId && S.colScope == scope
                && S.colDestinationKind == CreditSendDestinationKind.platform.rawValue
                && S.colDestination == address && S.colClaimed == 0
                && S.colSentAt >= now.timeIntervalSince1970 - Self.matchWindow
                && S.colAmountCredits <= Int64(clamping: increaseCredits))
            .order(S.colSentAt.asc, S.colId.asc)
        guard let rows = try? Array(db.prepare(candidates)) else { return nil }
        var remainder = increaseCredits
        var claimedCount = 0
        for row in rows {
            let amount = UInt64(max(0, row[S.colAmountCredits]))
            guard amount <= remainder else { continue }
            let claimed = (try? db.run(S.table.filter(S.colId == row[S.colId] && S.colClaimed == 0).update(
                S.colClaimed <- 1, S.colStatus <- CreditSendStatus.sent.rawValue))) ?? 0
            guard claimed > 0 else { continue }
            remainder -= amount
            claimedCount += 1
        }
        didWrite(claimedCount > 0)
        guard claimedCount > 0 else { return nil }
        let remainderDuffs = remainder / PlatformAddressActivityUnitPolicy.creditsPerDuff
        DWLogger.log("Credit send increase claimed \(claimedCount) row(s), remainder \(remainderDuffs) duffs")
        return remainder
    }

    /// The source of the Platform or identity withdrawal `payout` is the Core payout of, nil when it is none. The one
    /// read every consumer of that fact uses. A payout already bound returns its row's source. Otherwise the oldest
    /// unbound withdrawal of the wallet on `scope` is bound to it, once, when the payout pays its Core address an
    /// output that fits its amount (at most the amount, at least the amount minus `maxPayoutCoreFeeDuffs`) and the
    /// row was sent no later than the payout's time plus `payoutTimeSkew` and no earlier than its time minus
    /// `matchWindow`. Answers are cached by payout and time until the next write.
    func withdrawalSource(boundTo payout: CorePayout, walletId: Data, scope: String) -> CreditSendSource? {
        lock.lock()
        let key = BindingKey(walletId: walletId, scope: scope, txid: payout.txid, time: payout.time)
        if let cached = bindings[key] {
            lock.unlock()
            return cached
        }
        let (source, bound) = bind(payout, walletId: walletId, scope: scope)
        if bound { bindings = [:] }
        bindings[key] = .some(source)
        lock.unlock()
        if bound { postWrite() }
        return source
    }

    private func bind(_ payout: CorePayout, walletId: Data, scope: String) -> (CreditSendSource?, bound: Bool) {
        typealias S = CreditSendActivitySchema
        let ownedRows = S.table.filter(S.colWalletId == walletId && S.colScope == scope)
        if let row = try? db.pluck(ownedRows.select(S.colSource).filter(S.colMatchedTxid == payout.txid)) {
            return (CreditSendSource(rawValue: row[S.colSource]), false)
        }
        let addresses = Array(Set(payout.outputs.map(\.address)))
        guard !addresses.isEmpty else { return (nil, false) }
        let candidates = ownedRows
            .select(S.colId, S.colSource, S.colDestination, S.colAmountCredits)
            .filter(S.colDestinationKind == CreditSendDestinationKind.core.rawValue && S.colMatchedTxid == nil
                && addresses.contains(S.colDestination)
                && S.colSentAt <= payout.time.timeIntervalSince1970 + Self.payoutTimeSkew
                && S.colSentAt >= payout.time.timeIntervalSince1970 - Self.matchWindow)
            .order(S.colSentAt.asc, S.colId.asc)
        guard let rows = try? Array(db.prepare(candidates)) else { return (nil, false) }
        for row in rows {
            let amountDuffs = UInt64(max(0, row[S.colAmountCredits])) / PlatformAddressActivityUnitPolicy.creditsPerDuff
            let fits = payout.outputs.contains { output in
                output.address == row[S.colDestination] && output.valueDuffs <= amountDuffs
                    && output.valueDuffs + Self.maxPayoutCoreFeeDuffs >= amountDuffs
            }
            guard fits else { continue }
            let written = (try? db.run(S.table.filter(S.colId == row[S.colId] && S.colMatchedTxid == nil)
                .update(S.colMatchedTxid <- payout.txid))) ?? 0
            guard written > 0 else { continue }
            let source = CreditSendSource(rawValue: row[S.colSource])
            DWLogger.log("Credit send withdrawal bound to Core payout \(Self.shortTxid(payout.txid)): "
                + "source=\(source.map { "\($0)" } ?? "unknown") kind=core")
            return (source, true)
        }
        if !rows.isEmpty {
            DWLogger.log("Credit send withdrawal not bound to Core payout \(Self.shortTxid(payout.txid)): "
                + "\(rows.count) row(s) at its addresses, none fits")
        }
        return (nil, false)
    }

    /// The first 8 hex digits of a wire txid in display order, for a log line.
    private static func shortTxid(_ txid: Data) -> String {
        String(Transaction.displayHex(txid).prefix(8))
    }

    /// Removes one wallet's sends on `scope` (the per-wallet Remove flow and each scope's deletion of the full wipe,
    /// the sweep of another devnet's scope included).
    func delete(walletId: Data, scope: String) {
        typealias S = CreditSendActivitySchema
        let changes = (try? db.run(S.table.filter(S.colWalletId == walletId && S.colScope == scope).delete())) ?? 0
        didWrite(changes > 0)
    }

    /// Removes every wallet's sends (the full wipe, once wallet ids are gone).
    func deleteAll() {
        let changes = (try? db.run(CreditSendActivitySchema.table.delete())) ?? 0
        didWrite(changes > 0)
    }

    private func didWrite(_ changed: Bool) {
        guard changed else { return }
        lock.lock()
        bindings = [:]
        lock.unlock()
        postWrite()
    }

    private func records(for query: Table) -> [CreditSendRecord] {
        typealias S = CreditSendActivitySchema
        guard let rows = try? db.prepare(query) else { return [] }
        return rows.compactMap { row in
            guard let source = CreditSendSource(rawValue: row[S.colSource]),
                  let kind = CreditSendDestinationKind(rawValue: row[S.colDestinationKind]),
                  let status = CreditSendStatus(rawValue: row[S.colStatus]) else { return nil }
            return CreditSendRecord(
                id: row[S.colId],
                operationId: row[S.colOperationId],
                walletId: row[S.colWalletId],
                scope: row[S.colScope],
                send: CreditSend(
                    source: source, destinationKind: kind, destination: row[S.colDestination],
                    amountCredits: UInt64(max(0, row[S.colAmountCredits]))),
                status: status,
                sentAt: Date(timeIntervalSince1970: row[S.colSentAt]),
                matchedTxid: row[S.colMatchedTxid])
        }
    }
}

// MARK: - Ledger

/// Where the app records a credit send it makes (the sites are listed at the top of this file).
@MainActor
enum CreditSendLedger {
    /// Who a send is recorded for: the wallet that spends, read before the send runs, so a wallet switch during it
    /// cannot move the row.
    struct Owner: Equatable {
        let walletId: Data
        /// `Network.persistenceScope`: one per devnet.
        let scope: String
    }

    /// The owner of a send spent by the wallet `spendingWalletId` on the running network: a wallet belongs to the
    /// running manager, which a network switch closes. Nil when no network runs.
    static func owner(spendingWalletId: Data) -> Owner? {
        owner(spendingWalletId: spendingWalletId, network: SwiftDashSDKHost.shared.runningNetwork)
    }

    static func owner(spendingWalletId: Data, network: Network?) -> Owner? {
        guard let network else { return nil }
        return Owner(walletId: spendingWalletId, scope: network.persistenceScope)
    }

    /// Writes `send` as `submitting`, runs `spend`, then settles that row: sent when `spend` returns; when it throws,
    /// by what `classify` reads from the error (`settlement(for:)`). The error is rethrown unchanged. Without an
    /// owner nothing is recorded and `spend` still runs.
    ///
    /// `classify` defaults to the new Send's reading (`SendOutcome(error:)`), so History shows Pending wherever the
    /// new Send would. The older screens (Internal Transfer, identity withdrawal, Top Up) still show some of those
    /// errors as a failure with Retry; that divergence is tracked in dashpay/dashwallet-ios#1687.
    static func recording<T>(
        _ send: CreditSend,
        owner currentOwner: () -> Owner?,
        dao: CreditSendActivityDAO = .shared,
        now: () -> Date = Date.init,
        classify: (Error) -> SendOutcome = SendOutcome.init(error:),
        _ spend: () async throws -> T
    ) async throws -> T {
        let operationId = UUID().uuidString
        let recorded: Bool
        if let owner = currentOwner() {
            recorded = dao.insert(
                send, operationId: operationId, walletId: owner.walletId, scope: owner.scope, status: .submitting,
                sentAt: now())
            DWLogger.log(
                "Credit send \(recorded ? "recorded" : "not recorded") in History: source=\(send.source) "
                    + "destination=\(send.destinationKind)")
        } else {
            recorded = false
            DWLogger.log("Credit send not recorded in History: no wallet")
        }
        do {
            let result = try await spend()
            if recorded { settle(operationId, as: .sent, dao: dao) }
            return result
        } catch {
            if recorded { settle(operationId, as: settlement(for: classify(error)), dao: dao) }
            throw error
        }
    }

    /// How a failed spend's row ends: an error after which the send may have been submitted keeps it pending; one
    /// before anything was submitted removes it.
    nonisolated static func settlement(for outcome: SendOutcome) -> CreditSendSettlement {
        switch outcome {
        case .sent: return .sent
        case .inFlight, .lockHeld: return .pending
        case .notSent: return .removed
        }
    }

    private static func settle(_ operationId: String, as settlement: CreditSendSettlement, dao: CreditSendActivityDAO) {
        let changed = dao.settle(operationId: operationId, as: settlement)
        DWLogger.log("Credit send settled in History: \(settlement) changed=\(changed)")
    }
}
