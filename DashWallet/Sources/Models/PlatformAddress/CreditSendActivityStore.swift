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
//  makes it (`CreditSendLedger.recordingExternal`), and Home History shows the
//  record.
//
//  Recorded sites: the Platform transfer and withdrawal
//  (`PlatformAddressSyncCoordinator.transfer` / `withdrawToCore`: the new Send,
//  the old Send and the Internal Transfer), the identity credit transfers and
//  withdrawals (`IdentityCreditSpend`) and the identity top-up from Platform
//  addresses (`IdentityTopUpFromAddresses`: `IdentityCreditsTopUp.fromPlatform`
//  and the second leg of `fromShielded`). Not recorded, by decision: the
//  registration and name-purchase top-ups and the registration from Platform
//  addresses (`DWIdentityRegistrationCoordinator`), and Platform → Shielded,
//  which the SDK's shielded activity shows.
//
//  Only sends that leave the spending wallet are recorded: to someone else's
//  Platform or Core address, or to an identity (the wallet's own included: no
//  sync-derived reading shows an identity top-up). A send to one of the
//  spending wallet's own Platform or Core addresses writes no row: its arrival
//  is the one History row, the Platform-address sync's Received or the Core
//  transaction. Pairing that arrival with the send is
//  dashpay/dashwallet-ios#1688. Whose a destination is is decided once per
//  send, at the choke point (`CreditSendLedger.recordingExternal`), from the
//  site's reading when it has one (`CreditSendDestinationOwner`): a site that
//  took the destination from a wallet's own addresses or identities passes
//  that wallet's id (the wallet's store may not hold an address it just
//  handed out), honoured only when it is the spending wallet; a site whose
//  screen named the destination someone else's says so. Otherwise the ledger
//  reads the spending wallet's store. When that read fails (a failed fetch)
//  the owner is unknown: the send is recorded as someone else's, and an own
//  destination then shows twice. The answer is stored with the row
//  (`own_destination`); History reads it and decides nothing again.
//
//  A removed wallet keeps no row; a removal that fails keeps them all. The
//  wiper fences the wallet's writes (`CreditSendActivityDAO.beginRemoval`),
//  deletes the wallet, and only then its rows; a failed wallet deletion lifts
//  the fence and leaves the rows. A failed row delete after a successful
//  wallet deletion is logged, and the rows, whose wallet is then proven absent
//  from its store, are swept when History next reads that network
//  (`sweepOrphans`); the full wipe's `deleteAll` runs after every wallet's
//  deletion and fails the wipe for a retry. Writes are fenced too: none lands
//  while the wallet is being removed, nor once its store proves it absent
//  (`CreditSendLedger.isWallet`), so a send that captured its wallet before
//  the removal writes nothing after it, while a send after a mere wallet
//  switch still writes. A store that cannot be read is unknown, not absent:
//  the send is recorded, and a sweep later removes it if the wallet is gone.
//  A settle only updates a row that exists.
//
//  Known limit: a Core address the SDK handed out but has not persisted yet
//  (`nextReceiveAddress` can derive one in memory), copied into Send, reads as
//  someone else's and is recorded, so it shows as Sent and, when it arrives,
//  as Received; the SDK's own ownership check is dashpay/platform#6951.
//  Platform addresses are handed out only from the store, so they have no
//  such gap.
//
//  One row per SDK call, keyed by an operation id made for that call. The row
//  is written as `submitting` before the call and settled by its outcome after
//  it (`CreditSendLedger.settlement(for:)`). Rows are keyed by the wallet that
//  spent and its network's persistence scope (one per devnet). Destinations
//  are stored in one form (`CreditSend.canonicalDestination`): a bech32m
//  Platform address in lowercase; Base58 Core addresses and identity ids are
//  case-sensitive and kept as given.
//
//  The ledger is local: a restored wallet has none of its earlier sends.
//

import Foundation
import SQLite
import SQLiteMigrationManager
import SwiftDashSDK
import SwiftData

extension Notification.Name {
    /// Posted on the main actor after the ledger wrote: a row inserted, settled or deleted. The home history reloads
    /// on it.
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
    /// Submitted, its result not confirmed (`SendOutcome.inFlight` / `.lockHeld`). It stays so.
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

