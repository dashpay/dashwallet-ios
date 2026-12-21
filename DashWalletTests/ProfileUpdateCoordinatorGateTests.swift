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

        func create(target: ProfileWriteTarget, update: DashPayProfileUpdate) async throws -> DashPayProfile {
            try await record(.create, update, target.identityId)
        }

        func update(target: ProfileWriteTarget, update: DashPayProfileUpdate) async throws -> DashPayProfile {
            try await record(.update, update, target.identityId)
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
    private let walletId = Data(repeating: 7, count: 32)

    private var target: ProfileWriteTarget {
        ProfileWriteTarget(walletId: walletId, network: "1", identityId: identity)
    }

    /// The host as a test sets it: by default it runs `target` with `identity` as the active identity.
    private var hostNow: ProfileWriteHost?

    private func runningHost() -> ProfileWriteHost {
        ProfileWriteHost(walletId: walletId, network: "1", candidates: [
            IdentityShieldedIdentityCandidate(identityId: identity, identityIndex: 0, isRegistered: true, isMain: true),
        ])
    }

    private func coordinator(_ writer: FakeWriter,
                             authorizer: FakeAuthorizer? = nil) -> DWProfileUpdateCoordinator {
        DWProfileUpdateCoordinator(writer: writer, didWrite: {}, authorizer: authorizer ?? FakeAuthorizer(),
                                   host: { [unowned self] in self.hostNow ?? self.runningHost() })
    }

    /// A shielded write holding the slot, as the store makes it.
    private func shielded(_ sut: DWProfileUpdateCoordinator, _ address: DashPayPaymentAddressUpdate,
                          profileExists: Bool) async throws {
        let slot = try XCTUnwrap(sut.reserveShieldedAddressWrite(target: target))
        defer { sut.release(slot) }
        try await sut.writeShieldedAddress(address, reservation: slot, profileExists: profileExists)
    }

    /// Edit Profile's fields under a slot of their own, as `updateProfile` holds it after the PIN.
    private func fields(_ sut: DWProfileUpdateCoordinator, displayName: String = "Alice",
                        publicMessage: String? = nil) async throws {
        let slot = try XCTUnwrap(sut.reserve(.editProfile, target: target))
        defer { sut.release(slot) }
        try await sut.saveFields(displayName: displayName, publicMessage: publicMessage, avatarUrl: nil,
                                 avatarBytes: nil, reservation: slot)
    }

    private func settle() async {
        for _ in 0..<20 { await Task.yield() }
    }

    private func rejection(_ code: UInt32) -> PlatformWalletError {
        .consensusRejection(PlatformConsensusError(code: code, kind: .state), "reworded by Platform")
    }

    // MARK: - One write slot (OD-34, AC-12)

    func testWhileAShieldedChangeHoldsTheSlotEditProfileIsRefusedAtItsSaveAndAtItsWrite() async throws {
        let writer = FakeWriter()
        writer.holdWrites = true
        let sut = coordinator(writer)
        let running = Task { try await self.shielded(sut, .set(self.address), profileExists: true) }
        await settle()
        XCTAssertTrue(sut.isWriting)

        do {
            try await save(sut)
            XCTFail("a second write was admitted")
        } catch DWProfileUpdateCoordinator.CoordinatorError.writeInFlight {}
        XCTAssertEqual(writer.writes.count, 1)
        XCTAssertEqual(sut.editProfileSaves, [], "a refused save was published as a save")

        writer.release()
        try await running.value
        XCTAssertFalse(sut.isWriting)
    }

    func testWhileAnEditProfileSaveRunsAShieldedChangeGetsNoSlotFromItsStartToItsEnd() async throws {
        let writer = FakeWriter()
        writer.holdWrites = true
        let authorizer = FakeAuthorizer()
        let sut = coordinator(writer, authorizer: authorizer)
        var slotDuringPIN: ProfileWriteReservation?
        authorizer.duringPrompt = { [unowned self] in slotDuringPIN = sut.reserveShieldedAddressWrite(target: self.target) }
        let running = Task { try await self.save(sut) }
        // From the call on: before the 500 ms yield and the PIN.
        await Task.yield()
        XCTAssertTrue(sut.isWriting, "the save did not hold the slot from its start")
        XCTAssertEqual(sut.editProfileSaves, [identity])
        while writer.heldCount == 0 { await Task.yield() }
        XCTAssertNil(slotDuringPIN, "a shielded change got the slot during the save's PIN")
        XCTAssertNil(sut.reserveShieldedAddressWrite(target: target))
        writer.release()
        try await running.value
        XCTAssertFalse(sut.isWriting)
        XCTAssertEqual(sut.editProfileSaves, [])
    }

    func testEveryPairOfKindsGetsOneSlot() {
        for first in [ProfileWriteKind.editProfile, .shieldedAddress] {
            for second in [ProfileWriteKind.editProfile, .shieldedAddress] {
                let sut = coordinator(FakeWriter())
                guard let taken = sut.reserve(first, target: target) else { return XCTFail("\(first) got no slot") }
                XCTAssertNil(sut.reserve(second, target: target), "\(first) then \(second)")
                sut.release(taken)
                XCTAssertNotNil(sut.reserve(second, target: target))
            }
        }
    }

    func testAStaleReservationNeitherWritesNorFreesTheSlot() async throws {
        let writer = FakeWriter()
        let sut = coordinator(writer)
        let stale = try XCTUnwrap(sut.reserveShieldedAddressWrite(target: target))
        sut.release(stale)
        let current = try XCTUnwrap(sut.reserve(.editProfile, target: target))
        do {
            try await sut.writeShieldedAddress(.remove, reservation: stale, profileExists: true)
            XCTFail("a write without the slot was admitted")
        } catch DWProfileUpdateCoordinator.CoordinatorError.writeInFlight {}
        sut.release(stale)
        XCTAssertEqual(sut.reservation, current)
        XCTAssertTrue(writer.writes.isEmpty)
    }

    func testTheSlotIsFreeAgainAfterAFailedWrite() async throws {
        let writer = FakeWriter()
        writer.errors = [PlatformWalletError.unknown("lost")]
        let sut = coordinator(writer)
        do {
            try await shielded(sut, .remove, profileExists: true)
            XCTFail("the error was swallowed")
        } catch {}
        XCTAssertFalse(sut.isWriting)
        try await shielded(sut, .remove, profileExists: true)
        XCTAssertEqual(writer.writes.count, 2)
    }

    // MARK: - The host runs what was confirmed (AC-08, AC-09)

    func testTheCheckPassesOnlyForTheHostsWalletNetworkAndActiveIdentity() throws {
        let other = Data(repeating: 1, count: 32)
        XCTAssertNoThrow(try DWProfileUpdateCoordinator.check(target, host: runningHost()))
        let changed: [ProfileWriteHost] = [
            ProfileWriteHost(walletId: other, network: "1", candidates: runningHost().candidates),
            ProfileWriteHost(walletId: walletId, network: "0", candidates: runningHost().candidates),
            ProfileWriteHost(walletId: walletId, network: "1", candidates: [
                IdentityShieldedIdentityCandidate(identityId: identity, identityIndex: 0, isRegistered: true,
                                                  isMain: false),
                IdentityShieldedIdentityCandidate(identityId: other, identityIndex: 1, isRegistered: true,
                                                  isMain: true),
            ]),
            ProfileWriteHost(walletId: walletId, network: "1", candidates: nil),
        ]
        for host in changed {
            XCTAssertThrowsError(try DWProfileUpdateCoordinator.check(target, host: host)) {
                guard case DWProfileUpdateCoordinator.CoordinatorError.targetChanged = $0 else {
                    return XCTFail("\($0)")
                }
            }
        }
        for host in [ProfileWriteHost(walletId: nil, network: "1", candidates: nil),
                     ProfileWriteHost(walletId: walletId, network: nil, candidates: nil)] {
            XCTAssertThrowsError(try DWProfileUpdateCoordinator.check(target, host: host)) {
                guard case DWProfileUpdateCoordinator.CoordinatorError.noWallet = $0 else { return XCTFail("\($0)") }
            }
        }
    }

    func testAHostThatChangedSinceTheConfirmationWritesNothingOnEitherPath() async throws {
        let other = Data(repeating: 1, count: 32)
        for host in [ProfileWriteHost(walletId: other, network: "1", candidates: runningHost().candidates),
                     ProfileWriteHost(walletId: nil, network: nil, candidates: nil)] {
            let writer = FakeWriter()
            let sut = coordinator(writer)
            hostNow = host
            do {
                try await shielded(sut, .set(address), profileExists: true)
                XCTFail("a shielded write signed for another host")
            } catch let error as DWProfileUpdateCoordinator.CoordinatorError {
                XCTAssertTrue(error.nothingWasSigned)
            }
            do {
                try await fields(sut)
                XCTFail("an Edit Profile save signed for another host")
            } catch let error as DWProfileUpdateCoordinator.CoordinatorError {
                XCTAssertTrue(error.nothingWasSigned)
            }
            XCTAssertTrue(writer.writes.isEmpty)
            XCTAssertFalse(sut.isWriting)
            hostNow = nil
        }
    }

    func testASaveWhoseHostChangedDuringThePINWritesNothing() async {
        let writer = FakeWriter()
        let authorizer = FakeAuthorizer()
        let sut = coordinator(writer, authorizer: authorizer)
        authorizer.duringPrompt = { [unowned self] in
            self.hostNow = ProfileWriteHost(walletId: Data(repeating: 1, count: 32), network: "1",
                                            candidates: self.runningHost().candidates)
        }
        do {
            try await save(sut)
            XCTFail("the save wrote for another wallet")
        } catch DWProfileUpdateCoordinator.CoordinatorError.targetChanged {} catch {
            XCTFail("unexpected \(error)")
        }
        XCTAssertTrue(writer.writes.isEmpty)
        XCTAssertFalse(sut.isWriting)
    }

    // MARK: - The Edit Profile save in flight (AC-11)

    typealias FakeAuthorizer = ProfileShieldedAddressStoreTests.FakeAuthorizer

    private func editProfileCoordinator(_ writer: FakeWriter,
                                        authorizer: FakeAuthorizer) -> DWProfileUpdateCoordinator {
        coordinator(writer, authorizer: authorizer)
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

    func testASaveRefusedWhileAShieldedWriteRunsAsksNoPINAndTheShieldedWriteIsNoSave() async throws {
        let writer = FakeWriter()
        writer.holdWrites = true
        let authorizer = FakeAuthorizer()
        let sut = editProfileCoordinator(writer, authorizer: authorizer)
        let running = Task { try await self.shielded(sut, .set(self.address), profileExists: true) }
        await settle()
        XCTAssertEqual(sut.editProfileSaves, [], "a shielded write was published as an Edit Profile save")

        var asked = false
        authorizer.duringPrompt = { asked = true }
        do {
            try await save(sut)
            XCTFail("a second write was admitted")
        } catch DWProfileUpdateCoordinator.CoordinatorError.writeInFlight {}
        XCTAssertFalse(asked, "a refused save asked the PIN")
        XCTAssertEqual(sut.editProfileSaves, [])

        writer.release()
        try await running.value
        XCTAssertEqual(sut.editProfileSaves, [])
    }

    func testWithoutAnActiveIdentityTheSaveTakesNoSlot() async {
        let writer = FakeWriter()
        let sut = coordinator(writer)
        hostNow = ProfileWriteHost(walletId: walletId, network: "1", candidates: [])
        do {
            try await save(sut)
            XCTFail("a save without an active identity ran")
        } catch DWProfileUpdateCoordinator.CoordinatorError.noIdentity {} catch {
            XCTFail("unexpected \(error)")
        }
        XCTAssertFalse(sut.isWriting)
        XCTAssertTrue(writer.writes.isEmpty)
    }

    func testEveryEndOfASaveFreesTheSlot() async {
        // A cancelled PIN, a failed PIN, a write error and a success each leave the slot free.
        let outcomes: [(auth: Error?, write: Error?)] = [
            (DWIdentityAuthorizer.AuthError.cancelled, nil),
            (PlatformWalletError.unknown("biometry"), nil),
            (nil, PlatformWalletError.unknown("lost")),
            (nil, nil),
        ]
        for outcome in outcomes {
            let writer = FakeWriter()
            if let error = outcome.write { writer.errors = [error] }
            let authorizer = FakeAuthorizer()
            authorizer.error = outcome.auth
            let sut = coordinator(writer, authorizer: authorizer)
            _ = try? await save(sut)
            XCTAssertFalse(sut.isWriting, "\(outcome)")
            XCTAssertEqual(sut.editProfileSaves, [])
        }
    }

    // MARK: - What each write carries (AC-11, AC-02)

    func testAnEditProfileSaveKeepsEveryPaymentAddress() async throws {
        for cached in [false, true] {
            let writer = FakeWriter()
            writer.cachedProfile = cached
            try await fields(coordinator(writer), publicMessage: "")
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
        try await shielded(coordinator(writer), .set(address), profileExists: true)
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
        try await shielded(sut, .set(address), profileExists: false)
        writer.cachedProfile = false
        try await shielded(sut, .remove, profileExists: true)
        XCTAssertEqual(writer.writes.map { $0.verb }, [.create, .update])
    }

    // MARK: - No verb flip on the shielded path (ADR-0003)

    func testAShieldedCreateRefusedForAnExistingProfileIsNotRetriedAsAnUpdate() async {
        let writer = FakeWriter()
        writer.errors = [rejection(PlatformConsensusCode.duplicateUniqueIndex)]
        do {
            try await shielded(coordinator(writer), .set(address), profileExists: false)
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
            try await shielded(coordinator(writer), .remove, profileExists: true)
            XCTFail("the refusal was swallowed")
        } catch {
            XCTAssertEqual(PlatformRefusal.of(error), .documentNotFound)
        }
        XCTAssertEqual(writer.writes.map { $0.verb }, [.update])
    }

    func testAnEditProfileSaveStillFlipsTheVerbOnTheWrongVerbRefusal() async throws {
        let writer = FakeWriter()
        writer.errors = [rejection(PlatformConsensusCode.duplicateUniqueIndex)]
        try await fields(coordinator(writer))
        XCTAssertEqual(writer.writes.map { $0.verb }, [.create, .update])
    }
}
