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
//  observes only balance increases. So the app records such a send where it
//  makes it, and Home History shows the record.
//
//  Recorded here: what an app moves through `dashpay://sign`, and the top-up
//  that comes with such a request (`AppSignHistory`). The Send and Internal
//  Transfer screens record theirs on the external-send branch
//  (dashpay/dashwallet-ios#1501), into this same table.
//
//  A row is keyed by an operation id, written as `submitting` before the send
//  and settled by its outcome. Rows belong to the wallet that spent and its
//  network's persistence scope (one per devnet). Destinations are stored in one
//  form (`CreditSend.canonicalDestination`). The ledger is local: a restored
//  wallet has none of its earlier sends.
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

    private let connection: () -> Connection
    private let postWrite: () -> Void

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

    /// Writes one send. False when the statement failed, an operation id already recorded included: the result is
    /// the statement's own, not a later read of the shared connection.
    @discardableResult
    func insert(
        _ send: CreditSend, operationId: String, walletId: Data, scope: String, isOwnDestination: Bool = false,
        status: CreditSendStatus, sentAt: Date
    ) -> Bool {
        typealias S = CreditSendActivitySchema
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

    /// Removes one wallet's sends on `scope` (the per-wallet Remove flow and each scope's deletion of the full wipe,
    /// the sweep of another devnet's scope included). Throws when the delete failed.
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
