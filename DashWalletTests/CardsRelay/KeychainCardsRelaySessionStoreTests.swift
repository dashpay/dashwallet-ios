//
//  KeychainCardsRelaySessionStoreTests.swift
//  DashWalletTests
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

@testable import dashpay
import Security
import XCTest

/// Wraps the live Keychain seam and fails read, add or delete on demand.
private final class FailingCardsRelayKeychain: @unchecked Sendable {
    struct Failure: Error { }

    private let lock = NSLock()
    private var failRead = false
    private var failAdd = false
    private var failDelete = false
    private var failItemRead = false
    private var failDeleteAccounts: Set<String> = []

    /// Fails item reads only, while the account listing still works.
    func set(itemRead: Bool) {
        lock.lock()
        defer { lock.unlock() }
        failItemRead = itemRead
    }

    /// Fails every delete of the given accounts, whatever the all-deletes flag says.
    func failDelete(accounts: Set<String>) {
        lock.lock()
        defer { lock.unlock() }
        failDeleteAccounts = accounts
    }

    private func deleteFails(_ account: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return failDelete || failDeleteAccounts.contains(account)
    }

    func set(read: Bool? = nil, add: Bool? = nil, delete: Bool? = nil) {
        lock.lock()
        defer { lock.unlock() }
        if let read { failRead = read }
        if let add { failAdd = add }
        if let delete { failDelete = delete }
    }

    private func flag(_ keyPath: KeyPath<FailingCardsRelayKeychain, Bool>) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return self[keyPath: keyPath]
    }

    var seam: CardsRelayKeychain {
        let live = CardsRelayKeychain.live
        return CardsRelayKeychain(
            read: { [self] service, account in
                if flag(\.failRead) || flag(\.failItemRead) { throw Failure() }
                return try live.read(service, account)
            },
            add: { [self] service, account, data in
                if flag(\.failAdd) { throw Failure() }
                try live.add(service, account, data)
            },
            delete: { [self] service, account in
                if deleteFails(account) { throw Failure() }
                try live.delete(service, account)
            },
            accounts: { [self] service in
                if flag(\.failRead) { throw Failure() }
                return try live.accounts(service)
            }
        )
    }
}

/// Defaults that can act as unreadable, as before the first unlock after a reboot, and record every write.
private final class LockedDefaults: UserDefaults {
    var unreadable = false
    private(set) var writes: [String] = []

    override func string(forKey defaultName: String) -> String? { unreadable ? nil : super.string(forKey: defaultName) }
    override func stringArray(forKey defaultName: String) -> [String]? {
        unreadable ? nil : super.stringArray(forKey: defaultName)
    }
    override func bool(forKey defaultName: String) -> Bool { unreadable ? false : super.bool(forKey: defaultName) }
    override func set(_ value: Any?, forKey defaultName: String) {
        writes.append(defaultName)
        super.set(value, forKey: defaultName)
    }
    override func set(_ value: Bool, forKey defaultName: String) {
        writes.append(defaultName)
        super.set(value, forKey: defaultName)
    }
}

final class KeychainCardsRelaySessionStoreTests: XCTestCase {
    private static let retiredKey = "cardsRelaySession.v1.retiredRecordIds"
    private static let installSweptKey = "cardsRelaySession.v1.installSwept"
    private static let installIdKey = "cardsRelaySession.v1.installId"

    private let walletA = Data("test-wallet-a".utf8)
    private let walletB = Data("test-wallet-b".utf8)
    private let emailA = "user-a@example.test"
    private let emailB = "user-b@example.test"

    private var service = ""
    private var suiteName = ""
    private var defaults = UserDefaults.standard
    private var failing = FailingCardsRelayKeychain()

    override func setUp() {
        super.setUp()
        let id = UUID().uuidString
        service = "org.dash.cardsrelay.session.test-\(id)"
        suiteName = "org.dash.cardsrelay.session.test-\(id)"
        defaults = UserDefaults(suiteName: suiteName) ?? .standard
        failing = FailingCardsRelayKeychain()
        // Most tests start from an install whose launch sweep already ran.
        defaults.set(true, forKey: Self.installSweptKey)
    }

    override func tearDown() {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service]
        SecItemDelete(query as CFDictionary)
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    // MARK: - Helpers

    private func makeStore() -> KeychainCardsRelaySessionStore {
        KeychainCardsRelaySessionStore(service: service, defaults: defaults, keychain: failing.seam)
    }

    private func key(_ wallet: Data, _ network: WalletEnvironment.NetworkKind) -> CardsRelaySessionKey {
        CardsRelaySessionKey(walletId: wallet, network: network)
    }

    private func pair(_ n: Int) -> CardsRelaySessionPair {
        CardsRelaySessionPair(accessToken: "test-access-\(n)", refreshToken: "test-refresh-\(n)")
    }

    private func account(_ wallet: Data, _ network: String) -> String {
        "\(network):" + wallet.map { String(format: "%02x", $0) }.joined()
    }

