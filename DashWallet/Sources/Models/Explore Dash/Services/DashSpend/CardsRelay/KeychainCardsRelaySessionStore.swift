//
//  KeychainCardsRelaySessionStore.swift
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

import CryptoKit
import Foundation
import Security

private let logger = AppLogger(category: "cardsrelay-session-store")

/// The Keychain operations the session store needs, as closures so tests can fail any of them.
struct CardsRelayKeychain: Sendable {
    struct Failure: Error {
        let status: OSStatus
    }

    /// `nil` when the item is absent; throws only on a real failure.
    var read: @Sendable (_ service: String, _ account: String) throws -> Data?
    /// Writes the data, replacing any existing item of the service and account.
    var add: @Sendable (_ service: String, _ account: String, _ data: Data) throws -> Void
    /// A missing item is not an error.
    var delete: @Sendable (_ service: String, _ account: String) throws -> Void
    /// Every generic-password account of the service, undecodable items included; `[]` when there is none.
    var accounts: @Sendable (_ service: String) throws -> [String]

    static let live = CardsRelayKeychain(
        read: { service, account in
            var query = baseQuery(service, account)
            query[kSecReturnData as String] = true
            query[kSecMatchLimit as String] = kSecMatchLimitOne
            var result: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &result)
            if status == errSecItemNotFound { return nil }
            guard status == errSecSuccess, let data = result as? Data else { throw Failure(status: status) }
            return data
        },
        add: { service, account, data in
            // Update in place when the item exists, so a failed write never leaves the key without its item.
            let changes: [String: Any] = [
                kSecValueData as String: data,
                kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            ]
            let updated = SecItemUpdate(baseQuery(service, account) as CFDictionary, changes as CFDictionary)
            if updated == errSecSuccess { return }
            guard updated == errSecItemNotFound else { throw Failure(status: updated) }
            var attributes = baseQuery(service, account)
            attributes[kSecValueData as String] = data
            attributes[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            let status = SecItemAdd(attributes as CFDictionary, nil)
            guard status == errSecSuccess else { throw Failure(status: status) }
        },
        delete: { service, account in
            let status = SecItemDelete(baseQuery(service, account) as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw Failure(status: status) }
        },
        accounts: { service in
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrSynchronizable as String: false,
                kSecReturnAttributes as String: true,
                kSecMatchLimit as String: kSecMatchLimitAll,
            ]
            var result: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &result)
            if status == errSecItemNotFound { return [] }
            guard status == errSecSuccess, let items = result as? [[String: Any]] else { throw Failure(status: status) }
            return items.compactMap { $0[kSecAttrAccount as String] as? String }
        }
    )

    private static func baseQuery(_ service: String, _ account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: false,
        ]
    }
}

/// What the store knows about the sign-in of one wallet and network. Carries the email: the description names none.
enum CardsRelayStoredSignInState: Equatable, CustomStringConvertible {
    case signedIn(email: String)
    case removalPending
    case signedOut

    var description: String {
        switch self {
        case .signedIn: "CardsRelayStoredSignInState.signedIn(<redacted>)"
        case .removalPending: "CardsRelayStoredSignInState.removalPending"
        case .signedOut: "CardsRelayStoredSignInState.signedOut"
        }
    }
}

extension CardsRelayStoredSignInState: CustomReflectable {
    var customMirror: Mirror { Mirror(self, children: [:]) }
}

