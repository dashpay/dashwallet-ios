import Combine
@testable import dashpay
import SwiftDashSDK
import XCTest

@MainActor
final class ShieldedAddressSectionViewModelTests: XCTestCase {
    typealias FakeReader = ProfileShieldedAddressStoreTests.FakeReader
    typealias RecordingWriter = ProfileShieldedAddressStoreTests.RecordingWriter

    typealias HeldReader = ProfileShieldedAddressStoreTests.HeldReader

    private final class Manager {}

    private let manager = Manager()
    private let managerB = Manager()

    private func scope(identity: UInt8 = 5) -> IdentityShieldedScope {
        IdentityShieldedScope(walletId: Data(repeating: 1, count: 32), network: "1",
                              identityId: Data(repeating: identity, count: 32), identityIndex: 0,
                              managerInstance: ObjectIdentifier(manager))
    }

    private func reading(_ address: ShieldedAddressReading.Address)
        -> ProfileShieldedAddressReadResult {
        .reading(ShieldedAddressReading(address: address, profileExists: true))
    }

    private let storeReader = FakeReader()
    private let writer = RecordingWriter()
    private lazy var store = ProfileShieldedAddressStore(reader: storeReader, writer: writer)
    private let sectionReader = HeldReader()
    private let readiness = PassthroughSubject<Void, Never>()

    private let saves = CurrentValueSubject<[Identifier], Never>([])
    private let clock = ProfileShieldedAddressReaderTests.FakeClock()

    private func viewModel() -> ProfileShieldedAddressSectionViewModel {
        ProfileShieldedAddressSectionViewModel(store: store, reader: sectionReader,
                                               readiness: readiness.eraseToAnyPublisher(), clock: clock,
                                               editProfileSaves: saves.eraseToAnyPublisher())
    }

    private func settle() async {
        for _ in 0..<30 { await Task.yield() }
    }

    /// Opens the section and answers its read with `read`.
    private func opened(_ read: ProfileShieldedAddressReadResult) async -> ProfileShieldedAddressSectionViewModel {
        store.setScope(scope())
        let sut = viewModel()
        sut.onAppear()
        await settle()
        sectionReader.answer(read)
        await settle()
        return sut
    }

    // MARK: - Opening (AC-06, AC-13)

    func testEachOpeningStartsInCheckingAndReadsOnce() async {
        store.setScope(scope())
        let sut = viewModel()
        sut.onAppear()
        await settle()
        XCTAssertEqual(sut.display.kind, .checking)
        XCTAssertEqual(sectionReader.reads, [scope()])
        sectionReader.answer(reading(.own))
        await settle()
        XCTAssertEqual(sut.display.kind, .published)

        sut.onDisappear()
        sut.onAppear()
        await settle()
        XCTAssertEqual(sut.display.kind, .checking, "a reopening showed the earlier opening's state")
        XCTAssertEqual(sectionReader.reads.count, 2)
    }

    // MARK: - Not ready, readiness and Check again

    func testWithoutAResolvedScopeTheSectionIsNotReadyAndReadsNothing() async {
        let sut = viewModel()
        sut.onAppear()
        await settle()
        XCTAssertEqual(sut.display.kind, .notReady)
        XCTAssertTrue(sectionReader.reads.isEmpty)
    }

    func testAReadinessTickWhileNotReadyReadsWithoutReopening() async {
        let sut = await opened(.notReady)
        XCTAssertEqual(sut.display.kind, .notReady)
        readiness.send(())
        await settle()
        XCTAssertEqual(sut.display.kind, .checking)
        XCTAssertEqual(sectionReader.reads.count, 2)
        sectionReader.answer(reading(.own))
        await settle()
        XCTAssertEqual(sut.display.kind, .published)
    }

    func testAReadinessTickOutsideNotReadyReadsNothing() async {
        let sut = await opened(reading(.own))
        readiness.send(())
        await settle()
        XCTAssertEqual(sectionReader.reads.count, 1)
        XCTAssertEqual(sut.display.kind, .published)
    }

    func testAReadinessTickReadsTheScopeResolvedAfterOpening() async {
        let sut = viewModel()
        sut.onAppear()
        await settle()
        store.setScope(scope())
        readiness.send(())
        await settle()
        XCTAssertEqual(sectionReader.reads, [scope()])
    }

    func testAReadinessTickWaitsForARunningSaveOfTheScopesIdentityBeforeItReads() async {
        let sut = await opened(.notReady)
        saves.send([scope().identityId])
        await settle()
        readiness.send(())
        await settle()
        XCTAssertEqual(sut.display.kind, .updatingProfile)
        XCTAssertEqual(sectionReader.reads.count, 1, "the tick read through a running Edit Profile save")
        saves.send([])
        await settle()
        XCTAssertEqual(sectionReader.reads.count, 2)
    }

    func testRepeatedCheckAgainWhileAReadRunsStartsNoSecondRead() async {
        let sut = await opened(.notKnown)
        XCTAssertTrue(sut.display.offersCheckAgain)
        let before = sectionReader.reads.count
        sut.checkAgain()
        sut.checkAgain()
        sut.checkAgain()
        await settle()
        XCTAssertEqual(sectionReader.reads.count, before + 1)
        sectionReader.answer(reading(.own))
        await settle()
        XCTAssertEqual(sut.display.kind, .published)
    }

