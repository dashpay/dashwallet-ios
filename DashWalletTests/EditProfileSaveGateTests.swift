@testable import dashpay
import UIKit
import XCTest

/// Edit Profile's Save takes the one profile write slot before the credit gate; while a profile change holds it
/// the Save is refused and the editor keeps its input (AC-12, OD-34).
@MainActor
final class EditProfileSaveGateTests: XCTestCase {
    typealias HeldReader = ProfileShieldedAddressStoreTests.HeldReader
    typealias FakeAuthorizer = ProfileShieldedAddressStoreTests.FakeAuthorizer
    typealias RecordingWriter = ProfileShieldedAddressStoreTests.RecordingWriter
    typealias FakeWriter = ProfileUpdateCoordinatorGateTests.FakeWriter
    typealias FakeClock = ProfileShieldedAddressReaderTests.FakeClock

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

    private func settle() async {
        for _ in 0..<30 { await Task.yield() }
    }

    private func actions(
        isSlotHeld: @escaping @MainActor () -> Bool = { false },
        readiness: @escaping @MainActor () -> DWProfileUpdateCoordinator.EditProfileReadiness = { .ready },
        waiting: @escaping @MainActor (Bool) -> Void = { _ in },
        refuse: @escaping @MainActor (EditProfileSaveGate.Refusal) async -> Void = { _ in },
        creditGate: @escaping @MainActor () async -> IdentityCreditGate = { .proceed },
        savePending: @escaping @MainActor () -> Void = {},
        savePendingEnded: @escaping @MainActor () -> Void = {}
    ) -> EditProfileSaveGate.Actions {
        EditProfileSaveGate.Actions(waiting: waiting, isSlotHeld: isSlotHeld, readiness: readiness, refuse: refuse,
                                    creditGate: creditGate, savePending: savePending,
                                    savePendingEnded: savePendingEnded)
    }

    // MARK: - The Save step

    func testASaveIsRefusedBeforeTheCreditGateWhileAShieldedChangeHoldsTheSlot() async throws {
        let sut = coordinator()
        let slot = try XCTUnwrap(sut.reserveShieldedAddressWrite(target: ProfileWriteTarget(scope)))
        var refusals = 0
        var asked = 0
        let step = await EditProfileSaveGate.step(writing: { .holder }, clock: FakeClock(), actions: actions(
            isSlotHeld: { sut.isWriting }, refuse: { _ in refusals += 1 },
            creditGate: {
                asked += 1
                return .proceed
            }))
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
            let step = await EditProfileSaveGate.step(writing: { .none }, clock: FakeClock(), actions: actions(
                isSlotHeld: { sut.isWriting }, refuse: { _ in refusals += 1 }, creditGate: { answer }))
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
            let step = await EditProfileSaveGate.step(writing: { .none }, clock: FakeClock(), actions: actions(
                readiness: { readiness }, refuse: { refused.append($0) },
                creditGate: {
                    asked += 1
                    return .proceed
                }))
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
            var pending = 0
            let step = await EditProfileSaveGate.step(writing: { .none }, clock: FakeClock(), actions: actions(
                isSlotHeld: { answered && writing }, readiness: { answered ? ready : .ready },
                refuse: { refused.append($0) },
                creditGate: {
                    answered = true
                    return .proceed
                }, savePending: { pending += 1 }, savePendingEnded: { pending -= 1 }))
            let expected: EditProfileSaveGate.Refusal = writing ? .writeInFlight : .identityNotReady
            XCTAssertEqual(step, .refused(expected))
            XCTAssertEqual(refused, [expected])
            XCTAssertEqual(pending, 0, "a save refused after the credit question stayed pending")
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

    func testWhileASaveWaitsTheEditorTakesNoTouchAndNoTyping() {
        // The live actions `liveStep` runs for both save handlers, on the real editor.
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let editor = RootEditProfileViewController()
        window.rootViewController = editor
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        let field = UITextView(frame: CGRect(x: 0, y: 300, width: 300, height: 80))
        field.text = "typed"
        editor.view.addSubview(field)
        XCTAssertTrue(field.becomeFirstResponder())
        let waiting = EditProfileSaveGate.liveActions(for: editor).waiting

        waiting(true)
        XCTAssertFalse(field.isFirstResponder, "typing during the wait would change nothing the save sends")
        XCTAssertNil(editor.view.hitTest(CGPoint(x: 10, y: 310), with: nil), "a touch reached the editor during the wait")

        waiting(false)
        XCTAssertNotNil(editor.view.hitTest(CGPoint(x: 10, y: 310), with: nil), "a refused save leaves the editor usable")
        XCTAssertEqual(field.text, "typed", "the editor keeps its input")
    }

    // MARK: - What counts as being written

    func testTheStoresChangeCountsUntilItsReadBackEnded() async {
        let reader = HeldReader()
        let store = ProfileShieldedAddressStore(reader: reader, authorizer: FakeAuthorizer(), writer: RecordingWriter())
        let coordinator = coordinator()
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

    func testTheCoordinatorsSlotCounts() throws {
        let coordinator = coordinator()
        let store = ProfileShieldedAddressStore(reader: HeldReader(), authorizer: FakeAuthorizer(),
                                                writer: RecordingWriter())
        let isWriting = EditProfileSaveGate.writingSource(coordinator: coordinator, store: store,
                                                          isPublishing: { false })
        let slot = try XCTUnwrap(coordinator.reserve(.editProfile, target: ProfileWriteTarget(scope)))
        XCTAssertEqual(isWriting(), .holder)
        coordinator.release(slot)
        XCTAssertEqual(isWriting(), .none)
    }

    func testTheRefusalTellsTheHolderToSaveAgainLater() {
        XCTAssertEqual(EditProfileSaveGate.refusalText,
                       "A profile change is being written. Save again when it has finished.")
    }

    // MARK: - An automatic write is waited for

    private final class Run {
        var writing: EditProfileSaveGate.Writing = .automatic
        var refusals = 0
        var creditQuestions = 0
        var pending = 0
        var waiting: [Bool] = []
    }

    private func startStep(_ run: Run, clock: FakeClock) -> Task<EditProfileSaveGate.Step, Never> {
        Task {
            let actions = self.actions(
                waiting: { run.waiting.append($0) }, refuse: { _ in run.refusals += 1 },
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
        XCTAssertEqual(result, .refused(.writeInFlight))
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
        XCTAssertEqual(result, .refused(.writeInFlight))
        XCTAssertEqual(run.pending, 0)
    }

    func testAHoldersWriteRefusesAtOnceWithNoWait() async {
        let run = Run(), clock = FakeClock()
        run.writing = .holder
        let result = await startStep(run, clock: clock).value
        XCTAssertEqual(result, .refused(.writeInFlight))
        XCTAssertTrue(run.waiting.isEmpty)
        XCTAssertTrue(clock.sleeps.isEmpty)
    }

    func testTheSaveIsPendingBeforeTheCreditGateAndOnlyAProceedingOneStaysPending() async {
        for answer in [IdentityCreditGate.proceed, .stop, .topUp] {
            var pending = 0
            var pendingWhileAsked: Int?
            let actions = self.actions(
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
            let actions = self.actions(
                waiting: { run.waiting.append($0) }, refuse: { _ in run.refusals += 1 },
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
        let coordinator = coordinator()
        var pendingWhileAsked = false
        let actions = self.actions(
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
        let coordinator = coordinator()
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
        let coordinator = coordinator()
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
