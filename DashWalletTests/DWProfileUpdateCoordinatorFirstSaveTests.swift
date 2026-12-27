//
//  DWProfileUpdateCoordinatorFirstSaveTests.swift
//  DashWalletTests
//
//  No profile write the holder starts includes the shielded address: Edit
//  Profile's save, the first one that creates the profile included, writes only
//  the holder's own fields; only the automatic publish writes the address. A
//  save that passed its gate is pending until its write ends or its PIN is
//  cancelled.
//

@testable import dashpay
import SwiftDashSDK
import XCTest

@MainActor
final class DWProfileUpdateCoordinatorFirstSaveTests: XCTestCase {
    private typealias FakeWriter = ProfileUpdateCoordinatorGateTests.FakeWriter
    private typealias FakeAuthorizer = ProfileShieldedAddressStoreTests.FakeAuthorizer

    private let identity = Identifier(repeating: 9, count: 32)
    private let walletId = Data(repeating: 1, count: 32)
    private let writer = FakeWriter()
    private let authorizer = FakeAuthorizer()

    private lazy var coordinator = DWProfileUpdateCoordinator(
        writer: writer, didWrite: {}, authorizer: authorizer,
        host: { [identity, walletId] in
            ProfileWriteHost(walletId: walletId, network: IdentityShieldedScope.networkKey(.testnet),
                             candidates: [IdentityShieldedIdentityCandidate(identityId: identity, identityIndex: 0,
                                                                            isRegistered: true, isMain: true)])
        })

    private func save() async throws {
        let target = ProfileWriteTarget(walletId: walletId, network: IdentityShieldedScope.networkKey(.testnet),
                                        identityId: identity)
        guard let slot = coordinator.reserve(.editProfile, target: target) else { return XCTFail("slot held") }
        defer { coordinator.release(slot) }
        try await coordinator.saveFields(displayName: "Alice", publicMessage: nil, avatarUrl: nil, avatarBytes: nil,
                                         reservation: slot)
    }

    private func assertNoShieldedAddress(_ verbs: [ProfileUpdateCoordinatorGateTests.FakeWriter.Verb],
                                         file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(writer.writes.map(\.verb), verbs, file: file, line: line)
        for write in writer.writes {
            XCTAssertEqual(write.update.shieldedAddress, .keep, "a holder's save wrote the shielded address",
                           file: file, line: line)
            XCTAssertEqual(write.update.displayName, "Alice", file: file, line: line)
        }
    }

    // MARK: - No holder's save writes the shielded address

    func testTheSaveThatCreatesTheProfileWritesOnlyTheHoldersFields() async throws {
        try await save()
        assertNoShieldedAddress([.create])
    }

    func testASaveThatUpdatesTheProfileWritesOnlyTheHoldersFields() async throws {
        writer.cachedProfile = true
        try await save()
        assertNoShieldedAddress([.update])
    }

    func testACreateThatFlipsToUpdateWritesOnlyTheHoldersFieldsBothTimes() async throws {
        writer.errors = [PlatformWalletError.consensusRejection(
            PlatformConsensusError(code: PlatformConsensusCode.duplicateUniqueIndex, kind: .state),
            "duplicate unique index")]
        try await save()
        assertNoShieldedAddress([.create, .update])
    }

    func testTheSaveBehindThePINWritesOnlyTheHoldersFields() async throws {
        // Edit Profile's path: the bridge calls `updateProfile`, which asks the PIN and then saves.
        try await coordinator.updateProfile(displayName: "Alice", publicMessage: nil, avatarUrl: nil, avatarBytes: nil)
        assertNoShieldedAddress([.create])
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
