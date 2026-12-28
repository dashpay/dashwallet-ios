//
//  ProfileShieldedAutoPublishWiringTests.swift
//  DashWalletTests
//
//  The sync coordinator owns one auto-publisher over its profile store, the
//  given record and reader, and ticks it from every live source: the scope,
//  Identity Shielded's state, the store's state, the app's return to the
//  foreground, the registration status and the end of a pending save; a
//  completed top-up reaches it too. A first save runs inside its pending save,
//  so what it leaves is decided when that pending save ends.
//

import Combine
@testable import dashpay
import SwiftDashSDK
import UIKit
import XCTest

@MainActor
final class ProfileShieldedAutoPublishWiringTests: XCTestCase {
    private typealias FakeReader = ProfileShieldedAddressStoreTests.FakeReader
    private typealias FakeAuthorizer = ProfileShieldedAddressStoreTests.FakeAuthorizer
    private typealias RecordingWriter = ProfileShieldedAddressStoreTests.RecordingWriter
    private typealias FakeWriter = ProfileUpdateCoordinatorGateTests.FakeWriter

    @MainActor
    private final class NoSDK: IdentityShieldedSDKCalling {
        func prepare(scope: IdentityShieldedScope) async throws {}
        func readBalance(scope: IdentityShieldedScope) async throws -> IdentityShieldedBalanceReading { .noHistory }
        func isTransientReadError(_ error: Error) -> Bool { false }
        func mayBeLastingFailure(_ error: Error) -> Bool { false }
    }

    private final class Manager {}

    private let manager = Manager()
    private let walletId = Data(repeating: 7, count: 32)
    private let center = NotificationCenter()
    private let reader = FakeReader()
    private let writer = RecordingWriter()
    private let suite = "ProfileShieldedAutoPublishWiringTests.\(UUID().uuidString)"
    private lazy var defaults = UserDefaults(suiteName: suite) ?? UserDefaults()
    private lazy var record = ProfileShieldedAddressPublishRecord(defaults: defaults)
    private lazy var store = ProfileShieldedAddressStore(reader: reader, writer: writer)
    private let profileWriter = FakeWriter()
    private lazy var profileCoordinator = DWProfileUpdateCoordinator(
        writer: profileWriter, didWrite: {}, authorizer: FakeAuthorizer(),
        host: { [walletId] in
            ProfileWriteHost(walletId: walletId, network: "1", candidates: [
                IdentityShieldedIdentityCandidate(identityId: Data(repeating: 1, count: 32), identityIndex: 0,
                                                  isRegistered: true, isMain: true),
            ])
        })
    private var hasUsername = true
    private var lines: [String] = []
    /// What the coordinator resolves the scope from when the registration status asks it to.
    private var scopeInputs: PlatformAddressSyncCoordinator.IdentityShieldedScopeInputs?

    private lazy var coordinator = PlatformAddressSyncCoordinator(
        identityShieldedStore: IdentityShieldedAccountStore(sdk: NoSDK()),
        notificationCenter: center,
        identityShieldedScopeInputs: { [unowned self] _ in self.scopeInputs },
        profileShieldedAddressStore: store,
        autoPublish: .init(
            reader: reader, record: record, profileCoordinator: profileCoordinator,
            hasRegisteredUsername: { [unowned self] _ in self.hasUsername },
            identityCredits: { [unowned self] _ in self.credits },
            readIdentityCredits: { [unowned self] _ in
                self.creditsReads += 1
                return self.credits
            },
            log: { [unowned self] in self.lines.append($0) }))
    private var creditsReads = 0
    /// The identity's credits as the app sees them, and as a read from Platform answers them.
    private var credits: UInt64? = 1_000

