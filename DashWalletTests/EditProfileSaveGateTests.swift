@testable import dashpay
import XCTest

/// Edit Profile's Save is refused while a profile change is being written, before the credit gate (AC-12, OD-34).
@MainActor
final class EditProfileSaveGateTests: XCTestCase {
    typealias HeldReader = ShieldedAddressSectionViewModelTests.HeldReader
    typealias FakeAuthorizer = ProfileShieldedAddressStoreTests.FakeAuthorizer
    typealias RecordingWriter = ProfileShieldedAddressStoreTests.RecordingWriter
    typealias FakeWriter = ProfileUpdateCoordinatorGateTests.FakeWriter
    typealias FakeClock = ProfileShieldedAddressReaderTests.FakeClock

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
        let actions = EditProfileSaveGate.Actions(
            waiting: { _ in }, refuse: { refusals += 1 },
            creditGate: {
                creditQuestions += 1
                return .proceed
            },
            savePending: {}, savePendingEnded: {})
        let step = await EditProfileSaveGate.step(writing: { .holder }, clock: FakeClock(), actions: actions)
        XCTAssertEqual(step, .refused)
        XCTAssertEqual(refusals, 1)
        XCTAssertEqual(creditQuestions, 0)
    }

    func testASaveAsksTheCreditGateWhenNoProfileChangeIsBeingWritten() async {
        // «Sent, not confirmed» runs no write, so a save is allowed then and keeps the address.
        for answer in [IdentityCreditGate.proceed, .stop, .topUp, .unanswered] {
            var refusals = 0
            let actions = EditProfileSaveGate.Actions(waiting: { _ in }, refuse: { refusals += 1 },
                                                      creditGate: { answer }, savePending: {},
                                                      savePendingEnded: {})
            let step = await EditProfileSaveGate.step(writing: { .none }, clock: FakeClock(), actions: actions)
            XCTAssertEqual(step, .credits(answer))
            XCTAssertEqual(refusals, 0)
        }
    }

    // MARK: - What counts as being written

    func testTheStoresChangeCountsUntilItsReadBackEnded() async {
        let reader = HeldReader()
        let store = ProfileShieldedAddressStore(reader: reader, authorizer: FakeAuthorizer(), writer: RecordingWriter())
        let coordinator = DWProfileUpdateCoordinator(writer: FakeWriter(), didWrite: {})
        let isWriting = EditProfileSaveGate.writingSource(coordinator: coordinator, store: store,
                                                          isPublishing: { false })
        store.setScope(scope)
        XCTAssertEqual(isWriting(), .none)

        let running = Task {
            await store.execute(ProfileShieldedAddressIntent(action: .publish, scope: self.scope,
                                                             decided: self.reading(.none)))
        }
        await settle()
        reader.answer(.reading(reading(.none)))
        await settle()
        XCTAssertEqual(reader.pending, 1, "the read back did not start")
        XCTAssertEqual(isWriting(), .holder, "Save passed while the section still says «Writing…»")

        reader.answer(.reading(reading(.own)))
        _ = await running.value
        XCTAssertEqual(isWriting(), .none)
    }

    func testTheCoordinatorsWriteCounts() async throws {
        let fake = FakeWriter()
        fake.holdWrites = true
        let coordinator = DWProfileUpdateCoordinator(writer: fake, didWrite: {})
        let store = ProfileShieldedAddressStore(reader: HeldReader(), authorizer: FakeAuthorizer(),
                                                writer: RecordingWriter())
        let isWriting = EditProfileSaveGate.writingSource(coordinator: coordinator, store: store,
                                                          isPublishing: { false })
        let save = Task {
            try await coordinator.saveFields(displayName: "Alice", publicMessage: nil, avatarUrl: nil, avatarBytes: nil,
                                             identityId: Data(repeating: 5, count: 32))
        }
        await settle()
        XCTAssertEqual(isWriting(), .holder)
        fake.release()
        _ = try await save.value
        XCTAssertEqual(isWriting(), .none)
    }

    func testTheRefusalTellsTheHolderToSaveAgainLater() {
        XCTAssertEqual(EditProfileSaveGate.refusalText,
                       "A profile change is being written. Save again when it has finished.")
    }

    // MARK: - An automatic write is waited for (feature 5, AC-10)

    private final class Run {
        var writing: EditProfileSaveGate.Writing = .automatic
        var refusals = 0
        var creditQuestions = 0
        var pending = 0
        var waiting: [Bool] = []
    }

    private func startStep(_ run: Run, clock: FakeClock) -> Task<EditProfileSaveGate.Step, Never> {
        Task {
            let actions = EditProfileSaveGate.Actions(
                waiting: { run.waiting.append($0) }, refuse: { run.refusals += 1 },
                creditGate: { run.creditQuestions += 1; return .proceed }, savePending: { run.pending += 1 },
                savePendingEnded: { run.pending -= 1 })
            return await EditProfileSaveGate.step(writing: { run.writing }, clock: clock, actions: actions)
        }
    }

    func testAnAutomaticWriteThatEndsWithinThirtySecondsLetsTheSaveGoOnWithNoMessage() async {
        let run = Run(), clock = FakeClock()
        let step = startStep(run, clock: clock)
        await settle()
        XCTAssertEqual(run.waiting, [true])
        XCTAssertEqual(run.creditQuestions, 0, "nothing is asked while waiting")
        clock.pass(29)
        await settle()
        run.writing = .none
        clock.pass(0.5)
        let result = await step.value
        XCTAssertEqual(result, .credits(.proceed))
        XCTAssertEqual(run.refusals, 0)
        XCTAssertEqual(run.waiting, [true, false])
        XCTAssertEqual(run.pending, 1)
    }

    func testAnAutomaticWriteNotEndedAfterThirtySecondsRefusesTheSave() async {
        let run = Run(), clock = FakeClock()
        let step = startStep(run, clock: clock)
        await settle()
        clock.pass(30)
        let result = await step.value
        XCTAssertEqual(result, .refused)
        XCTAssertEqual(run.refusals, 1)
        XCTAssertEqual(run.creditQuestions, 0)
        XCTAssertEqual(run.pending, 0)
        XCTAssertEqual(run.waiting, [true, false])
    }

    func testAHoldersWriteStartedDuringTheWaitRefusesTheSave() async {
        let run = Run(), clock = FakeClock()
        let step = startStep(run, clock: clock)
        await settle()
        run.writing = .holder
        clock.pass(1)
        let result = await step.value
        XCTAssertEqual(result, .refused)
        XCTAssertEqual(run.pending, 0)
    }

    func testAHoldersWriteRefusesAtOnceWithNoWait() async {
        let run = Run(), clock = FakeClock()
        run.writing = .holder
        let result = await startStep(run, clock: clock).value
        XCTAssertEqual(result, .refused)
        XCTAssertTrue(run.waiting.isEmpty)
        XCTAssertTrue(clock.sleeps.isEmpty)
    }

    func testTheSaveIsPendingBeforeTheCreditGateAndOnlyAProceedingOneStaysPending() async {
        for answer in [IdentityCreditGate.proceed, .stop, .topUp, .unanswered] {
            var pending = 0
            var pendingWhileAsked: Int?
            let actions = EditProfileSaveGate.Actions(
                waiting: { _ in }, refuse: {},
                creditGate: {
                    pendingWhileAsked = pending
                    return answer
                },
                savePending: { pending += 1 }, savePendingEnded: { pending -= 1 })
            _ = await EditProfileSaveGate.step(writing: { .none }, clock: FakeClock(), actions: actions)
            XCTAssertEqual(pendingWhileAsked, 1, "an automatic write could start while the credit dialog is open")
            XCTAssertEqual(pending, answer == .proceed ? 1 : 0, "\(answer)")
        }
    }

    func testAfterAWaitTheSaveIsPendingBeforeTheCreditGate() async {
        let run = Run(), clock = FakeClock()
        var pendingWhileAsked: Int?
        let step = Task {
            let actions = EditProfileSaveGate.Actions(
                waiting: { run.waiting.append($0) }, refuse: { run.refusals += 1 },
                creditGate: {
                    pendingWhileAsked = run.pending
                    return .stop
                },
                savePending: { run.pending += 1 }, savePendingEnded: { run.pending -= 1 })
            return await EditProfileSaveGate.step(writing: { run.writing }, clock: clock, actions: actions)
        }
        await settle()
        run.writing = .none
        clock.pass(0.5)
        _ = await step.value
        XCTAssertEqual(pendingWhileAsked, 1)
        XCTAssertEqual(run.pending, 0, "a stopped save stayed pending")
    }

    /// The live pair: while the credit dialog is open, the coordinator says a save is pending, which is what the
    /// auto-publisher's «another write» input reads.
    func testWhileTheCreditDialogIsOpenTheCoordinatorHoldsTheSavePending() async {
        let coordinator = DWProfileUpdateCoordinator(writer: FakeWriter(), didWrite: {})
        var pendingWhileAsked = false
        let actions = EditProfileSaveGate.Actions(
            waiting: { _ in }, refuse: {},
            creditGate: {
                pendingWhileAsked = coordinator.savePending
                return .topUp
            },
            savePending: { coordinator.beginSavePending() }, savePendingEnded: { coordinator.endSavePending() })
        _ = await EditProfileSaveGate.step(writing: { .none }, clock: FakeClock(), actions: actions)
        XCTAssertTrue(pendingWhileAsked)
        XCTAssertFalse(coordinator.savePending)
    }

    func testAPendingSaveRefusesASecondSave() {
        let store = ProfileShieldedAddressStore(reader: HeldReader(), authorizer: FakeAuthorizer(),
                                                writer: RecordingWriter())
        let coordinator = DWProfileUpdateCoordinator(writer: FakeWriter(), didWrite: {})
        let writing = EditProfileSaveGate.writingSource(coordinator: coordinator, store: store,
                                                        isPublishing: { false })
        coordinator.beginSavePending()
        XCTAssertEqual(writing(), .holder)
        coordinator.endSavePending()
        XCTAssertEqual(writing(), .none)
    }

    func testASaveThatNeverReachesTheCoordinatorEndsItsPending() {
        var ended = 0
        var updated = 0
        EditProfileSaveGate.handOver(nil, endPending: { ended += 1 })
        XCTAssertEqual(ended, 1)
        EditProfileSaveGate.handOver({ updated += 1 }, endPending: { ended += 1 })
        XCTAssertEqual(updated, 1)
        XCTAssertEqual(ended, 1, "the coordinator ends a save it received")
    }

    func testTheStoresAutomaticWriteAndTheAutoPublishersAttemptCountAsAutomatic() async {
        let reader = HeldReader()
        let store = ProfileShieldedAddressStore(reader: reader, authorizer: FakeAuthorizer(), writer: RecordingWriter())
        let coordinator = DWProfileUpdateCoordinator(writer: FakeWriter(), didWrite: {})
        var publishing = true
        let writing = EditProfileSaveGate.writingSource(coordinator: coordinator, store: store,
                                                        isPublishing: { publishing })
        store.setScope(scope)
        XCTAssertEqual(writing(), .automatic, "the attempt's fresh read runs before the store holds the write")
        publishing = false
        XCTAssertEqual(writing(), .none)
        XCTAssertTrue(store.beginWriting(scope: scope, kind: .automatic))
        XCTAssertEqual(writing(), .automatic)
    }
}
