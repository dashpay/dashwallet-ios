//
//  CardsRelaySessionCleanupTests.swift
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
import UIKit
import XCTest

private struct IdleCallContext: CardsRelayCallContextSource {
    func current() -> CardsRelayCallContext {
        CardsRelayCallContext(walletId: nil, network: .testnet)
    }
}

/// The live Keychain seam with deletes that fail for chosen accounts.
private final class DeleteFailingKeychain: @unchecked Sendable {
    private let lock = NSLock()
    private var failing: Set<String> = []

    func failDelete(accounts: Set<String>) {
        lock.lock()
        defer { lock.unlock() }
        failing = accounts
    }

    private func deleteFails(_ account: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return failing.contains(account)
    }

    var seam: CardsRelayKeychain {
        let live = CardsRelayKeychain.live
        return CardsRelayKeychain(
            read: { service, account in try live.read(service, account) },
            add: { service, account, data in try live.add(service, account, data) },
            delete: { [self] service, account in
                if deleteFails(account) { throw CardsRelayKeychain.Failure(status: errSecInteractionNotAllowed) }
                try live.delete(service, account)
            },
            accounts: { service in try live.accounts(service) }
        )
    }
}

/// Removal of a wallet's CardsRelay sessions on every network (wallet removal and full wipe) and the launch
/// sweep that retries what could not be removed. The wipe leaving the store's two UserDefaults keys alone is
/// covered by `KeychainCardsRelaySessionStoreTests` (`testWipeResetOfUserDefaultsStoresLeaves...`).
final class CardsRelaySessionCleanupTests: XCTestCase {
    private static let installSweptKey = "cardsRelaySession.v1.installSwept"

    private let walletA = Data("cleanup-wallet-a".utf8)
    private let walletB = Data("cleanup-wallet-b".utf8)
    private let emailA = "cleanup-a@example.test"
    private let emailB = "cleanup-b@example.test"

    private var service = ""
    private var suiteName = ""
    private var defaults = UserDefaults.standard
    private var failing = DeleteFailingKeychain()

    override func setUp() {
        super.setUp()
        let id = UUID().uuidString
        service = "org.dash.cardsrelay.session.cleanup-\(id)"
        suiteName = "org.dash.cardsrelay.session.cleanup-\(id)"
        defaults = UserDefaults(suiteName: suiteName) ?? .standard
        failing = DeleteFailingKeychain()
        defaults.set(true, forKey: Self.installSweptKey)
    }

    override func tearDown() {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service]
        SecItemDelete(query as CFDictionary)
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    // MARK: - Helpers

    private func makeStore(keychain: CardsRelayKeychain? = nil) -> KeychainCardsRelaySessionStore {
        KeychainCardsRelaySessionStore(service: service, defaults: defaults, keychain: keychain ?? failing.seam)
    }

    private func makeCleanup(store: KeychainCardsRelaySessionStore) -> CardsRelaySessionCleanup {
        makeCleanupAndCoordinators(store: store).cleanup
    }

    private func makeCleanupAndCoordinators(
        store: KeychainCardsRelaySessionStore
    ) -> (cleanup: CardsRelaySessionCleanup, coordinators: CardsRelaySessionCoordinators) {
        let transport = CardsRelayTransport(configuration: CardsRelayStubURLProtocol.makeConfiguration())
        let coordinators = CardsRelaySessionCoordinators(store: store, transport: transport)
        let api = CardsRelayAPI(callContext: IdleCallContext(), coordinators: coordinators, transport: transport)
        return (CardsRelaySessionCleanup(api: api, store: store), coordinators)
    }

    private func key(_ wallet: Data, _ network: WalletEnvironment.NetworkKind) -> CardsRelaySessionKey {
        CardsRelaySessionKey(walletId: wallet, network: network)
    }

    private func account(_ wallet: Data, _ network: String) -> String {
        "\(network):" + wallet.map { String(format: "%02x", $0) }.joined()
    }

    private func seed(_ store: KeychainCardsRelaySessionStore, _ wallet: Data,
                      _ network: WalletEnvironment.NetworkKind, email: String) async throws {
        await store.stageEmail(email, for: key(wallet, network))
        try await store.save(CardsRelaySessionPair(accessToken: "cleanup-access-\(email)",
                                                   refreshToken: "cleanup-refresh-\(email)"),
                             for: key(wallet, network))
    }

    private func itemExists(_ account: String) throws -> Bool {
        try CardsRelayKeychain.live.read(service, account) != nil
    }

    private func recordId(_ account: String) throws -> String {
        let data = try XCTUnwrap(try CardsRelayKeychain.live.read(service, account))
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        return try XCTUnwrap(json["recordId"] as? String)
    }

    // MARK: - Every network

