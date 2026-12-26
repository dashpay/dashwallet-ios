//
//  ExternalAssetLockRecords.swift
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

/// The asset locks this app built to pay someone else (a Core payment to someone else's identity or Platform address),
/// by wallet and outpoint, recorded the moment the SDK reports the lock built.
///
/// The SDK records the recipients with the lock, but a lock can lose that record (rebuilt from the chain after a
/// restore, or a store that dropped it). A resume of such a lock must never pay this wallet's own addresses or
/// identity: the resume paths read this record next to the SDK's and refuse when it says the lock paid someone else.
/// The record outlives the wallet's removal, so a re-imported wallet does not read such a lock as its own; a full
/// wipe clears it.
///
/// It also records the identities a wallet paid from its Shielded balance as someone else's
/// (`recordIdentityPayment`): the SDK's Shielded activity row of such a top-up names only the identity, and History
/// reads this record before the wallet's store, which has no row for someone else's identity.
///
/// `shared` holds the one record the send routes write and the resume paths read, across every send and recovery
/// screen; tests build their own over a separate `UserDefaults`.
final class ExternalAssetLockRecords: @unchecked Sendable {
    static let shared = ExternalAssetLockRecords()

    private static let key = "externalAssetLockOutPoints"
    private static let identityPaymentsKey = "externalShieldedIdentityPayments"
    private let defaults: UserDefaults
    private let lock = NSLock()

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// Records the lock at (`txidWire`, `vout`) of `walletId` as a payment to someone else. Safe from the SDK's
    /// built-lock callback thread.
    func record(walletId: Data, txidWire: Data, vout: UInt32) {
        let entry = Self.entry(walletId: walletId, txidWire: txidWire, vout: vout)
        lock.withLock {
            var entries = Set(defaults.stringArray(forKey: Self.key) ?? [])
            guard entries.insert(entry).inserted else { return }
            defaults.set(Array(entries), forKey: Self.key)
        }
    }

    /// Whether the lock at (`txidWire`, `vout`) of `walletId` was built to pay someone else.
    func contains(walletId: Data, txidWire: Data, vout: UInt32) -> Bool {
        let entry = Self.entry(walletId: walletId, txidWire: txidWire, vout: vout)
        return lock.withLock { (defaults.stringArray(forKey: Self.key) ?? []).contains(entry) }
    }

    /// Records that `walletId` paid `identityId` from its Shielded balance as someone else's identity, before the
    /// send runs. An identity's owner never changes, so one record answers every such send to it.
    func recordIdentityPayment(walletId: Data, identityId: Data) {
        let entry = Self.hex(walletId) + ":" + Self.hex(identityId)
        lock.withLock {
            var entries = Set(defaults.stringArray(forKey: Self.identityPaymentsKey) ?? [])
            guard entries.insert(entry).inserted else { return }
            defaults.set(Array(entries), forKey: Self.identityPaymentsKey)
        }
    }

    /// Whether `walletId` paid `identityId` from its Shielded balance as someone else's identity.
    func paidIdentityAsSomeoneElse(walletId: Data, identityId: Data) -> Bool {
        let entry = Self.hex(walletId) + ":" + Self.hex(identityId)
        return lock.withLock { (defaults.stringArray(forKey: Self.identityPaymentsKey) ?? []).contains(entry) }
    }

    /// The full wipe's reset.
    func resetForWipe() {
        lock.withLock {
            defaults.removeObject(forKey: Self.key)
            defaults.removeObject(forKey: Self.identityPaymentsKey)
        }
    }

    private static func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }

    private static func entry(walletId: Data, txidWire: Data, vout: UInt32) -> String {
        "\(walletId.map { String(format: "%02x", $0) }.joined()):"
            + "\(txidWire.map { String(format: "%02x", $0) }.joined()):\(vout)"
    }
}
