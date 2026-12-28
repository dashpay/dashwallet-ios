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

/// The device's map (network, owner identity, contact) → DPNS label in
/// `UserDefaults`, written when a contact is added or its name is looked up.
/// The label is display metadata, but which contacts an identity has is the
/// user's own business, so the hints leave with the wallet.
enum ContactNameHints {
    private static let root = "dw.contacts.dpnsHint."

    /// Shared by every hint of one (network, owner) pair.
    static func keyPrefix(networkRawValue: UInt32, ownerId: Data) -> String {
        "\(root)\(networkRawValue).\(hex(ownerId))."
    }

    static func key(prefix: String, contactId: Data) -> String {
        prefix + hex(contactId)
    }

    /// Every hint on the device.
    static func removeAll(from defaults: UserDefaults) {
        removeKeys(from: defaults) { _ in true }
    }

    /// The hints of `ownerIds`, on every network.
    static func remove(ownerIds: [Data], from defaults: UserDefaults) {
        let owners = Set(ownerIds.map(hex))
        guard !owners.isEmpty else { return }
        removeKeys(from: defaults) { suffix in
            let parts = suffix.split(separator: ".")
            return parts.count == 3 && owners.contains(String(parts[1]))
        }
    }

    private static func removeKeys(from defaults: UserDefaults, where matches: (Substring) -> Bool) {
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix(root) {
            if matches(key.dropFirst(root.count)) { defaults.removeObject(forKey: key) }
        }
    }

    private static func hex(_ id: Data) -> String {
        id.map { String(format: "%02x", $0) }.joined()
    }
}
