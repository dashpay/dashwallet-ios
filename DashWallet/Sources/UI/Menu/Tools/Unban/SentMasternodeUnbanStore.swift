//
//  Created by Claude Code
//  Copyright © 2026 Dash Core Group. All rights reserved.
//
//  Licensed under the MIT License (the "License");
//  you may not use this file except in compliance with the License.
//  Unless required by applicable law or agreed to in writing, software
//  distributed under the License is distributed on an "AS IS" BASIS,
//  WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
//  See the License for the specific language governing permissions and
//  limitations under the License.
//

import Foundation

/// Unbans (ProUpServTx) sent, or possibly sent, for a masternode that the masternode list may
/// still show as banned until the transaction is mined. While an entry is fresh, the unban
/// sheet for that node opens ended, so closing and reopening it cannot send a second
/// ProUpServTx and pay its fee twice. An entry expires after `holdInterval`: a transaction not
/// mined by then was most likely dropped, and the user may unban again.
///
/// UserDefaults-backed, keyed per wallet like `PendingMasternodeUnbanStore`.
final class SentMasternodeUnbanStore {

    static let shared = SentMasternodeUnbanStore()

    /// How long a sent unban blocks another one for the same node.
    static let holdInterval: TimeInterval = 60 * 60

    private let defaults: UserDefaults
    private let now: () -> Date
    private let activeWalletIdHex: () -> String?
    private let lock = NSLock()
    private let keyPrefix = "masternodeUnban.v1.sent"

    /// Internal for tests; production code uses `shared`.
    init(defaults: UserDefaults = .standard,
         now: @escaping () -> Date = Date.init,
         activeWalletIdHex: @escaping () -> String? = { WalletEnvironment.activeWalletIdHex as String? }) {
        self.defaults = defaults
        self.now = now
        self.activeWalletIdHex = activeWalletIdHex
    }

    private func resolvedKey() -> String {
        guard let walletIdHex = activeWalletIdHex(), !walletIdHex.isEmpty else { return keyPrefix }
        return "\(keyPrefix)_\(walletIdHex)"
    }

    /// proTxHash hex → when the unban was sent.
    private func loaded() -> [String: Date] {
        guard let data = defaults.data(forKey: resolvedKey()),
              let entries = try? JSONDecoder().decode([String: Date].self, from: data) else {
            return [:]
        }
        return entries
    }

    private func store(_ entries: [String: Date]) {
        if entries.isEmpty {
            defaults.removeObject(forKey: resolvedKey())
        } else if let data = try? JSONEncoder().encode(entries) {
            defaults.set(data, forKey: resolvedKey())
        }
    }

    private static func hex(_ proTxHash: Data) -> String {
        proTxHash.map { String(format: "%02x", $0) }.joined()
    }

    /// Records that an unban for `proTxHash` was sent or may have been sent, now.
    func record(proTxHash: Data) {
        lock.lock()
        defer { lock.unlock() }
        var entries = loaded().filter { now().timeIntervalSince($0.value) < Self.holdInterval }
        entries[Self.hex(proTxHash)] = now()
        store(entries)
    }

    /// Whether an unban for `proTxHash` was sent less than `holdInterval` ago.
    func isHeld(proTxHash: Data) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let sentAt = loaded()[Self.hex(proTxHash)] else { return false }
        return now().timeIntervalSince(sentAt) < Self.holdInterval
    }
}
