//
//  AssetLockFailureStore.swift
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

/// The last failure a tracked asset lock's retry produced, as the diagnostic
/// export prints it.
///
/// Ticket 32104: a lock refused by Platform with a consensus error that cannot
/// change (too many inputs) looked identical to a lock waiting on the network
/// in every log export, because the error existed only in the alert the user
/// dismissed. Recording the typed error case next to the outpoint lets
/// `summary.txt` say why a lock is stuck without re-running the retry.
struct AssetLockFailureRecord: Codable, Equatable, Sendable {
    /// The typed error case (`assetLockTooManyInputs`, `consensusRejection`,
    /// `transferFailed`…) — the searchable part.
    let errorCase: String
    /// The error's own text: the SDK detail string, with the consensus code
    /// in front when the rejection carried one. Stored; what is written is
    /// `writtenDetail`.
    let detail: String
    let recordedAt: Date
    /// The error's `AppLogMessage.errorSummary`: type, case, code and a
    /// consensus rejection's code and kind. Nil for a failure stored before
    /// it existed.
    var summary: String?
    /// The detail the log line and `summary.txt` write: a wallet error's
    /// detail (the recipient mismatch's fixed sentence in place of the SDK's),
    /// because the SDK's catch-all wallet error has one summary for every
    /// cause. Nil for a consensus rejection, whose text is Platform's and
    /// whose code and kind are in the summary, and for any other error.
    var writtenDetail: String?

    /// One log-line form: `case=<errorCase> error=<summary> detail=<writtenDetail>`,
    /// with every number in the detail masked.
    var logDescription: String {
        "case=\(errorCase)" + (summary.map { " error=\($0)" } ?? "")
            + (writtenDetail.map { " detail=\(Self.maskingNumbers(in: $0))" } ?? "")
    }

    /// The longest detail written; the rest is cut before masking, since the
    /// retry writes its line on the main actor before the UI shows the failure.
    static let writtenDetailLimit = 512

    /// The SDK's text can carry a lock value or a fee (a shielded build's
    /// shortfall names both), so every word holding a digit becomes `<n>`;
    /// the words around it still tell one cause from another. A match starts
    /// only where a word starts, so each word is scanned once.
    static func maskingNumbers(in text: String) -> String {
        let bounded = text.count > writtenDetailLimit ? text.prefix(writtenDetailLimit) + "…" : text
        return bounded.replacingOccurrences(
            of: #"(?<![A-Za-z0-9_])[A-Za-z0-9_]*[0-9](?:[A-Za-z0-9_.,]*[A-Za-z0-9_])?"#,
            with: "<n>", options: .regularExpression)
    }

    /// The detail recorded for `PlatformWalletError.assetLockRecipientMismatch`
    /// in place of the SDK's text.
    static let recipientMismatchDetail = "recorded and requested shielded recipients differ"

    /// Name the error by its typed case and Error summary and keep its detail
    /// string, unwrapping the coordinator's `transferFailed` envelope so a Platform
    /// rejection reaches the log as `assetLockTooManyInputs` / `consensusRejection`
    /// rather than as the envelope's name. A recipient mismatch keeps its case
    /// name but records `recipientMismatchDetail` instead of the SDK's text.
    ///
    /// Pure: callable from tests with any `Error`.
    static func describe(_ error: Error, at date: Date = Date()) -> AssetLockFailureRecord {
        if case ShieldedTransferCoordinator.CoordinatorError.transferFailed(let inner) = error {
            return describe(inner, at: date)
        }
        if case ShieldedTransferCoordinator.CoordinatorError.environmentUnavailable(let inner) = error {
            return describe(inner, at: date)
        }
        // The recovery service reports a coordinator route's failure by its
        // display text; the typed error it came from rides along.
        if case AssetLockRecoveryService.RecoveryError.failed(_, let underlying?) = error {
            return describe(underlying, at: date)
        }
        if let platformError = error as? PlatformWalletError {
            var detail = platformError.errorDescription ?? String(describing: platformError)
            let consensus = PlatformRefusal.consensusError(in: platformError)
            if let consensus {
                detail = "consensus code=\(consensus.code) kind=\(consensus.kind) \(detail)"
            }
            // The SDK's text names both Orchard addresses; the case name says
            // all a shared log needs.
            if case .assetLockRecipientMismatch = platformError {
                detail = Self.recipientMismatchDetail
            }
            if let reason = platformError.failureReason {
                detail += " reason=\(reason)"
            }
            return AssetLockFailureRecord(
                errorCase: AppLogMessage.caseName(of: platformError) ?? String(describing: type(of: platformError)),
                detail: detail,
                recordedAt: date,
                summary: AppLogMessage.errorSummary(platformError),
                writtenDetail: consensus == nil ? detail : nil)
        }
        let typeName = String(describing: type(of: error))
        let errorCase = AppLogMessage.caseName(of: error).map { "\(typeName).\($0)" } ?? typeName
        let detail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        return AssetLockFailureRecord(
            errorCase: errorCase, detail: detail, recordedAt: date, summary: AppLogMessage.errorSummary(error))
    }
}

