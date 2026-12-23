@testable import dashpay
import XCTest

/// Edit Profile's Save takes the one profile write slot before the credit gate; while a profile change holds it
/// the Save is refused and the editor keeps its input (AC-12, OD-34).
@MainActor
final class EditProfileSaveGateTests: XCTestCase {
    typealias FakeAuthorizer = ProfileShieldedAddressStoreTests.FakeAuthorizer
    typealias FakeWriter = ProfileUpdateCoordinatorGateTests.FakeWriter

    private final class Manager {}

    private let manager = Manager()
    private let walletId = Data(repeating: 1, count: 32)
    private let identity = Data(repeating: 5, count: 32)

    private var scope: IdentityShieldedScope {
        IdentityShieldedScope(walletId: walletId, network: "1", identityId: identity, identityIndex: 0,
                              managerInstance: ObjectIdentifier(manager))
    }

    private func reading(_ address: ShieldedAddressReading.Address) -> ShieldedAddressReading {
        ShieldedAddressReading(address: address, profileExists: true, hasOtherFields: true)
    }

    private func coordinator(authorizer: FakeAuthorizer? = nil) -> DWProfileUpdateCoordinator {
        let walletId = walletId, identity = identity
        return DWProfileUpdateCoordinator(writer: FakeWriter(), didWrite: {}, authorizer: authorizer ?? FakeAuthorizer(),
                                          host: {
            ProfileWriteHost(walletId: walletId, network: "1", candidates: [
                IdentityShieldedIdentityCandidate(identityId: identity, identityIndex: 0, isRegistered: true,
                                                  isMain: true),
            ])
        })
    }

    // MARK: - The Save step

    func testASaveIsRefusedBeforeTheCreditGateWhileAShieldedChangeHoldsTheSlot() async throws {
        let sut = coordinator()
        let slot = try XCTUnwrap(sut.reserveShieldedAddressWrite(target: ProfileWriteTarget(scope)))
        var refusals = 0
        var asked = 0
        let step = await EditProfileSaveGate.step(isWriting: { sut.isWriting }, readiness: { .ready },
                                                  refuse: { _ in refusals += 1 },
                                                  creditGate: {
                                                      asked += 1
                                                      return .proceed
                                                  })
        XCTAssertEqual(step, .refused(.writeInFlight))
        XCTAssertEqual(refusals, 1)
        XCTAssertEqual(asked, 0)
        XCTAssertEqual(sut.reservation, slot, "a refused Save took or freed the slot")
    }

    func testASaveAsksTheCreditGateAndTakesNoSlotWhateverItAnswers() async {
        // «Sent, not confirmed» runs no write, so a save is allowed then and keeps the address.
        for answer in [IdentityCreditGate.proceed, .stop, .topUp] {
            let sut = coordinator()
            var refusals = 0
            let step = await EditProfileSaveGate.step(isWriting: { sut.isWriting }, readiness: { .ready },
                                                  refuse: { _ in refusals += 1 },
                                                      creditGate: { answer })
            XCTAssertEqual(step, .credits(answer))
            XCTAssertEqual(refusals, 0)
            XCTAssertFalse(sut.isWriting, "\(answer) left a slot held: a save that never starts would block writes")
        }
    }

    func testAShieldedChangeWhileTheSaveRunsIsRefusedBeforeItsPIN() async {
        let writer = FakeWriter()
        writer.holdWrites = true
        let walletId = walletId, identity = identity
        let sut = DWProfileUpdateCoordinator(writer: writer, didWrite: {}, authorizer: FakeAuthorizer(), host: {
            ProfileWriteHost(walletId: walletId, network: "1", candidates: [
                IdentityShieldedIdentityCandidate(identityId: identity, identityIndex: 0, isRegistered: true,
                                                  isMain: true),
            ])
        })
        let storeAuthorizer = FakeAuthorizer()
        let store = ProfileShieldedAddressStore(reader: ProfileShieldedAddressStoreTests.FakeReader(),
                                                authorizer: storeAuthorizer, writer: sut)
        store.setScope(scope)
        let save = Task { try await sut.updateProfile(displayName: "Alice", publicMessage: nil, avatarUrl: nil,
                                                      avatarBytes: nil) }
        await Task.yield()
        let execution = await store.execute(ProfileShieldedAddressIntent(action: .publish, scope: scope,
                                                                         decided: reading(.none)))
        XCTAssertEqual(execution.outcome, .notSent(.anotherWriteInFlight))
        XCTAssertNil(execution.read)
        XCTAssertEqual(storeAuthorizer.prompts, 0)
        while writer.heldCount == 0 { await Task.yield() }
        writer.release()
        _ = try? await save.value
    }

