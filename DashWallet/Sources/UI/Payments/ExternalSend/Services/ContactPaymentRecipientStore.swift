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
    /// Posted after a contact payment's record is written: History reads again to name its row.
    static let contactPaymentRecipientRecorded = Notification.Name("DWContactPaymentRecipientRecorded")
}

/// Whom a contact payment paid: the contact's identity, and the name it was paid under.
struct ContactPaymentRecipient: Codable, Equatable {
    let contactIdentityId: Data
    let name: String
}

/// Where a contact payment handed to the SDK is written, whatever its outcome, so History names it from the payment.
protocol ContactPaymentRecording {
    func record(address: Data, recipient: ContactPaymentRecipient, scope: IdentityShieldedScope)
}

/// The contact each paid 43-byte address was paid to, per wallet, network and active identity (AC-18: History names
/// a payment at once, whatever the contact profile the app remembers says). Written as a
/// contact payment is handed to the SDK, before its History row is saved; read when History is read (a write posts
/// `.contactPaymentRecipientRecorded`), removed with the wallet
/// (`SwiftDashSDKWalletWiper`). A later payment to the same address replaces the entry. UserDefaults and a lock, as
/// `ShieldedWithdrawalStore`, so it is safe from any queue.
final class ContactPaymentRecipientStore: ContactPaymentRecording {
    static let shared = ContactPaymentRecipientStore()

    private static let keyPrefix = "contactPaymentRecipients.v1"
    private let defaults: UserDefaults
    private let lock = NSLock()

    /// Allows isolated persistence in tests while production uses the standard domain.
    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func record(address: Data, recipient: ContactPaymentRecipient, scope: IdentityShieldedScope) {
        lock.lock()
        let key = Self.key(scope)
        var entries = stored(forKey: key)
        entries[Self.hex(address)] = recipient
        guard let data = try? JSONEncoder().encode(entries) else {
            lock.unlock()
            return
        }
        defaults.set(data, forKey: key)
        lock.unlock()
        NotificationCenter.default.post(name: .contactPaymentRecipientRecorded, object: nil)
    }

    func recipients(in scope: IdentityShieldedScope) -> [Data: ContactPaymentRecipient] {
        lock.lock(); defer { lock.unlock() }
        var result: [Data: ContactPaymentRecipient] = [:]
        for (hex, recipient) in stored(forKey: Self.key(scope)) {
            if let address = Self.data(hex: hex) { result[address] = recipient }
        }
        return result
    }

    /// One wallet's records on every network and for every identity (the per-wallet Remove flow).
    func clearForWallet(walletIdHex: String) {
        guard !walletIdHex.isEmpty else { return }
        removeKeys { $0.hasPrefix("\(Self.keyPrefix)_\(walletIdHex)_") }
    }

    /// Every record (the full wipe; wallet ids are gone by then, so by prefix).
    func resetForWipe() {
        removeKeys { $0.hasPrefix("\(Self.keyPrefix)_") }
    }

    private func removeKeys(where matches: (String) -> Bool) {
        lock.lock(); defer { lock.unlock() }
        for key in defaults.dictionaryRepresentation().keys where matches(key) {
            defaults.removeObject(forKey: key)
        }
    }

    /// Callers hold `lock`.
    private func stored(forKey key: String) -> [String: ContactPaymentRecipient] {
        guard let data = defaults.data(forKey: key),
              let entries = try? JSONDecoder().decode([String: ContactPaymentRecipient].self, from: data)
        else { return [:] }
        return entries
    }

    private static func key(_ scope: IdentityShieldedScope) -> String {
        "\(keyPrefix)_\(hex(scope.walletId))_\(scope.network)_\(hex(scope.identityId))"
    }

    private static func hex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    private static func data(hex: String) -> Data? {
        guard hex.count.isMultiple(of: 2) else { return nil }
        var bytes: [UInt8] = []
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        return Data(bytes)
    }
}
