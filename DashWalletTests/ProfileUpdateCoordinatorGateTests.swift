@testable import dashpay
import SwiftDashSDK
import XCTest

@MainActor
final class ProfileUpdateCoordinatorGateTests: XCTestCase {
    /// Records every SDK write; the first write can be held until released, and a write can fail with a set
    /// error.
    @MainActor
    final class FakeWriter: DWProfileDocumentWriting {
        enum Verb: Equatable { case create, update }

        struct Write {
            let verb: Verb
            let update: DashPayProfileUpdate
            let identityId: Identifier
        }

        var cachedProfile = false
        var errors: [Error] = []
        var holdWrites = false

        private(set) var writes: [Write] = []
        private var held: [CheckedContinuation<Void, Never>] = []

        var heldCount: Int { held.count }

        func cachedProfileExists(identityId: Identifier) -> Bool { cachedProfile }

        func create(identityId: Identifier, update: DashPayProfileUpdate) async throws -> DashPayProfile {
            try await record(.create, update, identityId)
        }

        func update(identityId: Identifier, update: DashPayProfileUpdate) async throws -> DashPayProfile {
            try await record(.update, update, identityId)
        }

        func release() {
            let waiting = held
            held = []
            waiting.forEach { $0.resume() }
        }

        private func record(_ verb: Verb, _ update: DashPayProfileUpdate,
                            _ identityId: Identifier) async throws -> DashPayProfile {
            writes.append(Write(verb: verb, update: update, identityId: identityId))
            // Only the first write waits, so a second one the gate wrongly admits ends and is seen.
            if holdWrites && held.isEmpty {
                await withCheckedContinuation { held.append($0) }
            }
            if !errors.isEmpty { throw errors.removeFirst() }
            return DashPayProfile(displayName: update.displayName)
        }
    }

    private let identity = Identifier(repeating: 9, count: 32)
    private let address = Data(repeating: 4, count: 43)

    private func coordinator(_ writer: FakeWriter) -> DWProfileUpdateCoordinator {
        DWProfileUpdateCoordinator(writer: writer, didWrite: {})
    }

    private func settle() async {
        for _ in 0..<20 { await Task.yield() }
    }

    private func rejection(_ code: UInt32) -> PlatformWalletError {
        .consensusRejection(PlatformConsensusError(code: code, kind: .state), "reworded by Platform")
    }

    // MARK: - One write at a time (OD-34, AC-12)

    func testAnEditProfileSaveIsRefusedBeforeTheSDKWhileAShieldedWriteRuns() async throws {
        let writer = FakeWriter()
        writer.holdWrites = true
        let sut = coordinator(writer)
        let shielded = Task {
            try await sut.writeShieldedAddress(.set(self.address), identityId: self.identity, profileExists: true)
        }
        await settle()
        XCTAssertTrue(sut.isWriting)

        do {
            try await sut.saveFields(displayName: "Alice", publicMessage: nil, avatarUrl: nil, avatarBytes: nil,
                                     identityId: identity)
            XCTFail("a second write was admitted")
        } catch DWProfileUpdateCoordinator.CoordinatorError.writeInFlight {}
        XCTAssertEqual(writer.writes.count, 1)

        writer.release()
        _ = try await shielded.value
        XCTAssertFalse(sut.isWriting)
    }

    func testAShieldedWriteIsRefusedBeforeTheSDKWhileAnEditProfileSaveRuns() async throws {
        let writer = FakeWriter()
        writer.holdWrites = true
        let sut = coordinator(writer)
        let save = Task {
            try await sut.saveFields(displayName: "Alice", publicMessage: nil, avatarUrl: nil, avatarBytes: nil,
                                     identityId: self.identity)
        }
        await settle()

        do {
            try await sut.writeShieldedAddress(.remove, identityId: identity, profileExists: true)
            XCTFail("a second write was admitted")
        } catch DWProfileUpdateCoordinator.CoordinatorError.writeInFlight {}
        XCTAssertEqual(writer.writes.count, 1)

        writer.release()
        _ = try await save.value
    }

    func testASecondShieldedWriteIsRefusedWhileTheFirstRuns() async throws {
        let writer = FakeWriter()
        writer.holdWrites = true
        let sut = coordinator(writer)
        let first = Task {
            try await sut.writeShieldedAddress(.set(self.address), identityId: self.identity, profileExists: true)
        }
        await settle()

        do {
            try await sut.writeShieldedAddress(.set(address), identityId: identity, profileExists: true)
            XCTFail("a second write was admitted")
        } catch DWProfileUpdateCoordinator.CoordinatorError.writeInFlight {}
        XCTAssertEqual(writer.writes.count, 1)
        writer.release()
        _ = try await first.value
    }