/// Keeps each session and its email in one device-only Keychain item per wallet and network.
actor KeychainCardsRelaySessionStore: CardsRelaySessionStore {
    /// The item's value. Secrets and the email: the description names none.
    private struct Item: Codable, CustomStringConvertible {
        var recordId: String
        var accessToken: String
        var refreshToken: String
        var renewalStarted: Bool
        var email: String
        /// The install that wrote the item. The defaults that hold the current one go with the app, the Keychain
        /// stays, so an item with another id is an earlier install's. `nil` in an item written before the field
        /// existed: it is this install's once the install sweep finished, because that sweep left no other item.
        var installId: String?

        var description: String { "KeychainCardsRelaySessionStore.Item(<redacted>)" }
    }

    private let service: String
    private static let retiredKey = "cardsRelaySession.v1.retiredRecordIds"
    private static let installSweptKey = "cardsRelaySession.v1.installSwept"
    private static let installIdKey = "cardsRelaySession.v1.installId"
    /// SHA-256 digests of the accounts whose item could not be deleted and whose record id could not be read.
    private static let retiredAccountsKey = "cardsRelaySession.v1.retiredAccountDigests"

    /// What the Keychain holds for one key, after its install id and the retired list.
    private enum Stored {
        case none
        case live(Item)
        case retired
        case undecodable
    }

    private let defaults: UserDefaults
    private let keychain: CardsRelayKeychain
    private var stagedEmails: [CardsRelaySessionKey: String] = [:]
    /// Set once a failed install sweep was logged: the retries of this run write no further failure lines.
    private var installSweepFailureLogged = false
    private var cachedInstallId: String?

    init(service: String = "org.dash.cardsrelay.session",
         defaults: UserDefaults = .standard,
         keychain: CardsRelayKeychain = .live) {
        self.service = service
        self.defaults = defaults
        self.keychain = keychain
    }

    func stageEmail(_ email: String, for key: CardsRelaySessionKey) {
        runInstallSweepOnce()
        stagedEmails[key] = email
    }

    func signInState(for key: CardsRelaySessionKey) throws -> CardsRelayStoredSignInState {
        runInstallSweepOnce()
        switch try lookup(key) {
        case .none: return .signedOut
        case .live(let item): return .signedIn(email: item.email)
        case .retired, .undecodable: return .removalPending
        }
    }

    func load(_ key: CardsRelaySessionKey) throws -> CardsRelayStoredSession? {
        runInstallSweepOnce()
        guard let item = try readItem(key) else { return nil }
        return CardsRelayStoredSession(
            pair: CardsRelaySessionPair(accessToken: item.accessToken, refreshToken: item.refreshToken),
            renewalStarted: item.renewalStarted
        )
    }

    /// A save over the key's live item is a renewal: it keeps the item's record id and email, whatever email is
    /// staged. Only a save with no live item takes the staged email, as a new record; the email is then used up.
    func save(_ pair: CardsRelaySessionPair, for key: CardsRelaySessionKey) throws {
        runInstallSweepOnce()
        switch try lookup(key) {
        case .live(var existing):
            existing.accessToken = pair.accessToken
            existing.refreshToken = pair.refreshToken
            existing.renewalStarted = false
            try writeItem(existing, for: key)
        case .none, .retired, .undecodable:
            guard let email = stagedEmails[key] else { throw CardsRelayKeychain.Failure(status: errSecItemNotFound) }
            try writeItem(Item(recordId: UUID().uuidString,
                               accessToken: pair.accessToken,
                               refreshToken: pair.refreshToken,
                               renewalStarted: false,
                               email: email,
                               installId: nil),
                          for: key)
            stagedEmails[key] = nil
        }
    }

    func markRenewalStarted(for key: CardsRelaySessionKey) throws {
        try setRenewalMark(true, for: key)
    }

    func clearRenewalMark(for key: CardsRelaySessionKey) throws {
        try setRenewalMark(false, for: key)
    }

    /// Deletes by account without decoding. The item's record id, or the account itself when the item cannot be read
    /// or decoded, is retired before the delete is tried, so a process end at any point leaves no restorable item
    /// without its retirement; a failed delete then throws, and a delete that succeeds lifts both retirements.
    /// A read that found no item leaves nothing to delete or retire.
    func end(_ key: CardsRelaySessionKey) throws {
        runInstallSweepOnce()
        stagedEmails[key] = nil
        let account = Self.account(for: key)
        let stored: Data?
        do {
            guard let data = try keychain.read(service, account) else {
                liftRetirement(of: account)
                return
            }
            stored = data
        } catch {
            stored = nil
        }
        let recordId = stored.flatMap { try? JSONDecoder().decode(Item.self, from: $0) }?.recordId
        if let recordId {
            retire(recordId)
        } else {
            retireAccount(account)
        }
        try keychain.delete(service, account)
        liftRetirement(of: account)
        if let recordId { unretire(recordId) }
    }

    /// Run at launch: deletes the items of an earlier install, then every retired or undecodable item,
    /// and drops the ids and accounts whose item is gone.
    func sweep() {
        runInstallSweepOnce()
        sweepRetired()
    }

    // MARK: - Sweep

    /// Every entry point starts here, so nothing this run writes is older than the install sweep. A failed install
    /// sweep is tried again by the next store call, on this launch or a later one, leaving every item of this install
    /// alone, and sets the marker once every other item is gone.
    private func runInstallSweepOnce() {
        guard !defaults.bool(forKey: Self.installSweptKey) else { return }
        sweepInstall()
    }

    private func sweepInstall() {
        let logsFailures = !installSweepFailureLogged
        let current = currentInstallId()
        var allRemoved = true
        do {
            for account in try keychain.accounts(service) {
                let data: Data?
                do {
                    data = try keychain.read(service, account)
                } catch {
                    allRemoved = false
                    continue
                }
                guard let data else { continue }
                if let item = try? JSONDecoder().decode(Item.self, from: data), isOfThisInstall(item, current) { continue }
                if !removeLogged(account, logsFailure: logsFailures) { allRemoved = false }
            }
        } catch {
            allRemoved = false
        }
        if allRemoved {
            defaults.set(true, forKey: Self.installSweptKey)
            logger.info("\(CardsRelayLog.prefix, privacy: .public)install sweep removed")
        } else if logsFailures {
            installSweepFailureLogged = true
            // The sweep is tried again later: a background failure (ADR-0085).
            logger.warning("\(CardsRelayLog.prefix, privacy: .public)install sweep failed")
        }
    }

    private func sweepRetired() {
        let retired = retiredIds
        let retiredAccounts = Set(retiredAccountDigests)
        let accounts: [String]
        do {
            accounts = try keychain.accounts(service)
        } catch {
            return
        }
        var removed: Set<String> = []
        var failed: Set<String> = []
        var keptAccounts: Set<String> = []
        var complete = true
        for account in accounts {
            let digest = Self.digest(of: account)
            if retiredAccounts.contains(digest) {
                if !removeLogged(account) { keptAccounts.insert(digest) }
                continue
            }
            let data: Data?
            do {
                data = try keychain.read(service, account)
            } catch {
                complete = false
                continue
            }
            guard let data else { continue }
            guard let item = try? JSONDecoder().decode(Item.self, from: data) else {
                _ = removeLogged(account)
                continue
            }
            // Another install's item is never read; one the install sweep missed (it was written before this
            // install's id reached the disk) is deleted here.
            guard isOfThisInstall(item, currentInstallId()) else {
                _ = removeLogged(account)
                continue
            }
            let id = item.recordId
            guard retired.contains(id) else { continue }
            if removeLogged(account) { removed.insert(id) } else { failed.insert(id) }
        }
        let kept = retired.filter { failed.contains($0) || (!complete && !removed.contains($0)) }
        // Written only when something changed: a list read as empty while the defaults could not be read (a launch
        // before the first unlock) never overwrites the real one.
        if kept != retired { defaults.set(kept, forKey: Self.retiredKey) }
        if keptAccounts != retiredAccounts { defaults.set(keptAccounts.sorted(), forKey: Self.retiredAccountsKey) }
    }

    /// Deletes one item and writes one outcome line without its account or any value.
    private func removeLogged(_ account: String, logsFailure: Bool = true) -> Bool {
        do {
            try keychain.delete(service, account)
            liftRetirement(of: account)
            logger.info("\(CardsRelayLog.prefix, privacy: .public)sweep item removed")
            return true
        } catch {
            // The item stays retired or unswept and is tried again later: a background failure (ADR-0085).
            if logsFailure { logger.warning("\(CardsRelayLog.prefix, privacy: .public)sweep item failed") }
            return false
        }
    }

    private var retiredIds: [String] { defaults.stringArray(forKey: Self.retiredKey) ?? [] }

    private func retire(_ recordId: String) {
        let ids = retiredIds
        if !ids.contains(recordId) { defaults.set(ids + [recordId], forKey: Self.retiredKey) }
    }

    /// The record's item is gone, so its retirement is done.
    private func unretire(_ recordId: String) {
        let ids = retiredIds
        if ids.contains(recordId) { defaults.set(ids.filter { $0 != recordId }, forKey: Self.retiredKey) }
    }

    private var retiredAccountDigests: [String] { defaults.stringArray(forKey: Self.retiredAccountsKey) ?? [] }

    private func retireAccount(_ account: String) {
        let digests = retiredAccountDigests
        let digest = Self.digest(of: account)
        if !digests.contains(digest) { defaults.set(digests + [digest], forKey: Self.retiredAccountsKey) }
    }

    /// The account's item is gone or replaced, so its retirement by account is done.
    private func liftRetirement(of account: String) {
        let digest = Self.digest(of: account)
        let digests = retiredAccountDigests
        if digests.contains(digest) { defaults.set(digests.filter { $0 != digest }, forKey: Self.retiredAccountsKey) }
    }

    /// Kept in the defaults in place of the account, which names the wallet id.
    private static func digest(of account: String) -> String {
        SHA256.hash(data: Data(account.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Item access

    private func setRenewalMark(_ started: Bool, for key: CardsRelaySessionKey) throws {
        runInstallSweepOnce()
        guard var item = try readItem(key) else { return }
        item.renewalStarted = started
        try writeItem(item, for: key)
    }

    /// The live item; `nil` when none, retired, or an earlier install's item the install sweep has not deleted yet;
    /// throws for an undecodable one once the install sweep finished (before it, such an item may be an earlier
    /// install's, and reads as none).
    private func readItem(_ key: CardsRelaySessionKey) throws -> Item? {
        switch try lookup(key) {
        case .none, .retired: return nil
        case .live(let item): return item
        case .undecodable: throw CardsRelayKeychain.Failure(status: errSecDecode)
        }
    }

    /// Only an item of this install is ever read as a session. Before the install sweep finished, an item that does
    /// not decode may be an earlier install's too, so it reads as none.
    private func lookup(_ key: CardsRelaySessionKey) throws -> Stored {
        if retiredAccountDigests.contains(Self.digest(of: Self.account(for: key))) { return .retired }
        guard let data = try keychain.read(service, Self.account(for: key)) else { return .none }
        guard let item = try? JSONDecoder().decode(Item.self, from: data) else {
            return defaults.bool(forKey: Self.installSweptKey) ? .undecodable : .none
        }
        guard isOfThisInstall(item, currentInstallId()) else { return .none }
        return retiredIds.contains(item.recordId) ? .retired : .live(item)
    }

    /// `current`: `nil` when no install id was made yet (a fresh install), or the defaults cannot be read.
    private func isOfThisInstall(_ item: Item, _ current: String?) -> Bool {
        if let id = item.installId { return id == current }
        return defaults.bool(forKey: Self.installSweptKey)
    }

    /// The current install's id as the defaults hold it; never made here. `nil` before the first write of this
    /// install, and while the defaults cannot be read (a launch before the first unlock after a reboot): a read or a
    /// sweep then hides this install's items and deletes nothing it can read, since the Keychain is locked too. Only a
    /// read id is kept for the run.
    private func currentInstallId() -> String? {
        if let cachedInstallId { return cachedInstallId }
        cachedInstallId = defaults.string(forKey: Self.installIdKey)
        return cachedInstallId
    }

    /// Every write stamps the current install's id, so an item written before the field existed gets it too. The first
    /// write of an install makes the id and keeps it in the defaults only once the Keychain took the item: a Keychain
    /// write needs an unlocked device, and the defaults are readable then, so an existing id is never replaced.
    private func writeItem(_ item: Item, for key: CardsRelaySessionKey) throws {
        let existing = currentInstallId()
        var item = item
        item.installId = existing ?? UUID().uuidString
        let account = Self.account(for: key)
        try keychain.add(service, account, JSONEncoder().encode(item))
        if existing == nil, let made = item.installId {
            defaults.set(made, forKey: Self.installIdKey)
            cachedInstallId = made
        }
        // The write replaced the retired item, so its retirement is done.
        liftRetirement(of: account)
    }

    /// `<network case name>:<lowercase hex wallet id>`
    private static func account(for key: CardsRelaySessionKey) -> String {
        let network: String
        switch key.network {
        case .mainnet: network = "mainnet"
        case .testnet: network = "testnet"
        case .devnet: network = "devnet"
        case .local: network = "local"
        }
        return network + ":" + key.walletId.map { String(format: "%02x", $0) }.joined()
    }
}

/// Reflection shows nothing of the store: a staged email and the install id stay out of `dump` and `Mirror`.
extension KeychainCardsRelaySessionStore: CustomReflectable {
    nonisolated var customMirror: Mirror { Mirror(self, children: [:]) }
}
