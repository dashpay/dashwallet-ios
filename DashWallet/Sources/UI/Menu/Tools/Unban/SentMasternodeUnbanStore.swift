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
/// UserDefaults-backed, keyed per network: the fact belongs to the node, and any wallet on the
/// network can sign an unban for a tracked masternode.
final class SentMasternodeUnbanStore {

    static let shared = SentMasternodeUnbanStore()

    /// How long a sent unban blocks another one for the same node.
    static let holdInterval: TimeInterval = 60 * 60

    private let defaults: UserDefaults
    private let now: () -> Date
    private let network: () -> WalletEnvironment.NetworkKind
    private let lock = NSLock()
    private let keyPrefix = "masternodeUnban.v1.sent"

    /// A recorded hold, released through the key it was written under even if the active
    /// network has changed since.
    struct Hold {
        fileprivate let key: String
        fileprivate let proTxHashHex: String
    }

    /// Internal for tests; production code uses `shared`.
    init(defaults: UserDefaults = .standard,
         now: @escaping () -> Date = Date.init,
         network: @escaping () -> WalletEnvironment.NetworkKind = { WalletEnvironment.networkKind }) {
        self.defaults = defaults
        self.now = now
        self.network = network
    }

    private func resolvedKey() -> String {
        "\(keyPrefix)_\(network().rawValue)"
    }

    /// proTxHash hex → when the unban was sent.
    private func loaded(_ key: String) -> [String: Date] {
        guard let data = defaults.data(forKey: key),
              let entries = try? JSONDecoder().decode([String: Date].self, from: data) else {
            return [:]
        }
        return entries
    }

    private func store(_ entries: [String: Date], _ key: String) {
        if entries.isEmpty {
            defaults.removeObject(forKey: key)
        } else if let data = try? JSONEncoder().encode(entries) {
            defaults.set(data, forKey: key)
        }
    }

    private static func hex(_ proTxHash: Data) -> String {
        proTxHash.map { String(format: "%02x", $0) }.joined()
    }

    /// Holds the node from now: called before the unban is submitted, so an app killed while the
    /// broadcast waits still finds the hold.
    @discardableResult
    func record(proTxHash: Data) -> Hold {
        let hold = Hold(key: resolvedKey(), proTxHashHex: Self.hex(proTxHash))
        lock.lock()
        defer { lock.unlock() }
        var entries = loaded(hold.key).filter { now().timeIntervalSince($0.value) < Self.holdInterval }
        entries[hold.proTxHashHex] = now()
        store(entries, hold.key)
        return hold
    }

    /// Lifts a hold whose unban is known to have sent nothing.
    func release(_ hold: Hold) {
        lock.lock()
        defer { lock.unlock() }
        var entries = loaded(hold.key)
        entries.removeValue(forKey: hold.proTxHashHex)
        store(entries, hold.key)
    }

    /// Whether an unban for `proTxHash` was sent less than `holdInterval` ago.
    func isHeld(proTxHash: Data) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let sentAt = loaded(resolvedKey())[Self.hex(proTxHash)] else { return false }
        return now().timeIntervalSince(sentAt) < Self.holdInterval
    }
}
