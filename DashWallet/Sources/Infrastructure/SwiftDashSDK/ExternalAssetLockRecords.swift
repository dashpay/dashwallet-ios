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
/// by wallet and outpoint, recorded the moment the SDK reports the lock built; and, for a payment to a Platform
/// address, the remainder the lock returns to one of the wallet's own addresses.
///
/// The SDK records the recipients with the lock, but a lock can lose that record (rebuilt from the chain after a
/// restore, or a store that dropped it). A resume of such a lock must never pay this wallet's own addresses or
/// identity: the resume paths read this record next to the SDK's and refuse when it says the lock paid someone else.
/// The record outlives the wallet's removal, so a re-imported wallet does not read such a lock as its own; a full
/// wipe clears it.
///
/// The remainder expectation lets the Platform activity recorder tell the remainder from a receipt with one
/// synchronous read, with no SDK call: an increase on the expected address no larger than the expected bound is the
/// lock's own, once. It is written before the lock is broadcast (the built-lock callback) and before a resume, and
/// kept until the remainder claims it.
///
/// `shared` holds the one record the send routes write and the resume paths and the recorder read, across every send
/// and recovery screen; tests build their own over a separate `UserDefaults`.
final class ExternalAssetLockRecords: @unchecked Sendable {
    static let shared = ExternalAssetLockRecords()

    /// The remainder a Platform-address funding to someone else returns to the wallet's own `address`, at most
    /// `boundDuffs` (the lock less the explicit amounts).
    struct RemainderExpectation: Codable, Equatable {
        let walletId: Data
        let networkRaw: Int64
        let outPoint: String
        let address: String
        let boundDuffs: Int64
        var claimed: Bool
    }

    private static let key = "externalAssetLockOutPoints"
    private static let remaindersKey = "externalAssetLockRemainders"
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

    /// Expects the remainder of the lock at (`txidWire`, `vout`) on the wallet's own `address`; a second write for the
    /// same lock changes nothing. Safe from the SDK's built-lock callback thread.
    func expectRemainder(
        walletId: Data, networkRaw: Int64, txidWire: Data, vout: UInt32, address: String, boundDuffs: Int64
    ) {
        let outPoint = Self.entry(walletId: walletId, txidWire: txidWire, vout: vout)
        updateRemainders { expectations in
            guard !expectations.contains(where: { $0.outPoint == outPoint }) else { return }
            expectations.append(RemainderExpectation(
                walletId: walletId, networkRaw: networkRaw, outPoint: outPoint, address: address,
                boundDuffs: boundDuffs, claimed: false))
        }
    }

    /// Whether an increase of `deltaDuffs` on `address` is an expected remainder; claims that expectation, so it
    /// explains one increase only.
    func claimRemainder(walletId: Data, networkRaw: Int64, address: String, deltaDuffs: Int64) -> Bool {
        var claimed = false
        updateRemainders { expectations in
            guard let index = expectations.firstIndex(where: {
                !$0.claimed && $0.walletId == walletId && $0.networkRaw == networkRaw && $0.address == address
                    && deltaDuffs <= $0.boundDuffs
            }) else { return }
            expectations[index].claimed = true
            claimed = true
        }
        return claimed
    }

    /// Marks every remainder of the wallet on the network claimed: its activity history starts again, so no later
    /// increase is one of them.
    func claimAllRemainders(walletId: Data, networkRaw: Int64) {
        updateRemainders { expectations in
            for index in expectations.indices
            where expectations[index].walletId == walletId && expectations[index].networkRaw == networkRaw {
                expectations[index].claimed = true
            }
        }
    }

    /// The full wipe's reset.
    func resetForWipe() {
        lock.withLock {
            defaults.removeObject(forKey: Self.key)
            defaults.removeObject(forKey: Self.remaindersKey)
        }
    }

    private func updateRemainders(_ change: (inout [RemainderExpectation]) -> Void) {
        lock.withLock {
            var expectations = defaults.data(forKey: Self.remaindersKey)
                .flatMap { try? JSONDecoder().decode([RemainderExpectation].self, from: $0) } ?? []
            let before = expectations
            change(&expectations)
            guard expectations != before, let data = try? JSONEncoder().encode(expectations) else { return }
            defaults.set(data, forKey: Self.remaindersKey)
        }
    }

    private static func entry(walletId: Data, txidWire: Data, vout: UInt32) -> String {
        "\(walletId.map { String(format: "%02x", $0) }.joined()):"
            + "\(txidWire.map { String(format: "%02x", $0) }.joined()):\(vout)"
    }
}