    func testCheckAgainIsOfferedOnlyWhileNotKnownAndATapElsewhereReadsNothing() async {
        let sut = await opened(reading(.none))
        XCTAssertFalse(sut.display.offersCheckAgain)
        sut.checkAgain()
        await settle()
        XCTAssertEqual(sectionReader.reads.count, 1, "Check again read on a state that does not offer it")
        XCTAssertEqual(sut.display.kind, .notPublished)
    }

    func testAMarkedScopeWithNoAddressSaysNotPublishedAndAnUnmarkedOneNotPublishedYet() async {
        for marked in [false, true] {
            store.setScope(scope())
            let sut = ProfileShieldedAddressSectionViewModel(
                store: store, reader: sectionReader, readiness: readiness.eraseToAnyPublisher(), clock: clock,
                editProfileSaves: saves.eraseToAnyPublisher(), publishesByItself: { _ in !marked })
            sut.onAppear()
            await settle()
            sectionReader.answer(reading(.none))
            await settle()
            XCTAssertEqual(sut.display.status, marked ? "Not published" : "Not published yet")
            sut.onDisappear()
        }
    }

    func testTheAppPublishesByItselfOnlyOnItsNetworksAndWithoutAMark() {
        typealias Section = ProfileShieldedAddressSectionViewModel
        for network in Network.allCases {
            let scope = IdentityShieldedScope(walletId: Data(repeating: 1, count: 32),
                                              network: IdentityShieldedScope.networkKey(network),
                                              identityId: Data(repeating: 5, count: 32), identityIndex: 0,
                                              managerInstance: ObjectIdentifier(manager))
            let runs = ProfileShieldedAutoPublishDecision.runsOn(scope)
            XCTAssertEqual(Section.publishesByItself(scope, isMarked: false), runs, "\(network)")
            XCTAssertFalse(Section.publishesByItself(scope, isMarked: true), "\(network): marked")
        }
    }

    func testCheckAgainReadsAnew() async {
        let sut = await opened(.notKnown)
        XCTAssertTrue(sut.display.offersCheckAgain)
        sut.checkAgain()
        await settle()
        XCTAssertEqual(sut.display.kind, .checking)
        sectionReader.answer(reading(.none))
        await settle()
        XCTAssertEqual(sut.display.kind, .notPublished)
        XCTAssertEqual(sectionReader.reads.count, 2)
    }

    func testAnAnswerOfAnOlderReadIsDropped() async {
        store.setScope(scope())
        let sut = viewModel()
        sut.onAppear()
        await settle()
        sut.onDisappear()
        sut.onAppear()
        await settle()
        sectionReader.answer(reading(.own))
        await settle()
        XCTAssertEqual(sut.display.kind, .checking)
        sectionReader.answer(reading(.none))
        await settle()
        XCTAssertEqual(sut.display.kind, .notPublished)
    }

    // MARK: - A store change while My Profile is open

    private func scope(identity: UInt8, manager: Manager) -> IdentityShieldedScope {
        IdentityShieldedScope(walletId: Data(repeating: 1, count: 32), network: "1",
                              identityId: Data(repeating: identity, count: 32), identityIndex: 0,
                              managerInstance: ObjectIdentifier(manager))
    }

    func testAReadInFlightWhenAnAutomaticWriteStartsAndEndsIsReadAgain() async {
        // The section's read is still in flight while an automatic write starts and ends.
        store.setScope(scope())
        let sut = viewModel()
        sut.onAppear()
        await settle()
        storeReader.results = [reading(.none), reading(.own)]
        _ = await store.executeAutomatic(scope: scope(), admit: { nil })
        await settle()
        // The pre-write answer lands after the write ended.
        sectionReader.answer(reading(.none))
        await settle()
        XCTAssertNotEqual(sut.display.kind, .notPublished, "a read from before the write was shown as current")
        sectionReader.answer(reading(.own))
        await settle()
        XCTAssertEqual(sut.display.kind, .published)
    }

    func testAnotherIdentityOrANewManagerWhileOpenReadsTheNewScope() async {
        let sut = await opened(reading(.own))
        store.setScope(scope(identity: 6))
        await settle()
        XCTAssertEqual(sut.display.kind, .checking)
        XCTAssertEqual(sectionReader.reads.last, scope(identity: 6))
        sectionReader.answer(reading(.none))
        await settle()
        XCTAssertEqual(sut.display.kind, .notPublished)
        let newManager = scope(identity: 6, manager: managerB)
        store.setScope(newManager)
        await settle()
        XCTAssertEqual(sectionReader.reads.last, newManager, "a new SDK manager of the identity was not read")
        XCTAssertEqual(sectionReader.reads.count, 3)
    }

    func testAStaleReadWaitsForASaveOfTheScopesIdentityInsteadOfReadingDuringIt() async {
        let sut = await opened(reading(.none))
        saves.send([Data(repeating: 5, count: 32)])
        await settle()
        let readsBefore = sectionReader.reads.count
        // The store changes for another reason while the save runs.
        store.endSession(reason: "test")
        await settle()
        XCTAssertEqual(sectionReader.reads.count, readsBefore, "the section read during the save (AC-11)")
        XCTAssertEqual(sut.display.kind, .updatingProfile)
        saves.send([])
        await settle()
        XCTAssertEqual(sectionReader.reads.count, readsBefore + 1, "the end of the save was not read after")
    }