    /// The one form a destination is stored and compared in. Bech32m is case-insensitive and written in either all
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
    /// The destination is the spending wallet's own (an own identity: an own address writes no row), as the ledger
    /// decided when it wrote the row.
    let isOwnDestination: Bool
    let status: CreditSendStatus
    let sentAt: Date
}

/// What a recording site knows about whose a send's destination is.
enum CreditSendDestinationOwner: Equatable {
    /// The site took the destination from the own addresses or identities of the wallet `walletId`. Honoured only
    /// when that is the spending wallet; otherwise the ledger reads the spending wallet's store.
    case spendingWallet(Data)
    /// The site's screen named the destination someone else's (the new Send's Confirm), and the row follows it.
    case someoneElse
    /// The site does not know: the ledger reads the spending wallet's store.
    case unknownToSite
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
    /// 1 when the destination is the spending wallet's own (`CreditSendRecord.isOwnDestination`).
    static let colOwnDestination = SQLite.Expression<Int64>("own_destination")
    static let colStatus = SQLite.Expression<Int64>("status")
    static let colSentAt = SQLite.Expression<Double>("sent_at")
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
            t.column(S.colOwnDestination)
            t.column(S.colStatus)
            t.column(S.colSentAt)
        })
        try db.run(S.table.createIndex(S.colWalletId, S.colScope, ifNotExists: true))
    }
}

// MARK: - DAO

/// Reads and writes the ledger on the app's SQLite store (the connection `PlatformAddressActivityDAO` uses). Shared
/// like that DAO: the History projection, the ledger and the wipe all read one store.
final class CreditSendActivityDAO {
    static let shared = CreditSendActivityDAO()

    private struct ScopeKey: Hashable {
        let walletId: Data
        let scope: String
    }

    private let connection: () -> Connection
    private let postWrite: () -> Void
    /// Serializes a write's removal check with the write, and a removal's fence with its delete.
    private let lock = NSLock()
    /// Wallets and scopes being removed (`beginRemoval` … `endRemoval` / `cancelRemoval`), with how many removals
    /// hold each: no send of theirs is written meanwhile.
    private var removals: [ScopeKey: Int] = [:]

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

    /// Writes one send, unless its wallet is being removed (`beginRemoval`) or `isWalletPresent` proves the wallet is
    /// no longer in its store (a removal finished): a send that captured its wallet before the removal writes nothing
    /// after it. An unknown answer (nil) writes, and is logged. Both are checked under the lock a removal takes.
    /// False when nothing was written; a failed statement, an operation id already recorded included, is decided by
    /// the statement itself, not a later read of the shared connection.
    @discardableResult
    func insert(
        _ send: CreditSend, operationId: String, walletId: Data, scope: String, isOwnDestination: Bool = false,
        status: CreditSendStatus, sentAt: Date, isWalletPresent: () -> Bool?
    ) -> Bool {
        typealias S = CreditSendActivitySchema
        lock.lock()
        defer { lock.unlock() }
        guard removals[ScopeKey(walletId: walletId, scope: scope)] == nil else {
            DWLogger.log("Credit send not recorded in History: its wallet is being removed")
            return false
        }
        switch isWalletPresent() {
        case true?:
            break
        case false?:
            DWLogger.log("Credit send not recorded in History: its wallet is absent from its store")
            return false
        case nil:
            DWLogger.log("Credit send recorded in History with its wallet's presence unknown")
        }
        let inserted: Bool
        do {
            try db.run(S.table.insert(
                S.colOperationId <- operationId,
                S.colWalletId <- walletId,
                S.colScope <- scope,
                S.colSource <- send.source.rawValue,
                S.colDestinationKind <- send.destinationKind.rawValue,
                S.colDestination <- send.destination,
                S.colAmountCredits <- Int64(clamping: send.amountCredits),
                S.colOwnDestination <- isOwnDestination ? 1 : 0,
                S.colStatus <- status.rawValue,
                S.colSentAt <- sentAt.timeIntervalSince1970))
            inserted = true
        } catch {
            inserted = false
        }
        if inserted { postWrite() }
        return inserted
    }