    func testTheGateOpensAgainAfterAFailedWrite() async throws {
        let writer = FakeWriter()
        writer.errors = [PlatformWalletError.unknown("lost")]
        let sut = coordinator(writer)
        do {
            try await sut.writeShieldedAddress(.remove, identityId: identity, profileExists: true)
            XCTFail("the error was swallowed")
        } catch {}
        XCTAssertFalse(sut.isWriting)
        try await sut.writeShieldedAddress(.remove, identityId: identity, profileExists: true)
        XCTAssertEqual(writer.writes.count, 2)
    }

    // MARK: - The Edit Profile save in flight (AC-11)

    private typealias FakeAuthorizer = ProfileShieldedAddressStoreTests.FakeAuthorizer

    private func editProfileCoordinator(_ writer: FakeWriter,
                                        authorizer: FakeAuthorizer) -> DWProfileUpdateCoordinator {
        let identity = identity
        return DWProfileUpdateCoordinator(writer: writer, didWrite: {}, authorizer: authorizer, candidates: {
            [IdentityShieldedIdentityCandidate(identityId: identity, identityIndex: 0, isRegistered: true,
                                               isMain: true)]
        })
    }

    private func save(_ sut: DWProfileUpdateCoordinator) async throws {
        try await sut.updateProfile(displayName: "Alice", publicMessage: nil, avatarUrl: nil, avatarBytes: nil)
    }

    func testASuccessfulSaveIsPublishedForItsIdentityFromThePINToItsEnd() async throws {
        let writer = FakeWriter()
        writer.holdWrites = true
        let authorizer = FakeAuthorizer()
        let sut = editProfileCoordinator(writer, authorizer: authorizer)
        var duringPrompt: [Identifier]?
        authorizer.duringPrompt = { duringPrompt = sut.editProfileSaves }
        XCTAssertEqual(sut.editProfileSaves, [])

        let running = Task { try await self.save(sut) }
        while writer.heldCount == 0 { await Task.yield() }
        XCTAssertEqual(duringPrompt, [identity], "the PIN of a save was not published as the save")
        XCTAssertEqual(sut.editProfileSaves, [identity])

        writer.release()
        try await running.value
        XCTAssertEqual(sut.editProfileSaves, [])
    }

    func testASaveCancelledAtThePINEndsItsSignal() async {
        let authorizer = FakeAuthorizer()
        authorizer.error = DWIdentityAuthorizer.AuthError.cancelled
        let sut = editProfileCoordinator(FakeWriter(), authorizer: authorizer)
        var duringPrompt: [Identifier]?
        authorizer.duringPrompt = { duringPrompt = sut.editProfileSaves }
        do {
            try await save(sut)
            XCTFail("a cancelled PIN saved")
        } catch DWProfileUpdateCoordinator.CoordinatorError.authCancelled {} catch {
            XCTFail("unexpected \(error)")
        }
        XCTAssertEqual(duringPrompt, [identity])
        XCTAssertEqual(sut.editProfileSaves, [])
    }

    func testAFailedSaveEndsItsSignal() async {
        let writer = FakeWriter()
        writer.holdWrites = true
        writer.errors = [PlatformWalletError.unknown("lost")]
        let sut = editProfileCoordinator(writer, authorizer: FakeAuthorizer())
        let running = Task { try await self.save(sut) }
        while writer.heldCount == 0 { await Task.yield() }
        XCTAssertEqual(sut.editProfileSaves, [identity])
        writer.release()
        do {
            try await running.value
            XCTFail("the error was swallowed")
        } catch {}
        XCTAssertEqual(writer.writes.count, 1)
        XCTAssertEqual(sut.editProfileSaves, [])
    }

    func testASaveRefusedWhileAShieldedWriteRunsEndsItsSignalAndTheShieldedWriteIsNoSave() async throws {
        let writer = FakeWriter()
        writer.holdWrites = true
        let authorizer = FakeAuthorizer()
        let sut = editProfileCoordinator(writer, authorizer: authorizer)
        let shielded = Task {
            try await sut.writeShieldedAddress(.set(self.address), identityId: self.identity, profileExists: true)
        }
        await settle()
        XCTAssertEqual(sut.editProfileSaves, [], "a shielded write was published as an Edit Profile save")

        var duringPrompt: [Identifier]?
        authorizer.duringPrompt = { duringPrompt = sut.editProfileSaves }
        do {
            try await save(sut)
            XCTFail("a second write was admitted")
        } catch DWProfileUpdateCoordinator.CoordinatorError.writeInFlight {}
        XCTAssertEqual(duringPrompt, [identity])
        XCTAssertEqual(sut.editProfileSaves, [])

        writer.release()
        _ = try await shielded.value
        XCTAssertEqual(sut.editProfileSaves, [])
    }