    func testAnAutomaticWriteWhileOpenMakesTheSheetReadTheCredits() async {
        storeReader.results = [reading(.none), reading(.own)]
        let sut = await opened(reading(.none))
        _ = await store.executeAutomatic(scope: scope(), admit: { nil })
        await settle()
        XCTAssertEqual(sut.confirmedChanges, 1, "the sheet does not read the paid credits again")
    }

    func testAnAutomaticWriteWhileOpenSaysUpdatingThenShowsWhatItsReadFinds() async {
        let sut = await opened(reading(.none))
        storeReader.results = [reading(.none), reading(.own)]
        writer.hold = true
        let write = Task { _ = await self.store.executeAutomatic(scope: self.scope(), admit: { nil }) }
        while !writer.isHeld { await Task.yield() }
        await settle()
        XCTAssertEqual(sut.display.kind, .updatingProfile, "an automatic write while open was not shown")
        XCTAssertFalse(sut.display.offersCheckAgain)
        writer.release()
        _ = await write.value
        await settle()
        XCTAssertEqual(sut.display.kind, .checking)
        sectionReader.answer(reading(.own))
        await settle()
        XCTAssertEqual(sut.display.kind, .published)
    }

    // MARK: - One opening (R6)

    func testACoverOverMyProfileDoesNotCloseTheOpening() {
        XCTAssertTrue(SDKIdentityProfileSheet.coversMyProfile(recovery: true, marketplace: false, topUp: false))
        XCTAssertTrue(SDKIdentityProfileSheet.coversMyProfile(recovery: false, marketplace: true, topUp: false))
        XCTAssertTrue(SDKIdentityProfileSheet.coversMyProfile(recovery: false, marketplace: false, topUp: true))
        XCTAssertFalse(SDKIdentityProfileSheet.coversMyProfile(recovery: false, marketplace: false, topUp: false))
    }

    func testNoScopeWhileOpenShowsNotReadyNotTheOldState() async {
        let sut = await opened(reading(.own))
        store.setScope(nil)
        await settle()
        XCTAssertEqual(sut.display.kind, .notReady)
        XCTAssertFalse(sut.display.offersCheckAgain)
    }

    // MARK: - An Edit Profile save being written (AC-11, AC-13)

    /// Opens the section while an Edit Profile save of `identity` is being written.
    private func openedDuringASave(of identity: UInt8 = 5) async -> ProfileShieldedAddressSectionViewModel {
        saves.send([Data(repeating: identity, count: 32)])
        store.setScope(scope())
        let sut = viewModel()
        sut.onAppear()
        await settle()
        return sut
    }

    func testAnOpeningDuringASaveSaysUpdatingAndReadsOnlyOnceTheSaveEnds() async {
        let sut = await openedDuringASave()
        XCTAssertEqual(sut.display.kind, .updatingProfile)
        XCTAssertEqual(sut.display.status, "Updating the profile…")
        XCTAssertTrue(sut.display.showsProgress)
        XCTAssertFalse(sut.display.offersCheckAgain)
        XCTAssertTrue(sectionReader.reads.isEmpty, "the section read while the save was being written")

        saves.send([])
        await settle()
        XCTAssertEqual(sut.display.kind, .checking)
        XCTAssertEqual(sectionReader.reads, [scope()])
        sectionReader.answer(reading(.own))
        await settle()
        XCTAssertEqual(sut.display.kind, .published)
        XCTAssertEqual(sectionReader.reads.count, 1)
    }

    func testTheWaitEndsWithNotKnownAfter30SecondsAndCheckAgainReadsDuringTheSave() async {
        let sut = await openedDuringASave()
        XCTAssertEqual(clock.sleeps, [30], "the wait's limit is not the read's 30 seconds")
        XCTAssertEqual(sut.display.kind, .updatingProfile)
        clock.pass(30)
        await settle()
        XCTAssertEqual(sut.display.kind, .notKnown)
        XCTAssertTrue(sut.display.offersCheckAgain)
        XCTAssertTrue(sectionReader.reads.isEmpty)

        sut.checkAgain()
        await settle()
        XCTAssertEqual(sut.display.kind, .checking, "Check again waited for the save")
        XCTAssertEqual(sectionReader.reads, [scope()])
    }

    func testAReadinessTickAfterTheOpeningsLimitReadsAtOnceDuringASave() async {
        let sut = await openedDuringASave()
        clock.pass(30)
        await settle()
        sut.checkAgain()
        await settle()
        sectionReader.answer(.notReady)
        await settle()
        XCTAssertEqual(sut.display.kind, .notReady)
        readiness.send(())
        await settle()
        XCTAssertEqual(sut.display.kind, .checking, "the tick ended as not known without a read")
        XCTAssertEqual(sectionReader.reads.count, 2)
    }

