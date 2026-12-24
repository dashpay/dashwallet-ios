//
//  DWProfileUpdateCoordinatorFirstSaveTests.swift
//  DashWalletTests
//
//  The first Edit Profile save carries the default shielded address only when
//  it creates the profile and the automatic publish may publish now; it uses
//  the session's attempt, and its read back is left to the auto-publisher. A
//  save that passed its gate is pending until its write ends or its PIN is
//  cancelled.
//

@testable import dashpay
import SwiftDashSDK
import XCTest

@MainActor
final class DWProfileUpdateCoordinatorFirstSaveTests: XCTestCase {
    private typealias FakeWriter = ProfileUpdateCoordinatorGateTests.FakeWriter
    private typealias FakeStore = ProfileShieldedAddressAutoPublisherTests.FakeStore
    private typealias FakeReader = ProfileShieldedAddressStoreTests.FakeReader
    private typealias FakeAuthorizer = ProfileShieldedAddressStoreTests.FakeAuthorizer
    private typealias FakeClock = ProfileShieldedAddressReaderTests.FakeClock

    private let identity = Identifier(repeating: 9, count: 32)
    private let defaultAddress = Data(repeating: 1, count: 43)
    private let manager = NSObject()
    private let suite = "DWProfileUpdateCoordinatorFirstSaveTests.\(UUID().uuidString)"
    private lazy var defaults = UserDefaults(suiteName: suite) ?? UserDefaults()
    private lazy var record = ProfileShieldedAddressPublishRecord(defaults: defaults)
    private let store = FakeStore()
    private let reader = FakeReader()
    private let clock = FakeClock()
    private let writer = FakeWriter()
    private let authorizer = FakeAuthorizer()
    private var hasUsername = true
    private var lines: [String] = []

    private lazy var autoPublisher = ProfileShieldedAddressAutoPublisher(
        store: store, reader: reader, record: record, clock: clock,
        sources: .init(hasRegisteredUsername: { [unowned self] _ in self.hasUsername },
                       isOtherWriteInFlight: { false }),
        log: { [unowned self] in self.lines.append($0) })

    private lazy var coordinator: DWProfileUpdateCoordinator = {
        let coordinator = DWProfileUpdateCoordinator(
            writer: writer, didWrite: {}, authorizer: authorizer,
            host: { [identity] in
                ProfileWriteHost(walletId: Data(repeating: 1, count: 32), network: IdentityShieldedScope.networkKey(.testnet),
                                 candidates: [IdentityShieldedIdentityCandidate(identityId: identity, identityIndex: 0,
                                                                                isRegistered: true, isMain: true)])
            })
        coordinator.firstSaveAddresses = autoPublisher
        return coordinator
    }()

