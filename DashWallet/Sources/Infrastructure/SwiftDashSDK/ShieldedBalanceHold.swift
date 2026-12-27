//
//  ShieldedBalanceHold.swift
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
//  The one hold predicate (identity-shielded data-model «Hold predicate», AC-06, AC-10, AC-17): which
//  shielded balances of the wallet a transfer holds, from its pending state or its outcome until a sync
//  has found the notes it created for the wallet. Derived from the SDK's activity rows and notes only, so
//  a relaunch gives the same answer. Every display and plan reads this, never its own copy.
//

import Foundation
import SwiftDashSDK
import SwiftData

/// Why a balance is held.
enum ShieldedHoldReason: Equatable {
    /// A transfer that touches it has no settled outcome yet.
    case pending
    /// A transfer that touches it settled, and a sync has not found all of its own outputs yet.
    case awaitingScan

    /// The SCR-04 note for a balance held for this reason.
    var heldBannerText: String {
        switch self {
        case .pending:
            String(localized: "A transfer is still confirming. Don't resend it.",
                   comment: "Internal Transfer: a submitted transfer has no settled outcome yet")
        case .awaitingScan:
            String(localized: "Your Shielded balance is updating. This can take a few minutes.",
                   comment: "A Shielded balance waits for a sync: a transfer's notes not found yet, or the balance not read yet")
        }
    }

    var logName: String {
        switch self {
        case .pending: "pending"
        case .awaitingScan: "awaitingScan"
        }
    }
}

/// A holding row's identity within its wallet: the SDK's upsert key, which a status change (pending to confirmed)
/// keeps. A row's timestamps do not tell rows apart or order them.
struct ShieldedHoldRowKey: Hashable {
    let accountIndex: UInt32
    let entryId: Data
}

/// One held balance: its reason (pending wins), the start time of the oldest row holding it and of the newest one,
/// the rows holding it (`rows`: empty for a hold no read saw a row for, a failed read's candidate), and the credits its rows' own outputs still have to bring to this account once a sync finds them (change, and a
/// payment to this account); nil when that is not known (a paid address no account could answer for, a failed read,
/// a spent note not seen spent yet, or no balance read since the newest row: `ShieldedHoldFigureBaseline`).
struct ShieldedBalanceHold: Equatable {
    let reason: ShieldedHoldReason
    let since: Date
    let latest: Date
    let missingCredits: UInt64?
    let rows: Set<ShieldedHoldRowKey>

    init(
        reason: ShieldedHoldReason, since: Date, latest: Date? = nil, missingCredits: UInt64? = nil,
        rows: Set<ShieldedHoldRowKey> = []
    ) {
        self.reason = reason
        self.since = since
        self.latest = latest ?? since
        self.missingCredits = missingCredits
        self.rows = rows
    }

    func withMissingCredits(_ missing: UInt64?) -> ShieldedBalanceHold {
        ShieldedBalanceHold(reason: reason, since: since, latest: latest, missingCredits: missing, rows: rows)
    }
}

/// When a held account's figure may be published: only beside a balance read taken after its newest holding row.
/// Shielded's read changes at a completed pass, and the first pass to complete after a check saw a row may have
/// started before it, so a figure waits for the second. A newer row, or a hold that ended,
/// starts the wait again; an older newest row (the newest one stopped holding) does not.
struct ShieldedHoldFigureBaseline {
    /// Per held account: the rows a check saw it held by, and the passes counted when a check first saw the newest of
    /// them. Rows are told apart by their key, never by their time.
    private var seen: [UInt32: (rows: Set<ShieldedHoldRowKey>, passCount: Int)] = [:]

    /// `held` with the figure of every account still waiting removed; `passCount` counts completed passes.
    mutating func publishing(_ held: [UInt32: ShieldedBalanceHold], passCount: Int) -> [UInt32: ShieldedBalanceHold] {
        seen = seen.filter { held[$0.key] != nil }
        var published = held
        for (account, hold) in held {
            if let first = seen[account], hold.rows.isSubset(of: first.rows) {
                // The same rows, or fewer once one stopped holding: the passes since then count.
            } else {
                seen[account] = (hold.rows, passCount)
            }
            if let first = seen[account], passCount < first.passCount + 2 {
                published[account] = hold.withMissingCredits(nil)
            }
        }
        return published
    }
}

