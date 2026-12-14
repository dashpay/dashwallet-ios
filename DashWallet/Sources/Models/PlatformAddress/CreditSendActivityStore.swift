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
//  A removed wallet keeps no row; a removal that fails keeps them all. Each
//  removal of a wallet on a scope is recorded durably before the SDK deletion
//  (`CreditSendRemovalMarkers`, `removing`): a deletion that throws rolls it
//  back and keeps the rows; one that returns turns it into `erase-owed`,
//  deletes the rows and drops the marker. A marked wallet's rows are hidden.
//  What an interruption or a failed delete leaves is resolved when the wiper
//  starts and at launch (`resolveRemovals`): `erase-owed` deletes again;
//  `removing` commits when the wallet's recovery phrase is gone and rolls back
//  when it is still kept. Importing the phrase again erases any marked rows
//  first, so the old wallet's sends never come back; the Keychain recovery of
//  a wallet rolls a `removing` marker back. A send that captured its wallet
//  before the removal is written while it is `removing` (a commit erases it, a
//  rollback keeps it) and refused once its rows are owed or erased. The full
//  wipe erases every row and marker before its commit point, and refuses
//  every write until its runtime teardown. A settle only updates a row that
//  exists.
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

// MARK: - Removal markers

/// The durable record of a wallet's removal from the ledger on one scope: one file per wallet,
/// `<directory>/<scope>/<wallet id hex>`, holding its state, written and flushed to stable storage like
/// `SPVChainStoreRebuild`'s markers so an interruption cannot lose it while keeping what followed.
struct CreditSendRemovalMarkers {
    enum State: String {
        /// Armed before the SDK deletion; its outcome is not known yet.
        case removing
        /// The SDK deletion returned: the wallet's rows are to be deleted.
        case eraseOwed = "erase-owed"
    }

    struct Entry: Equatable {
        let walletId: Data
        let scope: String
        let state: State
    }

    /// The marker directory, read when a marker is used.
    let directory: () throws -> URL

    static let live = CreditSendRemovalMarkers { try WalletLocalStoreRoots.inDocuments().creditSendRemovals }

    func set(_ state: State, walletId: Data, scope: String, fileManager: FileManager = .default) throws {
        let root = try directory()
        let scoped = root.appendingPathComponent(scope, isDirectory: true)
        try fileManager.createDirectory(at: scoped, withIntermediateDirectories: true)
        let marker = scoped.appendingPathComponent(SPVChainStoreRebuild.name(for: walletId), isDirectory: false)
        try Data(state.rawValue.utf8).write(to: marker, options: .atomic)
        try DurableMarkerFile.flushToStableStorage(marker)
        try DurableMarkerFile.flushDirectories(from: scoped, through: root.deletingLastPathComponent())
    }

    /// Removes the marker; a missing one is not an error.
    func remove(walletId: Data, scope: String, fileManager: FileManager = .default) throws {
        let scoped = try directory().appendingPathComponent(scope, isDirectory: true)
        do {
            try fileManager.removeItem(
                at: scoped.appendingPathComponent(SPVChainStoreRebuild.name(for: walletId), isDirectory: false))
        } catch where SPVChainStoreRebuild.isMissingFile(error) {
            return
        }
        // Best effort: a removal an interruption undoes is resolved again.
        try? DurableMarkerFile.flushToStableStorage(scoped)
    }

    /// Every marker on disk. A marker whose state cannot be read counts as `removing`, which hides the rows and is
    /// resolved by the recovery phrase.
    func entries(fileManager: FileManager = .default) throws -> [Entry] {
        let root = try directory()
        guard let scopes = try? fileManager.contentsOfDirectory(atPath: root.path) else { return [] }
        return try scopes.sorted().flatMap { scope -> [Entry] in
            let scoped = root.appendingPathComponent(scope, isDirectory: true)
            return try fileManager.contentsOfDirectory(atPath: scoped.path).sorted().compactMap { name in
                guard let walletId = SPVChainStoreRebuild.walletId(named: name) else { return nil }
                let text = (try? String(contentsOf: scoped.appendingPathComponent(name), encoding: .utf8)) ?? ""
                return Entry(walletId: walletId, scope: scope, state: State(rawValue: text) ?? .removing)
            }
        }
    }

    /// Removes every marker (the full wipe); a missing directory is not an error.
    func clearAll(fileManager: FileManager = .default) throws {
        do {
            try fileManager.removeItem(at: try directory())
        } catch where SPVChainStoreRebuild.isMissingFile(error) {
            return
        }
    }
}

/// The launch entry for Objective-C: resolves what earlier removals left, by the recovery phrases the Keychain keeps.
@objc(DWCreditSendRemovals)
final class CreditSendRemovals: NSObject {
    @objc static func resolveAtLaunch() {
        CreditSendActivityDAO.shared.resolveRemovals(isPhraseKept: SwiftDashSDKWalletWiper.isRecoveryPhraseKept)
    }
}