/// App-side memory of the last retry failure per tracked asset lock, keyed by
/// outpoint (`<txid display hex>:<vout>`, the `PersistentAssetLock.outPointHex`
/// form) so the entry survives a restore that rebuilds the SDK row.
///
/// Written only where the network call that tried the lock threw: the
/// transfer coordinator's resume calls and the recovery service's identity
/// top-up. A refusal before that call (no wallet, PIN timeout, wallet
/// switched) is logged but never stored, so it cannot overwrite the failure
/// that says why the lock is stuck.
///
/// Advisory and bounded: the newest `limit` outpoints are kept, the oldest
/// recorded entries are evicted first. Losing it costs one line in a log
/// export, never money. `shared` is the production instance: the diagnostic
/// export reads it from a main-actor static with no owner to inject from,
/// while the coordinator and the service take it by injection, and tests
/// construct their own over a private `UserDefaults` suite.
final class AssetLockFailureStore {

    /// Outpoint key → last failure. Named so the decode site can spell the
    /// type without a dictionary-literal expression.
    typealias FailureMap = [String: AssetLockFailureRecord]

    static let shared = AssetLockFailureStore()

    /// Outpoints retained. Restored wallets routinely carry dozens of
    /// `RecoveredFromChain` locks, so the cap is the bulk pass's working set
    /// plus headroom, not a handful.
    static let defaultLimit = 50

    private let defaults: UserDefaults
    private let limit: Int
    private let lock = NSLock()
    private let key = "assetLockFailure.v1.byOutPoint"
    private var cache: [String: AssetLockFailureRecord]?

    init(defaults: UserDefaults = .standard, limit: Int = AssetLockFailureStore.defaultLimit) {
        self.defaults = defaults
        self.limit = max(1, limit)
    }

    /// `<txid display hex>:<vout>` — the same key `PersistentAssetLock.outPointHex`
    /// carries, so the export can join the two without a byte-order step.
    static func outPointKey(txidWire: Data, vout: UInt32) -> String {
        displayHex(txidWire: txidWire) + ":\(vout)"
    }

    /// Wire-order txid bytes as the display-order hex a block explorer shows.
    static func displayHex(txidWire: Data) -> String {
        txidWire.reversed().map { String(format: "%02x", $0) }.joined()
    }

    /// Remember `error` as the last failure of the lock at `txidWire:vout`.
    /// Thread-safe; evicts the oldest entries past the cap.
    @discardableResult
    func record(txidWire: Data, vout: UInt32, error: Error, at date: Date = Date()) -> AssetLockFailureRecord {
        let failure = AssetLockFailureRecord.describe(error, at: date)
        record(failure, forOutPointKey: Self.outPointKey(txidWire: txidWire, vout: vout))
        return failure
    }

    func record(_ record: AssetLockFailureRecord, forOutPointKey key: String) {
        lock.lock(); defer { lock.unlock() }
        var all = loaded()
        all[key] = record
        all = Self.bounded(all, limit: limit)
        cache = all
        persist(all)
    }

    /// The last recorded failure for an outpoint, if any.
    func failure(txidWire: Data, vout: UInt32) -> AssetLockFailureRecord? {
        failure(forOutPointKey: Self.outPointKey(txidWire: txidWire, vout: vout))
    }

    func failure(forOutPointKey key: String) -> AssetLockFailureRecord? {
        lock.lock(); defer { lock.unlock() }
        return loaded()[key]
    }

    /// Every stored entry, for the diagnostic export's join.
    func allFailures() -> [String: AssetLockFailureRecord] {
        lock.lock(); defer { lock.unlock() }
        return loaded()
    }

    /// Full wipe: outpoints are gone with the wallets, so the whole map goes.
    func resetForWipe() {
        lock.lock(); defer { lock.unlock() }
        defaults.removeObject(forKey: key)
        cache = nil
    }

    /// Keep the `limit` most recently recorded entries. Pure, so the eviction
    /// order is testable without a `UserDefaults`.
    static func bounded(
        _ entries: [String: AssetLockFailureRecord],
        limit: Int
    ) -> [String: AssetLockFailureRecord] {
        guard entries.count > limit else { return entries }
        let kept = entries
            .sorted { lhs, rhs in
                if lhs.value.recordedAt != rhs.value.recordedAt {
                    return lhs.value.recordedAt > rhs.value.recordedAt
                }
                return lhs.key < rhs.key
            }
            .prefix(limit)
        return Dictionary(uniqueKeysWithValues: kept.map { ($0.key, $0.value) })
    }

    private func loaded() -> [String: AssetLockFailureRecord] {
        if let cache { return cache }
        var decoded: [String: AssetLockFailureRecord] = [:]
        if let data = defaults.data(forKey: key) {
            let stored: [String: AssetLockFailureRecord]? =
                try? JSONDecoder().decode(FailureMap.self, from: data)
            decoded = stored ?? [:]
        }
        cache = decoded
        return decoded
    }

    private func persist(_ entries: [String: AssetLockFailureRecord]) {
        guard let data = try? JSONEncoder().encode(entries) else { return }
        defaults.set(data, forKey: key)
    }
}