    func testDecideFollowsTheReadLifecycleMatrix() {
        typealias Section = ProfileShieldedAddressSectionViewModel
        func decide(_ cause: Section.ReadCause, _ phase: Section.ReadPhase, _ budget: Section.SaveWaitBudget,
                    saves: Bool = true, writing: Bool = false) -> Section.ReadDecision {
            Section.decide(cause, phase: phase, budget: budget, saveHolds: saves, automaticWriting: writing)
        }
        // Check again (offered only on «not known», with nothing running) reads; otherwise it is ignored.
        XCTAssertEqual(decide(.checkAgain, .idle, .left(10)), .read)
        XCTAssertEqual(decide(.checkAgain, .waiting(id: 1), .left(10)), .ignore)
        XCTAssertEqual(decide(.checkAgain, .reading, .spent), .ignore)
        // Automatic causes wait for a save holding the scope or the scope's automatic write, while budget is left.
        for cause in [Section.ReadCause.opening, .scopeChanged, .tick, .stale] {
            XCTAssertEqual(decide(cause, .idle, .unset), .wait(ProfileShieldedAddressReader.timeLimit), "\(cause)")
            XCTAssertEqual(decide(cause, .idle, .left(7)), .wait(7), "\(cause)")
            XCTAssertEqual(decide(cause, .idle, .spent), .read, "\(cause)")
            XCTAssertEqual(decide(cause, .idle, .left(7), saves: false), .read, "\(cause)")
            XCTAssertEqual(decide(cause, .idle, .left(7), saves: false, writing: true), .wait(7), "\(cause)")
        }
        // A restart replaces what runs; the other automatic causes leave a wait or a read alone.
        for phase in [Section.ReadPhase.waiting(id: 1), .reading] {
            XCTAssertEqual(decide(.scopeChanged, phase, .spent), .read)
            for cause in [Section.ReadCause.tick, .stale] {
                XCTAssertEqual(decide(cause, phase, .spent), .ignore, "\(cause) \(phase)")
            }
        }
        // A save's end reads only for a live wait.
        XCTAssertEqual(decide(.saveEnded, .waiting(id: 1), .left(3), saves: false), .read)
        XCTAssertEqual(decide(.saveEnded, .idle, .spent, saves: false), .ignore)
        XCTAssertEqual(decide(.saveEnded, .reading, .spent, saves: false), .ignore)
    }

    // AC-13: a wait that times out before Identity Shielded is ready ends as not ready, which ranks above not known.
    func testAWaitThatTimesOutWithoutAScopeSaysNotReady() async {
        saves.send([Data(repeating: 5, count: 32)])
        let sut = viewModel()
        sut.onAppear()
        await settle()
        XCTAssertEqual(sut.display.kind, .updatingProfile)
        clock.pass(30)
        await settle()
        XCTAssertEqual(sut.display.kind, .notReady)
        XCTAssertFalse(sut.display.offersCheckAgain)
        XCTAssertTrue(sectionReader.reads.isEmpty)
    }

    // T28: the wait lasts at most 30 s even when a write that started before it ends during it.
    func testAWriteEndingDuringTheWaitKeepsTheWaitsTimeLimit() async {
        storeReader.results = [reading(.none), reading(.own), reading(.none)]
        let sut = await opened(reading(.none))
        writer.hold = true
        Task { _ = await self.store.executeAutomatic(scope: self.scope(), admit: { nil }) }
        await settle()
        XCTAssertTrue(writer.isHeld)

        saves.send([Data(repeating: 6, count: 32)])
        store.setScope(scope(identity: 6))
        await settle()
        XCTAssertEqual(sut.display.kind, .updatingProfile)

        writer.release()
        await settle()
        XCTAssertEqual(sut.display.kind, .updatingProfile, "the save is still being written")
        clock.pass(30)
        await settle()
        XCTAssertEqual(sut.display.kind, .notKnown)
    }

    // T28 (owner, 2026-12-19): one opening waits at most 30 s in all, even when a scope change restarts the wait.
    func testAScopeResolvedDuringTheWaitKeepsTheOpeningsDeadline() async {
        saves.send([Data(repeating: 5, count: 32)])
        let sut = viewModel()
        sut.onAppear()
        await settle()
        XCTAssertEqual(clock.sleeps, [30])

        clock.now += 25
        store.setScope(scope())
        await settle()
        XCTAssertEqual(sut.display.kind, .updatingProfile)
        XCTAssertEqual(clock.sleeps, [30, 5], "the restarted wait took a new 30 seconds")
        clock.pass(5)
        await settle()
        XCTAssertEqual(sut.display.kind, .notKnown)

        sut.onDisappear()
        sut.onAppear()
        await settle()
        XCTAssertEqual(clock.sleeps.last, 30, "a new opening gets its own 30 seconds")
    }

    // Owner 2026-12-21: after the opening's spent limit every restart reads at once, as Check again does.
    func testAScopeChangeAfterTheOpeningsLimitReadsAtOnceWithoutWaiting() async {
        saves.send([Data(repeating: 5, count: 32)])
        let sut = viewModel()
        sut.onAppear()
        await settle()
        clock.pass(30)
        await settle()
        XCTAssertEqual(sut.display.kind, .notReady)

        store.setScope(scope())
        await settle()
        XCTAssertEqual(clock.sleeps, [30], "a new wait started after the opening's limit")
        XCTAssertEqual(sut.display.kind, .checking)
        XCTAssertEqual(sectionReader.reads, [scope()])
        sectionReader.answer(reading(.own))
        await settle()
        XCTAssertEqual(sut.display.kind, .published)
    }

    /// A change of the store that leaves it idle: the shown read is stale.
    private func anotherOpeningChangedTheStore() {
        store.endSession(reason: "test")
    }