/// The one published read of the holds for the Shielded balance's wallet and network (`scope`): the predicate's
/// held accounts, the accounts a spend is running or waiting on (`spending`), and Shielded while the sync owner
/// keeps develop's transient zero (`isShieldedBalanceReconciling`) or while the balance shown has not had its holds
/// read yet (`unread`). Readers ask this only.
struct ShieldedHoldState: Equatable {
    static let none = ShieldedHoldState(held: [:], shieldedReconciling: false)

    let held: [UInt32: ShieldedBalanceHold]
    let shieldedReconciling: Bool
    /// The wallet and network the holds were read for; `nil` before a read.
    let scope: ShieldedBalanceController.Scope?
    /// Accounts with a spend that started and whose notes no completed pass has looked for yet.
    let spending: Set<UInt32>
    /// A Shielded balance is shown whose holds are not read yet (a wallet switch, a relaunch).
    let unread: Bool

    init(
        held: [UInt32: ShieldedBalanceHold], shieldedReconciling: Bool,
        scope: ShieldedBalanceController.Scope? = nil, spending: Set<UInt32> = [], unread: Bool = false
    ) {
        self.held = held
        self.shieldedReconciling = shieldedReconciling
        self.scope = scope
        self.spending = spending
        self.unread = unread
    }

    func isHeld(_ account: UInt32) -> Bool {
        held[account] != nil || spending.contains(account) || (account == 0 && (shieldedReconciling || unread))
    }

    /// The balance `account` shows: the read one when it is not held; while held, the read one plus what the hold
    /// still has to find (the figure exists only once the read leaves the spent notes out, and the read does not
    /// count the outputs not found yet); nil when either is not known, and for Shielded while develop's transient
    /// zero keeps the read from before the transfer, whatever its rows hold.
    func expectedCredits(of account: UInt32, read: UInt64?) -> UInt64? {
        guard let read else { return nil }
        guard isHeld(account) else { return read }
        if spending.contains(account) || (account == 0 && (shieldedReconciling || unread)) { return nil }
        guard let hold = held[account], let missing = hold.missingCredits else { return nil }
        let (sum, overflow) = read.addingReportingOverflow(missing)
        return overflow ? nil : sum
    }

    /// The balance a spend may plan from: the read one while `account` is not held, nil while it is (whatever its
    /// expected figure: the change is not found yet, so it cannot be spent).
    func spendableCredits(of account: UInt32, read: UInt64?) -> UInt64? {
        isHeld(account) ? nil : read
    }

    /// Why `account` is held, `nil` when it is not: a running spend is pending; develop's transient zero and an
    /// unread balance read as awaiting a scan.
    func reason(of account: UInt32) -> ShieldedHoldReason? {
        if spending.contains(account) { return .pending }
        if let reason = held[account]?.reason { return reason }
        return isHeld(account) ? .awaitingScan : nil
    }
}

/// One evaluation of the predicate for the wallet in `scope`. `readFailed`: the stored rows or notes could not be
/// read, so `held` holds every candidate and the publisher keeps the holds it had as well.
struct ShieldedHoldRead {
    let scope: ShieldedOwnershipScope
    let held: [UInt32: ShieldedBalanceHold]
    var readFailed = false
}

/// A spend row's outcome, from the SDK's raw `status`.
private enum ShieldedSpendOutcome {
    case pending
    case confirmed
    case failed
    /// `3` (recovery stopped without proof either way) or a value this build does not know: not rejected for
    /// certain, so it holds like a settled transfer until its own outputs are found.
    case unknown

    init(rawStatus: Int) {
        switch rawStatus {
        case 0: self = .pending
        case 1: self = .confirmed
        case 2: self = .failed
        default: self = .unknown
        }
    }
}

/// Whose a 43-byte paid address is, as the ownership check answers it.
enum ShieldedAddressOwner: Equatable {
    /// The address of this account of the wallet.
    case own(UInt32)
    /// No account of the wallet owns it.
    case notOwn
    /// The check could not tell (an account not bound, an SDK error): the predicate holds as if it were own.
    case unknown
}

