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
import Foundation

extension Notification.Name {
    /// Posted after a username payment's record is written: History reads again to name its row.
    static let usernamePaymentRecorded = Notification.Name("DWUsernamePaymentRecorded")
}

/// What one username payment handed to the SDK paid, whatever its outcome (ADR-0130).
struct UsernamePaymentRecord: Codable, Equatable {
    /// The 43-byte address the plan pays.
    let recipientAddress: Data
    /// The spend plan's nullifiers, 32 bytes each, at least one; compared as a set.
    let nullifiers: [Data]
    let recipientIdentityId: Data
    /// The recipient's name it was paid under (`ContactTarget.recordedName`).
    let name: String
    /// The same unit as a History row's `createdAtMs`.
    let handedOverAtMs: UInt64
}

/// What a History row is matched to a record by.
struct UsernamePaymentRow {
    /// The 43-byte counterparty.
    let address: Data
    /// Whether that address is one of the wallet's own.
    let isOwnAddress: Bool
    let nullifiers: Set<Data>
    let createdAtMs: UInt64
    /// `PersistentShieldedActivity.isRebuiltBySync`: such a row may hold only some of the spent notes, or none.
    let isRebuiltBySync: Bool

    /// The record that names this row, nil when none does. A row written as the payment ran has the plan's
    /// nullifiers, so of the records with the same set the latest made before the row wins (a retry spends the same
    /// notes). A row rebuilt by sync gets no name.
    func namingRecord(in records: [UsernamePaymentRecord]) -> UsernamePaymentRecord? {
        guard !isOwnAddress, !isRebuiltBySync, !nullifiers.isEmpty else { return nil }
        return records
            .filter {
                $0.recipientAddress == address && Set($0.nullifiers) == nullifiers
                    && $0.handedOverAtMs <= createdAtMs
            }
            .max { $0.handedOverAtMs < $1.handedOverAtMs }
    }
}

/// Where a username payment handed to the SDK is written, so History names it from the payment.
protocol UsernamePaymentRecording {
    func append(_ record: UsernamePaymentRecord, scope: PayerScope)
}

/// The username payments of each wallet and network, whichever identity paid, or none (ADR-0132). Append only: a
/// record is never updated or replaced, so a later payment cannot rename an earlier row. Written before the hand-over
/// to the SDK, read when History is read, removed with the wallet (`SwiftDashSDKWalletWiper`). UserDefaults and a
/// lock, as `ShieldedWithdrawalStore`, so it is safe from any queue.
final class UsernamePaymentRecordStore: UsernamePaymentRecording {
    static let shared = UsernamePaymentRecordStore()

    private static let keyPrefix = "usernamePaymentRecords.v1"
    /// The contact payment records of earlier test builds: never read, removed with the wallet.
    private static let replacedKeyPrefix = "contactPaymentRecipients.v1"
    private let defaults: UserDefaults
    private let lock = NSLock()

    /// Allows isolated persistence in tests while production uses the standard domain.
    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func append(_ record: UsernamePaymentRecord, scope: PayerScope) {
        let key = Self.key(walletId: scope.walletId, network: scope.network)
        guard write(record, forKey: key) else {
            DWLogger.log("USERNAME-PAYMENT record not written reason=unencodable")
            return
        }
        NotificationCenter.default.post(name: .usernamePaymentRecorded, object: nil)
    }

    /// The records History reads for a wallet and network; nil when what is stored does not decode, so whom a row
    /// paid is not known.
    func records(walletId: Data, network: String) -> [UsernamePaymentRecord]? {
        lock.lock(); defer { lock.unlock() }
        return stored(forKey: Self.key(walletId: walletId, network: network))
    }

    /// Whether a list of this wallet and network was ever set aside as unreadable: which rows it recorded is lost.
    func hasSetAsideList(walletId: Data, network: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return defaults.bool(forKey: Self.setAsideFlag(forKey: Self.key(walletId: walletId, network: network)))
    }

    /// One wallet's records on every network (the per-wallet Remove flow).
    func clearForWallet(walletIdHex: String) {
        guard !walletIdHex.isEmpty else { return }
        removeKeys { key in
            [Self.keyPrefix, Self.replacedKeyPrefix].contains { key.hasPrefix("\($0)_\(walletIdHex)_") }
        }
    }

    /// Every record (the full wipe; wallet ids are gone by then, so by prefix).
    func resetForWipe() {
        removeKeys { key in [Self.keyPrefix, Self.replacedKeyPrefix].contains { key.hasPrefix("\($0)_") } }
    }

    private func write(_ record: UsernamePaymentRecord, forKey key: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        var records = stored(forKey: key)
        // A list that does not decode is set aside, never saved over: the wipes remove it with the key's prefix.
        if records == nil {
            defaults.set(defaults.object(forKey: key), forKey: "\(key).unreadable.\(UUID().uuidString)")
            // Read on every History pass, so a flag rather than a search of all the keys for the copy.
            defaults.set(true, forKey: Self.setAsideFlag(forKey: key))
            DWLogger.log("USERNAME-PAYMENT unreadable list set aside")
            records = []
        }
        guard let data = try? JSONEncoder().encode((records ?? []) + [record]) else { return false }
        defaults.set(data, forKey: key)
        return true
    }

    private func removeKeys(where matches: (String) -> Bool) {
        lock.lock(); defer { lock.unlock() }
        for key in defaults.dictionaryRepresentation().keys where matches(key) {
            defaults.removeObject(forKey: key)
        }
    }

    /// Callers hold `lock`.
    /// nil when something is stored that does not decode.
    private func stored(forKey key: String) -> [UsernamePaymentRecord]? {
        guard let value = defaults.object(forKey: key) else { return [] }
        guard let data = value as? Data else { return nil }
        return try? JSONDecoder().decode([UsernamePaymentRecord].self, from: data)
    }

    /// Under the list's key, so the wipes remove it with the list.
    private static func setAsideFlag(forKey key: String) -> String {
        "\(key).hasSetAside"
    }

    private static func key(walletId: Data, network: String) -> String {
        "\(keyPrefix)_\(hex(walletId))_\(network)"
    }

    private static func hex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }
}
