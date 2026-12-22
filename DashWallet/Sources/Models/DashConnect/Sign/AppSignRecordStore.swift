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
    /// Whether the bytes were handed over before in a way that did not end
    /// with none of them taken. The SDK reads the answers to the next send
    /// by it.
    var mayHaveBeenSent = false
    /// Counts the times it was sent. An answer to an earlier attempt that
    /// comes after a later one started decides nothing but a confirmation.
    var attempt = 0

    /// Whether a copy may be out by now, for the next send. A record that is
    /// older than any request lives may come from a backup made before it was
    /// sent, so what it says of that no longer counts; nor does it when the
    /// clock is behind it.
    func mayHaveBeenSent(at now: Date) -> Bool {
        mayHaveBeenSent || !(0 ... AppSignUri.longestValidity).contains(now.timeIntervalSince(signedAt))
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
    /// was at that attempt, or `nil` when no copy can land any more and there
    /// is nothing to keep.
    func settled(by outcome: AppTransitionOutcome, of sent: AppSignRecord) -> AppSignRecord? {
        var record = self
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
            record.mayHaveBeenSent = false
            return record
        case .insufficientCredits:
            record.state = .signed
            return record
        case .stale, .rejected:
            return nil
        }
    }
}

/// The records of signed requests, one key each under the wallet and
/// network they belong to, so the wallet's wipe takes them along
/// (`DashConnectStores`). Nothing stored is secret: a signed transition is
/// what goes on chain.
struct AppSignRecordStore {
    /// Ends the key of a record, after the scope and the request's hash.
    static let keySuffix = ".app-sign.v1"
    /// How long a confirmed request is remembered. Its link expired long
    /// before.
    private static let confirmedLifetime: TimeInterval = 30 * 24 * 60 * 60

    private static let logger = AppLogger(category: "dashconnect.app-sign-store")

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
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

    /// Stores a newly signed request. False when it could not be: it must
    /// not be sent then.
    func insert(_ record: AppSignRecord, scope: AppSignScope, now: Date) -> Bool {
        DashConnectStores.excludingWipe {
            removeExpired(scope: scope, now: now)
            return write(record, scope: scope)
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
        let prefix = scope.storeKey + "."
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix(prefix) && key.hasSuffix(Self.keySuffix) {
            guard let stored = defaults.data(forKey: key),
                  let record = try? PropertyListDecoder().decode(AppSignRecord.self, from: stored),
                  record.state == .confirmed, now.timeIntervalSince(record.signedAt) > Self.confirmedLifetime
            else { continue }
            defaults.removeObject(forKey: key)
        }
    }

    private static func key(_ transitionHash: Data, _ scope: AppSignScope) -> String {
        let chain = scope.endpoint.map { AppSignRecord.hash(of: Data($0.utf8)).prefix(8).hexEncodedString() + "-" } ?? ""
        return "\(scope.storeKey).\(chain)\(transitionHash.hexEncodedString())\(keySuffix)"
    }
}