enum ShieldedBalanceHoldPredicate {
    private static let commitmentSize = 32
    private static let addressSize = 43

    /// The held accounts among the wallet's `rows` (its activity rows) given its `notes` (every note of the
    /// wallet, spent ones included). `candidates` are the wallet's shielded accounts a paid output could belong to;
    /// `owner` answers whose a 43-byte address is, and is asked only for a row that can still hold. An unknown
    /// answer never ends a hold: the row counts its paid output as own and holds every candidate.
    static func heldAccounts(
        rows: [PersistentShieldedActivity], notes: [PersistentShieldedNote], candidates: [UInt32],
        owner: (Data) -> ShieldedAddressOwner
    ) -> [UInt32: ShieldedBalanceHold] {
        let noteCmxs = Set(notes.map(\.cmx))
        let noteValues = Dictionary(notes.map { ($0.nullifier, $0.value) }, uniquingKeysWith: { first, _ in first })
        let notesByCmx = Dictionary(notes.map { ($0.cmx, $0) }, uniquingKeysWith: { first, _ in first })
        let seenSpent = Set(notes.filter(\.isSpent).map(\.nullifier))
        var held: [UInt32: ShieldedBalanceHold] = [:]
        for row in rows where !row.spentNullifiers.isEmpty {
            guard let hold = hold(of: row, noteCmxs: noteCmxs, noteValues: noteValues, owner: owner) else {
                continue
            }
            let since = Date(timeIntervalSince1970: TimeInterval(row.createdAtMs) / 1000)
            let paidAccounts: [UInt32]
            switch hold.paid {
            case .own(let account): paidAccounts = [account]
            case .notOwn: paidAccounts = []
            case .unknown: paidAccounts = candidates
            }
            let missing = missingCredits(
                of: row, paid: hold.paid, noteValues: noteValues, notesByCmx: notesByCmx, seenSpent: seenSpent)
            // A payment to the paying account's own address names that account twice: it is held once.
            var accounts: [UInt32] = []
            for account in [row.accountIndex] + paidAccounts where !accounts.contains(account) {
                accounts.append(account)
            }
            let key = ShieldedHoldRowKey(accountIndex: row.accountIndex, entryId: row.entryId)
            for account in accounts {
                let hold = ShieldedBalanceHold(
                    reason: hold.reason, since: since, missingCredits: missing.map { $0[account] ?? 0 }, rows: [key])
                held[account] = combined(held[account], hold)
            }
        }
        return held
    }