    /// Ends the row of `operationId` by its call's outcome: `sent` and `pending` set that status, `removed` deletes the
    /// row. False when nothing changed, a wiped row included.
    @discardableResult
    func settle(operationId: String, as settlement: CreditSendSettlement) -> Bool {
        typealias S = CreditSendActivitySchema
        let row = S.table.filter(S.colOperationId == operationId)
        let changes: Int
        switch settlement {
        case .sent:
            changes = (try? db.run(row.update(S.colStatus <- CreditSendStatus.sent.rawValue))) ?? 0
        case .pending:
            changes = (try? db.run(row.update(S.colStatus <- CreditSendStatus.pending.rawValue))) ?? 0
        case .removed:
            changes = (try? db.run(row.delete())) ?? 0
        }
        if changes > 0 { postWrite() }
        return changes > 0
    }

    /// The wallet's sends on `scope`, newest first.
    func records(walletId: Data, scope: String) -> [CreditSendRecord] {
        typealias S = CreditSendActivitySchema
        let query = S.table
            .filter(S.colWalletId == walletId && S.colScope == scope)
            .order(S.colSentAt.desc, S.colId.desc)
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
                isOwnDestination: row[S.colOwnDestination] != 0,
                status: status,
                sentAt: Date(timeIntervalSince1970: row[S.colSentAt]))
        }
    }

    /// Starts removing the wallet on `scope`: fences new writes of its sends. Ended by `endRemoval` once the wallet is
    /// deleted (its rows are then deleted) or `cancelRemoval` when it stays (its rows are kept).
    func beginRemoval(walletId: Data, scope: String) {
        lock.lock()
        defer { lock.unlock() }
        removals[ScopeKey(walletId: walletId, scope: scope), default: 0] += 1
    }

    /// Ends a removal whose wallet is gone from its store: the fence is lifted, and the store's answer
    /// (`isWalletPresent`) keeps a late write out.
    func endRemoval(walletId: Data, scope: String) {
        lock.lock()
        defer { lock.unlock() }
        release(ScopeKey(walletId: walletId, scope: scope))
    }

    /// Ends a removal whose wallet stayed (its deletion failed): the wallet's sends are written again.
    func cancelRemoval(walletId: Data, scope: String) {
        endRemoval(walletId: walletId, scope: scope)
    }

    private func release(_ key: ScopeKey) {
        guard let count = removals[key] else { return }
        removals[key] = count > 1 ? count - 1 : nil
    }

    /// Removes one wallet's sends on `scope`. Throws when the delete failed.
    func delete(walletId: Data, scope: String) throws {
        typealias S = CreditSendActivitySchema
        let changes = try db.run(S.table.filter(S.colWalletId == walletId && S.colScope == scope).delete())
        if changes > 0 { postWrite() }
    }

    /// Removes the rows on `scope` of every wallet `isWalletPresent` proves absent from that scope's store: rows a
    /// removal could not delete after its wallet was gone. An unknown answer keeps them. Returns how many wallets'
    /// rows were removed; throws when a read or delete failed.
    @discardableResult
    func sweepOrphans(scope: String, isWalletPresent: (Data) -> Bool?) throws -> Int {
        typealias S = CreditSendActivitySchema
        lock.lock()
        defer { lock.unlock() }
        let walletIds = Set(try db.prepare(S.table.select(distinct: S.colWalletId).filter(S.colScope == scope))
            .map { $0[S.colWalletId] })
        var swept = 0
        for walletId in walletIds where removals[ScopeKey(walletId: walletId, scope: scope)] == nil {
            switch isWalletPresent(walletId) {
            case false?:
                try delete(walletId: walletId, scope: scope)
                swept += 1
            case true?, nil:
                continue
            }
        }
        return swept
    }

    /// Removes every wallet's sends (the full wipe). Throws when the delete failed.
    func deleteAll() throws {
        let changes = try db.run(CreditSendActivitySchema.table.delete())
        if changes > 0 { postWrite() }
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

    /// What a recording site reads besides the send: the network the spending wallet runs on, the store that holds
    /// that wallet's addresses, the ledger and the clock.
    struct Context {
        let network: Network?
        let modelContainer: ModelContainer?
        var dao: CreditSendActivityDAO = .shared
        var now: () -> Date = Date.init

        /// The running network and its store: a wallet belongs to the running manager, which a network switch closes.
        @MainActor static var live: Context {
            Context(
                network: SwiftDashSDKHost.shared.runningNetwork, modelContainer: SwiftDashSDKHost.shared.modelContainer)
        }
    }

    static func owner(spendingWalletId: Data, network: Network?) -> Owner? {
        guard let network else { return nil }
        return Owner(walletId: spendingWalletId, scope: network.persistenceScope)
    }

    /// Whether the wallet `walletId` is in `container`, the store of one network scope (each network and devnet has
    /// its own, and wallet ids are derived per network, so no other network's wallet is in it): false once its
    /// removal deleted it; nil when there is no store or it cannot be read.
    nonisolated static func isWallet(_ walletId: Data, in container: ModelContainer?) -> Bool? {
        guard let container else { return nil }
        var descriptor = FetchDescriptor<PersistentWallet>(predicate: #Predicate { $0.walletId == walletId })
        descriptor.fetchLimit = 1
        guard let count = try? ModelContext(container).fetchCount(descriptor) else { return nil }
        return count > 0
    }

    /// Whether `send` pays the wallet `walletId` itself, read from `container`: one of its Platform or Core
    /// addresses, or one of its identities. Nil when that cannot be read: no store, or a failed fetch.
    static func paysSpendingWallet(_ send: CreditSend, walletId: Data, in container: ModelContainer?) -> Bool? {
        guard let container else { return nil }
        let context = container.mainContext
        switch send.destinationKind {
        case .platform:
            return SwiftDashSDKWalletSource.isPlatformAddress(send.destination, ofWallet: walletId, in: context)
        case .core:
            return SwiftDashSDKWalletSource.isCoreAddress(send.destination, ofWallet: walletId, in: context)
        case .identity:
            return SwiftDashSDKWalletSource.isIdentity(send.destination, ofWallet: walletId, in: context)
        }
    }

    /// The recording choke point every site calls. Decides once whose the destination is: `destinationOwner` when
    /// the site knows, else the spending wallet's store (`paysSpendingWallet`), an unknown answer counting as someone
    /// else's. A send to the wallet's own Platform or Core address writes no row (dashpay/dashwallet-ios#1688); every
    /// other send is recorded for the spending wallet (`recording`) with that answer. `spend` runs either way.
    static func recordingExternal<T>(
        _ send: CreditSend,
        spendingWalletId: Data,
        destinationOwner: CreditSendDestinationOwner,
        context: Context,
        classify: (Error) -> SendOutcome = SendOutcome.init(error:),
        _ spend: () async throws -> T
    ) async throws -> T {
        let answer: Bool?
        switch destinationOwner {
        case .spendingWallet(let walletId) where walletId == spendingWalletId:
            answer = true
        case .spendingWallet:
            DWLogger.log(
                "Credit send owner hint is for another wallet: \(send.destinationKind) destination read from the store")
            answer = paysSpendingWallet(send, walletId: spendingWalletId, in: context.modelContainer)
        case .someoneElse:
            answer = false
        case .unknownToSite:
            answer = paysSpendingWallet(send, walletId: spendingWalletId, in: context.modelContainer)
        }
        let isOwn: Bool
        switch answer {
        case true?: isOwn = true
        case false?: isOwn = false
        case nil:
            DWLogger.log("Credit send owner unknown: \(send.destinationKind) destination recorded as someone else's")
            isOwn = false
        }
        if isOwn {
            switch send.destinationKind {
            case .platform, .core:
                // Its arrival on the wallet is the History row (#1688).
                DWLogger.log("Credit send not recorded in History: own \(send.destinationKind) address")
                return try await spend()
            case .identity:
                break
            }
        }
        let owner = owner(spendingWalletId: spendingWalletId, network: context.network)
        return try await recording(
            send, isOwnDestination: isOwn, owner: { owner },
            isWalletPresent: { isWallet(spendingWalletId, in: context.modelContainer) },
            dao: context.dao, now: context.now, classify: classify, spend)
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
        isOwnDestination: Bool = false,
        owner currentOwner: () -> Owner?,
        isWalletPresent: () -> Bool?,
        dao: CreditSendActivityDAO = .shared,
        now: () -> Date = Date.init,
        classify: (Error) -> SendOutcome = SendOutcome.init(error:),
        _ spend: () async throws -> T
    ) async throws -> T {
        let operationId = UUID().uuidString
        let recorded: Bool
        if let owner = currentOwner() {
            recorded = dao.insert(
                send, operationId: operationId, walletId: owner.walletId, scope: owner.scope,
                isOwnDestination: isOwnDestination, status: .submitting, sentAt: now(), isWalletPresent: isWalletPresent)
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