    func testAStaleReadAfterTheOpeningsLimitReadsAtOnceAndNeverShowsNotKnownWithoutARead() async {
        let sut = await openedDuringASave()
        clock.pass(30)
        await settle()
        sut.checkAgain()
        await settle()
        sectionReader.answer(reading(.own))
        await settle()
        XCTAssertEqual(sut.display.kind, .published)

        anotherOpeningChangedTheStore()
        await settle()
        XCTAssertEqual(sut.display.kind, .checking, "a stale read after the limit did not read at once")
        XCTAssertEqual(sectionReader.reads.count, 2)
        XCTAssertEqual(clock.sleeps, [30])
    }

    func testABackwardClockNeverStretchesTheWaitBeyondTheLimit() async {
        saves.send([Data(repeating: 5, count: 32)])
        let sut = viewModel()
        sut.onAppear()
        await settle()
        clock.now -= 3_600
        store.setScope(scope())
        await settle()
        XCTAssertEqual(clock.sleeps.last, 30)
        XCTAssertEqual(sut.display.kind, .updatingProfile)
    }

    func testTheWaitsTimeLimitStopsCountingOnceTheSaveEnds() async {
        let sut = await openedDuringASave()
        XCTAssertEqual(sut.display.kind, .updatingProfile)
        saves.send([])
        await settle()
        clock.pass(30)
        await settle()
        XCTAssertEqual(sut.display.kind, .checking, "the ended wait's limit replaced the opening's read")
        sectionReader.answer(reading(.none))
        await settle()
        XCTAssertEqual(sut.display.kind, .notPublished)
    }

    func testAnotherIdentitysSaveDoesNotHoldTheRead() async {
        let sut = await openedDuringASave(of: 6)
        XCTAssertEqual(sut.display.kind, .checking)
        XCTAssertEqual(sectionReader.reads, [scope()])
    }

    func testClosingWhileWaitingReadsNothingWhenTheSaveEnds() async {
        let sut = await openedDuringASave()
        sut.onDisappear()
        saves.send([])
        await settle()
        clock.pass(30)
        await settle()
        XCTAssertTrue(sectionReader.reads.isEmpty, "a closed section read the profile")

        sut.onAppear()
        await settle()
        XCTAssertEqual(sut.display.kind, .checking, "the next opening did not decide again")
        XCTAssertEqual(sectionReader.reads.count, 1)
    }

    func testANewScopeWhileWaitingDecidesAgain() async {
        let sut = await openedDuringASave()
        store.setScope(scope(identity: 6))
        await settle()
        XCTAssertEqual(sut.display.kind, .checking, "a save of the old identity held the new scope's read")
        XCTAssertEqual(sectionReader.reads, [scope(identity: 6)])
    }

    // MARK: - An automatic write being waited for

    /// Starts an automatic publish of the scope that is held in its write, then opens the section.
    private func openedDuringAnAutomaticWrite(followingTheRecord: Bool = false) async
        -> ProfileShieldedAddressSectionViewModel {
        store.setScope(scope())
        storeReader.results = [reading(.none), reading(.own)]
        writer.hold = true
        Task { _ = await store.executeAutomatic(scope: scope(), admit: { nil }) }
        await settle()
        XCTAssertTrue(writer.isHeld, "the automatic write did not start")
        let sut = followingTheRecord ? recordFollowingViewModel() : viewModel()
        sut.onAppear()
        await settle()
        return sut
    }

    func testAnOpeningDuringAnAutomaticWriteSaysUpdatingAndReadsOnlyOnceTheWriteEnds() async {
        let sut = await openedDuringAnAutomaticWrite()
        XCTAssertEqual(sut.display.kind, .updatingProfile, "an automatic write was shown as the holder's own change")
        XCTAssertEqual(sut.display.status, "Updating the profile…")
        XCTAssertTrue(sut.display.showsProgress)
        XCTAssertFalse(sut.display.offersCheckAgain)
        XCTAssertTrue(sectionReader.reads.isEmpty, "the section read while the automatic write ran")

        writer.release()
        await settle()
        XCTAssertEqual(sut.display.kind, .checking)
        XCTAssertEqual(sectionReader.reads, [scope()])
        sectionReader.answer(reading(.own))
        await settle()
        XCTAssertEqual(sut.display.kind, .published)
        XCTAssertEqual(sectionReader.reads.count, 1)
    }

    func testTheAutomaticWritesWaitEndsWithNotKnownAfter30SecondsAndCheckAgainReads() async {
        let sut = await openedDuringAnAutomaticWrite()
        XCTAssertEqual(clock.sleeps, [30])
        clock.pass(30)
        await settle()
        XCTAssertEqual(sut.display.kind, .notKnown, "the automatic write held the section past 30 seconds")
        XCTAssertTrue(sut.display.offersCheckAgain)
        XCTAssertTrue(sectionReader.reads.isEmpty)

        sut.checkAgain()
        await settle()
        XCTAssertEqual(sut.display.kind, .checking)
        XCTAssertEqual(sectionReader.reads, [scope()])
        sectionReader.answer(reading(.none))
        await settle()
        XCTAssertEqual(sut.display.kind, .notPublished, "Check again during the automatic write showed no read")
    }

