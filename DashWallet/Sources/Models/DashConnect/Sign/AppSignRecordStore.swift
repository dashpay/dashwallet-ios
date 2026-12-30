import CryptoKit
import Foundation
import SwiftDashSDK

/// A transition the wallet signed for an app, kept from before it is first
/// sent so that the same request is never signed again while a copy may be
/// on its way.
struct AppSignRecord: Codable, Equatable {
    enum State: String, Codable {
        /// Signed and stored, and waiting for the user to send it: no copy can
        /// land now.
        case signed
        /// A copy may have reached a node. Set before the bytes are handed
        /// over, so a kill in between leaves this state behind.
        case sent
        /// Platform has it. The signed bytes are dropped.
        case confirmed
    }

    /// SHA-256 of the unsigned transition of the request.
    let transitionHash: Data
    let transactionId: Data
    let identityId: Data
    let network: String
    let signedAt: Date
    var signedTransition: Data?
    var state: State
    /// The launch of the app that knows of no copy that can still land: the one
    /// that signed it, or that was told that nothing was sent or that the
    /// balance was too low. `nil` once a copy may be out.
    var neverSentIn: UUID?
    /// Platform refused the last copy because the balance was too low.
    var lacksCredits: Bool?
    /// When it was last sent.
    var sentAt: Date?
    /// Counts the times it was sent. An answer to an earlier attempt that
    /// comes after a later one started decides nothing but a confirmation.
    var attempt = 0

    /// Whether a copy may be out, by which the SDK reads the answers to the
    /// next send. Only the launch that knows otherwise says no: in a later one
    /// the record may come from a backup made before it was sent.
    func mayHaveBeenSent(in launch: UUID) -> Bool {
        neverSentIn != launch
    }

    static func hash(of transition: Data) -> Data {
        Data(SHA256.hash(data: transition))
    }

    /// Whether both are of one signature. Another wallet, or this one set up
    /// again, can have signed the same request on its own.
    func isSameSignature(as other: AppSignRecord) -> Bool {
        transactionId == other.transactionId && signedAt == other.signedAt
    }

    /// The record after `outcome` of sending `sent`, which is a record as it
    /// was at that attempt of `launch`, or `nil` when no copy can land any more
    /// and there is nothing to keep.
    func settled(by outcome: AppTransitionOutcome, of sent: AppSignRecord, in launch: UUID) -> AppSignRecord? {
        var record = self
        // Of any signature: they are all of one transition with one nonce, so
        // what the request asks for is done and no other copy can land.
        if outcome == .confirmed {
            record.state = .confirmed
            record.signedTransition = nil
            return record
        }
        guard state == .sent, attempt == sent.attempt, isSameSignature(as: sent) else { return self }
        switch outcome {
        case .confirmed, .pending:
            return record
        // The bytes are still good: another try sends the same ones.
        case .notSent:
            record.state = .signed
            record.neverSentIn = launch
            return record
        // The SDK says so only when every node refused the first copy, or a
        // proved block holds the bytes with that error: none can land any more.
        case .insufficientCredits:
            record.state = .signed
            record.neverSentIn = launch
            record.lacksCredits = true
            return record
        case .stale, .rejected:
            return nil
        }
    }
}

/// The requests that Platform refused in this run of the app, whose records
/// are gone with that, under the keys of those records. The answer can come
/// after the sheet was closed, so every sheet reads the same ones, which is
/// what `shared` is for; tests have their own. Read and written only while
/// `DashConnectStores.excludingWipe` holds off a wipe, or by a wipe.
final class AppSignRefusals: @unchecked Sendable {
    static let shared = AppSignRefusals()

    var byKey: [String: AppTransitionOutcome] = [:]
}

/// The records of signed requests, one key each under the wallet and
/// network they belong to, so the wallet's wipe takes them along
/// (`DashConnectStores`). Nothing stored is secret: a signed transition is
/// what goes on chain.
struct AppSignRecordStore {
    /// Ends the key of a record, after the scope and the request's hash.
    static let keySuffix = ".app-sign.v1"
    /// Ends the key of what is known of a request's top-up, named like its record.
    static let topUpKeySuffix = ".app-sign-top-up.v1"
    /// How long a confirmed request is remembered. Its link expired long
    /// before.
    private static let confirmedLifetime: TimeInterval = 30 * 24 * 60 * 60

    private static let logger = AppLogger(category: "dashconnect.app-sign-store")

    private let defaults: UserDefaults
    private let refusals: AppSignRefusals

    init(defaults: UserDefaults = .standard, refusals: AppSignRefusals = .shared) {
        self.defaults = defaults
        self.refusals = refusals
    }

    func record(of transitionHash: Data, scope: AppSignScope) -> AppSignRecord? {
        guard let stored = defaults.data(forKey: Self.key(transitionHash, scope)) else { return nil }
        do {
            return try PropertyListDecoder().decode(AppSignRecord.self, from: stored)
        } catch {
            Self.logger.error(
                "app sign record could not be read: \(AppConnectWriteExecutor.logDescription(of: error), privacy: .public)")
            return nil
        }
    }

    /// Whether something is stored for the request that `record` cannot
    /// read: it may be a signed copy, so the request must not be signed.
    func hasUnreadableRecord(of transitionHash: Data, scope: AppSignScope) -> Bool {
        defaults.object(forKey: Self.key(transitionHash, scope)) != nil
            && record(of: transitionHash, scope: scope) == nil
    }

    /// How Platform refused the request in this run of the app, if it did.
    func refusal(of transitionHash: Data, scope: AppSignScope) -> AppTransitionOutcome? {
        DashConnectStores.excludingWipe { refusals.byKey[Self.key(transitionHash, scope)] }
    }