// MARK: - DAO

/// Reads and writes the ledger on the app's SQLite store (the connection `PlatformAddressActivityDAO` uses). Shared
/// like that DAO: the History projection, the ledger and the wipe all read one store. It mirrors the removal markers
/// in memory, so a write and a read check them with a dictionary lookup.
final class CreditSendActivityDAO {
    static let shared = CreditSendActivityDAO()

    private struct ScopeKey: Hashable {
        let walletId: Data
        let scope: String
    }

    private let connection: () -> Connection
    private let postWrite: () -> Void
    private let markers: CreditSendRemovalMarkers
    /// Serializes the marker mirror with the writes that check it.
    private let lock = NSLock()
    /// The markers on disk, read on first use.
    private var marks: [ScopeKey: CreditSendRemovalMarkers.State]?
    /// Wallets whose removal erased their rows in this process: their late sends are refused until the phrase is
    /// imported again.
    private var removed: Set<ScopeKey> = []
    /// The full wipe erased every row: every write is refused until its runtime teardown.
    private var isWiping = false

    init(
        connection: @escaping () -> Connection = { DatabaseConnection.shared.db },
        postWrite: @escaping () -> Void = CreditSendActivityDAO.postRecorded,
        markers: CreditSendRemovalMarkers = .live
    ) {
        self.connection = connection
        self.postWrite = postWrite
        self.markers = markers
    }

    private var db: Connection { connection() }

    /// The marker mirror; the caller holds `lock`.
    private func currentMarks() -> [ScopeKey: CreditSendRemovalMarkers.State] {
        if let marks { return marks }
        let read: [ScopeKey: CreditSendRemovalMarkers.State]
        do {
            read = Dictionary(try markers.entries().map { (ScopeKey(walletId: $0.walletId, scope: $0.scope), $0.state) },
                              uniquingKeysWith: { first, _ in first })
        } catch {
            DWLogger.log("History removal markers could not be read; none applied")
            read = [:]
        }
        marks = read
        return read
    }

    private func setMark(_ state: CreditSendRemovalMarkers.State?, for key: ScopeKey) {
        var current = currentMarks()
        current[key] = state
        marks = current
    }