    /// Both of the cleanup's changes are reported after they are made, so the repository reads the store again (S8).
    @MainActor
    func testSignOutEverywhereAndTheLaunchSweepEachReportTheChange() async throws {
        var reported = 0
        let observer = NotificationCenter.default.addObserver(forName: CardsRelaySessionCleanup.sessionsDidChange,
                                                              object: nil, queue: nil) { _ in reported += 1 }
        defer { NotificationCenter.default.removeObserver(observer) }
        let cleanup = makeCleanup(store: makeStore())

        await cleanup.signOutEverywhere(walletId: Data(repeating: 0xC1, count: 32))
        XCTAssertEqual(reported, 1)
        await cleanup.sweepAtLaunch()
        XCTAssertEqual(reported, 2)
    }

    func testSignOutEverywhereRemovesTheWalletsSessionsOnEveryNetworkAndLeavesAnotherWallet() async throws {
        let store = makeStore()
        try await seed(store, walletA, .testnet, email: emailA)
        try await seed(store, walletA, .mainnet, email: emailA)
        try await seed(store, walletA, .devnet, email: emailA)
        try await seed(store, walletB, .testnet, email: emailB)

        await makeCleanup(store: store).signOutEverywhere(walletId: walletA)

        XCTAssertFalse(try itemExists(account(walletA, "testnet")))
        XCTAssertFalse(try itemExists(account(walletA, "mainnet")))
        XCTAssertFalse(try itemExists(account(walletA, "devnet")))
        XCTAssertTrue(try itemExists(account(walletB, "testnet")))
        let stateB = try await store.signInState(for: key(walletB, .testnet))
        XCTAssertEqual(stateB, .signedIn(email: emailB))
    }

    func testSignOutEverywhereForAWalletWithATestnetSessionOnlyDeletesItAndDoesNotThrow() async throws {
        let store = makeStore()
        try await seed(store, walletA, .testnet, email: emailA)

        await makeCleanup(store: store).signOutEverywhere(walletId: walletA)

        XCTAssertFalse(try itemExists(account(walletA, "testnet")))
        for network in WalletEnvironment.NetworkKind.allCases {
            let state = try await store.signInState(for: key(walletA, network))
            XCTAssertEqual(state, .signedOut)
        }
    }

    // MARK: - A failing delete

    func testAFailedTestnetDeleteRetiresItAndTheOtherNetworksAreStillSignedOut() async throws {
        let store = makeStore()
        try await seed(store, walletA, .testnet, email: emailA)
        try await seed(store, walletA, .mainnet, email: emailA)
        try await seed(store, walletA, .devnet, email: emailA)
        failing.failDelete(accounts: [account(walletA, "testnet")])

        await makeCleanup(store: store).signOutEverywhere(walletId: walletA)

        XCTAssertFalse(try itemExists(account(walletA, "mainnet")))
        XCTAssertFalse(try itemExists(account(walletA, "devnet")))
        XCTAssertTrue(try itemExists(account(walletA, "testnet")), "the failing delete leaves the item behind")
        let loaded = try await store.load(key(walletA, .testnet))
        XCTAssertNil(loaded, "a retired session is never read")
        let state = try await store.signInState(for: key(walletA, .testnet))
        XCTAssertEqual(state, .removalPending)
    }

    // MARK: - Full wipe, same wallet restored, relaunch

    func testARetiredSessionIsNotReadAfterRelaunchAndTheNextLaunchSweepRemovesIt() async throws {
        let store = makeStore()
        try await seed(store, walletA, .testnet, email: emailA)
        failing.failDelete(accounts: [account(walletA, "testnet")])
        await makeCleanup(store: store).signOutEverywhere(walletId: walletA)

        // Relaunch and the same wallet restored: a new store over the same Keychain service and defaults.
        let relaunched = makeStore()
        let loaded = try await relaunched.load(key(walletA, .testnet))
        XCTAssertNil(loaded)
        let pending = try await relaunched.signInState(for: key(walletA, .testnet))
        XCTAssertEqual(pending, .removalPending)

        // The keychain works at the next launch.
        failing.failDelete(accounts: [])
        let next = makeStore()
        await makeCleanup(store: next).sweepAtLaunch()

        XCTAssertFalse(try itemExists(account(walletA, "testnet")))
        let state = try await next.signInState(for: key(walletA, .testnet))
        XCTAssertEqual(state, .signedOut)
    }

    // MARK: - Launch sweep

    func testSweepAtLaunchDeletesRetiredItemsAndKeepsLiveOnes() async throws {
        let store = makeStore()
        try await seed(store, walletA, .testnet, email: emailA)
        try await seed(store, walletB, .mainnet, email: emailB)
        failing.failDelete(accounts: [account(walletA, "testnet")])
        try? await store.end(key(walletA, .testnet))
        failing.failDelete(accounts: [])

        await makeCleanup(store: store).sweepAtLaunch()

        XCTAssertFalse(try itemExists(account(walletA, "testnet")))
        XCTAssertTrue(try itemExists(account(walletB, "mainnet")))
    }