    func testAnAutomaticWriteWithNoKnownOutcomeNeverShowsNotConfirmedYet() async {
        writer.error = PlatformWalletError.unknown("connection lost")
        let sut = await openedDuringAnAutomaticWrite()
        XCTAssertEqual(sut.display.kind, .updatingProfile)
        writer.release()
        await settle()
        XCTAssertEqual(sut.display.kind, .checking)
        sectionReader.answer(reading(.none))
        await settle()
        XCTAssertEqual(sut.display.kind, .notPublished, "the section did not show what its read found")
    }

    func testTheAutomaticWritesTimeLimitStopsCountingOnceTheWriteEnds() async {
        let sut = await openedDuringAnAutomaticWrite()
        XCTAssertEqual(clock.sleeps, [30], "the opening did not wait for the automatic write")
        writer.release()
        await settle()
        clock.pass(30)
        await settle()
        XCTAssertEqual(sut.display.kind, .checking, "the ended wait's limit replaced the opening's read")
        XCTAssertEqual(sectionReader.reads, [scope()])
        sectionReader.answer(reading(.own))
        await settle()
        XCTAssertEqual(sut.display.kind, .published)
    }

    func testClosingWhileAnAutomaticWriteRunsReadsNothingWhenItEnds() async {
        let sut = await openedDuringAnAutomaticWrite()
        sut.onDisappear()
        writer.release()
        await settle()
        clock.pass(30)
        await settle()
        XCTAssertTrue(sectionReader.reads.isEmpty, "a closed section read the profile")

        sut.onAppear()
        await settle()
        XCTAssertEqual(sut.display.kind, .checking, "the next opening did not decide again")
        XCTAssertEqual(sectionReader.reads, [scope()])
        sectionReader.answer(reading(.own))
        await settle()
        XCTAssertEqual(sut.display.kind, .published)
    }

    func testANewScopeWhileWaitingForAnAutomaticWriteReadsTheNewScopeOnce() async {
        let sut = await openedDuringAnAutomaticWrite()
        XCTAssertEqual(sut.display.kind, .updatingProfile)
        store.setScope(scope(identity: 6))
        await settle()
        XCTAssertEqual(sut.display.kind, .checking, "the old identity's automatic write held the new scope's read")
        XCTAssertEqual(sectionReader.reads, [scope(identity: 6)], "the scope switch read the new scope more than once")
        sectionReader.answer(reading(.own))
        await settle()
        XCTAssertEqual(sut.display.kind, .published)
        // The store drops the old write's mark on the switch; its end is pinned by the store's tests.
        writer.release()
        await settle()
    }

    // MARK: - The publish record changed by another reading (the real reader over fake SDK calls)

    private let recordSuite = "ShieldedAddressSectionViewModelTests.\(UUID().uuidString)"
    private lazy var recordDefaults = UserDefaults(suiteName: recordSuite) ?? UserDefaults()
    private lazy var record = ProfileShieldedAddressPublishRecord(defaults: recordDefaults)

    override func tearDown() {
        recordDefaults.removePersistentDomain(forName: recordSuite)
        super.tearDown()
    }

    typealias FakeCalls = ProfileShieldedAddressReaderTests.FakeCalls

    private struct QueryFailure: Error {}

    /// The section reader's SDK calls: each profile query waits until the test answers it.
    private lazy var calls: FakeCalls = {
        let calls = FakeCalls()
        calls.holdQuery = true
        // Taken at the read's start, before the query the test answers.
        calls.defaultAddress = .success(ProfileShieldedAddressReaderTests.validShieldedBytes)
        return calls
    }()

    /// How many reads the section's reader started.
    private var reads: Int { calls.calls.filter { $0 == "defaultAddress" }.count }

    /// A section over the device's publish record and a reader of its own over it, as `live()` builds it.
    private func recordFollowingViewModel() -> ProfileShieldedAddressSectionViewModel {
        ProfileShieldedAddressSectionViewModel(
            store: store,
            reader: ProfileShieldedAddressReader(calls: calls, record: record,
                                                 clock: ProfileShieldedAddressReaderTests.FakeClock()),
            readiness: readiness.eraseToAnyPublisher(), clock: clock, editProfileSaves: saves.eraseToAnyPublisher(),
            recordTicket: { [record] scope in record.ticket(scope) },
            recordChanges: NotificationCenter.default
                .publisher(for: ProfileShieldedAddressPublishRecord.didChangeNotification)
                .map { _ in () }
                .eraseToAnyPublisher())
    }

    private func openedFollowingTheRecord() async -> ProfileShieldedAddressSectionViewModel {
        store.setScope(scope())
        let sut = recordFollowingViewModel()
        sut.onAppear()
        await settle()
        return sut
    }

    /// What the profile says to a read.
    private enum Profile {
        case own, another, none, unreadable, failing, unsupported, notReady
    }

    private func answers(_ calls: FakeCalls, _ profile: Profile) {
        let valid = ProfileShieldedAddressReaderTests.validShieldedBytes
        func named(_ bytes: Data) -> [String: Any] {
            ["documents": [["displayName": "Alice", "shieldedAddress": bytes.base64EncodedString()]]]
        }
        // The default address is read before the query; only «not ready» changes it.
        calls.defaultAddress = .success(valid)
        calls.support = .success(true)
        calls.ownership = .success(true)
        switch profile {
        case .own:
            calls.documents = .success(named(valid))
        case .another:
            calls.documents = .success(named(valid))
            calls.ownership = .success(false)
        case .none:
            calls.documents = .success(["documents": [["displayName": "Alice"]]])
        case .unreadable:
            calls.documents = .success(named(Data(repeating: 7, count: 42)))
        case .failing:
            calls.documents = .failure(QueryFailure())
        case .unsupported:
            calls.support = .success(false)
        case .notReady:
            calls.defaultAddress = .success(nil)
        }
    }