    /// Posts `.creditSendActivityRecorded` on the main queue.
    static func postRecorded() {
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .creditSendActivityRecorded, object: nil)
        }
    }

    /// Writes one send, unless the full wipe runs, its wallet's rows are owed an erase (`erase-owed`) or were erased
    /// in this process: a send that captured its wallet before the removal writes nothing after it. While the removal
    /// is `removing` the send is written; a commit erases it, a rollback keeps it. False when nothing was written; a
    /// failed statement, an operation id already recorded included, is decided by the statement itself, not a later
    /// read of the shared connection.
    @discardableResult
    func insert(
        _ send: CreditSend, operationId: String, walletId: Data, scope: String, isOwnDestination: Bool = false,
        status: CreditSendStatus, sentAt: Date
    ) -> Bool {
        typealias S = CreditSendActivitySchema
        let key = ScopeKey(walletId: walletId, scope: scope)
        lock.lock()
        defer { lock.unlock() }
        if isWiping {
            DWLogger.log("Credit send not recorded in History: the wallet wipe runs")
            return false
        }
        if removed.contains(key) {
            DWLogger.log("Credit send not recorded in History: its wallet was removed")
            return false
        }
        switch currentMarks()[key] {
        case .eraseOwed?:
            DWLogger.log("Credit send not recorded in History: its wallet's rows are owed an erase")
            return false
        case .removing?, nil:
            break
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

    /// The wallet's sends on `scope`, newest first; none while its removal is marked.
    func records(walletId: Data, scope: String) -> [CreditSendRecord] {
        typealias S = CreditSendActivitySchema
        let key = ScopeKey(walletId: walletId, scope: scope)
        lock.lock()
        let isHidden = currentMarks()[key] != nil || removed.contains(key)
        lock.unlock()
        guard !isHidden else { return [] }
        let query = S.table
            .filter(S.colWalletId == walletId && S.colScope == scope)
            .order(S.colSentAt.desc, S.colId.desc)
        let rows: [SQLite.Row]
        do {
            rows = try db.prepareRowIterator(query).map { $0 }
        } catch {
            DWLogger.log("History credit sends could not be read")
            return []
        }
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

    /// Records, durably, that the wallet is being removed on `scope`, before its SDK deletion. Throws when the marker
    /// could not be written: nothing is destroyed yet, and the removal stops.
    func armRemoval(walletId: Data, scope: String) throws {
        lock.lock()
        defer { lock.unlock() }
        try markers.set(.removing, walletId: walletId, scope: scope)
        setMark(.removing, for: ScopeKey(walletId: walletId, scope: scope))
    }

    /// The SDK deletion threw: the wallet stays, with every row. A marker that cannot be removed stays and is resolved
    /// later by the recovery phrase, which the wallet still has.
    func rollBackRemoval(walletId: Data, scope: String) {
        lock.lock()
        defer { lock.unlock() }
        rollBack(ScopeKey(walletId: walletId, scope: scope))
    }

    /// The SDK deletion returned: the wallet's rows are erased. True when they are; false when the erase failed, which
    /// leaves the marker `erase-owed` (the rows hidden) for the next resolve.
    @discardableResult
    func commitRemoval(walletId: Data, scope: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return commit(ScopeKey(walletId: walletId, scope: scope))
    }

    /// Resolves what earlier removals left: `erase-owed` erases again; `removing` commits when the wallet's recovery
    /// phrase is gone (`isPhraseKept` false) and rolls back when it is kept (true); an unknown answer (nil) leaves it.
    /// Run when the wiper starts and at launch.
    func resolveRemovals(isPhraseKept: (Data) -> Bool?) {
        lock.lock()
        defer { lock.unlock() }
        var committed = 0, rolledBack = 0, left = 0
        for (key, state) in currentMarks() {
            switch state {
            case .eraseOwed:
                if commit(key) { committed += 1 } else { left += 1 }
            case .removing:
                switch isPhraseKept(key.walletId) {
                case false?:
                    if commit(key) { committed += 1 } else { left += 1 }
                case true?:
                    rollBack(key)
                    rolledBack += 1
                case nil:
                    left += 1
                }
            }
        }
        if committed + rolledBack + left > 0 {
            DWLogger.log("History removals resolved: erased=\(committed) kept=\(rolledBack) left=\(left)")
        }
    }

    /// The recovery phrase of the wallet is being imported on `scope`: rows a removal marked are erased first, so the
    /// old wallet's sends never come back, and the wallet's sends are written again. Throws when the erase failed;
    /// the import then stops before it stores the phrase.
    func prepareImport(walletId: Data, scope: String) throws {
        let key = ScopeKey(walletId: walletId, scope: scope)
        lock.lock()
        defer { lock.unlock() }
        if currentMarks()[key] != nil {
            try delete(walletId: walletId, scope: scope)
            try markers.remove(walletId: walletId, scope: scope)
            setMark(nil, for: key)
        }
        removed.remove(key)
    }

    /// The wallet is recreated from the phrase its Keychain kept: a `removing` marker is rolled back (its rows kept);
    /// rows owed an erase are erased (logged when they cannot be). Its sends are written again once no marker is left.
    func prepareRecovery(walletId: Data, scope: String) {
        let key = ScopeKey(walletId: walletId, scope: scope)
        lock.lock()
        defer { lock.unlock() }
        switch currentMarks()[key] {
        case .removing?:
            rollBack(key)
        case .eraseOwed?:
            _ = commit(key)
        case nil:
            break
        }
        if currentMarks()[key] == nil { removed.remove(key) }
    }

    /// The caller holds `lock`.
    private func rollBack(_ key: ScopeKey) {
        do {
            try markers.remove(walletId: key.walletId, scope: key.scope)
            setMark(nil, for: key)
        } catch {
            DWLogger.log("History removal marker not removed on rollback; resolved later")
        }
    }

    /// The caller holds `lock`.
    private func commit(_ key: ScopeKey) -> Bool {
        removed.insert(key)
        do {
            try markers.set(.eraseOwed, walletId: key.walletId, scope: key.scope)
            setMark(.eraseOwed, for: key)
        } catch {
            DWLogger.log("History removal marker not advanced; erasing anyway")
        }
        do {
            try delete(walletId: key.walletId, scope: key.scope)
        } catch {
            DWLogger.log("History rows of a removed wallet not erased; erased at the next resolve")
            return false
        }
        do {
            try markers.remove(walletId: key.walletId, scope: key.scope)
            setMark(nil, for: key)
        } catch {
            DWLogger.log("History removal marker not removed after the erase; resolved again later")
        }
        return true
    }

    /// The full wipe: refuses every write until `endWipe`, then erases every row and marker. False when either could
    /// not be erased; writes are then allowed again and the rows stay for a retry.
    func eraseAllForWipe() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        isWiping = true
        do {
            try deleteAll()
            try markers.clearAll()
            marks = [:]
            removed = []
            return true
        } catch {
            isWiping = false
            return false
        }
    }

    /// The wipe's runtime teardown is over: writes are allowed again.
    func endWipe() {
        lock.lock()
        defer { lock.unlock() }
        isWiping = false
    }

    /// Removes one wallet's sends on `scope`. Throws when the delete failed.
    func delete(walletId: Data, scope: String) throws {
        typealias S = CreditSendActivitySchema
        let changes = try db.run(S.table.filter(S.colWalletId == walletId && S.colScope == scope).delete())
        if changes > 0 { postWrite() }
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
                isOwnDestination: isOwnDestination, status: .submitting, sentAt: now())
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
