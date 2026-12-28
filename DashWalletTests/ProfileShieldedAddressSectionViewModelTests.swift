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

    // MARK: - The publish record changed by another reading

    private let recordSuite = "ShieldedAddressSectionViewModelTests.\(UUID().uuidString)"
    private lazy var recordDefaults = UserDefaults(suiteName: recordSuite) ?? UserDefaults()
    private lazy var record = ProfileShieldedAddressPublishRecord(defaults: recordDefaults)

    override func tearDown() {
        recordDefaults.removePersistentDomain(forName: recordSuite)
        super.tearDown()
    }

    /// A section over the device's publish record, as `live()` builds it.
    private func recordFollowingViewModel() -> ProfileShieldedAddressSectionViewModel {
        ProfileShieldedAddressSectionViewModel(
            store: store, reader: sectionReader, readiness: readiness.eraseToAnyPublisher(), clock: clock,
            editProfileSaves: saves.eraseToAnyPublisher(),
            recordFacts: { [record] scope in
                record.keeps(scope) ? .init(state: record.lastKnownState(scope), isMarked: record.isMarked(scope)) : nil
            },
            recordChanges: NotificationCenter.default
                .publisher(for: ProfileShieldedAddressPublishRecord.didChangeNotification)
                .map { _ in () }
                .eraseToAnyPublisher())
    }

    /// Answers the section's read as the reader does: it records what it found first.
    private func answerRecording(_ address: ShieldedAddressReading.Address) async {
        switch address {
        case .own:
            record.recordMark(scope())
            record.setLastKnownState(.published, scope: scope())
        case .other:
            record.recordMark(scope())
            record.setLastKnownState(.notPublished, scope: scope())
        case .none:
            record.setLastKnownState(.notPublished, scope: scope())
        }
        sectionReader.answer(reading(address))
        await settle()
    }

    func testAnotherReadingThatFindsTheAddressAfterTheSectionsReadIsFollowed() async {
        store.setScope(scope())
        let sut = recordFollowingViewModel()
        sut.onAppear()
        await settle()
        await answerRecording(.none)
        XCTAssertEqual(sut.display.status, "Not published yet")
        XCTAssertEqual(sectionReader.reads.count, 1, "the section's own record write made it read again")
        // The automatic publish's read back finds the address and records it.
        record.recordMark(scope())
        record.setLastKnownState(.published, scope: scope())
        await settle()
        XCTAssertEqual(sectionReader.reads.count, 2, "the section kept a status the record no longer holds")
        await answerRecording(.own)
        XCTAssertEqual(sut.display.kind, .published)
        XCTAssertEqual(sectionReader.reads.count, 2, "the section's own record write made it read again")
    }

    func testAnotherReadingThatFindsTheAddressDuringTheSectionsReadIsFollowed() async {
        store.setScope(scope())
        let sut = recordFollowingViewModel()
        sut.onAppear()
        await settle()
        // The automatic publish's read back finds the address while the section's read runs; the section's read,
        // from a node behind, answers none and is recorded last.
        record.recordMark(scope())
        record.setLastKnownState(.published, scope: scope())
        await settle()
        await answerRecording(.none)
        XCTAssertEqual(sectionReader.reads.count, 2, "a record change during the section's read was not followed")
        await answerRecording(.own)
        XCTAssertEqual(sut.display.kind, .published)
        XCTAssertEqual(sectionReader.reads.count, 2)
    }

    func testAReadThatEndsNotKnownAfterAnotherReadingRecordedTheAddressReadsAgain() async {
        store.setScope(scope())
        let sut = recordFollowingViewModel()
        sut.onAppear()
        await settle()
        record.recordMark(scope())
        record.setLastKnownState(.published, scope: scope())
        await settle()
        sectionReader.answer(.notKnown)
        await settle()
        XCTAssertEqual(sectionReader.reads.count, 2, "a record change during a read that proved nothing was not followed")
        await answerRecording(.own)
        XCTAssertEqual(sut.display.kind, .published)
    }

    func testNotKnownAfterTheWaitsLimitFollowsARecordChange() async {
        let sut = await openedDuringAnAutomaticWrite(followingTheRecord: true)
        clock.pass(30)
        await settle()
        XCTAssertEqual(sut.display.kind, .notKnown)
        XCTAssertTrue(sectionReader.reads.isEmpty)
        // The automatic publish's read back records the address.
        record.recordMark(scope())
        record.setLastKnownState(.published, scope: scope())
        await settle()
        XCTAssertEqual(sectionReader.reads, [scope()], "«not known» stayed after the record changed")
        await answerRecording(.own)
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
        XCTAssertTrue(sectionReader.reads.isEmpty, "a record change of another scope or the credits message read")
        writer.release()
        await settle()
    }

    func testAScopeTheRecordCannotKeepIsReadOnce() async {
        let keyless = IdentityShieldedScope(walletId: Data(), network: "1", identityId: Data(), identityIndex: 0,
                                            managerInstance: ObjectIdentifier(manager))
        XCTAssertFalse(record.keeps(keyless))
        XCTAssertTrue(record.keeps(scope()))
        store.setScope(keyless)
        let sut = recordFollowingViewModel()
        sut.onAppear()
        await settle()
        sectionReader.answer(reading(.none))
        await settle()
        XCTAssertEqual(sectionReader.reads.count, 1, "a scope the record cannot keep was read again and again")
    }

    func testARecordChangeThatLeavesTheScopesFactsAsTheyWereReadsNothing() async {
        store.setScope(scope())
        let sut = recordFollowingViewModel()
        sut.onAppear()
        await settle()
        await answerRecording(.none)
        // A credits message, another identity's reading, the same reading again.
        record.setCreditsMessage(scope(), since: record.ticket(scope()))
        record.setLastKnownState(.published, scope: scope(identity: 6))
        record.setLastKnownState(.notPublished, scope: scope())
        await settle()
        XCTAssertEqual(sectionReader.reads.count, 1, "a record change that left the scope's facts read again")
        XCTAssertEqual(sut.display.kind, .notPublished)
    }
}