    /// Answers the section's running read; the reader records what it found.
    private func answer(_ profile: Profile) async {
        answers(calls, profile)
        calls.releaseQuery()
        await settle()
        await settle()
    }

    /// Another reading of the scope (the automatic publish's) that ends now, through a reader of its own.
    private func anotherReadingFinds(_ profile: Profile) async {
        let other = FakeCalls()
        answers(other, profile)
        _ = await ProfileShieldedAddressReader(calls: other, record: record,
                                               clock: ProfileShieldedAddressReaderTests.FakeClock())
            .read(scope: scope())
        await settle()
    }

    func testEachResultOfTheSectionsOwnReadReadsOnce() async {
        store.setScope(scope())
        let sut = recordFollowingViewModel()
        for profile in [Profile.none, .own, .another, .unreadable, .none, .failing, .unsupported, .notReady] {
            let before = reads
            // The answers that come before the profile query are set before the read.
            answers(calls, profile)
            sut.onAppear()
            await settle()
            await answer(profile)
            XCTAssertEqual(reads, before + 1, "\(profile): the section's own record write made it read again")
            sut.onDisappear()
        }
    }

    func testAnotherReadingThatFindsTheAddressAfterTheSectionsReadIsFollowed() async {
        let sut = await openedFollowingTheRecord()
        await answer(.none)
        XCTAssertEqual(sut.display.status, "Not published yet")
        XCTAssertEqual(reads, 1, "the section's own record write made it read again")
        // The automatic publish's read back finds the address and records it.
        await anotherReadingFinds(.own)
        XCTAssertEqual(reads, 2, "the section kept a status the record no longer holds")
        await answer(.own)
        XCTAssertEqual(sut.display.kind, .published)
        XCTAssertEqual(reads, 2, "the section's own record write made it read again")
    }

    func testAnotherReadingThatFindsTheAddressDuringTheSectionsReadIsFollowed() async {
        let sut = await openedFollowingTheRecord()
        // The automatic publish's read back finds the address while the section's read runs; the section's read,
        // from a node behind, answers none and is recorded last.
        await anotherReadingFinds(.own)
        XCTAssertEqual(reads, 1, "a record change started a second read while one runs")
        await answer(.none)
        XCTAssertEqual(reads, 2, "a record change during the section's read was not followed")
        await answer(.own)
        XCTAssertEqual(sut.display.kind, .published)
        XCTAssertEqual(reads, 2)
    }

    func testAChangeDuringTheReadOfAMarkedScopeThatTheSectionsAnswerOverwritesIsFollowed() async {
        record.recordMark(scope())
        record.setLastKnownState(.notPublished, scope: scope())
        let sut = await openedFollowingTheRecord()
        // A reading from a node ahead records published; the section's, from a node behind, finds another address
        // and writes the state back to what it was, with the mark already set.
        await anotherReadingFinds(.own)
        await answer(.another)
        XCTAssertEqual(reads, 2, "the section's own write hid a record change made during its read")
        await answer(.own)
        XCTAssertEqual(sut.display.kind, .published)
        XCTAssertEqual(reads, 2)
    }

    func testAReadThatEndsNotKnownAfterAnotherReadingRecordedTheAddressReadsAgain() async {
        let sut = await openedFollowingTheRecord()
        await anotherReadingFinds(.own)
        await answer(.failing)
        XCTAssertEqual(reads, 2, "a record change during a read that proved nothing was not followed")
        await answer(.own)
        XCTAssertEqual(sut.display.kind, .published)
    }

    func testTwoReadingsThatDisagreeReadAtMostTwice() async {
        let sut = await openedFollowingTheRecord()
        // A lagging node tells the automatic publish's reading none; the section's read finds the address.
        await anotherReadingFinds(.none)
        await answer(.own)
        XCTAssertEqual(reads, 2)
        await answer(.own)
        XCTAssertEqual(reads, 2, "the section kept reading after a reading no other one crossed")
        XCTAssertEqual(sut.display.kind, .published)
    }

    func testAMarkOnlyChangeIsFollowed() async {
        let sut = await openedFollowingTheRecord()
        await answer(.none)
        XCTAssertEqual(sut.display.status, "Not published yet")
        // Another reading finds a value that is not an address: the state stays «not published», only the mark is new.
        await anotherReadingFinds(.unreadable)
        XCTAssertEqual(record.lastKnownState(scope()), .notPublished)
        XCTAssertTrue(record.isMarked(scope()))
        XCTAssertEqual(reads, 2, "a change of the mark alone was not followed")
        await answer(.unreadable)
        XCTAssertEqual(reads, 2)
    }