    override func setUp() {
        super.setUp()
        store.scope = scope()
        reader.defaultAddressValue = defaultAddress
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    private func scope(network: Network = .testnet) -> IdentityShieldedScope {
        IdentityShieldedScope(walletId: Data(repeating: 1, count: 32),
                              network: IdentityShieldedScope.networkKey(network),
                              identityId: identity, identityIndex: 0, managerInstance: ObjectIdentifier(manager))
    }

    private func settle() async {
        for _ in 0..<30 { await Task.yield() }
    }

    private func save() async throws {
        let target = ProfileWriteTarget(walletId: Data(repeating: 1, count: 32),
                                        network: IdentityShieldedScope.networkKey(.testnet), identityId: identity)
        guard let slot = coordinator.reserve(.editProfile, target: target) else { return XCTFail("slot held") }
        defer { coordinator.release(slot) }
        try await coordinator.saveFields(displayName: "Alice", publicMessage: nil, avatarUrl: nil, avatarBytes: nil,
                                         reservation: slot)
    }

    private func duplicateProfile() -> PlatformWalletError {
        .consensusRejection(PlatformConsensusError(code: PlatformConsensusCode.duplicateUniqueIndex, kind: .state),
                            "duplicate unique index")
    }

    // MARK: - Create carries the address

    func testTheSaveThatCreatesTheProfileCarriesTheDefaultAddress() async throws {
        try await save()
        XCTAssertEqual(writer.writes.map(\.verb), [.create])
        XCTAssertEqual(writer.writes.first?.update.shieldedAddress, .set(defaultAddress))
        XCTAssertEqual(writer.writes.first?.update.displayName, "Alice")
        XCTAssertTrue(lines.contains("AUTO-PUBLISH firstSave carries=yes"))
    }

    // MARK: - Only on a network proved to hold the field (AC-08)

    func testAnUnsupportedNetworkCarriesNothingUsesNoAttemptAndTheSaveSucceeds() async throws {
        reader.supportValue = false
        try await save()
        assertNoAddress(reason: "unsupported")
        autoPublisher.tick()
        await settle()
        XCTAssertEqual(store.executions, [scope()], "a failed support check used the attempt")
    }

    func testTheHoldersUnconfirmedMarkKeepsTheAddressOutAndUsesNoAttempt() async throws {
        store.scopeState = .unconfirmed(target: .own)
        try await save()
        assertNoAddress(reason: "unconfirmedMark")
        store.scopeState = .idle
        autoPublisher.tick()
        await settle()
        XCTAssertEqual(store.executions, [scope()], "the save used the attempt while the holder's mark stood")
    }

    /// The claim is asked on the line before the write: a mark of either kind, or a write of the scope, that
    /// comes while the support check runs keeps the address out and uses no attempt.
    func testAMarkOrAWriteThatComesDuringTheSupportCheckKeepsTheAddressOut() async throws {
        let cases: [(String, (DWProfileUpdateCoordinatorFirstSaveTests) -> Void)] = [
            ("unconfirmedMark", { $0.store.scopeState = .unconfirmed(target: .own) }),
            ("marked", { $0.record.recordMark($0.scope(), since: $0.record.ticket($0.scope())) }),
            ("anotherWrite", { $0.store.scopeState = .writing(.holder(.publish)) }),
        ]
        for (reason, change) in cases {
            lines.removeAll()
            store.scopeState = .idle
            record.clearAll()
            reader.beforeSupport = { [unowned self] in change(self) }
            try await save()
            XCTAssertEqual(writer.writes.last?.update.shieldedAddress, .keep, reason)
            XCTAssertTrue(lines.contains("AUTO-PUBLISH firstSave carries=no reason=\(reason)"), "\(reason): \(lines)")
            XCTAssertFalse(lines.contains("AUTO-PUBLISH firstSave carries=yes"), reason)
        }
    }

    func testASupportCheckThatProvesNothingCarriesNothing() async throws {
        reader.supportValue = nil
        try await save()
        assertNoAddress(reason: "supportUnknown")
        autoPublisher.tick()
        await settle()
        XCTAssertEqual(store.executions, [scope()])
    }

    func testAScopeChangedDuringTheSupportCheckCarriesNothing() async throws {
        let other = IdentityShieldedScope(walletId: Data(repeating: 2, count: 32),
                                          network: IdentityShieldedScope.networkKey(.testnet), identityId: identity,
                                          identityIndex: 0, managerInstance: ObjectIdentifier(manager))
        reader.beforeSupport = { [unowned self] in self.store.scope = other }
        try await save()
        assertNoAddress(reason: "scopeChanged")
    }

    func testACarryingSaveUsesTheAttemptAndLeavesItsReadBackToTheAutoPublisher() async throws {
        try await save()
        autoPublisher.tick()
        await settle()
        XCTAssertTrue(store.executions.isEmpty, "the save was the session's write")
        XCTAssertEqual(reader.reads, [scope()], "the read back waited instead of following the write")
        XCTAssertTrue(clock.sleeps.allSatisfy { $0 >= 60 }, "a re-read was scheduled sooner than 60 s")
    }

    func testACarryingSaveWithAnUnknownOutcomeIsReadBackAtOnceAndKeepsTheAttemptUsed() async {
        writer.errors = [FakeFailure()]
        do { try await save() } catch {}
        autoPublisher.tick()
        await settle()
        XCTAssertTrue(store.executions.isEmpty)
        XCTAssertEqual(reader.reads, [scope()])
    }

    func testACarryingSaveRefusedForCertainUsesTheAttemptWithNoReadBackMarkOrMessage() async {
        let refusals: [(UInt32, String)] = [
            (PlatformConsensusCode.identityInsufficientBalance, "credits"),
            (PlatformConsensusCode.documentNotFound, "other"),
        ]
        for (code, kind) in refusals {
            let publisher = ProfileShieldedAddressAutoPublisher(
                store: store, reader: reader, record: record, clock: clock,
                sources: .init(hasRegisteredUsername: { _ in true }, isOtherWriteInFlight: { false }),
                log: { [unowned self] in self.lines.append($0) })
            coordinator.firstSaveAddresses = publisher
            writer.errors = [PlatformWalletError.consensusRejection(PlatformConsensusError(code: code, kind: .state),
                                                                    "refused")]
            do { try await save() } catch {}
            publisher.tick()
            await settle()
            XCTAssertTrue(store.executions.isEmpty, kind)
            XCTAssertTrue(reader.reads.isEmpty, "\(kind): a certain refusal was read back")
            XCTAssertFalse(record.isMarked(scope()), kind)
            XCTAssertFalse(publisher.isCreditsMessagePending, kind)
            XCTAssertTrue(lines.contains("AUTO-PUBLISH firstSave refused kind=\(kind)"), "\(lines)")
        }
    }

    func testACarryingSaveThatFailedBeforeSigningGivesTheAttemptBack() async {
        writer.errors = [DWProfileUpdateCoordinator.CoordinatorError.noWallet]
        do { try await save() } catch {}
        XCTAssertTrue(lines.contains("AUTO-PUBLISH firstSave carries=no reason=notSent"), "\(lines)")
        autoPublisher.tick()
        await settle()
        XCTAssertEqual(store.executions, [scope()], "nothing was signed, so the attempt is not used")
    }

    // MARK: - Update and the flip keep the address

    func testAnUpdateKeepsTheAddressAndUsesNoAttempt() async throws {
        writer.cachedProfile = true
        try await save()
        XCTAssertEqual(writer.writes.map(\.verb), [.update])
        XCTAssertEqual(writer.writes.first?.update.shieldedAddress, .keep)
        autoPublisher.tick()
        await settle()
        XCTAssertEqual(store.executions, [scope()])
    }

    func testACreateThatFlipsToUpdateDropsTheAddressAndGivesTheAttemptBack() async throws {
        writer.errors = [duplicateProfile()]
        try await save()
        XCTAssertEqual(writer.writes.map(\.verb), [.create, .update])
        XCTAssertEqual(writer.writes.map(\.update.shieldedAddress), [.set(defaultAddress), .keep])
        XCTAssertTrue(lines.contains("AUTO-PUBLISH firstSave carries=no reason=profileExists"))
        autoPublisher.tick()
        await settle()
        XCTAssertEqual(store.executions, [scope()], "the attempt was given back")
    }

    // MARK: - No address when the automatic publish may not publish

    func testNoAddressOnDevnet() async throws {
        store.scope = scope(network: .devnet)
        try await save()
        assertNoAddress(reason: "networkNotAllowed")
    }

    func testNoAddressWithoutTheSessionsScopeForTheIdentity() async throws {
        store.scope = nil
        try await save()
        assertNoAddress(reason: "noScope")
    }

    func testNoAddressWithTheMark() async throws {
        record.recordMark(scope())
        try await save()
        assertNoAddress(reason: "marked")
    }

    func testNoAddressWithoutAUsername() async throws {
        hasUsername = false
        try await save()
        assertNoAddress(reason: "noUsername")
    }

    func testNoAddressWhenIdentityShieldedIsNotReady() async throws {
        reader.defaultAddressValue = nil
        try await save()
        assertNoAddress(reason: "notReady")
    }

    func testNoAddressOnceTheAttemptIsUsed() async throws {
        store.outcomes = [.refused]
        autoPublisher.tick()
        await settle()
        try await save()
        assertNoAddress(reason: "attemptUsed")
    }

    private func assertNoAddress(reason: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(writer.writes.map(\.verb), [.create], file: file, line: line)
        XCTAssertEqual(writer.writes.first?.update.shieldedAddress, .keep, file: file, line: line)
        XCTAssertTrue(lines.contains("AUTO-PUBLISH firstSave carries=no reason=\(reason)"), "\(lines)",
                      file: file, line: line)
    }

    // MARK: - A save pending from its gate

    func testASavePendingFromTheGateEndsWithItsWrite() async throws {
        coordinator.beginSavePending()
        XCTAssertTrue(coordinator.savePending)
        try await coordinator.updateProfile(displayName: "Alice", publicMessage: nil, avatarUrl: nil, avatarBytes: nil)
        XCTAssertFalse(coordinator.savePending)
    }

    func testASavePendingEndsWhenItsWriteFails() async {
        writer.cachedProfile = true
        writer.errors = [FakeFailure()]
        coordinator.beginSavePending()
        do {
            try await coordinator.updateProfile(displayName: "Alice", publicMessage: nil, avatarUrl: nil,
                                                avatarBytes: nil)
        } catch {}
        XCTAssertFalse(coordinator.savePending)
    }

    func testACancelledPINEndsTheSavePendingAndWritesNothing() async throws {
        authorizer.error = DWIdentityAuthorizer.AuthError.cancelled
        coordinator.beginSavePending()
        do {
            try await coordinator.updateProfile(displayName: "Alice", publicMessage: nil, avatarUrl: nil,
                                                avatarBytes: nil)
        } catch {}
        XCTAssertFalse(coordinator.savePending)
        XCTAssertTrue(writer.writes.isEmpty)
        autoPublisher.tick()
        await settle()
        XCTAssertEqual(store.executions, [scope()], "the attempt is untouched")
    }

    func testASaveWithoutTheGateIsPendingFromItsStartToItsEnd() async throws {
        var pendingAtPIN = false
        authorizer.duringPrompt = { [unowned self] in pendingAtPIN = self.coordinator.savePending }
        try await coordinator.updateProfile(displayName: "Alice", publicMessage: nil, avatarUrl: nil, avatarBytes: nil)
        XCTAssertTrue(pendingAtPIN, "a retried save's PIN left room for an automatic write")
        XCTAssertFalse(coordinator.savePending)
    }

    func testAnEndedSavePendingCanBeEndedByTheGateToo() {
        coordinator.beginSavePending()
        coordinator.endSavePending()
        XCTAssertFalse(coordinator.savePending)
    }

    private struct FakeFailure: Error {}
}