    /// The held accounts of `walletId` from its stored rows (Failed ones left out) and notes; `nil` when either
    /// fetch fails. A failed read is never an empty one: the caller holds instead (`heldAfterFailedRead`).
    static func read(
        in context: ModelContext, walletId: Data, candidates: [UInt32], owner: (Data) -> ShieldedAddressOwner
    ) -> [UInt32: ShieldedBalanceHold]? {
        read(
            rows: {
                try context.fetch(FetchDescriptor<PersistentShieldedActivity>(
                    predicate: #Predicate { $0.walletId == walletId && $0.status != 2 }))
            },
            notes: {
                try context.fetch(FetchDescriptor<PersistentShieldedNote>(
                    predicate: #Predicate { $0.walletId == walletId }))
            },
            candidates: candidates, owner: owner)
    }

    /// The held accounts from the rows and notes `rows` and `notes` fetch; `nil` when either throws.
    static func read(
        rows fetchRows: () throws -> [PersistentShieldedActivity],
        notes fetchNotes: () throws -> [PersistentShieldedNote],
        candidates: [UInt32], owner: (Data) -> ShieldedAddressOwner
    ) -> [UInt32: ShieldedBalanceHold]? {
        let rows: [PersistentShieldedActivity]
        let notes: [PersistentShieldedNote]
        do {
            rows = try fetchRows()
            notes = try fetchNotes()
        } catch {
            return nil
        }
        return heldAccounts(rows: rows, notes: notes, candidates: candidates, owner: owner)
    }

    /// Every hold of `previous` (the published read) and of `held` (a check that cannot end a hold), per account: a
    /// hold `held` lacks stays as published, and an account both hold is held by the rows of either. Both describe the
    /// same transfers, so no figure is added: an account both hold
    /// keeps its published figure while its newest row is the same (notes found since are not in the balance read
    /// yet), and has none once a newer row holds it; an account only `held` holds has none (no read beside it yet).
    static func keeping(
        _ previous: [UInt32: ShieldedBalanceHold], _ held: [UInt32: ShieldedBalanceHold]
    ) -> [UInt32: ShieldedBalanceHold] {
        var kept = previous
        for (account, fresh) in held {
            guard let old = previous[account] else {
                kept[account] = fresh.withMissingCredits(nil)
                continue
            }
            let reason: ShieldedHoldReason =
                old.reason == .pending || fresh.reason == .pending ? .pending : .awaitingScan
            kept[account] = ShieldedBalanceHold(
                reason: reason, since: min(old.since, fresh.since), latest: max(old.latest, fresh.latest),
                missingCredits: fresh.rows.isSubset(of: old.rows) ? old.missingCredits : nil,
                rows: old.rows.union(fresh.rows))
        }
        return kept
    }

    /// Whether `held` differs from `previous` (the published read) in its accounts, an account's rows or an account's
    /// reason: an account held newly or no longer (a spend that sent nothing for certain releases its pending hold), a
    /// row added, or a pending hold released. No published read (`nil`: the first read of a wallet) counts as a change.
    /// A row that only changed its status is the same row, and a figure or a time is not part of the set.
    static func changes(_ previous: [UInt32: ShieldedBalanceHold]?, to held: [UInt32: ShieldedBalanceHold]) -> Bool {
        guard let previous else { return true }
        guard Set(previous.keys) == Set(held.keys) else { return true }
        return held.contains { account, hold in
            guard let old = previous[account] else { return true }
            return hold.rows != old.rows || hold.reason != old.reason
        }
    }

    /// What a failed read holds: every hold `previous` had, without its figure (the read cannot tell it, nor whether
    /// a newer transfer holds the account) and with its rows and newest row unchanged (the figure's wait restarts only
    /// for a row a read saw), and every other candidate as awaiting a scan since `now`, held by no known row. A failed read never ends a hold, and
    /// failed reads in a row give one state.
    static func heldAfterFailedRead(
        previous: [UInt32: ShieldedBalanceHold], candidates: [UInt32], now: Date
    ) -> [UInt32: ShieldedBalanceHold] {
        var held = previous.mapValues { $0.withMissingCredits(nil) }
        for account in candidates where held[account] == nil {
            held[account] = ShieldedBalanceHold(reason: .awaitingScan, since: now)
        }
        return held
    }

    /// Why `row` holds and whose its paid output is, or `nil` when it holds nothing. Cheap checks first: the
    /// status, then whether every visible output is already found; the owner is asked only after that.
    private static func hold(
        of row: PersistentShieldedActivity, noteCmxs: Set<Data>, noteValues: [Data: UInt64],
        owner: (Data) -> ShieldedAddressOwner
    ) -> (reason: ShieldedHoldReason, paid: ShieldedAddressOwner)? {
        switch ShieldedSpendOutcome(rawStatus: row.status) {
        case .pending:
            return (.pending, paidOwner(of: row, owner: owner))
        case .failed:
            return nil
        case .confirmed, .unknown:
            // A row rebuilt from a sync, or one with no fee: the scan that wrote it found its notes. It may also fold
            // several payments into one row.
            guard row.hasFee, !row.isRebuiltBySync else { return nil }
            let outputs = chunks(row.noteCmxs)
            let found = outputs.filter { noteCmxs.contains($0) }.count
            guard found < outputs.count else { return nil }
            guard let hasChange = hasChange(row, noteValues: noteValues) else {
                // A spent note's value is not in the store, so whether there was change is not known: every
                // recorded output (the SDK leaves dummy outputs out) but a paid one to someone else is waited for.
                let owner = paidOwner(of: row, owner: owner)
                let notOwnOutputs: Int
                switch owner {
                case .notOwn: notOwnOutputs = row.counterparty.count == addressSize ? 1 : 0
                case .own, .unknown: notOwnOutputs = 0
                }
                return found < outputs.count - notOwnOutputs ? (.awaitingScan, owner) : nil
            }
            let change = hasChange ? 1 : 0
            // Without a paid output of the wallet the change alone can hold: no need to ask.
            if found >= change + 1 { return nil }
            let owner = paidOwner(of: row, owner: owner)
            let paidOutputs: Int
            switch owner {
            case .own, .unknown: paidOutputs = 1
            case .notOwn: paidOutputs = 0
            }
            return found < change + paidOutputs ? (.awaitingScan, owner) : nil
        }
    }

    /// What `row`'s own outputs still have to bring to each account: its change to the paying account and the paid
    /// amount to an own paid account, less the value of the outputs already found on that account. Nil when the paid
    /// output may be any account's (`.unknown`), and while a note the row spent is not marked spent in `seenSpent`
    /// (or is not in the store): until then a read may still count it (after a relaunch no reservation leaves it out),
    /// and a figure added to that read would count the money twice. The notes are marked spent at the send's settled
    /// outcome, or by a sync for an unknown outcome or after a relaunch.
    private static func missingCredits(
        of row: PersistentShieldedActivity, paid: ShieldedAddressOwner, noteValues: [Data: UInt64],
        notesByCmx: [Data: PersistentShieldedNote], seenSpent: Set<Data>
    ) -> [UInt32: UInt64]? {
        guard chunks(row.spentNullifiers).allSatisfy(seenSpent.contains) else { return nil }
        var expected: [UInt32: UInt64] = [:]
        let spent = chunks(row.spentNullifiers).reduce(UInt64(0)) { $0 &+ (noteValues[$1] ?? 0) }
        let leaving = leavingValue(of: row)
        if spent > leaving { expected[row.accountIndex, default: 0] &+= spent - leaving }
        switch paid {
        case .own(let account): expected[account, default: 0] &+= row.amount
        case .notOwn: break
        case .unknown: return nil
        }
        for cmx in chunks(row.noteCmxs) {
            guard let found = notesByCmx[cmx], let owed = expected[found.accountIndex] else { continue }
            expected[found.accountIndex] = owed > found.value ? owed - found.value : 0
        }
        return expected
    }

    /// Whose `row`'s paid address is; only a 43-byte shielded address can be the wallet's, so nothing else is asked.
    private static func paidOwner(
        of row: PersistentShieldedActivity, owner: (Data) -> ShieldedAddressOwner
    ) -> ShieldedAddressOwner {
        row.counterparty.count == addressSize ? owner(row.counterparty) : .notOwn
    }

    /// What left the spent notes: the amount plus the fee, except for the kinds whose amount is the fee
    /// itself (`13` PrivateDocumentCreate, `14` PrivateContactRequest).
    private static func leavingValue(of row: PersistentShieldedActivity) -> UInt64 {
        switch row.kindTag {
        case 13, 14: return row.fee
        default: return row.amount &+ row.fee
        }
    }

    /// Whether the notes `row` spent are worth more than what left them: the rest came back as change. `nil` while
    /// the value of a note it spent is not in the store: a missing value is not 0.
    private static func hasChange(_ row: PersistentShieldedActivity, noteValues: [Data: UInt64]) -> Bool? {
        var spent: UInt64 = 0
        for nullifier in chunks(row.spentNullifiers) {
            guard let value = noteValues[nullifier] else { return nil }
            spent &+= value
        }
        return spent > leavingValue(of: row)
    }

    /// Two holds of one account from different rows of one read: the figures add up (nil when either is unknown).
    private static func combined(_ old: ShieldedBalanceHold?, _ new: ShieldedBalanceHold) -> ShieldedBalanceHold {
        guard let old else { return new }
        let reason: ShieldedHoldReason = old.reason == .pending || new.reason == .pending ? .pending : .awaitingScan
        var missing: UInt64?
        if let oldMissing = old.missingCredits, let newMissing = new.missingCredits {
            let (sum, overflow) = oldMissing.addingReportingOverflow(newMissing)
            missing = overflow ? nil : sum
        }
        return ShieldedBalanceHold(
            reason: reason, since: min(old.since, new.since), latest: max(old.latest, new.latest),
            missingCredits: missing, rows: old.rows.union(new.rows))
    }

    private static func chunks(_ data: Data) -> [Data] {
        stride(from: 0, to: data.count - data.count % commitmentSize, by: commitmentSize).map {
            data.subdata(in: data.startIndex + $0 ..< data.startIndex + $0 + commitmentSize)
        }
    }
}

/// Why a shielded spend was not started. Nothing was sent.
enum ShieldedSpendRefusal: Error, Equatable {
    /// A transfer holds the source account (or one is running from it).
    case held(ShieldedHoldReason)
    /// The holds of the balance's wallet are not read yet, or the spend runs on another wallet than the balance's (a
    /// wallet switch, a relaunch): try again.
    case balanceNotRead
}

extension ShieldedSpendRefusal: LocalizedError {
    var errorDescription: String? {
        switch self {
        case .held(.pending):
            return String(
                localized: "Nothing was sent: an earlier transfer from this balance is still confirming. Try again once it settles.",
                comment: "A shielded spend refused before sending: an earlier transfer from the same balance has no outcome yet")
        case .held(.awaitingScan):
            return String(
                localized: "Nothing was sent: your Shielded balance is updating. Try again in a few minutes.",
                comment: "A shielded spend refused before sending: the balance waits for a sync")
        case .balanceNotRead:
            return String(
                localized: "Your Shielded balance is still loading. Nothing was sent. Try again in a moment.",
                comment: "A shielded spend refused: the balance's holds are not read yet")
        }
    }
}

/// A started shielded spend, as `beginShieldedSpend` marked it.
struct ShieldedSpendTicket: Equatable {
    let id: UUID
    let account: UInt32
}

/// The sync owner's side of a shielded spend: the one place a spend starts and ends.
@MainActor
protocol ShieldedSpendGate: AnyObject {
    /// Reads the holds again and checks a spend without marking anything (a screen's last check before the PIN).
    func checkShieldedSpendNow(account: UInt32, walletId: Data) throws
    func beginShieldedSpend(account: UInt32, walletId: Data) throws -> ShieldedSpendTicket
    func endShieldedSpend(_ ticket: ShieldedSpendTicket, sentNothing: Bool)
}

extension PlatformAddressSyncCoordinator: ShieldedSpendGate {}

/// Runs every shielded spend of the app (`check_shielded_spend_outcome.py` keeps every SDK spend call inside it).
/// Before the SDK call the sync owner reads the holds again and refuses a held or unread source
/// (`ShieldedSpendRefusal`, nothing sent), else marks the source held. After it, on every path, it hears the
/// outcome: nothing sent for certain (`SpendFailureProof`) drops the mark, anything else keeps it until a pass.
/// Errors are rethrown. `walletId` is the wallet the spend runs on: refused unless it is the Shielded balance's.
/// `gate` is the sync owner unless a test brings one.
@MainActor
func runShieldedSpend<T>(
    account: UInt32 = 0, walletId: Data, gate: ShieldedSpendGate? = nil, _ spend: () async throws -> T
) async throws -> T {
    let gate = gate ?? PlatformAddressSyncCoordinator.shared
    let ticket = try gate.beginShieldedSpend(account: account, walletId: walletId)
    do {
        let value = try await spend()
        gate.endShieldedSpend(ticket, sentNothing: false)
        return value
    } catch {
        gate.endShieldedSpend(ticket, sentNothing: SpendFailureProof.sentNothing(error, afterSpendCall: true))
        throw error
    }
}

extension PersistentShieldedActivity {
    /// Whether a sync rebuilt this row from the notes it found, rather than the SDK recording a payment it made. Such a
    /// row may fold several payments together, and its height is the scan batch's bound, not its block. The SDK marks
    /// it with no creation time (a first scan or a restore) or with a note position (a later sync that dated it); a
    /// payment the SDK records itself has neither.
    var isRebuiltBySync: Bool { createdAtMs == 0 || hasMinNotePosition }
}