    /// The sweep begun first, not awaited before the sign-in: on a fresh install the sweep marks the install as
    /// swept before it returns, so the sign-in that lands after it is kept, while an earlier install's item is gone.
    func testASignInAfterTheLaunchSweepStartedSurvivesOnAFreshInstall() async throws {
        defaults.removeObject(forKey: Self.installSweptKey)
        let old = account(walletB, "mainnet")
        try CardsRelayKeychain.live.add(service, old, Data("earlier-install".utf8))
        let store = makeStore()
        let cleanup = makeCleanup(store: store)

        let sweeping = Task { await cleanup.sweepAtLaunch() }
        // The earlier install's item going away shows the sweep has run on the store.
        for _ in 0..<500 where try itemExists(old) { try await Task.sleep(nanoseconds: 10_000_000) }
        try await seed(store, walletA, .testnet, email: emailA)
        await sweeping.value

        XCTAssertFalse(try itemExists(old))
        let state = try await store.signInState(for: key(walletA, .testnet))
        XCTAssertEqual(state, .signedIn(email: emailA))
    }

    // MARK: - Log lines

    func testCleanupLogLinesCarryNoWalletIdRecordIdOrEmail() async throws {
        let store = makeStore()
        try await seed(store, walletA, .testnet, email: emailA)
        try await seed(store, walletA, .mainnet, email: emailA)
        let testnetAccount = account(walletA, "testnet")
        let recordIds = [try recordId(testnetAccount), try recordId(account(walletA, "mainnet"))]
        let hex = walletA.map { String(format: "%02x", $0) }.joined()
        let secrets = recordIds + [hex, emailA, "cleanup-access-\(emailA)", "cleanup-refresh-\(emailA)"]
        let cleanup = makeCleanup(store: store)

        let capture = CapturingLogger(marker: CardsRelayLog.prefix)
        DDLog.add(capture, with: .all)
        failing.failDelete(accounts: [testnetAccount])
        await cleanup.signOutEverywhere(walletId: walletA)
        failing.failDelete(accounts: [])
        await cleanup.sweepAtLaunch()
        DDLog.flushLog()
        DDLog.remove(capture)

        let texts = capture.texts
        XCTAssertFalse(texts.isEmpty, "the cleanup wrote no CardsRelay line")
        for text in texts {
            for secret in secrets {
                XCTAssertFalse(text.contains(secret), "a log line leaks an id, email or token: \(text)")
            }
        }
    }

    // MARK: - Wallet deletion paths (review F9)

    /// Wallet removal and the full wipe both run this step right before their deletions.
    func testThePreDeletionStepSignsTheWalletsOutBeforeWaitingForTheShieldedStop() async {
        let ids: Set<Data> = [Data(repeating: 0xC3, count: 32), Data(repeating: 0xD4, count: 32)]
        var events: [String] = []
        var signedOut: Set<Data> = []
        var recorded: Set<Data> = []

        await SwiftDashSDKWalletWiper.prepareForDeletion(
            of: ids,
            recordWipe: { walletIds in
                recorded = walletIds
                events.append("record")
            },
            signOut: { walletIds in
                signedOut = walletIds
                events.append("signOut")
            },
            awaitShieldedStop: { events.append("shieldedStop") })

        XCTAssertEqual(signedOut, ids)
        XCTAssertEqual(recorded, ids)
        XCTAssertEqual(events, ["record", "signOut", "shieldedStop"])
    }

    // MARK: - Launch while the device is locked (ADR-0098)

    /// The launch sweep waits for protected data: it runs at once when it is available, else once, at the first
    /// unlock or activation that finds it available.
    @MainActor
    func testTheLaunchSweepWaitsForProtectedData() {
        for name in [UIApplication.protectedDataDidBecomeAvailableNotification, UIApplication.didBecomeActiveNotification] {
            let center = NotificationCenter()
            var available = false
            var runs = 0
            DWCardsRelayLaunch.whenProtectedDataIsAvailable({ available }, center: center) { runs += 1 }
            XCTAssertEqual(runs, 0, "the sweep ran while the device was locked")

            center.post(name: name, object: nil)
            XCTAssertEqual(runs, 0, "the sweep ran on a signal while protected data was still unavailable")
            available = true
            center.post(name: name, object: nil)
            XCTAssertEqual(runs, 1, "\(name.rawValue)")
            center.post(name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)
            center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
            XCTAssertEqual(runs, 1, "the sweep ran twice")
        }

        var runs = 0
        DWCardsRelayLaunch.whenProtectedDataIsAvailable({ true }, center: NotificationCenter()) { runs += 1 }
        XCTAssertEqual(runs, 1)
    }