    override func setUp() {
        super.setUp()
        reader.fallback = .reading(ShieldedAddressReading(address: .none, profileExists: true))
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    private func setScope(identity: UInt8 = 1, network: String = "1") {
        let candidates = [IdentityShieldedIdentityCandidate(identityId: Data(repeating: identity, count: 32),
                                                            identityIndex: 0, isRegistered: true, isMain: true)]
        scopeInputs = .init(walletId: walletId, network: network, managerInstance: ObjectIdentifier(manager),
                            candidates: candidates)
        coordinator.updateIdentityShieldedScope(walletId: walletId, network: network, candidates: candidates,
                                                managerInstance: ObjectIdentifier(manager))
    }

    private func settle() async {
        for _ in 0..<40 { await Task.yield() }
    }

    /// Sets the scope while the publish waits for a username, so the next tick source is what lets it go on.
    private func waitingScope() async {
        hasUsername = false
        setScope()
        await settle()
        XCTAssertTrue(writer.writes.isEmpty)
        hasUsername = true
    }

    // MARK: - Ownership

    func testOnlyTheScopesOwnIdentityUsernamesCount() {
        typealias Dependencies = PlatformAddressSyncCoordinator.AutoPublishDependencies
        let scope = IdentityShieldedScope(walletId: Data(repeating: 1, count: 32),
                                          network: IdentityShieldedScope.networkKey(.testnet),
                                          identityId: Data(repeating: 5, count: 32), identityIndex: 0,
                                          managerInstance: ObjectIdentifier(self))
        XCTAssertTrue(Dependencies.hasRegisteredUsername(scope: scope, snapshotIdentityId: scope.identityId,
                                                         usernames: ["alice2"]))
        XCTAssertFalse(Dependencies.hasRegisteredUsername(scope: scope, snapshotIdentityId: scope.identityId,
                                                          usernames: []))
        let before = Data(repeating: 6, count: 32)
        XCTAssertFalse(Dependencies.hasRegisteredUsername(scope: scope, snapshotIdentityId: before,
                                                          usernames: ["alice2"]),
                       "the snapshot of the identity before a switch counted for the new one")
        XCTAssertFalse(Dependencies.hasRegisteredUsername(scope: scope, snapshotIdentityId: nil,
                                                          usernames: ["alice2"]))
    }

    func testTheAutoPublisherReadsTheGivenRecord() async throws {
        await waitingScope()
        record.recordMark(try XCTUnwrap(store.scope))
        center.post(name: .DWDashPayRegistrationStatusUpdated, object: nil)
        await settle()
        XCTAssertTrue(writer.writes.isEmpty)
        XCTAssertEqual(lines.last, "AUTO-PUBLISH skipped reason=marked")
    }

    func testNoScopeAtLaunchReadsNothing() async {
        _ = coordinator
        center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        await settle()
        XCTAssertTrue(reader.reads.isEmpty)
        XCTAssertEqual(lines, ["AUTO-PUBLISH skipped reason=noScope"])
    }

    // MARK: - Tick sources

    func testTheScopeTicks() async {
        setScope()
        await settle()
        XCTAssertEqual(writer.writes.count, 1)
    }

    func testOnMainnetTheScopeTicksAndTheAddressIsWritten() async {
        setScope(network: IdentityShieldedScope.networkKey(.mainnet))
        await settle()
        XCTAssertEqual(writer.writes.count, 1)
    }

    func testOnDevnetTheScopeTicksAndNothingIsWritten() async {
        setScope(network: IdentityShieldedScope.networkKey(.devnet))
        await settle()
        XCTAssertTrue(writer.writes.isEmpty)
        XCTAssertEqual(lines.last, "AUTO-PUBLISH skipped reason=networkNotAllowed")
    }

    func testTheRegistrationStatusTicks() async {
        await waitingScope()
        center.post(name: .DWDashPayRegistrationStatusUpdated, object: nil)
        await settle()
        XCTAssertEqual(writer.writes.count, 1)
    }

    func testTheReturnToTheForegroundTicks() async {
        await waitingScope()
        center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        await settle()
        XCTAssertEqual(writer.writes.count, 1)
    }

    func testIdentityShieldedsStateTicks() async {
        reader.defaultAddressValue = nil
        setScope()
        await settle()
        XCTAssertTrue(writer.writes.isEmpty)
        reader.defaultAddressValue = Data(repeating: 1, count: 43)
        await coordinator.identityShielded.syncPassFinished()
        await settle()
        XCTAssertEqual(writer.writes.count, 1)
    }

    func testAnOpenMyProfileDoesNotHoldTheWrite() async {
        let section = ProfileShieldedAddressSectionViewModel(store: store, reader: reader,
                                                             readiness: Empty().eraseToAnyPublisher())
        section.onAppear()
        setScope()
        await settle()
        XCTAssertEqual(writer.writes.count, 1, "My Profile open held the automatic write")
        section.onDisappear()
    }

    func testARiseOfTheCreditsTheAppSeesAfterACreditsRefusalWritesOnceMore() async throws {
        credits = 100
        setScope(network: IdentityShieldedScope.networkKey(.testnet))
        writer.error = PlatformWalletError.consensusRejection(
            PlatformConsensusError(code: PlatformConsensusCode.identityInsufficientBalance, kind: .state), "reworded")
        await settle()
        XCTAssertEqual(writer.writes.count, 1)
        let scope = try XCTUnwrap(store.scope)
        XCTAssertTrue(record.hasCreditsMessage(scope))
        writer.error = nil
        reader.results = [reader.fallback, .reading(ShieldedAddressReading(address: .own, profileExists: true))]
        // A read that changes the identity's credits posts the registration status; with no rise nothing is written.
        center.post(name: .DWDashPayRegistrationStatusUpdated, object: nil)
        await settle()
        XCTAssertEqual(writer.writes.count, 1, "a credits read with no rise led to a retry")
        credits = 150
        center.post(name: .DWDashPayRegistrationStatusUpdated, object: nil)
        await settle()
        XCTAssertEqual(writer.writes.count, 2, "the rise of the credits did not lead to a retry")
        credits = 400
        center.post(name: .DWDashPayRegistrationStatusUpdated, object: nil)
        await settle()
        XCTAssertEqual(writer.writes.count, 2, "a rise after a written retry wrote again")
    }

    func testACompletedTopUpOrTheForegroundReadsTheCreditsWhileARefusalWaits() async throws {
        credits = 100
        setScope(network: IdentityShieldedScope.networkKey(.testnet))
        writer.error = PlatformWalletError.consensusRejection(
            PlatformConsensusError(code: PlatformConsensusCode.identityInsufficientBalance, kind: .state), "reworded")
        await settle()
        let readsAfterRefusal = creditsReads
        XCTAssertEqual(readsAfterRefusal, 2, "the credits were not read before the write and after the refusal")
        let scope = try XCTUnwrap(store.scope)
        IdentityTopUpDidComplete(walletId: walletId, network: .testnet, identityId: scope.identityId,
                                 balanceAfter: 1_000, suppliedCredits: 1_000).post(to: center)
        await settle()
        XCTAssertEqual(creditsReads, readsAfterRefusal + 1, "a completed top-up did not read the credits")
        center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        await settle()
        XCTAssertEqual(creditsReads, readsAfterRefusal + 2, "the foreground did not read the credits")
    }

    func testTheIdentityCreditsArePlatformsAnswerForTheScopesIdentityNeverTheCache() {
        let scope = IdentityShieldedScope(walletId: walletId, network: "1", identityId: Data(repeating: 1, count: 32),
                                          identityIndex: 0, managerInstance: ObjectIdentifier(manager))
        func snapshot(identity: Data, cached: UInt64?, platform: UInt64?) -> DWCurrentUserIdentityInfo.Snapshot {
            DWCurrentUserIdentityInfo.Snapshot(
                balanceCredits: cached, networkReadCredits: platform, identityId: identity, identityIdHex: nil,
                username: nil, usernames: [], displayName: nil, avatarURL: nil, publicMessage: nil)
        }
        typealias Dependencies = PlatformAddressSyncCoordinator.AutoPublishDependencies
        XCTAssertEqual(Dependencies.identityCredits(scope: scope, snapshot: snapshot(identity: scope.identityId,
                                                                                     cached: 500, platform: 0)), 0)
        XCTAssertNil(Dependencies.identityCredits(scope: scope, snapshot: snapshot(identity: scope.identityId,
                                                                                   cached: 500, platform: nil)),
                     "a cached balance counted with no Platform answer")
        XCTAssertNil(Dependencies.identityCredits(scope: scope, snapshot: snapshot(identity: Data(repeating: 2, count: 32),
                                                                                   cached: nil, platform: 700)),
                     "another identity's credits counted")
    }

    func testTheCreditsReadRunsOnlyForTheHostsWalletAndNetworkReadsTheScopesIdentityAndAnswersWhatItRead() async {
        let scope = IdentityShieldedScope(walletId: walletId, network: IdentityShieldedScope.networkKey(.testnet),
                                          identityId: Data(repeating: 1, count: 32), identityIndex: 0,
                                          managerInstance: ObjectIdentifier(manager))
        typealias Dependencies = PlatformAddressSyncCoordinator.AutoPublishDependencies
        struct Failed: Error {}
        var readIdentities: [Data] = []
        var logged: [String] = []
        let answer: @MainActor (Data, Network) async -> Result<UInt64, Error> = { identity, _ in
            readIdentities.append(identity)
            return .success(700)
        }
        let ownWallet = walletId
        func read(ready: Bool, wallet: Data?, network: Network?,
                  _ reading: @escaping @MainActor (Data, Network) async -> Result<UInt64, Error>) async -> UInt64? {
            await Dependencies.readIdentityCredits(scope: scope, isContextReady: ready, hostWalletId: wallet,
                                                   hostNetwork: network, read: reading, log: { logged.append($0) })
        }
        let answered = await read(ready: true, wallet: ownWallet, network: .testnet, answer)
        XCTAssertEqual(answered, 700)
        XCTAssertEqual(readIdentities, [scope.identityId], "the read was not of the scope's identity")
        let notReady = await read(ready: false, wallet: ownWallet, network: .testnet, answer)
        let otherWallet = await read(ready: true, wallet: Data(repeating: 9, count: 32), network: .testnet, answer)
        let noWallet = await read(ready: true, wallet: nil, network: .testnet, answer)
        let otherNetwork = await read(ready: true, wallet: ownWallet, network: .mainnet, answer)
        let noNetwork = await read(ready: true, wallet: ownWallet, network: nil, answer)
        XCTAssertNil(notReady, "a read ran before the host's network context was ready")
        XCTAssertNil(otherWallet, "another wallet's read answered for the scope")
        XCTAssertNil(noWallet, "a read ran with no host wallet")
        XCTAssertNil(otherNetwork, "another network's read answered for the scope")
        XCTAssertNil(noNetwork)
        XCTAssertEqual(readIdentities.count, 1, "a read ran outside the scope's wallet and network")
        XCTAssertEqual(logged, ["creditsRead skipped reason=contextNotReady", "creditsRead skipped reason=otherWallet",
                                "creditsRead skipped reason=otherWallet", "creditsRead skipped reason=otherNetwork",
                                "creditsRead skipped reason=otherNetwork"])
        let failed = await read(ready: true, wallet: ownWallet, network: .testnet) { _, _ in .failure(Failed()) }
        XCTAssertNil(failed, "a failed read answered credits")
        XCTAssertEqual(logged.last, "creditsRead failed error=Failed")
    }

    func testTheEndOfAPendingSaveTicks() async {
        profileCoordinator.beginSavePending()
        setScope()
        await settle()
        XCTAssertTrue(writer.writes.isEmpty)
        XCTAssertEqual(lines.last, "AUTO-PUBLISH waiting reason=anotherWrite")
        profileCoordinator.endSavePending()
        await settle()
        XCTAssertEqual(writer.writes.count, 1)
    }

    func testTheReleaseOfTheProfileWriteSlotTicks() async throws {
        let target = ProfileWriteTarget(walletId: walletId, network: "1", identityId: Data(repeating: 1, count: 32))
        let slot = try XCTUnwrap(profileCoordinator.reserve(.shieldedAddress, target: target))
        setScope()
        await settle()
        XCTAssertTrue(writer.writes.isEmpty)
        XCTAssertEqual(lines.last, "AUTO-PUBLISH waiting reason=anotherWrite")
        profileCoordinator.release(slot)
        await settle()
        XCTAssertEqual(writer.writes.count, 1)
    }

    // MARK: - The first save, then the automatic publish

    private func firstSave() async throws {
        try await profileCoordinator.updateProfile(displayName: "Alice", publicMessage: nil, avatarUrl: nil,
                                                   avatarBytes: nil)
    }

    func testTheAddressIsPublishedRightAfterTheFirstSaveCreatesTheProfile() async throws {
        await waitingScope()
        profileWriter.holdWrites = true
        let save = Task { try await self.firstSave() }
        for _ in 0..<100 where profileWriter.heldCount == 0 { try await Task.sleep(nanoseconds: 20_000_000) }
        guard profileWriter.heldCount == 1 else { return XCTFail("the save never reached its write") }
        await settle()
        XCTAssertTrue(writer.writes.isEmpty, "the automatic publish wrote while the holder's save was pending")
        profileWriter.release()
        try await save.value
        await settle()
        XCTAssertEqual(profileWriter.writes.map(\.verb), [.create])
        XCTAssertEqual(profileWriter.writes.first?.update.shieldedAddress, .keep)
        XCTAssertEqual(writer.writes.count, 1, "the end of the save did not publish at once")
    }
}