    // MARK: - What each write carries (AC-11, AC-02)

    func testAnEditProfileSaveKeepsEveryPaymentAddress() async throws {
        for cached in [false, true] {
            let writer = FakeWriter()
            writer.cachedProfile = cached
            try await coordinator(writer).saveFields(displayName: "Alice", publicMessage: "", avatarUrl: nil,
                                                     avatarBytes: nil, identityId: identity)
            let update = try XCTUnwrap(writer.writes.first?.update)
            XCTAssertEqual(update.shieldedAddress, .keep)
            XCTAssertEqual(update.corePaymentAddress, .keep)
            XCTAssertEqual(update.platformPaymentAddress, .keep)
            XCTAssertEqual(update.displayName, "Alice")
            XCTAssertNil(update.publicMessage)
            // The first save, which creates the profile, keeps it too.
            XCTAssertEqual(writer.writes.first?.verb, cached ? FakeWriter.Verb.update : FakeWriter.Verb.create)
        }
    }

    func testAShieldedWriteSetsOnlyTheShieldedAddress() async throws {
        let writer = FakeWriter()
        try await coordinator(writer).writeShieldedAddress(.set(address), identityId: identity, profileExists: true)
        let update = try XCTUnwrap(writer.writes.first?.update)
        XCTAssertEqual(update.shieldedAddress, .set(address))
        XCTAssertEqual(update.corePaymentAddress, .keep)
        XCTAssertEqual(update.platformPaymentAddress, .keep)
        XCTAssertNil(update.displayName)
        XCTAssertNil(update.publicMessage)
        XCTAssertNil(update.avatarUrl)
        XCTAssertNil(update.avatarBytes)
    }

    func testAShieldedWriteTakesItsVerbFromTheFreshReadNotTheCache() async throws {
        let writer = FakeWriter()
        writer.cachedProfile = true
        let sut = coordinator(writer)
        try await sut.writeShieldedAddress(.set(address), identityId: identity, profileExists: false)
        writer.cachedProfile = false
        try await sut.writeShieldedAddress(.remove, identityId: identity, profileExists: true)
        XCTAssertEqual(writer.writes.map { $0.verb }, [.create, .update])
    }

    // MARK: - No verb flip on the shielded path (ADR-0003)

    func testAShieldedCreateRefusedForAnExistingProfileIsNotRetriedAsAnUpdate() async {
        let writer = FakeWriter()
        writer.errors = [rejection(PlatformConsensusCode.duplicateUniqueIndex)]
        do {
            try await coordinator(writer).writeShieldedAddress(.set(address), identityId: identity,
                                                               profileExists: false)
            XCTFail("the refusal was swallowed")
        } catch {
            XCTAssertEqual(PlatformRefusal.of(error), .duplicateUniqueIndex)
        }
        XCTAssertEqual(writer.writes.map { $0.verb }, [.create])
    }

    func testAShieldedUpdateOfAMissingProfileIsNotRetriedAsACreate() async {
        let writer = FakeWriter()
        writer.errors = [rejection(PlatformConsensusCode.documentNotFound)]
        do {
            try await coordinator(writer).writeShieldedAddress(.remove, identityId: identity, profileExists: true)
            XCTFail("the refusal was swallowed")
        } catch {
            XCTAssertEqual(PlatformRefusal.of(error), .documentNotFound)
        }
        XCTAssertEqual(writer.writes.map { $0.verb }, [.update])
    }

    func testAnEditProfileSaveStillFlipsTheVerbOnTheWrongVerbRefusal() async throws {
        let writer = FakeWriter()
        writer.errors = [rejection(PlatformConsensusCode.duplicateUniqueIndex)]
        try await coordinator(writer).saveFields(displayName: "Alice", publicMessage: nil, avatarUrl: nil,
                                                 avatarBytes: nil, identityId: identity)
        XCTAssertEqual(writer.writes.map { $0.verb }, [.create, .update])
    }
}