    /// Stores a newly signed request. False when it could not be: it must
    /// not be sent then.
    func insert(_ record: AppSignRecord, scope: AppSignScope, now: Date) -> Bool {
        DashConnectStores.excludingWipe {
            refusals.byKey[Self.key(record.transitionHash, scope)] = nil
            removeExpired(scope: scope, now: now)
            // Only the stored record takes over from what is known of a top-up. One
            // that may still arrive counts until the request is done (`settle`).
            guard write(record, scope: scope) else { return false }
            if earlierTopUp(for: record.transitionHash, scope: scope) != .unconfirmed {
                forgetTopUp(for: record.transitionHash, scope: scope)
            }
            return true
        }
    }

    /// Changes the stored record of a request in one step and returns it.
    /// Does nothing without one: a wipe may have taken it.
    @discardableResult
    func update(
        _ transitionHash: Data, scope: AppSignScope, _ change: (AppSignRecord) -> AppSignRecord?
    ) -> AppSignRecord? {
        DashConnectStores.excludingWipe {
            guard let record = record(of: transitionHash, scope: scope) else { return nil }
            guard let changed = change(record) else {
                defaults.removeObject(forKey: Self.key(transitionHash, scope))
                return nil
            }
            guard changed == record || write(changed, scope: scope) else { return nil }
            return changed
        }
    }

    /// Keeps what came of sending `sent` in `launch`: in its record, or as a
    /// refusal when that takes the record away.
    func settle(_ sent: AppSignRecord, by outcome: AppTransitionOutcome, scope: AppSignScope, in launch: UUID) {
        update(sent.transitionHash, scope: scope) { stored in
            let settled = stored.settled(by: outcome, of: sent, in: launch)
            if settled == nil { refusals.byKey[Self.key(sent.transitionHash, scope)] = outcome }
            if settled == nil || settled?.state == .confirmed { forgetTopUp(for: sent.transitionHash, scope: scope) }
            return settled
        }
    }

    private func forgetTopUp(for transitionHash: Data, scope: AppSignScope) {
        defaults.removeObject(forKey: Self.key(transitionHash, scope, suffix: Self.topUpKeySuffix))
    }

    /// How long a request without a result keeps the wallet from changing the
    /// identity by itself. An app asks for an hour at most, so by then it has
    /// given up on the request too.
    static let openLifetime: TimeInterval = 60 * 60

    /// Whether a request of `identityId` was approved, and its result is not
    /// known, within `openLifetime` of the last time it was sent.
    func hasOpenRequest(ofIdentity identityId: Data, scope: AppSignScope, now: Date) -> Bool {
        records(scope: scope).values.contains { record in
            record.identityId == identityId && record.state != .confirmed
                && abs(now.timeIntervalSince(record.sentAt ?? record.signedAt)) < Self.openLifetime
        }
    }

    /// The records of the wallet and chain of `scope` that read, by key. The
    /// whole key is compared: two devnets of one name share its start.
    private func records(scope: AppSignScope) -> [String: AppSignRecord] {
        let prefix = scope.storeKey + "."
        return defaults.dictionaryRepresentation().reduce(into: [:]) { records, entry in
            guard entry.key.hasPrefix(prefix), entry.key.hasSuffix(Self.keySuffix), let stored = entry.value as? Data,
                  let record = try? PropertyListDecoder().decode(AppSignRecord.self, from: stored),
                  entry.key == Self.key(record.transitionHash, scope) else { return }
            records[entry.key] = record
        }
    }

    /// The top-up made for a request that was not signed after it, or that may
    /// still arrive.
    func earlierTopUp(for transitionHash: Data, scope: AppSignScope) -> AppSignEarlierTopUp? {
        defaults.string(forKey: Self.key(transitionHash, scope, suffix: Self.topUpKeySuffix))
            .map { AppSignEarlierTopUp(rawValue: $0) ?? .unconfirmed }
    }

    /// Kept across a kill, which can come while the top-up runs. False when it
    /// could not be stored: no top-up may start then.
    @discardableResult
    func setEarlierTopUp(_ topUp: AppSignEarlierTopUp?, for transitionHash: Data, scope: AppSignScope) -> Bool {
        DashConnectStores.excludingWipe {
            let key = Self.key(transitionHash, scope, suffix: Self.topUpKeySuffix)
            if let topUp {
                defaults.set(topUp.rawValue, forKey: key)
            } else {
                defaults.removeObject(forKey: key)
            }
            return defaults.synchronize()
        }
    }

    private func write(_ record: AppSignRecord, scope: AppSignScope) -> Bool {
        do {
            defaults.set(try PropertyListEncoder().encode(record), forKey: Self.key(record.transitionHash, scope))
            // Waits until the write has left this process, so that a kill
            // right after it does not lose it.
            return defaults.synchronize()
        } catch {
            Self.logger.error(
                "app sign record could not be written: \(AppConnectWriteExecutor.logDescription(of: error), privacy: .public)")
            return false
        }
    }

    private func removeExpired(scope: AppSignScope, now: Date) {
        for (key, record) in records(scope: scope)
            where record.state == .confirmed && now.timeIntervalSince(record.signedAt) > Self.confirmedLifetime {
            defaults.removeObject(forKey: key)
        }
    }

    private static func key(_ transitionHash: Data, _ scope: AppSignScope, suffix: String = keySuffix) -> String {
        let chain = scope.endpoint.map { AppSignRecord.hash(of: Data($0.utf8)).prefix(8).hexEncodedString() + "-" } ?? ""
        return "\(scope.storeKey).\(chain)\(transitionHash.hexEncodedString())\(suffix)"
    }
}