    func testAWipeDuringTheSectionsReadReadsOnceMoreThenStops() async {
        let wallet = scope().walletId.hexEncodedString()
        for clear in [{ (r: ProfileShieldedAddressPublishRecord) in r.clearAll() },
                      { (r: ProfileShieldedAddressPublishRecord) in r.clear(walletIdHex: wallet) }] {
            let before = reads
            let sut = await openedFollowingTheRecord()
            clear(ProfileShieldedAddressPublishRecord(defaults: recordDefaults))
            await settle()
            XCTAssertEqual(reads, before + 1, "the wipe started a second read while one runs")
            await answer(.own)
            XCTAssertFalse(record.isMarked(scope()), "a reading the wipe crossed was recorded")
            XCTAssertEqual(reads, before + 2, "the result of a reading the wipe crossed was kept")
            await answer(.own)
            XCTAssertTrue(record.isMarked(scope()))
            XCTAssertEqual(reads, before + 2)
            XCTAssertEqual(sut.display.kind, .published)
            sut.onDisappear()
        }
    }

    func testAProfileWriteThatEndsDuringTheSectionsReadReadsOnceMoreThenStops() async {
        let sut = await openedFollowingTheRecord()
        // A write of this device ends while the read runs: the reading records no state, and is not current.
        record.profileWriteEnded(scope())
        await answer(.none)
        XCTAssertNil(record.lastKnownState(scope()))
        XCTAssertEqual(reads, 2, "a reading a profile write crossed was kept")
        await answer(.none)
        XCTAssertEqual(record.lastKnownState(scope()), .notPublished)
        XCTAssertEqual(reads, 2)
        XCTAssertEqual(sut.display.kind, .notPublished)
    }

    func testARecordChangeWhileClosedReadsNothingAndTheReopeningReadsOnce() async {
        let sut = await openedFollowingTheRecord()
        await answer(.none)
        sut.onDisappear()
        await anotherReadingFinds(.own)
        XCTAssertEqual(reads, 1, "a closed section read the profile")
        sut.onAppear()
        await settle()
        XCTAssertEqual(reads, 2)
        await answer(.own)
        XCTAssertEqual(reads, 2)
        XCTAssertEqual(sut.display.kind, .published)
    }

    func testNotKnownAfterTheWaitsLimitFollowsARecordChange() async {
        let sut = await openedDuringAnAutomaticWrite(followingTheRecord: true)
        clock.pass(30)
        await settle()
        XCTAssertEqual(sut.display.kind, .notKnown)
        XCTAssertEqual(reads, 0)
        // The automatic publish's read back records the address.
        await anotherReadingFinds(.own)
        XCTAssertEqual(reads, 1, "«not known» stayed after the record changed")
        await answer(.own)
        XCTAssertEqual(sut.display.kind, .published)
        writer.release()
        await settle()
    }

    func testARecordChangeDuringTheWaitReadsAtItsLimit() async {
        let sut = await openedDuringAnAutomaticWrite(followingTheRecord: true)
        await anotherReadingFinds(.own)
        XCTAssertEqual(sut.display.kind, .updatingProfile)
        XCTAssertEqual(reads, 0, "the section read through the automatic write")
        clock.pass(30)
        await settle()
        XCTAssertEqual(reads, 1, "a record change during the wait was not followed at its limit")
        await answer(.own)
        XCTAssertEqual(sut.display.kind, .published)
        writer.release()
        await settle()
    }

    func testNotKnownAfterTheWaitsLimitReadsNothingOnAnotherScopesRecordChange() async {
        _ = await openedDuringAnAutomaticWrite(followingTheRecord: true)
        clock.pass(30)
        await settle()
        record.setLastKnownState(.published, scope: scope(identity: 6))
        record.setCreditsMessage(scope(), since: record.ticket(scope()))
        await settle()
        XCTAssertEqual(reads, 0, "a record change of another scope or the credits message read")
        writer.release()
        await settle()
    }

    func testAWaitLimitWithoutAScopeReadsNothingOnARecordChange() async {
        let sut = recordFollowingViewModel()
        saves.send([scope().identityId])
        sut.onAppear()
        await settle()
        XCTAssertEqual(sut.display.kind, .updatingProfile)
        clock.pass(30)
        await settle()
        XCTAssertEqual(sut.display.kind, .notReady)
        record.recordMark(scope())
        record.setLastKnownState(.published, scope: scope())
        await settle()
        XCTAssertEqual(reads, 0, "a section without a scope read on a record change")
        XCTAssertEqual(sut.display.kind, .notReady)
    }

    func testAScopeTheRecordCannotKeepIsReadOnce() async {
        let keyless = IdentityShieldedScope(walletId: Data(), network: "1", identityId: Data(), identityIndex: 0,
                                            managerInstance: ObjectIdentifier(manager))
        store.setScope(keyless)
        let sut = recordFollowingViewModel()
        sut.onAppear()
        await settle()
        await answer(.none)
        XCTAssertEqual(reads, 1, "a scope the record cannot keep was read again and again")
        XCTAssertEqual(sut.display.kind, .notPublished)
    }

    func testARecordChangeThatLeavesTheScopesFactsAsTheyWereReadsNothing() async {
        let sut = await openedFollowingTheRecord()
        await answer(.none)
        // A credits message, another identity's reading, the same reading again.
        record.setCreditsMessage(scope(), since: record.ticket(scope()))
        record.setLastKnownState(.published, scope: scope(identity: 6))
        record.setLastKnownState(.notPublished, scope: scope())
        await settle()
        XCTAssertEqual(reads, 1, "a record change that left the scope's facts read again")
        XCTAssertEqual(sut.display.kind, .notPublished)
    }
}