    /// The app's launch entry goes through the wait, on the system's own answer.
    func testTheLaunchEntryWaitsForTheSystemsProtectedData() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent(
            "DashWallet/Sources/Models/Explore Dash/Services/DashSpend/CardsRelay/CardsRelaySessionCleanup.swift"),
                                encoding: .utf8)
        let entry = try XCTUnwrap(source.range(of: "static func sweepAtLaunch() {"))
        let body = source[entry.upperBound...].prefix(400)
        XCTAssertTrue(body.contains("whenProtectedDataIsAvailable({ UIApplication.shared.isProtectedDataAvailable }"),
                      "the launch sweep does not wait for protected data")
    }

    // MARK: - Sign-in during a wallet deletion (#1653)

    /// The full wipe and wallet removal both run their deletions through this step.
    func testTheDeletionStepSignsOutEveryCollectedWalletAfterTheDeletions() async {
        let ids: Set<Data> = [Data(repeating: 0xC3, count: 32), Data(repeating: 0xD4, count: 32)]
        var events: [String] = []
        var signedOut: Set<Data> = []

        await SwiftDashSDKWalletWiper.deleteThenSignOut(
            signOut: { walletIds in
                signedOut = walletIds
                events.append("signOut")
            },
            delete: { deleting in
                deleting.formUnion(ids)
                events.append("delete")
            })

        XCTAssertEqual(signedOut, ids)
        XCTAssertEqual(events, ["delete", "signOut"])
    }

    func testTheDeletionStepSignsOutTheCollectedWalletsWhenTheDeletionsThrow() async {
        struct DeletionFailed: Error { }
        let ids: Set<Data> = [Data(repeating: 0xC3, count: 32)]
        var signedOut: Set<Data>?

        do {
            try await SwiftDashSDKWalletWiper.deleteThenSignOut(
                signOut: { signedOut = $0 },
                delete: { deleting in
                    deleting.formUnion(ids)
                    throw DeletionFailed()
                })
            XCTFail("the deletion's error was not rethrown")
        } catch {
            XCTAssertTrue(error is DeletionFailed)
        }

        XCTAssertEqual(signedOut, ids)
    }

    /// A code verification that completes after the first sign-out, while the path suspends before its deletions,
    /// leaves no session once the deletion step is over.
    func testASignInSavedBeforeTheDeletionsIsEndedByTheSignOutAfterThem() async throws {
        let store = makeStore()
        let (cleanup, coordinators) = makeCleanupAndCoordinators(store: store)
        let coordinator = coordinators.coordinator(for: .testnet)

        await SwiftDashSDKWalletWiper.deleteThenSignOut(
            signOut: { walletIds in
                for walletId in walletIds { await cleanup.signOutEverywhere(walletId: walletId) }
            },
            delete: { deleting in
                deleting.insert(walletA)
                await cleanup.signOutEverywhere(walletId: walletA)
                let signOutsBefore = await coordinator.signOutCount(for: walletA)
                await store.stageEmail(emailA, for: key(walletA, .testnet))
                _ = try? await coordinator.adopt(CardsRelaySessionPair(accessToken: "window-access",
                                                                       refreshToken: "window-refresh"),
                                                 for: walletA, signOutsBefore: signOutsBefore)
                let saved = try? await store.load(key(walletA, .testnet))
                XCTAssertNotNil(saved, "the window's sign-in was not saved")
            })

        let stored = try await store.load(key(walletA, .testnet))
        XCTAssertNil(stored)
    }

    /// A code verification that read the sign-out count before the deletions and completes after them saves nothing.
    func testASignInSentBeforeTheDeletionsAndAnsweredAfterThemIsRefused() async throws {
        let store = makeStore()
        let (cleanup, coordinators) = makeCleanupAndCoordinators(store: store)
        let coordinator = coordinators.coordinator(for: .testnet)
        var signOutsBefore = 0

        await SwiftDashSDKWalletWiper.deleteThenSignOut(
            signOut: { walletIds in
                for walletId in walletIds { await cleanup.signOutEverywhere(walletId: walletId) }
            },
            delete: { deleting in
                deleting.insert(walletA)
                await cleanup.signOutEverywhere(walletId: walletA)
                signOutsBefore = await coordinator.signOutCount(for: walletA)
            })

        await store.stageEmail(emailA, for: key(walletA, .testnet))
        do {
            _ = try await coordinator.adopt(CardsRelaySessionPair(accessToken: "late-access",
                                                                  refreshToken: "late-refresh"),
                                            for: walletA, signOutsBefore: signOutsBefore)
            XCTFail("a sign-in sent before the deletions was adopted after them")
        } catch {
            XCTAssertEqual(error as? CardsRelayError, .noSession)
        }
        let stored = try await store.load(key(walletA, .testnet))
        XCTAssertNil(stored)
    }
}