/// The one format every asset-lock retry outcome is logged in, whichever
/// surface ran the retry (transaction details, the bulk pass, the transfer
/// sheet's resume).
enum AssetLockRetryLog {
    static let lockRetryPrefix = "🔁 LOCK-RETRY ::"
    static let shieldPrefix = "🛡️ SHIELD-TX ::"

    private static let logger = AppLogger(category: "swift-sdk-migration.asset-lock-retry")

    /// `<prefix> <event> txid=<display hex>:<vout> type=<n> (<name>)
    /// statusBefore=<n> (<name>) <result>`. Pure, so the format is pinned by
    /// a test.
    static func line(
        prefix: String,
        event: String,
        txidWire: Data,
        vout: UInt32,
        fundingTypeRaw: Int,
        statusBeforeRaw: Int?,
        result: String
    ) -> String {
        let outPoint = AssetLockFailureStore.outPointKey(txidWire: txidWire, vout: vout)
        let type = "\(fundingTypeRaw) (\(DiagnosticLogExporter.fundingTypeName(fundingTypeRaw)))"
        let status = statusBeforeRaw
            .map { "\($0) (\(DiagnosticLogExporter.assetLockStatusName($0)))" } ?? "unknown"
        return "\(prefix) \(event) txid=\(outPoint) type=\(type) statusBefore=\(status) \(result)"
    }

    /// `<prefix> bulk count=<n> <result>`: a line about a bulk pass as a whole,
    /// for an outcome no single lock produced (the pass's one PIN prompt).
    /// Pure, so the format is pinned by a test.
    static func bulkLine(count: Int, result: String) -> String {
        "\(lockRetryPrefix) bulk count=\(count) \(result)"
    }

    /// Log a pass-level outcome. Never touches the failure store: nothing in
    /// it is a failure of one lock.
    static func logBulkOutcome(_ result: String, count: Int) {
        write(bulkLine(count: count, result: result), isFailure: false)
    }

    /// Write a finished line.
    static func write(_ line: String, isFailure: Bool) {
        if isFailure {
            logger.error("\(line, privacy: .public)")
        } else {
            logger.info("\(line, privacy: .public)")
        }
    }

    /// Log a non-failure outcome (`result` is e.g. `outcome=completed`).
    static func logOutcome(
        _ result: String,
        prefix: String = lockRetryPrefix,
        event: String,
        txidWire: Data,
        vout: UInt32,
        fundingTypeRaw: Int,
        statusBeforeRaw: Int?
    ) {
        write(
            line(prefix: prefix, event: event, txidWire: txidWire, vout: vout,
                 fundingTypeRaw: fundingTypeRaw, statusBeforeRaw: statusBeforeRaw, result: result),
            isFailure: false)
    }

    /// Log a failed retry with its typed case and detail. Log only: the
    /// surfaces that call this (transaction details, the bulk pass) see every
    /// failure, including refusals that never reached Platform, and storing
    /// those would overwrite the failure that says why the lock is stuck.
    static func logFailure(
        _ error: Error,
        prefix: String = lockRetryPrefix,
        event: String,
        txidWire: Data,
        vout: UInt32,
        fundingTypeRaw: Int,
        statusBeforeRaw: Int?
    ) {
        write(
            line(prefix: prefix, event: event, txidWire: txidWire, vout: vout,
                 fundingTypeRaw: fundingTypeRaw, statusBeforeRaw: statusBeforeRaw,
                 result: "FAILED \(AssetLockFailureRecord.describe(error).logDescription)"),
            isFailure: true)
    }

    /// The network call that tried the lock threw: store `error` as the
    /// lock's last failure, then log it. Called only at that call.
    @discardableResult
    static func recordFailure(
        _ error: Error,
        prefix: String = lockRetryPrefix,
        event: String,
        txidWire: Data,
        vout: UInt32,
        fundingTypeRaw: Int,
        statusBeforeRaw: Int?,
        store: AssetLockFailureStore
    ) -> AssetLockFailureRecord {
        let record = store.record(txidWire: txidWire, vout: vout, error: error)
        write(
            line(prefix: prefix, event: event, txidWire: txidWire, vout: vout,
                 fundingTypeRaw: fundingTypeRaw, statusBeforeRaw: statusBeforeRaw,
                 result: "FAILED \(record.logDescription)"),
            isFailure: true)
        return record
    }

    /// The attempt stopped before its network call (no wallet, PIN timeout,
    /// drain recipient unknown…): logged as an outcome with its typed case,
    /// never stored, because it says nothing about why the lock is stuck.
    static func logRefusal(
        _ error: Error,
        prefix: String = lockRetryPrefix,
        event: String,
        txidWire: Data,
        vout: UInt32,
        fundingTypeRaw: Int,
        statusBeforeRaw: Int?
    ) {
        write(
            line(prefix: prefix, event: event, txidWire: txidWire, vout: vout,
                 fundingTypeRaw: fundingTypeRaw, statusBeforeRaw: statusBeforeRaw,
                 result: "outcome=refused \(AssetLockFailureRecord.describe(error).logDescription)"),
            isFailure: true)
    }
}
