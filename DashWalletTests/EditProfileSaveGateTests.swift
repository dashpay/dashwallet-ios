@testable import dashpay
import XCTest

/// Edit Profile's Save is refused while a profile change is being written, before the credit gate (AC-12, OD-34).
@MainActor
final class EditProfileSaveGateTests: XCTestCase {
    typealias HeldReader = ShieldedAddressSectionViewModelTests.HeldReader
    typealias FakeAuthorizer = ProfileShieldedAddressStoreTests.FakeAuthorizer
    typealias RecordingWriter = ProfileShieldedAddressStoreTests.RecordingWriter
    typealias FakeWriter = ProfileUpdateCoordinatorGateTests.FakeWriter

    private final class Manager {}

    private let manager = Manager()

    private var scope: IdentityShieldedScope {
        IdentityShieldedScope(walletId: Data(repeating: 1, count: 32), network: "1",
                              identityId: Data(repeating: 5, count: 32), identityIndex: 0,
                              managerInstance: ObjectIdentifier(manager))
    }

    private func reading(_ address: ShieldedAddressReading.Address) -> ShieldedAddressReading {
        ShieldedAddressReading(address: address, profileExists: true, hasOtherFields: true)
    }

    private func settle() async {
        for _ in 0..<30 { await Task.yield() }
    }

    // MARK: - The Save step

    func testASaveIsRefusedBeforeTheCreditGateWhileAProfileChangeIsBeingWritten() async {
        var refusals = 0
        var creditQuestions = 0
        let step = await EditProfileSaveGate.step(isWriting: { true }, refuse: { refusals += 1 }, creditGate: {
            creditQuestions += 1
            return .proceed
        })
        XCTAssertEqual(step, .refused)
        XCTAssertEqual(refusals, 1)
        XCTAssertEqual(creditQuestions, 0)
    }

    func testASaveAsksTheCreditGateWhenNoProfileChangeIsBeingWritten() async {
        // «Sent, not confirmed» runs no write, so a save is allowed then and keeps the address.
        for answer in [IdentityCreditGate.proceed, .stop, .topUp] {
            var refusals = 0
            let step = await EditProfileSaveGate.step(isWriting: { false }, refuse: { refusals += 1 },
                                                      creditGate: { answer })
            XCTAssertEqual(step, .credits(answer))
            XCTAssertEqual(refusals, 0)
        }
    }

    // MARK: - What counts as being written

    func testTheStoresChangeCountsUntilItsReadBackEnded() async {
        let reader = HeldReader()
        let store = ProfileShieldedAddressStore(reader: reader, authorizer: FakeAuthorizer(), writer: RecordingWriter())
        let coordinator = DWProfileUpdateCoordinator(writer: FakeWriter(), didWrite: {})
        let isWriting = EditProfileSaveGate.writingSource(coordinator: coordinator, store: store)
        store.setScope(scope)
        XCTAssertFalse(isWriting())

        let running = Task {
            await store.execute(ProfileShieldedAddressIntent(action: .publish, scope: self.scope,
                                                             decided: self.reading(.none)))
        }
        await settle()
        reader.answer(.reading(reading(.none)))
        await settle()
        XCTAssertEqual(reader.pending, 1, "the read back did not start")
        XCTAssertTrue(isWriting(), "Save passed while the section still says «Writing…»")

        reader.answer(.reading(reading(.own)))
        _ = await running.value
        XCTAssertFalse(isWriting())
    }

    func testTheCoordinatorsWriteCounts() async throws {
        let fake = FakeWriter()
        fake.holdWrites = true
        let coordinator = DWProfileUpdateCoordinator(writer: fake, didWrite: {})
        let store = ProfileShieldedAddressStore(reader: HeldReader(), authorizer: FakeAuthorizer(),
                                                writer: RecordingWriter())
        let isWriting = EditProfileSaveGate.writingSource(coordinator: coordinator, store: store)
        let save = Task {
            try await coordinator.saveFields(displayName: "Alice", publicMessage: nil, avatarUrl: nil, avatarBytes: nil,
                                             identityId: Data(repeating: 5, count: 32))
        }
        await settle()
        XCTAssertTrue(isWriting())
        fake.release()
        _ = try await save.value
        XCTAssertFalse(isWriting())
    }

    func testTheRefusalTellsTheHolderToSaveAgainLater() {
        XCTAssertEqual(EditProfileSaveGate.refusalText,
                       "A profile change is being written. Save again when it has finished.")
    }
}