    /// The raw item as the real Keychain holds it (attributes and decoded JSON value), `nil` when absent.
    private func rawItem(_ account: String) -> (attributes: [String: Any], json: [String: Any])? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: kSecAttrSynchronizableAny,
            kSecReturnAttributes as String: true,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let attributes = result as? [String: Any],
              let data = attributes[kSecValueData as String] as? Data,
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        return (attributes, json)
    }

    private func itemCount() -> Int {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrSynchronizable as String: kSecAttrSynchronizableAny,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll,
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let items = result as? [[String: Any]] else { return 0 }
        return items.count
    }

    private func signIn(_ store: KeychainCardsRelaySessionStore, _ k: CardsRelaySessionKey,
                        email: String, pair p: CardsRelaySessionPair) async throws {
        await store.stageEmail(email, for: k)
        try await store.save(p, for: k)
    }

    private func assertThrows(_ body: () async throws -> Void,
                              file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await body()
            XCTFail("expected the operation to throw", file: file, line: line)
        } catch {
        }
    }

    // MARK: - Round trip

    func testLoadOfUnknownKeyIsNil() async throws {
        let store = makeStore()
        let loaded = try await store.load(key(walletA, .testnet))
        XCTAssertNil(loaded)
    }

    func testSignInSaveThenReloadReturnsPairWithoutMarkAndAcrossAFreshStore() async throws {
        let k = key(walletA, .testnet)
        try await signIn(makeStore(), k, email: emailA, pair: pair(1))

        let reloaded = try await makeStore().load(k)
        XCTAssertEqual(reloaded, CardsRelayStoredSession(pair: pair(1), renewalStarted: false))
        let state = try await makeStore().signInState(for: k)
        XCTAssertEqual(state, .signedIn(email: emailA))
    }

    func testItemIsOneJsonObjectUnderTheNetworkAndWalletAccount() async throws {
        try await signIn(makeStore(), key(walletA, .testnet), email: emailA, pair: pair(1))

        let item = try XCTUnwrap(rawItem(account(walletA, "testnet")))
        XCTAssertEqual(item.json["accessToken"] as? String, "test-access-1")
        XCTAssertEqual(item.json["refreshToken"] as? String, "test-refresh-1")
        XCTAssertEqual(item.json["email"] as? String, emailA)
        XCTAssertEqual(item.json["renewalStarted"] as? Bool, false)
        let recordId = try XCTUnwrap(item.json["recordId"] as? String)
        XCTAssertNotNil(UUID(uuidString: recordId))
        let installId = try XCTUnwrap(item.json["installId"] as? String, "the item does not name its install")
        XCTAssertEqual(installId, defaults.string(forKey: Self.installIdKey))
        XCTAssertEqual(itemCount(), 1)
    }

    // MARK: - Protection (spec §6 Storage protection)

    func testItemIsWhenUnlockedThisDeviceOnlyAndNotSynchronizable() async throws {
        try await signIn(makeStore(), key(walletA, .testnet), email: emailA, pair: pair(1))

        let item = try XCTUnwrap(rawItem(account(walletA, "testnet")))
        XCTAssertEqual(item.attributes[kSecAttrAccessible as String] as? String,
                       kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String)
        let sync = item.attributes[kSecAttrSynchronizable as String]
        XCTAssertTrue(sync == nil || (sync as? NSNumber)?.boolValue == false,
                      "the item is synchronizable: \(String(describing: sync))")
    }

    // MARK: - Renewal save (AC-10 mark survives reload)

    func testMarkSurvivesReloadAndKeepsPairEmailAndRecordId() async throws {
        let k = key(walletA, .testnet)
        let store = makeStore()
        try await signIn(store, k, email: emailA, pair: pair(1))
        let before = try XCTUnwrap(rawItem(account(walletA, "testnet"))).json["recordId"] as? String

        try await store.markRenewalStarted(for: k)

        let reloaded = try await makeStore().load(k)
        XCTAssertEqual(reloaded, CardsRelayStoredSession(pair: pair(1), renewalStarted: true))
        let after = try XCTUnwrap(rawItem(account(walletA, "testnet"))).json["recordId"] as? String
        XCTAssertEqual(before, after)
        let state = try await store.signInState(for: k)
        XCTAssertEqual(state, .signedIn(email: emailA))
    }

    func testRenewalSaveKeepsEmailAndRecordIdAndClearsTheMark() async throws {
        let k = key(walletA, .testnet)
        let store = makeStore()
        try await signIn(store, k, email: emailA, pair: pair(1))
        let before = try XCTUnwrap(rawItem(account(walletA, "testnet"))).json["recordId"] as? String
        try await store.markRenewalStarted(for: k)

        try await store.save(pair(2), for: k)

        let loaded = try await store.load(k)
        XCTAssertEqual(loaded, CardsRelayStoredSession(pair: pair(2), renewalStarted: false))
        let item = try XCTUnwrap(rawItem(account(walletA, "testnet")))
        XCTAssertEqual(item.json["recordId"] as? String, before)
        XCTAssertEqual(item.json["email"] as? String, emailA)
        let state = try await store.signInState(for: k)
        XCTAssertEqual(state, .signedIn(email: emailA))
        XCTAssertEqual(itemCount(), 1)
    }

    func testClearRenewalMarkKeepsThePair() async throws {
        let k = key(walletA, .testnet)
        let store = makeStore()
        try await signIn(store, k, email: emailA, pair: pair(1))
        try await store.markRenewalStarted(for: k)
        try await store.clearRenewalMark(for: k)
        let loaded = try await store.load(k)
        XCTAssertEqual(loaded, CardsRelayStoredSession(pair: pair(1), renewalStarted: false))
    }

    // MARK: - New sign-in replaces the item (AC-13)

    func testNewSignInReplacesItemWithNewRecordIdAndEmail() async throws {
        let k = key(walletA, .testnet)
        let store = makeStore()
        try await signIn(store, k, email: emailA, pair: pair(1))
        let first = try XCTUnwrap(rawItem(account(walletA, "testnet"))).json["recordId"] as? String

        try await store.end(k)
        try await signIn(store, k, email: emailB, pair: pair(2))

        let item = try XCTUnwrap(rawItem(account(walletA, "testnet")))
        XCTAssertNotEqual(item.json["recordId"] as? String, first)
        XCTAssertEqual(item.json["email"] as? String, emailB)
        XCTAssertEqual(item.json["accessToken"] as? String, "test-access-2")
        XCTAssertEqual(itemCount(), 1, "something of the previous sign-in remains")
        let loaded = try await store.load(k)
        XCTAssertEqual(loaded, CardsRelayStoredSession(pair: pair(2), renewalStarted: false))
        let state = try await store.signInState(for: k)
        XCTAssertEqual(state, .signedIn(email: emailB))
    }

    /// A sign-in staged its email and was never verified; the live session's renewal is saved meanwhile: the item
    /// keeps the live session's record id and email (PR #1648 review), and the staged email stays for its own save.
    func testARenewalSavedWhileAnotherEmailIsStagedKeepsTheRecordIdAndEmail() async throws {
        let k = key(walletA, .testnet)
        let store = makeStore()
        try await signIn(store, k, email: emailA, pair: pair(1))
        let before = try XCTUnwrap(rawItem(account(walletA, "testnet")))

        await store.stageEmail(emailB, for: k)
        try await store.save(pair(2), for: k)

        let item = try XCTUnwrap(rawItem(account(walletA, "testnet")))
        XCTAssertEqual(item.json["recordId"] as? String, before.json["recordId"] as? String)
        XCTAssertEqual(item.json["email"] as? String, emailA, "the renewal took the unverified email")
        XCTAssertEqual(item.json["accessToken"] as? String, "test-access-2")
        let state = try await store.signInState(for: k)
        XCTAssertEqual(state, .signedIn(email: emailA))

        // The live item goes without `end` (which drops a staged email): the staged email is still there.
        SecItemDelete([kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service] as CFDictionary)
        try await store.save(pair(3), for: k)
        let next = try await store.signInState(for: k)
        XCTAssertEqual(next, .signedIn(email: emailB), "the staged email was lost to the renewal")
    }

    func testStagedEmailIsUsedOnceAndALaterStageReplacesAnEarlierOne() async throws {
        let k = key(walletA, .testnet)
        let store = makeStore()
        await store.stageEmail(emailA, for: k)
        await store.stageEmail(emailB, for: k)
        try await store.save(pair(1), for: k)
        let first = try XCTUnwrap(rawItem(account(walletA, "testnet")))
        XCTAssertEqual(first.json["email"] as? String, emailB)

        // The staged email was dropped by the save: the next save is a renewal and keeps the record.
        try await store.save(pair(2), for: k)
        let second = try XCTUnwrap(rawItem(account(walletA, "testnet")))
        XCTAssertEqual(second.json["recordId"] as? String, first.json["recordId"] as? String)
        XCTAssertEqual(second.json["email"] as? String, emailB)
    }

    // MARK: - end (AC-10)

    func testEndDropsItemAndStagedEmail() async throws {
        let k = key(walletA, .testnet)
        let store = makeStore()
        try await signIn(store, k, email: emailA, pair: pair(1))
        await store.stageEmail(emailB, for: k)

        try await store.end(k)

        XCTAssertNil(rawItem(account(walletA, "testnet")))
        let loaded = try await store.load(k)
        XCTAssertNil(loaded)
        let state = try await store.signInState(for: k)
        XCTAssertEqual(state, .signedOut)
        // The dropped staged email is not picked up by a later save: with no item and nothing staged it throws.
        await assertThrows { try await store.save(self.pair(2), for: k) }
        XCTAssertEqual(itemCount(), 0)
    }

    func testEndOnMissingItemSucceedsAndDropsStagedEmail() async throws {
        let k = key(walletA, .testnet)
        let store = makeStore()
        await store.stageEmail(emailA, for: k)
        try await store.end(k)
        await assertThrows { try await store.save(self.pair(1), for: k) }
        XCTAssertEqual(itemCount(), 0)
    }

    /// A read that found no item leaves nothing to remove: a failing delete retires nothing (review C1).
    func testEndWithNoItemAndAFailingDeleteSucceedsAndRetiresNothing() async throws {
        let k = key(walletA, .testnet)
        let store = makeStore()
        await store.stageEmail(emailA, for: k)
        failing.set(delete: true)

        try await store.end(k)

        failing.set(delete: false)
        let state = try await store.signInState(for: k)
        XCTAssertEqual(state, .signedOut, "a sign-in that never happened reads as removal pending")
        await assertThrows { try await store.save(self.pair(1), for: k) }
    }

    func testFailedDeleteMakesEndThrowAndKeepsTheItem() async throws {
        let k = key(walletA, .testnet)
        let store = makeStore()
        try await signIn(store, k, email: emailA, pair: pair(1))
        failing.set(delete: true)

        await assertThrows { try await store.end(k) }
        XCTAssertNotNil(rawItem(account(walletA, "testnet")))
    }

    // MARK: - save failures

    func testSaveWithoutStagedEmailAndNoItemThrowsAndWritesNothing() async throws {
        let store = makeStore()
        await assertThrows { try await store.save(self.pair(1), for: self.key(self.walletA, .testnet)) }
        XCTAssertEqual(itemCount(), 0)
        let loaded = try await store.load(key(walletA, .testnet))
        XCTAssertNil(loaded)
    }

    func testFailedSaveKeepsTheStagedEmailStaged() async throws {
        let k = key(walletA, .testnet)
        let store = makeStore()
        await store.stageEmail(emailA, for: k)
        failing.set(add: true)
        await assertThrows { try await store.save(self.pair(1), for: k) }

        failing.set(add: false)
        try await store.save(pair(1), for: k)

        let state = try await store.signInState(for: k)
        XCTAssertEqual(state, .signedIn(email: emailA))
    }

    // MARK: - Missing record is not a failure

    func testMarkAndClearOfAMissingRecordDoNothingAndDoNotThrow() async throws {
        let store: any CardsRelaySessionStore = makeStore()
        try await store.markRenewalStarted(for: key(walletA, .testnet))
        try await store.clearRenewalMark(for: key(walletA, .testnet))
        let loaded = try await store.load(key(walletA, .testnet))
        XCTAssertNil(loaded, "a mark call on a missing record created one")
        XCTAssertEqual(itemCount(), 0)
    }

    // MARK: - Failed read is not "no record"

    func testLoadThrowsWhenTheKeychainReadFails() async throws {
        let k = key(walletA, .testnet)
        let store = makeStore()
        try await signIn(store, k, email: emailA, pair: pair(1))
        failing.set(read: true)

        await assertThrows { _ = try await store.load(k) }
        await assertThrows { _ = try await store.signInState(for: k) }
        await assertThrows { try await store.markRenewalStarted(for: k) }
        await assertThrows { try await store.clearRenewalMark(for: k) }
    }

    // MARK: - Keying (AC-25)

    func testTwoWalletsOnTestnetAreIndependent() async throws {
        let store = makeStore()
        try await signIn(store, key(walletA, .testnet), email: emailA, pair: pair(1))
        try await signIn(store, key(walletB, .testnet), email: emailB, pair: pair(2))
        try await store.markRenewalStarted(for: key(walletA, .testnet))
        try await store.end(key(walletB, .testnet))

        let a = try await store.load(key(walletA, .testnet))
        let b = try await store.load(key(walletB, .testnet))
        XCTAssertEqual(a, CardsRelayStoredSession(pair: pair(1), renewalStarted: true))
        XCTAssertNil(b)
        let stateA = try await store.signInState(for: key(walletA, .testnet))
        XCTAssertEqual(stateA, .signedIn(email: emailA))
        XCTAssertNotNil(rawItem(account(walletA, "testnet")))
        XCTAssertNil(rawItem(account(walletB, "testnet")))
    }

    func testSameWalletOnTestnetAndMainnetAreIndependent() async throws {
        let store = makeStore()
        try await signIn(store, key(walletA, .testnet), email: emailA, pair: pair(1))
        try await signIn(store, key(walletA, .mainnet), email: emailB, pair: pair(2))
        try await store.markRenewalStarted(for: key(walletA, .testnet))
        try await store.end(key(walletA, .mainnet))

        let testnet = try await store.load(key(walletA, .testnet))
        let mainnet = try await store.load(key(walletA, .mainnet))
        XCTAssertEqual(testnet, CardsRelayStoredSession(pair: pair(1), renewalStarted: true))
        XCTAssertNil(mainnet)
        let mainnetState = try await store.signInState(for: key(walletA, .mainnet))
        XCTAssertEqual(mainnetState, .signedOut)
    }

    func testAnEmailStagedForOneKeyIsNotUsedByAnother() async throws {
        let store = makeStore()
        await store.stageEmail(emailA, for: key(walletA, .testnet))
        await assertThrows { try await store.save(self.pair(1), for: self.key(self.walletB, .testnet)) }
        await assertThrows { try await store.save(self.pair(1), for: self.key(self.walletA, .mainnet)) }
        XCTAssertEqual(itemCount(), 0)
    }

    // MARK: - signInState

    func testSignInStateIsSignedOutWithoutItem() async throws {
        let state = try await makeStore().signInState(for: key(walletA, .testnet))
        XCTAssertEqual(state, .signedOut)
    }

    func testSignInStateIsSignedInWithTheStoredEmail() async throws {
        let store = makeStore()
        try await signIn(store, key(walletA, .testnet), email: emailA, pair: pair(1))
        let state = try await store.signInState(for: key(walletA, .testnet))
        XCTAssertEqual(state, .signedIn(email: emailA))
    }

    // MARK: - Redaction

    func testDescriptionAndDumpOfStoredTypesCarryNoSecretEmailOrRecordId() async throws {
        let k = key(walletA, .testnet)
        let store = makeStore()
        try await signIn(store, k, email: emailA, pair: pair(1))
        try await store.markRenewalStarted(for: k)
        let raw = try XCTUnwrap(rawItem(account(walletA, "testnet")))
        let recordId = raw.json["recordId"] as? String ?? "missing-record-id"
        let loaded = try await store.load(k)
        let session = try XCTUnwrap(loaded)
        let state = try await store.signInState(for: k)

        let values: [Any] = [session, session.pair, state, store]
        for value in values {
            var dumped = ""
            dump(value, to: &dumped)
            for text in [String(describing: value), String(reflecting: value), dumped] {
                for secret in ["test-access-1", "test-refresh-1", emailA, recordId] {
                    XCTAssertFalse(text.contains(secret), "\(type(of: value)) text contains a secret: \(text)")
                }
            }
        }
    }

    // MARK: - Retired-list and sweep helpers

    private func retiredIds() -> [String] {
        defaults.stringArray(forKey: Self.retiredKey) ?? []
    }

    private func recordId(_ wallet: Data, _ network: String) throws -> String {
        try XCTUnwrap(rawItem(account(wallet, network))).json["recordId"] as? String ?? ""
    }

    /// Writes bytes under the test service straight into the real Keychain.
    private func seedRaw(_ account: String, _ data: Data) throws {
        try CardsRelayKeychain.live.add(service, account, data)
    }

    private func seedGarbage(_ account: String) throws {
        try seedRaw(account, Data("not json at all".utf8))
    }

    /// Signs in with a swept install, then makes the install look like a new one holding old items.
    private func seedOldInstallItems() async throws {
        let store = makeStore()
        try await signIn(store, key(walletA, .testnet), email: emailA, pair: pair(1))
        try await signIn(store, key(walletB, .mainnet), email: emailB, pair: pair(2))
        // A reinstall: the app's defaults are gone, the Keychain items stay.
        defaults.removeObject(forKey: Self.installSweptKey)
        defaults.removeObject(forKey: Self.installIdKey)
    }

    /// Retires walletA's testnet item: its delete fails in `end`. Returns the retired record id.
    private func retireWalletATestnet() async throws -> String {
        let k = key(walletA, .testnet)
        try await signIn(makeStore(), k, email: emailA, pair: pair(1))
        let id = try recordId(walletA, "testnet")
        failing.set(delete: true)
        await assertThrows { try await self.makeStore().end(k) }
        failing.set(delete: false)
        return id
    }

    /// Reflection of the store shows nothing: not a staged email, not the install id (self-review U1).
    func testReflectionOfTheStoreShowsNoStagedEmail() async throws {
        let store = makeStore()
        await store.stageEmail(emailA, for: key(walletA, .testnet))
        var dumped = ""
        dump(store, to: &dumped)
        XCTAssertFalse(dumped.contains(emailA), dumped)
        XCTAssertTrue(Mirror(reflecting: store).children.isEmpty)
    }

    // MARK: - Retired before the delete is tried (precheck P1)

    /// What the defaults held when the delete reached the Keychain, read from inside the delete.
    private final class DeleteObservation: @unchecked Sendable {
        var retiredIds: [String]?
        var retiredAccounts: [String]?
    }

    /// The live Keychain whose delete records the retirement lists, then fails or deletes.
    private func observingSeam(_ seen: DeleteObservation, deleteFails: Bool,
                               readFails: Bool = false) -> CardsRelayKeychain {
        let live = CardsRelayKeychain.live
        let defaults = self.defaults
        return CardsRelayKeychain(
            read: { service, account in
                if readFails { throw FailingCardsRelayKeychain.Failure() }
                return try live.read(service, account)
            },
            add: live.add,
            delete: { service, account in
                seen.retiredIds = defaults.stringArray(forKey: Self.retiredKey) ?? []
                seen.retiredAccounts = defaults.stringArray(forKey: "cardsRelaySession.v1.retiredAccountDigests") ?? []
                if deleteFails { throw FailingCardsRelayKeychain.Failure() }
                try live.delete(service, account)
            },
            accounts: live.accounts)
    }

    func testEndRetiresTheRecordIdBeforeItTriesTheDelete() async throws {
        let k = key(walletA, .testnet)
        try await signIn(makeStore(), k, email: emailA, pair: pair(1))
        let id = try recordId(walletA, "testnet")
        let seen = DeleteObservation()
        let store = KeychainCardsRelaySessionStore(service: service, defaults: defaults,
                                                   keychain: observingSeam(seen, deleteFails: true))

        await assertThrows { try await store.end(k) }

        XCTAssertEqual(seen.retiredIds, [id], "a process end during the delete would leave the item restorable")
    }

    func testEndOfAnUnreadableItemRetiresTheAccountBeforeItTriesTheDelete() async throws {
        let k = key(walletA, .testnet)
        try await signIn(makeStore(), k, email: emailA, pair: pair(1))
        let seen = DeleteObservation()
        let store = KeychainCardsRelaySessionStore(service: service, defaults: defaults,
                                                   keychain: observingSeam(seen, deleteFails: true, readFails: true))

        await assertThrows { try await store.end(k) }

        XCTAssertEqual(seen.retiredAccounts?.count, 1, "the account was not retired before its delete")
    }

    func testEndWhoseDeleteSucceedsLeavesNothingRetired() async throws {
        let k = key(walletA, .testnet)
        try await signIn(makeStore(), k, email: emailA, pair: pair(1))
        let seen = DeleteObservation()
        let store = KeychainCardsRelaySessionStore(service: service, defaults: defaults,
                                                   keychain: observingSeam(seen, deleteFails: false))

        try await store.end(k)

        XCTAssertEqual(retiredIds(), [])
        XCTAssertEqual(defaults.stringArray(forKey: "cardsRelaySession.v1.retiredAccountDigests") ?? [], [])
        XCTAssertNil(rawItem(account(walletA, "testnet")))
        try await signIn(store, k, email: emailB, pair: pair(2))
        let reloaded = try await makeStore().load(k)
        XCTAssertEqual(reloaded?.pair, pair(2), "a sign-in after a clean end is not readable")
    }

    // MARK: - Retired list (AC-11, AC-12)

    func testFailedEndRetiresTheRecordIdThrowsAndTheSessionIsNeverReadAgain() async throws {
        let k = key(walletA, .testnet)
        let store = makeStore()
        try await signIn(store, k, email: emailA, pair: pair(1))
        let id = try recordId(walletA, "testnet")
        failing.set(delete: true)

        await assertThrows { try await store.end(k) }

        XCTAssertEqual(retiredIds(), [id])
        XCTAssertNotNil(rawItem(account(walletA, "testnet")), "the item is still on the device")
        let loaded = try await store.load(k)
        XCTAssertNil(loaded)
        let state = try await store.signInState(for: k)
        XCTAssertEqual(state, .removalPending)

        // A relaunch: a new store over the same Keychain and defaults.
        let relaunched = makeStore()
        let loadedAgain = try await relaunched.load(k)
        XCTAssertNil(loadedAgain)
        let stateAgain = try await relaunched.signInState(for: k)
        XCTAssertEqual(stateAgain, .removalPending)
    }

    func testRetiredIdOfOneKeyDoesNotHideAnotherKey() async throws {
        let store = makeStore()
        try await signIn(store, key(walletB, .testnet), email: emailB, pair: pair(2))
        _ = try await retireWalletATestnet()

        let loaded = try await store.load(key(walletB, .testnet))
        XCTAssertEqual(loaded, CardsRelayStoredSession(pair: pair(2), renewalStarted: false))
        let state = try await store.signInState(for: key(walletB, .testnet))
        XCTAssertEqual(state, .signedIn(email: emailB))
    }

    func testSweepOnALaterLaunchDeletesTheRetiredItemAndDropsItsId() async throws {
        let k = key(walletA, .testnet)
        _ = try await retireWalletATestnet()

        let store = makeStore()
        await store.sweep()

        XCTAssertNil(rawItem(account(walletA, "testnet")))
        XCTAssertEqual(retiredIds(), [])
        let state = try await store.signInState(for: k)
        XCTAssertEqual(state, .signedOut)
        let loaded = try await store.load(k)
        XCTAssertNil(loaded)
    }

    func testSweepWhoseDeleteFailsAgainKeepsTheIdForTheNextLaunch() async throws {
        let k = key(walletA, .testnet)
        let id = try await retireWalletATestnet()
        failing.set(delete: true)

        let store = makeStore()
        await store.sweep()

        XCTAssertEqual(retiredIds(), [id])
        XCTAssertNotNil(rawItem(account(walletA, "testnet")))
        let state = try await store.signInState(for: k)
        XCTAssertEqual(state, .removalPending)

        failing.set(delete: false)
        await makeStore().sweep()
        XCTAssertNil(rawItem(account(walletA, "testnet")))
        XCTAssertEqual(retiredIds(), [])
    }

    func testNewSignInAfterARetirementGetsANewRecordIdAndTheNextSweepKeepsIt() async throws {
        let k = key(walletA, .testnet)
        let oldId = try await retireWalletATestnet()
        let store = makeStore()

        try await signIn(store, k, email: emailB, pair: pair(2))

        let newId = try recordId(walletA, "testnet")
        XCTAssertNotEqual(newId, oldId)
        let state = try await store.signInState(for: k)
        XCTAssertEqual(state, .signedIn(email: emailB))
        let loaded = try await store.load(k)
        XCTAssertEqual(loaded, CardsRelayStoredSession(pair: pair(2), renewalStarted: false))

        await store.sweep()

        XCTAssertEqual(retiredIds(), [], "the old id is dropped: its item was overwritten")
        XCTAssertEqual(try recordId(walletA, "testnet"), newId, "the sweep deleted a live record")
        let after = try await makeStore().load(k)
        XCTAssertEqual(after, CardsRelayStoredSession(pair: pair(2), renewalStarted: false))
    }

    func testSweepNeverDeletesALiveRecord() async throws {
        let store = makeStore()
        try await signIn(store, key(walletA, .testnet), email: emailA, pair: pair(1))
        await store.sweep()
        let loaded = try await store.load(key(walletA, .testnet))
        XCTAssertEqual(loaded, CardsRelayStoredSession(pair: pair(1), renewalStarted: false))
    }

    // MARK: - Install sweep (ADR-0003)

    func testWithoutTheInstallMarkerEveryLoadIsNil() async throws {
        try await seedOldInstallItems()
        let store = makeStore()
        let a = try await store.load(key(walletA, .testnet))
        let b = try await store.load(key(walletB, .mainnet))
        XCTAssertNil(a)
        XCTAssertNil(b)
    }

    func testInstallSweepDeletesEveryItemOfTheServiceAndSetsTheMarker() async throws {
        try await seedOldInstallItems()
        try seedGarbage(account(walletA, "mainnet"))
        XCTAssertEqual(itemCount(), 3)

        let store = makeStore()
        await store.sweep()

        XCTAssertEqual(itemCount(), 0)
        XCTAssertTrue(defaults.bool(forKey: Self.installSweptKey))
        let loaded = try await store.load(key(walletA, .testnet))
        XCTAssertNil(loaded)
    }

    func testInstallSweepWithOneFailedDeleteLeavesTheMarkerUnsetAndLoadStaysNil() async throws {
        try await seedOldInstallItems()
        failing.failDelete(accounts: [account(walletA, "testnet")])

        let store = makeStore()
        await store.sweep()

        XCTAssertNil(defaults.object(forKey: Self.installSweptKey), "the marker was set after a failed delete")
        XCTAssertNil(rawItem(account(walletB, "mainnet")), "the other items are still deleted")
        XCTAssertNotNil(rawItem(account(walletA, "testnet")))
        let loaded = try await store.load(key(walletA, .testnet))
        XCTAssertNil(loaded)

        failing.failDelete(accounts: [])
        await makeStore().sweep()
        XCTAssertEqual(itemCount(), 0)
        XCTAssertTrue(defaults.bool(forKey: Self.installSweptKey))
    }

    func testInstallSweepDeletesUndecodableItemsToo() async throws {
        defaults.removeObject(forKey: Self.installSweptKey)
        try seedGarbage(account(walletA, "testnet"))

        await makeStore().sweep()

        XCTAssertEqual(itemCount(), 0)
        XCTAssertTrue(defaults.bool(forKey: Self.installSweptKey))
    }

    // MARK: - Install sweep ordering

    /// A sign-in saved before any explicit sweep: the install sweep runs first, so the earlier install's item
    /// is gone and the new sign-in is kept.
    func testASignInSavedBeforeAnySweepOnAFreshInstallRemovesTheOldItemAndKeepsTheSignIn() async throws {
        try await seedOldInstallItems()
        let store = makeStore()
        let k = key(walletA, .testnet)

        try await signIn(store, k, email: emailB, pair: pair(3))

        XCTAssertNil(rawItem(account(walletB, "mainnet")), "the earlier install's item survived")
        let loaded = try await store.load(k)
        XCTAssertEqual(loaded?.pair, pair(3))
        let state = try await store.signInState(for: k)
        XCTAssertEqual(state, .signedIn(email: emailB))
        XCTAssertTrue(defaults.bool(forKey: Self.installSweptKey))
    }

    /// The launch sweep reaching the store after a sign-in of the same run leaves that sign-in alone.
    func testALaterExplicitSweepInTheSameRunKeepsTheEarlierSignIn() async throws {
        try await seedOldInstallItems()
        let store = makeStore()
        let k = key(walletA, .testnet)
        try await signIn(store, k, email: emailB, pair: pair(3))

        await store.sweep()

        XCTAssertNotNil(rawItem(account(walletA, "testnet")), "the sweep deleted a sign-in of this run")
        let loaded = try await store.load(k)
        XCTAssertEqual(loaded?.pair, pair(3))
    }

    /// The install sweep keeps failing on one item: the marker stays unset for the next launch, and a sign-in
    /// saved afterwards survives, while the failed old item is still not read.
    func testAnInstallSweepThatKeepsFailingLeavesTheMarkerUnsetAndASignInOfTheSameRunSurvives() async throws {
        try await seedOldInstallItems()
        failing.failDelete(accounts: [account(walletA, "testnet")])
        let store = makeStore()
        let signedIn = key(walletB, .mainnet)

        try await signIn(store, signedIn, email: emailB, pair: pair(3))
        await store.sweep()
        try await store.markRenewalStarted(for: signedIn)
        await store.sweep()

        XCTAssertNil(defaults.object(forKey: Self.installSweptKey), "the marker was set after a failed delete")
        let loaded = try await store.load(signedIn)
        XCTAssertEqual(loaded?.pair, pair(3))
        let state = try await store.signInState(for: signedIn)
        XCTAssertEqual(state, .signedIn(email: emailB))
        let old = try await store.load(key(walletA, .testnet))
        XCTAssertNil(old, "the item the install sweep could not delete was read")
    }

    // MARK: - Undecodable item (OQ-1)

    func testUndecodableItemLoadThrowsStateIsRemovalPendingAndEndDeletesItByAccount() async throws {
        let k = key(walletA, .testnet)
        try seedGarbage(account(walletA, "testnet"))
        let store = makeStore()

        await assertThrows { _ = try await store.load(k) }
        let state = try await store.signInState(for: k)
        XCTAssertEqual(state, .removalPending)

        try await store.end(k)

        XCTAssertEqual(itemCount(), 0)
        let after = try await store.signInState(for: k)
        XCTAssertEqual(after, .signedOut)
        let loaded = try await store.load(k)
        XCTAssertNil(loaded)
    }

    func testUndecodableItemWhoseDeleteFailsMakesEndThrowAndIsRetiredByAccount() async throws {
        let k = key(walletA, .testnet)
        try seedGarbage(account(walletA, "testnet"))
        failing.set(delete: true)
        let store = makeStore()

        await assertThrows { try await store.end(k) }

        XCTAssertEqual(retiredIds(), [], "there is no record id to retire")
        let loaded = try await makeStore().load(k)
        XCTAssertNil(loaded)
        let state = try await makeStore().signInState(for: k)
        XCTAssertEqual(state, .removalPending)
    }

    // MARK: - Retired by account (review F5, F12)

    func testFailedEndOfAnUnreadableItemRetiresTheAccountAndTheSessionIsNeverReadAgain() async throws {
        let k = key(walletA, .testnet)
        try await signIn(makeStore(), k, email: emailA, pair: pair(1))
        failing.set(read: true, delete: true)

        await assertThrows { try await self.makeStore().end(k) }

        failing.set(read: false, delete: false)
        XCTAssertNotNil(rawItem(account(walletA, "testnet")), "the item is still on the device")
        let relaunched = makeStore()
        let loaded = try await relaunched.load(k)
        XCTAssertNil(loaded, "a session whose removal failed was read again")
        let state = try await relaunched.signInState(for: k)
        XCTAssertEqual(state, .removalPending)

        await makeStore().sweep()

        XCTAssertNil(rawItem(account(walletA, "testnet")), "the launch sweep left the retired item")
        let after = try await makeStore().signInState(for: k)
        XCTAssertEqual(after, .signedOut)
    }

    func testASuccessfulEndAfterARetirementByAccountReadsSignedOutOnTheSameStore() async throws {
        let k = key(walletA, .testnet)
        let store = makeStore()
        try await signIn(store, k, email: emailA, pair: pair(1))
        failing.set(read: true, delete: true)
        await assertThrows { try await store.end(k) }
        failing.set(read: false, delete: false)
        let pending = try await store.signInState(for: k)
        XCTAssertEqual(pending, .removalPending)

        try await store.end(k)

        let state = try await store.signInState(for: k)
        XCTAssertEqual(state, .signedOut, "a removed session still reads as removal pending")
        let loaded = try await store.load(k)
        XCTAssertNil(loaded)
    }

    func testASuccessfulEndAfterAFailedEndOfAnUndecodableItemReadsSignedOut() async throws {
        let k = key(walletA, .testnet)
        try seedGarbage(account(walletA, "testnet"))
        failing.set(delete: true)
        let store = makeStore()
        await assertThrows { try await store.end(k) }
        failing.set(delete: false)

        try await store.end(k)

        let state = try await store.signInState(for: k)
        XCTAssertEqual(state, .signedOut)
    }

    func testRetiringByAccountStoresNoWalletIdInTheDefaults() async throws {
        let k = key(walletA, .testnet)
        try await signIn(makeStore(), k, email: emailA, pair: pair(1))
        failing.set(read: true, delete: true)
        await assertThrows { try await self.makeStore().end(k) }

        let hex = walletA.map { String(format: "%02x", $0) }.joined()
        let stored = defaults.dictionaryRepresentation().map { "\($0.key)=\($0.value)" }.joined(separator: "\n")
        XCTAssertFalse(stored.contains(hex), "the defaults hold the wallet id")
    }

    func testUndecodableItemWhoseDeleteFailsIsDeletedByTheNextLaunchSweep() async throws {
        let k = key(walletA, .testnet)
        try seedGarbage(account(walletA, "testnet"))
        failing.set(delete: true)
        await assertThrows { try await self.makeStore().end(k) }
        failing.set(delete: false)

        await makeStore().sweep()

        XCTAssertEqual(itemCount(), 0)
        let state = try await makeStore().signInState(for: k)
        XCTAssertEqual(state, .signedOut)
    }

    func testLaunchSweepWithTheInstallMarkerSetDeletesUndecodableItems() async throws {
        try seedGarbage(account(walletA, "testnet"))
        let store = makeStore()
        try await signIn(store, key(walletB, .testnet), email: emailB, pair: pair(2))

        await makeStore().sweep()

        XCTAssertEqual(itemCount(), 1, "the undecodable item survived the launch sweep")
        let live = try await makeStore().load(key(walletB, .testnet))
        XCTAssertEqual(live, CardsRelayStoredSession(pair: pair(2), renewalStarted: false))
    }

    func testANewSignInOnARetiredAccountIsLiveAndTheSweepKeepsIt() async throws {
        let k = key(walletA, .testnet)
        try await signIn(makeStore(), k, email: emailA, pair: pair(1))
        failing.set(read: true, delete: true)
        await assertThrows { try await self.makeStore().end(k) }
        failing.set(read: false, delete: false)

        let store = makeStore()
        try await signIn(store, k, email: emailB, pair: pair(2))
        await makeStore().sweep()

        let state = try await makeStore().signInState(for: k)
        XCTAssertEqual(state, .signedIn(email: emailB))
        let loaded = try await makeStore().load(k)
        XCTAssertEqual(loaded, CardsRelayStoredSession(pair: pair(2), renewalStarted: false))
    }

    /// A first launch whose install sweep failed (the Keychain was locked), then a sign-in once it is usable:
    /// a later call of the same run finishes the sweep, so the next launch keeps that sign-in.
    func testAFailedInstallSweepIsFinishedLaterInTheRunAndTheNextLaunchKeepsItsSignIn() async throws {
        try await seedOldInstallItems()
        failing.set(read: true)
        let store = makeStore()
        let signedIn = key(walletB, .testnet)
        await store.sweep()
        XCTAssertNil(defaults.object(forKey: Self.installSweptKey))

        failing.set(read: false)
        try await signIn(store, signedIn, email: emailB, pair: pair(3))
        await store.sweep()

        XCTAssertTrue(defaults.bool(forKey: Self.installSweptKey), "the install sweep was not finished in this run")
        XCTAssertNil(rawItem(account(walletA, "testnet")), "the earlier install's item survived")
        XCTAssertNil(rawItem(account(walletB, "mainnet")), "the earlier install's item survived")
        let relaunched = try await makeStore().load(signedIn)
        XCTAssertEqual(relaunched?.pair, pair(3), "the next launch deleted a sign-in of this run")
    }

    /// The install sweep cannot delete one earlier item on this launch, a sign-in is saved, and the app ends before
    /// the sweep finishes: the next launch's sweep keeps that sign-in (PR #1648 review).
    func testASignInOfAnInstallWhoseSweepNeverFinishedSurvivesTheNextLaunch() async throws {
        try await seedOldInstallItems()
        failing.failDelete(accounts: [account(walletA, "testnet")])
        let signedIn = key(walletB, .testnet)
        try await signIn(makeStore(), signedIn, email: emailB, pair: pair(3))
        XCTAssertNil(defaults.object(forKey: Self.installSweptKey))

        failing.failDelete(accounts: [])
        let relaunched = makeStore()
        await relaunched.sweep()

        XCTAssertTrue(defaults.bool(forKey: Self.installSweptKey))
        XCTAssertNil(rawItem(account(walletA, "testnet")), "the earlier install's item survived")
        let loaded = try await relaunched.load(signedIn)
        XCTAssertEqual(loaded?.pair, pair(3), "the relaunch deleted a sign-in of this install")
        let state = try await relaunched.signInState(for: signedIn)
        XCTAssertEqual(state, .signedIn(email: emailB))
    }

    /// An earlier install's item the install sweep cannot delete is not read on a later launch either.
    func testAnEarlierInstallsUndeletableItemIsNotReadOnALaterLaunch() async throws {
        try await seedOldInstallItems()
        failing.failDelete(accounts: [account(walletA, "testnet")])
        await makeStore().sweep()

        let relaunched = makeStore()
        await relaunched.sweep()
        let loaded = try await relaunched.load(key(walletA, .testnet))
        XCTAssertNil(loaded, "a later launch read the earlier install's item")
        let state = try await relaunched.signInState(for: key(walletA, .testnet))
        XCTAssertEqual(state, .signedOut)
    }

    /// An item written before items named their install, by an install whose sweep had finished: it is this install's,
    /// is read, and gets the install id with its next write.
    func testAnItemWithoutAnInstallIdIsThisInstallsOnceTheSweepFinished() async throws {
        let k = key(walletA, .testnet)
        let legacy: [String: Any] = ["recordId": UUID().uuidString, "accessToken": "test-access-1",
                                     "refreshToken": "test-refresh-1", "renewalStarted": false, "email": emailA]
        try seedRaw(account(walletA, "testnet"), JSONSerialization.data(withJSONObject: legacy))
        let store = makeStore()
        await store.sweep()

        let loaded = try await store.load(k)
        XCTAssertEqual(loaded?.pair, pair(1))
        let state = try await store.signInState(for: k)
        XCTAssertEqual(state, .signedIn(email: emailA))
        try await store.markRenewalStarted(for: k)
        XCTAssertEqual(rawItem(account(walletA, "testnet"))?.json["installId"] as? String,
                       defaults.string(forKey: Self.installIdKey))
    }

    /// The same item on an install whose sweep has not finished may be an earlier install's: it is deleted.
    func testAnItemWithoutAnInstallIdIsSweptBeforeTheInstallSweepFinished() async throws {
        defaults.removeObject(forKey: Self.installSweptKey)
        let legacy: [String: Any] = ["recordId": UUID().uuidString, "accessToken": "test-access-1",
                                     "refreshToken": "test-refresh-1", "renewalStarted": false, "email": emailA]
        try seedRaw(account(walletA, "testnet"), JSONSerialization.data(withJSONObject: legacy))

        await makeStore().sweep()

        XCTAssertEqual(itemCount(), 0)
    }

    /// The install id did not reach the disk before the app ended, the item did: the next launch's id differs, and the
    /// item, never read again, is deleted by the launch sweep instead of staying on the device.
    func testAnItemOfAnInstallIdThatWasLostIsDeletedAtTheNextLaunch() async throws {
        try await signIn(makeStore(), key(walletA, .testnet), email: emailA, pair: pair(1))
        defaults.removeObject(forKey: Self.installIdKey)

        let relaunched = makeStore()
        await relaunched.sweep()

        XCTAssertEqual(itemCount(), 0, "the unreadable session stayed on the device")
    }

    /// A launch before the first unlock after a reboot: the defaults and the items cannot be read. The store makes no
    /// install id, writes nothing to the defaults and deletes nothing; once the device is unlocked, the session is
    /// there (PR #1648 self-review).
    func testALaunchBeforeTheFirstUnlockMakesNoInstallIdAndOverwritesNothing() async throws {
        let retiredId = try await retireWalletATestnet()
        try await signIn(makeStore(), key(walletB, .testnet), email: emailB, pair: pair(2))
        let installId = try XCTUnwrap(defaults.string(forKey: Self.installIdKey))
        let locked = try XCTUnwrap(LockedDefaults(suiteName: suiteName))
        locked.unreadable = true
        failing.set(itemRead: true)

        let early = KeychainCardsRelaySessionStore(service: service, defaults: locked, keychain: failing.seam)
        await early.sweep()
        _ = try? await early.signInState(for: key(walletB, .testnet))

        XCTAssertTrue(locked.writes.isEmpty, "written before the first unlock: \(locked.writes)")
        XCTAssertEqual(itemCount(), 2, "an item was deleted before the first unlock")
        locked.unreadable = false
        failing.set(itemRead: false)
        XCTAssertEqual(defaults.string(forKey: Self.installIdKey), installId)
        XCTAssertEqual(retiredIds(), [retiredId])
        let state = try await makeStore().signInState(for: key(walletB, .testnet))
        XCTAssertEqual(state, .signedIn(email: emailB))
    }

    /// Reads and sweeps never make an install id; a write that the Keychain refused makes none either.
    func testOnlyAWriteTheKeychainTookMakesTheInstallId() async throws {
        let store = makeStore()
        await store.sweep()
        _ = try await store.signInState(for: key(walletA, .testnet))
        XCTAssertNil(defaults.string(forKey: Self.installIdKey), "a read or a sweep made an install id")

        failing.set(add: true)
        await assertThrows { try await self.signIn(store, self.key(self.walletA, .testnet), email: self.emailA, pair: self.pair(1)) }
        failing.set(add: false)
        XCTAssertNil(defaults.string(forKey: Self.installIdKey), "a refused write made an install id")

        try await signIn(store, key(walletA, .testnet), email: emailA, pair: pair(1))
        XCTAssertNotNil(defaults.string(forKey: Self.installIdKey))
    }

    // MARK: - Keychain unreadable

    func testSignInStateThrowsWhenTheKeychainCannotBeRead() async throws {
        let store = makeStore()
        failing.set(read: true)
        await assertThrows { _ = try await store.signInState(for: self.key(self.walletA, .testnet)) }
    }

    // MARK: - Wipe keeps the lists (AC-12)

    func testWipeResetOfUserDefaultsStoresLeavesTheRetiredListAndTheInstallMarker() throws {
        let standard = UserDefaults.standard
        let keys = [Self.retiredKey, Self.installSweptKey, "cardsRelaySession.v1.retiredAccountDigests", Self.installIdKey]
        let saved = keys.map { standard.object(forKey: $0) }
        defer {
            for (name, value) in zip(keys, saved) {
                if let value { standard.set(value, forKey: name) } else { standard.removeObject(forKey: name) }
            }
        }
        standard.set(["11111111-1111-4111-8111-111111111111"], forKey: Self.retiredKey)
        standard.set(true, forKey: Self.installSweptKey)
        standard.set(["test-digest"], forKey: keys[2])
        standard.set("test-install-id", forKey: Self.installIdKey)

        SwiftDashSDKWalletWiper.resetUserDefaultsStoresForWipe()

        XCTAssertEqual(standard.stringArray(forKey: keys[2]), ["test-digest"])

        XCTAssertEqual(standard.stringArray(forKey: Self.retiredKey), ["11111111-1111-4111-8111-111111111111"])
        XCTAssertEqual(standard.object(forKey: Self.installSweptKey) as? Bool, true)
        XCTAssertEqual(standard.string(forKey: Self.installIdKey), "test-install-id")
    }

    // MARK: - Sweep log lines (public-api §6)

    func testSweepLogLinesCarryTheOutcomeOnly() async throws {
        let id = try await retireWalletATestnet()
        try await signIn(makeStore(), key(walletB, .mainnet), email: emailB, pair: pair(2))
        let idB = try recordId(walletB, "mainnet")
        let hexA = walletA.map { String(format: "%02x", $0) }.joined()
        let hexB = walletB.map { String(format: "%02x", $0) }.joined()
        let secrets = [id, idB, hexA, hexB, emailA, emailB, "test-access-1", "test-refresh-1", "test-access-2"]

        let capture = CapturingLogger()
        DDLog.add(capture, with: .all)
        // One run with a removing sweep, one with a failing one, and an install sweep of both kinds.
        await makeStore().sweep()
        failing.set(delete: true)
        defaults.removeObject(forKey: Self.installSweptKey)
        defaults.removeObject(forKey: Self.installIdKey)
        await makeStore().sweep()
        DDLog.flushLog()
        DDLog.remove(capture)

        let texts = capture.texts
        XCTAssertTrue(texts.contains { $0.contains("removed") }, "no sweep line names the outcome removed: \(texts)")
        XCTAssertTrue(texts.contains { $0.contains("failed") }, "no sweep line names the outcome failed: \(texts)")
        // A sweep failure is retried later: a background failure, written as a warning (ADR-0085).
        for text in texts where text.contains("failed") {
            XCTAssertTrue(text.contains("WARNING"), "a sweep failure is not a warning: \(text)")
        }
        for text in texts where text.contains("removed") {
            XCTAssertFalse(text.contains("WARNING"), "a removal is written as a warning: \(text)")
        }
        for text in texts {
            for secret in secrets {
                XCTAssertFalse(text.contains(secret), "a log line leaks an id, email or token: \(text)")
            }
        }
    }
}