    func testASaveWithoutAnActiveIdentityIsRefusedBeforeTheCreditGateWithItsReason() async {
        for (readiness, refusal) in [(DWProfileUpdateCoordinator.EditProfileReadiness.identityRegistering,
                                      EditProfileSaveGate.Refusal.identityRegistering),
                                     (.identityNotReady, .identityNotReady)] {
            var refused: [EditProfileSaveGate.Refusal] = []
            var asked = 0
            let step = await EditProfileSaveGate.step(isWriting: { false }, readiness: { readiness },
                                                      refuse: { refused.append($0) },
                                                      creditGate: {
                                                          asked += 1
                                                          return .proceed
                                                      })
            XCTAssertEqual(step, .refused(refusal))
            XCTAssertEqual(refused, [refusal])
            XCTAssertEqual(asked, 0)
        }
    }

    func testASaveIsCheckedAgainAfterTheCreditQuestionBeforeTheEditorCloses() async {
        // The active identity goes away, or a shielded change starts, while the credit question is open.
        for (writing, ready) in [(false, DWProfileUpdateCoordinator.EditProfileReadiness.identityNotReady),
                                 (true, .ready)] {
            var answered = false
            var refused: [EditProfileSaveGate.Refusal] = []
            let step = await EditProfileSaveGate.step(isWriting: { answered && writing },
                                                      readiness: { answered ? ready : .ready },
                                                      refuse: { refused.append($0) },
                                                      creditGate: {
                                                          answered = true
                                                          return .proceed
                                                      })
            let expected: EditProfileSaveGate.Refusal = writing ? .writeInFlight : .identityNotReady
            XCTAssertEqual(step, .refused(expected))
            XCTAssertEqual(refused, [expected])
        }
    }

    func testTheCoordinatorTellsWhyThereIsNoActiveIdentity() {
        XCTAssertEqual(coordinator().editProfileReadiness, .ready)
        let walletId = walletId, identity = identity
        func readiness(_ host: ProfileWriteHost) -> DWProfileUpdateCoordinator.EditProfileReadiness {
            DWProfileUpdateCoordinator(writer: FakeWriter(), didWrite: {}, host: { host }).editProfileReadiness
        }
        XCTAssertEqual(readiness(ProfileWriteHost(walletId: walletId, network: "1", candidates: [
            IdentityShieldedIdentityCandidate(identityId: identity, identityIndex: 0, isRegistered: false, isMain: true),
        ])), .identityRegistering)
        XCTAssertEqual(readiness(ProfileWriteHost(walletId: nil, network: nil, candidates: nil)), .identityNotReady)
        XCTAssertEqual(readiness(ProfileWriteHost(walletId: walletId, network: "1", candidates: [
            IdentityShieldedIdentityCandidate(identityId: identity, identityIndex: 0, isRegistered: true, isMain: false),
        ])), .identityNotReady)
    }

    func testEachRefusalHasItsText() {
        XCTAssertEqual(EditProfileSaveGate.text(for: .identityRegistering),
                       "Your identity is still being registered. Save again when it is ready.")
        XCTAssertEqual(EditProfileSaveGate.text(for: .identityNotReady),
                       "Your identity is not ready yet. Save again in a moment.")
        XCTAssertEqual(EditProfileSaveGate.text(for: .writeInFlight), EditProfileSaveGate.refusalText)
    }

    func testTheRefusalTellsTheHolderToSaveAgainLater() {
        XCTAssertEqual(EditProfileSaveGate.refusalText,
                       "A profile change is being written. Save again when it has finished.")
    }
}
